use super::{digit, Effect, Key};
use crate::canvas::Canvas;
use crate::palette::Lut;

pub struct Plasma {
    t: f32,
    hue: f32,
    luts: Vec<Lut>,
    pal: usize,
    zoom: f32,
    warp: bool,
    cycle: bool,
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
        Plasma {
            t: 0.0,
            hue: 0.0,
            luts,
            pal: 0,
            zoom: 1.0,
            warp: false,
            cycle: true,
        }
    }

    fn set_pal(&mut self, i: usize) -> Option<String> {
        self.pal = i % self.luts.len();
        Some(format!("palette: {}", self.luts[self.pal].name))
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

    fn resize(&mut self, _w: usize, _h: usize) {}

    fn update(&mut self, dt: f32) {
        self.t += dt;
        if self.cycle {
            self.hue += dt * 0.04;
        }
    }

    fn draw(&self, c: &mut Canvas) {
        let lut = &self.luts[self.pal];
        let t = self.t;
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
                c.px(x, y, lut.wrap(val * 0.125 + 0.5 + self.hue));
            }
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
            ("1-6  p", "pick / next palette"),
            ("[  ]", "zoom out / in"),
            ("w", "domain warp on/off"),
            ("c", "color cycling on/off"),
        ]
    }
}
