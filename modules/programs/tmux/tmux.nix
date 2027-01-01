# modules/programs/tmux/tmux.nix
# Tmux configuration for all platforms
#
# Provides:
#   flake.modules.homeManager.tmux - Full tmux config with plugins, keybindings, auto-reload
#   flake.modules.nixos.tmux - Basic system-level tmux defaults
#   flake.modules.darwin.tmux - Basic system-level tmux defaults
#
# Features:
#   - Vi-style keybindings with smart vim/tmux navigation
#   - Multiple color scheme options (classic, subtle, high-contrast, etc.)
#   - Responsive status bar with CPU/RAM monitoring
#   - Nested session support (F12 toggle)
#   - Session persistence with resurrect + continuum
#   - Auto-reload on home-manager generation change
#   - Session picker with fzf integration
#
# Usage in host config:
#   imports = [ inputs.self.modules.homeManager.tmux ];
{ config, lib, inputs, ... }:
let
  # Library files for scripts (shared from shell-utils)
  libPath = ../../.. + "/modules/programs/shell-utils/files/lib";
in
{
  flake.modules = {
    # === Home Manager Module ===
    # Full tmux configuration for user environment
    homeManager.tmux = { config, pkgs, lib, ... }:
      let
        # ---- COLOR SCHEME SELECTOR ----
        # Change this to experiment with different status bar color schemes
        # Options: "default" | "classic" | "subtle" | "high-contrast" | "solarized" | "minimal" | "balanced"
        colorScheme = "classic";

        # The terminal's 16-colour palette, in palette order, so tmux's dim=
        # (see ACTIVE PANE HIGHLIGHT) darkens the real colours. Taken from the
        # Windows Terminal module when this host uses it; empty otherwise.
        terminalPalette =
          let d = config.windowsTerminal.colorScheme.definition or null;
          in lib.optionals (d != null) (map (n: d.${n}) [
            "black"
            "red"
            "green"
            "yellow"
            "blue"
            "purple"
            "cyan"
            "white"
            "brightBlack"
            "brightRed"
            "brightGreen"
            "brightYellow"
            "brightBlue"
            "brightPurple"
            "brightCyan"
            "brightWhite"
          ]);
        paneColours = lib.concatStringsSep "\n" (lib.imap0
          (i: c: "set -gw 'pane-colours[${toString i}]' '${c}'")
          terminalPalette);

        # Width thresholds
        narrowWidth = "60";
        mediumWidth = "100";
        wideWidth = "140";

        # ---- COLOR SCHEME DEFINITIONS ----
        colorSchemes = {
          # Original monochrome scheme
          default = {
            style_normal = "fg=colour7,bg=colour0";
            style_nested = "fg=colour7,bg=colour8";
            style_current_window = "fg=colour7,bold,bg=colour10";
            lock_closed = "fg=colour7,bg=colour0";
            lock_open = "fg=colour7,bg=colour0";
            status_left_style = "fg=colour7,bg=colour0";
            status_right_style = "fg=colour7,bg=colour0";
          };

          # Classic - nearly identical to original with minimal differentiation
          classic = {
            style_normal = "fg=colour7,bg=colour0";
            style_nested = "fg=colour7,bg=colour8";
            style_current_window = "fg=colour7,bold,bg=colour10";
            lock_closed = "fg=colour7,bg=colour0";
            lock_open = "fg=colour7,bg=colour0";
            status_left_style = "fg=colour15,bg=colour0";
            status_right_style = "fg=colour244,bg=colour0";
          };

          # Scheme 1: Subtle Professional - muted colors with gentle differentiation
          subtle = {
            style_normal = "fg=colour252,bg=colour235";
            style_nested = "fg=colour252,bg=colour237";
            style_current_window = "fg=colour16,bold,bg=colour75";
            lock_closed = "fg=colour208,bg=colour235";
            lock_open = "fg=colour117,bg=colour235";
            status_left_style = "fg=colour117,bg=colour235";
            status_right_style = "fg=colour228,bg=colour235";
          };

          # Scheme 2: High Contrast - maximum clarity with strong visual separation
          high-contrast = {
            style_normal = "fg=colour255,bg=colour233";
            style_nested = "fg=colour255,bg=colour236";
            style_current_window = "fg=colour16,bold,bg=colour51";
            lock_closed = "fg=colour196,bg=colour233";
            lock_open = "fg=colour46,bg=colour233";
            status_left_style = "fg=colour46,bold,bg=colour233";
            status_right_style = "fg=colour226,bold,bg=colour233";
          };

          # Scheme 3: Solarized-Inspired - warm, comfortable colors
          solarized = {
            style_normal = "fg=colour244,bg=colour235";
            style_nested = "fg=colour244,bg=colour237";
            style_current_window = "fg=colour235,bold,bg=colour166";
            lock_closed = "fg=colour160,bg=colour235";
            lock_open = "fg=colour33,bg=colour235";
            status_left_style = "fg=colour33,bg=colour235";
            status_right_style = "fg=colour64,bg=colour235";
          };

          # Scheme 4: Minimal Modern - clean design with strategic highlights
          minimal = {
            style_normal = "fg=colour248,bg=colour234";
            style_nested = "fg=colour248,bg=colour236";
            style_current_window = "fg=colour255,bold,bg=colour127";
            lock_closed = "fg=colour203,bg=colour234";
            lock_open = "fg=colour248,bg=colour234";
            status_left_style = "fg=colour248,bg=colour234";
            status_right_style = "fg=colour51,bg=colour234";
          };

          # Scheme 5: Balanced Contrast - optimal balance (recommended)
          balanced = {
            style_normal = "fg=colour250,bg=colour235";
            style_nested = "fg=colour250,bg=colour237";
            style_current_window = "fg=colour16,bold,bg=colour214";
            lock_closed = "fg=colour203,bg=colour235";
            lock_open = "fg=colour117,bg=colour235";
            status_left_style = "fg=colour117,bg=colour235";
            status_right_style = "fg=colour156,bg=colour235";
          };
        };

        # Select active color scheme
        activeScheme = colorSchemes.${colorScheme};

        # Shared per-pane command-status helper (plan 050 T3). The SINGLE writer
        # of the @cmd_state marker - imported from modules/lib so the tmux and
        # claude-code modules share ONE implementation (no cross-config reads).
        # Replaces the previously-duplicated set/clear logic in the three shell
        # hook blocks below (and CC's tmuxStateScript).
        tmuxCmdState = import ../../lib/tmux-cmd-state.nix { inherit pkgs lib; };
        tmuxCmdStatePkg = tmuxCmdState.mkHelper { };
        cmdStateBin = "${tmuxCmdStatePkg}/bin/tmux-cmd-state";

        # Status line WITHOUT #() jobs. tmux runs #() jobs per client, at most
        # once a second each, forking the (large) server every time and
        # redrawing the client's whole status line on each completion; while it
        # forks and reaps, every pane stalls together. tmux-status-daemon
        # (started by run-shell -b in extraConfig) instead pushes the values
        # into @status_* options that the formats below read natively.
        statusDaemon = pkgs.writeShellApplication {
          name = "tmux-status-daemon";
          text = builtins.readFile ./files/tmux-status-daemon;
          runtimeInputs = [ config.programs.tmux.package ];
        };
        continuumSaveScript = "${pkgs.tmuxPlugins.continuum}/share/tmux-plugins/continuum/scripts/continuum_save.sh";

        # Incremental scrollback saver, run by resurrect's post-save-all hook
        # (see the resurrect plugin's extraConfig). The saver and its resurrect
        # lines live in modules/lib so the tmux-resurrect-roundtrip check tests
        # exactly this text.
        incrementalSave = import ../../lib/tmux-incremental-save.nix {
          inherit pkgs;
          tmux = config.programs.tmux.package;
        };
        saveIncremental = incrementalSave.saver;
        resurrectDir = "${config.home.homeDirectory}/.local/share/tmux/resurrect";

        # Only the main server (the default socket) saves and restores sessions.
        # Every other server (tests, probes: `tmux -L NAME` without -f) reads this
        # config too, and without this check its continuum autosave would, about
        # a minute in, replace the main backup with a snapshot of its own few
        # panes. Those servers get no autosave, no auto-restore, no detach save,
        # and a resurrect dir of their own for manual saves. tmux cannot refuse
        # to start a second server (the config runs inside it), and tests need them.
        onMainServer = "#{m:*/default,#{socket_path}}";
        guestResurrectDir = "${resurrectDir}-guest";

        # Run by the client-detached hook with the detached client's name: one
        # silent save when the LAST terminal client leaves (closing the terminal
        # before a shutdown), none while other terminals stay attached. Control
        # clients (named client-<pid>, terminals are named after their tty) are
        # skipped: tmux-save-incremental's own control client detaches at the
        # end of every save and would otherwise start another save.
        saveOnLastDetach = pkgs.writeShellApplication {
          name = "tmux-save-on-last-detach";
          runtimeInputs = [ config.programs.tmux.package ];
          text = ''
            detached="''${1:-}"
            case "$detached" in client-*) exit 0 ;; esac
            # No pipe: under pipefail a grep -q exiting early would fail the pipeline.
            clients="$(tmux list-clients -F '#{client_name}' 2>/dev/null || true)"
            while IFS= read -r name; do
              case "$name" in "" | client-* | "$detached") ;; *) exit 0 ;; esac
            done <<< "$clients"
            ${pkgs.tmuxPlugins.resurrect}/share/tmux-plugins/resurrect/scripts/save.sh quiet > /dev/null 2>&1
            tmux-resurrect-cleanup > /dev/null 2>&1 || true
          '';
        };

        # Pointer char only shown when nested: tmux sets $TMUX in a server's
        # global environment only when that server was started from inside
        # another tmux.
        pointerChar = "→";
        nestedPointer = "#{?#{TMUX},${pointerChar},}";
        # A "..." string, so $lock_open needs no '' escape (that is only for
        # ''...'' strings); a '' here reached tmux literally and broke the style.
        statusLeft = "#[$lock_open]${nestedPointer}#[$style_normal]#{=10;p10:host_short} %b %d %T";
        statusRight = "#{@status_battery} #{@status_cpumem}#{?#{>=:#{client_width},${mediumWidth}}, #{@status_load},}";

        # ---- COMMAND-STATUS WINDOW STYLING ----
        # Per-window command lifecycle indicator, driven by the shell preexec/precmd
        # hooks (see the commandStatus config block) which set the @cmd_state window
        # option. Styling is done with NATIVE tmux #{?} conditionals (not from #()
        # shell output) so it repaints on every redraw - #() job output is cached on
        # tmux's async cycle and would not reliably reflect a reverted state.
        #   running -> emphasized (command in flight)
        #   done    -> completion marker (cleared to original when the window is selected)
        #   unset   -> original
        # Selectable presets (programs.tmux.commandStatus.style). Each preset gives
        # three states. Amber = running/working, magenta+blink = attention (a
        # long-running app - e.g. Claude Code - wants input; see the CC tmuxStatus
        # hooks), green = done. Space-separated attrs (NOT commas) so they don't
        # clash with the #{?,} conditional separators.
        # Each preset supplies a style for every declared state (attention, error,
        # running, done - the lib's stateNames). `error` (colour196, added T4) marks
        # a command that finished non-zero; no producer sets it yet (a T5 sources
        # concern) so its arm is present but zero-cost until then.
        # `parked` (blue, colour33) = a Claude Code session closed out (claude-code
        # autoPark); it stays until the /clear that follows resets the pane.
        cmdStateStyles = {
          italic = { running = "fg=colour214 bold italics"; done = "italics"; error = "fg=colour196 bold italics"; attention = "fg=colour201 bold italics blink"; parked = "fg=colour33 bold italics"; };
          color = { running = "fg=colour214 bold"; done = "fg=colour46 bold"; error = "fg=colour196 bold"; attention = "fg=colour201 bold blink"; parked = "fg=colour33 bold"; };
          reverse = { running = "fg=colour214 bold reverse"; done = "fg=colour46 bold reverse"; error = "fg=colour196 bold reverse"; attention = "fg=colour201 bold reverse blink"; parked = "fg=colour33 bold reverse"; };
          background = { running = "bg=colour214 fg=colour16 bold"; done = "bg=colour34 fg=colour16 bold"; error = "bg=colour196 fg=colour16 bold"; attention = "bg=colour201 fg=colour16 bold blink"; parked = "bg=colour33 fg=colour16 bold"; };
          blink = { running = "fg=colour214 bold"; done = "bg=colour34 fg=colour16 bold blink"; error = "bg=colour196 fg=colour16 bold blink"; attention = "bg=colour201 fg=colour16 bold blink"; parked = "bg=colour33 fg=colour16 bold"; };
        };
        activeCmdStyle = cmdStateStyles.${config.programs.tmux.commandStatus.style};
        # T4: both the styling conditional and the clear predicate are now GENERATED
        # from the one declared state set by the shared lib's mkFold (no hand-written
        # nested #{?} / literal predicate). styleExpr is a #{P:} priority-fold that
        # aggregates EVERY pane's @cmd_state up to the window entry (fixes the T3
        # active-pane-only gap); clearPredicate clears the viewed pane's marker.
        cmdFold = tmuxCmdState.mkFold { styles = activeCmdStyle; };
        # Window entry = command-status style prefix + index/name, rendered with PURE
        # NATIVE tmux format ops (ZERO per-window shell-outs). This replaced the former
        # `#(tmux-window-status-format ...)` #() job, which forked a bash process
        # (sourcing the ~680-line general-utils.bash) once PER WINDOW PER REDRAW. At
        # high window counts that batch of forks re-cycling every status-interval
        # flickered the whole status bar under tmux 3.7b (which redraws on each #() job
        # completion); the native form is fork-free and immune regardless of window
        # count or tmux version.
        #
        # supDigit / windowIndexSuperscript: render the window index's ONES digit as a
        # Unicode superscript (10 -> ⁰, 11 -> ¹, ...). `#{=/-1/:...}` takes the last
        # digit; the nested `#{s/D/superscript/g:...}` chain (one arm per decimal digit,
        # generated by the fold) maps it. Digit order is irrelevant (a single 0-9 char,
        # exactly one arm fires); folded 0..9 so s/0 is outermost.
        supDigit = { "0" = "⁰"; "1" = "¹"; "2" = "²"; "3" = "³"; "4" = "⁴"; "5" = "⁵"; "6" = "⁶"; "7" = "⁷"; "8" = "⁸"; "9" = "⁹"; };
        windowIndexSuperscript =
          lib.foldr (d: acc: "#{s/${d}/${supDigit.${d}}/g:${acc}}")
            "#{=/-1/:#{window_index}}"
            [ "0" "1" "2" "3" "4" "5" "6" "7" "8" "9" ];
        # Compact entry: superscript index immediately followed by the width-tiered
        # truncated name (8 / 12 / 16 chars at client_width <80 / <120 / else -
        # matching the retired script's NIX_TMUX_SMALL_TERM=80 / MEDIUM_TERM=120).
        windowNameFormat =
          "#{?#{<:#{client_width},80},${windowIndexSuperscript}#{=/8:#{window_name}}"
          + ",#{?#{<:#{client_width},120},${windowIndexSuperscript}#{=/12:#{window_name}}"
          + ",${windowIndexSuperscript}#{=/16:#{window_name}}}}";
        windowStatusFormat = "${cmdFold.styleExpr}${windowNameFormat}#[default]";
        # Command run when a window/pane is navigated to: clear the clearOnView
        # markers (attention/error/done) so a viewed pane returns to its original
        # style (running is left untouched). Unsets the PER-PANE option (set -up) to
        # match tmux-cmd-state's per-pane writer (T3); the predicate reads the
        # viewed pane's own @cmd_state.
        cmdStateClearOnSelect = cmdFold.clearPredicate;
      in
      {
        options.programs.tmux = {
          autoReload.enable = lib.mkEnableOption "automatic tmux config reload on home-manager generation change";
          commandStatus = {
            enable =
              (lib.mkEnableOption "per-window command-running / command-complete status indicators driven by shell preexec/precmd hooks (running -> emphasized, done -> completed marker cleared when the window is navigated to)")
              // { default = true; };
            style = lib.mkOption {
              type = lib.types.enum [ "italic" "color" "reverse" "background" "blink" ];
              default = "italic";
              example = "reverse";
              description = ''
                Visual style for the per-window command-status indicator. Each option
                styles two states - running (a command is in flight, e.g. in another
                window) and done (it finished and hasn't been looked at yet, i.e. a
                little completion notification); "done" clears to the original style
                once you navigate to that window. Amber = running, green = done.

                - italic:     running = amber bold italics; done = italics only
                              (subtlest; needs a terminal/font that renders italics)
                - color:      running = bold amber text;    done = bold green text
                - reverse:    running = amber chip (reverse video); done = green chip
                - background: running = amber background;    done = green background
                - blink:      running = bold amber; done = green background, blinking
                              (most attention-grabbing; blink support is terminal-dependent)
              '';
            };

            # Plan 050 T5 (decisions D2+D9) — the `sources` model. Two kinds of feed
            # coexist here:
            #   * `shell` is a REAL generic source this module owns and installs:
            #     the zsh/bash/fish preexec/precmd lifecycle hooks that call the
            #     shared `tmux-cmd-state` writer. Toggle it independently of the
            #     whole indicator (e.g. to run ONLY the Claude Code source).
            #   * every other key is an OPTIONAL introspection registry: an
            #     `events = { <nativeEvent> = <state>; }` map giving ONE place to
            #     view a program's feed. NOTE (T5 refinement of D9): programs do
            #     NOT auto-populate this. A program module writing into another
            #     module's option requires that option to be DECLARED, but
            #     claude-code composes standalone (with upstream `programs.tmux`,
            #     which has no `commandStatus`), so an auto-publish breaks that eval
            #     ("option does not exist") and an mkIf guard does not suppress it.
            #     The source of truth stays each program's own namespace
            #     (e.g. programs.claude-code.tmuxStatus.events); a host may mirror it
            #     here BY HAND for a unified view. Freeform `attrsOf (attrsOf str)`
            #     covers such maps; the declared `shell` option keeps its own type.
            sources = lib.mkOption {
              type = lib.types.submodule {
                freeformType = lib.types.attrsOf (lib.types.attrsOf lib.types.str);
                options.shell.enable =
                  (lib.mkEnableOption "the generic shell (zsh/bash/fish) command-lifecycle source")
                  // { default = true; };
              };
              default = { };
              example = lib.literalExpression ''
                { shell.enable = true; claude-code = { UserPromptSubmit = "running"; Stop = "done"; }; }
              '';
              description = ''
                Command-status feeds. `sources.shell.enable` toggles the built-in
                shell lifecycle source (default on). Per-program keys are an
                optional, hand-set introspection registry (event -> state map);
                programs do NOT auto-populate them (see the note above) - each
                program's own namespace (e.g. programs.claude-code.tmuxStatus.events)
                is the source of truth.
              '';
            };
          };
        };

        config = lib.mkMerge [
          # Core tmux configuration
          {
            programs.tmux = {
              enable = lib.mkDefault true;

              # tmux >= 3.8 for the dim= style (inactive-pane fading). The
              # overlay already sets pkgs.tmux to this package; calling it here
              # too covers a pkgs set built without the overlay, which would
              # otherwise get a 3.7b server that rejects dim=. Returns
              # pkgs.tmux unchanged when it is already >= 3.8.
              package = lib.mkDefault (pkgs.callPackage ../../../pkgs/tmux-pinned { });

              # Basic configuration
              shortcut = "a";
              escapeTime = 1;
              baseIndex = 1;
              keyMode = "vi";
              mouse = true;
              # 50k lines per pane: above every live pane today (largest ~45k),
              # caps tmux memory and the size of the full scrollback copies the
              # incremental saver makes after a restore or a height resize.
              # Applies to panes created after the change.
              historyLimit = 50000;
              aggressiveResize = true;
              # Focus reporting (DECSET 1004). Re-enabled 2026-08-17 after research.
              # HISTORY: disabled 2026-01-22 (ccd345b) + terminal-features focus:0
              # added 2026-01-26 (e1000d6) because Claude Code emitted `?1004h` but
              # mis-rendered the resulting ^[[I/^[[O focus sequences as visible garbage
              # in its input box on every window switch. That was a Claude Code bug
              # (issues #11391/#18363), CLOSED Jan 2026, fixed ~v2.0.67 - we run 2.1.191.
              # WHY RE-ENABLING IS SAFE: tmux only forwards ^[[I/^[[O to a pane whose
              # app itself enabled `?1004h` (the per-pane MODE_FOCUSON gate in tmux
              # window.c) - apps that don't opt in (btop, tio, less, shells) never see
              # them regardless. So the old global-off was a sledgehammer for one app's
              # bug. BENEFIT: restores neovim FocusGained/checktime autoread-on-refocus.
              # NOTE: our command-status "clear on pane view" does NOT rely on this -
              # it uses the focus-events-free window-pane-changed hook (see below).
              # Residual: CC #72067 (open) re-renders on focus-out -> looks like pane
              # activity to `monitor-activity` (off by default here), cosmetic only.
              focusEvents = true;

              # Shell configuration
              shell = if config.programs.zsh.enable then "${config.programs.zsh.package}/bin/zsh" else "${pkgs.bash}/bin/bash";

              extraConfig = ''
                # ╔═══════════════════════════════════════════════════════════════════════════════╗
                # ║  COLOR SCHEME EXPERIMENTATION                                                 ║
                # ║  To change the status bar color scheme:                                       ║
                # ║  1. Edit the 'colorScheme' variable at the top of this file (line 8)         ║
                # ║  2. Options: "default" | "classic" | "subtle" | "high-contrast" |             ║
                # ║              "solarized" | "minimal" | "balanced"                             ║
                # ║  3. Rebuild home-manager: home-manager switch --flake '.#TARGET'             ║
                # ║  4. Reload tmux config: Ctrl-a r                                              ║
                # ╚═══════════════════════════════════════════════════════════════════════════════╝

                # ---- ENVIRONMENT HANDLING ----
                set -g update-environment "DISPLAY SSH_ASKPASS SSH_AUTH_SOCK SSH_AGENT_PID SSH_CONNECTION WINDOWID XAUTHORITY GPG_TTY HOST_IP ADB_SERVER_SOCKET"
                setenv -g NIX_TMUX_SMALL_TERM 80
                setenv -g NIX_TMUX_MEDIUM_TERM 120
                setenv -g NIX_TMUX_LARGE_TERM 160

                set -g default-command "exec ${if config.programs.zsh.enable then "${config.programs.zsh.package}/bin/zsh" else "${pkgs.bash}/bin/bash"}"
              '' + ''
                # ---- TERMINAL AND COLOR SETTINGS ----
                # default-terminal and terminal-overrides live in the `sensible`
                # plugin's extraConfig below so they load before any plugin
                # run-shell (see the comment there).
                # (Removed 2026-08-17: `terminal-features ",*:focus:0"`. It stripped
                # the focus capability so tmux never requested focus reports from the
                # terminal - which also blocks neovim's FocusGained. It was a
                # belt-and-suspenders companion to the old focusEvents=false; both are
                # undone together now that Claude Code no longer mis-renders ^[[I/^[[O.
                # See the focusEvents comment above for the full rationale.)
                set-hook -g client-resized 'refresh-client -S'

                # ---- PANE BORDER ----
                # Plain dividers only: the inactive-pane dimming below marks the
                # active pane, so a highlighted active border (and a border line
                # across the top of every pane) was redundant noise.
                # heavy: owner's pick after trying single/heavy/double live.
                # A border always fills one full cell; only its glyph changes.
                set -g pane-border-lines heavy
                set -g pane-border-style 'fg=colour238'
                set -g pane-active-border-style 'fg=colour238'
                set -g pane-border-status off

                # ---- ACTIVE PANE HIGHLIGHT ----
                # tmux draws borders only BETWEEN panes, so a pane touching the
                # window edge shows its highlighted border on 2 of 4 sides at most.
                # Instead the active pane is the one LIGHTER area (#00222b, a
                # darkened Solarized base03) and everything else is the dark
                # terminal background (#00131a): window padding, pane borders,
                # status bar and the inactive panes.
                # Inactive panes use dim= (tmux >= 3.8): tmux scales EVERY colour
                # in the pane 40% toward black as it draws, including RGB colours
                # (Claude Code's UI, nvim with termguicolors) that no palette
                # trick can reach. bg=#00222b dimmed 40% is #001419, which matches
                # the #00131a around it. Without the explicit bg the pane would
                # dim the terminal background itself to near-black.
                set -g window-style 'bg=#00222b,dim=40'
                set -g window-active-style 'bg=#00222b'${lib.optionalString (paneColours != "") ''

                # dim= turns the 16 basic colours into RGB first. Without the
                # real palette tmux would use its built-in xterm values and the
                # dimmed colours would change hue, so pass the terminal's palette.
                ${paneColours}''}

                # ---- WINDOW MANAGEMENT ----
                set -g renumber-windows on
                set -g bell-action any
                set -g visual-bell off
                set -g set-titles on
                setw -g allow-rename off
                setw -g automatic-rename off
                setw -g pane-base-index 1

                # ---- PREFIX CONFIGURATION ----
                bind C-a send-prefix

                # ---- KEY BINDINGS ----
                bind r source-file ~/.config/tmux/tmux.conf \; display-message -d1000 "Reloaded tmux config"

                # Pane splitting
                bind | split-window -h -c "#{pane_current_path}"
                bind - split-window -v -c "#{pane_current_path}"
                bind v split-window -h -c "#{pane_current_path}"

                # Window navigation (append the command-status clear so navigating
                # via these keys also resets a "done" marker, like select-window does)
                bind l last-window \; ${cmdStateClearOnSelect}
                bind-key -n M-h previous-window \; ${cmdStateClearOnSelect}
                bind-key -n M-l next-window \; ${cmdStateClearOnSelect}

                # Jump to the next/previous window with a "done" command-status
                # marker (purple/blinking - a background command just exited).
                # Alt+Shift+L = next done window, Alt+Shift+H = previous. Wraps in
                # window-index order; the after-select-window hook clears the marker
                # on arrival, same as plain window navigation above.
                bind-key -n M-L run-shell "tmux-goto-done-window next"
                bind-key -n M-H run-shell "tmux-goto-done-window prev"

                # Window reordering - use prefix-based bindings (more reliable in Windows Terminal)
                bind-key < swap-window -t -1\; select-window -t -1
                bind-key > swap-window -t +1\; select-window -t +1

                # Pane resizing
                bind-key -r j resize-pane -D
                bind-key -r k resize-pane -U
                bind-key -r h resize-pane -L
                bind-key -r l resize-pane -R

                # Synchronize panes toggle
                bind s set -w synchronize-panes

                # Monitor activity toggle
                bind m set -w monitor-activity

                # Copy mode bindings
                bind-key -T copy-mode-vi v send -X begin-selection
                bind-key -T copy-mode-vi y send -X copy-selection-and-cancel

                # ---- VIM INTEGRATION (Smart Pane Navigation) ----
                # %hidden required since tmux 3.5+ (bare variable assignments are syntax errors)
                %hidden is_vim="ps -o state= -o comm= -t '#{pane_tty}' | grep -iqE '^[^TXZ ]+ +(\\S+\\/)?g?(view|n?vim?x?)(diff)?''$'"
                bind-key -n 'C-h' if-shell "''$is_vim" 'send-keys C-h' 'select-pane -L'
                bind-key -n 'C-j' if-shell "''$is_vim" 'send-keys C-j' 'select-pane -D'
                bind-key -n 'C-k' if-shell "''$is_vim" 'send-keys C-k' 'select-pane -U'
                bind-key -n 'C-l' if-shell "''$is_vim" 'send-keys C-l' 'select-pane -R'
                bind-key -n 'C-\' if-shell "''$is_vim" 'send-keys C-\' 'select-pane -l'

                bind-key -T copy-mode-vi 'C-h' select-pane -L
                bind-key -T copy-mode-vi 'C-j' select-pane -D
                bind-key -T copy-mode-vi 'C-k' select-pane -U
                bind-key -T copy-mode-vi 'C-l' select-pane -R
                bind-key -T copy-mode-vi 'C-\' select-pane -l

                # ---- NESTED SESSION SUPPORT ----
                # %hidden required since tmux 3.5+ (bare variable assignments are syntax errors)
                %hidden style_normal="${activeScheme.style_normal}"
                %hidden style_nested="${activeScheme.style_nested}"
                %hidden style_current_window="${activeScheme.style_current_window}"
                %hidden lock_closed="${activeScheme.lock_closed}"
                %hidden lock_open="${activeScheme.lock_open}"

                # ---- STATUS BAR CONFIGURATION ----
                set -g status on
                set -g status-interval 1
                set -g status-style "''$style_normal"
                set -g @narrow_width ${narrowWidth}
                set -g @medium_width ${mediumWidth}
                set -g @wide_width ${wideWidth}
                set -g status-left-style "${activeScheme.status_left_style}"
                set -g status-left-length 48
                set -g status-left "${statusLeft}"
                set -g status-right-style "${activeScheme.status_right_style}"
                set -g status-right-length 80
                # Set AFTER the plugins on purpose (Home Manager emits plugins
                # before extraConfig): continuum prepends its autosave job
                # #(continuum_save.sh) to status-right, and this overwrites it.
                # tmux-status-daemon calls that save script instead, once a
                # minute (the script itself enforces @continuum-save-interval).
                set -g status-right "${statusRight}"
                %if "${onMainServer}"
                run-shell -b '${statusDaemon}/bin/tmux-status-daemon ${continuumSaveScript}'
                %else
                run-shell -b '${statusDaemon}/bin/tmux-status-daemon'
                %endif

                # ---- WINDOW CONFIG
                setw -g window-status-style "''$style_normal"
                setw -g window-status-current-style "''$style_current_window"
                setw -g window-status-format '${windowStatusFormat}'
                setw -g window-status-current-format '${windowStatusFormat}'
                set -g status-justify centre
                set -g visual-activity on

                # ---- COMMAND-STATUS: reset clearOnView markers on navigation (D3) ----
                # Clears the VIEWED pane's attention/error/done marker (per-pane, not
                # the whole window). Two legs, NEITHER of which needs focus-events (D3,
                # refined 2026-08-17 after the focus-events research - see the
                # focusEvents comment above):
                #   after-select-window - fires on window (tab) switches: select-window
                #     (prefix-N, choose-tree, mouse, the swap </> binds); clears the
                #     newly-active window's active pane.
                #   window-pane-changed - fires on ACTIVE-PANE changes WITHIN a window:
                #     select-pane (incl. the C-h/j/k/l vim-nav binds), mouse click on a
                #     pane, last-pane, and split-window. Fired from tmux's core
                #     window_set_active_pane() - independent of focus-events (verified
                #     against tmux source), so it works with focusEvents on OR off and
                #     never depends on the terminal delivering focus reports. In the
                #     hook body #{@cmd_state}/`set -up` resolve to the just-entered
                #     (now-active) pane. Strictly more complete than after-select-pane
                #     (which misses last-pane + splits).
                # next/previous/last-window are separate commands, so their bindings
                # (above) append the same clear explicitly.
                set-hook -g after-select-window '${cmdStateClearOnSelect}'
                set-hook -g window-pane-changed '${cmdStateClearOnSelect}'

                # ---- NESTED SESSION TOGGLE (F12) ----
                bind -T root F12 \
                  set prefix None \;\
                  set key-table off \;\
                  set -g status-left "#[''$lock_closed] #[''$style_normal]#{=10;p10:host_short} %b %d %T" \;\
                  send-keys C-a N \;\
                  if -F '#{pane_in_mode}' 'send-keys -X cancel' \;\
                  refresh-client -S

                bind -T off F12 \
                  set -u prefix \;\
                  set -u key-table \;\
                  set -g status-left "#[''$lock_open]${nestedPointer}#[''$style_normal]#{=10;p10:host_short} %b %d %T" \;\
                  send-keys C-a O \;\
                  refresh-client -S

                # ---- SPECIALIZED BINDINGS ----
                # Saves: continuum's timer (every 2 min, silent) plus one silent
                # save when the last terminal detaches. No save per closed
                # session: the next timer save records it. -b: the save takes
                # seconds and must not hold up the detaching client's queue.
                %if "${onMainServer}"
                set-hook -g client-detached 'run-shell -b "${saveOnLastDetach}/bin/tmux-save-on-last-detach #{q:hook_client}"'
                %else
                set-hook -gu client-detached
                %endif
                set-hook -gu session-closed

                # Native session/window tree with big preview (25% tree, 75% preview)
                # Press 'v' at runtime to cycle: OFF → BIG → NORMAL
                bind-key w choose-tree -ZwNN

                # Session pickers
                bind-key t display-popup -E -w 95% -h 95% 'bash -c "tmux-session-picker --layout vertical"'
                bind-key T display-popup -E -w 95% -h 95% 'bash -c "tmux-session-picker --layout horizontal"'

                # Alternative legacy pickers
                bind-key M-T display-popup -E -w 80% -h 80% "tmux-resurrect-browse interactive"
                bind-key M-t run-shell "tmux-resurrect-browse list"

                # Bitbake logfile opener
                if-shell '[ -f "${config.home.homeDirectory}/bin/tmux-open-filename-in-current-pane" ]' \
                  "bind-key -n C-b run-shell \"${config.home.homeDirectory}/bin/tmux-open-filename-in-current-pane 'Logfile of failure stored in:'\""
              '';

              plugins = with pkgs.tmuxPlugins; [
                {
                  # Terminal capabilities go FIRST. Home Manager writes each
                  # plugin's extraConfig before its run-shell, and all plugins
                  # before programs.tmux.extraConfig. At boot the plugin
                  # run-shells (resurrect/continuum restore) take seconds, and a
                  # client that attaches meanwhile is set up without these
                  # overrides: no Tc/RGB, so hex colours like the inactive-pane
                  # #00131a fall back to near-black until it reattaches.
                  plugin = sensible;
                  extraConfig = ''
                    set -g default-terminal "tmux-256color"
                    # Reset first: -ga appends, so every config reload added
                    # another copy of the whole list.
                    set -su terminal-overrides
                    set -ga terminal-overrides ",*256col*:Tc"
                    set -ga terminal-overrides ",alacritty:Tc"
                    set -ga terminal-overrides ",xterm-kitty:Tc"
                    set -ga terminal-overrides ",*:bold=\\E[1m"
                    set -ga terminal-overrides ",*:dim=\\E[2m"
                    set -ga terminal-overrides ",*:smul=\\E[4m"
                    set -ga terminal-overrides ",*:sitm=\\E[3m"
                  '';
                }
                yank
                {
                  plugin = resurrect;
                  extraConfig = ''
                    %if "${onMainServer}"
                    set -g @resurrect-dir '${resurrectDir}'
                    %else
                    set -g @resurrect-dir '${guestResurrectDir}'
                    %endif
                    set -g @resurrect-save 'none'
                    set -g @resurrect-restore 'R'
                    set -g @resurrect-strategy-nvim 'session'
                    set -g @resurrect-strategy-vim 'session'

                    # Pane contents: resurrect's capture off, the incremental
                    # saver as post-save-all hook, capture on only around
                    # restore (why: modules/lib/tmux-incremental-save.nix).
                    ${incrementalSave.resurrectConfig resurrectDir}

                    # "~bin/claude->claude-tmux-restore *" relaunches Claude Code
                    # panes THROUGH the account wrapper so CLAUDE_CONFIG_DIR (and
                    # thus session history / /resume) survives a restore. See the
                    # claude-tmux-restore helper in home.packages below, and the
                    # tmuxPlugins.resurrect override in overlays/default.nix (the
                    # '*' substitution it relies on needs resurrect > 2022-05-01).
                    set -g @resurrect-processes '\
                        "~mosh *" \
                        "~wait4ssh *" \
                        "~tio *" \
                        "~myserial *" \
                        "~picocom *" \
                        "~connect_serial *" \
                        "~tail *" \
                        "~powershell.exe *" \
                        "~*loop *" \
                        "~bin/claude->claude-tmux-restore *" \
                        "~btop" \
                        "~bandwhich" \
                        "~iostat *" \
                        "~iotop-c" \
                        "~nload" \
                        "~gping *" \
                        "~dool *" \
                        "~iftop" \
                    '
                    # KNOWN LIMITATION (2026-04-07): dool will NOT auto-restore via
                    # tmux-resurrect. dool is a Python script, so its pane process
                    # appears as `python3`, and the "~dool *" pattern above never
                    # matches. We deliberately do NOT use "~python3 *" — too broad,
                    # would restore unrelated python tools. dool only runs in the
                    # monitoring dashboard's `extra` window (see
                    # modules/programs/monitoring/monitoring.nix), so the impact is
                    # limited to that one pane after a restore. Re-launch manually
                    # with `dool` if needed.

                    # Pin the save-command strategy to 'ps' (resurrect's default)
                    # explicitly. This was previously set to 'tmux-resurrect-cleanup',
                    # which is NOT a valid strategy (valid: ps/pgrep/gdb/linux_procfs)
                    # and silently fell back to 'ps' - a latent misconfiguration.
                    # Resurrect cleanup runs from tmux-save-on-last-detach (the
                    # client-detached hook above), not via this option; between
                    # detaches save.sh's own pruning (30 days) applies. 'ps' captures
                    # the full command line the "~bin/claude->claude-tmux-restore *"
                    # entry parses on restore.
                    set -g @resurrect-save-command-strategy 'ps'
                    bind-key S run-shell "tmux-save-with-rename"
                  '';
                }
                {
                  plugin = continuum;
                  extraConfig = ''
                    %if "${onMainServer}"
                    set -g @continuum-restore 'on'
                    %else
                    set -g @continuum-restore 'off'
                    %endif
                    set -g @continuum-save-interval '2'
                  '';
                }
              ];
            };

            # Install tmux-auto-attach to ~/bin/ (sourced by shell.nix, not an executable command)
            home.file."bin/tmux-auto-attach" = {
              source = ./files/tmux-auto-attach;
              executable = true;
            };

            # Create persistent directory for tmux-resurrect saves
            home.file.".local/share/tmux/resurrect/.keep" = {
              text = ''
                # This file ensures the resurrect directory exists
                # tmux-resurrect saves will be stored here and persist across home-manager switches
              '';
            };

            # Ensure system tools are available
            home.packages = with pkgs; [
              procps
              bc
              saveIncremental # run by resurrect's post-save-all hook; on PATH for manual -v runs

              # Shared per-pane command-status writer (plan 050 T3). Installed on
              # PATH for interactive/keybinding use; the shell hooks and the CC
              # module reference it by store path.
              tmuxCmdStatePkg

              # Tmux session picker
              (
                let
                  baseScript = pkgs.writers.writeBashBin "tmux-session-picker" (
                    let
                      script = builtins.readFile ./files/tmux-session-picker;
                      terminalUtils = builtins.readFile (libPath + "/terminal-utils.bash");
                      colorUtils = builtins.readFile (libPath + "/color-utils.bash");
                      pathUtils = builtins.readFile (libPath + "/path-utils.bash");
                    in
                    builtins.replaceStrings
                      [
                        ''source "$HOME/.local/lib/terminal-utils.bash"''
                        ''source "$HOME/.local/lib/color-utils.bash"''
                        ''source "$HOME/.local/lib/path-utils.bash"''
                        "TMUX_RESURRECT_RESTORE_SCRIPT_NIX_PLACEHOLDER"
                        "TMUX_CONTINUUM_ENABLED_NIX_PLACEHOLDER"
                      ]
                      [
                        terminalUtils
                        colorUtils
                        pathUtils
                        "${pkgs.tmuxPlugins.resurrect}/share/tmux-plugins/resurrect/scripts/restore.sh"
                        "true"
                      ]
                      script
                  );
                  runtimeDeps = with pkgs; [ fzf tmux parallel python3 fd ripgrep ];
                in
                pkgs.symlinkJoin {
                  name = "tmux-session-picker";
                  paths = [ baseScript ];
                  buildInputs = [ pkgs.makeWrapper ];
                  postBuild = ''
                    wrapProgram $out/bin/tmux-session-picker \
                      --prefix PATH : ${pkgs.lib.makeBinPath runtimeDeps}
                  '';
                  passthru.tests = { };
                }
              )

              # Tmux session picker profiled version
              (pkgs.writeShellApplication {
                name = "tmux-session-picker-profiled";
                text = builtins.readFile ./files/tmux-session-picker-profiled;
                runtimeInputs = with pkgs; [ fzf tmux parallel python3 fd ripgrep time ];
              })

              # Status-line value pusher (on PATH for manual inspection; the
              # config starts it by store path)
              statusDaemon

              # Tmux save with auto-rename
              (pkgs.writeShellApplication {
                name = "tmux-save-with-rename";
                text = builtins.replaceStrings
                  [ "TMUX_RESURRECT_SAVE_SCRIPT_NIX_PLACEHOLDER" ]
                  [ "${pkgs.tmuxPlugins.resurrect}/share/tmux-plugins/resurrect/scripts/save.sh" ]
                  (builtins.readFile ./files/tmux-save-with-rename);
                runtimeInputs = with pkgs; [ tmux ];
              })

              # tmux-resurrect restore shim for Claude Code panes.
              #
              # resurrect records a running claude pane as the resolved wrapper
              # target - an absolute store path with flags but WITHOUT the
              # wrapper's environment - e.g.
              #   /nix/store/<hash>/bin/claude \
              #     --settings=<cfg>/.claude-<acct>/settings.json \
              #     --mcp-config=<cfg>/.claude-<acct>/.mcp.json [/next-task]
              # Replaying that raw command loses CLAUDE_CONFIG_DIR and the rest
              # of the account wrapper's env, so the restored session has no
              # history and an empty /resume. The restore entry
              #   "~bin/claude->claude-tmux-restore *"   (see @resurrect-processes)
              # hands us everything after `.../bin/claude`; we infer the account
              # from the --settings path and relaunch THROUGH the account wrapper
              # (claude<acct>), which re-establishes the environment. A pane that
              # ran /next-task gets a fresh session; otherwise we --continue the
              # most recent session for the pane's cwd. The wrapper re-adds
              # --settings/--mcp-config itself, so we deliberately do not forward
              # them. Account/next-task detection is also stable across a re-save
              # of an already-restored pane.
              #
              # /next-task is NOT passed as a startup prompt: with ~20 Claude
              # instances booting at once after a restore, late ones handled the
              # prompt before their commands were loaded ("Unknown command:
              # /next-task"). Instead we start the wrapper with no prompt and
              # fork a detached typer (this script re-invoked as
              # `--type-next-task <pane>`) that types /next-task + Enter into
              # this pane via `tmux send-keys` once Claude's input box is idle:
              # an empty U+276F input line and no dialog on two consecutive
              # checks a second apart (the check the claude-code auto-park hook
              # uses before typing). It gives up after ~180 s. Outcomes are
              # logged to ${XDG_RUNTIME_DIR:-/tmp}/claude-tmux-restore.log.
              # Without $TMUX_PANE we fall back to `claude<acct> --next-task`.
              #
              # Before any of that, the shim waits until an HTTPS probe of
              # api.anthropic.com gets a reply (override with
              # CLAUDE_RESTORE_PROBE_URL), so Claude's one-shot Remote Control
              # reattach does not run on a network that is not up yet (e.g. the
              # VPN still signing in after a host restart).
              (pkgs.writeShellApplication {
                name = "claude-tmux-restore";
                runtimeInputs = with pkgs; [ coreutils curl gnugrep gnused tmux util-linux ];
                text = /* bash */ ''
                  log="''${XDG_RUNTIME_DIR:-/tmp}/claude-tmux-restore.log"
                  say() { printf '%s %s %s\n' "$(date '+%F %T')" "''${pane:-?}" "$*" >>"$log" 2>/dev/null || true; }

                  # Detached typer: wait for an idle input box, then type /next-task.
                  if [[ "''${1:-}" == "--type-next-task" ]]; then
                    pane="''${2:?pane id}"
                    # Claude Code draws the input as a line starting with U+276F
                    # between two rules; a dialog replaces it.
                    idle_input() {
                      local screen
                      screen="$(tmux capture-pane -p -t "$pane" 2>/dev/null | tail -n 25)" || return 1
                      case "$screen" in *"Do you want"* | *"❯ 1."*) return 1 ;; esac
                      screen="$(printf '%s\n' "$screen" | sed 's/\xc2\xa0/ /g')"
                      grep -qx '❯ *' <<<"$screen"
                    }
                    sleep 3
                    i=0 ok=0
                    while [ "$ok" -lt 2 ]; do
                      cmd="$(tmux display -p -t "$pane" '#{pane_current_command}' 2>/dev/null)" \
                        || { say "STOP pane gone"; exit 0; }
                      # A shell prompt can also start with U+276F: never type
                      # into a pane where Claude has exited or never started.
                      case "$cmd" in
                        bash | zsh | sh | fish | dash) ok=0 ;;
                        *) if idle_input; then ok=$((ok + 1)); else ok=0; fi ;;
                      esac
                      [ "$ok" -ge 2 ] && break
                      i=$((i + 1))
                      [ "$i" -lt 180 ] || { say "GIVE UP input not idle after ~180 s (pane command: $cmd)"; exit 0; }
                      sleep 1
                    done
                    if tmux send-keys -t "$pane" -l '/next-task' && tmux send-keys -t "$pane" Enter; then
                      say "OK typed /next-task after ~$((i + 3)) s"
                    else
                      say "FAIL send-keys /next-task"
                    fi
                    exit 0
                  fi

                  args="$*"

                  account=""
                  if [[ "$args" =~ \.claude-([A-Za-z0-9_-]+)/settings ]]; then
                    account="''${BASH_REMATCH[1]}"
                  fi

                  wrapper="claude"
                  if [[ -n "$account" ]] && command -v "claude''${account}" >/dev/null 2>&1; then
                    wrapper="claude''${account}"
                  fi

                  mode="--continue"
                  case " $args " in
                    *" /next-task "*|*" next-task "*) mode="--next-task" ;;
                  esac

                  # Wait for the network before starting Claude. After a host
                  # restart the corporate VPN can come up many minutes after
                  # the panes are restored; Claude Code tries to reattach its
                  # Remote Control session only once at startup and never
                  # retries, so a pane started on a dead network loses its
                  # link (and a manual /remote-control then mints a duplicate).
                  # Any HTTP reply counts as reachable; a hung or refused
                  # connection does not. No cap: the pane shows why it waits,
                  # and Ctrl-C drops to a shell instead.
                  pane="''${TMUX_PANE:-}"
                  probe_url="''${CLAUDE_RESTORE_PROBE_URL:-https://api.anthropic.com/}"
                  if ! curl -sS -o /dev/null --max-time 5 "$probe_url" 2>/dev/null; then
                    say "WAIT no reply from $probe_url"
                    trap 'say "SKIP wait interrupted; starting a shell"; printf "\n"; exec "''${SHELL:-bash}"' INT
                    printf 'claude-tmux-restore: waiting for network (connect the VPN)... no reply from %s\n' "$probe_url"
                    printf 'Claude (%s %s) starts once it answers. Ctrl-C for a shell.\n' "$wrapper" "$mode"
                    wait_start=$SECONDS
                    until curl -sS -o /dev/null --max-time 5 "$probe_url" 2>/dev/null; do
                      sleep 5
                    done
                    trap - INT
                    say "NET reachable after ~$((SECONDS - wait_start)) s"
                  fi

                  if [[ "$mode" == "--next-task" && -n "$pane" ]]; then
                    if setsid -f "$0" --type-next-task "$TMUX_PANE" </dev/null >>"$log" 2>&1; then
                      exec "$wrapper"
                    fi
                    say "setsid failed; falling back to $wrapper --next-task"
                  fi

                  exec "$wrapper" "$mode"
                '';
              })

              # Jump to the next/previous window carrying a "done" command-status
              # marker (the purple/blinking foreground set by tmux-cmd-state when a
              # background command exits - see commandStatus and
              # modules/lib/tmux-cmd-state.nix). Bound to Alt+Shift+L / Alt+Shift+H.
              # Reads @cmd_state per pane directly (robust; no #{P:} fold needed in
              # list-panes), scopes to the current session, skips the current window,
              # and wraps around in window-index order. The after-select-window hook
              # clears the marker on arrival, exactly like plain window navigation.
              (pkgs.writeShellApplication {
                name = "tmux-goto-done-window";
                runtimeInputs = with pkgs; [ gawk coreutils ];
                text = /* bash */ ''
                  dir="''${1:-next}"
                  t="$(command -v tmux 2>/dev/null)" || exit 0
                  ref=(); [ -n "''${TMUX_PANE:-}" ] && ref=(-t "$TMUX_PANE")

                  sess="$("$t" display -p "''${ref[@]}" '#{session_name}' 2>/dev/null)" || exit 0
                  cur="$("$t" display -p "''${ref[@]}" '#{window_index}' 2>/dev/null)" || exit 0
                  [ -n "$cur" ] || exit 0

                  # window indices in this session with a pane in the 'done' state,
                  # excluding the current window, ascending and de-duplicated.
                  mapfile -t dwins < <("$t" list-panes -s "''${ref[@]}" \
                    -F '#{window_index} #{@cmd_state}' 2>/dev/null \
                    | awk -v c="$cur" '$2=="done" && $1!=c {print $1}' | sort -nu)

                  if [ "''${#dwins[@]}" -eq 0 ]; then
                    "$t" display-message "no windows with a completed (done) command" 2>/dev/null || true
                    exit 0
                  fi

                  target=""
                  case "$dir" in
                    prev|previous|h|H)
                      for ((i=''${#dwins[@]}-1; i>=0; i--)); do
                        if [ "''${dwins[i]}" -lt "$cur" ]; then target="''${dwins[i]}"; break; fi
                      done
                      [ -z "$target" ] && target="''${dwins[''${#dwins[@]}-1]}"
                      ;;
                    *)
                      for w in "''${dwins[@]}"; do
                        if [ "$w" -gt "$cur" ]; then target="$w"; break; fi
                      done
                      [ -z "$target" ] && target="''${dwins[0]}"
                      ;;
                  esac

                  "$t" select-window -t "$sess:$target" 2>/dev/null || true
                '';
              })

              # Tmux test data generator
              (pkgs.writeShellApplication {
                name = "tmux-test-data-generator";
                text = builtins.readFile ./files/tmux-test-data-generator;
                runtimeInputs = with pkgs; [ coreutils ];
                passthru.tests = {
                  syntax = pkgs.runCommand "test-tmux-test-data-generator-syntax" { } ''
                    echo "✅ Syntax validation passed at build time" > $out
                  '';
                };
              })

              # Optimized tmux parser
              (pkgs.writeShellApplication {
                name = "tmux-parser-optimized";
                text = /* bash */ ''
                  #!/usr/bin/env bash
                  set -euo pipefail

                  if [[ $# -eq 0 ]]; then
                      echo "Usage: tmux-parser-optimized <resurrect_file> [current_session_file]" >&2
                      exit 1
                  fi

                  resurrect_file="$1"
                  current_session_file="''${2:-}"

                  if [[ ! -f "$resurrect_file" ]]; then
                      exit 1
                  fi

                  session_name=$(awk '/^session\t/ {print $2; exit}' "$resurrect_file" 2>/dev/null || echo "unknown")
                  window_count=$(grep -c "^window" "$resurrect_file" 2>/dev/null || echo "0")
                  pane_count=$(grep -c "^pane" "$resurrect_file" 2>/dev/null || echo "0")

                  basename=$(basename "$resurrect_file" .txt)
                  if [[ "$basename" =~ tmux_resurrect_([0-9]{8}_[0-9]{6}) ]]; then
                      timestamp="''${BASH_REMATCH[1]}"
                  else
                      timestamp="19700101_000000"
                  fi

                  summary="''${window_count}w/''${pane_count}p"

                  is_current="false"
                  if [[ -n "$current_session_file" && "$resurrect_file" == "$current_session_file" ]]; then
                      is_current="true"
                  fi

                  printf "%s\x1F%s\x1F%s\x1F%s\x1F%s\x1F%s\n" \
                      "$session_name" "$window_count" "$pane_count" "$timestamp" "$summary" "$is_current"
                '';
                runtimeInputs = with pkgs; [ coreutils gnugrep gawk ];
              })

              # Tmux resurrect cleanup script
              (pkgs.writers.writeBashBin "tmux-resurrect-cleanup" ''
                #!/usr/bin/env bash

                RESURRECT_DIR="${config.home.homeDirectory}/.local/share/tmux/resurrect"

                if [[ ! -d "$RESURRECT_DIR" ]]; then
                  exit 0
                fi

                # Resolve the 'last' symlink target so we never delete it
                LAST_FILE=""
                if [[ -L "$RESURRECT_DIR/last" ]]; then
                  LAST_FILE="$(readlink "$RESURRECT_DIR/last")"
                  # Handle both relative and absolute symlink targets
                  [[ "$LAST_FILE" != /* ]] && LAST_FILE="$RESURRECT_DIR/$LAST_FILE"
                fi

                # Delete small (empty/corrupt) files, but never the last-linked file or the symlink
                find "$RESURRECT_DIR" -name "tmux_resurrect_*.txt" -size -50c -print0 2>/dev/null \
                  | while IFS= read -r -d "" f; do
                      [[ "$f" -ef "''${LAST_FILE:-}" ]] && continue
                      rm -f "$f"
                    done

                # Delete files older than 30 days, but never the last-linked file
                find "$RESURRECT_DIR" -name "tmux_resurrect_*.txt" -mtime +30 -print0 2>/dev/null \
                  | while IFS= read -r -d "" f; do
                      [[ "$f" -ef "''${LAST_FILE:-}" ]] && continue
                      rm -f "$f"
                    done

                # Keep only the 50 most recent files, but never delete the last-linked file
                cd "$RESURRECT_DIR" 2>/dev/null || exit 0
                ls -t tmux_resurrect_*.txt 2>/dev/null | tail -n +51 | while IFS= read -r f; do
                  [[ "$RESURRECT_DIR/$f" -ef "''${LAST_FILE:-}" ]] && continue
                  rm -f "$f"
                done
              '')

              # Tmux resurrect session browser
              (pkgs.writers.writeBashBin "tmux-resurrect-browse" ''
                #!/usr/bin/env bash

                RESURRECT_DIR="$HOME/.local/share/tmux/resurrect"

                if [[ ! -d "$RESURRECT_DIR" ]]; then
                    echo "Error: tmux-resurrect directory not found at $RESURRECT_DIR"
                    exit 1
                fi

                current_file=""
                if [[ -L "$RESURRECT_DIR/last" ]]; then
                    current_file=$(basename "$(readlink -f "$RESURRECT_DIR/last")")
                fi

                list_sessions() {
                    echo "Available tmux resurrect sessions:"
                    echo "==================================="
                    echo

                    local i=1
                    for file in $(ls -t "$RESURRECT_DIR"/tmux_resurrect_*.txt 2>/dev/null); do
                        basename=$(basename "$file" .txt)
                        timestamp=''${basename#tmux_resurrect_}

                        year=''${timestamp:0:4}
                        month=''${timestamp:4:2}
                        day=''${timestamp:6:2}
                        hour=''${timestamp:9:2}
                        minute=''${timestamp:11:2}

                        formatted="$year-$month-$day $hour:$minute"

                        windows=$(grep -c "^window" "$file" 2>/dev/null || echo 0)
                        panes=$(grep -c "^pane" "$file" 2>/dev/null || echo 0)

                        marker=""
                        if [[ "$(basename "$file")" == "$current_file" ]]; then
                            marker=" [CURRENT]"
                        fi

                        printf "%2d) %s - %2d windows, %2d panes%s\n" \
                            "$i" "$formatted" "$windows" "$panes" "$marker"

                        ((i++))
                    done
                    echo
                    echo "Use: tmux-resurrect-browse restore <number> to restore a session"
                }

                restore_session() {
                    local session_num="$1"

                    if ! [[ "$session_num" =~ ^[0-9]+$ ]]; then
                        echo "Error: Please provide a valid session number"
                        list_sessions
                        exit 1
                    fi

                    local i=1
                    local target_file=""
                    for file in $(ls -t "$RESURRECT_DIR"/tmux_resurrect_*.txt 2>/dev/null); do
                        if [[ $i -eq $session_num ]]; then
                            target_file="$file"
                            break
                        fi
                        ((i++))
                    done

                    if [[ -z "$target_file" ]]; then
                        echo "Error: Session number $session_num not found"
                        list_sessions
                        exit 1
                    fi

                    echo "Setting session #$session_num to restore..."
                    ln -sf "$(basename "$target_file")" "$RESURRECT_DIR/last"

                    basename=$(basename "$target_file" .txt)
                    timestamp=''${basename#tmux_resurrect_}
                    year=''${timestamp:0:4}
                    month=''${timestamp:4:2}
                    day=''${timestamp:6:2}
                    hour=''${timestamp:9:2}
                    minute=''${timestamp:11:2}
                    echo "Selected: $year-$month-$day $hour:$minute"

                    if [[ -n "''${TMUX:-}" ]]; then
                        echo "Restoring session..."
                        tmux run-shell "${pkgs.tmuxPlugins.resurrect}/share/tmux-plugins/resurrect/scripts/restore.sh"
                        echo "Session restored!"
                    else
                        echo "Now run 'tmux' and press [Prefix+R] to restore the session"
                    fi
                }

                interactive_mode() {
                    clear
                    list_sessions
                    echo
                    echo "-----------------------------------"
                    echo "Enter session number to restore"
                    echo "Press 'q' or Ctrl-C to quit"
                    echo "-----------------------------------"
                    echo -n "Choice: "

                    read -r choice

                    if [[ "$choice" == "q" ]] || [[ "$choice" == "Q" ]]; then
                        echo "Exiting..."
                        exit 0
                    elif [[ "$choice" =~ ^[0-9]+$ ]]; then
                        restore_session "$choice"
                        echo
                        echo "Press any key to exit..."
                        read -n1 -r
                    else
                        echo "Invalid choice: $choice"
                        echo "Press any key to continue..."
                        read -n1 -r
                        interactive_mode
                    fi
                }

                case "''${1:-list}" in
                    list)
                        list_sessions
                        ;;
                    restore)
                        if [[ -z "''${2:-}" ]]; then
                            echo "Usage: $0 restore <session-number>"
                            echo
                            list_sessions
                            exit 1
                        fi
                        restore_session "$2"
                        ;;
                    interactive)
                        interactive_mode
                        ;;
                    *)
                        echo "Usage: $0 [list|restore <number>|interactive]"
                        exit 1
                        ;;
                esac
              '')
            ];
          }

          # Auto-reload on home-manager generation change
          (lib.mkIf config.programs.tmux.autoReload.enable {
            programs.zsh.initContent = lib.mkAfter ''
              # Auto-reload tmux config on home-manager generation change
              if [[ -n "$TMUX" ]]; then
                current_gen=$(readlink ~/.local/state/nix/profiles/home-manager 2>/dev/null)

                if [[ -n "$current_gen" ]]; then
                  session_id=$(tmux display-message -p '#{session_id}' 2>/dev/null)
                  gen_marker="/tmp/tmux-hm-gen-''${session_id}"

                  if [[ ! -f "$gen_marker" ]] || [[ "$(cat "$gen_marker" 2>/dev/null)" != "$current_gen" ]]; then
                    if mkdir "''${gen_marker}.lock" 2>/dev/null; then
                      tmux source-file ~/.config/tmux/tmux.conf 2>/dev/null && \
                        echo "$current_gen" > "$gen_marker"
                      rmdir "''${gen_marker}.lock"
                    fi
                  fi
                fi
              fi
            '';

            programs.bash.initExtra = lib.mkIf config.programs.bash.enable (lib.mkAfter ''
              # Auto-reload tmux config on home-manager generation change
              if [[ -n "$TMUX" ]]; then
                current_gen=$(readlink ~/.local/state/nix/profiles/home-manager 2>/dev/null)

                if [[ -n "$current_gen" ]]; then
                  session_id=$(tmux display-message -p '#{session_id}' 2>/dev/null)
                  gen_marker="/tmp/tmux-hm-gen-''${session_id}"

                  if [[ ! -f "$gen_marker" ]] || [[ "$(cat "$gen_marker" 2>/dev/null)" != "$current_gen" ]]; then
                    if mkdir "''${gen_marker}.lock" 2>/dev/null; then
                      tmux source-file ~/.config/tmux/tmux.conf 2>/dev/null && \
                        echo "$current_gen" > "$gen_marker"
                      rmdir "''${gen_marker}.lock"
                    fi
                  fi
                fi
              fi
            '');
          })

          # Per-window command lifecycle indicators.
          #
          # Shell hooks set a per-window @cmd_state user option on each command
          # boundary and force a status redraw with refresh-client -S:
          #   preexec  -> "running"  (a real command started; set regardless of focus
          #               so that switching away mid-command still shows it running)
          #   precmd   -> if this window is ACTIVE (you're looking at it) the marker is
          #               cleared to original - a completion in the window you're viewing
          #               needs no notification; if it's a BACKGROUND window it is set to
          #               "done" so you get a visual notification, cleared when you
          #               navigate to it.
          # Styling is applied by native #{?} conditionals in window-status-format
          # (see the let block / commandStatus.style). The "done" marker is also cleared
          # when the window is navigated to (after-select-window hook + nav-key binds).
          # The per-shell "ran" guard ensures shell startup and bare Enter presses do
          # NOT mark a window.
          #
          # Implemented for every shell this config might make interactive
          # (zsh / bash / fish), each guarded by its own enable flag, so the
          # indicator works regardless of which shell is selected.
          #
          # Plan 050 T5: this is the generic `shell` SOURCE. It is gated on
          # commandStatus.sources.shell.enable (default on) so it can be turned off
          # independently - e.g. to drive the indicator ONLY from per-program
          # sources like Claude Code - without disabling the whole indicator.
          (lib.mkIf
            (config.programs.tmux.commandStatus.enable
              && config.programs.tmux.commandStatus.sources.shell.enable)
            {
              programs.zsh.initContent = lib.mkIf config.programs.zsh.enable (lib.mkAfter ''
                # Tmux per-pane command status indicator (zsh preexec/precmd).
                # The shared tmux-cmd-state helper is the single writer (set/clear/
                # active-suppression + redraw all live there); the shell only owns
                # the "ran" guard so startup / bare-Enter do NOT mark a pane.
                if [[ -n "$TMUX" ]]; then
                  _tmux_cmd_ran=""
                  _tmux_cmd_preexec() { _tmux_cmd_ran=1; ${cmdStateBin} running; }
                  _tmux_cmd_precmd() {
                    [[ -n "$_tmux_cmd_ran" ]] || return   # only after a real command
                    _tmux_cmd_ran=""
                    ${cmdStateBin} done
                  }
                  autoload -Uz add-zsh-hook
                  add-zsh-hook preexec _tmux_cmd_preexec
                  add-zsh-hook precmd _tmux_cmd_precmd
                fi
              '');

              programs.bash.initExtra = lib.mkIf config.programs.bash.enable (lib.mkAfter ''
                # Tmux per-pane command status indicator (bash DEBUG trap + PROMPT_COMMAND).
                # The shared tmux-cmd-state helper is the single writer; the shell
                # owns only the first-command-of-line + "ran" guards.
                if [[ -n "$TMUX" ]]; then
                  _tmux_cmd_at_prompt=1
                  _tmux_cmd_ran=0
                  _tmux_cmd_preexec() {
                    [[ -n "$COMP_LINE" ]] && return                 # skip during completion
                    [[ "$BASH_COMMAND" == _tmux_cmd_postcmd* ]] && return
                    [[ "$_tmux_cmd_at_prompt" == 1 ]] || return     # only the first command of the line
                    _tmux_cmd_at_prompt=0
                    _tmux_cmd_ran=1
                    ${cmdStateBin} running
                  }
                  _tmux_cmd_postcmd() {
                    _tmux_cmd_at_prompt=1
                    [[ "$_tmux_cmd_ran" == 1 ]] || return           # only after a real command
                    _tmux_cmd_ran=0
                    ${cmdStateBin} done
                  }
                  trap '_tmux_cmd_preexec' DEBUG
                  case "$PROMPT_COMMAND" in
                    *_tmux_cmd_postcmd*) ;;
                    *) PROMPT_COMMAND="_tmux_cmd_postcmd''${PROMPT_COMMAND:+; $PROMPT_COMMAND}" ;;
                  esac
                fi
              '');

              programs.fish.interactiveShellInit = lib.mkIf config.programs.fish.enable (lib.mkAfter ''
                # Tmux per-pane command status indicator (fish preexec/postexec events).
                # The shared tmux-cmd-state helper is the single writer; the shell
                # owns only the "ran" guard.
                if set -q TMUX
                  function _tmux_cmd_preexec --on-event fish_preexec
                    set -g _tmux_cmd_ran 1
                    ${cmdStateBin} running
                  end
                  function _tmux_cmd_postexec --on-event fish_postexec
                    set -q _tmux_cmd_ran; or return   # only after a real command
                    set -e _tmux_cmd_ran
                    ${cmdStateBin} done
                  end
                end
              '');
            })
        ];
      };

    # === NixOS Module ===
    # Basic system-level tmux configuration
    nixos.tmux = { pkgs, lib, ... }: {
      programs.tmux = {
        enable = lib.mkDefault true;
        # Same tmux as home-manager (see pkgs/tmux-pinned); NixOS pkgs may
        # lack our overlay.
        package = lib.mkDefault (pkgs.callPackage ../../../pkgs/tmux-pinned { });
        clock24 = lib.mkDefault true;
        terminal = lib.mkDefault "screen-256color";
      };
    };

    # === Darwin Module ===
    # Basic system-level tmux configuration for Darwin
    darwin.tmux = { pkgs, lib, ... }: {
      programs.tmux = {
        enable = lib.mkDefault true;
      };
    };
  };
}
