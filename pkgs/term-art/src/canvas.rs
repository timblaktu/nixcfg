//! An in-memory grid of terminal cells. Effects draw into it either as text
//! cells or as "pixels": each cell holds two vertically stacked pixels via the
//! upper-half-block glyph (top pixel = foreground, bottom pixel = background),
//! which doubles the vertical resolution and makes pixels roughly square.

#[derive(Clone, Copy, PartialEq, Eq, Debug, Default)]
pub struct Rgb(pub u8, pub u8, pub u8);

impl Rgb {
    pub const BLACK: Rgb = Rgb(0, 0, 0);
    pub const WHITE: Rgb = Rgb(255, 255, 255);

    pub fn scale(self, k: f32) -> Rgb {
        let k = k.clamp(0.0, 1.0);
        Rgb(
            (self.0 as f32 * k) as u8,
            (self.1 as f32 * k) as u8,
            (self.2 as f32 * k) as u8,
        )
    }

    pub fn lerp(self, o: Rgb, t: f32) -> Rgb {
        let t = t.clamp(0.0, 1.0);
        let f = |a: u8, b: u8| (a as f32 + (b as f32 - a as f32) * t).round() as u8;
        Rgb(f(self.0, o.0), f(self.1, o.1), f(self.2, o.2))
    }

    /// h in [0,1) wraps, s and v in [0,1].
    pub fn hsv(h: f32, s: f32, v: f32) -> Rgb {
        let h = h.rem_euclid(1.0) * 6.0;
        let i = h.floor();
        let f = h - i;
        let p = v * (1.0 - s);
        let q = v * (1.0 - s * f);
        let t = v * (1.0 - s * (1.0 - f));
        let (r, g, b) = match i as u32 {
            0 => (v, t, p),
            1 => (q, v, p),
            2 => (p, v, t),
            3 => (p, q, v),
            4 => (t, p, v),
            _ => (v, p, q),
        };
        Rgb((r * 255.0) as u8, (g * 255.0) as u8, (b * 255.0) as u8)
    }
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub struct Cell {
    pub ch: char,
    pub fg: Rgb,
    pub bg: Rgb,
}

impl Cell {
    pub const BLANK: Cell = Cell {
        ch: ' ',
        fg: Rgb::BLACK,
        bg: Rgb::BLACK,
    };
}

pub const HALF: char = '\u{2580}'; // upper half block

pub struct Canvas {
    pub w: usize,
    pub h: usize,
    pub cells: Vec<Cell>,
}

impl Canvas {
    pub fn new(w: usize, h: usize) -> Canvas {
        Canvas {
            w,
            h,
            cells: vec![Cell::BLANK; w * h],
        }
    }

    pub fn clear(&mut self) {
        self.cells.fill(Cell::BLANK);
    }

    pub fn set(&mut self, x: usize, y: usize, ch: char, fg: Rgb, bg: Rgb) {
        if x < self.w && y < self.h {
            self.cells[y * self.w + x] = Cell { ch, fg, bg };
        }
    }

    pub fn text(&mut self, x: usize, y: usize, s: &str, fg: Rgb, bg: Rgb) {
        for (i, ch) in s.chars().enumerate() {
            self.set(x + i, y, ch, fg, bg);
        }
    }

    /// Height in pixels (two per cell row).
    pub fn px_h(&self) -> usize {
        self.h * 2
    }

    #[inline]
    pub fn px(&mut self, x: usize, y: usize, c: Rgb) {
        if x >= self.w || y >= self.h * 2 {
            return;
        }
        let cell = &mut self.cells[(y / 2) * self.w + x];
        cell.ch = HALF;
        if y & 1 == 0 {
            cell.fg = c;
        } else {
            cell.bg = c;
        }
    }
}
