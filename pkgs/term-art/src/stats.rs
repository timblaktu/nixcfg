//! Optional frame statistics (`--stats FILE`): how long frames take, how many
//! bytes reach the terminal, and how often the terminal makes us wait. Written
//! as a short text report when the program exits.

use std::fmt::Write as _;
use std::time::{Duration, Instant};

pub struct Stats {
    start: Instant,
    target: Duration,
    intervals: Vec<f32>,
    writes: Vec<f32>,
    computes: Vec<f32>,
    bytes: u64,
    dropped: u64,
    last_frame: Option<Instant>,
}

fn pct(v: &mut [f32], p: f32) -> f32 {
    if v.is_empty() {
        return 0.0;
    }
    v.sort_by(|a, b| a.total_cmp(b));
    let i = ((v.len() - 1) as f32 * p).round() as usize;
    v[i]
}

impl Stats {
    pub fn new(target: Duration) -> Stats {
        Stats {
            start: Instant::now(),
            target,
            intervals: Vec::new(),
            writes: Vec::new(),
            computes: Vec::new(),
            bytes: 0,
            dropped: 0,
            last_frame: None,
        }
    }

    /// A frame was shown (handed to the terminal).
    pub fn frame(&mut self, now: Instant, compute: Duration, bytes: usize) {
        if let Some(prev) = self.last_frame {
            self.intervals.push((now - prev).as_secs_f32() * 1000.0);
        }
        self.last_frame = Some(now);
        self.computes.push(compute.as_secs_f32() * 1000.0);
        self.bytes += bytes as u64;
    }

    /// Time spent blocked writing one frame to the terminal.
    pub fn write(&mut self, d: Duration) {
        self.writes.push(d.as_secs_f32() * 1000.0);
    }

    /// A frame was computed but skipped because the terminal was still busy.
    pub fn dropped(&mut self) {
        self.dropped += 1;
    }

    pub fn report(mut self, label: &str) -> String {
        let secs = self.start.elapsed().as_secs_f32().max(0.001);
        let n = self.computes.len();
        let target_ms = self.target.as_secs_f32() * 1000.0;
        let stalls = self
            .intervals
            .iter()
            .filter(|&&i| i > target_ms * 2.0)
            .count();
        let mut s = String::new();
        let _ = writeln!(s, "term-art stats: {label}");
        let _ = writeln!(
            s,
            "  run {secs:.1}s  frames {n}  shown {:.1} fps  dropped {}",
            n as f32 / secs,
            self.dropped
        );
        let _ = writeln!(
            s,
            "  output {:.2} MB/s  ({:.0} KB/frame)",
            self.bytes as f32 / secs / 1e6,
            self.bytes as f32 / n.max(1) as f32 / 1e3
        );
        for (name, v) in [
            ("frame interval", &mut self.intervals),
            ("terminal write", &mut self.writes),
            ("compute", &mut self.computes),
        ] {
            let max = v.iter().cloned().fold(0.0, f32::max);
            let _ = writeln!(
                s,
                "  {name:<15} ms  p50 {:6.2}  p95 {:6.2}  p99 {:6.2}  max {:7.2}",
                pct(v, 0.5),
                pct(v, 0.95),
                pct(v, 0.99),
                max
            );
        }
        let _ = writeln!(
            s,
            "  stalls (interval > 2x {target_ms:.1} ms target): {stalls}"
        );
        s
    }
}
