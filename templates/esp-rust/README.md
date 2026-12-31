# esp-rust template

Standalone Rust `no_std` firmware project for Espressif RISC-V chips (esp-hal + embassy), set up for the ESP32-C5. The flake depends only on nixpkgs and oxalica/rust-overlay, so the project builds for anyone with Nix.

## Layout

| File | Role |
| --- | --- |
| `rust-toolchain.toml` | the one place for the Rust version, target and components; read by rustup and by `flake.nix` |
| `flake.nix` | dev shell: that toolchain plus espflash, probe-rs-tools, esp-generate, tio; `nix flake check` fetches the whole shell |
| `.envrc` | direnv: loads the shell and reloads it when `rust-toolchain.toml` changes (`watch_file` must come before `use flake`) |
| `.cargo/config.toml` | build target, `cargo run` runner (`espflash flash --monitor`), `build-std` |
| `Cargo.toml`, `build.rs`, `src/` | an esp-generate 2.1.0 skeleton (esp32c5, unstable-hal, embassy, log, esp-backtrace) |

## Use

```sh
nix flake init -t github:timblaktu/nixcfg#esp-rust
# rename the crate in Cargo.toml ([package] and [[bin]] name) and Cargo.lock
direnv allow            # or: nix develop
cargo build
cargo run               # flash over the board's USB-UART socket and open the monitor
```

## Change chip or features

Regenerate the skeleton inside the dev shell, so the generator matches the esp-hal version: `esp-generate --chip esp32c6 ...`. Keep this template's `rust-toolchain.toml` rather than the generated one (which says `channel = "stable"`), and change the chip in `.cargo/config.toml` (`--chip`) and in `Cargo.toml` features. Xtensa chips (ESP32, S2, S3) need the esp toolchain from espup and are not covered.

## Update

Change `channel` in `rust-toolchain.toml` (esp-hal 1.3 needs Rust 1.100 or newer), then `nix flake update`.

## Host side

USB access (udev rules, dialout/plugdev, WSL usbip auto-attach) is not part of the project; on NixOS use nixcfg's `nixosModules.esp-rust`.
