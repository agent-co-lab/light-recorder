//! Timeline: converts raw source timestamps (monotonic clock, nanoseconds)
//! into session timestamps.
//!
//! Responsibilities (SPEC.md §7):
//! - session origin subtraction
//! - paused intervals are cut out (a timestamp inside a pause maps to `None`)
//! - audio clock-drift estimation/correction for long recordings

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct PauseSpan {
    start_ns: u64,
    end_ns: Option<u64>, // None while the pause is still open
}

/// Maps source-clock nanoseconds to session nanoseconds.
#[derive(Debug, Default)]
pub struct Timeline {
    origin_ns: Option<u64>,
    pauses: Vec<PauseSpan>,
}

impl Timeline {
    pub fn new() -> Self {
        Self::default()
    }

    /// Start the session at the given source timestamp.
    pub fn start(&mut self, source_ns: u64) {
        self.origin_ns = Some(source_ns);
        self.pauses.clear();
    }

    pub fn begin_pause(&mut self, source_ns: u64) {
        if self.pauses.last().map(|p| p.end_ns.is_none()) == Some(true) {
            return; // already paused
        }
        self.pauses.push(PauseSpan { start_ns: source_ns, end_ns: None });
    }

    pub fn end_pause(&mut self, source_ns: u64) {
        if let Some(p) = self.pauses.last_mut() {
            if p.end_ns.is_none() {
                p.end_ns = Some(source_ns);
            }
        }
    }

    pub fn is_paused(&self) -> bool {
        self.pauses.last().map(|p| p.end_ns.is_none()) == Some(true)
    }

    /// Total paused duration strictly before `source_ns`.
    fn paused_before(&self, source_ns: u64) -> u64 {
        let mut total = 0u64;
        for p in &self.pauses {
            if source_ns <= p.start_ns {
                break;
            }
            let end = p.end_ns.unwrap_or(source_ns);
            total += end.min(source_ns).saturating_sub(p.start_ns);
        }
        total
    }

    /// Convert a source timestamp to session time.
    /// Returns `None` when the timestamp falls inside a pause (frame must be discarded)
    /// or before the session started.
    pub fn map(&self, source_ns: u64) -> Option<u64> {
        let origin = self.origin_ns?;
        if source_ns < origin {
            return None;
        }
        for p in &self.pauses {
            if source_ns >= p.start_ns && p.end_ns.map(|e| source_ns < e).unwrap_or(true) {
                return None;
            }
        }
        Some(source_ns - origin - self.paused_before(source_ns))
    }
}

/// Estimates the true rate of an audio device clock relative to the reference
/// (monotonic) clock, from cumulative sample counts.
///
/// Long recordings (1-2h) drift: a device running at 48,010 Hz while claiming
/// 48,000 Hz accumulates ~0.75 s of error over 2 hours. The tracker estimates
/// the rate ratio so the core can resample/stretch by the measured ratio
/// instead of assuming the nominal rate (SPEC.md §7).
#[derive(Debug)]
pub struct DriftTracker {
    nominal_rate: f64,
    first_ref_ns: Option<u64>,
    first_samples: u64,
    last_ref_ns: u64,
    last_samples: u64,
}

impl DriftTracker {
    pub fn new(nominal_sample_rate: u32) -> Self {
        Self {
            nominal_rate: nominal_sample_rate as f64,
            first_ref_ns: None,
            first_samples: 0,
            last_ref_ns: 0,
            last_samples: 0,
        }
    }

    /// Feed an observation: at reference time `ref_ns`, the device had produced
    /// `cumulative_samples` samples in total.
    pub fn observe(&mut self, ref_ns: u64, cumulative_samples: u64) {
        if self.first_ref_ns.is_none() {
            self.first_ref_ns = Some(ref_ns);
            self.first_samples = cumulative_samples;
        }
        self.last_ref_ns = ref_ns;
        self.last_samples = cumulative_samples;
    }

    /// Measured device rate / nominal rate. 1.0 until enough data exists.
    pub fn rate_ratio(&self) -> f64 {
        let t0 = match self.first_ref_ns {
            Some(v) => v,
            None => return 1.0,
        };
        let dt = self.last_ref_ns.saturating_sub(t0) as f64 / 1e9;
        if dt < 1.0 {
            return 1.0; // need at least ~1 s of span for a stable estimate
        }
        let ds = self.last_samples.saturating_sub(self.first_samples) as f64;
        (ds / dt) / self.nominal_rate
    }

    /// Session-time position (ns) implied by a cumulative sample count,
    /// corrected by the measured rate ratio.
    pub fn samples_to_session_ns(&self, cumulative_samples: u64) -> u64 {
        let rel = cumulative_samples.saturating_sub(self.first_samples) as f64;
        (rel / (self.nominal_rate * self.rate_ratio()) * 1e9) as u64
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const S: u64 = 1_000_000_000;

    #[test]
    fn maps_without_pause() {
        let mut tl = Timeline::new();
        tl.start(10 * S);
        assert_eq!(tl.map(10 * S), Some(0));
        assert_eq!(tl.map(15 * S), Some(5 * S));
        assert_eq!(tl.map(9 * S), None); // before origin
    }

    #[test]
    fn pause_interval_is_cut_out() {
        let mut tl = Timeline::new();
        tl.start(0);
        tl.begin_pause(10 * S);
        tl.end_pause(14 * S);
        assert_eq!(tl.map(9 * S), Some(9 * S));
        assert_eq!(tl.map(10 * S), None); // inside pause
        assert_eq!(tl.map(12 * S), None); // inside pause
        assert_eq!(tl.map(14 * S), Some(10 * S)); // resume point continues seamlessly
        assert_eq!(tl.map(20 * S), Some(16 * S));
    }

    #[test]
    fn open_pause_maps_to_none() {
        let mut tl = Timeline::new();
        tl.start(0);
        tl.begin_pause(5 * S);
        assert!(tl.is_paused());
        assert_eq!(tl.map(6 * S), None);
        tl.end_pause(8 * S);
        assert_eq!(tl.map(8 * S), Some(5 * S));
    }

    #[test]
    fn multiple_pauses_accumulate() {
        let mut tl = Timeline::new();
        tl.start(0);
        tl.begin_pause(10 * S);
        tl.end_pause(12 * S);
        tl.begin_pause(20 * S);
        tl.end_pause(25 * S);
        assert_eq!(tl.map(30 * S), Some(23 * S)); // 30 - 2 - 5
    }

    #[test]
    fn drift_ratio_detects_fast_device() {
        // Device claims 48 kHz but actually runs 0.5% fast.
        let mut d = DriftTracker::new(48_000);
        d.observe(0, 0);
        // after 100 s of reference time it produced 100 * 48240 samples
        d.observe(100 * S, 100 * 48_240);
        let r = d.rate_ratio();
        assert!((r - 1.005).abs() < 0.0005, "ratio={r}");
        // Corrected position of the last sample must be ~100 s, not ~100.5 s.
        let pos = d.samples_to_session_ns(100 * 48_240);
        assert!((pos as i64 - 100 * S as i64).abs() < 100_000_000, "pos={pos}");
    }

    #[test]
    fn drift_ratio_needs_span() {
        let mut d = DriftTracker::new(48_000);
        d.observe(0, 0);
        d.observe(S / 2, 24_000);
        assert_eq!(d.rate_ratio(), 1.0);
    }
}
