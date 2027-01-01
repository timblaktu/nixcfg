# modules/flake-parts/tests.nix
# Tier-0 eval-regression gate for NixOS + Home Manager configurations
#
# Plan 054 P5a consolidated this suite: per-host/-module standalone eval checks
# were folded into batched gates (regression-test, eval-hm-modules,
# eval-nixos-modules), the misnamed build-*-dryrun forcers were renamed to
# eval-*, the SSH-2223 triple was merged into one eval-wsl-settings-ssh-port,
# and pure no-op checks were deleted. See docs/VMTEST-TARGET-DESIGN.md §T0.
{ inputs, self, config, ... }:
let
  inherit (config.meta) username;

  # === SSOT module counts (Plan 069 T1) ===
  # The authoritative module counts are the lengths of the exported module
  # attrsets. Deriving them here at EVAL time (not hardcoding literals) is the
  # whole point: the doc-module-counts check below greps the docs for these
  # exact numbers, so any drift between an attrset and the docs fails the build.
  nixosCount = builtins.length (builtins.attrNames self.nixosModules);
  hmCount = builtins.length (builtins.attrNames self.homeManagerModules);
  darwinCount = builtins.length (builtins.attrNames self.darwinModules);
  totalCount = nixosCount + hmCount + darwinCount;
in
{
  perSystem = { config, self', inputs', pkgs, system, lib, ... }:
    let
      # Helper function to create a Home Manager ACTIVATION test.
      #
      # Unlike a plain eval (which only references string attrs and so forces
      # config *evaluation*), this forces the activationPackage — including the
      # generated activation-script.drv — to actually BUILD. That is the only
      # thing that exercises activation-string generators such as the
      # claude-code .claude.json `jq_args` block, where a shell-quoting bug
      # (an apostrophe in a hook body breaking a single-quoted JSON literal)
      # produced a bash syntax error that `nix flake check --no-build` and the
      # eval tests both passed straight over (Plan 046, 2026-06-25).
      #
      # CAVEAT: this check only provides protection when it is BUILT. The fast
      # commit gate runs `nix flake check --no-build`, which skips building
      # checks, so it will NOT catch activation-string regressions. Exercise it
      # via full `nix flake check` (final PR validation / CI) or directly:
      #   nix build '.#checks.x86_64-linux.activate-hm-thinky-nixos'
      mkHmActivationTest = name: configName:
        let
          activationPackage = self.homeConfigurations.${configName}.activationPackage;
        in
        pkgs.runCommand "activate-hm-${name}"
          {
            meta = {
              description = "Activation-script BUILD test for ${configName} HM configuration";
              maintainers = [ ];
              timeout = 300;
            };
            # Referencing the activationPackage as a build input forces it (and
            # the activation-script.drv it depends on) to build.
            inherit activationPackage;
          } ''
          echo "Building activation script for ${configName}..."
          test -x "$activationPackage/activate" \
            || (echo "❌ activation script missing or not executable" && exit 1)
          # Belt-and-suspenders: the activate script is bash; syntax-check it so
          # a future generator bug surfaces here as a clear failure, not a
          # mid-switch crash on the user's host.
          ${pkgs.bash}/bin/bash -n "$activationPackage/activate" \
            || (echo "❌ activation script has a shell syntax error" && exit 1)
          echo "✅ ${configName} activation script built and is syntactically valid"
          touch $out
        '';

      # Helper function to create module integration tests
      mkModuleTest = { name, description, hostName, attributes, checks }:
        pkgs.runCommand name
          ({
            meta = {
              inherit description;
              maintainers = [ ];
              timeout = 30;
            };
          } // attributes) ''
          echo "${description}..."
          # If we got here, the configuration evaluated successfully
          ${checks}
          echo "✅ ${description} passed"
          touch $out
        '';

      # === Tier-0 batched-eval helpers (Plan 054 P5a) ===

      # Force a single HM module to evaluate standalone against home-minimal.
      # Returns the config's home.homeDirectory so that referencing it forces
      # full evaluation. Used by the eval-hm-modules batch gate.
      forceHmModuleEval = module:
        let
          hmConfig = inputs.home-manager.lib.homeManagerConfiguration {
            inherit pkgs;
            modules = [
              self.modules.homeManager.home-minimal
              module
              {
                homeMinimal = {
                  username = "testuser";
                  homeDirectory = "/home/testuser";
                };
              }
            ];
            extraSpecialArgs = { inherit inputs; };
          };
        in
        hmConfig.config.home.homeDirectory;

      # Force a single NixOS layer module to evaluate standalone. `extraConfig`
      # carries the per-layer assertion setup each module needs. Returns the
      # config's system.stateVersion to force evaluation. Used by
      # eval-nixos-modules.
      forceNixosModuleEval = module: extraConfig:
        let
          nixosConfig = inputs.nixpkgs.lib.nixosSystem {
            inherit system;
            modules = [
              module
              extraConfig
              { system.stateVersion = "24.11"; }
            ];
          };
        in
        nixosConfig.config.system.stateVersion;
    in
    {
      checks = {
        # Run all tests with: nix flake check
        # Run a specific test: nix build .#checks.x86_64-linux.regression-test

        # Auto-park hook (programs.claude-code.autoPark): fixture transcripts and
        # fact files. One ask record shared with the watcher (a watcher-asked
        # close-out turn is not asked again at its own end), a stale close-out is
        # asked again, the watcher's fact files, auto-continue and its brakes.
        autopark-hook =
          let
            hook = pkgs.writeShellScript "autopark-hook-under-test"
              (''
                export PATH=${lib.makeBinPath [ pkgs.jq pkgs.coreutils pkgs.util-linux pkgs.gnused pkgs.gnugrep pkgs.gawk ]}:$PATH
                export CONTINUE_LIB=${../programs/claude-code/_hm/continue-lib.sh}
              '' + builtins.readFile ../programs/claude-code/_hm/autopark-hook.sh);
          in
          pkgs.runCommand "autopark-hook"
            {
              meta = { description = "Auto-park hook: shared ask record, stale close-out, fact files, auto-continue"; timeout = 60; };
              nativeBuildInputs = [ pkgs.bash pkgs.jq pkgs.coreutils pkgs.gnugrep ];
            } ''
            bash ${../programs/claude-code/_hm/autopark-hook-test.sh} ${hook}
            touch $out
          '';

        # Deliver-check hook (programs.claude-code.hooks.deliverCheck): fixture
        # transcripts. Doc detection (absolute, file://, bare/relative names),
        # ask-mode reason codes a/b/c over the turn / answered-question
        # window, deny-once dedupe, the deny log and stop mode.
        deliver-check =
          let
            hook = pkgs.writeShellScript "deliver-check-under-test"
              (''
                export PATH=${lib.makeBinPath [ pkgs.jq pkgs.coreutils pkgs.gnugrep pkgs.gnused ]}:$PATH
              '' + builtins.readFile ../programs/claude-code/_hm/deliver-check.sh);
          in
          pkgs.runCommand "deliver-check"
            {
              meta = { description = "Deliver-check hook: doc detection, ask reason codes, deny log, stop mode"; timeout = 60; };
              nativeBuildInputs = [ pkgs.bash pkgs.jq pkgs.coreutils pkgs.gnugrep pkgs.gnused ];
            } ''
            bash ${../programs/claude-code/_hm/deliver-check-test.sh} ${hook}
            touch $out
          '';

        # Auto-park watcher decision (autopark-decide.jq): a pure jq function
        # from one pane's facts to {state, step, why, stuck}, driven by a table:
        # every state, each HARD GATE clause false alone (never /clear), the
        # SAFE-TO-TYPE guard and the four stall classes seen live.
        autopark-decide =
          pkgs.runCommand "autopark-decide"
            {
              meta = { description = "Auto-park watcher decide table: states, HARD GATE, stall classes"; timeout = 60; };
              nativeBuildInputs = [ pkgs.bash pkgs.jq pkgs.coreutils pkgs.gnugrep ];
            } ''
            bash ${../programs/claude-code/_hm/autopark-decide-test.sh} ${../programs/claude-code/_hm/autopark-decide.jq}
            touch $out
          '';

        # Auto-park watcher (autopark-watcher.sh): the real gather -> decide ->
        # one-step loop against fact files, a fake tmux (keystrokes, markers),
        # a fake socket, a fake /proc and a fake clock: socket ask, guarded
        # /clear (re-checked right before typing, at most twice per sid), resume
        # ask (never once the owner typed into the cleared session), STUCK
        # marker, `claude-autopark status`, single instance.
        autopark-watcher =
          let
            watcher = pkgs.writeShellScript "autopark-watcher-under-test"
              (''
                export PATH=${lib.makeBinPath [ pkgs.jq pkgs.coreutils pkgs.util-linux pkgs.gnused pkgs.gnugrep pkgs.gawk pkgs.parallel ]}:$PATH
                export CONTINUE_LIB=${../programs/claude-code/_hm/continue-lib.sh}
                export AUTOPARK_DECIDE=${../programs/claude-code/_hm/autopark-decide.jq}
              '' + builtins.readFile ../programs/claude-code/_hm/autopark-watcher.sh);
          in
          pkgs.runCommand "autopark-watcher"
            {
              meta = { description = "Auto-park watcher: socket ask, guarded /clear, resume, STUCK, status (fakes)"; timeout = 120; };
              nativeBuildInputs = [ pkgs.bash pkgs.jq pkgs.coreutils pkgs.gnugrep pkgs.util-linux ];
            } ''
            bash ${../programs/claude-code/_hm/autopark-watcher-test.sh} ${watcher}
            touch $out
          '';

        # Session continuity file (.session-state/CONTINUE.md): the real
        # `claude-closeout continue ...` in a temp git repo - heading/cap/plan
        # validation, stamp, Decisions merge and trim, check exit codes, render.
        continue-cli =
          let
            cli = pkgs.writeShellScript "claude-closeout-under-test"
              (''
                export PATH=${lib.makeBinPath [ pkgs.bash pkgs.jq pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.gnused pkgs.git pkgs.util-linux ]}:$PATH
                export CONTINUE_LIB=${../programs/claude-code/_hm/continue-lib.sh}
              '' + builtins.readFile ../programs/claude-code/_hm/closeout.sh);
          in
          pkgs.runCommand "continue-cli"
            {
              meta = { description = "claude-closeout continue: CONTINUE.md writer, checker and renderer"; timeout = 60; };
              nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.gnugrep pkgs.gnused pkgs.git ];
            } ''
            bash ${../programs/claude-code/_hm/continue-cli-test.sh} ${cli}
            touch $out
          '';

        # Decision capture (programs.claude-code.hooks.decisionCapture): the real
        # decision-hook.sh fed PostToolUse(AskUserQuestion) JSON and a Stop-time
        # fixture transcript - entries, dedupe, sweep, by=hook stamp, budget trim.
        decision-capture =
          let
            hook = pkgs.writeShellScript "decision-hook-under-test"
              (''
                export PATH=${lib.makeBinPath [ pkgs.bash pkgs.jq pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.gnused pkgs.git pkgs.util-linux ]}:$PATH
                export CONTINUE_LIB=${../programs/claude-code/_hm/continue-lib.sh}
              '' + builtins.readFile ../programs/claude-code/_hm/decision-hook.sh);
          in
          pkgs.runCommand "decision-capture"
            {
              meta = { description = "Decision hook: AskUserQuestion answers captured into CONTINUE.md"; timeout = 60; };
              nativeBuildInputs = [ pkgs.bash pkgs.jq pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.gnused pkgs.git ];
            } ''
            bash ${../programs/claude-code/_hm/decision-capture-test.sh} ${hook}
            touch $out
          '';

        # SessionStart continuation hook (resume-hook.sh): CONTINUE.md rendered
        # per source with age / commits since / branch change / stale flag,
        # inbox first, crossover shim S-A, bounded output.
        continue-inject =
          let
            hook = pkgs.writeShellScript "resume-hook-under-test"
              (''
                export PATH=${lib.makeBinPath [ pkgs.bash pkgs.jq pkgs.fd pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.git pkgs.findutils ]}:$PATH
                export INBOX_LIB=${../programs/claude-code/_hm/inbox-lib.sh}
                export CONTINUE_LIB=${../programs/claude-code/_hm/continue-lib.sh}
              '' + builtins.readFile ../programs/claude-code/_hm/resume-hook.sh);
          in
          pkgs.runCommand "continue-inject"
            {
              meta = { description = "SessionStart hook: CONTINUE.md injection per source"; timeout = 60; };
              nativeBuildInputs = [ pkgs.bash pkgs.jq pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.gnused pkgs.git ];
            } ''
            bash ${../programs/claude-code/_hm/continue-inject-test.sh} ${hook} ${../programs/claude-code/_hm/continue-lib.sh}
            touch $out
          '';

        # === DOC MODULE-COUNT SSOT GUARD (Plan 069 T1) ===
        # The exported-module counts are asserted in several prose docs. Those
        # numbers drift silently when a module is added/removed and a doc isn't
        # updated. This check derives the AUTHORITATIVE counts from the actual
        # exported attrsets at eval time (nixosCount/hmCount/darwinCount/
        # totalCount in the outer `let`) and fails the build if any doc states a
        # DIFFERENT number.
        #
        # Precision: it matches each assertion IN CONTEXT (the category word or
        # the canonical "N reusable/exported modules (A NixOS, B Home Manager,
        # C Darwin)" phrasing), extracts the number actually written, and
        # compares it to the eval-derived truth. It does NOT match bare numbers,
        # so README's "23 Home Manager feature modules" (a programs/-directory
        # count) and "flake-parts/ (16 modules)" are never mistaken for the
        # 32-HM / totals assertions. A doc that states no totals is fine — the
        # check only fails on a PRESENT-but-WRONG number.
        doc-module-counts = pkgs.runCommand "doc-module-counts"
          {
            meta = {
              description = "Guard: doc-asserted exported-module counts match the real attrsets (SSOT)";
              maintainers = [ ];
              timeout = 30;
            };
            nativeBuildInputs = [ pkgs.gnugrep pkgs.gnused ];
            src = self;
            # Eval-derived SSOT counts (NOT hardcoded literals).
            nixosCount = toString nixosCount;
            hmCount = toString hmCount;
            darwinCount = toString darwinCount;
            totalCount = toString totalCount;
          } ''
          cd "$src"
          rc=0

          # Fail helper: name the offending file, the expected vs found number,
          # and the line that carries the wrong assertion.
          mismatch() { # file expected found context
            echo "FAIL: $1 asserts $4"
            echo "      expected $2, found $3 (counts come from the exported module attrsets)"
            rc=1
          }

          # extract_num <file> <sed-regex-with-one-capture-group>
          # Prints the captured number for every matching line (one per line).
          extract_num() { sed -n -E "s/$2/\1/p" "$1"; }

          check_assert() { # file label expected sed-regex
            local file="$1" label="$2" expected="$3" re="$4" found
            # Only assert on lines that actually match the phrasing skeleton.
            while IFS= read -r found; do
              [ -z "$found" ] && continue
              if [ "$found" != "$expected" ]; then
                mismatch "$file" "$expected" "$found" "$label (got $found)"
              fi
            done < <(extract_num "$file" "$re")
          }

          # --- README.md: canonical combined assertion (line ~7) ---
          # "**57 reusable modules** (16 NixOS, 32 Home Manager, 9 Darwin)"
          check_assert README.md "total in 'N reusable modules'" "$totalCount" \
            '.*\*\*([0-9]+) reusable modules\*\*.*'
          check_assert README.md "NixOS count in reusable-modules parenthetical" "$nixosCount" \
            '.*reusable modules\*\* \(([0-9]+) NixOS,.*'
          check_assert README.md "Home Manager count in reusable-modules parenthetical" "$hmCount" \
            '.*reusable modules\*\* \([0-9]+ NixOS, ([0-9]+) Home Manager,.*'
          check_assert README.md "Darwin count in reusable-modules parenthetical" "$darwinCount" \
            '.*reusable modules\*\* \([0-9]+ NixOS, [0-9]+ Home Manager, ([0-9]+) Darwin\).*'

          # --- docs/DISTRIBUTION.md: "57 exported modules (16 NixOS, 32 Home Manager, 9 Darwin)" ---
          check_assert docs/DISTRIBUTION.md "total in 'N exported modules'" "$totalCount" \
            '.*[^0-9]([0-9]+) exported modules \([0-9]+ NixOS,.*'
          check_assert docs/DISTRIBUTION.md "NixOS count in exported-modules parenthetical" "$nixosCount" \
            '.*exported modules \(([0-9]+) NixOS,.*'
          check_assert docs/DISTRIBUTION.md "Home Manager count in exported-modules parenthetical" "$hmCount" \
            '.*exported modules \([0-9]+ NixOS, ([0-9]+) Home Manager,.*'
          check_assert docs/DISTRIBUTION.md "Darwin count in exported-modules parenthetical" "$darwinCount" \
            '.*exported modules \([0-9]+ NixOS, [0-9]+ Home Manager, ([0-9]+) Darwin\).*'

          # --- docs/ARCHITECTURE.md: combined "(A NixOS + B HM + C Darwin)" lines + category headers ---
          # Combined parenthetical uses '+' and 'HM' (two lines: ~16 and ~135).
          check_assert docs/ARCHITECTURE.md "total in '(A NixOS + B HM + C Darwin)'" "$totalCount" \
            '.*[^0-9]([0-9]+) (exported|total).*\([0-9]+ NixOS \+ [0-9]+ HM \+ [0-9]+ Darwin\).*'
          check_assert docs/ARCHITECTURE.md "NixOS count in '+ HM +' parenthetical" "$nixosCount" \
            '.*\(([0-9]+) NixOS \+ [0-9]+ HM \+ [0-9]+ Darwin\).*'
          check_assert docs/ARCHITECTURE.md "HM count in '+ HM +' parenthetical" "$hmCount" \
            '.*\([0-9]+ NixOS \+ ([0-9]+) HM \+ [0-9]+ Darwin\).*'
          check_assert docs/ARCHITECTURE.md "Darwin count in '+ HM +' parenthetical" "$darwinCount" \
            '.*\([0-9]+ NixOS \+ [0-9]+ HM \+ ([0-9]+) Darwin\).*'
          # Category comment headers: "# NixOS modules (16)" etc.
          check_assert docs/ARCHITECTURE.md "'# NixOS modules (N)' header" "$nixosCount" \
            '.*# NixOS modules \(([0-9]+)\).*'
          check_assert docs/ARCHITECTURE.md "'# Home Manager modules (N)' header" "$hmCount" \
            '.*# Home Manager modules \(([0-9]+)\).*'
          check_assert docs/ARCHITECTURE.md "'# Darwin modules (N)' header" "$darwinCount" \
            '.*# Darwin modules \(([0-9]+)\).*'
          # Inline code comments: "# 16 shared NixOS modules", "# 9 shared Darwin modules"
          check_assert docs/ARCHITECTURE.md "'# N shared NixOS modules' comment" "$nixosCount" \
            '.*# ([0-9]+) shared NixOS modules.*'
          check_assert docs/ARCHITECTURE.md "'# N shared Darwin modules' comment" "$darwinCount" \
            '.*# ([0-9]+) shared Darwin modules.*'
          # "### Exported Modules (57 total)"
          check_assert docs/ARCHITECTURE.md "'Exported Modules (N total)' header" "$totalCount" \
            '.*Exported Modules \(([0-9]+) total\).*'

          # --- docs/SHARED-MODULES.md: category section headers "## NixOS Modules (16)" etc. ---
          check_assert docs/SHARED-MODULES.md "'## NixOS Modules (N)' header" "$nixosCount" \
            '.*## NixOS Modules \(([0-9]+)\).*'
          check_assert docs/SHARED-MODULES.md "'## Home Manager Modules (N)' header" "$hmCount" \
            '.*## Home Manager Modules \(([0-9]+)\).*'
          check_assert docs/SHARED-MODULES.md "'## Darwin Modules (N)' header" "$darwinCount" \
            '.*## Darwin Modules \(([0-9]+)\).*'

          if [ "$rc" -ne 0 ]; then
            echo ""
            echo "A doc states a module count that disagrees with the exported attrsets."
            echo "Authoritative counts (from self.{nixos,homeManager,darwin}Modules):"
            echo "  NixOS=$nixosCount  Home Manager=$hmCount  Darwin=$darwinCount  total=$totalCount"
            echo "Fix the doc(s) above (or, if a module was intentionally added/removed,"
            echo "update every doc that states the totals)."
            exit 1
          fi
          echo "All doc-asserted module counts match the exported attrsets:"
          echo "  NixOS=$nixosCount  Home Manager=$hmCount  Darwin=$darwinCount  total=$totalCount"
          touch $out
        '';

        # === MODULE INTEGRATION TESTS ===
        # Rewritten (Plan 054 P5a): asserts systemDefault.userGroups (contains
        # wheel) in addition to userName, instead of only echoing a constant.
        module-base-integration = mkModuleTest {
          name = "module-base-integration";
          description = "Testing system default module integration";
          hostName = "thinky-nixos";
          attributes = {
            inherit (self.nixosConfigurations.thinky-nixos.config.systemDefault) userName;
            userGroups = builtins.concatStringsSep " " self.nixosConfigurations.thinky-nixos.config.systemDefault.userGroups;
          };
          checks = ''
            [[ "$userName" == "${username}" ]] || (echo "❌ Username not ${username}" && exit 1)
            echo "$userGroups" | grep -qw "wheel" || (echo "❌ userGroups missing wheel (got: $userGroups)" && exit 1)
            echo "User name: $userName"
            echo "User groups: $userGroups"
          '';
        };

        # === BINFMT CROSS-ARCHITECTURE INTEGRATION TEST ===
        module-binfmt-integration = mkModuleTest {
          name = "module-binfmt-integration";
          description = "Testing binfmt cross-architecture build support";
          hostName = "thinky-nixos";
          attributes = {
            binfmtEnabled = if self.nixosConfigurations.thinky-nixos.config.wsl-settings.binfmt.enable then "1" else "0";
            emulatedSystems = builtins.concatStringsSep " " self.nixosConfigurations.thinky-nixos.config.boot.binfmt.emulatedSystems;
            preferStatic = if self.nixosConfigurations.thinky-nixos.config.boot.binfmt.preferStaticEmulators then "1" else "0";
            hasAarch64Reg = if (builtins.hasAttr "aarch64-linux" self.nixosConfigurations.thinky-nixos.config.boot.binfmt.registrations) then "1" else "0";
            matchCreds = if self.nixosConfigurations.thinky-nixos.config.boot.binfmt.registrations.aarch64-linux.matchCredentials then "1" else "0";
            extraPlatforms = builtins.concatStringsSep " " self.nixosConfigurations.thinky-nixos.config.nix.settings.extra-platforms;
          };
          checks = ''
            [[ "$binfmtEnabled" == "1" ]] || (echo "FAIL: binfmt not enabled" && exit 1)
            echo "binfmt enabled: $binfmtEnabled"

            echo "$emulatedSystems" | grep -q "aarch64-linux" || (echo "FAIL: aarch64-linux not in emulatedSystems" && exit 1)
            echo "emulated systems: $emulatedSystems"

            [[ "$preferStatic" == "1" ]] || (echo "FAIL: preferStaticEmulators not true" && exit 1)
            echo "prefer static emulators: $preferStatic"

            [[ "$hasAarch64Reg" == "1" ]] || (echo "FAIL: aarch64-linux registration missing" && exit 1)
            echo "aarch64-linux registration exists: $hasAarch64Reg"

            [[ "$matchCreds" == "1" ]] || (echo "FAIL: matchCredentials (C flag) not set" && exit 1)
            echo "matchCredentials (C flag): $matchCreds"

            echo "$extraPlatforms" | grep -q "aarch64-linux" || (echo "FAIL: aarch64-linux not in extra-platforms" && exit 1)
            echo "nix extra-platforms: $extraPlatforms"
          '';
        };

        # === WSL SETTINGS EVAL (merged SSH-2223 triple, Plan 054 P5a T0.5) ===
        # Folds ssh-service-configured + cross-module-wsl-base +
        # module-wsl-settings-integration into one eval keeping the invariants
        # worth having: openssh port == wsl sshPort, base userName == wsl
        # defaultUser (plus the ssh-enabled / port-2223 / wsl-enabled guards).
        eval-wsl-settings-ssh-port = pkgs.runCommand "eval-wsl-settings-ssh-port"
          {
            meta = {
              description = "Eval: WSL settings SSH/user invariants (openssh port == wsl sshPort; base userName == wsl defaultUser)";
              maintainers = [ ];
              timeout = 30;
            };
            enable = if self.nixosConfigurations.thinky-nixos.config.wsl.enable then "1" else "0";
            sshEnable = if self.nixosConfigurations.thinky-nixos.config.services.openssh.enable then "1" else "0";
            hostname = self.nixosConfigurations.thinky-nixos.config.wsl-settings.hostname;
            inherit (self.nixosConfigurations.thinky-nixos.config.systemDefault) userName;
            wslUser = self.nixosConfigurations.thinky-nixos.config.wsl.defaultUser;
            sshPort = toString self.nixosConfigurations.thinky-nixos.config.wsl-settings.sshPort;
            opensshPort = toString (builtins.head self.nixosConfigurations.thinky-nixos.config.services.openssh.ports);
          } ''
          echo "Evaluating WSL settings SSH/user invariants..."
          [[ "$enable" == "1" ]] || (echo "❌ WSL not enabled" && exit 1)
          [[ "$sshEnable" == "1" ]] || (echo "❌ SSH not enabled" && exit 1)
          [[ "$hostname" == "thinky-nixos" ]] || (echo "❌ hostname mismatch (got $hostname)" && exit 1)
          [[ "$sshPort" == "2223" ]] || (echo "❌ wsl-settings.sshPort != 2223 (got $sshPort)" && exit 1)
          [[ "$sshPort" == "$opensshPort" ]] || (echo "❌ openssh port ($opensshPort) != wsl sshPort ($sshPort)" && exit 1)
          [[ "$userName" == "$wslUser" ]] || (echo "❌ base userName ($userName) != wsl defaultUser ($wslUser)" && exit 1)
          echo "✅ WSL settings invariants hold: hostname=$hostname sshPort=$sshPort user=$userName"
          touch $out
        '';

        # === USER CONFIGURATION TESTS ===
        user-configured = pkgs.runCommand "user-configured"
          {
            meta = {
              description = "Verify primary user is properly configured";
              maintainers = [ ];
              timeout = 30;
            };
            # Force evaluation by referencing configuration attributes
            isNormalUser = if self.nixosConfigurations.thinky-nixos.config.users.users.${username}.isNormalUser then "1" else "0";
            extraGroups = builtins.concatStringsSep " " self.nixosConfigurations.thinky-nixos.config.users.users.${username}.extraGroups;
          } ''
          echo "Testing user ${username} configuration..."
          # If we got here, the configuration evaluated successfully
          [[ "$isNormalUser" == "1" ]] || (echo "❌ User not normal user" && exit 1)
          echo "$extraGroups" | grep -q "wheel" || (echo "❌ User not in wheel group" && exit 1)
          echo "User is normal user: $isNormalUser"
          echo "User groups: $extraGroups"
          echo "✅ User ${username} configuration passed"
          touch $out
        '';

        # === TOOL-AWARE SKILL INJECTION TESTS ===
        # Verify that program modules inject Claude Code skills when both
        # the program and claude-code are enabled (Plan 038)
        skill-injection-awscli =
          let
            hmConfig = (inputs.home-manager.lib.homeManagerConfiguration {
              inherit pkgs;
              modules = [
                self.modules.homeManager.home-minimal
                self.modules.homeManager.claude-code
                self.modules.homeManager.awscli
                {
                  homeMinimal = { username = "testuser"; homeDirectory = "/home/testuser"; };
                  programs.claude-code.enable = true;
                  programs.claude-code.accounts.max.enable = true;
                  awscli.enable = true;
                }
              ];
              extraSpecialArgs = { inherit inputs; };
            }).config;
            hasSkill = builtins.hasAttr "aws-cli" hmConfig.programs.claude-code.skills.custom;
            skillDesc = if hasSkill then hmConfig.programs.claude-code.skills.custom.aws-cli.description else "";
          in
          pkgs.runCommand "skill-injection-awscli"
            {
              meta = { description = "Verify awscli injects Claude Code skill"; timeout = 30; };
              inherit hasSkill skillDesc;
            } ''
            [[ "$hasSkill" == "1" ]] || (echo "FAIL: aws-cli skill not injected" && exit 1)
            [[ -n "$skillDesc" ]] || (echo "FAIL: aws-cli skill has empty description" && exit 1)
            echo "aws-cli skill injected with description: $skillDesc"
            touch $out
          '';

        skill-injection-glab =
          let
            hmConfig = (inputs.home-manager.lib.homeManagerConfiguration {
              inherit pkgs;
              modules = [
                self.modules.homeManager.home-minimal
                self.modules.homeManager.claude-code
                self.modules.homeManager.gitlab-auth
                self.modules.homeManager.secrets-management
                {
                  homeMinimal = { username = "testuser"; homeDirectory = "/home/testuser"; };
                  programs.claude-code.enable = true;
                  programs.claude-code.accounts.max.enable = true;
                  secretsManagement.enable = true;
                  gitAuth.gitlab.enable = true;
                }
              ];
              extraSpecialArgs = { inherit inputs; };
            }).config;
            hasSkill = builtins.hasAttr "glab-cli" hmConfig.programs.claude-code.skills.custom;
          in
          pkgs.runCommand "skill-injection-glab"
            {
              meta = { description = "Verify gitlab-auth injects Claude Code skill"; timeout = 30; };
              hasSkill = if hasSkill then "1" else "0";
            } ''
            [[ "$hasSkill" == "1" ]] || (echo "FAIL: glab-cli skill not injected" && exit 1)
            echo "glab-cli skill injected"
            touch $out
          '';

        skill-injection-pulumi =
          let
            hmConfig = (inputs.home-manager.lib.homeManagerConfiguration {
              inherit pkgs;
              modules = [
                self.modules.homeManager.home-minimal
                self.modules.homeManager.claude-code
                self.modules.homeManager.pulumi
                {
                  homeMinimal = { username = "testuser"; homeDirectory = "/home/testuser"; };
                  programs.claude-code.enable = true;
                  programs.claude-code.accounts.max.enable = true;
                  pulumi.enable = true;
                }
              ];
              extraSpecialArgs = { inherit inputs; };
            }).config;
            hasSkill = builtins.hasAttr "pulumi" hmConfig.programs.claude-code.skills.custom;
          in
          pkgs.runCommand "skill-injection-pulumi"
            {
              meta = { description = "Verify pulumi injects Claude Code skill"; timeout = 30; };
              hasSkill = if hasSkill then "1" else "0";
            } ''
            [[ "$hasSkill" == "1" ]] || (echo "FAIL: pulumi skill not injected" && exit 1)
            echo "pulumi skill injected"
            touch $out
          '';

        # Negative test: skills NOT injected when claude-code is disabled
        skill-injection-negative =
          let
            hmConfig = (inputs.home-manager.lib.homeManagerConfiguration {
              inherit pkgs;
              modules = [
                self.modules.homeManager.home-minimal
                self.modules.homeManager.claude-code
                self.modules.homeManager.awscli
                {
                  homeMinimal = { username = "testuser"; homeDirectory = "/home/testuser"; };
                  # claude-code NOT enabled, awscli IS enabled
                  awscli.enable = true;
                }
              ];
              extraSpecialArgs = { inherit inputs; };
            }).config;
            skillCount = builtins.length (builtins.attrNames hmConfig.programs.claude-code.skills.custom);
          in
          pkgs.runCommand "skill-injection-negative"
            {
              meta = { description = "Verify skills NOT injected when claude-code disabled"; timeout = 30; };
              skillCount = toString skillCount;
            } ''
            [[ "$skillCount" == "0" ]] || (echo "FAIL: $skillCount skills injected when claude-code disabled" && exit 1)
            echo "No skills injected when claude-code disabled (correct)"
            touch $out
          '';

        # === ACCOUNT-AGNOSTIC MEMORY SHARING (Plan 064) ===
        # Behavioural test for _cc_share_memory_for_key in
        # modules/programs/claude-code/_hm/memory-share.sh (the SAME file the
        # account wrapper sources — single source of truth). Exercises the four
        # cases that make the consolidation data-loss-proof: exactly-1 / zero /
        # multi-non-empty (STOP, no merge) / idempotent re-run.
        claude-code-memory-share = pkgs.runCommand "claude-code-memory-share"
          {
            meta = {
              description = "Account-agnostic memory consolidation logic (plan 064)";
              maintainers = [ ];
              timeout = 60;
            };
            src = ../programs/claude-code/_hm/memory-share.sh;
          } ''
          # shellcheck source=/dev/null
          source "$src"
          key="-test-repo"
          fail() { echo "FAIL: $1"; exit 1; }

          # (a) exactly 1 non-empty account store -> moved to shared, all symlinked
          a=$(mktemp -d)
          mkdir -p "$a/.claude-max/projects/$key/memory"
          mkdir -p "$a/.claude-pro/projects/$key/memory"
          echo "hello" > "$a/.claude-max/projects/$key/memory/MEMORY.md"
          _cc_share_memory_for_key "$a" "$key"
          [ -f "$a/shared-memory/$key/MEMORY.md" ] || fail "a: content not moved to shared store"
          [ -L "$a/.claude-max/projects/$key/memory" ] || fail "a: max not a symlink"
          [ -L "$a/.claude-pro/projects/$key/memory" ] || fail "a: pro not a symlink"
          [ "$(readlink -f "$a/.claude-max/projects/$key/memory")" = "$(readlink -f "$a/shared-memory/$key")" ] \
            || fail "a: max symlink target mismatch"
          [ "$(readlink -f "$a/.claude-pro/projects/$key/memory")" = "$(readlink -f "$a/shared-memory/$key")" ] \
            || fail "a: pro symlink target mismatch"
          [ "$(cat "$a/.claude-pro/projects/$key/memory/MEMORY.md")" = "hello" ] \
            || fail "a: pro cannot read shared content through symlink"
          echo "ok: (a) single non-empty consolidated + all accounts symlinked"

          # (b) zero non-empty -> empty shared store created, all symlinked
          b=$(mktemp -d)
          mkdir -p "$b/.claude-max/projects/$key/memory"
          mkdir -p "$b/.claude-pro/projects/$key/memory"
          _cc_share_memory_for_key "$b" "$key"
          [ -d "$b/shared-memory/$key" ] || fail "b: empty shared store not created"
          [ -L "$b/.claude-max/projects/$key/memory" ] || fail "b: max not a symlink"
          [ -L "$b/.claude-pro/projects/$key/memory" ] || fail "b: pro not a symlink"
          echo "ok: (b) zero non-empty seeds empty shared store + symlinks"

          # (c) >1 non-empty -> STOP: no move, no symlink flip, warning on stderr
          c=$(mktemp -d)
          mkdir -p "$c/.claude-max/projects/$key/memory"
          mkdir -p "$c/.claude-pro/projects/$key/memory"
          echo "maxdata" > "$c/.claude-max/projects/$key/memory/MEMORY.md"
          echo "prodata" > "$c/.claude-pro/projects/$key/memory/MEMORY.md"
          warn=$(_cc_share_memory_for_key "$c" "$key" 2>&1 >/dev/null)
          { [ -d "$c/.claude-max/projects/$key/memory" ] && [ ! -L "$c/.claude-max/projects/$key/memory" ]; } \
            || fail "c: max real dir was altered"
          { [ -d "$c/.claude-pro/projects/$key/memory" ] && [ ! -L "$c/.claude-pro/projects/$key/memory" ]; } \
            || fail "c: pro real dir was altered"
          [ ! -e "$c/shared-memory/$key" ] || fail "c: shared store created despite conflict"
          printf '%s' "$warn" | grep -q "NOT merging" || fail "c: no conflict warning emitted"
          echo "ok: (c) multi non-empty stops, preserves both, warns (no merge)"

          # (d) idempotent re-run on (a) -> no change, content intact
          before=$(readlink -f "$a/.claude-max/projects/$key/memory")
          _cc_share_memory_for_key "$a" "$key"
          after=$(readlink -f "$a/.claude-max/projects/$key/memory")
          [ "$before" = "$after" ] || fail "d: symlink target changed on rerun"
          [ "$(cat "$a/shared-memory/$key/MEMORY.md")" = "hello" ] || fail "d: content lost/corrupted on rerun"
          echo "ok: (d) re-run is idempotent"

          echo "✅ all claude-code memory-share cases passed"
          touch $out
        '';

        # === OPEN SENT FILES LOCALLY (open-local.sh) ===
        # The PostToolUse(SendUserFile) hook that opens each sent viewable file
        # on this machine. A stub opener (CLAUDE_OPEN_LOCAL_CMD) records calls.
        claude-code-open-local = pkgs.runCommand "claude-code-open-local"
          {
            meta = {
              description = "PostToolUse SendUserFile hook opens sent files locally";
              maintainers = [ ];
              timeout = 60;
            };
            src = ../programs/claude-code/_hm/open-local.sh;
            nativeBuildInputs = [ pkgs.jq pkgs.coreutils ];
          } ''
          fail() { echo "FAIL: $1"; exit 1; }
          t=$(mktemp -d)
          mkdir -p "$t/proj"
          printf '# doc\n' > "$t/proj/doc.md"
          printf 'x\n' > "$t/proj/mod.nix"
          log="$t/calls.log"
          cat > "$t/stub" <<EOF
          #!${pkgs.runtimeShell}
          printf '%s\n' "\$1" >> "$log"
          printf '%s\n' "\''${EDGE_FOCUS_QUIET:-unset}" > "$t/quiet"
          echo "FOCUSED tab=[\$(basename "\$1")]"
          EOF
          chmod +x "$t/stub"
          hook() { # $1 = files JSON array, $2 = display
            jq -nc --argjson f "$1" --arg d "$2" --arg cwd "$t/proj" \
              '{hook_event_name:"PostToolUse", tool_name:"SendUserFile", cwd:$cwd,
                tool_input:{files:$f, status:"normal", display:$d}}' \
              | bash "$src" hook
          }
          export CLAUDE_OPEN_LOCAL_CMD="$t/stub"
          unset CLAUDE_BURNDOWN CLAUDE_OPEN_LOCAL

          # (a) viewable file -> opened, result reported to the session
          res=$(hook "[\"$t/proj/doc.md\"]" render)
          [ "$(cat "$log")" = "$t/proj/doc.md" ] || fail "a: stub not called with the doc"
          printf '%s' "$res" | jq -e '.hookSpecificOutput.additionalContext | test("FOCUSED tab=\\[doc.md\\]")' >/dev/null \
            || fail "a: result not in additionalContext: $res"
          [ "$(cat "$t/quiet")" = "1" ] || fail "a: opener not run with EDGE_FOCUS_QUIET=1 (got $(cat "$t/quiet"))"
          echo "ok: (a) viewable doc opened quietly (EDGE_FOCUS_QUIET=1) and reported"

          # (b) relative path resolved against the hook cwd
          : > "$log"; hook '["doc.md"]' "" >/dev/null
          [ "$(cat "$log")" = "$t/proj/doc.md" ] || fail "b: relative path not resolved"
          echo "ok: (b) relative path resolved"

          # (c) display=attach, non-viewable type, missing file -> nothing
          : > "$log"
          res=$(hook "[\"$t/proj/doc.md\"]" attach); [ -z "$res" ] || fail "c: attach produced output"
          res=$(hook "[\"$t/proj/mod.nix\"]" render); [ -z "$res" ] || fail "c: .nix produced output"
          res=$(hook "[\"$t/proj/gone.md\"]" render); [ -z "$res" ] || fail "c: missing file produced output"
          [ ! -s "$log" ] || fail "c: stub called: $(cat "$log")"
          echo "ok: (c) attach / non-viewable / missing skipped"

          # (d) disabled and burndown -> nothing
          res=$(CLAUDE_OPEN_LOCAL=0 hook "[\"$t/proj/doc.md\"]" render); [ -z "$res" ] || fail "d: disabled ran"
          res=$(CLAUDE_BURNDOWN=1 hook "[\"$t/proj/doc.md\"]" render); [ -z "$res" ] || fail "d: burndown ran"
          [ ! -s "$log" ] || fail "d: stub called"
          echo "ok: (d) CLAUDE_OPEN_LOCAL=0 and CLAUDE_BURNDOWN=1 skip"

          # (e) slow opener (cold open) -> hook returns after the wait and says
          #     the open continues in the background, not a failure
          cat > "$t/slow" <<EOF
          #!${pkgs.runtimeShell}
          sleep 20
          EOF
          chmod +x "$t/slow"
          s=$(date +%s)
          res=$(CLAUDE_OPEN_LOCAL_CMD="$t/slow" CLAUDE_OPEN_LOCAL_WAIT=1 hook "[\"$t/proj/doc.md\"]" render)
          [ $(( $(date +%s) - s )) -lt 8 ] || fail "e: hook blocked on a slow opener"
          printf '%s' "$res" | jq -e '.hookSpecificOutput.additionalContext | test("opening in background") and test("no action needed")' >/dev/null \
            || fail "e: no background-open note: $res"
          printf '%s' "$res" | grep -qE 'FAILED|still opening' && fail "e: cold open reads like a failure: $res"
          echo "ok: (e) slow opener does not block the hook and is reported as a normal background open"

          # (f) detect: WSL + edge-focus on PATH -> edge-focus
          mkdir -p "$t/bin"; cp "$t/stub" "$t/bin/edge-focus"
          got=$(env -u CLAUDE_OPEN_LOCAL_CMD WSL_DISTRO=test PATH="$t/bin:$PATH" bash "$src" detect)
          [ "$got" = "$t/bin/edge-focus" ] || fail "f: WSL opener is '$got'"
          echo "ok: (f) WSL picks edge-focus"

          echo "✅ all claude-code open-local cases passed"
          touch $out
        '';

        # === PACKAGE BUILD TESTS (T0.6) ===
        # Referencing packages in checks forces nix flake check to build them.
        # These verify that all custom packages build successfully.
        build-marker-pdf = self'.packages.marker-pdf;
        build-markitdown = self'.packages.markitdown;
        build-tomd = self'.packages.tomd;
        build-nixvim-anywhere = self'.packages.nixvim-anywhere;
        build-docling = self'.packages.docling;
        build-termux-claude-scripts = self'.packages.termux-claude-scripts;

        # === TOPLEVEL / TARBALL / IMAGE EVAL FORCERS (Plan 054 P5a T0.4) ===
        # Renamed from build-*-dryrun: they force a *deeper* eval (toplevel /
        # tarballBuilder / images attrset) than regression-test's stateVersion,
        # so they stay as per-host deep-eval gates. They never build — the old
        # build-* prefix was misleading.
        eval-thinky-nixos-toplevel = pkgs.runCommand "eval-thinky-nixos-toplevel"
          {
            meta = {
              description = "Force eval of thinky-nixos system.build.toplevel";
              maintainers = [ ];
              timeout = 30;
            };
            # Force full evaluation of the NixOS toplevel derivation (without building it)
            inherit (self.nixosConfigurations.thinky-nixos.config.system.build) toplevel;
          } ''
          echo "Testing thinky-nixos build evaluation..."
          echo "Toplevel derivation: $toplevel"
          echo "thinky-nixos build evaluation passed"
          touch $out
        '';

        eval-nixos-wsl-minimal-toplevel = pkgs.runCommand "eval-nixos-wsl-minimal-toplevel"
          {
            meta = {
              description = "Force eval of nixos-wsl-minimal system.build.toplevel";
              maintainers = [ ];
              timeout = 30;
            };
            # Force full evaluation of the NixOS toplevel derivation (without building it)
            inherit (self.nixosConfigurations.nixos-wsl-minimal.config.system.build) toplevel;
          } ''
          echo "Testing nixos-wsl-minimal build evaluation..."
          echo "Toplevel derivation: $toplevel"
          echo "nixos-wsl-minimal build evaluation passed"
          touch $out
        '';

        eval-nixos-dev-team-toplevel = pkgs.runCommand "eval-nixos-dev-team-toplevel"
          {
            meta = {
              description = "Force eval of nixos-dev-team system.build.toplevel";
              maintainers = [ ];
              timeout = 30;
            };
            inherit (self.nixosConfigurations.nixos-dev-team.config.system.build) toplevel;
          } ''
          echo "Testing nixos-dev-team build evaluation..."
          echo "Toplevel derivation: $toplevel"
          echo "nixos-dev-team build evaluation passed"
          touch $out
        '';

        eval-nixos-wsl-dev-team-tarball = pkgs.runCommand "eval-nixos-wsl-dev-team-tarball"
          {
            meta = {
              description = "Force eval of nixos-wsl-dev-team tarball builder";
              maintainers = [ ];
              timeout = 30;
            };
            inherit (self.nixosConfigurations.nixos-wsl-dev-team.config.system.build) tarballBuilder;
          } ''
          echo "Testing nixos-wsl-dev-team tarball builder evaluation..."
          echo "Tarball builder derivation: $tarballBuilder"
          echo "nixos-wsl-dev-team tarball builder evaluation passed"
          touch $out
        '';

        eval-thinky-nixos-tarball = pkgs.runCommand "eval-thinky-nixos-tarball"
          {
            meta = {
              description = "Force eval of thinky-nixos tarball builder";
              maintainers = [ ];
              timeout = 30;
            };
            inherit (self.nixosConfigurations.thinky-nixos.config.system.build) tarballBuilder;
          } ''
          echo "Testing thinky-nixos tarball builder evaluation..."
          echo "Tarball builder derivation: $tarballBuilder"
          echo "thinky-nixos tarball builder evaluation passed"
          touch $out
        '';

        # Regression guard: the setup-username bootstrap script must target the
        # user the image actually ships (wsl-settings.defaultUser). A hardcoded
        # "dev" previously made setup-username abort on every distributed image,
        # which ships "user". The script now derives its "from" user from the
        # same option; this check fails if that wiring ever regresses.
        wsl-dev-team-setup-username-user =
          let
            devTeamCfg = self.nixosConfigurations.nixos-wsl-dev-team.config;
            shippedUser = devTeamCfg.wsl-settings.defaultUser;
            setupUsername = lib.findFirst
              (p: (p.name or "") == "setup-username")
              null
              devTeamCfg.environment.systemPackages;
          in
          assert setupUsername != null;
          pkgs.runCommand "wsl-dev-team-setup-username-user"
            {
              meta = {
                description = "setup-username targets the shipped WSL default user";
                maintainers = [ ];
                timeout = 30;
              };
              inherit shippedUser;
              script = "${setupUsername}/bin/setup-username";
            } ''
            echo "Shipped default user: $shippedUser"
            grep -qF "BOOTSTRAP_USER=\"$shippedUser\"" "$script" \
              || (echo "❌ setup-username BOOTSTRAP_USER does not match wsl-settings.defaultUser ($shippedUser)" && exit 1)
            echo "✅ setup-username bootstraps from '$shippedUser'"
            touch $out
          '';

        # === IMAGE OUTPUTS EVALUATION TESTS ===
        # Verifies image.modules framework produces expected image attributes.
        # Forces eval of the images attrset without building. For a full VMA
        # build, use e.g.:
        #   nix build '.#nixosConfigurations.nixos-dev-team.config.system.build.images.proxmox'
        eval-images-dev-team = pkgs.runCommand "eval-images-dev-team"
          {
            meta = {
              description = "Force eval of nixos-dev-team image.modules (Proxmox VMA wiring)";
              maintainers = [ ];
              timeout = 30;
            };
            imageNames = builtins.concatStringsSep " " (builtins.attrNames self.nixosConfigurations.nixos-dev-team.config.system.build.images);
            hasProxmox = if (builtins.hasAttr "proxmox" self.nixosConfigurations.nixos-dev-team.config.system.build.images) then "1" else "0";
          } ''
          echo "Testing nixos-dev-team image outputs evaluation..."
          echo "Available images: $imageNames"
          [[ "$hasProxmox" == "1" ]] || (echo "FAIL: proxmox image missing from system.build.images" && exit 1)
          echo "Proxmox image present in system.build.images"
          echo "nixos-dev-team image outputs evaluation passed"
          touch $out
        '';

        eval-images-ec2 = pkgs.runCommand "eval-images-ec2"
          {
            meta = {
              description = "Force eval of nixos-dev-team-ec2 image.modules (Amazon AMI wiring)";
              maintainers = [ ];
              timeout = 30;
            };
            imageNames = builtins.concatStringsSep " " (builtins.attrNames self.nixosConfigurations.nixos-dev-team-ec2.config.system.build.images);
            hasAmazon = if (builtins.hasAttr "amazon" self.nixosConfigurations.nixos-dev-team-ec2.config.system.build.images) then "1" else "0";
          } ''
          echo "Testing nixos-dev-team-ec2 image outputs evaluation..."
          echo "Available images: $imageNames"
          [[ "$hasAmazon" == "1" ]] || (echo "FAIL: amazon image missing from system.build.images" && exit 1)
          echo "Amazon image present in system.build.images"
          echo "nixos-dev-team-ec2 image outputs evaluation passed"
          touch $out
        '';

        eval-images-graviton = pkgs.runCommand "eval-images-graviton"
          {
            meta = {
              description = "Force eval of nixos-dev-team-graviton image.modules (Amazon AMI wiring)";
              maintainers = [ ];
              timeout = 30;
            };
            imageNames = builtins.concatStringsSep " " (builtins.attrNames self.nixosConfigurations.nixos-dev-team-graviton.config.system.build.images);
            hasAmazon = if (builtins.hasAttr "amazon" self.nixosConfigurations.nixos-dev-team-graviton.config.system.build.images) then "1" else "0";
          } ''
          echo "Testing nixos-dev-team-graviton image outputs evaluation..."
          echo "Available images: $imageNames"
          [[ "$hasAmazon" == "1" ]] || (echo "FAIL: amazon image missing from system.build.images" && exit 1)
          echo "Amazon image present in system.build.images"
          echo "nixos-dev-team-graviton image outputs evaluation passed"
          touch $out
        '';

        # === FILES MODULE TEST (Plan 054 P5a, salvaged) ===
        # Rewritten from a tautological hasAttr check into one genuine
        # files-module assertion: build an HM config that uses the files
        # module's staticFiles path and assert the generated home.file exists
        # with the expected content. This exercises the real home.file
        # generation code in modules/programs/files/_homefiles-module.nix.
        files-module-test =
          let
            hmConfig = inputs.home-manager.lib.homeManagerConfiguration {
              inherit pkgs;
              modules = [
                self.modules.homeManager.home-minimal
                self.modules.homeManager.files
                {
                  homeMinimal = { username = "testuser"; homeDirectory = "/home/testuser"; };
                  homeFiles.enable = true;
                  homeFiles.staticFiles.glow = {
                    source = ../programs/files/files/glow.yml;
                    target = ".config/glow/glow.yml";
                  };
                }
              ];
              extraSpecialArgs = { inherit inputs; };
            };
            generatedSource = hmConfig.config.home.file.".config/glow/glow.yml".source;
          in
          pkgs.runCommand "files-module-test"
            {
              meta = {
                description = "Verify files module generates a real home.file with expected content";
                maintainers = [ ];
                timeout = 30;
              };
              # Referencing the generated source forces the files module's
              # home.file generation to evaluate.
              generatedSource = "${generatedSource}";
            } ''
            echo "Testing files module home.file generation..."
            test -e "$generatedSource" || (echo "❌ generated home.file source missing" && exit 1)
            grep -q "Glow configuration" "$generatedSource" \
              || (echo "❌ generated glow.yml missing expected content" && exit 1)
            echo "✅ files module generated .config/glow/glow.yml with expected content"
            touch $out
          '';

        # === TMUX PICKER SYNTAX (Plan 054 P5a, rewritten to actually assert) ===
        # Script location: modules/programs/tmux/files/tmux-session-picker
        tmux-picker-syntax =
          let
            tmuxPickerPath = ../programs + "/tmux/files/tmux-session-picker";
          in
          pkgs.runCommand "test-tmux-session-picker-syntax"
            {
              meta = {
                description = "Test tmux-session-picker bash syntax and single source of truth";
                maintainers = [ ];
                timeout = 30;
              };
            } ''
            echo "Testing tmux-session-picker single source of truth implementation..."

            # Test that the source file exists
            source_file="${tmuxPickerPath}"
            if [[ ! -f "$source_file" ]]; then
              echo "❌ Source file not found: $source_file"
              exit 1
            fi

            # Test that file is a valid bash script (shebang)
            if ! head -n 1 "$source_file" | grep -q "#!/usr/bin/env bash"; then
              echo "❌ Source file is not a valid bash script"
              exit 1
            fi

            # Actually syntax-check the script (this is the real assertion —
            # the previous version never ran bash -n).
            ${pkgs.bash}/bin/bash -n "$source_file" \
              || (echo "❌ tmux-session-picker has a bash syntax error" && exit 1)

            echo "✅ tmux-session-picker exists and passes bash -n syntax check"
            echo "✅ Script owned by tmux module in modules/programs/tmux/files/"
            touch $out
          '';

        # === TMUX INCREMENTAL SCROLLBACK SAVER ===
        # Runs the saver's test suite against private servers (tmux -L) of the
        # pinned tmux, which the saver's capture-pane format expansion requires.
        tmux-save-incremental =
          let
            filesDir = ../programs + "/tmux/files";
            tmuxPinned = pkgs.callPackage ../../pkgs/tmux-pinned { };
          in
          pkgs.runCommand "test-tmux-save-incremental"
            {
              nativeBuildInputs = [ pkgs.python3 pkgs.coreutils pkgs.bash ];
              meta = {
                description = "Test tmux-save-incremental against private tmux servers";
                maintainers = [ ];
                timeout = 300;
              };
            } ''
            export HOME="$TMPDIR/home" TMUX_TMPDIR="$TMPDIR/tmux" SHELL="${pkgs.bash}/bin/bash"
            mkdir -p "$HOME" "$TMUX_TMPDIR"
            python3 ${filesDir}/tmux-save-incremental-test \
              ${filesDir}/tmux-save-incremental ${tmuxPinned}/bin/tmux
            touch $out
          '';

        # === TMUX-RESURRECT ROUND TRIP WITH THE INCREMENTAL SAVER ===
        # Saves a private server with the patched resurrect and the resurrect
        # lines the tmux module deploys (shared via modules/lib), kills it,
        # restores into a fresh server and compares each pane's scrollback.
        tmux-resurrect-roundtrip =
          let
            filesDir = ../programs + "/tmux/files";
            tmuxPinned = pkgs.callPackage ../../pkgs/tmux-pinned { };
            # The checks' pkgs carry overlays/default.nix: this is the patched
            # resurrect home-manager deploys.
            plugin = "${pkgs.tmuxPlugins.resurrect}/share/tmux-plugins/resurrect";
            incrementalSave = import ../lib/tmux-incremental-save.nix {
              inherit pkgs;
              tmux = tmuxPinned;
            };
            # @RESURRECT_DIR@ and @PLUGIN@ become sandbox paths at build time.
            conf = pkgs.writeText "roundtrip-tmux.conf" ''
              set -g default-shell ${pkgs.bashInteractive}/bin/bash
              set -g @resurrect-dir '@RESURRECT_DIR@'
              set -g @resurrect-save-command-strategy 'ps'
              ${incrementalSave.resurrectConfig "@RESURRECT_DIR@"}
              run-shell @PLUGIN@/resurrect.tmux
            '';
          in
          pkgs.runCommand "test-tmux-resurrect-roundtrip"
            {
              nativeBuildInputs = [ pkgs.python3 pkgs.coreutils pkgs.bash pkgs.procps tmuxPinned ];
              meta = {
                description = "Round-trip tmux-resurrect save/restore with the incremental saver";
                maintainers = [ ];
                timeout = 300;
              };
            } ''
            export HOME="$TMPDIR/home" TMUX_TMPDIR="$TMPDIR/tmux" SHELL="${pkgs.bashInteractive}/bin/bash"
            mkdir -p "$HOME" "$TMUX_TMPDIR" "$TMPDIR/resurrect"
            # The plugin's scripts start with #!/usr/bin/env bash, which the
            # sandbox lacks (they also run each other by path): patch a copy.
            cp -r ${plugin} "$TMPDIR/plugin"
            chmod -R u+w "$TMPDIR/plugin"
            patchShebangs --host "$TMPDIR/plugin" > /dev/null
            sed -e "s|@RESURRECT_DIR@|$TMPDIR/resurrect|g" -e "s|@PLUGIN@|$TMPDIR/plugin|g" \
              ${conf} > "$TMPDIR/tmux.conf"
            python3 ${filesDir}/tmux-resurrect-roundtrip-test \
              ${tmuxPinned}/bin/tmux "$TMPDIR/plugin" "$TMPDIR/tmux.conf"
            touch $out
          '';

        # === OPENCODE CONFIGURATION TESTS ===
        # Test OpenCode JSON output is valid
        opencode-json-syntax =
          let
            hmConfig = self.homeConfigurations."${username}@thinky-nixos".config;
            # Build a sample config to test JSON generation
            sampleConfig = {
              "$schema" = "https://opencode.ai/config.json";
              model = hmConfig.programs.opencode-enhanced.defaultModel or "anthropic/claude-sonnet-4-5";
              mcp = hmConfig.programs.opencode-enhanced._internal.mcpServers or { };
              autoupdate = hmConfig.programs.opencode-enhanced.autoupdate or true;
              share = hmConfig.programs.opencode-enhanced.share or "manual";
            };
            configJson = builtins.toJSON sampleConfig;
          in
          pkgs.runCommand "opencode-json-syntax"
            {
              meta = {
                description = "Test OpenCode JSON configuration syntax";
                maintainers = [ ];
                timeout = 30;
              };
              passAsFile = [ "configContent" ];
              configContent = configJson;
            } ''
            echo "Testing OpenCode JSON syntax..."

            # Validate JSON with jq
            if ${pkgs.jq}/bin/jq '.' "$configContentPath" > /dev/null 2>&1; then
              echo "✅ JSON syntax is valid"
            else
              echo "❌ JSON syntax error"
              ${pkgs.jq}/bin/jq '.' "$configContentPath" || true
              exit 1
            fi

            # Check required structure
            schema=$(${pkgs.jq}/bin/jq -r '.["$schema"]' "$configContentPath")
            if [[ "$schema" == "https://opencode.ai/config.json" ]]; then
              echo "✅ Schema reference is correct"
            else
              echo "❌ Missing or incorrect schema reference"
              exit 1
            fi

            # Check model is set
            model=$(${pkgs.jq}/bin/jq -r '.model' "$configContentPath")
            if [[ "$model" != "null" && -n "$model" ]]; then
              echo "✅ Model configured: $model"
            else
              echo "❌ Model not configured"
              exit 1
            fi

            echo "✅ OpenCode JSON syntax validation passed"
            touch $out
          '';

        # Test MCP server configuration structure
        opencode-mcp-structure =
          let
            hmConfig = self.homeConfigurations."${username}@thinky-nixos".config;
            mcpServers = hmConfig.programs.opencode-enhanced._internal.mcpServers or { };
          in
          pkgs.runCommand "opencode-mcp-structure"
            {
              meta = {
                description = "Test OpenCode MCP server configuration structure";
                maintainers = [ ];
                timeout = 30;
              };
              passAsFile = [ "mcpContent" ];
              mcpContent = builtins.toJSON mcpServers;
            } ''
            echo "Testing OpenCode MCP server structure..."

            # Parse MCP config
            servers=$(${pkgs.jq}/bin/jq -r 'keys[]' "$mcpContentPath" 2>/dev/null || echo "")

            for server in $servers; do
              echo "Checking server: $server"

              # Each server must have 'type' field
              serverType=$(${pkgs.jq}/bin/jq -r --arg s "$server" '.[$s].type // "missing"' "$mcpContentPath")
              if [[ "$serverType" == "missing" ]]; then
                echo "❌ Server $server missing 'type' field"
                exit 1
              fi
              echo "  ✅ type: $serverType"

              # Local servers must have 'command' array
              if [[ "$serverType" == "local" ]]; then
                cmdLen=$(${pkgs.jq}/bin/jq -r --arg s "$server" '.[$s].command | length' "$mcpContentPath")
                if [[ "$cmdLen" -eq 0 ]]; then
                  echo "❌ Server $server has empty command"
                  exit 1
                fi
                echo "  ✅ command has $cmdLen elements"
              fi

              # Check enabled field (OpenCode uses 'enabled' not 'enable')
              enabled=$(${pkgs.jq}/bin/jq -r --arg s "$server" '.[$s].enabled // "missing"' "$mcpContentPath")
              if [[ "$enabled" != "true" && "$enabled" != "false" && "$enabled" != "missing" ]]; then
                echo "❌ Server $server has invalid 'enabled' value: $enabled"
                exit 1
              fi
              echo "  ✅ enabled: $enabled"
            done

            if [[ -z "$servers" ]]; then
              echo "⚠️  No MCP servers configured (this may be intentional)"
            else
              echo "✅ All MCP server configurations valid"
            fi

            touch $out
          '';

        # === STATIC ANALYSIS & LINTING ===
        # These checks run source-level analysis tools. They require a build to
        # execute the tool but are logically code quality checks.
        lint-formatting = pkgs.runCommand "lint-formatting"
          {
            meta = {
              description = "Check nixpkgs-fmt formatting on all .nix files";
              maintainers = [ ];
              timeout = 120;
            };
            nativeBuildInputs = [ pkgs.nixpkgs-fmt pkgs.findutils ];
            src = self;
          } ''
          cd $src
          find . -name '*.nix' -not -path './.git/*' -not -path './result*' -print0 \
            | xargs -0 nixpkgs-fmt --check
          touch $out
        '';

        lint-statix = pkgs.runCommand "lint-statix"
          {
            meta = {
              description = "Check Nix anti-patterns with statix";
              maintainers = [ ];
              timeout = 120;
            };
            nativeBuildInputs = [ pkgs.statix ];
            src = self;
          } ''
          cd $src
          statix check .
          touch $out
        '';

        lint-deadnix = pkgs.runCommand "lint-deadnix"
          {
            meta = {
              description = "Check for dead code with deadnix";
              maintainers = [ ];
              timeout = 120;
            };
            nativeBuildInputs = [ pkgs.deadnix ];
            src = self;
          } ''
          cd $src
          deadnix --no-lambda-pattern-names --no-underscore --fail .
          touch $out
        '';

        # Validate UTF-8 BOM on PowerShell scripts.
        # PS 5.1 reads no-BOM files as Windows-1252, corrupting non-ASCII
        # characters (em dashes become smart quotes = string delimiters).
        # See .gitattributes for full explanation.
        lint-ps1-encoding = pkgs.runCommand "lint-ps1-encoding"
          {
            meta = {
              description = "Verify PowerShell scripts have UTF-8 BOM for PS 5.1 compat";
              maintainers = [ ];
              timeout = 10;
            };
            src = self;
          } ''
          # Use a status file since pipeline subshells can't set parent variables
          status=$(mktemp)
          echo "ok" > "$status"
          find $src -name '*.ps1' -not -path '*/.git/*' -exec sh -c '
            statusfile="$1"; shift
            for f; do
              bom=$(head -c 3 "$f" | od -A n -t x1 | tr -d " \n")
              if [ "$bom" != "efbbbf" ]; then
                echo "FAIL: $f missing UTF-8 BOM (found: $bom)"
                echo "fail" > "$statusfile"
              fi
            done
          ' _ "$status" {} +
          if [ "$(cat "$status")" = "fail" ]; then
            echo ""
            echo "PowerShell scripts must have UTF-8 BOM for Windows PowerShell 5.1."
            echo "Without BOM, PS 5.1 reads as Windows-1252 and misinterprets non-ASCII"
            echo "characters as string delimiters, causing silent parse failures."
            echo "Fix: printf '\\xef\\xbb\\xbf' | cat - file > tmp && mv tmp file"
            rm -f "$status"
            exit 1
          fi
          rm -f "$status"
          echo "All .ps1 files have UTF-8 BOM"
          touch $out
        '';

        # === MODULE ISOLATION EVAL GATES (Plan 054 P5a T0.2 / T0.3) ===
        # Prove that individual modules evaluate standalone without a host
        # config — the property that catches breakage in modules no tested host
        # enables (e.g. corp-only modules). Batched into one gate per module
        # class (was: 20 eval-hm-module-* + 6 eval-nixos-module-*). Nix names
        # the broken module on failure.

        # Every HM module forced to evaluate standalone against home-minimal.
        eval-hm-modules =
          let
            hmModules = {
              inherit (self.modules.homeManager)
                claude-code development-tools esp-idf files git git-auth-helpers
                github-auth gitlab-auth neovim onedrive opencode podman
                secrets-management shell shell-utils system-tools terminal tmux
                windows-terminal yazi;
            };
            forced = lib.mapAttrsToList
              (name: module: "${name}:${forceHmModuleEval module}")
              hmModules;
          in
          pkgs.runCommand "eval-hm-modules"
            {
              meta = {
                description = "Isolation eval gate: all HM modules evaluate standalone";
                maintainers = [ ];
                timeout = 120;
              };
              forced = builtins.concatStringsSep " " forced;
            } ''
            echo "All HM modules evaluate standalone:"
            for m in $forced; do echo "  $m"; done
            touch $out
          '';

        # Every NixOS system-layer module forced to evaluate standalone, with
        # its required per-layer assertion setup carried as extraConfig.
        eval-nixos-modules =
          let
            nixosModules = {
              system-minimal = {
                module = self.modules.nixos.system-minimal;
                extraConfig = { };
              };
              system-default = {
                module = self.modules.nixos.system-default;
                # system-default asserts userName != ""
                extraConfig = { systemDefault.userName = "testuser"; };
              };
              system-cli = {
                module = self.modules.nixos.system-cli;
                # system-cli imports system-default which asserts userName != ""
                extraConfig = { systemDefault.userName = "testuser"; };
              };
              system-desktop = {
                module = self.modules.nixos.system-desktop;
                # system-desktop imports system-cli → system-default
                extraConfig = { systemDefault.userName = "testuser"; };
              };
              secrets-management = {
                module = self.modules.nixos.secrets-management;
                # secrets-management sets sops.* options, which require sops-nix
                extraConfig = { imports = [ inputs.sops-nix.nixosModules.sops ]; };
              };
              wsl = {
                module = self.modules.nixos.wsl;
                extraConfig = {
                  # WSL module requires system-cli co-imported (for containerRuntime.enablePodman)
                  imports = [ self.modules.nixos.system-cli ];
                  # system-cli imports system-default which asserts userName != ""
                  systemDefault.userName = "testuser";
                  # WSL module asserts hostname, defaultUser, and sshPort
                  wsl-settings = {
                    hostname = "test-wsl";
                    defaultUser = "testuser";
                    sshPort = 2223;
                  };
                };
              };
            };
            forced = lib.mapAttrsToList
              (name: spec: "${name}:${forceNixosModuleEval spec.module spec.extraConfig}")
              nixosModules;
          in
          pkgs.runCommand "eval-nixos-modules"
            {
              meta = {
                description = "Isolation eval gate: all NixOS system-layer modules evaluate standalone";
                maintainers = [ ];
                timeout = 120;
              };
              forced = builtins.concatStringsSep " " forced;
            } ''
            echo "All NixOS layer modules evaluate standalone:"
            for m in $forced; do echo "  $m"; done
            touch $out
          '';

        # === HM ACTIVATION-SCRIPT BUILD TESTS (T0.7, build-tier) ===
        # thinky-nixos enables programs.claude-code with accounts + categorized
        # hooks, so building its activationPackage exercises the .claude.json
        # activation generator and guards the shell-quoting bug class (Plan 046).
        # Only meaningful when BUILT — `nix flake check --no-build` skips these;
        # run full `nix flake check` or
        #   nix build '.#checks.x86_64-linux.activate-hm-thinky-nixos'
        activate-hm-thinky-nixos = mkHmActivationTest "thinky-nixos" "${username}@thinky-nixos";
        # Second host to widen the activation-build coverage pattern (T0.7).
        activate-hm-nixvim-minimal = mkHmActivationTest "nixvim-minimal" "${username}@nixvim-minimal";

        # === REGRESSION TEST (Plan 054 P5a T0.1 — the single host/config eval batch) ===
        # Forces evaluation of ALL NixOS and HM configs. Absorbs the 12
        # standalone host/config evals plus config-snapshot-validation
        # (stateVersion == "24.11" equality assertions).
        regression-test = pkgs.runCommand "regression-test"
          {
            meta = {
              description = "Verify all NixOS and Home Manager configurations evaluate";
              maintainers = [ ];
              timeout = 120;
            };
            # Force evaluation of all NixOS configurations
            nixosThinky = self.nixosConfigurations.thinky-nixos.config.system.stateVersion;
            nixosPotato = self.nixosConfigurations.potato.config.system.stateVersion;
            nixosMbp = self.nixosConfigurations.mbp.config.system.stateVersion;
            nixosWslMinimal = self.nixosConfigurations.nixos-wsl-minimal.config.system.stateVersion;
            nixosWslDevTeam = self.nixosConfigurations.nixos-wsl-dev-team.config.system.stateVersion;
            nixosDevTeam = self.nixosConfigurations.nixos-dev-team.config.system.stateVersion;
            nixosDevTeamEc2 = self.nixosConfigurations.nixos-dev-team-ec2.config.system.stateVersion;
            nixosDevTeamGraviton = self.nixosConfigurations.nixos-dev-team-graviton.config.system.stateVersion;
            # Force evaluation of all 4 x86_64-linux Home Manager configurations
            # (homeDirectory + username, for parity with the folded eval-hm-* checks)
            hmThinky = self.homeConfigurations."${username}@thinky-nixos".config.home.homeDirectory;
            hmThinkyUser = self.homeConfigurations."${username}@thinky-nixos".config.home.username;
            hmUbuntu = self.homeConfigurations."${username}@thinky-ubuntu".config.home.homeDirectory;
            hmUbuntuUser = self.homeConfigurations."${username}@thinky-ubuntu".config.home.username;
            hmMbp = self.homeConfigurations."${username}@mbp".config.home.homeDirectory;
            hmMbpUser = self.homeConfigurations."${username}@mbp".config.home.username;
            hmNixvim = self.homeConfigurations."${username}@nixvim-minimal".config.home.homeDirectory;
            hmNixvimUser = self.homeConfigurations."${username}@nixvim-minimal".config.home.username;
          } ''
          echo "Regression test: evaluating all configurations..."
          echo ""
          echo "NixOS configurations:"
          echo "  thinky-nixos:            stateVersion=$nixosThinky"
          echo "  potato:                  stateVersion=$nixosPotato"
          echo "  mbp:                     stateVersion=$nixosMbp"
          echo "  nixos-wsl-minimal:       stateVersion=$nixosWslMinimal"
          echo "  nixos-wsl-dev-team:      stateVersion=$nixosWslDevTeam"
          echo "  nixos-dev-team:          stateVersion=$nixosDevTeam"
          echo "  nixos-dev-team-ec2:      stateVersion=$nixosDevTeamEc2"
          echo "  nixos-dev-team-graviton: stateVersion=$nixosDevTeamGraviton"
          echo ""
          echo "Home Manager configurations:"
          echo "  ${username}@thinky-nixos:   homeDir=$hmThinky user=$hmThinkyUser"
          echo "  ${username}@thinky-ubuntu:  homeDir=$hmUbuntu user=$hmUbuntuUser"
          echo "  ${username}@mbp:            homeDir=$hmMbp user=$hmMbpUser"
          echo "  ${username}@nixvim-minimal: homeDir=$hmNixvim user=$hmNixvimUser"
          echo ""
          # Folded config-snapshot-validation: stateVersion baseline equality.
          for pair in \
            "thinky-nixos:$nixosThinky" \
            "potato:$nixosPotato" \
            "nixos-wsl-minimal:$nixosWslMinimal" \
            "mbp:$nixosMbp"; do
            host="''${pair%%:*}"
            actual="''${pair#*:}"
            if [[ "$actual" != "24.11" ]]; then
              echo "❌ $host: stateVersion mismatch! Expected 24.11, got $actual"
              exit 1
            fi
            echo "✅ $host: stateVersion $actual matches baseline"
          done
          echo ""
          echo "All configurations evaluated successfully"
          touch $out
        '';
      };
    };
}
