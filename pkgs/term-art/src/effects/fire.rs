use super::{digit, Effect, Key};
use crate::canvas::{Canvas, Rgb};
use crate::palette::Lut;
use crate::rng::Rng;

struct Spark {
    x: f32,
    y: f32,
    vx: f32,
    vy: f32,
    life: f32,
    max: f32,
}

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    Campfire,
    Candles,
    Inferno,
    Embers,
}

const MODES: [Mode; 4] = [Mode::Campfire, Mode::Candles, Mode::Inferno, Mode::Embers];

impl Mode {
    fn name(self) -> &'static str {
        match self {
            Mode::Campfire => "campfire",
            Mode::Candles => "candles",
            Mode::Inferno => "inferno",
            Mode::Embers => "embers",
        }
    }

    /// Default flame reach as a fraction of the pane height.
    fn height(self) -> f32 {
        match self {
            Mode::Campfire => 1.0,
            Mode::Candles => 0.5,
            Mode::Inferno => 1.9,
            Mode::Embers => 0.22,
        }
    }

    /// Ambient ember rate, per pixel column per second.
    fn ember_rate(self) -> f32 {
        match self {
            Mode::Campfire => 0.03,
            Mode::Candles => 0.0,
            Mode::Inferno => 0.08,
            Mode::Embers => 0.05,
        }
    }
}

struct Candle {
    x: f32,      // wick position in pixels
    sway: f32,   // current lean, pixels
    wide: usize, // body width in pixels
    tall: usize, // body height in pixels
}

/// The heat field advances in fixed steps so flame shape does not depend on fps.
const STEP: f32 = 1.0 / 50.0;

pub struct Fire {
    w: usize,
    h: usize, // pixels
    heat: Vec<f32>,
    rng: Rng,
    luts: Vec<Lut>,
    pal: usize,
    fuel: bool,
    wind: f32,
    height: f32,
    embers: bool,
    sparks: Vec<Spark>,
    acc: f32,
    mode: usize,
    t: f32,
    candles: Vec<Candle>,
    coal_ph: Vec<f32>, // per-pixel phase for the embers coal bed
}

impl Fire {
    pub fn new() -> Fire {
        let luts = vec![
            Lut::new(
                "classic",
                &[
                    (0, 0, 0),
                    (60, 0, 0),
                    (180, 20, 0),
                    (255, 90, 0),
                    (255, 180, 20),
                    (255, 240, 120),
                    (255, 255, 255),
                ],
            ),
            Lut::new(
                "gas",
                &[
                    (0, 0, 0),
                    (0, 0, 60),
                    (0, 30, 160),
                    (0, 120, 255),
                    (120, 200, 255),
                    (255, 255, 255),
                ],
            ),
            Lut::new(
                "chemical",
                &[
                    (0, 0, 0),
                    (0, 40, 0),
                    (0, 140, 20),
                    (60, 230, 40),
                    (200, 255, 120),
                    (255, 255, 255),
                ],
            ),
            Lut::new(
                "arcane",
                &[
                    (0, 0, 0),
                    (40, 0, 60),
                    (130, 0, 180),
                    (220, 50, 255),
                    (255, 160, 255),
                    (255, 255, 255),
                ],
            ),
        ];
        Fire {
            w: 0,
            h: 0,
            heat: Vec::new(),
            rng: Rng::seeded(),
            luts,
            pal: 0,
            fuel: true,
            wind: 0.0,
            height: Mode::Campfire.height(),
            embers: true,
            sparks: Vec::new(),
            acc: 0.0,
            mode: 0,
            t: 0.0,
            candles: Vec::new(),
            coal_ph: Vec::new(),
        }
    }

    fn m(&self) -> Mode {
        MODES[self.mode]
    }

    /// Rebuild mode-specific layout (candle positions, coal bed) for the size.
    fn layout(&mut self) {
        let (w, h) = (self.w, self.h);
        self.heat.iter_mut().for_each(|v| *v = 0.0);
        self.sparks.clear();
        self.candles.clear();
        self.coal_ph.clear();
        match self.m() {
            Mode::Candles => {
                let n = (w / 16).clamp(1, 9);
                let gap = w as f32 / n as f32;
                for i in 0..n {
                    let wide = 3 + 2 * self.rng.below(2);
                    let tall = ((h as f32 * self.rng.range_f(0.18, 0.38)) as usize).max(3);
                    let x = gap * (i as f32 + 0.5) + self.rng.range_f(-gap * 0.15, gap * 0.15);
                    self.candles.push(Candle {
                        x,
                        sway: 0.0,
                        wide,
                        tall,
                    });
                }
            }
            Mode::Embers => {
                let bed = (h / 8).max(2);
                self.coal_ph = (0..bed * w).map(|_| self.rng.range_f(0.0, 6.283)).collect();
            }
            _ => {}
        }
    }

    /// Seed the bottom row: flickering clusters of hot spots make distinct
    /// tongues. `taper` shapes the fire (1 everywhere for a wall of flame).
    fn seed_row(&mut self, taper: impl Fn(f32) -> f32) {
        let (w, h) = (self.w, self.h);
        let bottom = (h - 1) * w;
        let mut x = 0;
        while x < w {
            let run = 1 + self.rng.below(4);
            let k = taper((x as f32 + 0.5) / w as f32);
            let v = if !self.fuel {
                None
            } else if self.rng.chance(0.55 * k.sqrt()) {
                Some(self.rng.range_f(0.9, 1.0) * (0.55 + 0.45 * k))
            } else {
                Some(self.rng.range_f(0.0, 0.35) * k)
            };
            for xi in x..(x + run).min(w) {
                let cell = &mut self.heat[bottom + xi];
                *cell = v.unwrap_or((*cell - 0.08).max(0.0));
            }
            x += run;
        }
    }

    /// A glowing bed of coals that breathes slowly. Applied before and after
    /// the heat spreads so the bed itself is never cooled away.
    fn coal_bed(&mut self) {
        let (w, h) = (self.w, self.h);
        let bed = self.coal_ph.len() / w.max(1);
        let t = self.t;
        for by in 0..bed {
            let y = h - 1 - by;
            let depth = 1.0 - by as f32 / bed as f32;
            for x in 0..w {
                let ph = self.coal_ph[by * w + x];
                let pulse = 0.5 + 0.5 * (t * (0.6 + ph * 0.12) + ph).sin();
                let v = if self.fuel {
                    (0.08 + 0.42 * pulse.powi(3)) * depth
                } else {
                    0.0
                };
                let cell = &mut self.heat[y * w + x];
                *cell = cell.max(v);
            }
        }
    }

    fn step(&mut self) {
        let (w, h) = (self.w, self.h);
        if w == 0 || h < 2 {
            return;
        }
        match self.m() {
            Mode::Inferno => self.seed_row(|_| 1.0),
            // A mound: hot in the middle, dying out well before the edges so
            // most of the pane stays black.
            Mode::Campfire => self.seed_row(|u| {
                let d = ((u - 0.5) / 0.36).abs();
                (1.0 - d * d).max(0.0)
            }),
            Mode::Candles => {
                let bottom = (h - 1) * w;
                self.heat[bottom..].iter_mut().for_each(|v| *v = 0.0);
                for i in 0..self.candles.len() {
                    // Each flame leans on its own slow random walk.
                    let c = &self.candles[i];
                    let sway =
                        (c.sway + self.rng.range_f(-0.25, 0.25) - c.sway * 0.08).clamp(-1.2, 1.2);
                    self.candles[i].sway = sway;
                    let c = &self.candles[i];
                    if !self.fuel || c.tall + 2 >= h {
                        continue;
                    }
                    let y = h - 1 - c.tall;
                    let xc = (c.x + sway).round() as isize;
                    let flick = self.rng.range_f(0.85, 1.0);
                    for (dx, k) in [(-1isize, 0.75f32), (0, 1.0), (1, 0.75)] {
                        let x = xc + dx;
                        if x >= 0 && (x as usize) < w {
                            self.heat[y * w + x as usize] = flick * k;
                        }
                    }
                }
            }
            Mode::Embers => {
                self.coal_bed();
                let bed = self.coal_ph.len() / w.max(1);
                if self.fuel && self.rng.chance(0.15) {
                    let x0 = self.rng.below(w.max(1));
                    let y = h - 1 - bed.min(h - 1);
                    for x in x0..(x0 + 2 + self.rng.below(3)).min(w) {
                        self.heat[y * w + x] = self.rng.range_f(0.75, 0.95);
                    }
                }
            }
        }
        // Each pixel becomes the average of the three below it and the one two
        // below, sampled downwind, minus a jittered cooling; reach ~ height * h.
        // Rows are processed top-down so every read sees last step's values.
        let cool = 1.0 / (self.height * h as f32);
        let wi = w as isize;
        for y in 0..h - 1 {
            let y2 = (y + 2).min(h - 1);
            let mut shift = 0isize;
            if self.rng.f32() < self.wind.abs() {
                shift = -(self.wind.signum() as isize);
            }
            for x in 0..w {
                let sx = x as isize + shift;
                let at = |row: usize, dx: isize| row * w + (sx + dx).rem_euclid(wi) as usize;
                let sum = self.heat[at(y + 1, -1)]
                    + self.heat[at(y + 1, 0)]
                    + self.heat[at(y + 1, 1)]
                    + self.heat[at(y2, 0)];
                let c = cool * self.rng.range_f(0.3, 1.7);
                self.heat[y * w + x] = (sum * 0.25 - c).max(0.0);
            }
        }
        if self.m() == Mode::Embers {
            self.coal_bed();
        }
    }

    fn burst(&mut self, n: usize) {
        if self.w == 0 || self.h == 0 {
            return;
        }
        let x0 = self.rng.f32() * self.w as f32;
        for _ in 0..n {
            let life = self.rng.range_f(0.8, 2.0);
            self.sparks.push(Spark {
                x: x0 + self.rng.range_f(-3.0, 3.0),
                y: self.h as f32 - 1.0,
                vx: self.rng.range_f(-15.0, 15.0),
                vy: -self.rng.range_f(40.0, 100.0),
                life,
                max: life,
            });
        }
    }
}

impl Effect for Fire {
    fn name(&self) -> &'static str {
        "fire"
    }

    fn resize(&mut self, w: usize, h: usize) {
        self.w = w;
        self.h = h * 2;
        self.heat = vec![0.0; self.w * self.h];
        self.layout();
    }

    fn update(&mut self, dt: f32) {
        self.t += dt;
        self.acc += dt;
        let mut n = 0;
        while self.acc >= STEP && n < 8 {
            self.acc -= STEP;
            self.step();
            n += 1;
        }
        self.acc = self.acc.min(STEP);

        let (w, h) = (self.w, self.h);
        let mode = self.m();
        let rate = dt * w as f32 * mode.ember_rate();
        if self.embers && self.fuel && w > 0 && self.rng.chance(rate) {
            let life = self.rng.range_f(1.0, 2.5);
            let x = match mode {
                Mode::Campfire => w as f32 * (0.5 + self.rng.range_f(-0.25, 0.25)),
                _ => self.rng.f32() * w as f32,
            };
            let (vx, vy) = if mode == Mode::Embers {
                // Drifting, lazy embers that float rather than shoot.
                (self.rng.range_f(-8.0, 8.0), -self.rng.range_f(10.0, 25.0))
            } else {
                (self.rng.range_f(-5.0, 5.0), -self.rng.range_f(25.0, 60.0))
            };
            self.sparks.push(Spark {
                x,
                y: h as f32 - 1.0,
                vx,
                vy,
                life,
                max: life,
            });
        }
        let wind = self.wind;
        let gravity = if mode == Mode::Embers { 2.0 } else { 20.0 };
        for s in self.sparks.iter_mut() {
            s.vy += gravity * dt;
            s.vx += wind * 30.0 * dt;
            s.x += s.vx * dt;
            s.y += s.vy * dt;
            s.life -= dt;
            if s.x >= 0.0 && s.y >= 0.0 && (s.x as usize) < w && (s.y as usize) < h {
                let i = s.y as usize * w + s.x as usize;
                self.heat[i] = self.heat[i].max(0.95 * s.life / s.max);
            }
        }
        self.sparks.retain(|s| {
            s.life > 0.0 && s.y >= 0.0 && s.x >= 0.0 && s.x < w as f32 && s.y < h as f32
        });
    }

    fn draw(&self, c: &mut Canvas) {
        let lut = &self.luts[self.pal];
        let (w, h) = (self.w.min(c.w), self.h.min(c.px_h()));
        for y in 0..h {
            for x in 0..w {
                c.px(x, y, lut.at(self.heat[y * self.w + x]));
            }
        }
        // Wax candle bodies under each flame.
        for cd in &self.candles {
            let x0 = (cd.x - cd.wide as f32 / 2.0).round().max(0.0) as usize;
            let top = self.h.saturating_sub(cd.tall);
            for y in top..h {
                // Lit from above: brighter near the flame, one shaded edge.
                let lit = 1.0 - 0.45 * (y - top) as f32 / cd.tall.max(1) as f32;
                for (i, x) in (x0..(x0 + cd.wide).min(w)).enumerate() {
                    let edge = if i + 1 == cd.wide { 0.7 } else { 1.0 };
                    let k = lit * edge;
                    let q = |v: f32| ((v * k) as u8) & !7;
                    c.px(x, y, Rgb(q(232.0), q(214.0), q(176.0)));
                }
            }
        }
        for s in &self.sparks {
            c.px(
                s.x as usize,
                s.y as usize,
                lut.at(0.7 + 0.3 * s.life / s.max),
            );
        }
    }

    fn key(&mut self, k: Key) -> Option<String> {
        if let Some(i) = digit(k) {
            if i < self.luts.len() {
                self.pal = i;
                return Some(format!("palette: {}", self.luts[i].name));
            }
            return None;
        }
        match k {
            Key::Left | Key::Char('a') => {
                self.wind = (self.wind - 0.25).max(-1.0);
                Some(format!("wind {:+.2}", self.wind))
            }
            Key::Right | Key::Char('d') => {
                self.wind = (self.wind + 0.25).min(1.0);
                Some(format!("wind {:+.2}", self.wind))
            }
            Key::Char('m') => {
                self.mode = (self.mode + 1) % MODES.len();
                self.height = self.m().height();
                self.layout();
                Some(format!("mode: {}", self.m().name()))
            }
            Key::Char('f') => {
                self.fuel = !self.fuel;
                Some(if self.fuel { "ignite" } else { "extinguish" }.into())
            }
            Key::Char('s') => {
                self.burst(80);
                None
            }
            Key::Char('e') => {
                self.embers = !self.embers;
                Some(format!("embers {}", if self.embers { "on" } else { "off" }))
            }
            Key::Char('[') | Key::Down => {
                self.height = (self.height - 0.15).max(0.3);
                Some(format!("flame height {:.1}", self.height))
            }
            Key::Char(']') | Key::Up => {
                self.height = (self.height + 0.15).min(2.5);
                Some(format!("flame height {:.1}", self.height))
            }
            _ => None,
        }
    }

    fn help(&self) -> &'static [(&'static str, &'static str)] {
        &[
            ("m", "mode: campfire / candles / inferno / embers"),
            ("1-4", "palette: classic / gas / chemical / arcane"),
            ("<- ->  a d", "wind"),
            ("[ ]  up down", "flame height"),
            ("s", "spark burst"),
            ("e", "embers on/off"),
            ("f", "extinguish / ignite"),
        ]
    }
}
