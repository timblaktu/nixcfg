//! term-art: full-pane true-color terminal art for a tmux pane (or any
//! terminal). Takes over the pane until you quit; reads single keypresses.

mod canvas;
mod effects;
mod palette;
mod rng;
mod term;

use std::io::{self, BufWriter};
use std::time::{Duration, Instant};

use crossterm::event::{self, Event, KeyCode, KeyEventKind, KeyModifiers};

use canvas::{Canvas, Rgb};
use effects::{Effect, Key, ABOUT, NAMES};

const GLOBAL_KEYS: [(&str, &str); 5] = [
    ("q  Esc  Ctrl-C", "quit"),
    ("space", "pause / resume"),
    ("+  -", "faster / slower"),
    ("Tab  Shift-Tab", "next / previous effect"),
    ("?  h", "this help"),
];

struct Args {
    effect: usize,
    fps: u32,
    cycle: Option<f32>,
}

enum Cmd {
    Run(Args),
    Help,
    List,
}

fn usage() -> String {
    let mut s = String::from(
        "term-art - full-pane true-color terminal art\n\n\
         usage: term-art [EFFECT] [--fps N] [--cycle SECS]\n\n\
         effects (any unique prefix works; default plasma):\n",
    );
    for (n, a) in NAMES.iter().zip(ABOUT) {
        s.push_str(&format!("  {n:<8} {a}\n"));
    }
    s.push_str(
        "\noptions:\n\
         \x20 --fps N       frames per second, 1-120 (default 30)\n\
         \x20 --cycle SECS  switch to the next effect every SECS seconds\n\
         \x20 --list        list effects\n\
         \x20 -h, --help    this text\n\n\
         Press ? inside for keys. Needs a true-color terminal (tmux: Tc/RGB).\n",
    );
    s
}

fn parse_args() -> Result<Cmd, String> {
    let mut args = Args {
        effect: 0,
        fps: 30,
        cycle: None,
    };
    let mut it = std::env::args().skip(1);
    while let Some(a) = it.next() {
        match a.as_str() {
            "-h" | "--help" => return Ok(Cmd::Help),
            "--list" => return Ok(Cmd::List),
            "--fps" => {
                let v = it.next().ok_or("--fps needs a number")?;
                args.fps = v
                    .parse::<u32>()
                    .ok()
                    .filter(|n| (1..=120).contains(n))
                    .ok_or(format!("--fps: expected 1-120, got {v:?}"))?;
            }
            "--cycle" => {
                let v = it.next().ok_or("--cycle needs seconds")?;
                args.cycle = Some(
                    v.parse::<f32>()
                        .ok()
                        .filter(|s| *s >= 1.0)
                        .ok_or(format!("--cycle: expected seconds >= 1, got {v:?}"))?,
                );
            }
            name if !name.starts_with('-') => {
                let hits: Vec<usize> = (0..NAMES.len())
                    .filter(|&i| NAMES[i].starts_with(name))
                    .collect();
                match hits.as_slice() {
                    [i] => args.effect = *i,
                    [] => return Err(format!("unknown effect {name:?} (try --list)")),
                    _ => return Err(format!("ambiguous effect {name:?}")),
                }
            }
            other => return Err(format!("unknown option {other:?} (try --help)")),
        }
    }
    Ok(Cmd::Run(args))
}

fn main() {
    let args = match parse_args() {
        Ok(Cmd::Run(a)) => a,
        Ok(Cmd::Help) => {
            print!("{}", usage());
            return;
        }
        Ok(Cmd::List) => {
            for (n, a) in NAMES.iter().zip(ABOUT) {
                println!("{n:<8} {a}");
            }
            return;
        }
        Err(e) => {
            eprintln!("term-art: {e}");
            std::process::exit(2);
        }
    };
    if let Err(e) = run(args) {
        eprintln!("term-art: {e}");
        std::process::exit(1);
    }
}

enum Action {
    Quit,
    Pause,
    Faster,
    Slower,
    Next,
    Prev,
    Help,
    Effect(Key),
}

fn action(code: KeyCode, mods: KeyModifiers) -> Option<Action> {
    Some(match code {
        KeyCode::Char('c') if mods.contains(KeyModifiers::CONTROL) => Action::Quit,
        KeyCode::Char('q') | KeyCode::Esc => Action::Quit,
        KeyCode::Char(' ') => Action::Pause,
        KeyCode::Char('+') | KeyCode::Char('=') => Action::Faster,
        KeyCode::Char('-') | KeyCode::Char('_') => Action::Slower,
        KeyCode::Tab => Action::Next,
        KeyCode::BackTab => Action::Prev,
        KeyCode::Char('?') | KeyCode::Char('h') => Action::Help,
        KeyCode::Char(c) => Action::Effect(Key::Char(c)),
        KeyCode::Left => Action::Effect(Key::Left),
        KeyCode::Right => Action::Effect(Key::Right),
        KeyCode::Up => Action::Effect(Key::Up),
        KeyCode::Down => Action::Effect(Key::Down),
        _ => return None,
    })
}

const UI_FG: Rgb = Rgb(225, 225, 235);
const UI_BG: Rgb = Rgb(24, 24, 36);
const UI_KEY: Rgb = Rgb(255, 200, 90);
const UI_DIM: Rgb = Rgb(140, 140, 160);

/// A one-line label in the bottom-left corner.
fn label(c: &mut Canvas, s: &str) {
    if c.h == 0 {
        return;
    }
    let y = c.h - 1;
    c.text(1, y, &format!(" {s} "), UI_FG, UI_BG);
}

fn help_box(c: &mut Canvas, e: &dyn Effect, speed: f32, paused: bool) {
    let mut rows: Vec<(String, String)> = Vec::new();
    for (k, d) in GLOBAL_KEYS {
        rows.push((k.into(), d.into()));
    }
    rows.push((String::new(), String::new()));
    for (k, d) in e.help() {
        rows.push((k.to_string(), d.to_string()));
    }
    let title = format!(
        "term-art: {}   speed {:.2}x{}",
        e.name(),
        speed,
        if paused { "  (paused)" } else { "" }
    );
    let kw = rows.iter().map(|r| r.0.chars().count()).max().unwrap_or(0);
    let dw = rows.iter().map(|r| r.1.chars().count()).max().unwrap_or(0);
    let inner = (kw + 3 + dw).max(title.chars().count());
    let bw = inner + 4;
    let bh = rows.len() + 4;
    let x0 = c.w.saturating_sub(bw) / 2;
    let y0 = c.h.saturating_sub(bh) / 2;
    for y in 0..bh {
        for x in 0..bw {
            c.set(x0 + x, y0 + y, ' ', UI_FG, UI_BG);
        }
    }
    c.text(x0 + 2, y0 + 1, &title, UI_FG, UI_BG);
    for (i, (k, d)) in rows.iter().enumerate() {
        let y = y0 + 3 + i;
        c.text(x0 + 2, y, k, UI_KEY, UI_BG);
        c.text(x0 + 2 + kw + 3, y, d, UI_DIM, UI_BG);
    }
}

fn run(args: Args) -> io::Result<()> {
    let _guard = term::Guard::new()?;
    let mut out = BufWriter::with_capacity(1 << 20, io::stdout());
    let (cols, rows) = crossterm::terminal::size()?;
    let mut canvas = Canvas::new(cols as usize, rows as usize);
    let mut renderer = term::Renderer::new();

    let mut idx = args.effect;
    let mut effect = effects::make(idx);
    effect.resize(canvas.w, canvas.h);

    let frame = Duration::from_secs_f64(1.0 / args.fps as f64);
    let hint_for = Duration::from_secs(4);
    let toast_for = Duration::from_millis(1500);
    let mut paused = false;
    let mut speed: f32 = 1.0;
    let mut show_help = false;
    let mut hint_until = Instant::now() + hint_for;
    let mut toast: Option<(String, Instant)> = None;
    let cycle = args.cycle.map(Duration::from_secs_f32);
    let mut cycle_at = cycle.map(|d| Instant::now() + d);
    let mut last = Instant::now();

    loop {
        // Handle input until this frame's deadline.
        let deadline = last + frame;
        let mut switch: Option<usize> = None;
        loop {
            let timeout = deadline.saturating_duration_since(Instant::now());
            if !event::poll(timeout)? {
                break;
            }
            match event::read()? {
                Event::Key(k) if k.kind != KeyEventKind::Release => {
                    let Some(a) = action(k.code, k.modifiers) else {
                        continue;
                    };
                    let mut say = |s: String| toast = Some((s, Instant::now() + toast_for));
                    match a {
                        Action::Quit => return Ok(()),
                        Action::Pause => {
                            paused = !paused;
                            say(if paused { "paused" } else { "resumed" }.into());
                        }
                        Action::Faster => {
                            speed = (speed * 1.25).min(8.0);
                            say(format!("speed {speed:.2}x"));
                        }
                        Action::Slower => {
                            speed = (speed / 1.25).max(0.1);
                            say(format!("speed {speed:.2}x"));
                        }
                        Action::Next => switch = Some(idx + 1),
                        Action::Prev => switch = Some(idx + NAMES.len() - 1),
                        Action::Help => show_help = !show_help,
                        Action::Effect(key) => {
                            if let Some(s) = effect.key(key) {
                                say(s);
                            }
                        }
                    }
                }
                Event::Resize(c, r) => {
                    canvas = Canvas::new(c as usize, r as usize);
                    renderer.invalidate();
                    effect.resize(canvas.w, canvas.h);
                }
                _ => {}
            }
        }

        let now = Instant::now();
        if let (Some(at), Some(d)) = (cycle_at, cycle) {
            if now >= at && !paused {
                switch.get_or_insert(idx + 1);
                cycle_at = Some(now + d);
            }
        }
        if let Some(i) = switch {
            idx = i % NAMES.len();
            effect = effects::make(idx);
            effect.resize(canvas.w, canvas.h);
            hint_until = now + hint_for;
            toast = None;
        }

        let dt = (now - last).as_secs_f32().min(0.1);
        last = now;
        if !paused {
            effect.update(dt * speed);
        }
        if let Some(s) = effect.take_toast() {
            toast = Some((s, now + toast_for));
        }

        canvas.clear();
        effect.draw(&mut canvas);
        if show_help {
            help_box(&mut canvas, effect.as_ref(), speed, paused);
        } else if let Some((s, until)) = &toast {
            if now < *until {
                label(&mut canvas, s);
            } else {
                toast = None;
            }
        } else if now < hint_until {
            label(
                &mut canvas,
                &format!("{}   ? help   Tab next   q quit", effect.name()),
            );
        }
        renderer.render(&canvas, &mut out)?;
    }
}
