# modules/programs/esp-rust/esp-rust.nix
# Embedded Rust (esp-hal / embassy) host support for Espressif RISC-V chips
#
# Provides:
#   flake.modules.nixos.esp-rust       - USB access: udev rules, groups, WSL usbip attach
#   flake.modules.homeManager.esp-rust - board tools on the PATH (espflash, probe-rs, ...)
#
# Layering: the HOST grants access to the board's USB port, the USER gets
# tools for poking any board, and each PROJECT pins its own Rust toolchain
# (rust-toolchain.toml + oxalica/rust-overlay in the project's flake). No Rust
# toolchain is installed here: esp-hal raises its minimum Rust version often,
# so one global toolchain would break older firmware.
#
# Board tools come from the nixpkgs-unstable input: the stable lock lags behind
# (ESP32-C5 needs espflash >= 4.0 and probe-rs-tools >= 0.32 for a working reset).
#
# Usage in a NixOS host config:
#   imports = [ inputs.self.modules.nixos.esp-rust ];
#   espRust.enable = true;
#   espRust.users = [ "tim" ];
#   espRust.wslUsbip.enable = true;   # WSL hosts using wsl-settings only
#
# Usage in a home-manager config:
#   imports = [ inputs.self.modules.homeManager.esp-rust ];
#   espRust.enable = true;
#
# The ESP-IDF (C) environment is the separate esp-idf module.
{ inputs, ... }:
let
  unstableFor = pkgs: inputs.nixpkgs-unstable.legacyPackages.${pkgs.stdenv.hostPlatform.system};
in
{
  flake.modules = {
    # === NixOS Module ===
    nixos.esp-rust = { config, lib, options, pkgs, ... }:
      let
        cfg = config.espRust;
        onWslSettings = options ? wsl-settings;

        # espflash ships its udev rules in the source tree but does not install
        # them; take them from the packaged version's source so they track it.
        espflashRules = pkgs.runCommand "espflash-udev-rules" { } ''
          install -Dm644 ${cfg.espflashPackage.src}/espflash/resources/70-espflash.rules \
            $out/lib/udev/rules.d/70-espflash.rules
        '';

        # Adapters neither probe-rs nor espflash covers.
        extraRules = pkgs.writeTextFile {
          name = "esp-rust-extra-udev-rules";
          destination = "/lib/udev/rules.d/70-esp-rust-extra.rules";
          text = ''
            # WCH CH340 USB-UART bridge (common on cheap ESP dev boards)
            SUBSYSTEM=="tty", ATTRS{idVendor}=="1a86", ATTRS{idProduct}=="7523", MODE="0660", GROUP="dialout", TAG+="uaccess"
          '';
        };
      in
      {
        options.espRust = {
          enable = lib.mkEnableOption ''
            USB access to Espressif boards and debug probes: udev rules from
            probe-rs-tools and espflash plus CH340, and the plugdev group.
            On WSL there is no login seat, so `uaccess` grants nothing and
            group membership (see espRust.users) is what gives access'';

          users = lib.mkOption {
            type = lib.types.listOf lib.types.str;
            default = [ ];
            example = [ "tim" ];
            description = "Users added to the dialout and plugdev groups.";
          };

          probeRsPackage = lib.mkOption {
            type = lib.types.package;
            default = (unstableFor pkgs).probe-rs-tools;
            defaultText = lib.literalExpression "inputs.nixpkgs-unstable.legacyPackages.\${system}.probe-rs-tools";
            description = "probe-rs-tools package whose udev rules (69-probe-rs.rules) are installed.";
          };

          espflashPackage = lib.mkOption {
            type = lib.types.package;
            default = (unstableFor pkgs).espflash;
            defaultText = lib.literalExpression "inputs.nixpkgs-unstable.legacyPackages.\${system}.espflash";
            description = "espflash package whose source provides 70-espflash.rules.";
          };

          wslUsbip = {
            enable = lib.mkEnableOption ''
              auto-attaching Espressif USB devices to WSL by hardware ID
              (VID:PID) through wsl-settings.usbip.autoAttachByHardwareId.
              The built-in USB port of chips like the ESP32-C5 re-enumerates
              on every reset into download mode, so attaching by bus ID is
              not enough. Requires the wsl-settings module with
              wsl-settings.usbip.enable'';

            hardwareIds = lib.mkOption {
              type = lib.types.listOf lib.types.str;
              default = [ "303a:1001" ];
              example = [ "303a:1001" "10c4:ea60" ];
              description = ''
                VID:PID pairs to auto-attach. Default: Espressif USB-Serial-JTAG
                (the chip's built-in USB port). Dev kits with a USB-UART socket
                also need its bridge, e.g. "10c4:ea60" for the CP2102N on the
                ESP32-C5 DevKit; add it per host, since attaching every CP210x
                would take unrelated adapters away from Windows.
              '';
            };
          };
        };

        config = lib.mkIf cfg.enable (lib.mkMerge [
          {
            services.udev.packages = [ cfg.probeRsPackage espflashRules extraRules ];

            users.groups.plugdev = { };
            users.users = lib.genAttrs cfg.users (_: { extraGroups = [ "dialout" "plugdev" ]; });

            assertions = [{
              assertion = cfg.wslUsbip.enable -> (onWslSettings && config.wsl-settings.usbip.enable);
              message = "espRust.wslUsbip.enable needs the wsl-settings module with wsl-settings.usbip.enable = true";
            }];
          }

          # Only defined when the wsl-settings module is imported: setting an
          # undeclared option fails evaluation even under mkIf false.
          (lib.optionalAttrs onWslSettings {
            wsl-settings.usbip.autoAttachByHardwareId = lib.mkIf cfg.wslUsbip.enable
              (map (id: { hardwareId = id; description = "Espressif ${id} (esp-rust)"; }) cfg.wslUsbip.hardwareIds);
          })
        ]);
      };

    # === Home Manager Module ===
    homeManager.esp-rust = { config, lib, pkgs, ... }:
      let
        cfg = config.espRust;
        unstable = unstableFor pkgs;
      in
      {
        options.espRust = {
          enable = lib.mkEnableOption ''
            board tools for embedded Rust on Espressif chips: espflash,
            probe-rs-tools, esp-generate and tio. No Rust toolchain: each
            project pins its own'';

          packages = lib.mkOption {
            type = lib.types.listOf lib.types.package;
            default = with unstable; [ espflash probe-rs-tools esp-generate tio ];
            defaultText = lib.literalExpression "with inputs.nixpkgs-unstable.legacyPackages.\${system}; [ espflash probe-rs-tools esp-generate tio ]";
            description = "Packages put on the PATH.";
          };
        };

        config = lib.mkIf cfg.enable {
          # hiPrio: these come from nixpkgs-unstable, so a stable copy of the
          # same tool from another module (esp-idf ships tio) would collide
          # in the profile; the newer board tools win.
          home.packages = map lib.hiPrio cfg.packages;
        };
      };
  };
}
