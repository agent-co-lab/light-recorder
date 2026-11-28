//! Always-on counters (SPEC.md §8). Hot paths only do atomic increments;
//! aggregation happens on read, never on the capture/encode path.

use std::sync::atomic::{AtomicU64, Ordering};

#[derive(Default)]
pub struct Stats {
    pub video_received: AtomicU64,
    pub video_dropped_full: AtomicU64,
    pub video_encoded: AtomicU64,
    pub audio_received: AtomicU64,
    pub audio_dropped_full: AtomicU64,
    pub audio_encoded: AtomicU64,
    pub bytes_written: AtomicU64,
    pub buffer_allocations: AtomicU64,
    pub video_queue_high_water: AtomicU64,
    pub audio_queue_high_water: AtomicU64,
}

pub fn bump_max(slot: &AtomicU64, value: u64) {
    let mut cur = slot.load(Ordering::Relaxed);
    while value > cur {
        match slot.compare_exchange_weak(cur, value, Ordering::Relaxed, Ordering::Relaxed) {
            Ok(_) => break,
            Err(v) => cur = v,
        }
    }
}

#[derive(Debug, Clone, Copy, Default)]
pub struct StatsSnapshot {
    pub video_received: u64,
    pub video_dropped_full: u64,
    pub video_encoded: u64,
    pub audio_received: u64,
    pub audio_dropped_full: u64,
    pub audio_encoded: u64,
    pub bytes_written: u64,
    pub buffer_allocations: u64,
    pub video_queue_high_water: u64,
    pub audio_queue_high_water: u64,
}

impl Stats {
    pub fn snapshot(&self) -> StatsSnapshot {
        let g = |a: &AtomicU64| a.load(Ordering::Relaxed);
        StatsSnapshot {
            video_received: g(&self.video_received),
            video_dropped_full: g(&self.video_dropped_full),
            video_encoded: g(&self.video_encoded),
            audio_received: g(&self.audio_received),
            audio_dropped_full: g(&self.audio_dropped_full),
            audio_encoded: g(&self.audio_encoded),
            bytes_written: g(&self.bytes_written),
            buffer_allocations: g(&self.buffer_allocations),
            video_queue_high_water: g(&self.video_queue_high_water),
            audio_queue_high_water: g(&self.audio_queue_high_water),
        }
    }
}
