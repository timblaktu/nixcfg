//! Terminal setup/teardown, a diffing renderer that only emits cells that
//! visibly changed since the last frame, and a writer thread so a slow
//! terminal never stalls the animation clock.

use std::io::{self, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use crossterm::{cursor, execute, terminal};

use crate::canvas::{Canvas, Cell, Rgb, HALF};

fn enter() -> io::Result<()> {
    terminal::enable_raw_mode()?;
    execute!(
        io::stdout(),
        terminal::EnterAlternateScreen,
        cursor::Hide,
        terminal::DisableLineWrap,
        terminal::Clear(terminal::ClearType::All)
    )
}

fn leave() {
    let mut o = io::stdout();
    let _ = o.write_all(b"\x1b[?2026l\x1b[0m");
    let _ = execute!(
        o,
        terminal::EnableLineWrap,
        cursor::Show,
        terminal::LeaveAlternateScreen
    );
    let _ = terminal::disable_raw_mode();
}

/// Owns the pane while alive: raw mode, alternate screen, hidden cursor.
/// Restores everything on drop and on panic.
pub struct Guard;

impl Guard {
    pub fn new() -> io::Result<Guard> {
        let prev = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            leave();
            prev(info);
        }));
        if let Err(e) = enter() {
            leave();
            return Err(e);
        }
        Ok(Guard)
    }
}

impl Drop for Guard {
    fn drop(&mut self) {
        leave();
    }
}

/// Canonical form so visually identical cells compare equal.
#[inline]
fn norm(mut c: Cell) -> Cell {
    if c.ch == HALF && c.fg == c.bg {
        c.ch = ' ';
    }
    if c.ch == ' ' {
        c.fg = c.bg;
    }
    c
}

/// True when `a` (on screen) and `b` (wanted) look the same within `tol`
/// per color channel. The screen never drifts more than `tol` from the
/// wanted image, because `prev` only changes when a cell is actually sent.
#[inline]
fn close(a: Cell, b: Cell, tol: u8) -> bool {
    if a.ch != b.ch {
        return false;
    }
    let near = |x: Rgb, y: Rgb| {
        x.0.abs_diff(y.0) <= tol && x.1.abs_diff(y.1) <= tol && x.2.abs_diff(y.2) <= tol
    };
    near(a.bg, b.bg) && (a.ch == ' ' || near(a.fg, b.fg))
}

pub struct Renderer {
    prev: Vec<Cell>,
    w: usize,
}

impl Renderer {
    pub fn new() -> Renderer {
        Renderer {
            prev: Vec::new(),
            w: 0,
        }
    }

    /// Force a full redraw on the next frame (after a resize).
    pub fn invalidate(&mut self) {
        self.prev.clear();
    }

    /// Append the escape sequences that turn the last sent frame into `c`
    /// to `out`. Cells within `tol` of what is on screen are skipped.
    pub fn render(&mut self, c: &Canvas, tol: u8, out: &mut Vec<u8>) -> io::Result<()> {
        let full = self.prev.len() != c.cells.len() || self.w != c.w;
        out.clear();
        // Synchronized output: the terminal (and tmux 3.4+) paints the frame
        // atomically, which avoids tearing. Ignored where unsupported.
        out.extend_from_slice(b"\x1b[?2026h");
        if full {
            out.extend_from_slice(b"\x1b[0m\x1b[2J");
            self.prev = vec![
                Cell {
                    ch: '\0',
                    ..Cell::BLANK
                };
                c.cells.len()
            ];
            self.w = c.w;
        }
        let mut fg = None;
        let mut bg = None;
        let mut cur: Option<(usize, usize)> = None;
        for y in 0..c.h {
            for x in 0..c.w {
                let i = y * c.w + x;
                let cell = norm(c.cells[i]);
                if close(self.prev[i], cell, tol) {
                    continue;
                }
                self.prev[i] = cell;
                if cur != Some((x, y)) {
                    write!(out, "\x1b[{};{}H", y + 1, x + 1)?;
                }
                let need_fg = cell.ch != ' ' && fg != Some(cell.fg);
                let need_bg = bg != Some(cell.bg);
                if need_fg || need_bg {
                    out.extend_from_slice(b"\x1b[");
                    if need_fg {
                        write!(out, "38;2;{};{};{}", cell.fg.0, cell.fg.1, cell.fg.2)?;
                        fg = Some(cell.fg);
                    }
                    if need_bg {
                        if need_fg {
                            out.push(b';');
                        }
                        write!(out, "48;2;{};{};{}", cell.bg.0, cell.bg.1, cell.bg.2)?;
                        bg = Some(cell.bg);
                    }
                    out.push(b'm');
                }
                let mut buf = [0u8; 4];
                out.extend_from_slice(cell.ch.encode_utf8(&mut buf).as_bytes());
                cur = if x + 1 < c.w { Some((x + 1, y)) } else { None };
            }
        }
        out.extend_from_slice(b"\x1b[?2026l");
        Ok(())
    }
}

/// Owns stdout on its own thread. The main loop hands it one frame at a time
/// and keeps animating while the terminal drains it; frames computed while
/// the writer is still busy are simply not sent (the next one is).
pub struct Writer {
    busy: Arc<AtomicBool>,
    tx: Option<mpsc::Sender<Vec<u8>>>,
    back: mpsc::Receiver<(Vec<u8>, Instant, Duration, usize)>,
    spare: Vec<u8>,
    thread: Option<thread::JoinHandle<()>>,
}

impl Writer {
    pub fn new() -> Writer {
        let busy = Arc::new(AtomicBool::new(false));
        let (tx, rx) = mpsc::channel::<Vec<u8>>();
        let (back_tx, back) = mpsc::channel();
        let b = busy.clone();
        let thread = thread::spawn(move || {
            let mut o = io::stdout().lock();
            for buf in rx {
                let (t, n) = (Instant::now(), buf.len());
                let ok = o.write_all(&buf).and_then(|_| o.flush()).is_ok();
                let _ = back_tx.send((buf, t, t.elapsed(), n));
                b.store(false, Ordering::Release);
                if !ok {
                    break;
                }
            }
        });
        Writer {
            busy,
            tx: Some(tx),
            back,
            spare: Vec::with_capacity(1 << 20),
            thread: Some(thread),
        }
    }

    pub fn ready(&self) -> bool {
        !self.busy.load(Ordering::Acquire)
    }

    /// Start, duration and size of writes that finished since the last call.
    pub fn finished(&mut self) -> Vec<(Instant, Duration, usize)> {
        let mut v = Vec::new();
        while let Ok((buf, t, d, n)) = self.back.try_recv() {
            self.spare = buf;
            v.push((t, d, n));
        }
        v
    }

    /// A reusable buffer to render the next frame into.
    pub fn buffer(&mut self) -> Vec<u8> {
        std::mem::take(&mut self.spare)
    }

    /// Hand a rendered frame to the writer thread. Call only when `ready()`.
    pub fn send(&mut self, buf: Vec<u8>) -> io::Result<()> {
        self.busy.store(true, Ordering::Release);
        self.tx
            .as_ref()
            .and_then(|tx| tx.send(buf).ok())
            .ok_or_else(|| io::Error::new(io::ErrorKind::BrokenPipe, "terminal writer stopped"))
    }
}

impl Drop for Writer {
    /// Finish the frame in flight before the terminal is restored.
    fn drop(&mut self) {
        self.tx.take();
        if let Some(t) = self.thread.take() {
            let _ = t.join();
        }
    }
}
