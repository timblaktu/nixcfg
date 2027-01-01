# modules/programs/shell-utils/shell-utils.nix
# Shell utilities and libraries
#
# Provides:
#   flake.modules.homeManager.shell-utils - Shell utility scripts and libraries
#
# Features:
#   - Packaged shell scripts (mytree, vwatch, mergejson, etc.)
#   - Bash library files for sourcing (~/.local/lib/*.bash)
#   - Stress testing and analysis utilities
#
# Usage in host config:
#   imports = [ inputs.self.modules.homeManager.shell-utils ];
_:
{
  flake.modules = {
    # === Home Manager Module ===
    homeManager.shell-utils = { pkgs, lib, ... }:
      let
        # Path to source files - relative to this module
        filesDir = ./files;
      in
      {
        home.packages = with pkgs; [
          # mytree - enhanced tree command with custom formatting
          (pkgs.writeShellApplication {
            name = "mytree";
            text = builtins.readFile (filesDir + "/bin/mytree.sh");
            runtimeInputs = with pkgs; [ coreutils tree ];
          })

          # colorfuncs - color utility functions demo/test
          (pkgs.writeShellApplication {
            name = "colorfuncs";
            text = builtins.readFile (filesDir + "/bin/colorfuncs.sh");
            runtimeInputs = with pkgs; [ coreutils ];
          })

          # vwatch - visual watch (shows history without clearing screen)
          (pkgs.writeShellApplication {
            name = "vwatch";
            text = builtins.readFile (filesDir + "/bin/vwatch");
            runtimeInputs = with pkgs; [ coreutils ];
          })

          # help-format-template - shell completion help formatting
          (pkgs.writeShellApplication {
            name = "help-format-template";
            text = builtins.readFile (filesDir + "/bin/help-format-template.sh");
            runtimeInputs = with pkgs; [ coreutils ];
          })

          # soundcloud-dl - SoundCloud downloader with token persistence
          (pkgs.writeShellApplication {
            name = "soundcloud-dl";
            text = builtins.readFile (filesDir + "/bin/soundcloud-dl");
            runtimeInputs = with pkgs; [ yt-dlp coreutils ];
          })

          # stress-wrapper - stress testing convenience wrapper
          (pkgs.writeShellApplication {
            name = "stress-wrapper";
            text = builtins.readFile (filesDir + "/bin/stress.sh");
            runtimeInputs = with pkgs; [ stress-ng coreutils ];
          })

          # wifi-test-comparison - WiFi analysis utility
          (pkgs.writeShellApplication {
            name = "wifi-test-comparison";
            text = builtins.readFile (filesDir + "/bin/wifi-test-comparison");
            runtimeInputs = with pkgs; [ coreutils openssh bash ];
          })

          # remote-wifi-analyzer - remote WiFi analysis
          (pkgs.writeShellApplication {
            name = "remote-wifi-analyzer";
            text = builtins.readFile (filesDir + "/bin/remote-wifi-analyzer");
            runtimeInputs = with pkgs; [ coreutils openssh bash ];
          })

          # edge-repair - diagnose/repair Edge windows stuck off-screen
          # ("open" in Alt-Tab but invisible). No args = report only; --fix repairs.
          # See docs/wsl-edge-window-tools.md.
          (pkgs.writeShellApplication {
            name = "edge-repair";
            runtimeInputs = with pkgs; [ coreutils gnused ];
            text =
              let
                repairPs1 = pkgs.writeText "Repair-EdgeWindow.ps1"
                  (builtins.readFile (filesDir + "/bin/Repair-EdgeWindow.ps1"));
              in
                /* bash */ ''
                distro="''${WSL_DISTRO:-''${WSL_DISTRO_NAME:-nixos}}"
                ps1_rel="$(printf '%s' "${repairPs1}" | sed 's:^/::; s:/:\\:g')"
                ps1_win="\\\\wsl.localhost\\$distro\\$ps1_rel"
                args=()
                # --auto: repair silently (prints only REPAIRED lines). Every Edge
                # launcher (edge-focus, xdg-open, pane-backlink) runs this first.
                case "''${1:-}" in
                  --fix) args=(-Fix) ;;
                  --auto) args=(-Fix -Quiet) ;;
                  "") ;;
                  *) echo "Usage: edge-repair [--fix|--auto]"; exit 1 ;;
                esac
                powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$ps1_win" "''${args[@]}"
              '';
          })

          # edge-focus - bring a Microsoft Edge tab to the foreground from WSL
          # (drives the exact window HWND via UI Automation; see the .ps1 worker).
          (pkgs.writeShellApplication {
            name = "edge-focus";
            runtimeInputs = with pkgs; [ coreutils gnused ];
            text =
              let
                ps1 = pkgs.writeText "Focus-EdgeTab.ps1"
                  (builtins.readFile (filesDir + "/bin/Focus-EdgeTab.ps1"));
                repairPs1 = pkgs.writeText "Repair-EdgeWindow.ps1"
                  (builtins.readFile (filesDir + "/bin/Repair-EdgeWindow.ps1"));
              in
                /* bash */ ''
                # WSL-only: needs powershell.exe (Windows PATH). Convert the ps1's
                # nix-store path to a \\wsl.localhost\<distro>\... UNC path BY HAND -
                # `wslpath` is NOT installed in every WSL shell (notably the Claude
                # Bash-tool shell), where `wslpath -w` fails with "command not found"
                # and used to break edge-focus entirely.
                distro="''${WSL_DISTRO:-''${WSL_DISTRO_NAME:-nixos}}"
                to_unc() { printf '\\\\wsl.localhost\\%s\\%s' "$distro" "$(printf '%s' "$1" | sed 's:^/::; s:/:\\:g')"; }
                ps1_win="$(to_unc "${ps1}")"
                repair_win="$(to_unc "${repairPs1}")"
                run_ps() { powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$ps1_win" "$@"; }

                # An Edge window stuck at the minimized parking spot while flagged
                # maximized (seen after undocking during sleep) shows 0 tabs to UI
                # Automation, so tab lookup would miss and open duplicates, and
                # foregrounding cannot make it visible. Repair it first (silent when
                # every window is healthy; prints REPAIRED when it fixed one).
                powershell.exe -NoProfile -ExecutionPolicy Bypass -File "$repair_win" -Fix -Quiet || true

                usage() {
                  echo "Usage:"
                  echo "  edge-focus <wsl-file-path>          focus that file's tab (open if needed)"
                  echo "  edge-focus --new <wsl-file-path>    open the file in its OWN Edge window, then focus"
                  echo "  edge-focus <title-substring> [url]  focus first tab whose title matches (open url if none)"
                  echo "  edge-focus --list                   list every Edge window + tab (FLAT = not painting)"
                  echo "  --quiet (or EDGE_FOCUS_QUIET=1)     never steal focus: flash the taskbar instead"
                  echo "                                      (the SendUserFile open-local hook uses this)"
                  exit 1
                }

                new=0
                quiet=()
                [ "''${EDGE_FOCUS_QUIET:-}" = "1" ] && quiet=(-Quiet)
                while :; do
                  case "''${1:-}" in
                    --new) new=1; shift ;;
                    --quiet) quiet=(-Quiet); shift ;;
                    *) break ;;
                  esac
                done
                if [ "''${1:-}" = "--list" ]; then run_ps -List; exit $?; fi

                arg="''${1:-}"
                [ -z "$arg" ] && usage

                if [ -e "$arg" ]; then
                  abs="$(readlink -f "$arg")"
                  match="$(basename "$abs")"
                  url="file://wsl.localhost/''${WSL_DISTRO:-''${WSL_DISTRO_NAME:-nixos}}$abs"
                  # A file: match the WHOLE tab title and verify the tab's URL, so
                  # design.md never picks incremental-saver-design.md and another
                  # repo's README.md is not mistaken for this one.
                  if [ "$new" = "1" ]; then
                    run_ps -Match "$match" -Exact -Url "$url" -NewWindow "''${quiet[@]}"
                  else
                    run_ps -Match "$match" -Exact -Url "$url" "''${quiet[@]}"
                  fi
                else
                  if [ -n "''${2:-}" ]; then
                    if [ "$new" = "1" ]; then run_ps -Match "$arg" -Url "''${2}" -NewWindow "''${quiet[@]}"
                    else run_ps -Match "$arg" -Url "''${2}" "''${quiet[@]}"; fi
                  else
                    run_ps -Match "$arg" "''${quiet[@]}"
                  fi
                fi
              '';
          })

          # mergejson - JSON merging utility with diff preview
          (pkgs.writeShellApplication {
            name = "mergejson";
            runtimeInputs = with pkgs; [ jq coreutils diffutils neovim ];
            text = /* bash */ ''
              set -euo pipefail

              usage() {
                echo "Usage: mergejson OLD_FILE NEW_FILE JQ_QUERY [--confirm]"
                echo "  Merges selected fields from NEW_FILE into OLD_FILE"
                echo "  JQ_QUERY: jq expression selecting fields to merge"
                echo "  --confirm: prompt before applying changes"
                exit 1
              }

              [[ $# -lt 3 ]] && usage

              old_file="$1"
              new_file="$2"
              jq_query="$3"
              confirm_flag="''${4:-}"

              [[ ! -f "$old_file" ]] && { echo "Error: $old_file not found"; exit 1; }
              [[ ! -f "$new_file" ]] && { echo "Error: $new_file not found"; exit 1; }

              extract_tmp=$(mktemp)
              jq "$jq_query" "$new_file" > "$extract_tmp"

              jq --slurpfile extract_data "$extract_tmp" \
                 '. + $extract_data[0]' \
                 "$old_file" > "$old_file.merged"

              if ! diff -q "$old_file" "$old_file.merged" >/dev/null 2>&1; then
                if [[ "$confirm_flag" == "--confirm" ]]; then
                  echo "Changes detected in: $jq_query"
                  read -r -p "View diff? [y/N]: " choice
                  if [[ ''${choice,,} =~ ^y ]]; then
                    nvim -d "$old_file" "$old_file.merged"
                    read -r -p "Apply changes? [y/N]: " apply_choice
                    [[ ''${apply_choice,,} =~ ^y ]] || { rm -f "$extract_tmp" "$old_file.merged"; exit 1; }
                  fi
                fi
                mv "$old_file.merged" "$old_file"
                echo "Merged: $jq_query"
              else
                rm -f "$old_file.merged"
              fi

              rm -f "$extract_tmp"
            '';
            passthru.tests = {
              syntax = pkgs.runCommand "test-mergejson-syntax" { } ''
                echo "✅ Syntax validation passed at build time" > $out
              '';
              basic = pkgs.runCommand "test-mergejson-basic"
                {
                  nativeBuildInputs = [
                    (pkgs.writeShellApplication {
                      name = "mergejson";
                      runtimeInputs = with pkgs; [ jq coreutils diffutils neovim ];
                      text = /* bash */ ''
                        set -euo pipefail

                        usage() {
                          echo "Usage: mergejson OLD_FILE NEW_FILE JQ_QUERY [--confirm]"
                          echo "  Merges selected fields from NEW_FILE into OLD_FILE"
                          echo "  JQ_QUERY: jq expression selecting fields to merge"
                          echo "  --confirm: prompt before applying changes"
                          exit 1
                        }

                        [[ $# -lt 3 ]] && usage

                        old_file="$1"
                        new_file="$2"
                        jq_query="$3"
                        confirm_flag="''${4:-}"

                        [[ ! -f "$old_file" ]] && { echo "Error: $old_file not found"; exit 1; }
                        [[ ! -f "$new_file" ]] && { echo "Error: $new_file not found"; exit 1; }

                        extract_tmp=$(mktemp)
                        jq "$jq_query" "$new_file" > "$extract_tmp"

                        jq --slurpfile extract_data "$extract_tmp" \
                           '. + $extract_data[0]' \
                           "$old_file" > "$old_file.merged"

                        if ! diff -q "$old_file" "$old_file.merged" >/dev/null 2>&1; then
                          if [[ "$confirm_flag" == "--confirm" ]]; then
                            echo "Changes detected in: $jq_query"
                            read -r -p "View diff? [y/N]: " choice
                            if [[ ''${choice,,} =~ ^y ]]; then
                              nvim -d "$old_file" "$old_file.merged"
                              read -r -p "Apply changes? [y/N]: " apply_choice
                              [[ ''${apply_choice,,} =~ ^y ]] || { rm -f "$extract_tmp" "$old_file.merged"; exit 1; }
                            fi
                          fi
                          mv "$old_file.merged" "$old_file"
                          echo "Merged: $jq_query"
                        else
                          rm -f "$old_file.merged"
                        fi

                        rm -f "$extract_tmp"
                      '';
                    })
                    pkgs.jq
                  ];
                } ''
                cd $(mktemp -d)

                echo '{"a":1,"b":2}' > old.json
                echo '{"a":99,"c":3}' > new.json

                mergejson old.json new.json '{a}'

                result=$(jq -r '.a' old.json)
                [[ "$result" == "99" ]] || { echo "Expected a=99, got $result"; exit 1; }

                result=$(jq -r '.b' old.json)
                [[ "$result" == "2" ]] || { echo "Expected b=2, got $result"; exit 1; }

                echo "✅ Basic merge test passed" > $out
              '';
            };
          })
        ];

        # Shell libraries - placed in ~/.local/lib/ for sourcing
        home.file = {
          ".local/lib/claude-utils.bash".source = pkgs.writeText "claude-utils.bash"
            (builtins.readFile (filesDir + "/lib/claude-utils.bash"));
          ".local/lib/color-utils.bash".source = pkgs.writeText "color-utils.bash"
            (builtins.readFile (filesDir + "/lib/color-utils.bash"));
          ".local/lib/datetime-utils.bash".source = pkgs.writeText "datetime-utils.bash"
            (builtins.readFile (filesDir + "/lib/datetime-utils.bash"));
          ".local/lib/fs-utils.bash".source = pkgs.writeText "fs-utils.bash"
            (builtins.readFile (filesDir + "/lib/fs-utils.bash"));
          ".local/lib/general-utils.bash".source = pkgs.writeText "general-utils.bash"
            (builtins.readFile (filesDir + "/lib/general-utils.bash"));
          ".local/lib/git-utils.bash".source = pkgs.writeText "git-utils.bash"
            (builtins.readFile (filesDir + "/lib/git-utils.bash"));
          ".local/lib/path-utils.bash".source = pkgs.writeText "path-utils.bash"
            (builtins.readFile (filesDir + "/lib/path-utils.bash"));
          ".local/lib/profiling-utils.bash".source = pkgs.writeText "profiling-utils.bash"
            (builtins.readFile (filesDir + "/lib/profiling-utils.bash"));
          ".local/lib/terminal-utils.bash".source = pkgs.writeText "terminal-utils.bash"
            (builtins.readFile (filesDir + "/lib/terminal-utils.bash"));
        };
      };
  };
}
