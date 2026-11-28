//! lightrec core: platform-independent recording logic.
//!
//! Layering (SPEC.md §3):
//! - this crate = core (session state machine, timeline, bounded queues, stats)
//! - platform capture/encode live behind traits / external processes
//! - the hot path never copies pixel data more than the platform hand-off requires,
//!   and never allocates in steady state (buffer pool, SPEC.md §5).

pub mod capture;
pub mod encoder;
pub mod queue;
pub mod session;
pub mod source;
pub mod stats;
pub mod timeline;

pub use session::{Control, RecordConfig};
pub use stats::{Stats, StatsSnapshot};
pub use timeline::Timeline;
