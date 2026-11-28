//! ffmpeg-backed encoder/muxer for the Linux prototype.
//!
//! In production on macOS this role is VideoToolbox + the core Muxer writing
//! fragmented MP4 directly (SPEC.md §6). For the prototype, ffmpeg receives
//! raw video/audio over two FIFOs and writes the same fMP4 layout:
//!   -movflags frag_keyframe+empty_moov+default_base_moof, 1 s fragments.
//! Because muxing happens *during* recording, finalization at stop is just
//! "close inputs, let the muxer flush the last fragment" — O(1) in the
//! recording length, which is the property §9 verifies.

use std::fs::File;
use std::io;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::Instant;

/// Post-conversion ("remux"): fragmented MP4 -> regular MP4 by stream copy
/// (SPEC.md §6 escape hatch, ADR-0003). No re-encode: packets are copied and
/// the index is rebuilt with moov at the front (+faststart), so the cost is
/// sequential disk IO only and memory stays at ffmpeg's small IO buffers.
/// This is a separate, manually invoked operation — never part of recording.
pub fn remux(input: &Path, output: &Path) -> io::Result<std::time::Duration> {
    let started = Instant::now();
    let status = Command::new("ffmpeg")
        .args(["-hide_banner", "-loglevel", "error", "-y", "-i"])
        .arg(input)
        .args(["-map", "0", "-c", "copy", "-movflags", "+faststart"])
        .arg(output)
        .status()?;
    if status.success() {
        Ok(started.elapsed())
    } else {
        Err(io::Error::new(
            io::ErrorKind::Other,
            format!("ffmpeg remux failed with status {status}"),
        ))
    }
}

pub struct FfmpegEncoder {
    child: Child,
    dir: PathBuf,
    pub video_fifo: PathBuf,
    pub audio_fifo: PathBuf,
}

pub struct EncoderConfig {
    pub width: u32,
    pub height: u32,
    pub fps: u32,
    pub sample_rate: u32,
    pub preset: String,
    pub crf: u32,
    pub audio_bitrate: String,
    pub audio_enabled: bool,
}

fn mkfifo(path: &Path) -> io::Result<()> {
    let st = Command::new("mkfifo").arg(path).status()?;
    if st.success() {
        Ok(())
    } else {
        Err(io::Error::new(io::ErrorKind::Other, format!("mkfifo failed for {}", path.display())))
    }
}

impl FfmpegEncoder {
    pub fn spawn(cfg: &EncoderConfig, out: &Path) -> io::Result<Self> {
        let dir = std::env::temp_dir().join(format!("lightrec-{}-{}", std::process::id(), std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0)));
        std::fs::create_dir_all(&dir)?;
        let video_fifo = dir.join("video.fifo");
        let audio_fifo = dir.join("audio.fifo");
        mkfifo(&video_fifo)?;
        if cfg.audio_enabled {
            mkfifo(&audio_fifo)?;
        }

        let gop = cfg.fps.to_string();
        let mut cmd = Command::new("ffmpeg");
        cmd.args(["-y", "-hide_banner", "-loglevel", "error"])
            // raw inputs need no probing; skip it to cut startup latency
            // (startup latency directly causes start-of-recording frame drops)
            .args(["-probesize", "32", "-analyzeduration", "0"])
            .args(["-f", "rawvideo", "-pix_fmt", "bgra"])
            .args(["-s", &format!("{}x{}", cfg.width, cfg.height)])
            .args(["-r", &cfg.fps.to_string()])
            .args(["-i", video_fifo.to_str().unwrap()]);
        if cfg.audio_enabled {
            cmd.args(["-f", "s16le"])
                .args(["-ar", &cfg.sample_rate.to_string()])
                .args(["-ac", "2"])
                .args(["-i", audio_fifo.to_str().unwrap()]);
        }
        cmd.args(["-c:v", "libx264", "-preset", &cfg.preset])
            .args(["-crf", &cfg.crf.to_string()])
            .args(["-pix_fmt", "yuv420p"])
            .args(["-g", &gop, "-keyint_min", &gop, "-sc_threshold", "0"]);
        if cfg.audio_enabled {
            cmd.args(["-c:a", "aac", "-b:a", &cfg.audio_bitrate]);
        }
        // fragmented MP4: self-contained 1s fragments, index up front
        cmd.args(["-movflags", "frag_keyframe+empty_moov+default_base_moof"])
            .args(["-frag_duration", "1000000"])
            .arg(out)
            .stdin(Stdio::null())
            .stderr(Stdio::inherit());
        let child = cmd.spawn()?;
        Ok(Self { child, dir, video_fifo, audio_fifo })
    }

    /// Open the video FIFO for writing (blocks until ffmpeg opens its side).
    pub fn open_video(&self) -> io::Result<File> {
        File::create(&self.video_fifo)
    }

    pub fn open_audio(&self) -> io::Result<File> {
        File::create(&self.audio_fifo)
    }

    /// Wait for ffmpeg to finish after both FIFOs were closed.
    /// Returns (finalize duration, success).
    pub fn finish(mut self) -> (std::time::Duration, bool) {
        let t0 = Instant::now();
        let status = self.child.wait();
        let dur = t0.elapsed();
        let _ = std::fs::remove_dir_all(&self.dir);
        (dur, status.map(|s| s.success()).unwrap_or(false))
    }
}
