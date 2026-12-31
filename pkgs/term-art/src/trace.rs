//! Optional per-frame timeline (`--trace FILE`): every compute, render, write
//! and dropped frame as a Chrome trace event (open in https://ui.perfetto.dev).
//! Timestamps are wall-clock microseconds since the Unix epoch, so traces from
//! several instances, and `strace -ttt` output, line up on one clock.

use std::fmt::Write as _;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

pub struct Trace {
    epoch: Instant,
    epoch_us: u64,
    pid: u32,
    events: String,
}

impl Trace {
    pub fn new() -> Trace {
        let epoch = Instant::now();
        let epoch_us = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map(|d| d.as_micros() as u64)
            .unwrap_or(0);
        Trace {
            epoch,
            epoch_us,
            pid: std::process::id(),
            events: String::with_capacity(1 << 20),
        }
    }

    fn us(&self, t: Instant) -> u64 {
        self.epoch_us + t.saturating_duration_since(self.epoch).as_micros() as u64
    }

    /// A span from `a` to `b` on thread `tid` (1 = main loop, 2 = writer).
    pub fn span(&mut self, name: &str, tid: u32, a: Instant, b: Instant, bytes: Option<usize>) {
        let (ts, dur) = (self.us(a), b.saturating_duration_since(a).as_micros());
        let args = bytes.map_or(String::new(), |n| format!(r#","args":{{"bytes":{n}}}"#));
        let _ = write!(
            self.events,
            r#"{{"name":"{name}","ph":"X","pid":{},"tid":{tid},"ts":{ts},"dur":{dur}{args}}},"#,
            self.pid
        );
        self.events.push('\n');
    }

    /// A point event, e.g. a frame skipped because the writer was busy.
    pub fn instant(&mut self, name: &str, tid: u32, t: Instant) {
        let ts = self.us(t);
        let _ = write!(
            self.events,
            r#"{{"name":"{name}","ph":"i","s":"t","pid":{},"tid":{tid},"ts":{ts}}},"#,
            self.pid
        );
        self.events.push('\n');
    }

    pub fn finish(mut self, label: &str) -> String {
        let _ = write!(
            self.events,
            r#"{{"name":"process_name","ph":"M","pid":{},"args":{{"name":"{label}"}}}}"#,
            self.pid
        );
        format!("{{\"traceEvents\":[\n{}\n]}}\n", self.events)
    }
}
