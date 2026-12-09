# modules/programs/tmux-pane-links/tmux-pane-links.nix
# Two-way links between a web page in Microsoft Edge and tmux panes in Windows Terminal (WSL).
#
# Provides:
#   flake.modules.homeManager.tmux-pane-links
#
# Features:
#   - tmuxpane: URL scheme (per-user, HKCU, no admin). A page link like
#     tmuxpane:<worktree> switches the tmux client to the pane named <worktree>
#     (looked up at click time: pane option @handle, stamped by the Claude Code
#     wrapper, else the pane's cwd) and brings Windows Terminal to the front.
#   - prefix + g (configurable): jump Edge to the page/anchor registered for this
#     pane's working directory in ~/.config/tmux-pane-links/backlink.d/*.json
#     (one index per page; legacy backlink.json is also read).
#   - tmux-pane-links-register [--unregister]: (re)install/remove the Windows half;
#     run automatically on activation.
#
# Docs: docs/tmux-pane-links.md
#
# Usage: imported by home-wsl (all WSL hosts). Opt out per host:
#   programs.tmuxPaneLinks.enable = false;
_:
{
  flake.modules.homeManager.tmux-pane-links = { config, lib, pkgs, ... }:
    let
      cfg = config.programs.tmuxPaneLinks;
      filesDir = ./files;
      tmuxPkg = config.programs.tmux.package or pkgs.tmux;

      # WSL side of a tmuxpane: click. Must talk to the SAME tmux as the user's server.
      tmuxpane-go = pkgs.writeShellApplication {
        name = "tmuxpane-go";
        runtimeInputs = [ tmuxPkg pkgs.coreutils pkgs.gawk ];
        text = builtins.readFile (filesDir + "/tmuxpane-go");
      };

      # Pane -> page jump (bound to prefix + cfg.backlinkKey).
      pane-backlink = pkgs.writeShellApplication {
        name = "pane-backlink";
        runtimeInputs = [ tmuxPkg pkgs.coreutils pkgs.jq pkgs.gnused ];
        text = ''
          export PANE_LINKS_PS1_DIR="${filesDir}"
        '' + builtins.readFile (filesDir + "/pane-backlink");
      };

      # Windows half installer. Points the handler at the STABLE profile path of
      # tmuxpane-go, so rebuilds/GC never leave the registered handler dangling.
      register = pkgs.writeShellApplication {
        name = "tmux-pane-links-register";
        runtimeInputs = [ pkgs.coreutils ];
        text = ''
          export TMUX_PANE_LINKS_FILES="${filesDir}"
          export TMUX_PANE_LINKS_GO="${config.home.profileDirectory}/bin/tmuxpane-go"
        '' + builtins.readFile (filesDir + "/tmux-pane-links-register");
      };
    in
    {
      options.programs.tmuxPaneLinks = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = config.targets.wsl.enable or false;
          description = "Two-way Edge page <-> tmux pane links (WSL + Windows Terminal).";
        };
        backlinkKey = lib.mkOption {
          type = lib.types.str;
          default = "g";
          description = "tmux prefix-table key that jumps Edge to this pane's back-link.";
        };
      };

      config = lib.mkIf cfg.enable {
        home.packages = [ tmuxpane-go pane-backlink register ];

        programs.tmux.extraConfig = lib.mkAfter ''
          # tmux-pane-links: prefix + ${cfg.backlinkKey} = show this pane's page in Edge
          bind-key ${cfg.backlinkKey} run-shell -b '${pane-backlink}/bin/pane-backlink "#{pane_current_path}" >>"''${XDG_RUNTIME_DIR:-/tmp}/pane-backlink.log" 2>&1'
        '';

        # Idempotent; skips itself (exit 0) when there is no Windows interop.
        home.activation.tmuxPaneLinks = lib.hm.dag.entryAfter [ "writeBoundary" ] ''
          run ${register}/bin/tmux-pane-links-register || \
            echo "tmux-pane-links: registration failed; run 'tmux-pane-links-register' by hand"
        '';
      };
    };
}
