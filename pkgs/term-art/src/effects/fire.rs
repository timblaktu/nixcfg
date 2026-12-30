use super::{digit, Effect, Key};
use crate::canvas::Canvas;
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
            height: 1.1,
            embers: true,
            sparks: Vec::new(),
            acc: 0.0,
        }
    }

    fn step(&mut self) {
        let (w, h) = (self.w, self.h);
        if w == 0 || h < 2 {
            return;
        }
        // Fuel row: flickering clusters of hot spots seed distinct tongues.
        let bottom = (h - 1) * w;
        let mut x = 0;
        while x < w {
            let run = 1 + self.rng.below(4);
            let v = if !self.fuel {
                None
            } else if self.rng.chance(0.55) {
                Some(self.rng.range_f(0.9, 1.0))
            } else {
                Some(self.rng.range_f(0.0, 0.35))
            };
            for xi in x..(x + run).min(w) {
                let cell = &mut self.heat[bottom + xi];
                *cell = v.unwrap_or((*cell - 0.08).max(0.0));
            }
            x += run;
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
        self.sparks.clear();
    }

    fn update(&mut self, dt: f32) {
        self.acc += dt;
        let mut n = 0;
        while self.acc >= STEP && n < 8 {
            self.acc -= STEP;
            self.step();
            n += 1;
        }
        self.acc = self.acc.min(STEP);

        let (w, h) = (self.w, self.h);
        if self.embers && w > 0 && self.rng.chance(dt * w as f32 * 0.04) {
            let life = self.rng.range_f(1.0, 2.5);
            self.sparks.push(Spark {
                x: self.rng.f32() * w as f32,
                y: h as f32 - 1.0,
                vx: self.rng.range_f(-5.0, 5.0),
                vy: -self.rng.range_f(25.0, 60.0),
                life,
                max: life,
            });
        }
        let wind = self.wind;
        for s in self.sparks.iter_mut() {
            s.vy += 20.0 * dt;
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
            ("1-4", "palette: classic / gas / chemical / arcane"),
            ("<- ->  a d", "wind"),
            ("[ ]  up down", "flame height"),
            ("s", "spark burst"),
            ("e", "embers on/off"),
            ("f", "extinguish / ignite"),
        ]
    }
}
