{
  description = "ESP32-C5 firmware: Rust no_std development shell (esp-hal + embassy)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, rust-overlay, ... }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system:
        f (import nixpkgs { inherit system; overlays = [ rust-overlay.overlays.default ]; }));
    in
    {
      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [
            # The Rust version, target and components come from rust-toolchain.toml,
            # the same file rustup reads, so the shell and a plain rustup setup agree.
            (pkgs.rust-bin.fromRustupToolchainFile ./rust-toolchain.toml)
            pkgs.espflash # flash and serial monitor over USB
            pkgs.probe-rs-tools # flash and debug over the chip's built-in USB JTAG
            pkgs.esp-generate # project generator from the esp-rs team
            pkgs.tio # serial terminal
          ];
        };
      });

      # `nix flake check` fetches or builds everything the shell needs, without entering it.
      checks = nixpkgs.lib.genAttrs systems (system: {
        devshell = self.devShells.${system}.default.inputDerivation;
      });

      formatter = forAllSystems (pkgs: pkgs.nixpkgs-fmt);
    };
}
