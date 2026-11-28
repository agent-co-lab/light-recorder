use std::io::Write as _;
use std::path::PathBuf;
use std::process::ExitCode;
use std::sync::atomic::Ordering;
use std::time::Duration;

use lightrec::session::{run_record, Control, RecordConfig};

fn get(args: &[String], key: &str) -> Option<String> {
    args.windows(2).find(|w| w[0] == key).map(|w| w[1].clone())
}

fn getf(args: &[String], key: &str, default: f64) -> f64 {
    get(args, key).and_then(|v| v.parse().ok()).unwrap_or(default)
}

fn getu(args: &[String], key: &str, default: u32) -> u32 {
    get(args, key).and_then(|v| v.parse().ok()).unwrap_or(default)
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let mode = args.first().cloned().unwrap_or_else(|| "record".to_string());
    if mode == "remux" {
        // lightrec remux --in FRAG.mp4 --out STANDARD.mp4
        let input = match get(&args, "--in") {
            Some(p) => PathBuf::from(p),
            None => {
                eprintln!("usage: lightrec remux --in FRAG.mp4 --out STANDARD.mp4");
                return ExitCode::from(2);
            }
        };
        let output = PathBuf::from(
            get(&args, "--out").unwrap_or_else(|| "remuxed.mp4".to_string()),
        );
        let in_bytes = std::fs::metadata(&input).map(|m| m.len()).unwrap_or(0);
        return match lightrec::encoder::remux(&input, &output) {
            Ok(elapsed) => {
                let out_bytes = std::fs::metadata(&output).map(|m| m.len()).unwrap_or(0);
                println!("remux_in={}", input.display());
                println!("remux_out={}", output.display());
                println!("remux_seconds={:.3}", elapsed.as_secs_f64());
                println!("in_bytes={in_bytes}");
                println!("out_bytes={out_bytes}");
                ExitCode::SUCCESS
            }
            Err(e) => {
                eprintln!("error: {e}");
                ExitCode::from(1)
            }
        };
    }
    if mode != "record" && mode != "bench" {
        eprintln!("usage: lightrec <record|bench|remux> --out FILE --seconds N [options]");
        return ExitCode::from(2);
    }
    let bench = mode == "bench";

    let mut cfg = RecordConfig::default();
    cfg.out = PathBuf::from(get(&args, "--out").unwrap_or_else(|| "recording.mp4".to_string()));
    cfg.virtual_seconds = getf(&args, "--seconds", if bench { 7200.0 } else { 10.0 });
    cfg.speed = getf(&args, "--speed", if bench { 100_000.0 } else { 1.0 });
    cfg.width = getu(&args, "--width", if bench { 320 } else { 640 });
    cfg.height = getu(&args, "--height", if bench { 180 } else { 360 });
    cfg.fps = getu(&args, "--fps", 30);
    cfg.preset = get(&args, "--preset").unwrap_or_else(|| if bench { "ultrafast".into() } else { "veryfast".into() });
    cfg.crf = getu(&args, "--crf", 23);
    cfg.slow_video_write_ms = getu(&args, "--slow-video-ms", 0) as u64;
    if let Some(v) = get(&args, "--video-queue").and_then(|v| v.parse().ok()) {
        cfg.video_queue_capacity = v;
    }

    if get(&args, "--source").as_deref() == Some("linux") {
        cfg.source = lightrec::session::SourceKind::LinuxCapture {
            display: get(&args, "--display").unwrap_or_else(|| ":0".to_string()),
            audio_source: get(&args, "--audio-source"),
        };
    }

    let control = Control::new();

    // optional scheduled pause (real-time mode): --pause-at SEC --pause-for SEC
    if let (Some(at), Some(dur)) = (get(&args, "--pause-at"), get(&args, "--pause-for")) {
        let at: f64 = at.parse().unwrap_or(0.0);
        let dur: f64 = dur.parse().unwrap_or(0.0);
        let c = control.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_secs_f64(at));
            c.paused.store(true, Ordering::Relaxed);
            std::thread::sleep(Duration::from_secs_f64(dur));
            c.paused.store(false, Ordering::Relaxed);
        });
    }

    // optional wall-clock stop for open-ended runs: --wall-stop SEC
    if let Some(ws) = get(&args, "--wall-stop") {
        let ws: f64 = ws.parse().unwrap_or(0.0);
        let c = control.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_secs_f64(ws));
            c.stop.store(true, Ordering::Relaxed);
        });
    }

    let report = match run_record(cfg, control) {
        Ok(r) => r,
        Err(e) => {
            eprintln!("error: {e}");
            return ExitCode::from(1);
        }
    };

    let s = &report.stats;
    let rss_max = report.rss_samples.iter().map(|(_, v)| *v).max().unwrap_or(0);
    let rss_first = report.rss_samples.first().map(|(_, v)| *v).unwrap_or(0);
    let rss_last = report.rss_samples.last().map(|(_, v)| *v).unwrap_or(0);
    println!("success={}", report.success);
    println!("out={}", report.out.display());
    println!("file_bytes={}", report.file_bytes);
    println!("wall_seconds={:.3}", report.wall_duration.as_secs_f64());
    println!("finalize_seconds={:.3}", report.finalize_duration.as_secs_f64());
    println!("frames_expected={}", report.frames_expected);
    println!("video_received={}", s.video_received);
    println!("video_encoded={}", s.video_encoded);
    println!("video_dropped_full={}", s.video_dropped_full);
    println!("audio_received={}", s.audio_received);
    println!("audio_encoded={}", s.audio_encoded);
    println!("audio_dropped_full={}", s.audio_dropped_full);
    println!("buffer_allocations={}", s.buffer_allocations);
    println!("video_queue_high_water={}", report.video_queue_high_water);
    println!("audio_queue_high_water={}", report.audio_queue_high_water);
    println!("rss_first_mb={:.1}", rss_first as f64 / 1e6);
    println!("rss_last_mb={:.1}", rss_last as f64 / 1e6);
    println!("rss_max_mb={:.1}", rss_max as f64 / 1e6);

    if let Some(csv) = get(&args, "--rss-csv") {
        if let Ok(mut f) = std::fs::File::create(&csv) {
            let _ = writeln!(f, "elapsed_ms,rss_bytes");
            for (t, v) in &report.rss_samples {
                let _ = writeln!(f, "{t},{v}");
            }
        }
    }

    if report.success {
        ExitCode::SUCCESS
    } else {
        ExitCode::from(1)
    }
}
