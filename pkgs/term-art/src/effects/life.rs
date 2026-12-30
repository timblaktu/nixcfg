use super::{digit, Effect, Key};
use crate::canvas::{Canvas, Rgb};
use crate::palette::Lut;
use crate::rng::Rng;

struct Rule {
    name: &'static str,
    code: &'static str,
    /// Bit n set = a dead cell with n live neighbours is born.
    birth: u16,
    /// Bit n set = a live cell with n live neighbours survives.
    survive: u16,
    density: f32,
}

const fn bits(ns: &[u8]) -> u16 {
    let mut m = 0u16;
    let mut i = 0;
    while i < ns.len() {
        m |= 1 << ns[i];
        i += 1;
    }
    m
}

const RULES: [Rule; 6] = [
    Rule {
        name: "Conway",
        code: "B3/S23",
        birth: bits(&[3]),
        survive: bits(&[2, 3]),
        density: 0.3,
    },
    Rule {
        name: "HighLife",
        code: "B36/S23",
        birth: bits(&[3, 6]),
        survive: bits(&[2, 3]),
        density: 0.3,
    },
    Rule {
        name: "Day & Night",
        code: "B3678/S34678",
        birth: bits(&[3, 6, 7, 8]),
        survive: bits(&[3, 4, 6, 7, 8]),
        density: 0.5,
    },
    Rule {
        name: "Seeds",
        code: "B2/S",
        birth: bits(&[2]),
        survive: 0,
        density: 0.03,
    },
    Rule {
        name: "Move",
        code: "B368/S245",
        birth: bits(&[3, 6, 8]),
        survive: bits(&[2, 4, 5]),
        density: 0.3,
    },
    Rule {
        name: "Coral",
        code: "B3/S45678",
        birth: bits(&[3]),
        survive: bits(&[4, 5, 6, 7, 8]),
        density: 0.15,
    },
];

/// Generations that may repeat a recent state before an auto-reseed.
const STUCK_LIMIT: u32 = 90;

pub struct Life {
    w: usize,
    h: usize, // pixels
    alive: Vec<u8>,
    next: Vec<u8>,
    age: Vec<u16>,
    ghost: Vec<f32>,
    rule: usize,
    luts: Vec<Lut>,
    pal: usize,
    rng: Rng,
    acc: f32,
    gps: f32,
    auto: bool,
    ring: [u64; 16],
    ring_i: usize,
    stuck: u32,
    toast: Option<String>,
}

impl Life {
    pub fn new() -> Life {
        let luts = vec![
            Lut::new(
                "neon",
                &[
                    (255, 255, 255),
                    (0, 255, 200),
                    (0, 140, 255),
                    (130, 0, 255),
                    (70, 0, 140),
                ],
            ),
            Lut::new(
                "ember",
                &[
                    (255, 255, 220),
                    (255, 220, 60),
                    (255, 120, 0),
                    (200, 30, 0),
                    (90, 0, 0),
                ],
            ),
            Lut::new(
                "forest",
                &[
                    (230, 255, 170),
                    (110, 230, 70),
                    (30, 160, 60),
                    (10, 90, 50),
                    (5, 50, 35),
                ],
            ),
            Lut::new(
                "candy",
                &[
                    (255, 255, 255),
                    (255, 140, 210),
                    (190, 90, 255),
                    (90, 60, 200),
                    (40, 30, 110),
                ],
            ),
            Lut::new(
                "mono",
                &[
                    (255, 255, 255),
                    (200, 200, 200),
                    (140, 140, 140),
                    (90, 90, 90),
                    (50, 50, 50),
                ],
            ),
        ];
        Life {
            w: 0,
            h: 0,
            alive: Vec::new(),
            next: Vec::new(),
            age: Vec::new(),
            ghost: Vec::new(),
            rule: 0,
            luts,
            pal: 0,
            rng: Rng::seeded(),
            acc: 0.0,
            gps: 20.0,
            auto: true,
            ring: [0; 16],
            ring_i: 0,
            stuck: 0,
            toast: None,
        }
    }

    fn seed(&mut self) {
        let p = RULES[self.rule].density;
        for i in 0..self.alive.len() {
            self.alive[i] = self.rng.chance(p) as u8;
            self.age[i] = 0;
        }
        self.ring = [0; 16];
        self.stuck = 0;
    }

    fn gliders(&mut self, n: usize) {
        let (w, h) = (self.w, self.h);
        if w < 4 || h < 4 {
            return;
        }
        const SHAPE: [(isize, isize); 5] = [(1, 0), (2, 1), (0, 2), (1, 2), (2, 2)];
        for _ in 0..n {
            let (ox, oy) = (self.rng.below(w) as isize, self.rng.below(h) as isize);
            let fx = if self.rng.chance(0.5) { -1 } else { 1 };
            let fy = if self.rng.chance(0.5) { -1 } else { 1 };
            for (dx, dy) in SHAPE {
                let x = (ox + dx * fx).rem_euclid(w as isize) as usize;
                let y = (oy + dy * fy).rem_euclid(h as isize) as usize;
                self.alive[y * w + x] = 1;
                self.age[y * w + x] = 0;
            }
        }
        self.stuck = 0;
    }

    fn step(&mut self) {
        let (w, h) = (self.w, self.h);
        if w == 0 || h == 0 {
            return;
        }
        let r = &RULES[self.rule];
        let a = &self.alive;
        let next = &mut self.next;
        let age = &mut self.age;
        let ghost = &mut self.ghost;
        for y in 0..h {
            let (ym, yp) = ((y + h - 1) % h * w, (y + 1) % h * w);
            let yc = y * w;
            for x in 0..w {
                let (xm, xp) = ((x + w - 1) % w, (x + 1) % w);
                let n = a[ym + xm]
                    + a[ym + x]
                    + a[ym + xp]
                    + a[yc + xm]
                    + a[yc + xp]
                    + a[yp + xm]
                    + a[yp + x]
                    + a[yp + xp];
                let i = yc + x;
                let was = a[i] == 1;
                let mask = if was { r.survive } else { r.birth };
                let now = ((mask >> n) & 1) as u8;
                next[i] = now;
                if now == 1 {
                    age[i] = if was { age[i].saturating_add(1) } else { 0 };
                } else if was {
                    ghost[i] = 1.0;
                    age[i] = 0;
                }
            }
        }
        std::mem::swap(&mut self.alive, &mut self.next);

        // Detect extinction or short-period repetition (still lifes, blinkers).
        let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
        let mut pop = 0usize;
        for (i, &v) in self.alive.iter().enumerate() {
            if v == 1 {
                pop += 1;
                hash = (hash ^ i as u64).wrapping_mul(0x0100_0000_01b3);
            }
        }
        if self.ring.contains(&hash) {
            self.stuck += 1;
        } else {
            self.stuck = 0;
        }
        self.ring[self.ring_i] = hash;
        self.ring_i = (self.ring_i + 1) % self.ring.len();
        if self.auto && (pop == 0 || self.stuck > STUCK_LIMIT) {
            self.seed();
            self.toast = Some("settled - reseeded".into());
        }
    }
}

impl Effect for Life {
    fn name(&self) -> &'static str {
        "life"
    }

    fn resize(&mut self, w: usize, h: usize) {
        self.w = w;
        self.h = h * 2;
        let n = self.w * self.h;
        self.alive = vec![0; n];
        self.next = vec![0; n];
        self.age = vec![0; n];
        self.ghost = vec![0.0; n];
        self.seed();
    }

    fn update(&mut self, dt: f32) {
        for g in self.ghost.iter_mut() {
            *g = (*g - dt * 1.2).max(0.0);
        }
        self.acc += dt * self.gps;
        let mut n = 0;
        while self.acc >= 1.0 && n < 6 {
            self.acc -= 1.0;
            self.step();
            n += 1;
        }
        self.acc = self.acc.min(1.0);
    }

    fn draw(&self, c: &mut Canvas) {
        let lut = &self.luts[self.pal];
        let ghost_col = lut.at(0.55);
        let (w, h) = (self.w.min(c.w), self.h.min(c.px_h()));
        for y in 0..h {
            for x in 0..w {
                let i = y * self.w + x;
                let col = if self.alive[i] == 1 {
                    lut.at(self.age[i] as f32 / 80.0)
                } else if self.ghost[i] > 0.0 {
                    ghost_col.scale(self.ghost[i] * 0.45)
                } else {
                    Rgb::BLACK
                };
                c.px(x, y, col);
            }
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
            Key::Char('r') => {
                self.seed();
                Some("reseeded".into())
            }
            Key::Char('m') => {
                self.rule = (self.rule + 1) % RULES.len();
                self.seed();
                let r = &RULES[self.rule];
                Some(format!("rule: {} {}", r.name, r.code))
            }
            Key::Char('s') => {
                self.step();
                None
            }
            Key::Char('g') => {
                self.gliders(10);
                Some("gliders!".into())
            }
            Key::Char('a') => {
                self.auto = !self.auto;
                Some(format!(
                    "auto-reseed {}",
                    if self.auto { "on" } else { "off" }
                ))
            }
            Key::Char('[') => {
                self.gps = (self.gps / 1.5).max(1.0);
                Some(format!("{:.0} generations/s", self.gps))
            }
            Key::Char(']') => {
                self.gps = (self.gps * 1.5).min(120.0);
                Some(format!("{:.0} generations/s", self.gps))
            }
            _ => None,
        }
    }

    fn take_toast(&mut self) -> Option<String> {
        self.toast.take()
    }

    fn help(&self) -> &'static [(&'static str, &'static str)] {
        &[
            ("1-5", "palette: neon / ember / forest / candy / mono"),
            ("m", "next rule (Conway, HighLife, Day & Night, ...)"),
            ("r", "reseed"),
            ("g", "drop gliders"),
            ("s", "single step (handy while paused)"),
            ("a", "auto-reseed when settled on/off"),
            ("[  ]", "slower / faster generations"),
        ]
    }
}
