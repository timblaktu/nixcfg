use super::{digit, Effect, Key};
use crate::canvas::{Canvas, Rgb};
use crate::rng::Rng;

struct Drop {
    x: usize,
    y: f32,
    speed: f32,
}

const COLORS: [(&str, Rgb); 5] = [
    ("green", Rgb(0, 255, 70)),
    ("cyan", Rgb(0, 220, 255)),
    ("amber", Rgb(255, 170, 0)),
    ("red", Rgb(255, 40, 40)),
    ("violet", Rgb(190, 80, 255)),
];
const RAINBOW: usize = COLORS.len();

pub struct Rain {
    w: usize,
    h: usize,
    glyph: Vec<char>,
    inten: Vec<f32>,
    /// Per-column trail fade rate (1/s), set by the latest drop in the column.
    fade: Vec<f32>,
    drops: Vec<Drop>,
    rng: Rng,
    sets: Vec<(&'static str, Vec<char>)>,
    set: usize,
    color: usize,
    density: f32,
    t: f32,
}

impl Rain {
    pub fn new() -> Rain {
        // Half-width katakana are single-cell wide, unlike the full-width ones.
        let kana: Vec<char> = ('\u{FF66}'..='\u{FF9D}').chain('0'..='9').collect();
        let ascii: Vec<char> = ('!'..='~').collect();
        let binary = vec!['0', '1'];
        Rain {
            w: 0,
            h: 0,
            glyph: Vec::new(),
            inten: Vec::new(),
            fade: Vec::new(),
            drops: Vec::new(),
            rng: Rng::seeded(),
            sets: vec![("katakana", kana), ("ascii", ascii), ("binary", binary)],
            set: 0,
            color: 0,
            density: 1.0,
            t: 0.0,
        }
    }

    fn rand_glyph(&mut self) -> char {
        let s = &self.sets[self.set].1;
        s[self.rng.below(s.len())]
    }

    fn spawn(&mut self, x: usize, y: f32) {
        let speed = self.rng.range_f(6.0, 28.0);
        let len = self.rng.range_f(5.0, (self.h as f32 * 0.8).max(6.0));
        // Trail intensity reaches ~5% after `len` cells: exp(-k*len/speed)=0.05.
        self.fade[x] = 3.0 * speed / len;
        self.drops.push(Drop { x, y, speed });
    }

    fn base(&self, x: usize) -> Rgb {
        if self.color == RAINBOW {
            Rgb::hsv(x as f32 / self.w.max(1) as f32 + self.t * 0.05, 0.85, 1.0)
        } else {
            COLORS[self.color].1
        }
    }
}

impl Effect for Rain {
    fn name(&self) -> &'static str {
        "rain"
    }

    fn resize(&mut self, w: usize, h: usize) {
        self.w = w;
        self.h = h;
        self.glyph = vec![' '; w * h];
        self.inten = vec![0.0; w * h];
        self.fade = vec![1.0; w];
        self.drops.clear();
        // Start mid-storm instead of on an empty screen.
        for x in 0..w {
            if self.rng.chance(0.5) {
                let y = self.rng.range_f(-(h as f32), h as f32);
                self.spawn(x, y);
            }
        }
    }

    fn update(&mut self, dt: f32) {
        let (w, h) = (self.w, self.h);
        if w == 0 || h == 0 {
            return;
        }
        self.t += dt;

        let factors: Vec<f32> = self.fade.iter().map(|f| (-f * dt).exp()).collect();
        for y in 0..h {
            for x in 0..w {
                let i = y * w + x;
                self.inten[i] *= factors[x];
                if self.inten[i] > 0.05 && self.rng.chance(dt * 2.0) {
                    self.glyph[i] = self.rand_glyph();
                }
            }
        }

        let mut drops = std::mem::take(&mut self.drops);
        for d in drops.iter_mut() {
            let y0 = d.y.floor() as isize;
            d.y += d.speed * dt;
            let y1 = d.y.floor() as isize;
            for y in (y0 + 1)..=y1 {
                if y >= 0 && (y as usize) < h {
                    let i = y as usize * w + d.x;
                    self.glyph[i] = self.rand_glyph();
                    self.inten[i] = 1.0;
                }
            }
        }
        drops.retain(|d| d.y < h as f32 + 1.0);

        let mut top = vec![f32::INFINITY; w];
        for d in &drops {
            top[d.x] = top[d.x].min(d.y);
        }
        self.drops = drops;
        for x in 0..w {
            if top[x] > 4.0 && self.rng.chance(self.density * dt * 0.25) {
                self.spawn(x, -1.0);
            }
        }
    }

    fn draw(&self, c: &mut Canvas) {
        let (w, h) = (self.w.min(c.w), self.h.min(c.h));
        for y in 0..h {
            for x in 0..w {
                let i = y * self.w + x;
                let k = self.inten[i];
                if k < 0.03 {
                    continue;
                }
                let base = self.base(x);
                let mut fg = base.scale(k.powf(1.3));
                if k > 0.8 {
                    fg = fg.lerp(Rgb::WHITE, (k - 0.8) * 1.5);
                }
                c.set(x, y, self.glyph[i], fg, Rgb::BLACK);
            }
        }
        for d in &self.drops {
            let y = d.y.floor();
            if y >= 0.0 && (y as usize) < h && d.x < w {
                let i = y as usize * self.w + d.x;
                let fg = self.base(d.x).lerp(Rgb::WHITE, 0.8);
                c.set(d.x, y as usize, self.glyph[i], fg, Rgb::BLACK);
            }
        }
    }

    fn key(&mut self, k: Key) -> Option<String> {
        if let Some(i) = digit(k) {
            if i <= RAINBOW {
                self.color = i;
                let name = if i == RAINBOW { "rainbow" } else { COLORS[i].0 };
                return Some(format!("color: {name}"));
            }
            return None;
        }
        match k {
            Key::Char('g') => {
                self.set = (self.set + 1) % self.sets.len();
                Some(format!("glyphs: {}", self.sets[self.set].0))
            }
            Key::Char('[') => {
                self.density = (self.density / 1.3).max(0.15);
                Some(format!("density {:.2}", self.density))
            }
            Key::Char(']') => {
                self.density = (self.density * 1.3).min(5.0);
                Some(format!("density {:.2}", self.density))
            }
            _ => None,
        }
    }

    fn help(&self) -> &'static [(&'static str, &'static str)] {
        &[
            ("1-6", "color (6 = rainbow)"),
            ("g", "glyphs: katakana / ascii / binary"),
            ("[  ]", "fewer / more drops"),
        ]
    }
}
