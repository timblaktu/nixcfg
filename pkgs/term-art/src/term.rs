//! Terminal setup/teardown and a diffing renderer that only emits cells that
//! changed since the last frame, reusing the current colors where it can.

use std::io::{self, Write};

use crossterm::{cursor, execute, terminal};

use crate::canvas::{Canvas, Cell, HALF};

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

pub struct Renderer {
    prev: Vec<Cell>,
    w: usize,
    out: Vec<u8>,
}

impl Renderer {
    pub fn new() -> Renderer {
        Renderer {
            prev: Vec::new(),
            w: 0,
            out: Vec::with_capacity(1 << 20),
        }
    }

    /// Force a full redraw on the next frame (after a resize).
    pub fn invalidate(&mut self) {
        self.prev.clear();
    }

    pub fn render(&mut self, c: &Canvas, w: &mut impl Write) -> io::Result<usize> {
        let full = self.prev.len() != c.cells.len() || self.w != c.w;
        let out = &mut self.out;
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
                if self.prev[i] == cell {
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
        w.write_all(out)?;
        w.flush()?;
        Ok(out.len())
    }
}
