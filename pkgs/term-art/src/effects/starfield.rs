//! Starfield: perspective-projected stars flying at the viewer (warp, cruise,
//! nebula) or a side-scrolling multi-layer starscape (parallax).
//!
//! Stars are splatted with sub-pixel (bilinear) weights into a float buffer so
//! slow motion glides instead of hopping pixel to pixel. Most of the screen
//! stays pure black, which keeps the diffing renderer's output small; the
//! nebula background evolves slowly and is quantized with a fixed dither so
//! most of its cells do not change from frame to frame.

use super::{digit, Effect, Key};
use crate::canvas::{Canvas, Rgb};
use crate::rng::Rng;

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    Warp,
    Cruise,
    Nebula,
    Parallax,
}

const MODES: [Mode; 4] = [Mode::Warp, Mode::Cruise, Mode::Nebula, Mode::Parallax];

impl Mode {
    fn name(self) -> &'static str {
        match self {
            Mode::Warp => "warp",
            Mode::Cruise => "cruise",
            Mode::Nebula => "nebula",
            Mode::Parallax => "parallax",
        }
    }

    /// Forward speed in depth units per second (3D modes).
    fn speed(self) -> f32 {
        match self {
            Mode::Warp => 1.5,
            Mode::Cruise => 0.16,
            Mode::Nebula => 0.06,
            Mode::Parallax => 1.0,
        }
    }

    /// Streak length as seconds of travel drawn behind each star.
    fn trail(self) -> f32 {
        match self {
            Mode::Warp => 0.22,
            Mode::Cruise => 0.08,
            Mode::Nebula => 0.06,
            Mode::Parallax => 0.05,
        }
    }

    /// Slow roll of the field, radians per second.
    fn roll(self) -> f32 {
        match self {
            Mode::Warp => 0.10,
            Mode::Cruise => 0.025,
            Mode::Nebula => 0.012,
            Mode::Parallax => 0.0,
        }
    }
}

const SCHEMES: [&str; 4] = ["natural", "ice", "ember", "neon"];

/// Nebula colors per scheme: two gas colors and a bright core.
const NEB: [[(f32, f32, f32); 3]; 4] = [
    [(0.85, 0.20, 0.55), (0.20, 0.30, 0.95), (1.0, 0.75, 0.85)],
    [(0.10, 0.65, 0.75), (0.25, 0.30, 0.95), (0.80, 0.95, 1.0)],
    [(0.95, 0.40, 0.10), (0.70, 0.08, 0.20), (1.0, 0.85, 0.55)],
    [(0.60, 0.15, 0.95), (0.10, 0.85, 0.45), (0.95, 0.80, 1.0)],
];

/// 4x4 ordered-dither thresholds in [0, 1).
const BAYER: [[f32; 4]; 4] = [
    [0.0 / 16.0, 8.0 / 16.0, 2.0 / 16.0, 10.0 / 16.0],
    [12.0 / 16.0, 4.0 / 16.0, 14.0 / 16.0, 6.0 / 16.0],
    [3.0 / 16.0, 11.0 / 16.0, 1.0 / 16.0, 9.0 / 16.0],
    [15.0 / 16.0, 7.0 / 16.0, 13.0 / 16.0, 5.0 / 16.0],
];

struct Star {
    // 3D modes: x, y in projection units, z depth in (0, 1].
    // Parallax: x, y in pixels, z = layer 0..LAYERS-1.
    x: f32,
    y: f32,
    z: f32,
    /// Color seed in [0, 1).
    seed: f32,
    /// Brightness multiplier.
    mag: f32,
    /// Twinkle phase.
    ph: f32,
}

const LAYERS: usize = 4;
const LAYER_SPEED: [f32; LAYERS] = [5.0, 12.0, 26.0, 60.0];
const LAYER_MAG: [f32; LAYERS] = [0.4, 0.6, 0.8, 1.0];
const NEB_STEP: f32 = 1.0 / 8.0;

pub struct Starfield {
    w: usize,
    h: usize, // pixels
    rng: Rng,
    mode: usize,
    scheme: usize,
    stars: Vec<Star>,
    /// Current forward speed; eases toward the mode's target (warp ramp).
    v: f32,
    boost: f32,
    roll: f32,
    /// Vanishing-point offset in [-1, 1] (3D) or scroll direction (parallax).
    aim: (f32, f32),
    aim_now: (f32, f32),
    t: f32,
    neb_alpha: f32,
    neb_acc: f32,
    neb: Vec<[f32; 3]>,
    buf: Vec<[f32; 3]>,
}

impl Starfield {
    pub fn new() -> Starfield {
        Starfield {
            w: 0,
            h: 0,
            rng: Rng::seeded(),
            mode: 0,
            scheme: 0,
            stars: Vec::new(),
            v: Mode::Cruise.speed(),
            boost: 1.0,
            roll: 0.0,
            aim: (0.0, 0.0),
            aim_now: (0.0, 0.0),
            t: 0.0,
            neb_alpha: 0.0,
            neb_acc: NEB_STEP,
            neb: Vec::new(),
            buf: Vec::new(),
        }
    }

    fn m(&self) -> Mode {
        MODES[self.mode]
    }

    /// Focal length in pixels: x = +-1 at z = 1 spans the wider screen axis.
    fn focal(&self) -> f32 {
        (self.w.max(self.h) as f32 * 0.5).max(1.0)
    }

    fn center(&self) -> (f32, f32) {
        (
            self.w as f32 * 0.5 + self.aim_now.0 * self.w as f32 * 0.35,
            self.h as f32 * 0.5 + self.aim_now.1 * self.h as f32 * 0.35,
        )
    }

    fn spawn3d(&mut self, far: bool) -> Star {
        let f = self.focal();
        let rx = (self.w as f32 * 0.5 / f) * 1.5;
        let ry = (self.h as f32 * 0.5 / f) * 1.5;
        let z = if far {
            self.rng.range_f(0.85, 1.0)
        } else {
            self.rng.range_f(0.04, 1.0)
        };
        Star {
            x: self.rng.range_f(-rx, rx),
            y: self.rng.range_f(-ry, ry),
            z,
            seed: self.rng.f32(),
            mag: self.rng.range_f(0.55, 1.0),
            ph: self.rng.range_f(0.0, 6.283),
        }
    }

    fn spawn_flat(&mut self, layer: usize) -> Star {
        Star {
            x: self.rng.f32() * self.w as f32,
            y: self.rng.f32() * self.h as f32,
            z: layer as f32,
            seed: self.rng.f32(),
            mag: LAYER_MAG[layer] * self.rng.range_f(0.6, 1.0),
            ph: self.rng.range_f(0.0, 6.283),
        }
    }

    fn reset(&mut self) {
        self.stars.clear();
        if self.w == 0 || self.h == 0 {
            return;
        }
        let area = (self.w * self.h) as f32;
        if self.m() == Mode::Parallax {
            // More stars in the slow, dim layers than in the near ones.
            let base = (area / 55.0).clamp(30.0, 2500.0);
            for (layer, share) in [0.42, 0.3, 0.18, 0.1].iter().enumerate() {
                for _ in 0..(base * share) as usize {
                    let s = self.spawn_flat(layer);
                    self.stars.push(s);
                }
            }
            self.aim = (1.0, 0.0);
        } else {
            let n = (area / 28.0).clamp(40.0, 3000.0) as usize;
            for _ in 0..n {
                let s = self.spawn3d(false);
                self.stars.push(s);
            }
            self.aim = (0.0, 0.0);
        }
        self.aim_now = self.aim;
    }

    fn star_color(&self, seed: f32) -> (f32, f32, f32) {
        fn pick(stops: &[(f32, f32, f32)], s: f32) -> (f32, f32, f32) {
            let t = s.clamp(0.0, 1.0) * (stops.len() - 1) as f32;
            let k = (t as usize).min(stops.len() - 2);
            let f = t - k as f32;
            let (a, b) = (stops[k], stops[k + 1]);
            (
                a.0 + (b.0 - a.0) * f,
                a.1 + (b.1 - a.1) * f,
                a.2 + (b.2 - a.2) * f,
            )
        }
        match (self.scheme, self.m()) {
            // Warp tints everything blue-white.
            (0, Mode::Warp) => pick(
                &[(0.75, 0.85, 1.0), (1.0, 1.0, 1.0), (0.6, 0.75, 1.0)],
                seed,
            ),
            // Star temperatures: mostly blue-white and white, a few warm ones.
            (0, _) => pick(
                &[
                    (0.68, 0.78, 1.0),
                    (1.0, 1.0, 1.0),
                    (1.0, 0.95, 0.72),
                    (1.0, 0.75, 0.45),
                    (1.0, 0.5, 0.38),
                ],
                seed * seed,
            ),
            (1, _) => pick(
                &[(0.55, 0.8, 1.0), (0.85, 0.97, 1.0), (0.45, 1.0, 0.95)],
                seed,
            ),
            (2, _) => pick(&[(1.0, 0.9, 0.6), (1.0, 0.65, 0.3), (1.0, 0.42, 0.3)], seed),
            _ => {
                let c = Rgb::hsv(seed, 0.55, 1.0);
                (c.0 as f32 / 255.0, c.1 as f32 / 255.0, c.2 as f32 / 255.0)
            }
        }
    }

    /// Add `c * k` at a sub-pixel position with bilinear weights.
    #[inline]
    fn splat(buf: &mut [[f32; 3]], w: usize, h: usize, x: f32, y: f32, c: (f32, f32, f32), k: f32) {
        let (x, y) = (x - 0.5, y - 0.5);
        let (x0, y0) = (x.floor(), y.floor());
        let (fx, fy) = (x - x0, y - y0);
        let (xi, yi) = (x0 as isize, y0 as isize);
        for (dx, dy, wt) in [
            (0, 0, (1.0 - fx) * (1.0 - fy)),
            (1, 0, fx * (1.0 - fy)),
            (0, 1, (1.0 - fx) * fy),
            (1, 1, fx * fy),
        ] {
            let (px, py) = (xi + dx, yi + dy);
            if px < 0 || py < 0 || px as usize >= w || py as usize >= h {
                continue;
            }
            let p = &mut buf[py as usize * w + px as usize];
            let a = wt * k;
            p[0] += c.0 * a;
            p[1] += c.1 * a;
            p[2] += c.2 * a;
        }
    }

    /// A point star: one crisp pixel at full brightness. Bilinear splatting
    /// spread slow stars over 2x2 pixels at a quarter of their brightness,
    /// which read as dim smudges.
    #[inline]
    fn dot(buf: &mut [[f32; 3]], w: usize, h: usize, x: f32, y: f32, c: (f32, f32, f32), k: f32) {
        if x < 0.0 || y < 0.0 || x as usize >= w || y as usize >= h {
            return;
        }
        let p = &mut buf[y as usize * w + x as usize];
        p[0] += c.0 * k;
        p[1] += c.1 * k;
        p[2] += c.2 * k;
    }

    /// A streak from (x0, y0) (head, brightest) to (x1, y1) (tail, faded).
    fn streak(&mut self, x0: f32, y0: f32, x1: f32, y1: f32, c: (f32, f32, f32), k: f32) {
        let (w, h) = (self.w, self.h);
        let len = ((x1 - x0).powi(2) + (y1 - y0).powi(2)).sqrt();
        let n = (len * 1.4).ceil().max(1.0) as usize;
        // Keep the total light of a streak bounded so long streaks are not
        // blinding, but never dimmer per step than a faint line.
        let per = (k * 1.4 / n as f32).max(k * 0.35).min(k);
        for i in 0..=n {
            let t = i as f32 / n as f32;
            let fade = (1.0 - t).powf(1.3);
            Self::splat(
                &mut self.buf,
                w,
                h,
                x0 + (x1 - x0) * t,
                y0 + (y1 - y0) * t,
                c,
                per * fade,
            );
        }
    }

    fn glow(&mut self, x: f32, y: f32, c: (f32, f32, f32), k: f32, r: f32) {
        let (w, h) = (self.w, self.h);
        let ri = r.ceil() as isize;
        for dy in -ri..=ri {
            for dx in -ri..=ri {
                if dx == 0 && dy == 0 {
                    continue;
                }
                let d2 = (dx * dx + dy * dy) as f32;
                let fall = (1.0 - d2.sqrt() / (r + 1.0)).max(0.0);
                if fall > 0.0 {
                    Self::splat(
                        &mut self.buf,
                        w,
                        h,
                        x + dx as f32,
                        y + dy as f32,
                        c,
                        k * fall * fall * 0.45,
                    );
                }
            }
        }
    }

    fn update_nebula(&mut self) {
        let (w, h) = (self.w, self.h);
        if self.neb.len() != w * h {
            self.neb = vec![[0.0; 3]; w * h];
        }
        let f = self.focal();
        let (cx, cy) = (w as f32 * 0.5, h as f32 * 0.5);
        let t = self.t;
        let [ca, cb, cc] = NEB[self.scheme];
        // Very slow approach: the gas swells as we drift into it.
        let scale = 2.2 / (1.0 + (t * 0.004).min(1.5));
        let (ox, oy) = (self.aim_now.0 * 0.6 + t * 0.006, self.aim_now.1 * 0.6);
        for y in 0..h {
            let v = (y as f32 - cy) / f * scale + oy;
            for x in 0..w {
                let u = (x as f32 - cx) / f * scale + ox;
                let f1 = (u * 1.3 + 1.7 * (v * 0.9 + t * 0.05).sin() + t * 0.02).sin();
                let f2 = (v * 1.6 + 1.5 * (u * 0.7 - t * 0.04).sin() - t * 0.03).sin();
                let f3 = ((u - v) * 2.4 + 1.2 * (u * 1.9).sin() + t * 0.06).sin();
                let d = (f1 + f2) * 0.38 + f3 * 0.24;
                let dens = ((d + 0.15) / 1.0).clamp(0.0, 1.0);
                let dens = dens * dens * (3.0 - 2.0 * dens);
                let mix = ((f1 - f2) * 0.25 + 0.5).clamp(0.0, 1.0);
                let core = dens.powi(4) * 0.5;
                let k = dens * 0.42;
                let mut c = [0.0f32; 3];
                for (i, ch) in c.iter_mut().enumerate() {
                    let a = [ca.0, ca.1, ca.2][i];
                    let b = [cb.0, cb.1, cb.2][i];
                    let hi = [cc.0, cc.1, cc.2][i];
                    *ch = (a + (b - a) * mix) * k + hi * core * 0.35;
                }
                // Quantize to steps of 8/255 with a fixed dither: banding is
                // hidden, and slow drift changes only a few cells per update.
                let th = BAYER[y & 3][x & 3];
                for ch in c.iter_mut() {
                    let q = ((*ch * 255.0 / 8.0) + th).floor() * 8.0;
                    *ch = q.max(0.0) / 255.0;
                }
                self.neb[y * w + x] = c;
            }
        }
    }

    fn update3d(&mut self, dt: f32) {
        let mode = self.m();
        let f = self.focal();
        let (cx, cy) = self.center();
        let (w, h) = (self.w as f32, self.h as f32);
        let v = self.v * self.boost;
        let dz = v * dt;
        let trail = (v * mode.trail()).min(0.6);
        let (sr, cr) = self.roll.sin_cos();
        let mut stars = std::mem::take(&mut self.stars);
        for i in 0..stars.len() {
            stars[i].z -= dz;
            let mut s = &stars[i];
            let proj = |x: f32, y: f32, z: f32| {
                let (rx, ry) = (x * cr - y * sr, x * sr + y * cr);
                (cx + rx / z * f, cy + ry / z * f)
            };
            let (mut sx, mut sy) = proj(s.x, s.y, s.z.max(0.01));
            let margin = 4.0;
            if s.z < 0.03 || sx < -margin || sy < -margin || sx > w + margin || sy > h + margin {
                stars[i] = self.spawn3d(true);
                s = &stars[i];
                (sx, sy) = proj(s.x, s.y, s.z);
            }
            // Brightness grows as the star approaches; > 1 blooms to white.
            let near = ((1.05 - s.z) / 1.05).clamp(0.0, 1.0);
            let mut b = s.mag * near.powf(1.6) * 1.6;
            if mode != Mode::Warp {
                // Far stars stay visible as a backdrop instead of fading out.
                b = b.max(s.mag * 0.9);
                b *= 0.85 + 0.15 * (self.t * 2.3 + s.ph).sin();
            }
            let mut c = self.star_color(s.seed);
            if b > 1.0 {
                let wgt = ((b - 1.0) * 0.6).min(1.0);
                c = (
                    c.0 + (1.0 - c.0) * wgt,
                    c.1 + (1.0 - c.1) * wgt,
                    c.2 + (1.0 - c.2) * wgt,
                );
            }
            let tz = (s.z + trail).min(1.3);
            let (tx, ty) = proj(s.x, s.y, tz);
            let tail_len = ((tx - sx).powi(2) + (ty - sy).powi(2)).sqrt();
            if tail_len > 0.8 {
                let tc = if mode == Mode::Warp {
                    // Tails shift toward deep blue.
                    (c.0 * 0.55, c.1 * 0.7, c.2)
                } else {
                    c
                };
                self.streak(sx, sy, tx, ty, tc, b);
            } else {
                let w_ = self.w;
                let h_ = self.h;
                Self::dot(&mut self.buf, w_, h_, sx, sy, c, b);
            }
            if s.z < 0.3 {
                let g = (0.3 - s.z) / 0.3;
                let r = if s.z < 0.1 { 2.0 } else { 1.0 };
                self.glow(sx, sy, c, b * g, r);
            }
        }
        self.stars = stars;
    }

    fn update_flat(&mut self, dt: f32) {
        let (w, h) = (self.w as f32, self.h as f32);
        let (ax, ay) = self.aim_now;
        let mut stars = std::mem::take(&mut self.stars);
        for s in stars.iter_mut() {
            let layer = s.z as usize;
            let sp = LAYER_SPEED[layer] * self.boost;
            let (vx, vy) = (-ax * sp, -ay * sp);
            s.x = (s.x + vx * dt).rem_euclid(w);
            s.y = (s.y + vy * dt).rem_euclid(h);
            let mut b = s.mag;
            if layer < 2 {
                b *= 0.7 + 0.3 * (self.t * (1.5 + s.seed * 2.0) + s.ph).sin();
            }
            let c = self.star_color(s.seed);
            let (tx, ty) = (
                s.x - vx * Mode::Parallax.trail(),
                s.y - vy * Mode::Parallax.trail(),
            );
            if ((tx - s.x).powi(2) + (ty - s.y).powi(2)) > 1.0 {
                self.streak(s.x, s.y, tx, ty, c, b);
            } else {
                let (w_, h_) = (self.w, self.h);
                Self::dot(&mut self.buf, w_, h_, s.x, s.y, c, b);
            }
            if layer == LAYERS - 1 {
                self.glow(s.x, s.y, c, b * 0.6, 1.0);
            }
        }
        self.stars = stars;
    }
}

impl Effect for Starfield {
    fn name(&self) -> &'static str {
        "starfield"
    }

    fn resize(&mut self, w: usize, h: usize) {
        self.w = w;
        self.h = h * 2;
        self.buf = vec![[0.0; 3]; self.w * self.h];
        self.neb.clear();
        self.neb_acc = NEB_STEP;
        self.reset();
    }

    fn update(&mut self, dt: f32) {
        if self.w == 0 || self.h == 0 {
            return;
        }
        let mode = self.m();
        self.t += dt;
        // Ease speed toward the mode's target: entering warp ramps up over
        // a couple of seconds, leaving it decelerates.
        let tau = if self.v < mode.speed() { 1.6 } else { 0.8 };
        self.v += (mode.speed() - self.v) * (1.0 - (-dt / tau).exp());
        self.roll += mode.roll() * dt * self.boost.sqrt();
        let k = 1.0 - (-dt / 0.6).exp();
        self.aim_now.0 += (self.aim.0 - self.aim_now.0) * k;
        self.aim_now.1 += (self.aim.1 - self.aim_now.1) * k;

        let target = if mode == Mode::Nebula { 1.0 } else { 0.0 };
        self.neb_alpha += (target - self.neb_alpha) * (1.0 - (-dt / 1.2).exp());
        if self.neb_alpha < 0.01 && target == 0.0 {
            self.neb_alpha = 0.0;
        }

        // Background.
        if self.neb_alpha > 0.0 {
            self.neb_acc += dt;
            if self.neb_acc >= NEB_STEP || self.neb.len() != self.w * self.h {
                self.neb_acc = 0.0;
                self.update_nebula();
            }
            // Fading in/out: quantize alpha so the fade happens in a few
            // visible steps rather than changing every cell every frame.
            let a = (self.neb_alpha * 16.0).round() / 16.0;
            for (p, n) in self.buf.iter_mut().zip(self.neb.iter()) {
                *p = [n[0] * a, n[1] * a, n[2] * a];
            }
        } else {
            self.buf.fill([0.0; 3]);
        }

        if mode == Mode::Parallax {
            self.update_flat(dt);
        } else {
            self.update3d(dt);
        }
    }

    fn draw(&self, c: &mut Canvas) {
        let (w, h) = (self.w.min(c.w), self.h.min(c.px_h()));
        for y in 0..h {
            for x in 0..w {
                let p = self.buf[y * self.w + x];
                let q = |v: f32| (v.clamp(0.0, 1.0) * 255.0) as u8;
                let rgb = Rgb(q(p[0]), q(p[1]), q(p[2]));
                // Drop near-black specks from splat edges: they cost bytes
                // and are invisible.
                if rgb.0 as u16 + rgb.1 as u16 + rgb.2 as u16 > 24 {
                    c.px(x, y, rgb);
                }
            }
        }
    }

    fn key(&mut self, k: Key) -> Option<String> {
        if let Some(i) = digit(k) {
            if i < SCHEMES.len() {
                self.scheme = i;
                self.neb_acc = NEB_STEP;
                return Some(format!("colors: {}", SCHEMES[i]));
            }
            return None;
        }
        let parallax = self.m() == Mode::Parallax;
        let step = 0.5;
        match k {
            Key::Char('m') | Key::Char('M') => {
                let was_flat = parallax;
                self.mode = if k == Key::Char('m') {
                    (self.mode + 1) % MODES.len()
                } else {
                    (self.mode + MODES.len() - 1) % MODES.len()
                };
                if was_flat != (self.m() == Mode::Parallax) {
                    self.reset();
                }
                Some(format!("mode: {}", self.m().name()))
            }
            Key::Left => {
                self.aim.0 = (self.aim.0 - step).max(-1.0);
                None
            }
            Key::Right => {
                self.aim.0 = (self.aim.0 + step).min(1.0);
                None
            }
            Key::Up => {
                self.aim.1 = (self.aim.1 - step).max(-1.0);
                None
            }
            Key::Down => {
                self.aim.1 = (self.aim.1 + step).min(1.0);
                None
            }
            Key::Char('c') => {
                self.aim = if parallax { (1.0, 0.0) } else { (0.0, 0.0) };
                Some("centered".into())
            }
            Key::Char('[') => {
                self.boost = (self.boost / 1.25).max(0.2);
                Some(format!("flight speed {:.2}x", self.boost))
            }
            Key::Char(']') => {
                self.boost = (self.boost * 1.25).min(4.0);
                Some(format!("flight speed {:.2}x", self.boost))
            }
            _ => None,
        }
    }

    fn help(&self) -> &'static [(&'static str, &'static str)] {
        &[
            ("m  M", "mode: warp / cruise / nebula / parallax"),
            ("1-4", "colors: natural / ice / ember / neon"),
            ("arrows", "steer"),
            ("c", "re-center"),
            ("[  ]", "slower / faster flight"),
        ]
    }
}
