//! Synthetic (dummy) capture source for development and benchmarking.
//!
//! Generates video frames and audio from one virtual clock, so A/V are
//! inherently in sync at the source (on macOS the platform layer + Timeline
//! take this role). Sync-verification hooks are built in:
//! - at every whole second, the video flashes a white block AND the audio
//!   plays a 1 kHz beep for the first 100 ms of that second.
//! - a binary block counter in the frame encodes the session second.
//!
//! Video buffers come from a fixed pool (SPEC.md §5): in steady state the
//! source performs zero heap allocations; the pool returns buffers from the
//! encoder side through a channel.

use std::sync::atomic::AtomicBool;
use std::sync::mpsc::{Receiver, SyncSender};
use std::sync::Arc;
use std::time::{Duration, Instant};

pub struct VideoFrame {
    pub session_ts_ns: u64,
    pub pixels: Vec<u8>, // BGRA
}

pub struct AudioChunk {
    pub session_ts_ns: u64,
    pub samples: Vec<i16>, // interleaved stereo s16le layout
}

pub struct SyntheticSource {
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub sample_rate: u32,
}

impl SyntheticSource {
    fn frame_bytes(&self) -> usize {
        (self.width * self.height * 4) as usize
    }

    fn render_template(&self) -> Vec<u8> {
        // Static background: subtle vertical gradient, rendered once.
        let mut buf = vec![0u8; self.frame_bytes()];
        for y in 0..self.height {
            let v = 24 + (y * 40 / self.height.max(1)) as u8;
            for x in 0..self.width {
                let i = ((y * self.width + x) * 4) as usize;
                buf[i] = v; // B
                buf[i + 1] = v; // G
                buf[i + 2] = v; // R
                buf[i + 3] = 255; // A
            }
        }
        buf
    }

    fn draw_frame(&self, buf: &mut [u8], frame_idx: u64, session_ns: u64) {
        let w = self.width as usize;
        // moving bar (tests temporal encoding + lets a human see motion)
        let bar_x = ((frame_idx * 6) % (self.width as u64)) as usize;
        for y in 0..self.height as usize {
            for dx in 0..8 {
                let x = bar_x + dx;
                if x < w {
                    let i = (y * w + x) * 4;
                    buf[i] = 200;
                    buf[i + 1] = 200;
                    buf[i + 2] = 200;
                    buf[i + 3] = 255;
                }
            }
        }
        // second flash: white block top-left during first 100 ms of each second
        let in_second_ms = (session_ns / 1_000_000) % 1000;
        if in_second_ms < 100 {
            self.fill_block(buf, 8, 8, 48, 48, 255, 255, 255);
        }
        // binary counter of the session second: 12 blocks at top, bit set = white
        let sec = session_ns / 1_000_000_000;
        for bit in 0..12 {
            let on = (sec >> bit) & 1 == 1;
            let v = if on { 255 } else { 60 };
            self.fill_block(buf, 8 + bit * 20, 64, 16, 16, v, v, v);
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn fill_block(&self, buf: &mut [u8], x0: usize, y0: usize, bw: usize, bh: usize, b: u8, g: u8, r: u8) {
        let w = self.width as usize;
        for y in y0..(y0 + bh).min(self.height as usize) {
            for x in x0..(x0 + bw).min(w) {
                let i = (y * w + x) * 4;
                buf[i] = b;
                buf[i + 1] = g;
                buf[i + 2] = r;
                buf[i + 3] = 255;
            }
        }
    }

    fn render_audio(&self, chunk_idx: u64, out: &mut Vec<i16>) {
        // one video-frame worth of audio per chunk
        let per_frame = (self.sample_rate / self.fps) as usize;
        out.clear();
        out.resize(per_frame * 2, 0);
        // (buffer itself comes from the audio pool: no steady-state allocation)
        let chunk_start_ns = chunk_idx * 1_000_000_000 / self.fps as u64;
        for n in 0..per_frame {
            let t_ns = chunk_start_ns + (n as u64) * 1_000_000_000 / self.sample_rate as u64;
            let in_second_ms = (t_ns / 1_000_000) % 1000;
            let t = t_ns as f64 / 1e9;
            let s = if in_second_ms < 100 {
                (2.0 * std::f64::consts::PI * 1000.0 * t).sin() * 0.5 // beep at second boundary
            } else {
                (2.0 * std::f64::consts::PI * 220.0 * t).sin() * 0.05 // quiet bed tone
            };
            let v = (s * i16::MAX as f64) as i16;
            out[n * 2] = v;
            out[n * 2 + 1] = v;
        }
    }

    /// Run the source until `stop` is set or `max_frames` frames were produced.
    /// Pacing: `speed = 1.0` is real time; higher values run the virtual clock
    /// faster than wall time (benchmark mode). Frame timestamps always follow
    /// the virtual (session) clock, never the wall clock.
    #[allow(clippy::too_many_arguments)]
    pub fn run(
        &self,
        stop: Arc<AtomicBool>,
        paused: Arc<AtomicBool>,
        speed: f64,
        lossless: bool,
        max_frames: Option<u64>,
        video_tx: crate::queue::BoundedSender<VideoFrame>,
        audio_tx: crate::queue::BoundedSender<AudioChunk>,
        pool_rx: Receiver<Vec<u8>>,
        audio_pool_rx: Receiver<Vec<i16>>,
        stats: Arc<crate::stats::Stats>,
    ) {
        use std::sync::atomic::Ordering as O;
        let template = self.render_template();
        let mut next_deadline = Instant::now();
        let mut frame_idx: u64 = 0; // counts only produced (non-paused) frames
        let frame_dur = Duration::from_secs_f64(1.0 / (self.fps as f64 * speed));

        while !stop.load(O::Relaxed) {
            if let Some(max) = max_frames {
                if frame_idx >= max {
                    break;
                }
            }
            if paused.load(O::Relaxed) {
                // Paused: produce nothing. Virtual clock stands still, which is
                // exactly the Timeline semantics (pause interval is cut out).
                std::thread::sleep(Duration::from_millis(5));
                continue;
            }
            let session_ns = frame_idx * 1_000_000_000 / self.fps as u64;

            // video: take a pooled buffer (allocate only when pool is empty)
            let mut pixels = match pool_rx.try_recv() {
                Ok(mut b) => {
                    b.clear();
                    b.resize(self.frame_bytes(), 0);
                    b
                }
                Err(_) => {
                    stats.buffer_allocations.fetch_add(1, O::Relaxed);
                    vec![0u8; self.frame_bytes()]
                }
            };
            pixels.copy_from_slice(&template);
            self.draw_frame(&mut pixels, frame_idx, session_ns);
            stats.video_received.fetch_add(1, O::Relaxed);
            if lossless {
                if !video_tx.push_blocking(VideoFrame { session_ts_ns: session_ns, pixels }) {
                    break;
                }
            } else {
                match video_tx.try_push(VideoFrame { session_ts_ns: session_ns, pixels }) {
                    crate::queue::PushResult::Queued => {}
                    crate::queue::PushResult::DroppedFull => {
                        stats.video_dropped_full.fetch_add(1, O::Relaxed);
                    }
                    crate::queue::PushResult::Closed => break,
                }
            }

            // audio chunk aligned to the same virtual instant (pooled buffer)
            let mut audio_buf = match audio_pool_rx.try_recv() {
                Ok(b) => b,
                Err(_) => {
                    stats.buffer_allocations.fetch_add(1, O::Relaxed);
                    Vec::new()
                }
            };
            self.render_audio(frame_idx, &mut audio_buf);
            stats.audio_received.fetch_add(1, O::Relaxed);
            if lossless {
                if !audio_tx.push_blocking(AudioChunk { session_ts_ns: session_ns, samples: audio_buf }) {
                    break;
                }
            } else {
                match audio_tx.try_push(AudioChunk { session_ts_ns: session_ns, samples: audio_buf }) {
                    crate::queue::PushResult::Queued => {}
                    crate::queue::PushResult::DroppedFull => {
                        stats.audio_dropped_full.fetch_add(1, O::Relaxed);
                    }
                    crate::queue::PushResult::Closed => break,
                }
            }

            frame_idx += 1;

            // pacing: incremental deadline. If we fell far behind (e.g. after
            // a pause), the deadline resets to now - the virtual clock must
            // NOT try to "catch up" by bursting frames into the bounded queue.
            if speed <= 1000.0 {
                next_deadline += frame_dur;
                let now = Instant::now();
                if next_deadline > now {
                    std::thread::sleep(next_deadline - now);
                } else if now - next_deadline > frame_dur * 2 {
                    next_deadline = now;
                }
            }
        }
        // keep SyncSender types referenced for future platform sources
        let _ = std::marker::PhantomData::<SyncSender<()>>;
    }
}
