//! Bounded producer queue on top of std::sync::mpsc::sync_channel.
//!
//! Policy (SPEC.md §5): the queue NEVER grows past its bound to "ride out"
//! an encoder stall. When full, `try_push` drops the item and counts it.
//! Memory stays flat; quality degrades visibly (counted), never silently.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::mpsc::{Receiver, SyncSender, TrySendError};
use std::sync::Arc;

struct Shared {
    depth: AtomicU64,
    high_water: AtomicU64,
}

pub struct BoundedSender<T> {
    tx: SyncSender<T>,
    shared: Arc<Shared>,
}

pub struct BoundedReceiver<T> {
    rx: Receiver<T>,
    shared: Arc<Shared>,
}

pub fn bounded<T>(capacity: usize) -> (BoundedSender<T>, BoundedReceiver<T>) {
    let (tx, rx) = std::sync::mpsc::sync_channel(capacity);
    let shared = Arc::new(Shared { depth: AtomicU64::new(0), high_water: AtomicU64::new(0) });
    (
        BoundedSender { tx, shared: shared.clone() },
        BoundedReceiver { rx, shared },
    )
}

impl<T> Clone for BoundedSender<T> {
    fn clone(&self) -> Self {
        Self { tx: self.tx.clone(), shared: self.shared.clone() }
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum PushResult {
    Queued,
    DroppedFull,
    Closed,
}

impl<T> BoundedSender<T> {
    /// Non-blocking push. Returns `DroppedFull` instead of waiting when the
    /// queue is at capacity (backpressure policy: protect memory, drop video).
    pub fn try_push(&self, item: T) -> PushResult {
        match self.tx.try_send(item) {
            Ok(()) => {
                let d = self.shared.depth.fetch_add(1, Ordering::Relaxed) + 1;
                crate::stats::bump_max(&self.shared.high_water, d);
                PushResult::Queued
            }
            Err(TrySendError::Full(_)) => PushResult::DroppedFull,
            Err(TrySendError::Disconnected(_)) => PushResult::Closed,
        }
    }

    /// Blocking push, used by benchmark mode only: the virtual clock advances
    /// at the encoder's pace so a fast-forward run stays lossless. Real-time
    /// capture must never use this (it would break the flat-memory policy if
    /// the producer outruns the consumer while blocked upstream).
    pub fn push_blocking(&self, item: T) -> bool {
        match self.tx.send(item) {
            Ok(()) => {
                let d = self.shared.depth.fetch_add(1, Ordering::Relaxed) + 1;
                crate::stats::bump_max(&self.shared.high_water, d);
                true
            }
            Err(_) => false,
        }
    }

    pub fn depth(&self) -> u64 {
        self.shared.depth.load(Ordering::Relaxed)
    }

    pub fn high_water(&self) -> u64 {
        self.shared.high_water.load(Ordering::Relaxed)
    }
}

impl<T> BoundedReceiver<T> {
    pub fn recv(&self) -> Option<T> {
        match self.rx.recv() {
            Ok(v) => {
                self.shared.depth.fetch_sub(1, Ordering::Relaxed);
                Some(v)
            }
            Err(_) => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn drops_when_full_and_counts_depth() {
        let (tx, rx) = bounded::<u32>(2);
        assert_eq!(tx.try_push(1), PushResult::Queued);
        assert_eq!(tx.try_push(2), PushResult::Queued);
        assert_eq!(tx.try_push(3), PushResult::DroppedFull);
        assert_eq!(tx.high_water(), 2);
        assert_eq!(rx.recv(), Some(1));
        assert_eq!(tx.try_push(4), PushResult::Queued);
        assert_eq!(rx.recv(), Some(2));
        assert_eq!(rx.recv(), Some(4));
    }
}
