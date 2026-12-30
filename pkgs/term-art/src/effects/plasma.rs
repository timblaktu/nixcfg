//! Plasma and friends: smooth procedural color fields, one per mode.
//!
//! Every mode writes quantized colors (channels rounded to multiples of 8,
//! field values snapped to a few dozen levels) so a pixel that barely changed
//! between frames emits the identical color and the diffing renderer skips it.
//! That keeps terminal bandwidth down, which matters more for smoothness than
//! CPU does.

use std::f32::consts::TAU;

use super::{digit, Effect, Key};
use crate::canvas::{Canvas, Rgb};
use crate::palette::Lut;
use crate::rng::Rng;

#[derive(Clone, Copy, PartialEq)]
enum Mode {
    Classic,
    Tunnel,
    Lava,
    Rings,
    Aurora,
}

const MODES: [Mode; 5] = [
    Mode::Classic,
    Mode::Tunnel,
    Mode::Lava,
    Mode::Rings,
    Mode::Aurora,
];

impl Mode {
    fn name(self) -> &'static str {
        match self {
            Mode::Classic => "classic",
            Mode::Tunnel => "tunnel",
            Mode::Lava => "lava lamp",
            Mode::Rings => "rings",
            Mode::Aurora => "aurora",
        }
    }
}

/// One metaball: drifts on slow sine paths.
struct Blob {
    px: f32,
    py: f32,
    sx: f32,
    sy: f32,
    ax: f32,
    ay: f32,
    r: f32,
    hue: f32,
}

pub struct Plasma {
    t: f32,
    hue: f32,
    luts: Vec<Lut>,
    pal: usize,
    zoom: f32,
    warp: bool,
    cycle: bool,
    mode: usize,
    blobs: Vec<Blob>,
    /// Static aurora backdrop (sky, stars, hills), rebuilt on resize.
    sky: Vec<Rgb>,
    w: usize,
    ph: usize,
    rng: Rng,
}

/// Round each channel to a multiple of 8 so near-identical colors compare equal.
#[inline]
fn qc(c: Rgb) -> Rgb {
    let q = |v: u8| ((v as u16 + 4).min(255) as u8) & !7;
    Rgb(q(c.0), q(c.1), q(c.2))
}

/// Snap a value to `n` levels per unit.
#[inline]
fn qv(v: f32, n: f32) -> f32 {
    (v * n).round() / n
}

#[inline]
fn smooth(e0: f32, e1: f32, x: f32) -> f32 {
    let t = ((x - e0) / (e1 - e0)).clamp(0.0, 1.0);
    t * t * (3.0 - 2.0 * t)
}

#[inline]
fn add(a: Rgb, b: Rgb) -> Rgb {
    Rgb(
        a.0.saturating_add(b.0),
        a.1.saturating_add(b.1),
        a.2.saturating_add(b.2),
    )
}

impl Plasma {
    pub fn new() -> Plasma {
        let luts = vec![
            Lut::new(
                "rainbow",
                &[
                    (255, 0, 0),
                    (255, 255, 0),
                    (0, 255, 0),
                    (0, 255, 255),
                    (0, 0, 255),
                    (255, 0, 255),
                    (255, 0, 0),
                ],
            ),
            Lut::new(
                "synthwave",
                &[
                    (20, 0, 40),
                    (255, 0, 170),
                    (255, 120, 0),
                    (255, 230, 120),
                    (0, 230, 255),
                    (60, 0, 120),
                    (20, 0, 40),
                ],
            ),
            Lut::new(
                "ocean",
                &[
                    (0, 8, 30),
                    (0, 60, 140),
                    (0, 170, 210),
                    (190, 255, 250),
                    (0, 170, 210),
                    (0, 60, 140),
                    (0, 8, 30),
                ],
            ),
            Lut::new(
                "lava",
                &[
                    (10, 0, 0),
                    (150, 0, 0),
                    (255, 80, 0),
                    (255, 220, 80),
                    (255, 80, 0),
                    (150, 0, 0),
                    (10, 0, 0),
                ],
            ),
            Lut::new(
                "toxic",
                &[
                    (0, 15, 5),
                    (20, 160, 40),
                    (180, 255, 0),
                    (240, 255, 200),
                    (180, 255, 0),
                    (20, 160, 40),
                    (0, 15, 5),
                ],
            ),
            Lut::new(
                "ice",
                &[
                    (5, 5, 20),
                    (60, 80, 160),
                    (170, 200, 255),
                    (255, 255, 255),
                    (170, 200, 255),
                    (60, 80, 160),
                    (5, 5, 20),
                ],
            ),
        ];
        let mut p = Plasma {
            t: 0.0,
            hue: 0.0,
            luts,
            pal: 0,
            zoom: 1.0,
            warp: false,
            cycle: true,
            mode: 0,
            blobs: Vec::new(),
            sky: Vec::new(),
            w: 0,
            ph: 0,
            rng: Rng::seeded(),
        };
        p.make_blobs();
        p
    }

    fn set_pal(&mut self, i: usize) -> Option<String> {
        self.pal = i % self.luts.len();
        Some(format!("palette: {}", self.luts[self.pal].name))
    }

    fn make_blobs(&mut self) {
        let r = &mut self.rng;
        self.blobs = (0..7)
            .map(|i| Blob {
                px: r.range_f(0.0, TAU),
                py: r.range_f(0.0, TAU),
                sx: r.range_f(0.05, 0.13),
                sy: r.range_f(0.07, 0.16),
                ax: r.range_f(0.25, 0.42),
                ay: r.range_f(0.30, 0.44),
                r: r.range_f(0.75, 1.25),
                hue: i as f32 * 0.07,
            })
            .collect();
    }

    fn make_sky(&mut self) {
        let (w, ph) = (self.w, self.ph);
        let mut sky = vec![Rgb::BLACK; w * ph];
        for y in 0..ph {
            let k = y as f32 / ph.max(1) as f32;
            let c = qc(Rgb(2, 3, 14).lerp(Rgb(10, 22, 44), k));
            sky[y * w..(y + 1) * w].fill(c);
        }
        // Stars: denser and brighter toward the top.
        let n = w * ph / 90;
        for _ in 0..n {
            let x = self.rng.below(w.max(1));
            let y = (self.rng.f32().powf(1.6) * ph as f32 * 0.8) as usize;
            let b = self.rng.range_f(0.25, 1.0);
            if y < ph {
                sky[y * w + x] = qc(Rgb(200, 210, 255).scale(b));
            }
        }
        // Rolling hills silhouette.
        for x in 0..w {
            let fx = x as f32;
            let hill = 0.06 + 0.025 * (fx * 0.021 + 1.3).sin() + 0.015 * (fx * 0.067).sin();
            let top = ph as f32 * (1.0 - hill);
            for y in (top as usize).min(ph)..ph {
                sky[y * w + x] = Rgb(0, 0, 0);
            }
        }
        self.sky = sky;
    }

    fn classic(&self, c: &mut Canvas, t: f32) {
        let lut = &self.luts[self.pal];
        let s = 0.09 / self.zoom;
        let (w, ph) = (c.w, c.px_h());
        let cu = w as f32 * s * 0.5;
        let cv = ph as f32 * s * 0.5;
        // A wandering center for the radial term keeps the field from repeating.
        let ox = cu + cu * 0.6 * (t * 0.31).sin();
        let oy = cv + cv * 0.6 * (t * 0.23).cos();
        for y in 0..ph {
            let v0 = y as f32 * s;
            for x in 0..w {
                let mut u = x as f32 * s;
                let mut v = v0;
                if self.warp {
                    let wu = (v * 1.7 + t * 0.9).sin() * 0.9;
                    let wv = (u * 1.3 - t * 0.7).cos() * 0.9;
                    u += wu;
                    v += wv;
                }
                let (dx, dy) = (u - ox, v - oy);
                let val = (u + t).sin()
                    + (v * 0.9 - t * 1.3).sin()
                    + ((u + v) * 0.7 + t * 0.6).sin()
                    + ((dx * dx + dy * dy).sqrt() * 1.6 - t * 1.8).sin();
                let i = qv(val * 0.125 + 0.5, 48.0);
                c.px(x, y, qc(lut.wrap(i + self.hue)));
            }
        }
    }

    fn tunnel(&self, c: &mut Canvas, t: f32) {
        let lut = &self.luts[self.pal];
        let (w, ph) = (c.w, c.px_h());
        let m = w.min(ph) as f32;
        let cx = w as f32 * (0.5 + 0.12 * (t * 0.37).sin());
        let cy = ph as f32 * (0.5 + 0.12 * (t * 0.29).cos());
        let depth_k = m * 0.35 * self.zoom;
        let fade_r = m * 0.45;
        let spin = t * 0.06;
        for y in 0..ph {
            let dy = y as f32 + 0.5 - cy;
            for x in 0..w {
                let dx = x as f32 + 0.5 - cx;
                let r = (dx * dx + dy * dy).sqrt().max(0.5);
                let depth = depth_k / r;
                let mut ang = dy.atan2(dx) / TAU + spin;
                if self.warp {
                    ang += depth * 0.04 + 0.05 * (depth * 0.8 - t).sin();
                }
                // u runs along the tunnel (flying in), v around it.
                let u = depth + t * 0.9;
                // A soft-edged checkerboard on the tunnel wall: tile interiors
                // stay flat (cheap to redraw), only the edges sweep past.
                let tile = (u * TAU).sin() * (ang * TAU * 6.0).sin();
                let b = smooth(-0.2, 0.2, tile);
                let fade = (r / fade_r).min(1.0).powf(1.6);
                let lvl = qv(fade * (0.28 + 0.72 * b), 16.0);
                let i = qv(u * 0.07 + 0.22 * b, 24.0);
                c.px(x, y, qc(lut.wrap(i + self.hue).scale(lvl)));
            }
        }
    }

    fn lava(&self, c: &mut Canvas, t: f32) {
        let lut = &self.luts[self.pal];
        let (w, ph) = (c.w, c.px_h());
        let m = w.min(ph) as f32;
        let base_r = m * 0.13 * self.zoom;
        // Blob centers in pixel space, plus a gentle size pulse.
        let bl: Vec<(f32, f32, f32, f32)> = self
            .blobs
            .iter()
            .enumerate()
            .map(|(k, b)| {
                let x = w as f32 * (0.5 + b.ax * (t * b.sx + b.px).sin());
                let mut y = ph as f32 * (0.5 + b.ay * (t * b.sy + b.py).sin());
                if self.warp {
                    y += ph as f32 * 0.05 * (t * 0.5 + k as f32).sin();
                }
                let r = base_r * b.r * (1.0 + 0.12 * (t * 0.4 + b.px).sin());
                (x, y, r * r, b.hue)
            })
            .collect();
        let (lx, ly, lz) = (-0.45f32, -0.6f32, 0.66f32);
        // Blinn half-vector between the light and the viewer (0,0,1).
        let (hx, hy, hz) = {
            let (x, y, z) = (lx, ly, lz + 1.0);
            let n = (x * x + y * y + z * z).sqrt();
            (x / n, y / n, z / n)
        };
        let bg = lut.wrap(self.hue + 0.55).scale(0.05);
        for y in 0..ph {
            let fy = y as f32 + 0.5;
            for x in 0..w {
                let fx = x as f32 + 0.5;
                let (mut f, mut gx, mut gy, mut hw, mut wsum) = (0.0f32, 0.0, 0.0, 0.0, 0.0);
                for &(bx, by, r2, h) in &bl {
                    let (dx, dy) = (fx - bx, fy - by);
                    let d2 = dx * dx + dy * dy + 1.0;
                    let k = r2 / d2;
                    f += k;
                    let g = 2.0 * k / d2;
                    gx -= g * dx;
                    gy -= g * dy;
                    hw += h * k;
                    wsum += k;
                }
                let tint = self.hue + hw / wsum.max(1e-6);
                let glow = qv((f * 0.45).min(1.0).powi(2) * 0.22, 24.0);
                let back = add(bg, lut.wrap(tint).scale(glow));
                if f < 0.95 {
                    c.px(x, y, qc(back));
                    continue;
                }
                // Height map h = 1 - 1/f (0 at the surface, rising inside).
                let hgt = 1.0 - 1.0 / f;
                let s = base_r * 1.4 / (f * f);
                let (nx, ny, nz) = (-gx * s, -gy * s, 1.0);
                let nl = (nx * nx + ny * ny + nz * nz).sqrt();
                let (nx, ny, nz) = (nx / nl, ny / nl, nz / nl);
                let diff = (nx * lx + ny * ly + nz * lz).max(0.0);
                let spec = (nx * hx + ny * hy + nz * hz).max(0.0).powi(28);
                let body = lut.wrap(tint + 0.06 * hgt);
                let lit = add(
                    body.scale(qv(0.22 + 0.85 * diff, 20.0)),
                    Rgb::WHITE.scale(qv(spec * 0.9, 12.0)),
                );
                let a = smooth(0.95, 1.12, f);
                c.px(x, y, qc(back.lerp(lit, qv(a, 8.0))));
            }
        }
    }

    fn rings(&self, c: &mut Canvas, t: f32) {
        let lut = &self.luts[self.pal];
        let (w, ph) = (c.w, c.px_h());
        let k = 0.42 / self.zoom;
        let src: [(f32, f32); 3] = [
            (
                w as f32 * (0.5 + 0.35 * (t * 0.13).sin()),
                ph as f32 * (0.5 + 0.30 * (t * 0.17).cos()),
            ),
            (
                w as f32 * (0.5 + 0.30 * (t * 0.11 + 2.0).cos()),
                ph as f32 * (0.5 + 0.35 * (t * 0.09 + 1.0).sin()),
            ),
            (
                w as f32 * (0.5 + 0.40 * (t * 0.07 + 4.0).sin()),
                ph as f32 * (0.5 + 0.25 * (t * 0.15 + 3.0).sin()),
            ),
        ];
        for y in 0..ph {
            let fy = y as f32;
            for x in 0..w {
                let mut fx = x as f32;
                let mut gy = fy;
                if self.warp {
                    fx += 3.0 * (gy * 0.08 + t * 0.7).sin();
                    gy += 3.0 * (fx * 0.06 - t * 0.5).cos();
                }
                let mut v = 0.0;
                for (i, &(sx, sy)) in src.iter().enumerate() {
                    let d = ((fx - sx).powi(2) + (gy - sy).powi(2)).sqrt();
                    v += (d * k - t * (1.1 + 0.2 * i as f32)).sin();
                }
                let n = v / 3.0 * 0.5 + 0.5;
                // Contour bands give the moire its crisp look.
                let band = qv(n, 10.0);
                let lvl = qv(0.18 + 0.82 * n * n, 12.0);
                c.px(x, y, qc(lut.wrap(band * 0.7 + self.hue).scale(lvl)));
            }
        }
    }

    fn aurora(&self, c: &mut Canvas, t: f32) {
        let (w, ph) = (c.w, c.px_h());
        if self.sky.len() != w * ph {
            return;
        }
        let fph = ph as f32;
        // Two curtain layers: (base height, sway, color low, color high).
        let layers = [
            (0.62f32, 0.0f32, Rgb(40, 255, 130), Rgb(120, 60, 220)),
            (0.48f32, 2.1f32, Rgb(60, 220, 200), Rgb(220, 60, 160)),
        ];
        let shift = if self.cycle { self.hue * 3.0 } else { 0.0 };
        for x in 0..w {
            let fx = x as f32;
            let mut col: [(f32, f32, Rgb, Rgb); 2] = [(0.0, 0.0, Rgb::BLACK, Rgb::BLACK); 2];
            for (li, &(base, ph0, lo, hi)) in layers.iter().enumerate() {
                let sway = 0.10 * (fx * 0.021 + t * 0.17 + ph0).sin()
                    + 0.05 * (fx * 0.057 - t * 0.29 + ph0 * 2.0).sin();
                let yb = fph * (base + sway * if self.warp { 1.8 } else { 1.0 });
                let fold =
                    (fx * 0.045 + t * 0.33 + 2.0 * (fx * 0.011 - t * 0.12 + ph0).sin()).sin();
                let ripple = 0.75 + 0.25 * (fx * 0.31 + t * 0.9 + ph0).sin();
                let inten = (0.25 + 0.75 * (0.5 + 0.5 * fold).powi(2))
                    * ripple
                    * if li == 0 { 1.3 } else { 0.9 };
                let hue_mix = (0.5 + 0.5 * (shift + fx * 0.004 + ph0).sin()) * 0.35;
                col[li] = (yb, inten, lo.lerp(hi, hue_mix), hi);
            }
            for y in 0..ph {
                let fy = y as f32;
                let mut px = self.sky[y * w + x];
                if px == Rgb(0, 0, 0) && fy > fph * 0.85 {
                    c.px(x, y, px); // hills stay black
                    continue;
                }
                for &(yb, inten, lo, hi) in &col {
                    let above = yb - fy;
                    let prof = if above < 0.0 {
                        (above * 0.35).exp()
                    } else {
                        (-above / (fph * 0.28)).exp()
                    };
                    let lvl = qv(inten * prof, 24.0);
                    if lvl > 0.0 {
                        let hgt = (above / (fph * 0.45)).clamp(0.0, 1.0);
                        px = add(px, lo.lerp(hi, hgt).scale(lvl));
                    }
                }
                c.px(x, y, qc(px));
            }
        }
    }
}

fn onoff(b: bool) -> &'static str {
    if b {
        "on"
    } else {
        "off"
    }
}

impl Effect for Plasma {
    fn name(&self) -> &'static str {
        "plasma"
    }

    fn resize(&mut self, w: usize, h: usize) {
        self.w = w;
        self.ph = h * 2;
        self.make_sky();
    }

    fn update(&mut self, dt: f32) {
        // Default pace is deliberately calm: slower fields change fewer cells
        // per frame, which keeps output smooth on slow terminal links.
        self.t += dt * 0.6;
        if self.cycle {
            self.hue += dt * 0.025;
        }
    }

    fn draw(&self, c: &mut Canvas) {
        let t = self.t;
        match MODES[self.mode] {
            Mode::Classic => self.classic(c, t),
            Mode::Tunnel => self.tunnel(c, t),
            Mode::Lava => self.lava(c, t),
            Mode::Rings => self.rings(c, t),
            Mode::Aurora => self.aurora(c, t),
        }
    }

    fn key(&mut self, k: Key) -> Option<String> {
        if let Some(i) = digit(k) {
            return if i < self.luts.len() {
                self.set_pal(i)
            } else {
                None
            };
        }
        match k {
            Key::Char('m') => {
                self.mode = (self.mode + 1) % MODES.len();
                if MODES[self.mode] == Mode::Lava {
                    self.make_blobs();
                }
                Some(format!("mode: {}", MODES[self.mode].name()))
            }
            Key::Char('p') => self.set_pal(self.pal + 1),
            Key::Char('[') => {
                self.zoom = (self.zoom / 1.25).max(0.2);
                Some(format!("zoom {:.2}", self.zoom))
            }
            Key::Char(']') => {
                self.zoom = (self.zoom * 1.25).min(6.0);
                Some(format!("zoom {:.2}", self.zoom))
            }
            Key::Char('w') => {
                self.warp = !self.warp;
                Some(format!("warp {}", onoff(self.warp)))
            }
            Key::Char('c') => {
                self.cycle = !self.cycle;
                Some(format!("color cycling {}", onoff(self.cycle)))
            }
            _ => None,
        }
    }

    fn help(&self) -> &'static [(&'static str, &'static str)] {
        &[
            ("m", "mode: classic / tunnel / lava lamp / rings / aurora"),
            ("1-6  p", "pick / next palette (not aurora)"),
            ("[  ]", "zoom out / in"),
            ("w", "warp / twist on/off"),
            ("c", "color cycling on/off"),
        ]
    }
}
