{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.programs.claude-code;

  # Plan 050 T3 - shared per-pane tmux command-status writer. Imported from
  # modules/lib so the claude-code and tmux modules share ONE implementation
  # (no cross-config reads). Replaces the previously-inlined tmuxStateScript.
  # T5: the CC tmuxStatus source now folds through mkProgramSource (which resolves
  # the writer binary itself), so no direct `mkHelper` bin reference is needed here.
  tmuxCmdState = import ../../../lib/tmux-cmd-state.nix { inherit pkgs lib; };

  # Canonical list of all CC hook events. When upstream adds events, add one
  # string here — the rest of the module (custom default, base structure,
  # hasHooks gate) derives from this list automatically.
  hookEvents = [
    "PreToolUse"
    "PostToolUse"
    "PostToolUseFailure" # Plan 046 T5 — after a tool call fails
    "PostToolBatch" # Plan 046 T5 — after a batch of parallel tool calls resolves
    "PermissionRequest" # Plan 046 T5 — when a permission dialog appears
    "Stop"
    "SubagentStop"
    "StopFailure"
    "UserPromptSubmit"
    "UserPromptExpansion" # Plan 046 T5 — when a command expands into a prompt
    "MessageDisplay" # Plan 046 T5 — while assistant message text is displayed
    "SessionStart"
    "SessionEnd"
    "PreCompact"
    "PostCompact"
    "CwdChanged"
    "FileChanged"
    "ConfigChange"
    "PermissionDenied"
    "TaskCreated"
    "TaskCompleted"
    "WorktreeCreate"
    "WorktreeRemove"
    "InstructionsLoaded"
    "Elicitation"
    "ElicitationResult"
    "Notification"
    "SubagentStart"
    "TeammateIdle"
    "Setup"
  ];

  # Plan 046 T5 — build one hook group ({matcher; hooks=[entry];}). Supports
  # every CC hook ENTRY type (command/http/mcp_tool/prompt/agent) and the common
  # per-entry fields (if/async/asyncRewake/once/timeout/statusMessage/shell).
  # Only the fields actually passed are emitted, so the rendered entry matches
  # the upstream schema for the chosen type. `ifFilter` serializes to the
  # reserved JSON key "if" (a Nix keyword, hence the rename + quoting).
  mkHook =
    { matcher
    , type ? "command"
      # command-type
    , command ? null
    , script ? null
    , args ? null
    , shell ? null
      # http-type
    , url ? null
    , headers ? null
    , allowedEnvVars ? null
      # mcp_tool-type
    , server ? null
    , tool ? null
    , input ? null
      # prompt/agent-type
    , prompt ? null
    , model ? null
      # common per-entry fields
    , ifFilter ? null
    , async ? null
    , asyncRewake ? null
    , once ? null
    , statusMessage ? null
    , env ? { }
    , timeout ? 60
    , continueOnError ? true
    }: {
      inherit matcher;
      hooks = [
        ({ inherit type timeout; }
          // (optionalAttrs (command != null) { inherit command; })
          // (optionalAttrs (script != null) { inherit script; })
          // (optionalAttrs (args != null) { inherit args; })
          // (optionalAttrs (shell != null) { inherit shell; })
          // (optionalAttrs (url != null) { inherit url; })
          // (optionalAttrs (headers != null) { inherit headers; })
          // (optionalAttrs (allowedEnvVars != null) { inherit allowedEnvVars; })
          // (optionalAttrs (server != null) { inherit server; })
          // (optionalAttrs (tool != null) { inherit tool; })
          // (optionalAttrs (input != null) { inherit input; })
          // (optionalAttrs (prompt != null) { inherit prompt; })
          // (optionalAttrs (model != null) { inherit model; })
          // (optionalAttrs (ifFilter != null) { "if" = ifFilter; })
          // (optionalAttrs (async != null) { inherit async; })
          // (optionalAttrs (asyncRewake != null) { inherit asyncRewake; })
          // (optionalAttrs (once != null) { inherit once; })
          // (optionalAttrs (statusMessage != null) { inherit statusMessage; })
          // (optionalAttrs (env != { }) { inherit env; })
          // (optionalAttrs continueOnError { continueOnError = true; }))
      ];
    };

  # Plan 044 T3 — SessionStart plan-rehydration hook. The bash body lives in its
  # own file so its ${...} expansions need no Nix escaping; the Nix wrapper only
  # prepends the runtime PATH. builtins.readFile inserts the file content
  # verbatim (it is NOT re-scanned for Nix interpolation).
  resumeHookScript = pkgs.writeShellScript "claude-resume-hook"
    (''
      export PATH=${makeBinPath [ pkgs.bash pkgs.jq pkgs.fd pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.git pkgs.findutils ]}:$PATH
      export INBOX_LIB=${./inbox-lib.sh}
      export CONTINUE_LIB=${./continue-lib.sh}
    '' + builtins.readFile ./resume-hook.sh);
  # Stable path, same reason as autoparkHookRelPath below: a session started
  # before a switch keeps running whatever path its settings.json named, so a
  # store path would inject the OLD resume context until the process restarts.
  resumeHookRelPath = ".local/share/claude-code/hooks/claude-resume-hook";
  resumeHookPath = "${config.home.homeDirectory}/${resumeHookRelPath}";

  # Plan 072 T7 - mid-session inbox notice (Stop + UserPromptSubmit). Shares
  # inbox-lib.sh with resume-hook part I, so the scan exists once.
  inboxHookScript = pkgs.writeShellScript "claude-inbox-hook"
    (''
      export PATH=${makeBinPath [ pkgs.jq pkgs.fd pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.gnused pkgs.findutils ]}:$PATH
      export INBOX_LIB=${./inbox-lib.sh}
    '' + builtins.readFile ./inbox-hook.sh);

  # Deliver, don't point (cfg.hooks.deliverCheck): catch local docs the user
  # was pointed at but never sent with SendUserFile.
  deliverCheckScript = pkgs.writeShellScript "claude-deliver-check"
    (''
      export PATH=${makeBinPath [ pkgs.jq pkgs.coreutils pkgs.gnugrep pkgs.gnused ]}:$PATH
    '' + builtins.readFile ./deliver-check.sh);

  # Open sent files locally (cfg.hooks.openLocal): PostToolUse on SendUserFile
  # runs the platform opener (edge-focus on WSL, open, xdg-open). Openers
  # such as edge-focus come from the user's PATH, which is kept after ours.
  openLocalScript = pkgs.writeShellScript "claude-open-local"
    (''
      export PATH=${makeBinPath [ pkgs.jq pkgs.coreutils ]}:$PATH
    '' + builtins.readFile ./open-local.sh);

  # bashSafety.blockRgReplace: is there an rg call with a bundled -r group?
  # Scoped to rg's own arguments (see rg-replace-check.sh).
  rgReplaceCheckScript = pkgs.writeShellScript "claude-rg-replace-check"
    (''
      export PATH=${makeBinPath [ pkgs.gawk pkgs.gnused ]}:$PATH
    '' + builtins.readFile ./rg-replace-check.sh);

  # Plan 072 T3 - session capture (see user-plans/072-T2-design.md 3a). Same
  # pattern as resumeHookScript: bash bodies in their own files, the Nix
  # wrapper only prepends PATH and exports store paths.
  # continuity-check.sh is also a standalone command (/closesess calls it).
  continuityCheckScript = pkgs.writeShellScript "claude-continuity-check"
    (''
      export PATH=${makeBinPath [ pkgs.git pkgs.coreutils pkgs.gawk pkgs.gnused ]}:$PATH
      export CONTINUE_LIB=${./continue-lib.sh}
    '' + planShapeEnv + builtins.readFile ./continuity-check.sh);
  # Plan 072 T14 step 4 - lean plan shape. plan-archive.sh moves history out
  # of a plan (`claude-closeout archive`) and reports shape violations
  # (`claude-closeout shape`, `claude-closeout check`, the PreToolUse advisory).
  planShapeEnv = ''
    export PLAN_ARCHIVE=${./plan-archive.sh}
    export PLAN_ROW_CHARS=${toString cfg.hooks.memoryCuration.startupBudget.planRowChars}
    export PLAN_BANNER_KB=${toString cfg.hooks.memoryCuration.startupBudget.planBannerKB}
    export PLAN_TASK_BLOCK_KB=${toString cfg.hooks.memoryCuration.startupBudget.planTaskBlockKB}
    export MEMCHECK_BUDGET_HANDOFF_KB=${toString cfg.hooks.memoryCuration.startupBudget.handoffKB}
  '';
  preCompactHookScript = pkgs.writeShellScript "claude-pre-compact-hook"
    (''
      export PATH=${makeBinPath [ pkgs.coreutils ]}:$PATH
      export SESSION_RUBRIC=${./session-rubric.md}
    '' + builtins.readFile ./pre-compact-hook.sh);
  milestoneNudgeHookScript = pkgs.writeShellScript "claude-milestone-nudge-hook"
    (''
      export PATH=${makeBinPath [ pkgs.jq pkgs.coreutils pkgs.gnugrep ]}:$PATH
    '' + builtins.readFile ./milestone-nudge-hook.sh);

  # Plan 072 T5 - /closesess helpers (design 3c). closeout.sh computes the
  # facts the command judges from (continuity check, rubric,
  # transcript digest, memory snapshot/diff, ran-marker); it never edits
  # memory, plans or CONTINUE.md (`continue write` is the one CONTINUE.md writer).
  closeoutScript = pkgs.writeShellScript "claude-closeout"
    (''
      export PATH=${makeBinPath [ pkgs.bash pkgs.jq pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.diffutils pkgs.gnused pkgs.git pkgs.util-linux ]}:$PATH
      export CONTINUITY_CHECK=${continuityCheckScript}
      export CONTINUE_LIB=${./continue-lib.sh}
      export SESSION_RUBRIC=${./session-rubric.md}
      export TRANSCRIPT_LIB=${./transcript-lib.jq}
      export PLAN_HEAD=${./plan-head.sh}
    '' + planShapeEnv + builtins.readFile ./closeout.sh);

  # Commands on PATH so slash commands (/closesess, /memcheck) and the user can
  # call the same engines the hooks use. Thin exec wrappers around the store
  # scripts above; claude-memcheck carries the gate's budgets as defaults.
  sessionToolPackages = [
    (pkgs.writeShellScriptBin "claude-closeout" ''exec ${closeoutScript} "$@"'')
    (pkgs.writeShellScriptBin "claude-continuity-check" ''exec ${continuityCheckScript} "$@"'')
    (pkgs.writeShellScriptBin "claude-memcheck" (memoryCurationEnv + ''exec ${memcheckScript} "$@"''))
  ];

  # Plan 060 T6 — proactive low-disk SessionStart warning. The bash body lives
  # in its own file (its ${...} parameter expansions then need no Nix escaping);
  # the Nix wrapper prepends the runtime PATH and exports the analyzer path +
  # thresholds as env. It REUSES the disk-doctor skill's analyze.sh --quiet
  # (imported into the store verbatim), so the hook and the skill share one
  # analyzer — no duplicated df/threshold logic. Silent when healthy.
  diskWarnHookScript = pkgs.writeShellScript "claude-disk-warn-hook"
    (''
      export PATH=${makeBinPath [ pkgs.bash pkgs.jq pkgs.coreutils pkgs.gawk ]}:$PATH
      export ANALYZE_SH=${./skills/disk-doctor/scripts/analyze.sh}
      export DISK_WARN_PCT=${toString cfg.hooks.diskWarn.thresholdPercent}
      export DISK_WARN_GIB=${toString cfg.hooks.diskWarn.thresholdGiB}
    '' + builtins.readFile ./disk-warn-hook.sh);

  # Plan 072 T4 - memory curation. memcheck.sh is the ONE read-only engine
  # (index budget, long lines, per-plan status lines, orphans, near-duplicates)
  # shared by the PreToolUse index gate, the PostToolUse new-topic warning and
  # the SessionStart over-budget warning, so classification rules live in one
  # place. Bodies are builtins.readFile'd verbatim (no Nix escaping); the
  # wrappers only prepend PATH + budget/toggle env from cfg.hooks.memoryCuration.
  memcheckScript = pkgs.writeShellScript "claude-memcheck"
    (''
      export PATH=${makeBinPath [ pkgs.bash pkgs.jq pkgs.coreutils pkgs.gawk ]}:$PATH
    '' + builtins.readFile ./memcheck.sh);
  memoryCurationEnv = ''
    export PATH=${makeBinPath [ pkgs.bash pkgs.jq pkgs.coreutils pkgs.gawk pkgs.git ]}:$PATH
    export MEMCHECK_SH=${memcheckScript}
    export MEMCHECK_MAX_BYTES=${toString cfg.hooks.memoryCuration.indexMaxBytes}
    export MEMCHECK_MAX_LINES=${toString cfg.hooks.memoryCuration.indexMaxLines}
    export MEMCHECK_MAX_CHARS=${toString cfg.hooks.memoryCuration.maxIndexLineChars}
    export MEMCHECK_BUDGET_GLOBAL_KB=${toString cfg.hooks.memoryCuration.startupBudget.globalKB}
    export MEMCHECK_BUDGET_PROJECT_KB=${toString cfg.hooks.memoryCuration.startupBudget.projectKB}
    export MEMCHECK_BUDGET_RULES_KB=${toString cfg.hooks.memoryCuration.startupBudget.rulesKB}
    export MEMCHECK_BUDGET_MEMORY_KB=${toString cfg.hooks.memoryCuration.startupBudget.memoryKB}
    export MEMCHECK_BUDGET_TOTAL_KB=${toString cfg.hooks.memoryCuration.startupBudget.totalKB}
    export MEMCHECK_STARTUP_LINE=${if cfg.hooks.memoryCuration.startupBudget.enable then "1" else "0"}
  '' + planShapeEnv;
  memBoolEnv = b: if b then "1" else "0";
  memoryGateScript = pkgs.writeShellScript "claude-memory-gate"
    (memoryCurationEnv + ''
      export MEMGATE_BLOCK_OVERWRITE=${memBoolEnv cfg.hooks.memoryCuration.blockIndexOverwrite}
      export MEMGATE_BLOCK_BUDGET=${memBoolEnv cfg.hooks.memoryCuration.blockOverBudget}
      export MEMGATE_BLOCK_LONGLINE=${memBoolEnv cfg.hooks.memoryCuration.blockLongLines}
      export MEMGATE_BLOCK_PLANSTATUS=${memBoolEnv cfg.hooks.memoryCuration.blockPerPlanStatus}
    '' + builtins.readFile ./memory-gate.sh);
  memoryWarnScript = pkgs.writeShellScript "claude-memory-warn"
    (memoryCurationEnv + ''
      export MEMWARN_DUPLICATES=${memBoolEnv cfg.hooks.memoryCuration.warnDuplicates}
      export MEMWARN_ORPHANS=${memBoolEnv cfg.hooks.memoryCuration.warnOrphans}
    '' + builtins.readFile ./memory-warn.sh);
  memorySessionStartScript = pkgs.writeShellScript "claude-memory-sessionstart"
    (memoryCurationEnv + builtins.readFile ./memory-sessionstart.sh);
  tier1BudgetWarnScript = pkgs.writeShellScript "claude-tier1-budget-warn"
    (memoryCurationEnv + builtins.readFile ./tier1-budget-warn.sh);

  # Auto-park (cfg.autoPark), per-session hooks: Stop/tool hooks ask a large
  # session to close out, Stop keeps a session under the margin working, and
  # every hook records the facts the watcher (below) decides on. The marker goes
  # through the one shared tmux-cmd-state writer, only when tmuxStatus is on.
  autoparkHookScript = pkgs.writeShellScript "claude-autopark-hook"
    (''
      export PATH=${makeBinPath [ pkgs.jq pkgs.coreutils pkgs.util-linux pkgs.gnused pkgs.gnugrep pkgs.gawk ]}:$PATH
      export CONTINUE_LIB=${./continue-lib.sh}
      export AUTOPARK_THRESHOLD=${toString cfg.autoPark.thresholdTokens}
      export AUTOPARK_REASK_STEP=${toString cfg.autoPark.reaskStepTokens}
      export AUTOPARK_STOP_MARGIN=${toString cfg.autoPark.stopMarginTokens}
      export AUTOPARK_AUTOCONTINUE=${if cfg.autoPark.autoContinue then "1" else "0"}
      export AUTOPARK_WATCHER=${if cfg.autoPark.autoClear.enable && pkgs.stdenv.hostPlatform.isLinux then "1" else "0"}
      export AUTOPARK_TMUX_STATE=${lib.optionalString cfg.tmuxStatus.enable "${tmuxCmdState.mkHelper { }}/bin/tmux-cmd-state"}
    '' + builtins.readFile ./autopark-hook.sh);
  # settings.json invokes the hook through this STABLE path, never the store
  # path: a session started before a switch keeps its loaded hook entries, so a
  # store path there would keep running the OLD hook until the process restarts.
  # home-manager re-points the symlink on every switch, so running sessions pick
  # up the current hook. The hook is module-global (cfg.autoPark is not per
  # account), so one path serves every account.
  autoparkHookRelPath = ".local/share/claude-code/hooks/claude-autopark-hook";
  autoparkHookPath = "${config.home.homeDirectory}/${autoparkHookRelPath}";

  # Auto-park watcher (cfg.autoPark.autoClear): one systemd user service that
  # every 20 s derives each tmux pane's state from the hooks' fact files
  # (autopark-decide.jq, a pure function) and takes at most one step: socket
  # ask, guarded /clear, resume ask. Also the `claude-autopark status` CLI.
  # tmux is NOT pinned here: it is resolved from the user's PATH at run time,
  # so the watcher talks to the running server with a matching client (same
  # rule as the tmux-cmd-state writer).
  autoparkWatcherScript = pkgs.writeShellScript "claude-autopark-watcher"
    (''
      export PATH=${makeBinPath [ pkgs.jq pkgs.coreutils pkgs.util-linux pkgs.gnused pkgs.gnugrep pkgs.gawk pkgs.socat pkgs.parallel ]}:$PATH
      export CONTINUE_LIB=${./continue-lib.sh}
      export AUTOPARK_DECIDE=${./autopark-decide.jq}
      export AUTOPARK_THRESHOLD=${toString cfg.autoPark.thresholdTokens}
      export AUTOPARK_STOP_MARGIN=${toString cfg.autoPark.stopMarginTokens}
      export AUTOPARK_INTERVAL=''${AUTOPARK_INTERVAL:-${toString cfg.autoPark.autoClear.intervalSeconds}}
      export AUTOPARK_TMUX_STATE=${lib.optionalString cfg.tmuxStatus.enable "${tmuxCmdState.mkHelper { }}/bin/tmux-cmd-state"}
      export AUTOPARK_MODEL=${lib.escapeShellArg (toString cfg.autoPark.autoClear.model)}
      export AUTOPARK_EFFORT=${lib.escapeShellArg (toString cfg.autoPark.autoClear.effort)}
    '' + lib.optionalString (cfg.autoPark.autoClear.switchAccounts != null) ''
      export AUTOPARK_SWITCH_ACCOUNTS=${lib.escapeShellArg (lib.concatStringsSep " " cfg.autoPark.autoClear.switchAccounts)}
    '' + builtins.readFile ./autopark-watcher.sh);
  autoparkCli = pkgs.writeShellScriptBin "claude-autopark" ''exec ${autoparkWatcherScript} "$@"'';
  autoparkWatcherOn = cfg.autoPark.enable && cfg.autoPark.autoClear.enable && pkgs.stdenv.hostPlatform.isLinux;

  # Decision capture (cfg.hooks.decisionCapture): the owner's AskUserQuestion
  # answers go into CONTINUE.md "## Decisions + why" as they are made
  # (PostToolUse), with a Stop-time transcript sweep for any the PostToolUse
  # missed. Stable path for the same reason as autopark.
  decisionHookScript = pkgs.writeShellScript "claude-decision-hook"
    (''
      export PATH=${makeBinPath [ pkgs.bash pkgs.jq pkgs.coreutils pkgs.gawk pkgs.gnugrep pkgs.gnused pkgs.git pkgs.util-linux ]}:$PATH
      export CONTINUE_LIB=${./continue-lib.sh}
    '' + builtins.readFile ./decision-hook.sh);
  decisionHookRelPath = ".local/share/claude-code/hooks/claude-decision-hook";
  decisionHookPath = "${config.home.homeDirectory}/${decisionHookRelPath}";

  # Plan 046 T11 — RTK-Tokensave PreToolUse Bash hook (graceful pass-through).
  # RTK (`rtk hook claude`) reads the Bash tool-call JSON on stdin and emits a
  # filtered/rewritten version on stdout, cutting tokens before output reaches
  # the model (RTK's design is documented privately in nixcfg-work). We do
  # NOT run `rtk init -g` (it clobbers ~/.claude/{settings.json,CLAUDE.md} and
  # assumes ~/.claude, conflicting with CLAUDE_CONFIG_DIR) — the hook is wired
  # declaratively here instead.
  #
  # The hook MUST NEVER block a Bash call. When `rtk` is unavailable the script
  # is a no-op: it emits nothing and exits 0, so Claude Code runs the original
  # command unchanged. When `hooks.rtk.package` is set the binary is always
  # present, so we delegate unconditionally; otherwise we resolve `rtk` from
  # PATH at hook time and degrade gracefully if absent.
  rtkBin =
    if cfg.hooks.rtk.package != null
    then "${cfg.hooks.rtk.package}/bin/rtk"
    else "rtk";
  rtkHookScript = pkgs.writeShellScript "claude-rtk-hook" (
    if cfg.hooks.rtk.package != null then ''
      exec ${rtkBin} hook claude
    '' else ''
      if command -v rtk >/dev/null 2>&1; then
        exec rtk hook claude
      fi
      # rtk absent — pass-through no-op (never block the Bash call).
      exit 0
    ''
  );

  # Plan 056 P11.3/P11.5 — git global-option prefix. A `git` subcommand can be
  # preceded by global options that take an argument (`git -C DIR commit`,
  # `git -c k=v push`, `git --git-dir=D commit`, `git --work-tree=W commit`).
  # The original detection greps required the subcommand to IMMEDIATELY follow
  # `git`, so `git -C DIR commit` on main slipped past blockCommitOnMain (the
  # b5aefa0 fix resolved the -C dir but the detection never fired for it — the
  # exact cross-worktree case P11 audits). Interpolating this fragment right
  # after `git[[:space:]]+` tolerates ONLY these recognized global options (each
  # consuming its argument), so `git branch commit-x` / `git commit -m "add -f"`
  # do NOT false-match while `git -C DIR commit` does. Kept deliberately narrow
  # (real global-option shapes, not a blanket `.*`) to avoid message-content FPs.
  gitGlobalOpts = "(-C[[:space:]]+[^[:space:]]+[[:space:]]+|-c[[:space:]]+[^[:space:]]+[[:space:]]+|--git-dir[=[:space:]][^[:space:]]+[[:space:]]+|--work-tree[=[:space:]][^[:space:]]+[[:space:]]+)*";

  # Plan 056 P11 — shared prelude prepended to every blocking session-workflow
  # hook. Unifies three concerns the P11 review standardized:
  #   * the uniform CLAUDE_HOOKS_BYPASS launch-time escape hatch (unchanged);
  #   * gr_log (P11.6 observability) — appends one tab-separated line per
  #     guardrail activation (`<iso-ts>\t<verdict>\t<rule>`) to
  #     $CLAUDE_GUARDRAIL_LOG (default <config-or-home>/logs/guardrails.log), so
  #     an operator can inspect which guardrail fired and why. Best-effort: any
  #     logging failure is swallowed and never affects the block decision;
  #   * gr_block (hard block: exit 2 + the message on stderr, fed back to the
  #     model — the exit-2 convention needs continueOnError=false at the group);
  #   * gr_gate (P11.2 judgment-gate) — for the two JUDGMENT rules (commit-on-main,
  #     task-complete sign-off) emit a structured permissionDecision:"ask" so the
  #     OPERATOR approves the call in-the-moment when an interactive controlling
  #     terminal is present, instead of a hard block that needs a launch-time env
  #     var. Fails SAFE: it only asks when it POSITIVELY detects a writable
  #     /dev/tty AND CLAUDE_HOOKS_NONINTERACTIVE is unset — otherwise it degrades
  #     to gr_block. A headless/burndown launcher (no operator) has no controlling
  #     tty, so it hard-blocks deterministically; such launchers may also set
  #     CLAUDE_HOOKS_NONINTERACTIVE=1 to force hard-block even if a tty leaks.
  #     NOTE: whether CC honors "ask" identically across versions is verified for
  #     v2.1+ (plan 056 P11.2); the /dev/tty probe is verified live at P10.
  # Every gr_block/gr_gate message follows the four-part contract
  # (WHAT / WHY / TO PROCEED NOW / TO AVOID IN FUTURE) and links the guide
  # docs/claude-code-session-guardrails.md.
  guardrailPrelude = ''
    [ -n "$CLAUDE_HOOKS_BYPASS" ] && exit 0
    __gr_log="''${CLAUDE_GUARDRAIL_LOG:-''${CLAUDE_CONFIG_DIR:-$HOME}/logs/guardrails.log}"
    gr_log() {
      { ${pkgs.coreutils}/bin/mkdir -p "$(${pkgs.coreutils}/bin/dirname "$__gr_log")" \
          && printf '%s\t%s\t%s\n' "$(${pkgs.coreutils}/bin/date -Iseconds 2>/dev/null)" "$2" "$1" >> "$__gr_log"; } 2>/dev/null || true
    }
    gr_block() {
      gr_log "$1" BLOCK
      printf '%s\n' "$2" >&2
      exit 2
    }
    gr_gate() {
      if [ -z "$CLAUDE_HOOKS_NONINTERACTIVE" ] && { true >/dev/tty; } 2>/dev/null; then
        gr_log "$1" ASK
        ${pkgs.jq}/bin/jq -cn --arg r "$2" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"ask",permissionDecisionReason:$r}}'
        exit 0
      fi
      gr_block "$1" "$2"
    }
  '';

in
{
  options.programs.claude-code.hooks = {
    formatting = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Enable auto-formatting hooks";
      };
      commands = mkOption {
        type = types.attrsOf types.str;
        default = {
          py = "${pkgs.black}/bin/black \"$file_path\" 2>/dev/null || true";
          nix = "${pkgs.nixpkgs-fmt}/bin/nixpkgs-fmt \"$file_path\" 2>/dev/null || true";
          js = "${pkgs.prettier}/bin/prettier --write \"$file_path\" 2>/dev/null || true";
          json = "${pkgs.prettier}/bin/prettier --write \"$file_path\" 2>/dev/null || true";
          rs = "${pkgs.rustfmt}/bin/rustfmt \"$file_path\" 2>/dev/null || true";
          go = "${pkgs.go}/bin/gofmt -w \"$file_path\" 2>/dev/null || true";
        };
        description = "Formatting commands by file extension";
      };
    };

    linting = {
      enable = mkEnableOption "linting hooks";
      commands = mkOption {
        type = types.attrsOf types.str;
        default = {
          py = "${pkgs.python3Packages.pylint}/bin/pylint \"$file_path\" 2>/dev/null || true";
          js = "${pkgs.eslint}/bin/eslint \"$file_path\" 2>/dev/null || true";
        };
        description = "Linting commands by file extension";
      };
    };

    security = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Enable security hooks";
      };
      blockedPatterns = mkOption {
        type = types.listOf types.str;
        default = [ "\\\\.env" "\\\\.secrets" "id_rsa" "\\\\.key$" ];
        description = "File patterns to block access to";
      };
    };

    git = {
      enable = mkEnableOption "git integration hooks";
      autoStage = mkOption {
        type = types.bool;
        default = true;
        description = "Automatically stage modified files";
      };
      autoCommit = mkEnableOption "automatically commit changes";
    };

    # Plan 056 P4 — Class-A git-safety interlocks. Each sub-rule is a PreToolUse
    # Bash hook that parses `.tool_input.command` (jq stdin) and `exit 2`
    # (continueOnError=false) to BLOCK a dangerous git invocation, feeding an
    # instructive message back to the model. Every block honors the uniform
    # `CLAUDE_HOOKS_BYPASS` env-var escape hatch so a bad matcher can never lock
    # the operator out of committing mid-session. A sub-rule fires only when BOTH
    # `gitSafety.enable` AND its own sub-toggle are true (per-rule toggleability).
    # Subsumes plan 017's `--no-verify` design as `blockNoVerify` (do NOT author a
    # parallel hook). Hooks are MODULE-GLOBAL (deploy to every enabled account) —
    # see the false-positive analysis in plan 056's "P3 design" section. Defaults
    # are for the eventual P6 adoption; the category is not enabled on the live
    # host until then.
    gitSafety = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Master switch for the git-safety PreToolUse interlocks (Plan 056).
          When true, each individually-toggleable sub-rule below (that is itself
          true) installs a blocking Bash hook. Set false to disable the whole
          category regardless of the sub-toggles.
        '';
      };
      blockNoVerify = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Block `git commit`/`git push --no-verify` (and the `-n`/combined
          short forms on `git commit`, where `-n` = --no-verify; NOT on
          `git push`, where `-n` = --dry-run). Subsumes plan 017 I1. Prevents
          skipping pre-commit/pre-push hooks under flake-check-timeout pressure.
        '';
      };
      blockAttribution = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Block `git commit` whose message carries an AI-attribution LEAK
          signature (`Co-Authored-By:` trailer, `Generated with [Claude Code]`,
          `claude.ai/code`, the anthropic noreply address, or the 🤖 emoji).
          Deliberately does NOT match bare `Claude`/`Anthropic` — this repo's
          commit messages mention them constantly, so a brand matcher would
          false-positive on nearly every commit. Real incident: 11 public
          commits leaked Co-Authored-By trailers (memory
          project_ai_attribution_leak).
        '';
      };
      blockCommitOnMain = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Block `git commit`/`git push` when the current branch (from
          `git symbolic-ref --short HEAD` in the tool cwd) is `main` or
          `master`. Detached HEAD falls through to allow. Enforces the project
          CRITICAL "NEVER WORK ON MAIN OR MASTER" rule mechanically. Largest
          blast radius of the category (fires host-wide for every repo/account);
          throwaway-on-main repos use the bypass env var.

          Plan 056 P11.2 — this is a JUDGMENT gate: when an interactive
          controlling terminal is present it emits a structured
          permissionDecision:"ask" so the operator approves the commit
          in-the-moment (no relaunch needed), and falls back to a hard block
          when headless or when CLAUDE_HOOKS_NONINTERACTIVE=1 is set (burndown /
          any no-operator launcher). P11.3/P11.5 — the detection tolerates git
          global options, so `git -C DIR commit`/`git -c k=v commit` on main are
          caught (previously they slipped past). Every activation is recorded to
          $CLAUDE_GUARDRAIL_LOG (P11.6 observability).
        '';
      };
      blockAddForce = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Block `git add -f`/`--force` (respect .gitignore; never force-add).
        '';
      };
      blockAddSessionState = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Plan 057 T5 — block a `git add` that explicitly targets the
          per-worktree runtime dir `.session-state/` (or a path under it). Those
          files (`CONTINUE.md`, close-out marks) are per-worktree session state that
          must NEVER be committed; they are already gitignored machine-wide
          (`**/.session-state/`), so this is a SUSPENDER over that belt for the
          case a repo re-tracks plans (opting `user-plans/` back in) and a stray
          explicit add reaches under `.session-state/`. FALSE-POSITIVE analysis:
          fires only when the literal token `.session-state` appears as a path
          argument to `git add` (terminated by `/`, whitespace, or end); a normal
          `git add user-plans/...`, `git add -A`, `git add .`, or a path like
          `.session-state-notes.txt` (different terminator) is NOT blocked.
          Honors the uniform `CLAUDE_HOOKS_BYPASS` escape.
        '';
      };
      blockInternalTokens = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Plan 062 T5 — block a `git commit` to the PUBLIC nixcfg repo when the
          staged content or the commit message carries an internal-token class
          (corp domains, real internal IPs/FQDNs/emails, client/OEM codenames,
          internal Jira keys, internal build/board IDs). Forward guard that keeps
          the already-audited public surface clean; it fires BEFORE anything can
          reach the public remote (at commit time, which is earlier than push).

          SCOPED TWO WAYS so it is safe host-wide and across accounts:
          * PATTERNS ARE PRIVATE. `internalTokenPatterns` defaults to [] (empty),
            so in the public repo this hook is a NO-OP and ships NONE of the
            sensitive tokens itself (shipping them would re-leak exactly what the
            audit scrubbed). The real pattern list is the private SSOT supplied by
            nixcfg-work (plan 058 push-rule mirror), mirroring how RTK's binary is
            private while its hook is public.
          * REMOTE-SCOPED. Even with patterns loaded, the scan runs ONLY when the
            target repo has a remote matching `publicRemotePatterns` (the public
            nixcfg URL). So legitimate nixcfg-work commits (corp remote), where
            these identifiers are expected, are never blocked.
          Honors the uniform `CLAUDE_HOOKS_BYPASS` escape for approved exceptions.
        '';
      };
      internalTokenPatterns = mkOption {
        type = types.listOf types.str;
        default = [ ];
        example = [ "acmecorp\\.example" "WIDGET-[0-9]+" "PRODUCT_CODE_[A-Z]+" ];
        description = ''
          ERE alternatives (joined with `|`, matched case-insensitively) of the
          internal-token classes that `blockInternalTokens` refuses to let into a
          PUBLIC-nixcfg commit. DELIBERATELY EMPTY by default: this is the PRIVATE
          SSOT and must be set from the private nixcfg-work config (for whichever
          accounts edit public nixcfg), NEVER hard-coded here — putting the real
          tokens in this public module would re-expose them. Escape regex
          metacharacters with doubled backslashes in Nix (e.g. "corpdomain\\.example").
          Keep KEEP-listed codenames and known false-positives OUT of this list
          (plan 062 Groups D/E).
        '';
      };
      publicRemotePatterns = mkOption {
        type = types.listOf types.str;
        default = [ "github\\.com[:/]timblaktu/nixcfg(\\.git)?" ];
        description = ''
          ERE alternatives for the git remote URL(s) that `blockInternalTokens`
          treats as the PUBLIC surface to protect. The scan enforces only when the
          target repo has a remote matching one of these. Safe to be public (it is
          just the public repo's own URL). Not sensitive; override if the public
          remote differs.
        '';
      };
      blockSecretValues = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Block a `git commit` whose staged content (or the commit command string)
          carries a real credential VALUE — a token or key whose structural
          signature identifies it as an actual secret (see `secretValuePatterns`).
          Unlike blockInternalTokens (private patterns, remote-scoped to the public
          repo), real credentials are UNIVERSALLY unwanted in ANY repo on this
          host, so the guard fires on every `git commit` regardless of remote; its
          pattern list and allowlist are generic, publicly-documented provider
          token formats and are SAFE to ship publicly.

          VALUES ONLY. This guard deliberately does NOT match the NAME of a secret
          (a field label, or a `<word>-<year>` string): a name that merely
          describes or sits adjacent to a secret is not itself a secret, and
          name-matching is an unwinnable false-positive generator (it repeatedly
          blocked ordinary words like "compat" and dated doc anchors). Scanned
          CASE-SENSITIVELY — real tokens are case-exact. The personal ACCOUNT EMAIL
          is handled OUT of this module (caught by blockInternalTokens via
          nixcfg-work's private SSOT). Any hit also matching `secretValueAllowlist`
          is NOT blocked. Honors `CLAUDE_HOOKS_BYPASS`.
        '';
      };
      secretValuePatterns = mkOption {
        type = types.listOf types.str;
        default = [
          # GitHub (classic + oauth/user/server/refresh prefixes; fine-grained)
          "gh[oprsu]_[A-Za-z0-9]{36,}"
          "github_pat_[A-Za-z0-9_]{82,}"
          # GitLab routable token prefixes (PAT / runner / deploy / pipeline-trigger
          # / feed / oauth / CI-build / scoped / agent) + URL-embedded CI/push token
          "gl(pat|rt|dt|ptt|ft|oas|cbt|soat|agent)-[A-Za-z0-9_-]{20,}"
          "gitlab-ci-token:[A-Za-z0-9_-]{20,}@"
          # AWS access-key id (long-term AKIA + STS temporary ASIA)
          "(AKIA|ASIA)[0-9A-Z]{16}"
          # JFrog Artifactory API key
          "AKCp[A-Za-z0-9]{50,}"
          # Package-registry tokens (npm, PyPI)
          "npm_[A-Za-z0-9]{36}"
          "pypi-AgEI[A-Za-z0-9_-]{50,}"
          # age/SOPS PRIVATE key (the public age1 recipient is NOT a secret)
          "AGE-SECRET-KEY-1[0-9A-Z]{58}"
          # JWT: three base64url segments, a signed bearer token
          "eyJ[A-Za-z0-9_-]{10,}\\.eyJ[A-Za-z0-9_-]{10,}\\.[A-Za-z0-9_-]{10,}"
          # k3s cluster token
          "K10[0-9a-f]{64}::"
          # Cloud / SaaS API keys (Google, Slack, Anthropic, OpenAI)
          "AIza[0-9A-Za-z_-]{35}"
          "xox[baprs]-[A-Za-z0-9-]{10,}"
          "sk-ant-[A-Za-z0-9_-]{20,}"
          "sk-proj-[A-Za-z0-9_-]{20,}"
          # PEM private-key headers
          "BEGIN (RSA |DSA |EC |OPENSSH |PGP |ENCRYPTED )?PRIVATE KEY"
        ];
        description = ''
          ERE alternatives (joined with `|`, matched CASE-SENSITIVELY) of real
          credential-VALUE signatures `blockSecretValues` refuses to let into a
          commit: generic, publicly-documented provider token formats and PEM
          private-key headers. Case-SENSITIVE on purpose — real tokens are
          case-exact, so a case-INSENSITIVE scan matched random base64 runs in
          editor-payload blobs and blocked benign commits. These name nothing
          private (they are the same universal credential shapes a public
          secret-scanner ships) and are SAFE to ship publicly. nixcfg-work may
          append host-private extras. Any match that also hits `secretValueAllowlist`
          is NOT blocked.

          Intentionally NOT matched (committed BY DESIGN): the age PUBLIC recipient
          key (age1...), encrypted-at-rest blobs (`BEGIN AGE ENCRYPTED FILE`, IaC
          `secure:`/`encryptionsalt:` ciphertext), and SSH/Nix-cache PUBLIC keys.
          Do NOT add name/label patterns here — a secret's NAME is not a secret.
        '';
      };
      secretValueAllowlist = mkOption {
        type = types.listOf types.str;
        default = [
          "ghp_xxx"
          "ghp_test"
          "glpat-test"
          "AKIAIOSFODNN7EXAMPLE"
          "AKIAXXXX"
          # The AWS pattern extracts exactly 20 characters, so an entry longer
          # than that (the old AKIAIOSFODNN7TEST + EXAMPLE) can never match a hit.
          "AKIAIOSFODNN7TESTEXA"
          "xoxb-xxxx"
          "Placeholder_ghp_XXXX"
          "vm-test@nixos-test"
          "glpat-xxxx"
        ];
        description = ''
          ERE alternatives (matched case-insensitively) that EXEMPT an otherwise-
          matching hit from `blockSecretValues`: canonical placeholder token values
          (incl. AWS's own AKIAIOSFODNN7EXAMPLE) and the disposable
          `vm-test@nixos-test` PEM fixture in vm-tests.nix — so the guard does not
          false-positive on documentation or test scaffolding.
        '';
      };
    };

    # Plan 056 P4 — Class-A/B bash-safety interlock. Blocks with an instructive
    # message; NEVER auto-rewrites the command (the RTK rewrite experiment
    # silently corrupted output and was disabled host-wide — memory
    # rtk-grep-false-negative-disabled). Same PreToolUse Bash + jq-stdin + exit 2
    # + `CLAUDE_HOOKS_BYPASS` conventions as gitSafety.
    bashSafety = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Master switch for the bash-safety PreToolUse interlocks (Plan 056).
        '';
      };
      blockBareRm = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Block a bare `rm`/`mv` (no `-f`/`--force`) and ANY plain `cp` (even
          with `-f`, which does not cancel cp's `-i`; use `command cp -f`) in any
          `;`/`&&`/`||`/`|` segment of a Bash command. The user's shell aliases these to the
          interactive `-i` form, which HANGS in non-interactive tool subshells
          waiting for a prompt that never comes. The block message tells the
          model to re-run WITH `-f`; the command is NOT auto-rewritten (RTK
          lesson). Per-segment head-word test — `rmdir`, `git rm`, `xargs rm`,
          `sudo rm`, `find -exec rm` are NOT caught (their head word differs).
        '';
      };
      blockRgReplace = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Gate a `ripgrep` call that carries a bundled short-flag group containing
          `-r` (e.g. `-rn`/`-rln`/`-nr`), the grep-"recursive" reflex. In ripgrep
          `-r` is `--replace`, so such a command SILENTLY rewrites every match to a
          literal string and corrupts the search output (the "identifiers garbled to
          n" trap; memory ripgrep-r-replace-trap, upstream anthropics/claude-code
          #62016). ripgrep is already recursive by default. A lone `-r TEXT` and the
          explicit `--replace=` long form are legitimate and PASS. Judgment-gate: ASK
          when interactive, BLOCK headless; honors `CLAUDE_HOOKS_BYPASS`.
        '';
      };
      blockSharedRbind = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Block a recursive bind mount (`mount --rbind`, `mount -R`, `-o rbind`)
          unless the same command also cuts propagation (`--make-rslave`,
          `--make-rprivate`, `--make-slave`, `--make-private`) or runs inside
          `unshare`. systemd makes `/` and `/sys/fs/cgroup` SHARED, so an rbind
          copy joins the host mounts' peer groups and a later `umount -R` of the
          copy propagates back and unmounts the HOST's submounts. A chroot built
          with `mount --rbind /sys R/sys` + `umount -R` once removed the host's
          /sys/fs/cgroup; systemd then failed host-wide (memory
          wsl-system-switch-unmounted-cgroups). Honors `CLAUDE_HOOKS_BYPASS`.
        '';
      };
    };

    # Plan 056 P7 — secret-dump prevention interlocks. Mechanical enforcement of
    # the standing rule memory `never-dump-secrets-to-agent-context` (no
    # `rbw --full`/vault dumps/secret-env echoes into the transcript, context, or
    # files). Same PreToolUse Bash + jq-stdin + exit 2 + `CLAUDE_HOOKS_BYPASS`
    # conventions as gitSafety/bashSafety; safety-critical → default block. The
    # design is FP-aware (DUAL-USE): a piped `rbw get X | tool --password-stdin`
    # and a `$(rbw get X)` capture PASS; only forms that render a secret into the
    # transcript/context/a file block. See plan 056 "P7 design" for the full
    # false-positive analysis + the [DECISION] Tim 2026-09-13 block.
    secretSafety = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Master switch for the secret-dump prevention PreToolUse interlocks
          (Plan 056 P7). Each sub-rule below installs its blocking hook only when
          both this master switch AND the sub-toggle are true.
        '';
      };
      blockVaultDump = mkOption {
        type = types.bool;
        default = true;
        description = ''
          P7a — block `rbw` invocations that render vault contents into the agent
          context/files: `rbw --full`/`rbw get --full` (dumps every field incl.
          notes — the exact incident form) is blocked unconditionally; a
          retrieval `rbw get`/`rbw code` is blocked only when its output is NOT
          consumed by a pipe (`rbw get X | tool`) or a command substitution
          (`$(rbw get X)`/backticks) — i.e. bare display or a `> file` redirect.
          Dual-use `rbw get X | tool --password-stdin` PASSES. Management
          subcommands (`sync`/`lock`/`unlock`/`login`/`list`/`generate`) are
          untouched.
        '';
      };
      blockSecretEnvEcho = mkOption {
        type = types.bool;
        default = true;
        description = ''
          P7b — block `echo`/`printf` of a secret-shaped shell variable
          (`$NAME`/`''${NAME}` where NAME matches TOKEN/SECRET/PASSWORD/PASSPHRASE/
          API_KEY/ACCESS_KEY/PRIVATE_KEY/CREDENTIAL) and `printenv SECRETVAR`.
          Matching on the `$`-prefixed variable reference keeps false positives
          near-zero (literal text like "token refresh done" is not matched). The
          legitimate auth-token prefix `GH_TOKEN=$(gh auth token) git push` is a
          command-prefix assignment, NOT an echo, so it PASSES. Bare `env`/`set -x`
          are deliberately NOT blocked (too common in legit debugging).
        '';
      };
    };

    # Plan 056 P5 — session-workflow process-gates (the "hard process-gates"
    # research). Unlike gitSafety/bashSafety (safety-critical → default block),
    # these are WORKFLOW-discipline gates with softer predicates and real
    # ergonomic cost, so each sub-rule defaults OFF: P6 opts them in (warn-first)
    # after a trial. Both implemented sub-rules are PreToolUse Edit|MultiEdit|Write
    # hooks that inspect a plan-file status transition (`.tool_input.file_path`
    # under `user-plans/`, `.new_string`/`.content`/`.edits[].new_string`
    # vs `.old_string`/`.edits[].old_string`, all via jq-stdin) and `exit 2`
    # (continueOnError=false) to BLOCK, honoring the uniform `CLAUDE_HOOKS_BYPASS`
    # escape hatch. See plan 056 "P5 findings" for the full feasibility analysis.
    #
    # DELIBERATELY NOT IMPLEMENTED — P5b mandatory-handoff-before-stop: there is
    # NO blockable "session is ending" event (SessionEnd cannot block; Stop fires
    # per-turn), and a SessionEnd advisory-warn cannot change behavior (its stdout
    # goes to the debug log, invisible to Claude). [DECISION] Tim 2026-09-08:
    # keep handoff-before-stop SOFT — rely on CLAUDE.md discipline + the plan-044
    # SessionStart resume hook. (Full rationale in plan 056 "P5 findings" P5b.)
    planIntegrity = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Master switch for the Plan 056 P5 session-workflow process-gates.
          Each sub-rule below defaults OFF and installs its blocking hook only
          when both this master switch AND the sub-toggle are true.
        '';
      };
      requireSignoffBeforeComplete = mkOption {
        type = types.bool;
        default = true;
        description = ''
          P5a — block an Edit/MultiEdit/Write that flips a task in a
          `user-plans/*.md` file to `TASK:COMPLETE` (a net-new
          completion) UNLESS the `CLAUDE_TASK_SIGNOFF` env var is set. That var
          can only be set at `claude` LAUNCH time (verified 2026-09-08: a
          mid-session `export` in a Bash tool call is INVISIBLE to a later hook,
          because hooks fork from claude's launch env) — so the model cannot
          self-certify; only the operator can attest a Present/STOP review
          happened. Enforces memory `next-task-present-stop-artifact-gate`
          mechanically. Trade-off: session-global (green-lights every completion
          that session), not per-task.

          Default `true` since Plan 056 P6 ([DECISION] Tim 2026-09-09: enable
          both P5 gates as hard blocks). MODULE-GLOBAL CAVEAT: this fires for
          every account/consumer of this module, including the shared dev-team
          images (plan 052). Consumers who do NOT use the `/next-task`
          Present/STOP workflow should set this false in their own config, since
          it will otherwise block every plan-file `TASK:COMPLETE` edit unless
          `CLAUDE_TASK_SIGNOFF` was exported at launch.

          Plan 056 P11.2 — this is a JUDGMENT gate: with an interactive
          controlling terminal it emits permissionDecision:"ask" so the operator
          can approve the completion in-the-moment after a Present/STOP review;
          headless or CLAUDE_HOOKS_NONINTERACTIVE=1 (burndown) falls back to the
          hard block, preserving the launch-time `CLAUDE_TASK_SIGNOFF`
          attestation. Activations are logged to $CLAUDE_GUARDRAIL_LOG.
        '';
      };
      enforceStatusTransitions = mkOption {
        type = types.bool;
        default = true;
        description = ''
          P5c — block an Edit/MultiEdit/Write on a `user-plans/*.md` file
          that (a) skips `TASK:PENDING`→`TASK:COMPLETE` directly (mark
          IN_PROGRESS first) or (b) introduces a `TASK:COMPLETE` with no
          `(YYYY-MM-DD)` completion date. Pure textual predicates on the edit;
          enforces the transition SHAPE, not whether the DoD is truly met.

          Default `true` since Plan 056 P6 ([DECISION] Tim 2026-09-09: enable
          both P5 gates as hard blocks). Low false-positive surface (plan-file
          path + specific transition shapes). MODULE-GLOBAL: fires for every
          account/consumer; consumers who do not use the numbered-plan
          `TASK:` cursor can set this false.
        '';
      };
    };

    testing = {
      enable = mkEnableOption "test automation hooks";
      sourcePattern = mkOption {
        type = types.str;
        default = "src/.*\\\\.(py|js|ts)$";
        description = "Pattern for source files that trigger tests";
      };
      command = mkOption {
        type = types.str;
        default = "npm test 2>/dev/null || pytest 2>/dev/null || true";
        description = "Test command to run";
      };
    };

    logging = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Enable logging hooks";
      };
      logPath = mkOption {
        type = types.str;
        default = "$CLAUDE_CONFIG_DIR/logs/tool-usage.log";
        description = "Path to log file";
      };
      verbose = mkEnableOption "include tool inputs in logs";
    };

    notifications = {
      enable = mkEnableOption "notification hooks";
      matcher = mkOption {
        type = types.str;
        default = "";
        description = "Event matcher for notifications";
      };
      title = mkOption {
        type = types.str;
        default = "Claude Code";
        description = "Notification title";
      };
      message = mkOption {
        type = types.str;
        default = "Finished working in current project";
        description = "Notification message";
      };
    };

    development = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = "Enable development workflow hooks";
      };
      flakeCheck = mkOption {
        type = types.bool;
        default = true;
        description = "Run nix flake check after editing flake.nix";
      };
      autoFormat = mkOption {
        type = types.bool;
        default = true;
        description = "Auto-format files before editing";
      };
    };

    custom = mkOption {
      type = types.attrs;
      default = lib.genAttrs hookEvents (_: [ ]);
      description = ''
        Custom hook definitions. Keys are CC hook event names (see hookEvents
        list); each value is a list of hook groups ({matcher; hooks=[entry];}).
        Freeform attrs, so any entry type the schema accepts (command/http/
        mcp_tool/prompt/agent) and any per-entry field can be expressed
        directly. Merged LAST into the rendered hooks (Plan 046 T5 wired this
        through — previously defined but never serialized).
      '';
      example = lib.literalExpression ''
        {
          PreToolUse = [{
            matcher = "Bash";
            hooks = [{
              type = "http";
              url = "http://localhost:8080/pre-tool";
              "if" = "Bash(git *)";
            }];
          }];
        }
      '';
    };

    resume = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the SessionStart continuation hook (plans 044, 072, 074).
          On startup/resume/clear/compact it injects .session-state/CONTINUE.md
          with a computed header (age, commits since, branch change, stale
          flag), after any unread inbox notice. During the plan 074 crossover
          it also shows HANDOFF.md "## Next" when that file is newer than the
          CONTINUE.md close-out stamp. The PUSH half of a dual-channel design;
          /next-task reading CONTINUE.md is the PULL backstop.
        '';
      };
    };

    decisionCapture = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Capture the owner's AskUserQuestion answers (question, answer, notes)
          into the "## Decisions + why" section of
          .session-state/CONTINUE.md as they are made: a PostToolUse hook on
          AskUserQuestion plus a Stop-time sweep of the transcript tail for
          answers the PostToolUse missed. Idempotent per tool_use_id; never
          blocks; a file it creates carries a by=hook stamp, which never
          counts as a close-out. Also keeps the owner's last 5 typed prompts
          (UserPromptSubmit; slash commands and long pastes skipped, each cut
          to ~300 chars, timestamped) in the hook-owned "## Owner said
          (latest)" section, which `continue write` always preserves.
        '';
      };
    };

    # Plan 072 T3 - deterministic session capture (design 3a). Every piece is
    # a small script with a timeout and continueOnError; none can block.
    sessionCapture = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the session-capture hooks (plan 072). Sub-toggles select the
          individual pieces; all default on.
        '';
      };
      preCompactRubric = mkOption {
        type = types.bool;
        default = true;
        description = ''
          PreCompact hook that prints session-rubric.md to stdout, which Claude
          Code appends to the compaction instructions (manual and auto).
        '';
      };
      milestoneNudge = mkOption {
        type = types.bool;
        default = true;
        description = ''
          PostToolUse hook that, when an edit to a user-plans/*.md file marks a
          progress-table row or task heading TASK:COMPLETE, asks the model to
          update .session-state/CONTINUE.md (Now/Next) and note lessons
          (/closesess).
        '';
      };
    };

    # Deliver, don't point (deliver-check.sh). The user may read from the
    # phone app, where a path, file:// link or browser window shows nothing:
    # only SendUserFile reaches them. These hooks catch a doc the session
    # pointed at but never sent. Silent when nothing is missing.
    deliverCheck = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the deliver-check hooks. A "doc" is an existing local file
          ending .md/.html/.htm/.svg/.png/.jpg/.jpeg/.gif/.pdf named by an
          absolute path or file:// URI (not under /nix/store or a
          .session-state/ dir); before a question a bare or relative name
          that resolves (cwd, git root, user-plans/, files the session sent
          or wrote) counts too. Every deny/block is appended to
          ''${XDG_STATE_HOME:-~/.local/state}/claude-deliver-check/denies.log.
        '';
      };
      beforeAsk = mkOption {
        type = types.bool;
        default = true;
        description = ''
          PreToolUse hook on AskUserQuestion. Prose before a tool call reaches
          the user only as a one-line summary, so the question text must
          carry its context. Deny the question ONCE, with reason codes, when
          (a) it names a doc not sent with SendUserFile since the turn began
          or the last answered question; (b) it depends on docs but has no
          "Doc:" line or file:// link; (c) docs were sent but the call right
          before the question is not SendUserFile. The same question is never
          denied twice.
        '';
      };
      atStop = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Stop hook: block the end of a turn ONCE when the final message
          points at an unsent doc. Never blocks when stop_hook_active is set.
        '';
      };
    };

    # Open sent files locally (open-local.sh). SendUserFile reaches the phone;
    # on a desktop host the same files are also opened on this machine, so the
    # owner sees them on the PC without the model remembering a second step.
    openLocal = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          PostToolUse hook on SendUserFile: open each sent file that exists,
          is viewable (.md/.html/.htm/.svg/.png/.jpg/.jpeg/.gif/.pdf) and was
          not sent with display "attach", using the platform opener:
          edge-focus on WSL, open on macOS, xdg-open on a Linux desktop
          (DISPLAY/WAYLAND_DISPLAY), nothing elsewhere. Runtime knobs:
          CLAUDE_OPEN_LOCAL=0 disables it, CLAUDE_OPEN_LOCAL_CMD overrides
          the opener. Skipped under CLAUDE_BURNDOWN=1.
        '';
      };
    };

    # Plan 072 T7 - cross-session inbox bus, mid-session. SessionStart already
    # announces unread mail (resume hook part I); these make a RUNNING session
    # notice messages that arrive later. All worktrees, no per-worktree opt-in.
    inboxBus = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the mid-session inbox hooks (plan 072 T7). They scan
          <project>/.session-state/inbox/from-*/*.md (archive/ and README.md
          excluded) and react only to messages not yet surfaced in the
          current session.
        '';
      };
      stopCheck = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Stop hook that blocks the end of a turn ONCE per newly arrived
          unread message, with an INBOX reason telling the model to process
          it. Never blocks when stop_hook_active is set (no loops); a message
          the session leaves alone does not block again.
        '';
      };
      promptNote = mkOption {
        type = types.bool;
        default = true;
        description = ''
          UserPromptSubmit hook that adds a one-line INBOX note to the next
          prompt when new unread messages arrived since they were last
          surfaced in this session.
        '';
      };
    };

    # Plan 060 T6 — proactive low-disk SessionStart warning. Reuses the
    # disk-doctor skill's analyze.sh --quiet to read root-filesystem usage and,
    # when free space is below either threshold, injects a one-line
    # SessionStart additionalContext nudging the operator toward the
    # disk-doctor skill. Silent above threshold; continueOnError keeps it from
    # ever gating startup. Hooks are module-global (every enabled account).
    diskWarn = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the SessionStart low-disk warning hook (plan 060 T6). On
          startup/resume it runs the disk-doctor analyzer in --quiet mode and,
          when the root filesystem is at/above `thresholdPercent` used OR below
          `thresholdGiB` free, emits a one-shot warning as SessionStart
          additionalContext pointing at the `/disk-doctor` skill. Produces no
          output when disk is healthy and never blocks session start.
        '';
      };
      thresholdPercent = mkOption {
        type = types.ints.between 1 100;
        default = 90;
        description = ''
          Warn when the root filesystem is at or above this used-percent.
        '';
      };
      thresholdGiB = mkOption {
        type = types.ints.positive;
        default = 20;
        description = ''
          Warn when free space on the root filesystem is below this many GiB.
        '';
      };
    };

    # Plan 072 T4 - curate memory as it is written. A PreToolUse gate on the
    # memory INDEX (MEMORY.md) blocks the writes a script can judge with no
    # false positives (growth past budget, paragraph index lines, per-plan
    # status lines, whole-file overwrite); a PostToolUse advisory flags likely
    # duplicates/orphans when a new topic file is created (judgment stays with
    # the model); a SessionStart line surfaces an already-unhealthy index. All
    # three share one engine, memcheck.sh. Memory paths matched:
    # `*/projects/*/memory/*.md` and `*/shared-memory/*/*.md`.
    memoryCuration = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Master switch for the memory-curation hooks (plan 072 T4). Each rule
          below installs/activates only when both this switch and its own
          toggle are true. Hooks are module-global (every enabled account).
          Any blocked write can be forced with `CLAUDE_HOOKS_BYPASS=1` at
          claude launch.
        '';
      };
      indexMaxBytes = mkOption {
        type = types.ints.positive;
        default = 20480;
        description = ''
          Byte budget for a store's `MEMORY.md` index (soft target below the
          harness's ~25 KB read cap, past which entries are silently not loaded).
        '';
      };
      indexMaxLines = mkOption {
        type = types.ints.positive;
        default = 150;
        description = ''
          Line budget for `MEMORY.md` (soft target below the harness's 200-line
          read cap).
        '';
      };
      maxIndexLineChars = mkOption {
        type = types.ints.positive;
        default = 250;
        description = ''
          Maximum characters per `MEMORY.md` index line. The index is one short
          line per entry; detail belongs in the topic file.
        '';
      };
      blockOverBudget = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Block an Edit/MultiEdit/Write whose resulting `MEMORY.md` exceeds
          `indexMaxBytes` or `indexMaxLines` AND is larger than the current
          file. Shrinking edits are always allowed, so an index that is already
          over budget stays editable (that is how it gets curated). The message
          lists the 3 longest lines and any per-plan status lines as demotion
          candidates.
        '';
      };
      blockLongLines = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Block a write that INTRODUCES a `MEMORY.md` line longer than
          `maxIndexLineChars` (or grows an existing long line). Pre-existing
          long lines never block unrelated edits, and shortening one is allowed.
        '';
      };
      blockPerPlanStatus = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Block a write that introduces a per-plan status line into
          `MEMORY.md` (a plan number such as `Plan 057` / `plan-057` together
          with a status word: complete, done, landed, merged, next,
          in_progress, deployed). Plan status belongs in `user-plans/NNN-*.md`.
        '';
      };
      blockIndexOverwrite = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Block a whole-file `Write` onto an existing `MEMORY.md`. The store is
          shared across worktrees and accounts; Edit's old_string match acts as
          optimistic locking, an overwrite silently drops concurrent additions.
        '';
      };
      warnDuplicates = mkOption {
        type = types.bool;
        default = true;
        description = ''
          When a Write creates a new memory topic file, add a PostToolUse
          advisory (never blocks) naming existing topic files that share at
          least 2 rare keywords with it, asking the model to revise one of
          those instead or say why the new file is distinct.
        '';
      };
      warnOrphans = mkOption {
        type = types.bool;
        default = true;
        description = ''
          When a Write creates a new memory topic file that is not yet indexed
          in `MEMORY.md` nor `[[linked]]` from another topic file, add a
          PostToolUse reminder to index or link it.
        '';
      };
      sessionStartWarn = mkOption {
        type = types.bool;
        default = true;
        description = ''
          On session startup/resume/clear, inject one line of context when the
          current repo's `MEMORY.md` is over budget or has index lines over
          `maxIndexLineChars`. Silent when healthy; never blocks. Also carries
          the `startupBudget` total line when that is enabled.
        '';
      };
      # Plan 072 T14 - budget for the files Claude Code loads at EVERY session
      # start (Tier 1). memcheck.sh --startup reports them; SessionStart shows
      # the total; a PreToolUse advisory warns (never blocks) when an edit
      # grows a Tier 1 file and leaves its group over budget.
      startupBudget = {
        enable = mkOption {
          type = types.bool;
          default = true;
          description = ''
            Startup-context budget: a `startupContext:` line at every session
            start (requires `sessionStartWarn`) with the always-loaded total vs
            budget, and a PreToolUse Edit/Write warning when an edit grows a
            Tier 1 file (global CLAUDE.md template, project CLAUDE.md /
            CLAUDE.local.md, `.claude/rules` files without `paths:`,
            `MEMORY.md`) and leaves its group over budget. Warn-only.
          '';
        };
        globalKB = mkOption {
          type = types.ints.positive;
          default = 14;
          description = "Budget (KiB) for the global CLAUDE.md (measured on the generated file; the warning fires on its template source).";
        };
        projectKB = mkOption {
          type = types.ints.positive;
          default = 10;
          description = "Budget (KiB) for project CLAUDE.md + .claude/CLAUDE.md + CLAUDE.local.md (per directory; the report sums cwd and its ancestors).";
        };
        rulesKB = mkOption {
          type = types.ints.positive;
          default = 4;
          description = "Budget (KiB) for all `.claude/rules/**/*.md` files with no `paths:` frontmatter (they load at startup).";
        };
        memoryKB = mkOption {
          type = types.ints.positive;
          default = 10;
          description = "Soft budget (KiB) for `MEMORY.md`. The hard block stays at `indexMaxBytes`.";
        };
        totalKB = mkOption {
          type = types.ints.positive;
          default = 34;
          description = "Budget (KiB) for the sum of the four Tier 1 groups (~14.5k tokens at ~2.35 bytes/token).";
        };
        handoffKB = mkOption {
          type = types.ints.positive;
          default = 8;
          description = "Budget (KiB) for `.session-state/HANDOFF.md` (read on demand, not at startup): reported by `--startup` and WARNed by `claude-closeout check`.";
        };
        # Plan 072 T14 step 4 - lean plan shape (warn-only; `claude-closeout
        # shape` / `check` report it, the PreToolUse advisory warns when an
        # edit of user-plans/NNN-*.md makes it worse).
        planRowChars = mkOption {
          type = types.ints.positive;
          default = 400;
          description = "Budget (characters) for one open progress-table row of a user-plan (ID, short title, type, deps, status; notes go in the task block).";
        };
        planBannerKB = mkOption {
          type = types.ints.positive;
          default = 4;
          description = "Budget (KiB) for a plan's ACTIVE FOCUS / RESUME SCOPE banner (current state only; history goes to the plan archive).";
        };
        planTaskBlockKB = mkOption {
          type = types.ints.positive;
          default = 6;
          description = "Budget (KiB) for one open task block of a user-plan (current state, DoD, remaining; session history goes to the plan archive).";
        };
      };
    };

    # Plan 046 T11 — RTK-Tokensave (Rust Token Killer) integration.
    rtk = {
      enable = mkOption {
        type = types.bool;
        default = false;
        description = ''
          Enable the RTK-Tokensave `PreToolUse` `Bash` hook (`rtk hook claude`),
          which filters/rewrites shell-command output to cut tokens before it
          reaches the model. Wired declaratively (NOT via `rtk init -g`, which
          clobbers ~/.claude and conflicts with CLAUDE_CONFIG_DIR).

          NOTE: hooks are module-global (the same settings.json hooks block is
          deployed to every account), so enabling this applies the hook to ALL
          enabled accounts on the host. Intended to be turned on for the work
          host. The hook degrades to a pass-through no-op when `rtk` is absent
          (see `package`), so it is harmless on hosts without RTK installed.
        '';
      };

      package = mkOption {
        type = types.nullOr types.package;
        default = null;
        description = ''
          RTK binary package. When set, its `bin/rtk` is added to the Claude
          Code PATH and the hook delegates to it unconditionally. When null
          (default), `rtk` is resolved from PATH at hook time and the hook is a
          graceful pass-through no-op if it is not found (so a Bash call is
          never blocked). RTK lives in a credential-gated GitLab repo
          (`git.corp.example/ai/rtk-tokensave`); the work layer
          supplies the binary on PATH, hence the default leaves it unpackaged.
        '';
      };

      contextFile = mkOption {
        type = types.nullOr types.lines;
        default = ''
          # RTK-Tokensave

          This session uses RTK-Tokensave: a `PreToolUse` Bash hook
          (`rtk hook claude`) rewrites/filters the output of shell commands
          (git, cargo, pytest, docker, grep, and 100+ others) before it reaches
          the model, reducing token usage substantially. Command behavior is
          unchanged; only the captured output the model sees is condensed.

          (RTK's design and its private packaging live in the internal nixcfg-work repo.)
        '';
        description = ''
          Contents of `RTK.md`, deployed into each enabled account's config dir
          and referenced via `@RTK.md` from the generated `CLAUDE.md` (mirroring
          what `rtk init -g` would add) when `rtk.enable` is true. Set to null
          to deploy no context file. The default is a documented stub; the work
          layer can override it with RTK's canonical content.
        '';
      };
    };
  };

  # Plan 050 T5 (decision D9) — Claude Code as a declarative command-status SOURCE.
  # A program declares its event->state map in ITS OWN namespace; the module folds
  # that through the shared lib's mkProgramSource into its native hook mechanism
  # (mkHook/mergeHookSets below) and publishes a read-only introspection entry into
  # programs.tmux.commandStatus.sources.claude-code. Replaces the former
  # programs.claude-code.hooks.tmuxStatus.enable (which hard-coded the three
  # event->state mappings inline).
  # Auto-park: a session whose context passes the threshold closes out and parks.
  options.programs.claude-code.autoPark = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Close out a session when its context grows past `thresholdTokens` (or
        ends a turn within `stopMarginTokens` of it): the Stop hook, the
        in-turn tool hooks, or for an idle session the watcher (`autoClear`),
        ask Claude to finish or checkpoint the current step and run /closesess,
        which writes .session-state/CONTINUE.md and the close-out end mark. A
        turn that ends closed out shows the blue `parked` tmux marker. The
        watcher then types /clear and asks the cleared session to run the
        next-task skill, which resumes from CONTINUE.md. Nothing is compacted
        and the process never exits. Every turn re-sends the whole context, so
        frequent parking is the intended behaviour: lower the threshold freely,
        and do not add logic that delays parking.
        See docs/claude-code-autopark.md.
      '';
    };
    autoContinue = mkOption {
      type = types.bool;
      default = true;
      description = ''
        When a main-thread turn ends UNDER the stop margin, the Stop hook tells
        the session to keep working (next step or frontier task) instead of
        stopping, so it waits for the owner only when it needs guidance: it
        then asks with AskUserQuestion or ends on a gate sentinel line
        (ALL_TASKS_DONE, AWAITING_OWNER, USER_INPUT_REQUIRED, BLOCKING_FAILURE).
        Brakes: a declined/unanswered AskUserQuestion, a completed close-out,
        no tool call since the previous auto-continue, or 20 auto-continues
        since the owner's last prompt.
      '';
    };
    thresholdTokens = mkOption {
      type = types.ints.positive;
      default = 150000;
      description = ''
        Context size (input + cache read + cache creation tokens of the last
        assistant turn) at which a session is asked to park. Sessions often
        start near 75k once project context and /next-task are loaded, and
        /closesess itself uses context, so a 100k limit left room for only
        about one turn; 150k leaves several.
      '';
    };
    stopMarginTokens = mkOption {
      type = types.ints.unsigned;
      default = 25000;
      description = ''
        At the END of a turn, also ask the session to park once its context is
        within this many tokens of `thresholdTokens`: the next prompt would
        cross the threshold at once and leave room for nothing but /closesess
        (a close-out was seen to add ~25k tokens).
        Checks during a turn keep the full threshold. 0 disables the margin.
      '';
    };
    reaskStepTokens = mkOption {
      type = types.ints.positive;
      default = 20000;
      description = ''
        An ignored park request repeats once the context is this many tokens
        above its size at the previous request (not while /closesess is already
        running). The request is also checked mid-turn (PostToolUse, and before an
        AskUserQuestion dialog), not only at turn end. Runtime override of the
        threshold for RUNNING sessions: write the number to
        $XDG_RUNTIME_DIR/claude-autopark/threshold.
      '';
    };
    autoClear = {
      enable = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Run the auto-park watcher (Linux only), the systemd user service
          `claude-autopark`: every `intervalSeconds` it derives each tmux
          pane's state from the hooks' fact files and takes at most one step:
          a close-out ask over the session socket, `/clear` (only after a
          complete /closesess whose turn has ended, with no background task, no
          dialog and an input box empty for 30 s), then a socket ask to run the
          next-task skill (never once the owner has typed into the cleared
          session). No hook, API or model tool can run /clear (it is a
          keystroke command), so the watcher types `/clear`, and right after
          its own `/clear` also `/model` and `/effort` when `model` / `effort`
          differ from what the session last ran.
          A pane that does not move for 30 min is marked STUCK (red tmux
          marker). `claude-autopark status` shows every pane's state and why it
          waits. Log: $XDG_RUNTIME_DIR/claude-autopark/autoclear.log.
          Off: the owner types /clear and /next-task after a close-out.
          See docs/claude-code-autopark.md.
        '';
      };
      intervalSeconds = mkOption {
        type = types.ints.positive;
        default = 20;
        description = "Seconds between two passes of the auto-park watcher over all panes.";
      };
      model = mkOption {
        type = types.nullOr types.str;
        default = cfg.defaultModel;
        defaultText = lib.literalExpression "config.programs.claude-code.defaultModel";
        example = "claude-opus-5-5";
        description = ''
          Model every parked session runs after the watcher's own `/clear`:
          before the resume ask the watcher types `/model <this>` into the
          cleared session when its last reply ran a different model. An alias
          (`opus`, `sonnet`, ...) counts as matching any full id containing
          it; a full id (`claude-...`) must match exactly. Only after a
          `/clear` the watcher typed (never one you typed), one pane at a time,
          and a switch that fails or gets no reply in 15 s is skipped (the
          resume ask still follows). Null: never type /model. The value is
          global (one watcher serves every account); `switchAccounts` limits
          which accounts' panes are switched.
        '';
      };
      effort = mkOption {
        type = types.nullOr (types.enum [ "low" "medium" "high" "xhigh" ]);
        default = cfg.ux.effortLevel;
        defaultText = lib.literalExpression "config.programs.claude-code.ux.effortLevel";
        example = "high";
        description = ''
          Reasoning effort every parked session runs after the watcher's own
          `/clear`: the watcher types `/effort <this>` when the session's last
          reply ran a different effort, under the same rules as `model`.
          Null: never type /effort.
        '';
      };
      switchAccounts = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = lib.attrNames (lib.filterAttrs (_: a: a.enable && a.api.baseUrl == null) cfg.accounts);
        defaultText = lib.literalMD "the enabled accounts that use Anthropic's own API (`api.baseUrl` unset)";
        example = [ "max" "pro" ];
        description = ''
          Accounts whose parked sessions get the `model` / `effort` switch.
          A pane of any other account is cleared and resumed on the model it
          had. The default leaves out accounts behind a custom API endpoint,
          where an alias such as `opus` can map to a different model. Null:
          every account. The account is read from the session's transcript
          path (`.claude-<account>/projects/`).
        '';
      };
    };
  };

  options.programs.claude-code.tmuxStatus = {
    enable = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Drive the tmux per-pane command-status marker (@cmd_state; see
        programs.tmux.commandStatus) from Claude Code lifecycle events, so a tmux
        window running Claude shows its state at a glance. With the default
        `events` map: running/working (amber) on prompt submit, attention
        (magenta, blinking) on a Notification (Claude wants input or permission),
        and done (green) when it stops. done/attention are suppressed on the
        ACTIVE pane (you are already looking at it) so only background panes raise
        a marker. The hook is a no-op outside tmux, so it is harmless when Claude
        runs elsewhere. NOTE: hooks are module-global (deployed to every account).
      '';
    };
    events = mkOption {
      type = types.attrsOf types.str;
      default = {
        SessionStart = "clear";
        UserPromptSubmit = "running";
        Notification = "attention";
        Stop = "done";
        StopFailure = "done";
      };
      description = ''
        Map of Claude Code hook event name -> command-status target: one of the
        canonical states (programs.tmux.commandStatus.states:
        attention/error/running/done) OR the special `clear` target, which unsets
        the marker regardless of window focus. Each entry installs a CC hook that
        calls the shared `tmux-cmd-state` writer with the mapped target.

        The default map makes the CC source authoritative over the pane's marker
        for the whole session, so a `running` set by the shell's preexec when you
        launched `claude` (which the shell's precmd can never clear while claude
        holds the foreground) is retracted as soon as CC is idle:
          - SessionStart    -> clear    (CC is ready/idle; clears the launch-time amber)
          - UserPromptSubmit -> running (amber; a turn is in flight)
          - Notification    -> attention (magenta; Claude wants input/permission)
          - Stop            -> done      (green completion marker on background panes)
          - StopFailure     -> done      (a turn that ended abnormally still clears running)

        Overriding this is how you re-map or extend which CC events raise which
        marker without touching hook plumbing; an unknown target is a build-time
        error naming the offending event.
      '';
    };
  };

  # Plan 046 T5 — assemble hooks by CONCATENATING per-event lists across all
  # contributors. `_internal.hooks` is `types.attrs`, whose native merge is a
  # right-biased `//` that keeps only the LAST contributor's value for any
  # shared event key. Under the previous `mkMerge`, that silently dropped every
  # categorized hook except the last one to touch each event (e.g. security's
  # PreToolUse clobbered development's; logging's PostToolUse clobbered the
  # flake-check/auto-stage hooks). We therefore build the union explicitly with
  # `zipAttrsWith concatLists` and assign once, so every enabled category AND
  # user `custom` hooks coexist on the same event. Inner conditional hooks use
  # `lib.optional` (a list of 0|1) instead of list-embedded `mkIf` (which the
  # `types.attrs` merge would not have filtered).
  # Plan 072 T5: claude-closeout / claude-continuity-check / claude-memcheck on
  # PATH (the /closesess command depends on them; module-global like the hooks).
  config.home.packages = lib.mkIf cfg.enable (sessionToolPackages ++ lib.optional cfg.autoPark.enable autoparkCli);
  # The auto-park watcher service (see autoparkWatcherScript). One instance:
  # the unit, plus a flock on its state directory.
  config.systemd.user.services.claude-autopark = lib.mkIf (cfg.enable && autoparkWatcherOn) {
    Unit.Description = "Claude Code auto-park watcher (close-out ask, guarded /clear, resume)";
    Service = {
      ExecStart = "${autoparkWatcherScript} run";
      Restart = "always";
      RestartSec = 20;
      # tmux from the user's profile (see autoparkWatcherScript). A service
      # does not get the login session's TMUX_TMPDIR: with the home-manager
      # tmux secureSocket (the default) the server lives under
      # $XDG_RUNTIME_DIR (%t), and without this every tmux call fails with
      # "error connecting to /tmp/tmux-UID/default", so no input box ever
      # reads empty and no /clear is ever typed.
      Environment = [ "PATH=${config.home.profileDirectory}/bin:/etc/profiles/per-user/${config.home.username}/bin:/run/current-system/sw/bin:/usr/local/bin:/usr/bin:/bin" ]
        ++ lib.optional (config.programs.tmux.enable && config.programs.tmux.secureSocket) "TMUX_TMPDIR=%t";
    };
    Install.WantedBy = [ "default.target" ];
  };
  config.home.file = lib.mkIf cfg.enable (
    lib.optionalAttrs cfg.autoPark.enable
      {
        ${autoparkHookRelPath}.source = autoparkHookScript;
      }
    // lib.optionalAttrs cfg.hooks.resume.enable {
      ${resumeHookRelPath}.source = resumeHookScript;
    }
    // lib.optionalAttrs cfg.hooks.decisionCapture.enable {
      ${decisionHookRelPath}.source = decisionHookScript;
    }
  );

  config.programs.claude-code._internal.hooks =
    let
      mergeHookSets = lib.zipAttrsWith (_: lib.concatLists);

      developmentHooks = lib.optionalAttrs cfg.hooks.development.enable {
        # Auto-format files before editing
        PreToolUse = lib.optional cfg.hooks.development.autoFormat (mkHook {
          matcher = "Edit|Write|MultiEdit";
          command = ''
            # CC passes tool-call data as JSON on stdin; $1 is never set. Read
            # the target path from .tool_input.file_path so formatting actually
            # runs. `// empty` + trailing `exit 0` guarantee a clean exit (no
            # spurious non-blocking-error notice on non-file / non-match tools).
            file_path="$(${pkgs.jq}/bin/jq -r '.tool_input.file_path // empty' 2>/dev/null)"
            case "$file_path" in
              *.nix)   ${pkgs.nixpkgs-fmt}/bin/nixpkgs-fmt "$file_path" 2>/dev/null || true ;;
              *.py)    ${pkgs.black}/bin/black "$file_path" 2>/dev/null || true ;;
              *.rs)    ${pkgs.rustfmt}/bin/rustfmt "$file_path" 2>/dev/null || true ;;
              *.js|*.json) ${pkgs.prettier}/bin/prettier --write "$file_path" 2>/dev/null || true ;;
            esac
            exit 0
          '';
          continueOnError = true;
          timeout = 10;
        });

        PostToolUse =
          # Run flake check after editing flake.nix
          (lib.optional cfg.hooks.development.flakeCheck (mkHook {
            matcher = "Edit.*flake\\.nix|Write.*flake\\.nix";
            command = ''
              if [ -f flake.nix ]; then
                echo "🔍 Running nix flake check after flake.nix change..."
                ${pkgs.nix}/bin/nix flake check --no-build 2>/dev/null || {
                  echo "⚠️  Flake check failed - please review manually"
                  exit 0  # Don't fail the hook
                }
                echo "✅ Flake check passed"
              fi
            '';
            continueOnError = true;
            timeout = 30;
          }))
          # Auto-stage files in flake projects
          ++ (lib.optional cfg.hooks.git.autoStage (mkHook {
            matcher = "Edit|Write|MultiEdit";
            command = ''
              if [ -f flake.nix ] && [ -d .git ]; then
                # CC passes tool-call data as JSON on stdin; $1 is never set.
                file_path="$(${pkgs.jq}/bin/jq -r '.tool_input.file_path // empty' 2>/dev/null)"
                if [ -n "$file_path" ] && [ -f "$file_path" ]; then
                  ${pkgs.git}/bin/git add "$file_path" 2>/dev/null || true
                  echo "📁 Auto-staged: $file_path"
                fi
              fi
              exit 0
            '';
            continueOnError = true;
            timeout = 5;
          }));
      };

      securityHooks = lib.optionalAttrs cfg.hooks.security.enable {
        PreToolUse = [
          (mkHook {
            matcher = "Read|Edit|Write";
            command = ''
              # CC passes tool-call data as JSON on stdin; $1 is never set. Read
              # the real target path so the block actually fires (with $1 empty
              # this hook silently never matched). Exit 2 is the CC convention
              # that BLOCKS a PreToolUse call and feeds stderr back to the model;
              # the old `exit 1` was a bug — a non-blocking error that printed
              # "Access blocked" yet let the edit through. Plan 056 P11: adopt the
              # shared prelude (bypass + gr_log observability + four-part message).
              ${guardrailPrelude}
              file_path="$(${pkgs.jq}/bin/jq -r '.tool_input.file_path // empty' 2>/dev/null)"
              for pattern in ${toString cfg.hooks.security.blockedPatterns}; do
                if echo "$file_path" | ${pkgs.gnugrep}/bin/grep -qE "$pattern"; then
                  gr_block "security.blockedPattern" "🚫 security: refusing to touch '$file_path' — it matches the sensitive-file pattern '$pattern'. WHY: secrets/keys must never be read into or written from the agent context. TO PROCEED NOW: work with a non-sensitive file; if this is a false match, narrow programs.claude-code.hooks.security.blockedPatterns, or relaunch claude with CLAUDE_HOOKS_BYPASS=1. TO AVOID IN FUTURE: keep secrets out of the paths the agent operates on. See docs/claude-code-session-guardrails.md."
                fi
              done
              exit 0
            '';
            continueOnError = false;
            timeout = 5;
          })
        ];
      };

      # Plan 056 P4 — git-safety interlocks (Class A). Each sub-rule is a
      # PreToolUse Bash block: jq-stdin `.tool_input.command`, `exit 2` +
      # continueOnError=false, uniform `CLAUDE_HOOKS_BYPASS` escape hatch, Nix
      # store paths for every binary. `ifFilter` narrows blast radius but
      # correctness rests on the in-script grep (matcher="Bash" + discrimination)
      # since runtime honoring of the `"if"` predicate is unverified in-tree. All
      # four sub-rules union onto PreToolUse via lib.optional. See plan 056 "P3
      # design" for the per-rule false-positive analysis.
      gitSafetyHooks = lib.optionalAttrs cfg.hooks.gitSafety.enable {
        PreToolUse =
          # blockNoVerify — subsumes plan 017 I1. --no-verify on commit|push,
          # and -n/combined short forms on commit ONLY (on push -n=--dry-run).
          (lib.optional cfg.hooks.gitSafety.blockNoVerify (mkHook {
            matcher = "Bash";
            ifFilter = "Bash(git *)";
            command = ''
              ${guardrailPrelude}
              cmd="$(${pkgs.jq}/bin/jq -r '.tool_input.command // empty' 2>/dev/null)"
              [ -z "$cmd" ] && exit 0
              if printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qE 'git[[:space:]]+${gitGlobalOpts}(commit|push)\b[^;&|]*--no-verify'; then
                gr_block "gitSafety.blockNoVerify" "🚫 gitSafety: refusing 'git commit/push --no-verify'. WHY: it skips the pre-commit/pre-push hooks that keep the tree valid. TO PROCEED NOW: run the command without --no-verify; if a hook is genuinely broken, fix it at its source, or relaunch claude with CLAUDE_HOOKS_BYPASS=1 for a one-off. TO AVOID IN FUTURE: keep the hooks fast enough to run every time (plan 056 P11.4 removed the slow flake-check from pre-commit). See docs/claude-code-session-guardrails.md."
              fi
              # -n / combined short forms (e.g. -an) on git commit only.
              if printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qE 'git[[:space:]]+${gitGlobalOpts}commit\b[^;&|]*[[:space:]]-[a-zA-Z]*n'; then
                gr_block "gitSafety.blockNoVerify" "🚫 gitSafety: refusing '-n' (--no-verify) on git commit. WHY: it skips the pre-commit hooks that keep the tree valid. TO PROCEED NOW: drop -n and commit normally, or relaunch claude with CLAUDE_HOOKS_BYPASS=1. TO AVOID IN FUTURE: prefer long flags so intent is explicit and hooks always run. See docs/claude-code-session-guardrails.md."
              fi
              exit 0
            '';
            continueOnError = false;
            timeout = 5;
          }))
          # blockAttribution — leak-signature only (NOT bare brand words).
          ++ (lib.optional cfg.hooks.gitSafety.blockAttribution (mkHook {
            matcher = "Bash";
            ifFilter = "Bash(git commit*)";
            command = ''
              ${guardrailPrelude}
              cmd="$(${pkgs.jq}/bin/jq -r '.tool_input.command // empty' 2>/dev/null)"
              [ -z "$cmd" ] && exit 0
              # only intercept when a git command is present
              printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qE '(^|[;&|])[[:space:]]*git[[:space:]]' || exit 0
              if printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qiE 'co-authored-by:|generated with (\[)?claude|claude\.ai/code|noreply@anthropic\.com|🤖'; then
                gr_block "gitSafety.blockAttribution" "🚫 gitSafety: this commit carries an AI-attribution marker (Co-Authored-By / 'Generated with Claude' / claude.ai / anthropic noreply / 🤖). WHY: commits must appear solely human-authored — 11 public commits once leaked Co-Authored-By trailers and listed Claude as a repo contributor (memory project_ai_attribution_leak). TO PROCEED NOW: remove the trailer/boilerplate from the message and re-commit; for a deliberate meta-commit that quotes the marker, relaunch claude with CLAUDE_HOOKS_BYPASS=1. TO AVOID IN FUTURE: never add attribution trailers to commit messages. See docs/claude-code-session-guardrails.md."
              fi
              exit 0
            '';
            continueOnError = false;
            timeout = 5;
          }))
          # blockCommitOnMain — checks the branch of the directory the git command
          # TARGETS, not the session's launch cwd. Resolving the target dir is what
          # lets a cross-worktree commit (`cd DIR && git …` or `git -C DIR …`)
          # check DIR's branch; before this it always read the session cwd and
          # false-blocked commits into a feature-branch worktree from a main cwd.
          ++ (lib.optional cfg.hooks.gitSafety.blockCommitOnMain (mkHook {
            matcher = "Bash";
            ifFilter = "Bash(git *)";
            command = ''
              ${guardrailPrelude}
              cmd="$(${pkgs.jq}/bin/jq -r '.tool_input.command // empty' 2>/dev/null)"
              [ -z "$cmd" ] && exit 0
              printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qE 'git[[:space:]]+${gitGlobalOpts}(commit|push)\b' || exit 0
              # Resolve the directory the git command operates in, so the branch
              # test follows the command instead of the session cwd. Precedence:
              # `git -C DIR` (most explicit) > a leading `cd DIR` > the hook's cwd.
              # If DIR cannot be resolved, `git -C` fails and branch is empty →
              # fall through to allow (fail-open: never lock the operator out).
              dir="."
              cdarg="$(printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -oE '\bcd[[:space:]]+[^[:space:]&;|]+' | ${pkgs.coreutils}/bin/head -n1 | ${pkgs.gnused}/bin/sed -E 's/^cd[[:space:]]+//')"
              [ -n "$cdarg" ] && dir="$cdarg"
              carg="$(printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -oE 'git[[:space:]]+-C[[:space:]]+[^[:space:]&;|]+' | ${pkgs.coreutils}/bin/head -n1 | ${pkgs.gnused}/bin/sed -E 's/^git[[:space:]]+-C[[:space:]]+//')"
              [ -n "$carg" ] && dir="$carg"
              # strip surrounding quotes; expand a leading ~ (a quoted arg is not
              # tilde-expanded by the shell, so we do it explicitly).
              dir="$(printf '%s' "$dir" | ${pkgs.coreutils}/bin/tr -d "\"'" | ${pkgs.gnused}/bin/sed "s|^~|$HOME|")"
              branch="$(${pkgs.git}/bin/git -C "$dir" symbolic-ref --short HEAD 2>/dev/null)"
              case "$branch" in
                main|master)
                  gr_gate "gitSafety.blockCommitOnMain" "🚫 gitSafety: refusing a commit/push — the repo at '$dir' is on protected branch '$branch'. WHY: the NEVER-WORK-ON-MAIN rule. TO PROCEED NOW: approve at the prompt if this is intentional, OR switch that repo to a feature branch (git -C '$dir' switch -c my-feature), OR run the commit yourself via the ! prefix (which does not pass through this hook), OR relaunch claude with CLAUDE_HOOKS_BYPASS=1. TO AVOID IN FUTURE: launch the session from the worktree you intend to commit in. See docs/claude-code-session-guardrails.md." ;;
              esac
              exit 0
            '';
            continueOnError = false;
            timeout = 5;
          }))
          # blockAddForce — respect .gitignore; never force-add.
          ++ (lib.optional cfg.hooks.gitSafety.blockAddForce (mkHook {
            matcher = "Bash";
            ifFilter = "Bash(git add*)";
            command = ''
              ${guardrailPrelude}
              cmd="$(${pkgs.jq}/bin/jq -r '.tool_input.command // empty' 2>/dev/null)"
              [ -z "$cmd" ] && exit 0
              if printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qE 'git[[:space:]]+${gitGlobalOpts}add\b[^;&|]*([[:space:]]-[a-zA-Z]*f\b|[[:space:]]--force\b)'; then
                gr_block "gitSafety.blockAddForce" "🚫 gitSafety: refusing 'git add -f/--force'. WHY: it overrides .gitignore and can stage build output, secrets, or runtime state that must never be tracked. TO PROCEED NOW: stage only the intended paths (git add <path>); if a file is wrongly ignored, fix .gitignore instead, or relaunch claude with CLAUDE_HOOKS_BYPASS=1. TO AVOID IN FUTURE: never force-add — adjust .gitignore rather than overriding it. See docs/claude-code-session-guardrails.md."
              fi
              exit 0
            '';
            continueOnError = false;
            timeout = 5;
          }))
          # blockAddSessionState (Plan 057 T5) — never stage per-worktree runtime
          # state. Fires only when the literal token `.session-state` appears as a
          # path arg to `git add`, terminated by `/`, whitespace, or end-of-arg —
          # so `git add user-plans/...`, `git add -A`, `git add .`, and a path
          # like `.session-state-notes.txt` do NOT trip it. Suspender over the
          # machine-wide `**/.session-state/` gitignore belt.
          ++ (lib.optional cfg.hooks.gitSafety.blockAddSessionState (mkHook {
            matcher = "Bash";
            ifFilter = "Bash(git add*)";
            command = ''
              ${guardrailPrelude}
              cmd="$(${pkgs.jq}/bin/jq -r '.tool_input.command // empty' 2>/dev/null)"
              [ -z "$cmd" ] && exit 0
              # must be a `git add`, and its argument list must reference the
              # .session-state dir as a path token (terminated by / whitespace $).
              if printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qE 'git[[:space:]]+${gitGlobalOpts}add\b[^;&|]*(^|[[:space:]/])\.session-state(/|$|[[:space:]])'; then
                gr_block "gitSafety.blockAddSessionState" "🚫 gitSafety: refusing to stage '.session-state/'. WHY: it holds per-worktree session runtime state (CONTINUE.md, close-out marks) that must never be committed — it is gitignored machine-wide (memory keep-core-trim-ceremony-userplans / plan 057). TO PROCEED NOW: stage only the intended paths (e.g. git add user-plans/<plan>.md); if you truly must track a file here, relaunch claude with CLAUDE_HOOKS_BYPASS=1. TO AVOID IN FUTURE: never add .session-state — it is per-worktree, not shared. See docs/claude-code-session-guardrails.md."
              fi
              exit 0
            '';
            continueOnError = false;
            timeout = 5;
          }))
          # blockInternalTokens (Plan 062 T5) — forward guard: refuse a commit to
          # the PUBLIC nixcfg repo that carries an internal-token class. Patterns
          # are the PRIVATE SSOT (empty here; set from nixcfg-work), and the scan
          # runs only when the target repo's remote is the public nixcfg — so it is
          # a no-op in public-with-no-patterns and silent in nixcfg-work.
          ++ (lib.optional cfg.hooks.gitSafety.blockInternalTokens (mkHook {
            matcher = "Bash";
            ifFilter = "Bash(git *)";
            command = ''
              ${guardrailPrelude}
              cmd="$(${pkgs.jq}/bin/jq -r '.tool_input.command // empty' 2>/dev/null)"
              [ -z "$cmd" ] && exit 0
              printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qE 'git[[:space:]]+${gitGlobalOpts}commit\b' || exit 0
              # private SSOT pattern list — empty in public nixcfg => no-op.
              pats='${lib.concatStringsSep "|" cfg.hooks.gitSafety.internalTokenPatterns}'
              [ -z "$pats" ] && exit 0
              # resolve the dir the git command targets (git -C DIR > leading cd DIR > cwd).
              dir="."
              cdarg="$(printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -oE '\bcd[[:space:]]+[^[:space:]&;|]+' | ${pkgs.coreutils}/bin/head -n1 | ${pkgs.gnused}/bin/sed -E 's/^cd[[:space:]]+//')"
              [ -n "$cdarg" ] && dir="$cdarg"
              carg="$(printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -oE 'git[[:space:]]+-C[[:space:]]+[^[:space:]&;|]+' | ${pkgs.coreutils}/bin/head -n1 | ${pkgs.gnused}/bin/sed -E 's/^git[[:space:]]+-C[[:space:]]+//')"
              [ -n "$carg" ] && dir="$carg"
              dir="$(printf '%s' "$dir" | ${pkgs.coreutils}/bin/tr -d "\"'" | ${pkgs.gnused}/bin/sed "s|^~|$HOME|")"
              # enforce ONLY for the public nixcfg remote (leave nixcfg-work etc. alone).
              pubre='${lib.concatStringsSep "|" cfg.hooks.gitSafety.publicRemotePatterns}'
              ${pkgs.git}/bin/git -C "$dir" remote -v 2>/dev/null | ${pkgs.gnugrep}/bin/grep -qE "$pubre" || exit 0
              # scan staged content + the commit command string (catches -m tokens).
              hit="$( { ${pkgs.git}/bin/git -C "$dir" diff --cached 2>/dev/null; printf '%s' "$cmd"; } | ${pkgs.gnugrep}/bin/grep -oiE "$pats" | ${pkgs.coreutils}/bin/head -n1 )"
              if [ -n "$hit" ]; then
                gr_block "gitSafety.blockInternalTokens" "🚫 gitSafety: refusing this commit to the PUBLIC nixcfg repo — staged content or the message contains an internal-token class (matched '$hit'). WHY: internal identifiers (corp domains, real IPs/FQDNs/emails, client/OEM codenames, internal Jira keys, build/board IDs) must never reach the public remote; they belong only in the private nixcfg-work (plan 062 audit). TO PROCEED NOW: genericize the token to a placeholder (see plan 062 dispositions + the guide) and re-commit; for an approved exception, relaunch claude with CLAUDE_HOOKS_BYPASS=1. TO AVOID IN FUTURE: keep internal identifiers out of public files — the private pattern SSOT lives in nixcfg-work (plan 058 push-rule mirror). See docs/claude-code-session-guardrails.md."
              fi
              exit 0
            '';
            continueOnError = false;
            timeout = 5;
          }))

          # blockSecretValues — forward guard: refuse a commit whose staged content
          # or command string carries a real credential VALUE (a token/key whose
          # structural signature identifies an actual secret). Fires on every
          # `git commit` regardless of remote (real credentials are universally
          # unwanted); patterns + allowlist are generic publicly-documented provider
          # formats. VALUES ONLY — a secret's NAME is not a secret, and name-matching
          # is an unwinnable false-positive generator (removed). The personal account
          # email is NOT matched here — it is caught by blockInternalTokens via
          # nixcfg-work's private SSOT.
          ++ (lib.optional cfg.hooks.gitSafety.blockSecretValues (mkHook {
            matcher = "Bash";
            ifFilter = "Bash(git *)";
            command = ''
              ${guardrailPrelude}
              cmd="$(${pkgs.jq}/bin/jq -r '.tool_input.command // empty' 2>/dev/null)"
              [ -z "$cmd" ] && exit 0
              printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qE 'git[[:space:]]+${gitGlobalOpts}commit\b' || exit 0
              # Credential VALUE classes, scanned CASE-SENSITIVELY (real tokens are
              # case-exact; a case-insensitive scan matched random base64 in editor
              # payload blobs and blocked benign commits — see option docs).
              vpats='${lib.concatStringsSep "|" cfg.hooks.gitSafety.secretValuePatterns}'
              [ -z "$vpats" ] && exit 0
              allow='${lib.concatStringsSep "|" cfg.hooks.gitSafety.secretValueAllowlist}'
              # resolve the dir the git command targets (git -C DIR > leading cd DIR > cwd).
              dir="."
              cdarg="$(printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -oE '\bcd[[:space:]]+[^[:space:]&;|]+' | ${pkgs.coreutils}/bin/head -n1 | ${pkgs.gnused}/bin/sed -E 's/^cd[[:space:]]+//')"
              [ -n "$cdarg" ] && dir="$cdarg"
              carg="$(printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -oE 'git[[:space:]]+-C[[:space:]]+[^[:space:]&;|]+' | ${pkgs.coreutils}/bin/head -n1 | ${pkgs.gnused}/bin/sed -E 's/^git[[:space:]]+-C[[:space:]]+//')"
              [ -n "$carg" ] && dir="$carg"
              dir="$(printf '%s' "$dir" | ${pkgs.coreutils}/bin/tr -d "\"'" | ${pkgs.gnused}/bin/sed "s|^~|$HOME|")"
              # scan staged content + the commit command string; drop allowlisted hits.
              blob="$( { ${pkgs.git}/bin/git -C "$dir" diff --cached 2>/dev/null; printf '%s' "$cmd"; } )"
              hit="$(printf '%s' "$blob" | ${pkgs.gnugrep}/bin/grep -oE "$vpats" | ${pkgs.gnugrep}/bin/grep -viE "$allow" | ${pkgs.coreutils}/bin/head -n1)"
              # PEM fixture exemption: a PRIVATE KEY header is allowlisted when a
              # known disposable-fixture marker co-occurs in the same staged blob
              # (the vm-test@nixos-test key in vm-tests.nix). Re-scan excluding PEM.
              if printf '%s' "$hit" | ${pkgs.gnugrep}/bin/grep -qiE 'PRIVATE KEY' && printf '%s' "$blob" | ${pkgs.gnugrep}/bin/grep -qiE "$allow"; then
                hit="$(printf '%s' "$blob" | ${pkgs.gnugrep}/bin/grep -oE "$vpats" | ${pkgs.gnugrep}/bin/grep -viE "$allow" | ${pkgs.gnugrep}/bin/grep -viE 'PRIVATE KEY' | ${pkgs.coreutils}/bin/head -n1)"
              fi
              if [ -n "$hit" ]; then
                gr_block "gitSafety.blockSecretValues" "🚫 gitSafety: refusing this commit — staged content or the message contains a real credential VALUE (matched '$hit'). WHY: real tokens/keys must never be committed to ANY repo. TO PROCEED NOW: remove the real value and re-commit (keep tokens in a secret store); if this is a canonical placeholder or test fixture, add it to programs.claude-code.hooks.gitSafety.secretValueAllowlist, or relaunch claude with CLAUDE_HOOKS_BYPASS=1. TO AVOID IN FUTURE: never put real credentials in tracked files. See docs/claude-code-session-guardrails.md."
              fi
              exit 0
            '';
            continueOnError = false;
            timeout = 5;
          }));
      };

      # Plan 056 P4 — bash-safety interlock (Class A/B). Block-with-message,
      # NEVER rewrite (RTK lesson). Per-segment head-word test so a force flag in
      # one segment cannot mask a bare rm/cp/mv in another. POSIX-only (no
      # bashisms): split on shell separators via `tr`, iterate in a `{ … }` group
      # whose exit status the parent re-raises (avoids the `cmd | while` subshell
      # gotcha where an inner `exit 2` cannot terminate the parent).
      bashSafetyHooks = lib.optionalAttrs cfg.hooks.bashSafety.enable {
        PreToolUse = lib.optional cfg.hooks.bashSafety.blockBareRm
          (mkHook {
            matcher = "Bash";
            command = ''
              ${guardrailPrelude}
              cmd="$(${pkgs.jq}/bin/jq -r '.tool_input.command // empty' 2>/dev/null)"
              [ -z "$cmd" ] && exit 0
              # Split on ; & | (single chars — this also breaks && and || into
              # empty-plus-real segments, which is harmless). Examine each segment
              # independently. The trailing \n is REQUIRED: without it `read` drops
              # the final (only) segment of a separator-less command like `rm foo`.
              printf '%s\n' "$cmd" | ${pkgs.coreutils}/bin/tr ';&|' '\n' | {
                while IFS= read -r seg; do
                  # first whitespace-delimited word of the segment
                  # shellcheck disable=SC2086
                  set -- $seg
                  head=$1
                  case "$head" in
                    cp)
                      # `cp -f` does NOT cancel the alias's -i (GNU cp: -f only
                      # retries an unopenable destination), so `cp -f a b` onto an
                      # existing b still prompts, reads EOF and exits 1 without
                      # copying (verified 2026-12-06). Only bypassing the alias
                      # works: `command cp -f` (head word `command`) passes.
                      gr_block "bashSafety.blockBareRm" "🚫 bashSafety: plain 'cp' detected. WHY: your shell aliases cp to 'cp -i', and -f does NOT cancel -i for cp: onto an existing file it prompts, reads EOF and exits 1 WITHOUT copying. TO PROCEED NOW: re-run as 'command cp -f ...' (bypasses the alias); if this is a false positive, relaunch claude with CLAUDE_HOOKS_BYPASS=1. TO AVOID IN FUTURE: always write 'command cp -f' in tool commands (rm -f and mv -f are fine). See docs/claude-code-session-guardrails.md."
                      ;;
                    rm|mv)
                      forced=0
                      for tok in "$@"; do
                        case "$tok" in
                          --force|-*f*) forced=1 ;;
                        esac
                      done
                      if [ "$forced" -eq 0 ]; then
                        gr_block "bashSafety.blockBareRm" "🚫 bashSafety: bare '$head' detected (no -f). WHY: your shell aliases rm/cp/mv to the interactive -i form, which HANGS in a non-interactive tool shell waiting for a prompt that never comes. TO PROCEED NOW: re-run WITH -f (e.g. $head -f ...) — it is NOT auto-rewritten by design (RTK lesson); if this is a false positive, relaunch claude with CLAUDE_HOOKS_BYPASS=1. TO AVOID IN FUTURE: always pass -f to rm/mv in tool commands (for cp use 'command cp -f'). See docs/claude-code-session-guardrails.md."
                      fi
                      ;;
                  esac
                done
                exit 0
              }
              status=$?
              [ "$status" -eq 2 ] && exit 2
              exit 0
            '';
            continueOnError = false;
            timeout = 5;
          })
        ++ lib.optional cfg.hooks.bashSafety.blockRgReplace (mkHook {
          matcher = "Bash";
          command = ''
            ${guardrailPrelude}
            cmd="$(${pkgs.jq}/bin/jq -r '.tool_input.command // empty' 2>/dev/null)"
            [ -z "$cmd" ] && exit 0
            # ripgrep -r is --replace, NOT grep's recursive. A bundled short group
            # containing r (-rn/-rln/-nr/...) consumes the trailing chars (or the
            # next arg) as the replacement and SILENTLY rewrites every match in the
            # output, giving corrupted search results the model then misattributes
            # (memory ripgrep-r-replace-trap; upstream anthropics/claude-code #62016).
            # ripgrep is already recursive by default. Flag only a bundled -r group
            # among the rg invocation's OWN arguments (not jq -r / sort -rn in the
            # same pipeline, not quoted or heredoc text); a lone "-r TEXT" and the
            # explicit "--replace=" long form are legitimate and PASS.
            if printf '%s' "$cmd" | ${rgReplaceCheckScript}; then
              gr_gate "bashSafety.blockRgReplace" "🚫 bashSafety: rg called with a bundled -r flag (e.g. -rn/-rln/-nr). WHY: in ripgrep -r is --replace (NOT grep's recursive), so it SILENTLY replaces every match with a literal string and corrupts the search output - the exact identifiers-garbled-to-n trap; ripgrep is already recursive by default. TO PROCEED NOW: drop the -r and use 'rg -n PATTERN' or plain 'rg'; if you truly meant to substitute matches, write it explicitly as 'rg --replace=TEXT'. If this is intended or a false positive, approve this prompt or relaunch claude with CLAUDE_HOOKS_BYPASS=1. TO AVOID IN FUTURE: never pass -r/-rn to rg for recursion. See docs/claude-code-session-guardrails.md."
            fi
            exit 0
          '';
          continueOnError = false;
          timeout = 5;
        })
        ++ lib.optional cfg.hooks.bashSafety.blockSharedRbind (mkHook {
          matcher = "Bash";
          command = ''
            ${guardrailPrelude}
            cmd="$(${pkgs.jq}/bin/jq -r '.tool_input.command // empty' 2>/dev/null)"
            [ -z "$cmd" ] && exit 0
            # A recursive bind mount of a SHARED source (systemd's default for /
            # and /sys/fs/cgroup) joins the host mounts' peer groups; a later
            # `umount -R` of the copy propagates back and unmounts the host's
            # submounts (memory wsl-system-switch-unmounted-cgroups). Flag a
            # `mount` invocation carrying --rbind, a short group with R (-R), or
            # an -o list containing rbind, unless the same command also cuts
            # propagation (--make-r?slave / --make-r?private) or uses unshare.
            if printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -Eq '(^|[[:space:];&|/])mount[[:space:]]' \
              && printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -Eq '(^|[[:space:]])(--rbind|-[a-zA-Z]*R[a-zA-Z]*|-o[[:space:]]*[^[:space:]]*rbind)([[:space:]]|$)' \
              && ! printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -Eq -- '--make-r?(slave|private)|(^|[[:space:];&|/])unshare[[:space:]]'; then
              gr_block "bashSafety.blockSharedRbind" "🚫 bashSafety: recursive bind mount (--rbind / -R / -o rbind) without cutting mount propagation. WHY: / and /sys/fs/cgroup are SHARED mounts here, so the rbind copy joins the host's peer groups and a later 'umount -R' of it unmounts the HOST's submounts (a chroot doing exactly this once removed /sys/fs/cgroup and took systemd + nix down host-wide). TO PROCEED NOW: in the SAME command follow the rbind with 'mount --make-rslave DST' (e.g. mount --rbind /sys R/sys && mount --make-rslave R/sys), or run the whole setup inside 'unshare -m --propagation private ...'; for a deliberate exception relaunch claude with CLAUDE_HOOKS_BYPASS=1. TO AVOID IN FUTURE: never rbind /sys, /dev, /proc or / without --make-rslave. See docs/claude-code-session-guardrails.md."
            fi
            exit 0
          '';
          continueOnError = false;
          timeout = 5;
        });
      };

      # Plan 056 P7 — secret-dump prevention interlocks. PreToolUse Bash hooks,
      # jq-stdin `.tool_input.command`, exit 2 + continueOnError=false, uniform
      # `CLAUDE_HOOKS_BYPASS` escape. FP-aware (dual-use): a piped/`$(...)`-captured
      # `rbw get` and a `GH_TOKEN=$(gh auth token) git push` prefix PASS; only forms
      # that render a secret into the transcript/context/a file block.
      secretSafetyHooks = lib.optionalAttrs cfg.hooks.secretSafety.enable {
        PreToolUse =
          # blockVaultDump (P7a) — rbw --full always; unpiped/uncaptured rbw get|code.
          (lib.optional cfg.hooks.secretSafety.blockVaultDump (mkHook {
            matcher = "Bash";
            ifFilter = "Bash(rbw *)";
            command = ''
              ${guardrailPrelude}
              cmd="$(${pkgs.jq}/bin/jq -r '.tool_input.command // empty' 2>/dev/null)"
              [ -z "$cmd" ] && exit 0
              # only intercept rbw commands (word boundary handles $(rbw…/`rbw…/; rbw…)
              printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qE '(^|[^[:alnum:]_])rbw([[:space:]]|$)' || exit 0
              # --full dumps every field (incl. notes) — blocked unconditionally
              if printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qE '(^|[[:space:]])--full([[:space:]]|=|$)'; then
                gr_block "secretSafety.blockVaultDump" "🚫 secretSafety: 'rbw --full' dumps every field (including notes) into the agent context. WHY: vault contents must never reach the transcript/context/files (memory never-dump-secrets-to-agent-context). TO PROCEED NOW: retrieve one field and pipe it straight to the consumer — rbw get NAME | tool --password-stdin; relaunch claude with CLAUDE_HOOKS_BYPASS=1 only if unavoidable. TO AVOID IN FUTURE: never render secrets; always pipe or capture them. See docs/claude-code-session-guardrails.md."
              fi
              # retrieval subcommands that emit secret material
              if printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qE 'rbw[[:space:]]+(get|code)\b'; then
                # ALLOW when consumed: piped to a command, or captured via $(...)/backticks
                printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qE 'rbw[[:space:]]+(get|code)\b[^|]*[|]' && exit 0
                printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qE '[$]\([^)]*rbw[[:space:]]+(get|code)\b' && exit 0
                printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qE '`[^`]*rbw[[:space:]]+(get|code)\b' && exit 0
                gr_block "secretSafety.blockVaultDump" "🚫 secretSafety: unpiped 'rbw get/code' prints the secret into the agent context (or into a file via '>'). WHY: secrets must never be rendered to the transcript/context/files (memory never-dump-secrets-to-agent-context). TO PROCEED NOW: pipe it to the consumer — rbw get NAME | tool --password-stdin — or capture it with \$(rbw get NAME); relaunch claude with CLAUDE_HOOKS_BYPASS=1 to override. TO AVOID IN FUTURE: always consume rbw output via a pipe or command-substitution. See docs/claude-code-session-guardrails.md."
              fi
              exit 0
            '';
            continueOnError = false;
            timeout = 5;
          }))
          # blockSecretEnvEcho (P7b) — echo/printf of $SECRETVAR, printenv SECRETVAR.
          ++ (lib.optional cfg.hooks.secretSafety.blockSecretEnvEcho (mkHook {
            matcher = "Bash";
            command = ''
              ${guardrailPrelude}
              cmd="$(${pkgs.jq}/bin/jq -r '.tool_input.command // empty' 2>/dev/null)"
              [ -z "$cmd" ] && exit 0
              SECRE='(TOKEN|SECRET|PASSWORD|PASSWD|PASSPHRASE|API[_-]?KEY|ACCESS[_-]?KEY|PRIVATE[_-]?KEY|CREDENTIAL)'
              # echo/printf referencing $SECRETVAR or ''${SECRETVAR}
              if printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qiE '(^|[;&|[:space:]])(echo|printf)\b[^;&|]*[$][{]?[A-Za-z_]*'"$SECRE"; then
                gr_block "secretSafety.blockSecretEnvEcho" "🚫 secretSafety: echo/printf of a secret-shaped variable leaks its value into the agent context. WHY: secrets must never be rendered to the transcript/context (memory never-dump-secrets-to-agent-context). TO PROCEED NOW: pass it straight to the consumer instead of echoing it (e.g. GH_TOKEN=\$(gh auth token) git push); relaunch claude with CLAUDE_HOOKS_BYPASS=1 to override. TO AVOID IN FUTURE: never echo secret-shaped variables. See docs/claude-code-session-guardrails.md."
              fi
              # printenv NAME where NAME is secret-shaped
              if printf '%s' "$cmd" | ${pkgs.gnugrep}/bin/grep -qiE '(^|[;&|[:space:]])printenv\b[^;&|]*[A-Za-z_]*'"$SECRE"; then
                gr_block "secretSafety.blockSecretEnvEcho" "🚫 secretSafety: printenv of a secret-shaped variable leaks its value into the agent context. WHY: secrets must never be rendered to the transcript/context (memory never-dump-secrets-to-agent-context). TO PROCEED NOW: reference the variable directly in the consuming command instead of printing it; relaunch claude with CLAUDE_HOOKS_BYPASS=1 to override. TO AVOID IN FUTURE: never printenv secret-shaped variables. See docs/claude-code-session-guardrails.md."
              fi
              exit 0
            '';
            continueOnError = false;
            timeout = 5;
          }));
      };

      # Plan 056 P5 — session-workflow process-gates. Both sub-rules are
      # PreToolUse Edit|MultiEdit|Write hooks that gate a plan-file status
      # transition. The jq expression normalises across the three tool shapes:
      # new text = .new_string (Edit) // .content (Write) // .edits[].new_string
      # (MultiEdit); old text = .old_string // .edits[].old_string. "Net-new
      # completion" = new has MORE TASK:COMPLETE lines than old (so re-writing an
      # already-complete row does not trip the gate). Default OFF (P6 opts in).
      #
      # Plan 072 T4 - status tokens are counted ONLY on progress-table rows
      # (lines starting with `|`) and task headings (`#`), so a design doc that
      # merely MENTIONS the TASK:COMPLETE token in prose is not mistaken for a
      # completion. Edit/MultiEdit fragments can start mid-line, so each one is
      # prefixed with the start of its line from the current file (the text
      # between the previous newline and old_string) before classification.
      planIntegrityRows = ''
        [ -f "$fp" ] && __pi_cur="$fp" || __pi_cur=/dev/null
        __pi_def='def pre($o): if ($o // "") == "" then "" else ($cur | split($o)) as $p | if ($p | length) > 1 then ($p[0] | split("\n") | last) else "" end end;'
        new="$(printf '%s' "$input" | ${pkgs.jq}/bin/jq -r --rawfile cur "$__pi_cur" "$__pi_def"' [(.tool_input.content // empty), (.tool_input | select(has("old_string")) | pre(.old_string) + (.new_string // "")), (.tool_input.edits[]? | pre(.old_string) + (.new_string // ""))] | join("\n")' 2>/dev/null | ${pkgs.gnugrep}/bin/grep -E '^[[:space:]]*[|#]')"
        old="$(printf '%s' "$input" | ${pkgs.jq}/bin/jq -r --rawfile cur "$__pi_cur" "$__pi_def"' [(.tool_input | select(has("old_string")) | pre(.old_string) + (.old_string // "")), (.tool_input.edits[]? | pre(.old_string) + (.old_string // ""))] | join("\n")' 2>/dev/null | ${pkgs.gnugrep}/bin/grep -E '^[[:space:]]*[|#]')"
      '';
      planIntegrityHooks = lib.optionalAttrs cfg.hooks.planIntegrity.enable {
        PreToolUse =
          # requireSignoffBeforeComplete (P5a) — CLAUDE_TASK_SIGNOFF attestation.
          (lib.optional cfg.hooks.planIntegrity.requireSignoffBeforeComplete (mkHook {
            matcher = "Edit|MultiEdit|Write";
            command = ''
              ${guardrailPrelude}
              # Read stdin ONCE — jq is invoked 3x below and each read would
              # otherwise drain the pipe, leaving later reads empty.
              input="$(cat)"
              fp="$(printf '%s' "$input" | ${pkgs.jq}/bin/jq -r '.tool_input.file_path // empty' 2>/dev/null)"
              case "$fp" in */user-plans/*.md) ;; *) exit 0 ;; esac
              ${planIntegrityRows}
              cn="$(printf '%s' "$new" | ${pkgs.gnugrep}/bin/grep -c 'TASK:COMPLETE')"
              co="$(printf '%s' "$old" | ${pkgs.gnugrep}/bin/grep -c 'TASK:COMPLETE')"
              [ "$cn" -gt "$co" ] || exit 0            # not a net-new completion
              [ -n "$CLAUDE_TASK_SIGNOFF" ] && exit 0  # operator attested sign-off (launch-time only)
              gr_gate "planIntegrity.requireSignoffBeforeComplete" "🚫 planIntegrity: marking a task TASK:COMPLETE needs a Present/STOP review first (memory next-task-present-stop-artifact-gate). WHY: artifact-producing tasks must be shown to the operator before they are certified done. TO PROCEED NOW: approve this completion at the prompt if you have already reviewed the artifact; otherwise present it + the defaults, get sign-off, and relaunch with CLAUDE_TASK_SIGNOFF=1 (or CLAUDE_HOOKS_BYPASS=1 to override). TO AVOID IN FUTURE: launch task-completing sessions with CLAUDE_TASK_SIGNOFF=1 only after the Present/STOP review. See docs/claude-code-session-guardrails.md."
            '';
            continueOnError = false;
            timeout = 5;
          }))
          # enforceStatusTransitions (P5c) — legal shape: no PENDING→COMPLETE
          # skip; a new COMPLETE must carry a (YYYY-MM-DD) date.
          ++ (lib.optional cfg.hooks.planIntegrity.enforceStatusTransitions (mkHook {
            matcher = "Edit|MultiEdit|Write";
            command = ''
              ${guardrailPrelude}
              # Read stdin ONCE (jq invoked 3x — see requireSignoffBeforeComplete).
              input="$(cat)"
              fp="$(printf '%s' "$input" | ${pkgs.jq}/bin/jq -r '.tool_input.file_path // empty' 2>/dev/null)"
              case "$fp" in */user-plans/*.md) ;; *) exit 0 ;; esac
              ${planIntegrityRows}
              cn="$(printf '%s' "$new" | ${pkgs.gnugrep}/bin/grep -c 'TASK:COMPLETE')"
              co="$(printf '%s' "$old" | ${pkgs.gnugrep}/bin/grep -c 'TASK:COMPLETE')"
              [ "$cn" -gt "$co" ] || exit 0            # no net-new completion → nothing to check
              # (a) illegal skip: old had PENDING and NO IN_PROGRESS (so this edit
              # jumps a pending row straight to complete). The no-IN_PROGRESS guard
              # avoids FP on multi-row edits that legitimately advance another row.
              if printf '%s' "$old" | ${pkgs.gnugrep}/bin/grep -q 'TASK:PENDING' \
                 && ! printf '%s' "$old" | ${pkgs.gnugrep}/bin/grep -q 'TASK:IN_PROGRESS'; then
                gr_block "planIntegrity.enforceStatusTransitions" "🚫 planIntegrity: illegal status skip PENDING→COMPLETE. WHY: a task must pass through TASK:IN_PROGRESS so the plan cursor and audit trail stay consistent. TO PROCEED NOW: mark the row TASK:IN_PROGRESS first, then TASK:COMPLETE in a later edit; relaunch claude with CLAUDE_HOOKS_BYPASS=1 to override. TO AVOID IN FUTURE: follow the PENDING→IN_PROGRESS→COMPLETE sequence. See docs/claude-code-session-guardrails.md."
              fi
              # (b) dateless COMPLETE.
              if ! printf '%s' "$new" | ${pkgs.gnugrep}/bin/grep -qE '\(20[0-9][0-9]-[0-9][0-9]-[0-9][0-9]\)'; then
                gr_block "planIntegrity.enforceStatusTransitions" "🚫 planIntegrity: a new TASK:COMPLETE must record a date, e.g. (2026-09-15). WHY: completion dates are the plan's audit trail. TO PROCEED NOW: add the (YYYY-MM-DD) date next to COMPLETE; relaunch claude with CLAUDE_HOOKS_BYPASS=1 to override. TO AVOID IN FUTURE: always stamp a completion date when marking a task complete. See docs/claude-code-session-guardrails.md."
              fi
              exit 0
            '';
            continueOnError = false;
            timeout = 5;
          }));
      };

      loggingHooks = lib.optionalAttrs cfg.hooks.logging.enable {
        PostToolUse = [
          (mkHook {
            matcher = ".*";
            command = ''
              mkdir -p "$(dirname "${cfg.hooks.logging.logPath}")"
              echo "$(date): Tool used in $(pwd)" >> "${cfg.hooks.logging.logPath}"
            '';
            continueOnError = true;
            timeout = 5;
          })
        ];
      };

      # Plan 044 T3 — SessionStart plan-rehydration hook (push half of dual-
      # channel resume). Matches startup/resume/clear/compact so the active
      # plan's next task is re-surfaced on a fresh session, after /clear (the
      # common reset; plan 072 TC15), and after a long session scrolls/compacts
      # the once-injected context away.
      # Auto-park. Stop: close-out ask / auto-continue / turn end. SessionStart:
      # record the pane (every source); startup|clear also drop the session's
      # ask record (resume/compact keep it).
      autoparkHooks = lib.optionalAttrs cfg.autoPark.enable {
        Stop = [
          (mkHook {
            matcher = "";
            command = "${autoparkHookPath} stop";
            continueOnError = true;
            timeout = 10;
          })
        ];
        # Mid-turn check: Stop fires only when a turn ENDS.
        PostToolUse = [
          (mkHook {
            matcher = "";
            command = "${autoparkHookPath} tool";
            continueOnError = true;
            timeout = 10;
          })
        ];
        PreToolUse = [
          (mkHook {
            matcher = "AskUserQuestion";
            command = "${autoparkHookPath} tool-now";
            continueOnError = true;
            timeout = 10;
          })
        ];
        SessionStart = [
          (mkHook {
            matcher = "startup|clear|resume|compact";
            command = "${autoparkHookPath} start";
            continueOnError = true;
            timeout = 5;
          })
        ];
        # A turn starts: record it (the watcher never asks a cleared session
        # to resume once it has one) and reset the auto-continue counter.
        UserPromptSubmit = [
          (mkHook {
            matcher = "";
            command = "${autoparkHookPath} prompt";
            continueOnError = true;
            timeout = 5;
          })
        ];
      };

      resumeHooks = lib.optionalAttrs cfg.hooks.resume.enable {
        SessionStart = [
          (mkHook {
            matcher = "startup|resume|clear|compact";
            command = resumeHookPath;
            continueOnError = true;
            # ~1 s idle, but after a host restart 30+ restored panes run their
            # SessionStart hooks together and one run took 15.4 s; at the old
            # 10 s Claude Code cancelled it and dropped the injected CONTINUE.md.
            # It runs once per start, so a slow run costs nothing; a cancelled
            # one loses the session's context.
            timeout = 60;
          })
        ];
      };

      decisionCaptureHooks = lib.optionalAttrs cfg.hooks.decisionCapture.enable {
        # Refuses `claude-closeout continue write` inside a subagent (hook
        # JSON agent_id); the only decision-hook mode that blocks.
        PreToolUse = [
          (mkHook {
            matcher = "Bash";
            command = "${decisionHookPath} guard";
            continueOnError = true;
            timeout = 10;
          })
        ];
        PostToolUse = [
          (mkHook {
            matcher = "AskUserQuestion";
            command = "${decisionHookPath} post";
            continueOnError = true;
            timeout = 10;
          })
        ];
        Stop = [
          (mkHook {
            matcher = "";
            command = "${decisionHookPath} stop";
            continueOnError = true;
            timeout = 10;
          })
        ];
        UserPromptSubmit = [
          (mkHook {
            matcher = "";
            command = "${decisionHookPath} prompt";
            continueOnError = true;
            timeout = 10;
          })
        ];
      };

      # Plan 072 T3 - session capture (design 3a). Contracts verified on CC
      # 2.1.332: PreCompact plain stdout steers the summary (additionalContext
      # is rejected there).
      sessionCaptureHooks =
        let sc = cfg.hooks.sessionCapture;
        in lib.optionalAttrs sc.enable {
          PreCompact = lib.optional sc.preCompactRubric (mkHook {
            matcher = "";
            command = "${preCompactHookScript}";
            continueOnError = true;
            timeout = 5;
          });
          PostToolUse = lib.optional sc.milestoneNudge (mkHook {
            matcher = "Edit|MultiEdit|Write";
            command = "${milestoneNudgeHookScript}";
            continueOnError = true;
            timeout = 5;
          });
        };

      # Plan 060 T6 — proactive low-disk SessionStart warning. Matches
      # startup|resume (NOT compact — a mid-session compaction should not re-nag
      # about disk). continueOnError keeps a non-zero exit from gating startup;
      # the script is silent when disk is healthy.
      diskWarnHooks = lib.optionalAttrs cfg.hooks.diskWarn.enable {
        SessionStart = [
          (mkHook {
            matcher = "startup|resume";
            command = "${diskWarnHookScript}";
            continueOnError = true;
            timeout = 10;
          })
        ];
      };

      # Plan 046 T11 — RTK-Tokensave PreToolUse Bash hook. continueOnError keeps
      # a non-zero RTK exit from blocking the tool call; the script itself is a
      # no-op when `rtk` is absent (see rtkHookScript above).
      rtkHooks = lib.optionalAttrs cfg.hooks.rtk.enable {
        PreToolUse = [
          (mkHook {
            matcher = "Bash";
            command = "${rtkHookScript}";
            continueOnError = true;
            timeout = 30;
          })
        ];
      };

      # Plan 050 T5 (D9) — drive the tmux command-status marker from CC lifecycle
      # events via the shared per-program SOURCE generator. `mkProgramSource`
      # turns cfg.tmuxStatus.events ({ UserPromptSubmit = "running"; ... }) into
      # per-event calls to the ONE shared `tmux-cmd-state` writer, validating each
      # mapped state against the lib's canonical stateNames at eval time. We fold
      # those commands into CC's native hook shape (mkHook per event), killing the
      # previously hand-inlined event->state map. Default map preserves prior
      # behavior: UserPromptSubmit->running, Notification->attention, Stop->done
      # (done/attention suppressed on the active pane by the writer).
      tmuxStatusHooks = lib.optionalAttrs cfg.tmuxStatus.enable (
        let src = tmuxCmdState.mkProgramSource { events = cfg.tmuxStatus.events; };
        in lib.mapAttrs
          (_ev: command: [ (mkHook { matcher = ""; inherit command; continueOnError = true; timeout = 5; }) ])
          src.commands
      );

      # Plan 072 T4 - memory curation hooks (see the memoryCuration options and
      # memcheck.sh). The PreToolUse index gate is a hard block (exit 2,
      # continueOnError = false) behind guardrailPrelude (CLAUDE_HOOKS_BYPASS +
      # guardrails.log); memory-gate.sh prints the rule id on stdout and the
      # four-part message on stderr, and exits 0 on any internal failure (fail
      # open). The PostToolUse new-topic advisory and the SessionStart
      # over-budget line only ever add context (continueOnError = true).
      memoryCurationHooks =
        let mc = cfg.hooks.memoryCuration;
        in lib.optionalAttrs mc.enable {
          PreToolUse = lib.optional
            (mc.blockOverBudget || mc.blockLongLines || mc.blockPerPlanStatus || mc.blockIndexOverwrite)
            (mkHook {
              matcher = "Edit|MultiEdit|Write";
              command = ''
                ${guardrailPrelude}
                __mc_rule="$(${memoryGateScript})"
                [ "$?" -eq 2 ] || exit 0
                gr_log "memoryCuration.''${__mc_rule:-unknown}" BLOCK
                exit 2
              '';
              continueOnError = false;
              timeout = 10;
            })
          # Plan 072 T14: Tier 1 growth advisory (additionalContext only,
          # never blocks; logged as WARN in guardrails.log).
          ++ lib.optional mc.startupBudget.enable (mkHook {
            matcher = "Edit|MultiEdit|Write";
            command = ''
              ${guardrailPrelude}
              __tb_out="$(${tier1BudgetWarnScript})" || exit 0
              [ -n "$__tb_out" ] || exit 0
              gr_log memoryCuration.startupBudget WARN
              printf '%s\n' "$__tb_out"
            '';
            continueOnError = true;
            timeout = 10;
          });
          PostToolUse = lib.optional (mc.warnDuplicates || mc.warnOrphans) (mkHook {
            matcher = "Write";
            command = "${memoryWarnScript}";
            continueOnError = true;
            timeout = 10;
          });
          SessionStart = lib.optional mc.sessionStartWarn (mkHook {
            matcher = "startup|resume|clear";
            command = "${memorySessionStartScript}";
            continueOnError = true;
            timeout = 10;
          });
        };

      # Plan 072 T7 - cross-session inbox: notice NEW messages mid-session, not
      # only at SessionStart (resume-hook part I). Stop blocks once per newly
      # arrived message (stop_hook_active + per-session surfaced list prevent
      # loops); UserPromptSubmit adds the same notice as context. Both are
      # silent when the worktree has no unread mail and never fail the turn.
      inboxBusHooks =
        let ib = cfg.hooks.inboxBus;
        in lib.optionalAttrs ib.enable {
          Stop = lib.optional ib.stopCheck (mkHook {
            matcher = "";
            command = "${inboxHookScript} stop";
            continueOnError = true;
            timeout = 5;
          });
          UserPromptSubmit = lib.optional ib.promptNote (mkHook {
            matcher = "";
            command = "${inboxHookScript} prompt";
            continueOnError = true;
            timeout = 5;
          });
        };

      # Deliver, don't point: a local doc the user was pointed at but never
      # sent with SendUserFile is invisible on the phone app. AskUserQuestion
      # is denied once per question; Stop blocks once (stop_hook_active).
      deliverCheckHooks =
        let dc = cfg.hooks.deliverCheck;
        in lib.optionalAttrs dc.enable {
          PreToolUse = lib.optional dc.beforeAsk (mkHook {
            matcher = "AskUserQuestion";
            command = "${deliverCheckScript} ask";
            continueOnError = true;
            timeout = 5;
          });
          Stop = lib.optional dc.atStop (mkHook {
            matcher = "";
            command = "${deliverCheckScript} stop";
            continueOnError = true;
            timeout = 5;
          });
        };

      # Open sent files locally: after SendUserFile, the platform opener shows
      # the same files on this machine (edge-focus on WSL). Waits up to 15s
      # for the openers, so the timeout sits above that.
      openLocalHooks = lib.optionalAttrs cfg.hooks.openLocal.enable {
        PostToolUse = [
          (mkHook {
            matcher = "SendUserFile";
            command = "${openLocalScript} hook";
            continueOnError = true;
            timeout = 25;
          })
        ];
      };
    in
    mergeHookSets [
      # Base scaffold — every known event present so cleanHooks/hasHooks can
      # gate on any slot and custom hooks can land in any event.
      (lib.genAttrs hookEvents (_: [ ]))
      developmentHooks
      securityHooks
      gitSafetyHooks
      bashSafetyHooks
      secretSafetyHooks
      planIntegrityHooks
      loggingHooks
      resumeHooks
      decisionCaptureHooks
      sessionCaptureHooks
      diskWarnHooks
      autoparkHooks
      rtkHooks
      tmuxStatusHooks
      memoryCurationHooks
      inboxBusHooks
      deliverCheckHooks
      openLocalHooks
      # Plan 046 T5 — user-defined custom hooks. Freeform attrs keyed by event
      # name; concatenated alongside the categorized hooks so users can express
      # arbitrary entry types (http, mcp_tool, prompt, agent) and per-entry
      # fields the categorized hooks above don't model. (Previously defined as
      # an option but never serialized.)
      cfg.hooks.custom
    ];

  # Plan 050 T5 refinement (supersedes D9 step 4): the CC module does NOT auto-write
  # its event map into programs.tmux.commandStatus.sources. That cross-module publish
  # was designed as "read-only introspection with no eval-order coupling", but a WRITE
  # to another module's option still requires that option to be DECLARED in the eval,
  # and claude-code composes standalone (e.g. with upstream home-manager `programs.tmux`,
  # which has no `commandStatus`) — the write then fails with "option does not exist",
  # and an `mkIf (config.programs.tmux ? commandStatus)` guard does NOT suppress it
  # (the module system still records the unmatched definition path). The declaration
  # coupling is irreducible, so the auto-publish is dropped for dendritic
  # composability. The event->state map remains fully introspectable at its source of
  # truth: programs.claude-code.tmuxStatus.events. A host that wants the unified
  # registry view can set programs.tmux.commandStatus.sources.claude-code by hand.
}
