//! Linux capture source (SPEC.md §12 step 2): real screen + audio capture
//! feeding the same bounded queues as the synthetic source.
//!
//! Implementation for this VM: ffmpeg subprocesses do the platform work —
//! `x11grab` for the X display, PulseAudio for audio sources — and stream raw
//! BGRA / s16le over stdout pipes. Reader threads frame the byte streams and
//! push into the core queues with the exact same drop policy as the synthetic
//! source (ADR-0004). On a real Linux desktop the PipeWire portal would
//! replace the ffmpeg plumbing behind this same interface; on macOS,
//! ScreenCaptureKit replaces it (ADR-0002).
//!
//! Timestamps are frame/sample-count based on the virtual session clock,
//! matching the synthetic source; X11/Pulse in this environment provide no
//! trustworthy per-frame clock.

use std::io::Read;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::mpsc::Receiver;
use std::sync::Arc;

use crate::queue::{BoundedSender, PushResult};
use crate::source::{AudioChunk, VideoFrame};
use crate::stats::Stats;

pub struct LinuxCaptureSource {
    pub display: String,
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub sample_rate: u32,
    /// PulseAudio source name for "system audio" (a monitor source) and mic.
    /// In this VM both come from PulseAudio null-sink plumbing (see VERIFICATION).
    pub audio_source: Option<String>,
}

fn spawn_capture(cmd: &mut Command) -> std::io::Result<Child> {
    cmd.stdout(Stdio::piped()).stderr(Stdio::null()).spawn()
}

impl LinuxCaptureSource {
    fn frame_bytes(&self) -> usize {
        (self.width * self.height * 4) as usize
    }

    pub fn run(
        &self,
        stop: Arc<AtomicBool>,
        paused: Arc<AtomicBool>,
        max_frames: Option<u64>,
        video_tx: BoundedSender<VideoFrame>,
        audio_tx: BoundedSender<AudioChunk>,
        pool_rx: Receiver<Vec<u8>>,
        audio_pool_rx: Receiver<Vec<i16>>,
        stats: Arc<Stats>,
    ) {
        // ---- video capture process: x11grab -> rawvideo bgra on stdout ----
        let mut vcmd = Command::new("ffmpeg");
        vcmd.args(["-hide_banner", "-loglevel", "error"])
            .args(["-f", "x11grab"])
            .args(["-framerate", &self.fps.to_string()])
            .args(["-video_size", &format!("{}x{}", self.width, self.height)])
            .args(["-i", &self.display])
            .args(["-f", "rawvideo", "-pix_fmt", "bgra", "-"]);
        let video_child = match spawn_capture(&mut vcmd) {
            Ok(c) => Arc::new(std::sync::Mutex::new(c)),
            Err(e) => {
                eprintln!("linux capture: failed to spawn video capture: {e}");
                return;
            }
        };

        // ---- audio capture process: pulse -> s16le on stdout ----
        let audio_child = if let Some(src) = &self.audio_source {
            let mut acmd = Command::new("ffmpeg");
            acmd.args(["-hide_banner", "-loglevel", "error"])
                .args(["-f", "pulse", "-i", src])
                .args(["-f", "s16le"])
                .args(["-ar", &self.sample_rate.to_string()])
                .args(["-ac", "2", "-"]);
            match spawn_capture(&mut acmd) {
                Ok(c) => Some(Arc::new(std::sync::Mutex::new(c))),
                Err(e) => {
                    eprintln!("linux capture: failed to spawn audio capture: {e}");
                    None
                }
            }
        } else {
            None
        };

        let produced = Arc::new(AtomicU64::new(0));

        // ---- video reader thread ----
        let video_thread = {
            let stop = stop.clone();
            let paused = paused.clone();
            let produced = produced.clone();
            let stats = stats.clone();
            let frame_bytes = self.frame_bytes();
            let fps = self.fps;
            let mut stdout = video_child.lock().unwrap().stdout.take().unwrap();
            std::thread::spawn(move || {
                let mut idx: u64 = 0;
                loop {
                    if stop.load(Ordering::Relaxed) {
                        break;
                    }
                    if let Some(max) = max_frames {
                        if idx >= max {
                            break;
                        }
                    }
                    let mut pixels = match pool_rx.try_recv() {
                        Ok(mut b) => {
                            b.clear();
                            b.resize(frame_bytes, 0);
                            b
                        }
                        Err(_) => {
                            stats.buffer_allocations.fetch_add(1, Ordering::Relaxed);
                            vec![0u8; frame_bytes]
                        }
                    };
                    if stdout.read_exact(&mut pixels).is_err() {
                        break; // capture process ended
                    }
                    if paused.load(Ordering::Relaxed) {
                        continue; // drain but discard (pause cuts the interval)
                    }
                    let session_ns = idx * 1_000_000_000 / fps as u64;
                    stats.video_received.fetch_add(1, Ordering::Relaxed);
                    match video_tx.try_push(VideoFrame { session_ts_ns: session_ns, pixels }) {
                        PushResult::Queued => {}
                        PushResult::DroppedFull => {
                            stats.video_dropped_full.fetch_add(1, Ordering::Relaxed);
                        }
                        PushResult::Closed => break,
                    }
                    idx += 1;
                    produced.store(idx, Ordering::Relaxed);
                }
            })
        };

        // ---- audio reader thread ----
        let audio_thread = if let Some(child) = &audio_child {
            let stop = stop.clone();
            let paused = paused.clone();
            let stats = stats.clone();
            let per_frame = (self.sample_rate / self.fps) as usize;
            let fps = self.fps;
            let mut stdout = child.lock().unwrap().stdout.take().unwrap();
            Some(std::thread::spawn(move || {
                let mut idx: u64 = 0;
                let mut bytes = vec![0u8; per_frame * 2 * 2];
                loop {
                    if stop.load(Ordering::Relaxed) {
                        break;
                    }
                    if stdout.read_exact(&mut bytes).is_err() {
                        break;
                    }
                    if paused.load(Ordering::Relaxed) {
                        idx += 1;
                        continue;
                    }
                    let mut samples = match audio_pool_rx.try_recv() {
                        Ok(b) => b,
                        Err(_) => {
                            stats.buffer_allocations.fetch_add(1, Ordering::Relaxed);
                            Vec::new()
                        }
                    };
                    samples.clear();
                    samples.resize(per_frame * 2, 0);
                    for i in 0..per_frame * 2 {
                        samples[i] = i16::from_le_bytes([bytes[i * 2], bytes[i * 2 + 1]]);
                    }
                    let session_ns = idx * 1_000_000_000 / fps as u64;
                    stats.audio_received.fetch_add(1, Ordering::Relaxed);
                    match audio_tx.try_push(AudioChunk { session_ts_ns: session_ns, samples }) {
                        PushResult::Queued => {}
                        PushResult::DroppedFull => {
                            stats.audio_dropped_full.fetch_add(1, Ordering::Relaxed);
                        }
                        PushResult::Closed => break,
                    }
                    idx += 1;
                }
            }))
        } else {
            None
        };

        // ---- supervise: wait for video thread, then kill children ----
        let _ = video_thread.join();
        if let Some(t) = audio_thread {
            // audio thread ends when its process is killed below; signal via stop
            stop.store(true, Ordering::Relaxed);
            let _ = video_child.lock().unwrap().kill();
            if let Some(c) = &audio_child {
                let _ = c.lock().unwrap().kill();
            }
            let _ = t.join();
        } else {
            let _ = video_child.lock().unwrap().kill();
        }
    }
}
