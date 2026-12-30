//! Color gradients baked into 256-entry lookup tables.

use crate::canvas::Rgb;

pub struct Lut {
    pub name: &'static str,
    c: Vec<Rgb>,
}

impl Lut {
    /// Evenly spaced color stops, linearly interpolated. For a palette that is
    /// sampled with `wrap`, make the first and last stop equal.
    pub fn new(name: &'static str, stops: &[(u8, u8, u8)]) -> Lut {
        let stops: Vec<Rgb> = stops.iter().map(|&(r, g, b)| Rgb(r, g, b)).collect();
        let n = stops.len();
        let c = (0..256)
            .map(|i| {
                if n == 1 {
                    return stops[0];
                }
                let t = i as f32 / 255.0 * (n - 1) as f32;
                let k = (t.floor() as usize).min(n - 2);
                stops[k].lerp(stops[k + 1], t - k as f32)
            })
            .collect();
        Lut { name, c }
    }

    #[inline]
    pub fn at(&self, t: f32) -> Rgb {
        self.c[(t.clamp(0.0, 1.0) * 255.0) as usize]
    }

    #[inline]
    pub fn wrap(&self, t: f32) -> Rgb {
        self.at(t.rem_euclid(1.0))
    }
}
