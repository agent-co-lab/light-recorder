//! Recording session: state machine + thread orchestration.
//!
//! Threads (SPEC.md §4): source -> bounded queues -> writer threads ->
//! encoder process. The session owns all of them and guarantees the
//! finalize-at-stop path is O(1): inputs close, the muxer flushes its last
//! fragment, done. Nothing is re-encoded or copied at stop time.

use std::io::Write;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use crate::encoder::{EncoderConfig, FfmpegEncoder};
use crate::queue::bounded;
use crate::source::SyntheticSource;
use crate::stats::{Stats, StatsSnapshot};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum State {
    Idle,
    Recording,
    Paused,
    Stopping,
    Done,
    Failed,
}

#[derive(Debug)]
pub struct StateMachine {
    pub state: State,
}

impl StateMachine {
    pub fn new() -> Self {
        Self { state: State::Idle }
    }

    pub fn transition(&mut self, to: State) -> Result<(), String> {
        let ok = matches!(
            (self.state, to),
            (State::Idle, State::Recording)
                | (State::Recording, State::Paused)
                | (State::Paused, State::Recording)
                | (State::Recording, State::Stopping)
                | (State::Paused, State::Stopping)
                | (State::Stopping, State::Done)
                | (State::Stopping, State::Failed)
        );
        if ok {
            self.state = to;
            Ok(())
        } else {
            Err(format!("invalid transition {:?} -> {:?}", self.state, to))
        }
    }
}

impl Default for StateMachine {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Clone)]
pub struct Control {
    pub stop: Arc<AtomicBool>,
    pub paused: Arc<AtomicBool>,
}

impl Control {
    pub fn new() -> Self {
        Self { stop: Arc::new(AtomicBool::new(false)), paused: Arc::new(AtomicBool::new(false)) }
    }
}

impl Default for Control {
    fn default() -> Self {
        Self::new()
    }
}

#[derive(Clone)]
pub enum SourceKind {
    Synthetic,
    LinuxCapture { display: String, audio_source: Option<String> },
}

pub struct RecordConfig {
    pub source: SourceKind,
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub sample_rate: u32,
    pub out: PathBuf,
    /// Length of the recording on the *virtual* (session) clock.
    pub virtual_seconds: f64,
    /// 1.0 = real time. Higher = benchmark mode (virtual clock runs faster).
    pub speed: f64,
    pub video_queue_capacity: usize,
    pub audio_queue_capacity: usize,
    pub preset: String,
    pub crf: u32,
    /// Test hook: artificially slow the video writer (simulates encoder stall)
    /// to verify the drop policy (SPEC.md §9).
    pub slow_video_write_ms: u64,
}

impl Default for RecordConfig {
    fn default() -> Self {
        Self {
            source: SourceKind::Synthetic,
            width: 640,
            height: 360,
            fps: 30,
            sample_rate: 48_000,
            out: PathBuf::from("recording.mp4"),
            virtual_seconds: 10.0,
            speed: 1.0,
            video_queue_capacity: 3,
            audio_queue_capacity: 64,
            preset: "veryfast".to_string(),
            crf: 23,
            slow_video_write_ms: 0,
        }
    }
}

pub struct Report {
    pub stats: StatsSnapshot,
    pub finalize_duration: Duration,
    pub wall_duration: Duration,
    pub frames_expected: u64,
    pub success: bool,
    pub out: PathBuf,
    pub file_bytes: u64,
    pub rss_samples: Vec<(u64, u64)>, // (elapsed ms, resident bytes)
    pub video_queue_high_water: u64,
    pub audio_queue_high_water: u64,
}

fn read_rss_bytes() -> u64 {
    // /proc/self/statm: field 2 = resident pages
    if let Ok(s) = std::fs::read_to_string("/proc/self/statm") {
        let mut it = s.split_whitespace();
        let _ = it.next();
        if let Some(pages) = it.next().and_then(|v| v.parse::<u64>().ok()) {
            return pages * 4096;
        }
    }
    0
}

pub fn run_record(cfg: RecordConfig, control: Control) -> std::io::Result<Report> {
    let wall0 = Instant::now();
    let stats = Arc::new(Stats::default());
    let mut machine = StateMachine::new();
    machine.transition(State::Recording).map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e))?;

    let audio_enabled = match &cfg.source {
        SourceKind::Synthetic => true,
        SourceKind::LinuxCapture { audio_source, .. } => audio_source.is_some(),
    };
    let enc = FfmpegEncoder::spawn(
        &EncoderConfig {
            width: cfg.width,
            height: cfg.height,
            fps: cfg.fps,
            sample_rate: cfg.sample_rate,
            preset: cfg.preset.clone(),
            crf: cfg.crf,
            audio_bitrate: "128k".to_string(),
            audio_enabled,
        },
        &cfg.out,
    )?;
    let enc = Arc::new(enc);

    let (video_tx, video_rx) = bounded::<crate::source::VideoFrame>(cfg.video_queue_capacity);
    let (audio_tx, audio_rx) = bounded::<crate::source::AudioChunk>(cfg.audio_queue_capacity);
    let video_tx_probe = video_tx.clone();
    let audio_tx_probe = audio_tx.clone();

    // buffer pools (SPEC.md §5): preallocated, returned by the writers
    let (pool_tx, pool_rx) = std::sync::mpsc::channel::<Vec<u8>>();
    for _ in 0..(cfg.video_queue_capacity + 4) {
        let _ = pool_tx.send(vec![0u8; (cfg.width * cfg.height * 4) as usize]);
    }
    let (apool_tx, apool_rx) = std::sync::mpsc::channel::<Vec<i16>>();
    for _ in 0..16 {
        let _ = apool_tx.send(Vec::with_capacity(4096));
    }

    // RSS sampler
    let rss_stop = Arc::new(AtomicBool::new(false));
    let rss_thread = {
        let rss_stop = rss_stop.clone();
        std::thread::spawn(move || {
            let mut samples = Vec::new();
            let t0 = Instant::now();
            while !rss_stop.load(Ordering::Relaxed) {
                samples.push((t0.elapsed().as_millis() as u64, read_rss_bytes()));
                std::thread::sleep(Duration::from_millis(200));
            }
            samples
        })
    };

    // video writer thread
    let video_writer = {
        let enc = enc.clone();
        let stats = stats.clone();
        let pool_tx = pool_tx.clone();
        let slow = cfg.slow_video_write_ms;
        std::thread::spawn(move || -> std::io::Result<()> {
            let mut f = enc.open_video()?;
            while let Some(frame) = video_rx.recv() {
                if slow > 0 {
                    std::thread::sleep(Duration::from_millis(slow));
                }
                f.write_all(&frame.pixels)?;
                stats.video_encoded.fetch_add(1, Ordering::Relaxed);
                stats.bytes_written.fetch_add(frame.pixels.len() as u64, Ordering::Relaxed);
                let _ = pool_tx.send(frame.pixels); // return buffer to the pool
            }
            drop(f); // close FIFO -> ffmpeg sees EOF on video
            Ok(())
        })
    };

    // audio writer thread (only when the source provides audio; an encoder
    // waiting forever on a silent audio input would stall the video path)
    let audio_writer = if audio_enabled {
        let enc = enc.clone();
        let stats = stats.clone();
        Some(std::thread::spawn(move || -> std::io::Result<()> {
            let mut f = enc.open_audio()?;
            let mut bytes: Vec<u8> = Vec::new();
            while let Some(chunk) = audio_rx.recv() {
                bytes.clear();
                bytes.resize(chunk.samples.len() * 2, 0);
                for (i, s) in chunk.samples.iter().enumerate() {
                    bytes[i * 2..i * 2 + 2].copy_from_slice(&s.to_le_bytes());
                }
                f.write_all(&bytes)?;
                stats.audio_encoded.fetch_add(1, Ordering::Relaxed);
                stats.bytes_written.fetch_add(bytes.len() as u64, Ordering::Relaxed);
                let _ = apool_tx.send(chunk.samples); // return buffer to the pool
            }
            drop(f);
            Ok(())
        }))
    } else {
        None
    };

    // pre-roll: give the encoder process a moment to open inputs and init
    // before the first frame arrives (otherwise the bounded queue fills
    // during encoder startup and the first frames drop - measured 8/300).
    std::thread::sleep(Duration::from_millis(400));

    // source thread
    let frames_expected = (cfg.virtual_seconds * cfg.fps as f64) as u64;
    let source_thread = {
        let stats = stats.clone();
        let control = control.clone();
        let source_kind = cfg.source.clone();
        let (w, h, fps, sr, speed) = (cfg.width, cfg.height, cfg.fps, cfg.sample_rate, cfg.speed);
        std::thread::spawn(move || match source_kind {
            SourceKind::Synthetic => {
                let src = SyntheticSource { width: w, height: h, fps, sample_rate: sr };
                src.run(
                    control.stop,
                    control.paused,
                    speed,
                    speed > 1000.0, // benchmark mode: lossless fast-forward
                    Some(frames_expected),
                    video_tx,
                    audio_tx,
                    pool_rx,
                    apool_rx,
                    stats,
                );
            }
            SourceKind::LinuxCapture { display, audio_source } => {
                let cap = crate::capture::LinuxCaptureSource {
                    display,
                    width: w,
                    height: h,
                    fps,
                    sample_rate: sr,
                    audio_source,
                };
                cap.run(
                    control.stop,
                    control.paused,
                    Some(frames_expected),
                    video_tx,
                    audio_tx,
                    pool_rx,
                    apool_rx,
                    stats,
                );
            }
        })
    };

    let _ = source_thread.join();
    // capture queue high-water marks before closing the queues
    let video_hw = video_tx_probe.high_water();
    let audio_hw = audio_tx_probe.high_water();
    // close the queues: dropping the probe senders lets the writers drain & exit
    drop(video_tx_probe);
    drop(audio_tx_probe);
    let vw = video_writer.join();
    let aw = audio_writer.map(|h| h.join());

    machine.transition(State::Stopping).map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e))?;
    let enc = Arc::try_unwrap(enc).map_err(|_| std::io::Error::new(std::io::ErrorKind::Other, "encoder still referenced"))?;
    let (finalize, ok) = enc.finish();
    let vw_ok = matches!(&vw, Ok(Ok(())));
    let aw_ok = match &aw {
        None => true,
        Some(Ok(Ok(()))) => true,
        _ => false,
    };
    let success = ok && vw_ok && aw_ok;
    machine.transition(if success { State::Done } else { State::Failed }).map_err(|e| std::io::Error::new(std::io::ErrorKind::Other, e))?;

    rss_stop.store(true, Ordering::Relaxed);
    let rss_samples = rss_thread.join().unwrap_or_default();

    let mut snap = stats.snapshot();
    snap.video_queue_high_water = video_hw;
    snap.audio_queue_high_water = audio_hw;

    Ok(Report {
        stats: snap,
        finalize_duration: finalize,
        wall_duration: wall0.elapsed(),
        frames_expected,
        success,
        file_bytes: std::fs::metadata(&cfg.out).map(|m| m.len()).unwrap_or(0),
        out: cfg.out.clone(),
        rss_samples,
        video_queue_high_water: snap.video_queue_high_water,
        audio_queue_high_water: snap.audio_queue_high_water,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn state_machine_happy_path() {
        let mut m = StateMachine::new();
        assert!(m.transition(State::Recording).is_ok());
        assert!(m.transition(State::Paused).is_ok());
        assert!(m.transition(State::Recording).is_ok());
        assert!(m.transition(State::Stopping).is_ok());
        assert!(m.transition(State::Done).is_ok());
    }

    #[test]
    fn state_machine_rejects_skips() {
        let mut m = StateMachine::new();
        assert!(m.transition(State::Done).is_err());
        assert!(m.transition(State::Paused).is_err());
        let _ = crate::queue::PushResult::Queued;
    }
}
