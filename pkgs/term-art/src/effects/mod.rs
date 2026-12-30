pub mod fire;
pub mod plasma;
pub mod rain;
pub mod starfield;

use crate::canvas::Canvas;

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Key {
    Char(char),
    Left,
    Right,
    Up,
    Down,
}

pub trait Effect {
    fn name(&self) -> &'static str;
    /// Pane size in cells. Called once before the first frame and on resize.
    fn resize(&mut self, w: usize, h: usize);
    /// Advance the simulation; `dt` is seconds, already scaled by speed.
    fn update(&mut self, dt: f32);
    fn draw(&self, c: &mut Canvas);
    /// Handle an effect-specific key; return a short status message to show.
    fn key(&mut self, _k: Key) -> Option<String> {
        None
    }
    /// A status message the effect raised on its own (e.g. "reseeded").
    fn take_toast(&mut self) -> Option<String> {
        None
    }
    fn help(&self) -> &'static [(&'static str, &'static str)];
}

pub const NAMES: [&str; 4] = ["plasma", "rain", "fire", "starfield"];

pub const ABOUT: [&str; 4] = [
    "flowing color fields: classic, tunnel, lava, rings, aurora",
    "falling things: matrix, snow, starfall, downpour",
    "flames: campfire, candles, inferno, embers",
    "stars flying at you: warp, cruise, nebula, parallax",
];

pub fn make(i: usize) -> Box<dyn Effect> {
    match i % NAMES.len() {
        0 => Box::new(plasma::Plasma::new()),
        1 => Box::new(rain::Rain::new()),
        2 => Box::new(fire::Fire::new()),
        _ => Box::new(starfield::Starfield::new()),
    }
}

/// Shared handler for "1".."9" palette keys.
pub fn digit(k: Key) -> Option<usize> {
    match k {
        Key::Char(d @ '1'..='9') => Some(d as usize - '1' as usize),
        _ => None,
    }
}
