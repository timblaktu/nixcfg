//! Things falling from the sky, in four modes:
//! matrix (glyph columns), snow, starfall (meteors) and downpour (real rain).

use super::{digit, Effect, Key};
use crate::canvas::{Canvas, Cell, Rgb, HALF};
use crate::rng::Rng;

const COLORS: [(&str, Rgb); 5] = [
    ("green", Rgb(0, 255, 70)),
    ("cyan", Rgb(0, 220, 255)),
    ("amber", Rgb(255, 170, 0)),
    ("red", Rgb(255, 40, 40)),
    ("violet", Rgb(190, 80, 255)),
];
const RAINBOW: usize = COLORS.len();

const MODES: [&str; 4] = ["matrix", "snow", "starfall", "downpour"];
/// Default color per mode (index into COLORS, or RAINBOW).
const MODE_COLOR: [usize; 4] = [0, 1, 2, 1];

/// Coarse color steps: barely-changed cells encode identically, so the
/// diffing renderer skips them and the terminal gets fewer bytes.
#[inline]
fn q(c: Rgb) -> Rgb {
    Rgb(c.0 & 0xF8, c.1 & 0xF8, c.2 & 0xF8)
}

/// Draw a pixel, clearing a text cell first so its glyph color does not leak
/// into the other half of the cell.
fn px(c: &mut Canvas, x: usize, y: usize, col: Rgb) {
    if x >= c.w || y >= c.px_h() {
        return;
    }
    let i = (y / 2) * c.w + x;
    if c.cells[i].ch != HALF {
        c.cells[i] = Cell::BLANK;
    }
    c.px(x, y, q(col));
}

struct Drop {
    x: usize,
    y: f32,
    speed: f32,
}

struct Flake {
    x: f32,
    y: f32,
    z: f32,
    ph: f32,
}

struct Star {
    x: usize,
    y: usize,
    ch: char,
    b: f32,
    ph: f32,
    f: f32,
    tint: Rgb,
}

struct Meteor {
    x: f32,
    y: f32,
    vx: f32,
    vy: f32,
    age: f32,
    life: f32,
    big: bool,
    col: Rgb,
}

struct Streak {
    x: f32,
    y: f32,
    z: f32,
}

struct Splash {
    x: f32,
    y: f32,
    vx: f32,
    vy: f32,
    life: f32,
}

struct Ripple {
    x: f32,
    y: usize,
    r: f32,
    life: f32,
}

struct Bolt {
    t: f32,
    /// Pixels of the bolt; the flag marks branch pixels (drawn dimmer).
    path: Vec<(usize, usize, bool)>,
}

pub struct Rain {
    w: usize,
    h: usize,
    mode: usize,
    colors: [usize; 4],
    rng: Rng,
    density: f32,
    t: f32,
    // matrix
    glyph: Vec<char>,
    inten: Vec<f32>,
    /// Per-column trail fade rate (1/s), set by the latest drop in the column.
    fade: Vec<f32>,
    drops: Vec<Drop>,
    sets: Vec<(&'static str, Vec<char>)>,
    set: usize,
    // weather shared by snow and downpour
    wind: f32,
    gust: f32,
    gust_to: f32,
    // snow
    flakes: Vec<Flake>,
    pile: Vec<f32>,
    // starfall
    stars: Vec<Star>,
    meteors: Vec<Meteor>,
    glow: Vec<f32>,
    gcol: Vec<Rgb>,
    horizon: Vec<usize>,
    radiant: f32,
    // downpour
    streaks: Vec<Streak>,
    splashes: Vec<Splash>,
    ripples: Vec<Ripple>,
    bolt: Option<Bolt>,
    next_bolt: f32,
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
            mode: 0,
            colors: MODE_COLOR,
            rng: Rng::seeded(),
            density: 1.0,
            t: 0.0,
            glyph: Vec::new(),
            inten: Vec::new(),
            fade: Vec::new(),
            drops: Vec::new(),
            sets: vec![("katakana", kana), ("ascii", ascii), ("binary", binary)],
            set: 0,
            wind: 0.0,
            gust: 0.0,
            gust_to: 0.0,
            flakes: Vec::new(),
            pile: Vec::new(),
            stars: Vec::new(),
            meteors: Vec::new(),
            glow: Vec::new(),
            gcol: Vec::new(),
            horizon: Vec::new(),
            radiant: 0.8,
            streaks: Vec::new(),
            splashes: Vec::new(),
            ripples: Vec::new(),
            bolt: None,
            next_bolt: 10.0,
        }
    }

    fn ph(&self) -> usize {
        self.h * 2
    }

    fn color(&self) -> usize {
        self.colors[self.mode]
    }

    fn base(&self, x: usize) -> Rgb {
        if self.color() == RAINBOW {
            Rgb::hsv(x as f32 / self.w.max(1) as f32 + self.t * 0.05, 0.85, 1.0)
        } else {
            COLORS[self.color()].1
        }
    }

    /// Reset the state of the current mode for the current size.
    fn init(&mut self) {
        let (w, h) = (self.w, self.h);
        let ph = self.ph();
        self.drops.clear();
        self.flakes.clear();
        self.stars.clear();
        self.meteors.clear();
        self.streaks.clear();
        self.splashes.clear();
        self.ripples.clear();
        self.bolt = None;
        self.glyph = vec![' '; w * h];
        self.inten = vec![0.0; w * h];
        self.fade = vec![1.0; w];
        self.pile = vec![0.0; w];
        self.glow = vec![0.0; w * ph];
        self.gcol = vec![Rgb::BLACK; w * ph];
        if w == 0 || h == 0 {
            return;
        }
        match self.mode {
            0 => {
                // Start mid-storm instead of on an empty screen.
                for x in 0..w {
                    if self.rng.chance(0.5) {
                        let y = self.rng.range_f(-(h as f32), h as f32);
                        self.spawn_drop(x, y);
                    }
                }
            }
            1 => {
                for _ in 0..self.flake_target() {
                    let y = self.rng.range_f(0.0, ph as f32);
                    self.spawn_flake(y);
                }
            }
            2 => self.init_sky(),
            _ => {
                for _ in 0..self.streak_target() {
                    let y = self.rng.range_f(0.0, ph as f32);
                    self.spawn_streak(y);
                }
                self.next_bolt = self.rng.range_f(5.0, 12.0);
            }
        }
    }

    fn update_wind(&mut self, dt: f32) {
        if self.rng.chance(dt * 0.25) {
            self.gust_to = if self.rng.chance(0.4) {
                0.0
            } else {
                self.rng.range_f(-1.4, 1.4)
            };
        }
        self.gust += (self.gust_to - self.gust) * (dt * 0.8).min(1.0);
        let t = self.t;
        self.wind = 0.35 * (t * 0.11 + 1.0).sin() + 0.2 * (t * 0.37).sin() + self.gust;
    }

    // ---- matrix ----------------------------------------------------------

    fn rand_glyph(&mut self) -> char {
        let s = &self.sets[self.set].1;
        s[self.rng.below(s.len())]
    }

    fn spawn_drop(&mut self, x: usize, y: f32) {
        let speed = self.rng.range_f(6.0, 28.0);
        let len = self.rng.range_f(5.0, (self.h as f32 * 0.8).max(6.0));
        // Trail intensity reaches ~5% after `len` cells: exp(-k*len/speed)=0.05.
        self.fade[x] = 3.0 * speed / len;
        self.drops.push(Drop { x, y, speed });
    }

    fn update_matrix(&mut self, dt: f32) {
        let (w, h) = (self.w, self.h);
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
                self.spawn_drop(x, -1.0);
            }
        }
    }

    fn draw_matrix(&self, c: &mut Canvas) {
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
                c.set(x, y, self.glyph[i], q(fg), Rgb::BLACK);
            }
        }
        for d in &self.drops {
            let y = d.y.floor();
            if y >= 0.0 && (y as usize) < h && d.x < w {
                let i = y as usize * self.w + d.x;
                let fg = self.base(d.x).lerp(Rgb::WHITE, 0.8);
                c.set(d.x, y as usize, self.glyph[i], q(fg), Rgb::BLACK);
            }
        }
    }

    // ---- snow ------------------------------------------------------------

    fn flake_target(&self) -> usize {
        ((self.w * self.ph()) as f32 / 45.0 * self.density) as usize
    }

    fn spawn_flake(&mut self, y: f32) {
        let w = self.w as f32;
        self.flakes.push(Flake {
            x: self.rng.range_f(-0.3 * w, 1.3 * w),
            y,
            z: self.rng.f32().powf(1.6),
            ph: self.rng.range_f(0.0, 6.283),
        });
    }

    fn update_snow(&mut self, dt: f32) {
        let (w, ph) = (self.w, self.ph() as f32);
        let (t, wind) = (self.t, self.wind);
        let maxpile = ph * 0.2;
        let mut landed: Vec<(usize, f32)> = Vec::new();
        for f in self.flakes.iter_mut() {
            let fall = 3.0 + 13.0 * f.z;
            let sway = (t * (0.7 + f.ph * 0.1) + f.ph).sin() * (1.0 + 3.0 * f.z);
            f.x += (wind * (4.0 + 12.0 * f.z) + sway) * dt;
            f.y += fall * dt;
            let xi = f.x.round();
            if xi >= 0.0 && (xi as usize) < w {
                let ground = ph - 1.0 - self.pile[xi as usize];
                // Only the nearer flakes settle on the foreground drift;
                // distant ones fall behind it.
                if f.z > 0.3 && f.y >= ground {
                    landed.push((xi as usize, 0.35 * (0.5 + f.z)));
                    f.y = ph + 10.0;
                }
            }
        }
        for (x, a) in landed {
            self.pile[x] = (self.pile[x] + a).min(maxpile);
        }
        // Slump: the drift diffuses sideways, and melts slowly once deep.
        let p = self.pile.clone();
        for x in 0..w {
            let l = p[x.saturating_sub(1)];
            let r = p[(x + 1).min(w - 1)];
            let mut v = p[x] + 1.5 * dt * (l + r - 2.0 * p[x]);
            if v > maxpile * 0.6 {
                v -= dt * 0.15;
            }
            self.pile[x] = v.max(0.0);
        }
        let wf = w as f32;
        self.flakes
            .retain(|f| f.y < ph + 2.0 && f.x > -0.4 * wf && f.x < 1.4 * wf);
        let target = self.flake_target();
        let mut n = 0;
        while self.flakes.len() < target && n < 64 {
            let y = -self.rng.range_f(0.0, 4.0);
            self.spawn_flake(y);
            n += 1;
        }
    }

    fn snow_color(&self, x: usize) -> Rgb {
        self.base(x).lerp(Rgb::WHITE, 0.72)
    }

    fn draw_snow(&self, c: &mut Canvas) {
        let ph = self.ph();
        // Far and mid flakes as pixels.
        for f in &self.flakes {
            if f.z > 0.88 || f.x < 0.0 || f.y < 0.0 {
                continue;
            }
            let (x, y) = (f.x.round() as usize, f.y as usize);
            let col = self.snow_color(x.min(self.w.saturating_sub(1)));
            px(c, x, y, col.scale(0.3 + 0.7 * f.z));
        }
        // The drift: white surface fading to blue shadow below.
        for x in 0..self.w.min(c.w) {
            let p = self.pile[x];
            if p < 0.15 {
                continue;
            }
            let top = ph as f32 - p;
            let y0 = top.floor().max(0.0) as usize;
            let surface = self.snow_color(x);
            for y in y0..ph {
                let depth = y as f32 - top;
                let cover = (1.0 - (top - y as f32)).clamp(0.0, 1.0);
                let col = surface
                    .scale(0.95 - (depth / 8.0).min(1.0) * 0.35)
                    .lerp(Rgb(70, 90, 140), (depth / 14.0).min(0.5));
                px(c, x, y, col.scale(cover));
            }
        }
        // Nearest flakes as glyphs, in front of everything.
        for f in &self.flakes {
            if f.z <= 0.88 || f.x < 0.0 || f.y < 0.0 {
                continue;
            }
            let (x, y) = (f.x.round() as usize, f.y as usize / 2);
            if x < c.w && y < c.h {
                let col = self.snow_color(x);
                c.set(x, y, '*', q(col), Rgb::BLACK);
            }
        }
    }

    // ---- starfall --------------------------------------------------------

    fn init_sky(&mut self) {
        let (w, h, ph) = (self.w, self.h, self.ph());
        // Rolling hills along the bottom (static, so they cost nothing).
        let (a, b, c) = (
            self.rng.range_f(0.0, 6.0),
            self.rng.range_f(0.0, 6.0),
            self.rng.range_f(0.0, 6.0),
        );
        self.horizon = (0..w)
            .map(|x| {
                let x = x as f32;
                let v = 0.5 * (x * 0.021 + a).sin()
                    + 0.3 * (x * 0.057 + b).sin()
                    + 0.2 * (x * 0.13 + c).sin();
                let hgt = ph as f32 * (0.09 + 0.05 * v);
                (ph as f32 - hgt.max(2.0)) as usize
            })
            .collect();
        let n = (w * h) / 22;
        for _ in 0..n {
            let x = self.rng.below(w);
            let y = self.rng.below(h);
            if y * 2 + 1 >= self.horizon[x] {
                continue;
            }
            let r = self.rng.f32();
            let ch = if r < 0.7 {
                '.'
            } else if r < 0.9 {
                '\u{00B7}'
            } else if r < 0.97 {
                '+'
            } else {
                '*'
            };
            let tint = match self.rng.below(3) {
                0 => Rgb(200, 215, 255),
                1 => Rgb(255, 235, 205),
                _ => Rgb(235, 235, 240),
            };
            self.stars.push(Star {
                x,
                y,
                ch,
                b: self.rng.range_f(0.25, 0.85),
                ph: self.rng.range_f(0.0, 6.283),
                f: self.rng.range_f(0.4, 1.8),
                tint,
            });
        }
        self.radiant = if self.rng.chance(0.5) { 0.75 } else { -0.75 };
    }

    fn spawn_meteor(&mut self) {
        let (w, ph) = (self.w as f32, self.ph() as f32);
        let ang = self.radiant + self.rng.range_f(-0.25, 0.25);
        let big = self.rng.chance(0.12);
        let speed = self.rng.range_f(60.0, 150.0) * if big { 0.7 } else { 1.0 };
        let col = if self.color() == RAINBOW {
            Rgb::hsv(self.rng.f32(), 0.6, 1.0)
        } else {
            COLORS[self.color()].1.lerp(Rgb::WHITE, 0.25)
        };
        self.meteors.push(Meteor {
            x: self.rng.range_f(-0.1 * w, 1.1 * w),
            y: self.rng.range_f(-4.0, ph * 0.35),
            vx: ang.sin() * speed,
            vy: ang.cos() * speed,
            age: 0.0,
            life: self.rng.range_f(0.4, 1.3) * if big { 1.6 } else { 1.0 },
            big,
            col,
        });
    }

    fn deposit(&mut self, x: f32, y: f32, k: f32, col: Rgb) {
        if x < 0.0 || y < 0.0 {
            return;
        }
        let (xi, yi) = (x as usize, y as usize);
        if xi >= self.w || yi >= self.ph() {
            return;
        }
        let i = yi * self.w + xi;
        if k > self.glow[i] {
            self.glow[i] = k;
            self.gcol[i] = col;
        }
    }

    fn update_starfall(&mut self, dt: f32) {
        let decay = (-3.2 * dt).exp();
        for g in self.glow.iter_mut() {
            *g *= decay;
            if *g < 0.03 {
                *g = 0.0;
            }
        }
        if self.rng.chance(dt * 0.02) {
            self.radiant = -self.radiant;
        }
        // Mostly a steady trickle, now and then a little shower.
        let rate = self.density
            * if (self.t * 0.05).sin() > 0.85 {
                3.0
            } else {
                0.6
            };
        if self.rng.chance(dt * rate) {
            self.spawn_meteor();
        }
        let mut ms = std::mem::take(&mut self.meteors);
        for m in ms.iter_mut() {
            let (x0, y0) = (m.x, m.y);
            m.x += m.vx * dt;
            m.y += m.vy * dt;
            m.age += dt;
            let k = (std::f32::consts::PI * (m.age / m.life).min(1.0))
                .sin()
                .powf(0.6);
            let k = k * if m.big { 1.0 } else { 0.85 };
            let steps = ((m.x - x0).abs().max((m.y - y0).abs()) * 2.0)
                .ceil()
                .max(1.0) as usize;
            for s in 0..=steps {
                let f = s as f32 / steps as f32;
                let (x, y) = (x0 + (m.x - x0) * f, y0 + (m.y - y0) * f);
                self.deposit(x, y, k, m.col);
                if m.big {
                    self.deposit(x + 1.0, y, k * 0.45, m.col);
                    self.deposit(x, y + 1.0, k * 0.45, m.col);
                }
            }
        }
        ms.retain(|m| m.age < m.life);
        self.meteors = ms;
    }

    fn draw_starfall(&self, c: &mut Canvas) {
        let t = self.t;
        for s in &self.stars {
            let tw = s.b * (0.7 + 0.3 * (t * s.f + s.ph).sin());
            // Few brightness levels, so twinkling changes cells only rarely.
            let lvl = (tw * 6.0).round() / 6.0;
            if lvl > 0.0 {
                c.set(s.x, s.y, s.ch, q(s.tint.scale(lvl)), Rgb::BLACK);
            }
        }
        let ph = self.ph();
        for y in 0..ph {
            for x in 0..self.w {
                let g = self.glow[y * self.w + x];
                if g <= 0.0 {
                    continue;
                }
                let mut col = self.gcol[y * self.w + x].scale(g.powf(1.4));
                if g > 0.8 {
                    col = col.lerp(Rgb::WHITE, (g - 0.8) * 4.0);
                }
                px(c, x, y, col);
            }
        }
        // Meteor heads.
        for m in &self.meteors {
            if m.x >= 0.0 && m.y >= 0.0 {
                px(c, m.x as usize, m.y as usize, Rgb::WHITE);
            }
        }
        // Hills in front of everything.
        for x in 0..self.w.min(c.w) {
            let top = self.horizon[x];
            for y in top..ph {
                let k = if y == top { 1.0 } else { 0.0 };
                px(c, x, y, Rgb(16, 16, 32).lerp(Rgb(40, 40, 72), k));
            }
        }
    }

    // ---- downpour --------------------------------------------------------

    fn streak_target(&self) -> usize {
        (self.w as f32 * 1.4 * self.density) as usize
    }

    fn spawn_streak(&mut self, y: f32) {
        let w = self.w as f32;
        self.streaks.push(Streak {
            x: self.rng.range_f(-0.3 * w, 1.3 * w),
            y,
            z: self.rng.f32(),
        });
    }

    fn make_bolt(&mut self) -> Bolt {
        let (w, ph) = (self.w as isize, self.ph());
        let mut path = Vec::new();
        let mut walk = |rng: &mut Rng, mut x: isize, y0: usize, y1: usize, branch: bool| {
            let mut ends = Vec::new();
            for y in y0..y1 {
                if rng.chance(0.55) {
                    x += rng.below(5) as isize - 2;
                }
                if x >= 0 && x < w {
                    path.push((x as usize, y, branch));
                }
                if !branch && rng.chance(0.035) {
                    ends.push((x, y));
                }
            }
            ends
        };
        let x0 = self.rng.range_f(0.15, 0.85) * w as f32;
        let forks = walk(&mut self.rng, x0 as isize, 0, ph, false);
        for (x, y) in forks.into_iter().take(3) {
            let len = self.rng.range_f(0.1, 0.3) * ph as f32;
            let y1 = (y + len as usize).min(ph);
            walk(&mut self.rng, x, y, y1, true);
        }
        Bolt { t: 0.0, path }
    }

    fn flash(&self) -> f32 {
        let Some(b) = &self.bolt else { return 0.0 };
        let t = b.t;
        if t < 0.07 {
            1.0
        } else if t < 0.13 {
            0.15
        } else if t < 0.25 {
            0.85
        } else {
            0.85 * (-(t - 0.25) * 9.0).exp()
        }
    }

    fn update_downpour(&mut self, dt: f32) {
        let (wind, ph) = (self.wind, self.ph() as f32);
        let mut hits: Vec<(f32, f32, f32)> = Vec::new();
        for s in self.streaks.iter_mut() {
            let speed = 70.0 + 90.0 * s.z;
            s.x += wind * speed * 0.3 * dt;
            s.y += speed * dt;
            // Farther drops land higher up, which reads as depth.
            let g = ph - 1.0 - (1.0 - s.z) * ph * 0.07;
            if s.y >= g {
                hits.push((s.x, g, s.z));
                s.y = ph + 100.0;
            }
        }
        for (x, g, z) in hits {
            if z > 0.35 {
                for _ in 0..(1 + self.rng.below(3)) {
                    self.splashes.push(Splash {
                        x,
                        y: g - 0.5,
                        vx: self.rng.range_f(-25.0, 25.0),
                        vy: -self.rng.range_f(15.0, 40.0) * (0.5 + z),
                        life: self.rng.range_f(0.15, 0.35),
                    });
                }
            }
            if z > 0.55 && self.rng.chance(0.5) {
                self.ripples.push(Ripple {
                    x,
                    y: g as usize,
                    r: 0.0,
                    life: 0.5,
                });
            }
        }
        let w = self.w as f32;
        self.streaks
            .retain(|s| s.y < ph && s.x > -0.4 * w && s.x < 1.4 * w);
        let target = self.streak_target();
        let mut n = 0;
        while self.streaks.len() < target && n < 64 {
            let y = -self.rng.range_f(0.0, 30.0);
            self.spawn_streak(y);
            n += 1;
        }
        for s in self.splashes.iter_mut() {
            s.vy += 140.0 * dt;
            s.x += s.vx * dt;
            s.y += s.vy * dt;
            s.life -= dt;
        }
        self.splashes.retain(|s| s.life > 0.0);
        for r in self.ripples.iter_mut() {
            r.r += 9.0 * dt;
            r.life -= dt;
        }
        self.ripples.retain(|r| r.life > 0.0);

        if let Some(b) = &mut self.bolt {
            b.t += dt;
            if b.t > 0.7 {
                self.bolt = None;
            }
        } else {
            self.next_bolt -= dt;
            if self.next_bolt <= 0.0 {
                self.bolt = Some(self.make_bolt());
                self.next_bolt = self.rng.range_f(12.0, 35.0);
            }
        }
    }

    fn rain_color(&self, x: usize) -> Rgb {
        self.base(x).lerp(Rgb(170, 185, 205), 0.6)
    }

    fn draw_downpour(&self, c: &mut Canvas) {
        let ph = self.ph();
        let fl = self.flash();
        if fl > 0.04 {
            let sky = Rgb(60, 64, 96).scale(fl);
            for y in 0..ph {
                for x in 0..self.w {
                    px(c, x, y, sky);
                }
            }
        }
        let slant = self.wind * 0.3;
        for s in &self.streaks {
            let len = 3.0 + 5.0 * s.z;
            let k = 0.22 + 0.6 * s.z;
            let steps = len as usize;
            for i in 0..steps {
                let f = i as f32;
                let (x, y) = (s.x - slant * f, s.y - f);
                if x < 0.0 || y < 0.0 {
                    continue;
                }
                let xi = x.round() as usize;
                let col = self.rain_color(xi.min(self.w.saturating_sub(1)));
                let a = k * (1.0 - f / len) + fl * 0.5;
                px(c, xi, y as usize, col.scale(a));
            }
        }
        for r in &self.ripples {
            let k = r.life / 0.5 * 0.7;
            for x in [r.x - r.r, r.x + r.r] {
                if x >= 0.0 {
                    px(c, x as usize, r.y, self.rain_color(0).scale(k));
                }
            }
        }
        for s in &self.splashes {
            if s.x >= 0.0 && s.y >= 0.0 {
                px(c, s.x as usize, s.y as usize, self.rain_color(0).scale(0.8));
            }
        }
        if let Some(b) = &self.bolt {
            let k = fl.max(if b.t < 0.3 { 0.5 } else { 0.0 });
            for &(x, y, branch) in &b.path {
                let col = Rgb(230, 225, 255).scale(if branch { k * 0.6 } else { k });
                px(c, x, y, col);
            }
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
        self.init();
    }

    fn update(&mut self, dt: f32) {
        if self.w == 0 || self.h == 0 {
            return;
        }
        self.t += dt;
        self.update_wind(dt);
        match self.mode {
            0 => self.update_matrix(dt),
            1 => self.update_snow(dt),
            2 => self.update_starfall(dt),
            _ => self.update_downpour(dt),
        }
    }

    fn draw(&self, c: &mut Canvas) {
        if self.w == 0 || self.h == 0 {
            return;
        }
        match self.mode {
            0 => self.draw_matrix(c),
            1 => self.draw_snow(c),
            2 => self.draw_starfall(c),
            _ => self.draw_downpour(c),
        }
    }

    fn key(&mut self, k: Key) -> Option<String> {
        if let Some(i) = digit(k) {
            if i <= RAINBOW {
                self.colors[self.mode] = i;
                let name = if i == RAINBOW { "rainbow" } else { COLORS[i].0 };
                return Some(format!("color: {name}"));
            }
            return None;
        }
        match k {
            Key::Char('m') => {
                self.mode = (self.mode + 1) % MODES.len();
                self.init();
                Some(format!("mode: {}", MODES[self.mode]))
            }
            Key::Char('g') if self.mode == 0 => {
                self.set = (self.set + 1) % self.sets.len();
                Some(format!("glyphs: {}", self.sets[self.set].0))
            }
            Key::Char('g') => Some("glyphs: matrix mode only".into()),
            Key::Char('l') if self.mode == 3 => {
                self.bolt = Some(self.make_bolt());
                None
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
            ("m", "mode: matrix / snow / starfall / downpour"),
            ("1-6", "color (6 = rainbow)"),
            ("g", "glyphs: katakana / ascii / binary (matrix)"),
            ("l", "lightning (downpour)"),
            ("[  ]", "less / more"),
        ]
    }
}
