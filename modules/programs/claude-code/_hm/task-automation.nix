{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.programs.claude-code;
  taskCfg = cfg.taskAutomation;

  # Shared frontier orchestration policy (plan 059 T1). SINGLE SOURCE OF TRUTH for the
  # ACTIONABLE-FRONTIER execution policy, reused VERBATIM by BOTH Mode A (the /next-task slash
  # command, `nextTaskMd`) and Mode B (the unattended runner's PROMPT) so the two modes stay
  # identical by construction. Deliberately contains NO Nix antiquotation and NO indented-string
  # close delimiter, so it embeds cleanly both in a Nix indented string AND in a single-quoted bash
  # heredoc (where its literal " and $ characters need no escaping).
  frontierPromptBody = ''
    RESUME SCOPE (check this FIRST, before computing the frontier below):
    Some plans are large and multi-thread, but the owner works ONE track at a time. If the plan file
    contains an "ACTIVE FOCUS / RESUME SCOPE" banner (an authoritative block near the top naming the
    active track, its current frontier tasks, and a PARKED / OFF-TRACK list), you MUST scope this
    invocation to that track:
    - Treat ONLY the banner's active-track tasks as candidates for the ACTIONABLE FRONTIER below.
    - Tasks the banner marks PARKED / OFF-TRACK are OFF the frontier even if they are TASK:IN_PROGRESS
      or all their dependencies are TASK:COMPLETE. Do NOT resume them and do NOT start them: a dormant
      other-thread IN_PROGRESS row is NOT "unfinished work to resume" here - the banner's scope wins.
    - Fan out across all threads ONLY when there is NO such banner, or the owner explicitly says to
      switch tracks / work the whole plan. NEVER report the raw all-thread fan-out as if it were the
      intended plan when a banner scopes the work.
    - If the banner's active track has no actionable task left (all its frontier tasks are
      blocked/Interactive), say so and name the blockers - do NOT silently spill onto an off-track task.

    ACTIONABLE FRONTIER (which tasks to run this invocation):
    1. FIRST resume: every task with status "TASK:IN_PROGRESS" is unfinished work - resume it.
    2. THEN all ready PENDING: every "TASK:PENDING" task whose declared dependencies
       ("Depends on TX" lines) are ALL "TASK:COMPLETE". A PENDING task with an incomplete
       declared dependency is NOT on the frontier - leave it for when its dependency lands.

    CONCURRENCY (the core rule - do NOT ask, just do it):
    - Two frontier tasks are INDEPENDENT when neither depends on the other (directly or transitively).
    - Execute all mutually-independent frontier tasks CONCURRENTLY: spawn a parallel sub-agent per
      task; when tasks mutate files that would collide (same files, or both commit in this worktree)
      give each its own git worktree so edits/commits don't race, then integrate.
    - Serialize ONLY genuinely dependent tasks: run the dependency to COMPLETE first, then dependents.
    - Never run more than one git commit at a time in the SAME worktree (index.lock races); isolate
      concurrent file-mutating tasks in separate worktrees.

    STATUS TRANSITIONS (per task, individually):
    - Starting a PENDING task: change its "TASK:PENDING" to "TASK:IN_PROGRESS" and commit BEFORE work.
    - Completing a task: change its "TASK:IN_PROGRESS" to "TASK:COMPLETE" and add today's date.
    - A task already IN_PROGRESS: resume, then mark COMPLETE.
    - Each task's status edit + commit is its own; do not batch-commit unrelated tasks together.

    PER-TASK OUTCOMES (decide individually, never per-batch):
    IMPORTANT: If a frontier task is blocked because a declared dependency is not yet TASK:COMPLETE,
    do NOT attempt it. For that task output on its own line: BLOCKED_BY_DEP and name the incomplete
    dependency. Not a failure - leave its status unchanged and continue with the rest.

    IMPORTANT: If a task cannot run on the current host (e.g., requires Nix but running on Termux,
    or requires specific tools not available), output on its own line: ENVIRONMENT_NOT_CAPABLE and
    explain briefly. Do NOT mark it complete - leave its status unchanged. Continue with the others.

    IMPORTANT: If a task is marked "Interactive" in the plan file, or requires user decisions/choices
    before proceeding, output on its own line: USER_INPUT_REQUIRED and present the questions/options.
    Do NOT mark it complete - leave its status unchanged. Continue with the others.

    CRITICAL: Do NOT invent "alternative approaches" or workarounds to tasks. If a task has
    prerequisites that aren't met (e.g., "test the Nix-generated package" but the package hasn't been
    built), that task is ENVIRONMENT_NOT_CAPABLE. Complete the task as defined or mark it not capable.

    IMPORTANT (blocking failure): If a task is attempted but its Definition of Done cannot be met due to a
    HARD error - a real build/test regression, a crash, or a genuinely missing prerequisite that is NOT a
    declared dependency and NOT an environment/host limitation - do NOT invent a workaround and do NOT start
    any further tasks in this layer. Leave that task TASK:IN_PROGRESS (do not mark it complete), and output
    on its own line: BLOCKING_FAILURE followed by the failing task's ID. Independent tasks you already
    completed in this layer stay committed as they are. This is the ONLY outcome that halts an unattended
    run, so reserve it for a true hard error; a dependency/env/user situation uses its own sentinel above.

    After the frontier is processed, provide a summary:

    ## Tasks Completed (this invocation)
    For each task: - **Task ID** - **Status** (Complete / Blocked / Env-not-capable / User-input)
    - **Summary** (1-2 sentences)

    ## Next Frontier
    - The tasks now newly actionable, or "none - remaining tasks are dependency-blocked or Interactive"

    If no IN_PROGRESS or PENDING tasks remain, output on its own line: ALL_TASKS_DONE

    IMPORTANT: Do not include ready-to-paste prompts or continuation templates in your response
  '';

  # Slash command for interactive task execution (Mode A). Wraps the shared frontier policy
  # (frontierPromptBody) with interactive framing: $ARGUMENTS plan-file handling and the PLAN
  # SELECTION precedence. The policy body below the PLAN SELECTION block is identical to Mode B's.
  nextTaskMd = ''
    Read the plan file specified below (or, if not specified, resolve it via the PLAN SELECTION
    precedence: the .session-state/active-plan pointer first, then CLAUDE.md auto-detection),
    then find and execute the ACTIONABLE FRONTIER of tasks in the Progress Tracking table using
    the policy below. Independent tasks run concurrently; only genuinely dependent tasks are
    serialized. Document findings in each task's section, update each task's status with today's
    date, commit each task's changes, and report every task's outcome.

    Plan file: $ARGUMENTS

    HOW TO READ THE PLAN (token budget, plan 072 T14): do NOT Read the whole plan file. Run
    `claude-closeout plan-head [PLAN]` (no argument = the active-plan pointer). It prints the
    preamble, the ACTIVE FOCUS banner (newest part), the progress-table rows, constraint/rollout/
    frontier sections and the full block of every NOT-COMPLETE task, then an OUTLINE with the line
    range of every heading. Work from that. When you need anything else (an elided banner tail, a
    COMPLETE task's detail, a cut row), Read just those lines with offset/limit from the OUTLINE.
    Before editing the plan, Read the lines you will change (offset/limit) - never the whole file.
    LEAN PLAN SHAPE (keep it when you edit): a table row = ID, short title, type, deps, status
    (<= 400 chars; progress notes go in the task block); the banner = current state only, revised
    in place (<= 4 KB), never a prepended session journal; an open task block = current state +
    DoD + remaining (<= 6 KB); history goes to <plan>-archive.md (`claude-closeout archive`).
    A PreToolUse hook WARNs when an edit makes the shape worse.

    RESUME-NEXT (check this BEFORE anything else, including plan selection):
    If "$CLAUDE_PROJECT_DIR/.session-state/resume-next" exists and is non-empty, it is the work
    this session was doing when it parked or closed out (often owner-requested side work that
    is not a plan task). It takes precedence over the plan frontier for this invocation:
    1. Read it, then rename it to ".session-state/resume-next.done" (overwrite) so it is
       followed exactly once.
    2. Resume that work FIRST, as the owner's in-flight request (same rules as any task:
       Present/STOP before anything outward-facing or destructive it did not already approve).
    3. Only when it is finished or blocked on the owner, continue with the plan below. Report
       it in the summary as "RESUME-NEXT" with its outcome.
    A plan file passed as an argument does not skip this step.

    PLAN SELECTION (when no plan file argument is provided):
    FIRST, the explicit per-worktree pointer (highest precedence):
    - If "$CLAUDE_PROJECT_DIR/.session-state/active-plan" exists and is non-empty, read the
      first line: it names the active plan file path. Resolve it the same way the
      SessionStart resume hook does: if the path is absolute (starts with "/") use it
      as-is; otherwise resolve it relative to the worktree root "$CLAUDE_PROJECT_DIR".
      If the resolved file exists, use that plan and SKIP auto-detection below.
      (This is the "pull" half of plan 044's dual-channel resume: it works even when
      the SessionStart hook's context injection silently fails. The pointer wins
      because it was set deliberately for this worktree.)

    OTHERWISE, fall back to CLAUDE.md auto-detection (no pointer, or it resolves to a
    missing file):
    1. Check the project's CLAUDE.md "Project Status" section for active plans with plan file paths
    2. Prefer the plan with an IN_PROGRESS task (unfinished work from a previous session)
    3. If multiple plans have IN_PROGRESS tasks: prefer the one with the most recent session
       date in its progress table
    4. If no IN_PROGRESS tasks: prefer the plan with the most recent session date among
       PENDING tasks
    5. If no dates in progress tables: use git log modification time of plan files as fallback
       (rg "^\\| " file | ... or git log -1 --format=%ct -- <file>)
    6. If still ambiguous: ask the user which plan to work on

    ${frontierPromptBody}
  '';

  # Generate zsh completion for run-tasks-<account>
  mkZshCompletion = { accountName }:
    pkgs.writeText "_run-tasks-${accountName}" ''
      #compdef run-tasks-${accountName}

      _run_tasks_${lib.replaceStrings ["-"] ["_"] accountName}() {
        local curcontext="$curcontext" state line
        typeset -A opt_args

        _arguments -C \
          '-n[Run N frontier layers]:number of layers:' \
          '-a[Run all layers until the frontier is exhausted]' \
          '--all[Run all layers until the frontier is exhausted]' \
          '-c[Run continuously]' \
          '--continuous[Run continuously]' \
          '--burndown[Unattended whole-plan burndown: --all --on-failure stop, opt-in asserted]' \
          '-d[Seconds between tasks]:delay seconds:' \
          '--delay[Seconds between tasks]:delay seconds:' \
          '--model[Override model]:model:(opus sonnet haiku qwen-a3b)' \
          '--on-failure[Blocking-failure policy]:policy:(stop skip)' \
          '--force[Bypass the Burndown opt-in gate (never the branch guard)]' \
          '--task[Run specific task by ID]:task ID:->tasks' \
          '--list[Show all tasks with status]' \
          '--dry-run[Show what would execute without running]' \
          '-h[Show help]' \
          '--help[Show help]' \
          '1:plan file:_files -g "*.md"' \
          && return 0

        case $state in
          tasks)
            # Extract task IDs from the plan file if available
            local plan_file
            plan_file="''${words[(r)*.md]}"
            if [[ -n "$plan_file" && -f "$plan_file" ]]; then
              local -a task_ids
              task_ids=($(${pkgs.ripgrep}/bin/rg '\|\s*TASK:(PENDING|IN_PROGRESS|COMPLETE)\s*\|' "$plan_file" 2>/dev/null | \
                ${pkgs.gnused}/bin/sed -n 's/^[[:space:]]*|[[:space:]]*\([A-Za-z0-9_-]\+\)[[:space:]]*|.*/\1/p' | \
                ${pkgs.coreutils}/bin/tr '\n' ' '))
              if [[ ''${#task_ids[@]} -gt 0 ]]; then
                _values 'task ID' "''${task_ids[@]}"
              fi
            fi
            ;;
        esac
      }

      _run_tasks_${lib.replaceStrings ["-"] ["_"] accountName} "$@"
    '';

  # Generate bash completion for run-tasks-<account>
  mkBashCompletion = { accountName }:
    pkgs.writeText "run-tasks-${accountName}.bash" ''
      # Bash completion for run-tasks-${accountName}
      _run_tasks_${lib.replaceStrings ["-"] ["_"] accountName}() {
        local cur prev words cword
        COMPREPLY=()
        cur="''${COMP_WORDS[COMP_CWORD]}"
        prev="''${COMP_WORDS[COMP_CWORD-1]}"

        # Options that take values
        case "$prev" in
          -n|-d|--delay)
            # Numeric value expected
            return 0
            ;;
          --model)
            COMPREPLY=( $(compgen -W "opus sonnet haiku qwen-a3b" -- "$cur") )
            return 0
            ;;
          --on-failure)
            COMPREPLY=( $(compgen -W "stop skip" -- "$cur") )
            return 0
            ;;
          --task)
            # Try to extract task IDs from plan file
            local plan_file=""
            for word in "''${COMP_WORDS[@]}"; do
              if [[ "$word" == *.md ]]; then
                plan_file="$word"
                break
              fi
            done
            if [[ -n "$plan_file" && -f "$plan_file" ]]; then
              local task_ids
              task_ids=$(${pkgs.ripgrep}/bin/rg '\|\s*TASK:(PENDING|IN_PROGRESS|COMPLETE)\s*\|' "$plan_file" 2>/dev/null | \
                ${pkgs.gnused}/bin/sed -n 's/^[[:space:]]*|[[:space:]]*\([A-Za-z0-9_-]\+\)[[:space:]]*|.*/\1/p' | \
                ${pkgs.coreutils}/bin/tr '\n' ' ')
              COMPREPLY=( $(compgen -W "$task_ids" -- "$cur") )
            fi
            return 0
            ;;
        esac

        # Complete options
        if [[ "$cur" == -* ]]; then
          COMPREPLY=( $(compgen -W "-n -a --all -c --continuous --burndown -d --delay --model --on-failure --force --task --list --dry-run -h --help" -- "$cur") )
          return 0
        fi

        # Complete markdown files
        COMPREPLY=( $(compgen -f -X '!*.md' -- "$cur") )
      }
      complete -F _run_tasks_${lib.replaceStrings ["-"] ["_"] accountName} run-tasks-${accountName}
    '';

  # Generate a run-tasks script for a specific account
  # This creates run-tasks-<account> scripts (e.g., run-tasks-max, run-tasks-pro, run-tasks-work)
  mkRunTasksScript = { accountName, displayName, claudeWrapper }:
    pkgs.writeShellScriptBin "run-tasks-${accountName}" ''
      #!/usr/bin/env bash
      #
      # run-tasks-${accountName} - Claude Code unattended task runner for ${displayName}
      # Generated by: home/modules/claude-code/task-automation.nix
      #
      # Usage: run-tasks-${accountName} <plan-file> [options]
      #
      # Runs ${claudeWrapper} -p to execute tasks defined in a markdown plan file.
      # The plan file must have a Progress Tracking table with TASK: status markers.
      # Layer model (plan 059): each iteration launches ONE orchestrating ${claudeWrapper} -p over the whole
      # independent frontier (a "layer") - it fans out sub-agents, commits each task, and edits the plan TASK
      # markers itself; the next iteration re-reads the plan for the newly-unblocked layer. Mode A
      # (/next-task) and Mode B (this runner) share one frontier policy, so they behave identically.

      set -euo pipefail

      # Account configuration (baked in at build time)
      ACCOUNT="${accountName}"
      ACCOUNT_DISPLAY="${displayName}"
      CLAUDE_CMD="${claudeWrapper}"

      # Colors
      RED='\033[0;31m'
      GREEN='\033[0;32m'
      YELLOW='\033[1;33m'
      BLUE='\033[0;34m'
      MAGENTA='\033[0;35m'
      CYAN='\033[0;36m'
      NC='\033[0m'

      # Configurable defaults (from Nix options)
      LOG_DIR="${taskCfg.logDirectory}"
      STATE_FILE="${taskCfg.stateFile}"
      # Per-run append-only event journal (plan-045 T6; granularity shifted per-LAYER in plan 059 T4).
      # Each non-run_start line now records one LAYER transition, not one task: an iteration launches ONE
      # orchestrating claude -p that clears the whole independent frontier, so a line captures the layer's
      # outcome bucket, how many tasks reached COMPLETE during the layer (completed), and the commit SHA
      # span for the whole layer (HEAD before -> after, head_moved). Per-TASK commit attribution now lives
      # in the orchestrator's own report and the plan-file TASK edits, NOT this external journal. Durable
      # across runs (delimited by run_start markers) so a partial burndown can be inspected and resumed:
      #   jq -c . "''${LOG_DIR}/events.jsonl"   (see the plan's "Inspect & resume" runbook)
      EVENTS_LOG="''${LOG_DIR}/events.jsonl"
      DELAY_BETWEEN_TASKS=${toString taskCfg.safetyLimits.delayBetweenTasks}
      RATE_LIMIT_WAIT=${toString taskCfg.safetyLimits.rateLimitWaitSeconds}
      MAX_RETRIES=${toString taskCfg.safetyLimits.maxRetries}
      MAX_ITERATIONS=${toString taskCfg.safetyLimits.maxIterations}
      MAX_RUNTIME_HOURS=${toString taskCfg.safetyLimits.maxRuntimeHours}
      MAX_CONSECUTIVE_RATE_LIMITS=${toString taskCfg.safetyLimits.maxConsecutiveRateLimits}
      START_TIME=$(date +%s)

      # Parse arguments
      PLAN_FILE=""
      MODE="single"
      COUNT=1
      DRY_RUN=false
      MODEL_OVERRIDE=""
      TASK_ID=""
      LIST_TASKS=false
      # Failure policy (plan-045 §4): on a BLOCKING-FAILURE, "stop" (default) halts the whole
      # run leaving the task IN_PROGRESS; "skip" is the legacy advance-despite-failure behavior.
      ON_FAILURE="stop"
      # Opt-in gate bypass (plan-045 T3): --force skips the `Burndown: SAFE` opt-in gate
      # (interactive/testing only). It NEVER bypasses the branch guard (main/master refusal).
      FORCE=false
      # --burndown convenience alias (plan-045 T6): set when the user asked for an unattended
      # whole-plan burndown (= --all --on-failure stop, opt-in asserted).
      BURNDOWN_ALIAS=false

      # 044-substrate integration (plan-045 T4). On any stop AFTER the opt-in gate passes,
      # an EXIT trap writes $BURNDOWN_PROJECT_DIR/.session-state/HANDOFF.md so a fresh session's 044
      # SessionStart hook (and a human) can rehydrate. HANDOFF_ARMED gates the trap so pre-gate
      # exits (bad args, plan-not-found, gate refusal, --dry-run) leave no breadcrumb. REASON
      # and STATUS are captured by print_exit_summary / save_state at each stop.
      HANDOFF_ARMED=false
      HANDOFF_REASON=""
      HANDOFF_STATUS=""
      BURNDOWN_PROJECT_DIR=""

      # Event-journal context (plan-045 T6): run_task sets these at its top so the event
      # emitter (in save_state) can record the task name and the commit SHA *before* the
      # task ran. Comparing EVENT_HEAD_BEFORE to HEAD afterward shows whether (and to which
      # SHA) the agent's autonomous commit advanced the branch for that task.
      EVENT_TASK_NAME="-"
      EVENT_HEAD_BEFORE=""
      # Completed-row count captured at the layer start (plan 059 T4), so append_event can record how
      # many tasks reached COMPLETE during the orchestrator invocation (complete_count now - then).
      EVENT_COMPLETE_BEFORE="0"

      # Count of tasks that actually reached COMPLETE (return 0), as distinct from
      # task_counter (loop iterations attempted). A blocking failure increments the
      # iteration counter but NOT this, so the exit summary / HANDOFF report "completed"
      # honestly instead of mislabeling a failed attempt as a completion. (plan-045 polish)
      COMPLETED_COUNT=0

      usage() {
          cat << 'EOF'
      run-tasks-${accountName} - Claude Code unattended task runner

      Account: ${displayName} (${claudeWrapper})

      Usage: run-tasks-${accountName} [plan-file] [options]

      Arguments:
        [plan-file]       Path to markdown file with Progress Tracking table.
                          Optional: if omitted, falls back to the per-worktree
                          .session-state/active-plan pointer (plan-045 T4, mirrors /next-task).

      Execution model (layer-based, plan 059):
        Each iteration launches ONE orchestrating ${claudeWrapper} -p over the whole independent
        FRONTIER (a "layer") - it fans out sub-agents for the mutually-independent tasks, commits
        each task, and edits the plan TASK markers itself. The next iteration re-reads the plan and
        clears the next, newly-unblocked layer. A "-n N" count and "--all" therefore mean layers,
        not single tasks. This is the same frontier policy /next-task uses, so Mode A (interactive)
        and Mode B (this runner) behave identically.

      Options:
        -n N              Run N layers (each clears one independent frontier; default: 1)
        -a, --all         Run successive layers until the whole frontier is exhausted
        -c, --continuous  Run continuously (survives rate limits)
        --burndown        Unattended whole-plan burndown: alias for --all --on-failure stop,
                          with opt-in asserted (incompatible with --force). The convenience
                          entry point for a detached long run.
        -d, --delay N     Seconds between layers (default: ${toString taskCfg.safetyLimits.delayBetweenTasks})
        --model MODEL     Override model (alias or full name, e.g., opus, qwen-a3b)
        --on-failure WHAT On a blocking failure in a layer: stop (default) halts the whole run leaving
                          the failed task IN_PROGRESS (independents already done in the layer stay
                          committed); skip is the legacy advance-despite-failure behavior
        --force           Bypass the 'Burndown: SAFE' opt-in gate (interactive/testing only).
                          Does NOT bypass the branch guard: never runs on main/master.
        --dry-run         Show what would execute without running
        -h, --help        Show this help

      Task Selection:
        --task ID         Run one specific task by ID (e.g., --task F1). This is the single-task
                          escape hatch - it does NOT fan out a layer; it runs exactly that task.
                          Can combine with -n: --task F1 -n 3 (run F1, then the next 2 layers)
        --list            Show all tasks with status, select with fzf if interactive

      Plan File Format:
        The plan file must contain a Progress Tracking table with unique status tokens:

        | Task | Name | Status | Date | Model |
        |------|------|--------|------|-------|
        | 1    | ...  | TASK:COMPLETE | 2026-01-10 |     |
        | 2    | ...  | TASK:PENDING  |      | qwen |

        Status tokens: TASK:PENDING, TASK:IN_PROGRESS, TASK:COMPLETE
        Also recognized: TASK:SKIPPED, TASK:BLOCKED, TASK:DEFERRED
        Model column: Optional, specifies model for this task (alias or full name)
        Model priority: --model CLI flag > Model column > account default

      Unattended Burndown Opt-in (plan-045):
        For an unattended run, the plan header MUST carry these two lines:

          Burndown: SAFE
          Working branch: <non-main-branch>

        The driver refuses (exit non-zero, no work) unless the plan is opted in AND
        the current git branch equals the declared Working branch AND that branch is
        not main/master. --force bypasses the opt-in (testing only), never the branch guard.

      Safety Limits (configurable via Nix):
        Max iterations:  ${toString taskCfg.safetyLimits.maxIterations}
        Max runtime:     ${toString taskCfg.safetyLimits.maxRuntimeHours} hours
        Rate limit wait: ${toString taskCfg.safetyLimits.rateLimitWaitSeconds} seconds

      Observability & resume (plan-045 T6; per-layer since plan 059 T4):
        Per-layer logs: ${taskCfg.logDirectory}/YYYYMMDD_HHMMSS_<anchor>.{log,json,stderr}
                        (<anchor> = the layer's first actionable row; the full orchestrator report is inside)
        Event journal:  ${taskCfg.logDirectory}/events.jsonl  (append-only; one JSONL line per LAYER
                        transition: ts, iteration, task anchor, status bucket, completed (tasks the layer
                        finished), sha_before/sha_after, head_moved). Per-TASK commit attribution lives in
                        the orchestrator report + plan TASK edits, not here. Delimited per run by a
                        "run_start" marker. Inspect with jq.
        Run state:      ${taskCfg.stateFile}  (latest status snapshot, key=value)
        Handoff:        .session-state/HANDOFF.md  (rehydration breadcrumb on every post-gate stop)
        To resume a partial burndown: just re-run the same command - an IN_PROGRESS task is
        re-attempted first (the agent's status-transition discipline makes tasks idempotent).

      Examples:
        run-tasks-${accountName} docs/plan.md               # Clear the next frontier layer (one iteration)
        run-tasks-${accountName} docs/plan.md -n 5          # Clear up to 5 successive layers
        run-tasks-${accountName} docs/plan.md --burndown    # Unattended whole-plan burndown
        run-tasks-${accountName} docs/plan.md --task F1     # Run task F1 specifically (single-task, no layer)
        run-tasks-${accountName} docs/plan.md --task F1 -n 3 # Run F1, then the next 2 layers
        run-tasks-${accountName} docs/plan.md --list        # Show task status, select with fzf
        run-tasks-${accountName} docs/plan.md --dry-run     # Preview what would execute
      EOF
          exit 0
      }

      # Parse positional and optional args
      while [[ $# -gt 0 ]]; do
          case $1 in
              -n) COUNT="$2"; MODE="count"; shift 2 ;;
              -a|--all) MODE="all"; shift ;;
              -c|--continuous) MODE="continuous"; shift ;;
              -d|--delay) DELAY_BETWEEN_TASKS="$2"; shift 2 ;;
              --model) MODEL_OVERRIDE="$2"; shift 2 ;;
              --task) TASK_ID="$2"; shift 2 ;;
              --list) LIST_TASKS=true; shift ;;
              --on-failure) ON_FAILURE="$2"; shift 2 ;;
              # Convenience alias for an unattended long run (plan-045 T6): burn the whole
              # plan down (--all) and STOP on the first blocking failure (the §4 default
              # policy). Asserts opt-in: incompatible with --force, so an unattended burndown
              # can never skip the Burndown: SAFE gate. Equivalent to: --all --on-failure stop.
              --burndown) MODE="all"; ON_FAILURE="stop"; BURNDOWN_ALIAS=true; shift ;;
              --force) FORCE=true; shift ;;
              --dry-run) DRY_RUN=true; shift ;;
              -h|--help) usage ;;
              -*)
                  echo -e "''${RED}Unknown option: $1''${NC}"
                  echo "Use -h for help"
                  exit 1
                  ;;
              *)
                  if [[ -z "$PLAN_FILE" ]]; then
                      PLAN_FILE="$1"
                  else
                      echo -e "''${RED}Unexpected argument: $1''${NC}"
                      exit 1
                  fi
                  shift
                  ;;
          esac
      done

      # Validate --on-failure policy
      if [[ "$ON_FAILURE" != "stop" && "$ON_FAILURE" != "skip" ]]; then
          echo -e "''${RED}Error: --on-failure must be 'stop' or 'skip' (got: '$ON_FAILURE')''${NC}"
          exit 1
      fi

      # --burndown asserts opt-in: it must never combine with the gate-bypassing --force,
      # nor with the legacy --on-failure skip (which would defeat stop-the-whole-run). (T6)
      if [[ "$BURNDOWN_ALIAS" == true ]]; then
          if [[ "$FORCE" == true ]]; then
              echo -e "''${RED}Error: --burndown cannot combine with --force (unattended runs must honor the Burndown: SAFE gate)''${NC}"
              exit 1
          fi
          if [[ "$ON_FAILURE" != "stop" ]]; then
              echo -e "''${RED}Error: --burndown implies --on-failure stop; do not also pass --on-failure skip''${NC}"
              exit 1
          fi
      fi

      # Verify the claude wrapper exists
      if ! command -v "$CLAUDE_CMD" &>/dev/null; then
          echo -e "''${RED}Error: Claude wrapper '$CLAUDE_CMD' not found in PATH''${NC}"
          echo "Make sure home-manager has been activated with the account configured."
          exit 1
      fi

      # Resolve the worktree root the same way the 044 resume hook does, so the active-plan
      # pointer and HANDOFF.md we read/write live exactly where a fresh session's SessionStart
      # hook looks: "''${CLAUDE_PROJECT_DIR:-<git toplevel>}/.session-state/". (plan-045 T4)
      BURNDOWN_PROJECT_DIR="''${CLAUDE_PROJECT_DIR:-$(${pkgs.git}/bin/git rev-parse --show-toplevel 2>/dev/null || pwd)}"

      # (plan-045 T4a) No explicit <plan-file> arg: fall back to the per-worktree
      # .session-state/active-plan pointer, mirroring nextTaskMd / the resume hook's precedence
      # (first line; absolute path used as-is, else resolved relative to the worktree root).
      # This is the "pull" half of 044's dual-channel resume applied to the unattended driver.
      if [[ -z "$PLAN_FILE" ]]; then
          active_plan_file="$BURNDOWN_PROJECT_DIR/.session-state/active-plan"
          if [[ -f "$active_plan_file" ]]; then
              plan_rel="$(head -n1 "$active_plan_file" 2>/dev/null | tr -d '[:space:]')"
              if [[ -n "$plan_rel" ]]; then
                  case "$plan_rel" in
                      /*) PLAN_FILE="$plan_rel" ;;
                      *)  PLAN_FILE="$BURNDOWN_PROJECT_DIR/$plan_rel" ;;
                  esac
                  echo -e "''${BLUE}No plan file given; using .session-state/active-plan -> $PLAN_FILE''${NC}"
              fi
          fi
      fi

      # Validate plan file
      if [[ -z "$PLAN_FILE" ]]; then
          echo -e "''${RED}Error: Plan file required''${NC}"
          echo "Usage: run-tasks <plan-file> [options]"
          echo "  (or set .session-state/active-plan to a plan path for arg-free runs)"
          echo "Use -h for help"
          exit 1
      fi

      if [[ ! -f "$PLAN_FILE" ]]; then
          echo -e "''${RED}Error: Plan file not found: $PLAN_FILE''${NC}"
          exit 1
      fi

      # Resolve to absolute path
      PLAN_FILE_ABS=$(realpath "$PLAN_FILE")

      # NOTE: the log directory is created AFTER the opt-in gate passes (see below), so a
      # gate refusal leaves no empty .claude-task-logs/ litter. (plan-045 polish)

      # Build the prompt (Mode B). This is the SHARED frontier policy (frontierPromptBody) - byte-for-byte
      # identical to Mode A's /next-task command - delivered via a single-quoted heredoc so the policy's
      # literal double-quote and dollar characters need NO bash escaping. The FRONTIER_EOF terminator must
      # land in column 0 of the generated script; the enclosing writeShellScriptBin indented string strips a
      # uniform 6-space indent, so the terminator is written at that same 6-space indent below.
      # NOTE (plan 059 T1): this REPLACES the former single-task prompt. Mode A and Mode B now share one
      # frontier policy by construction. Transitional: the main loop below still selects one cursor task per
      # iteration; T2 rewires the loop to launch one orchestrating claude -p that clears the whole frontier
      # this invocation. Sentinel tokens (ALL_TASKS_DONE, ENVIRONMENT_NOT_CAPABLE, BLOCKED_BY_DEP,
      # USER_INPUT_REQUIRED) must appear on their own line for the ^TOKEN anchored detection to fire.
      PROMPT="Read ''${PLAN_FILE_ABS} and execute the ACTIONABLE FRONTIER of tasks in its Progress Tracking table using the policy below. Independent tasks run concurrently; only genuinely dependent tasks are serialized. Document findings in each task's section, update each task's status with today's date, commit each task's changes, and report every task's outcome.

      $(${pkgs.coreutils}/bin/cat <<'FRONTIER_EOF'
      ${frontierPromptBody}
      FRONTIER_EOF
      )"

      # Functions
      pending_count() {
          ${pkgs.ripgrep}/bin/rg -c '\|\s*TASK:PENDING\s*\|' "$PLAN_FILE" 2>/dev/null || echo "0"
      }

      in_progress_count() {
          ${pkgs.ripgrep}/bin/rg -c '\|\s*TASK:IN_PROGRESS\s*\|' "$PLAN_FILE" 2>/dev/null || echo "0"
      }

      actionable_count() {
          ${pkgs.ripgrep}/bin/rg -c '\|\s*TASK:(PENDING|IN_PROGRESS)\s*\|' "$PLAN_FILE" 2>/dev/null || echo "0"
      }

      # Count of rows already marked done (plan 059 T4). The per-layer event journal compares this
      # before/after an orchestrator invocation to record how many tasks the layer completed.
      complete_count() {
          ${pkgs.ripgrep}/bin/rg -c '\|\s*TASK:COMPLETE\s*\|' "$PLAN_FILE" 2>/dev/null || echo "0"
      }

      # Extract the layer ANCHOR name from the first actionable row in the plan file (plan 059: this
      # labels the layer's log files and header line; the orchestrator still clears the whole frontier).
      # Priority: IN_PROGRESS first (resume unfinished work), then PENDING
      # Returns a sanitized name safe for use in filenames (no /, :, or spaces)
      get_next_task_name() {
          local line
          # Try IN_PROGRESS first (unfinished work from previous session)
          line=$(${pkgs.ripgrep}/bin/rg -m1 '\|\s*TASK:IN_PROGRESS\s*\|' "$PLAN_FILE" 2>/dev/null) || true
          # Fall back to PENDING
          if [[ -z "$line" ]]; then
              line=$(${pkgs.ripgrep}/bin/rg -m1 '\|\s*TASK:PENDING\s*\|' "$PLAN_FILE" 2>/dev/null) || { echo "unknown"; return; }
          fi
          # Extract task ID from first or second column (handles both "| Task | Name |" and "| R1 | Name |" formats)
          local task_id
          task_id=$(echo "$line" | ${pkgs.gnused}/bin/sed -n 's/^[[:space:]]*|[[:space:]]*\([A-Za-z0-9_-]\+\)[[:space:]]*|.*/\1/p')
          if [[ -n "$task_id" && "$task_id" != "Task" ]]; then
              # Sanitize for filename: replace / and : with _, remove other unsafe chars
              echo "$task_id" | ${pkgs.coreutils}/bin/tr '/:' '__' | ${pkgs.coreutils}/bin/tr -cd 'A-Za-z0-9._-'
          else
              # Try second column
              task_id=$(echo "$line" | ${pkgs.gnused}/bin/sed -n 's/^[[:space:]]*|[^|]*|[[:space:]]*\([^|]*\)[[:space:]]*|.*/\1/p' | ${pkgs.coreutils}/bin/tr -d ' ')
              if [[ -n "$task_id" ]]; then
                  # Sanitize for filename: replace / and : with _, remove other unsafe chars
                  echo "$task_id" | ${pkgs.coreutils}/bin/tr '/:' '__' | ${pkgs.coreutils}/bin/tr -cd 'A-Za-z0-9._-'
              else
                  echo "unknown"
              fi
          fi
      }

      # Extract the model for the layer from the first actionable row in the plan file (plan 059: the
      # layer's orchestrator runs under this model; the Model column anchors on that first row).
      # Priority: IN_PROGRESS first (resume unfinished work), then PENDING
      # Returns the model name if specified, empty string if not
      get_next_task_model() {
          local line
          # Try IN_PROGRESS first (unfinished work from previous session)
          line=$(${pkgs.ripgrep}/bin/rg -m1 '\|\s*TASK:IN_PROGRESS\s*\|' "$PLAN_FILE" 2>/dev/null) || true
          # Fall back to PENDING
          if [[ -z "$line" ]]; then
              line=$(${pkgs.ripgrep}/bin/rg -m1 '\|\s*TASK:PENDING\s*\|' "$PLAN_FILE" 2>/dev/null) || { echo ""; return; }
          fi
          # Count pipe characters to determine column count
          local col_count
          col_count=$(echo "$line" | ${pkgs.coreutils}/bin/tr -cd '|' | ${pkgs.coreutils}/bin/wc -c)

          # If we have 6+ pipes (5+ columns), try to extract the 5th column (Model)
          # Format: | Task | Name | Status | Date | Model |
          if [[ $col_count -ge 6 ]]; then
              local model
              model=$(echo "$line" | ${pkgs.gnused}/bin/sed -n 's/^[[:space:]]*|[^|]*|[^|]*|[^|]*|[^|]*|[[:space:]]*\([^|]*\)[[:space:]]*|.*/\1/p' | ${pkgs.coreutils}/bin/tr -d ' ')
              echo "$model"
          else
              echo ""
          fi
      }

      # Short HEAD SHA of the CWD repo (where the agent's autonomous commits land);
      # empty string if not inside a git work tree. (plan-045 T6 observability)
      git_head() {
          ${pkgs.git}/bin/git rev-parse --short HEAD 2>/dev/null || echo ""
      }

      # Append one JSONL event to the per-run journal (plan-045 T6; per-LAYER in plan 059 T4). Records the
      # outcome bucket (status), how many tasks the layer completed (completed = complete_count now minus
      # the count captured at layer start), and the commit SHA span for the whole layer (before/after +
      # head_moved) so each layer transition is durably auditable. The `task` field is the layer's anchor
      # (first actionable row) for a human-readable label only; per-TASK commit attribution lives in the
      # orchestrator's report and the plan-file TASK edits, not here.
      #   $1 = status (outcome bucket)   $2 = task/layer anchor   $3 = iteration
      # Best-effort: a journal-write failure never aborts the run.
      append_event() {
          local ev_status="$1" ev_task="''${2:--}" ev_iter="''${3:-0}"
          local sha_after; sha_after="$(git_head)"
          local moved=false
          if [[ -n "$EVENT_HEAD_BEFORE" && -n "$sha_after" && "$EVENT_HEAD_BEFORE" != "$sha_after" ]]; then
              moved=true
          fi
          # Tasks that reached COMPLETE during this layer (clamped at >= 0 so a plan edit that removes a
          # completed row can never emit a negative count).
          local complete_now; complete_now="$(complete_count)"
          local completed=$(( complete_now - EVENT_COMPLETE_BEFORE ))
          [[ $completed -lt 0 ]] && completed=0
          ${pkgs.coreutils}/bin/mkdir -p "$LOG_DIR" 2>/dev/null || return 0
          ${pkgs.jq}/bin/jq -cn \
              --arg ts "$(date -Iseconds)" \
              --argjson iter "$ev_iter" \
              --arg task "$ev_task" \
              --arg status "$ev_status" \
              --arg sha_before "$EVENT_HEAD_BEFORE" \
              --arg sha_after "$sha_after" \
              --argjson moved "$moved" \
              --argjson completed "$completed" \
              '{ts:$ts, iteration:$iter, task:$task, status:$status, completed:$completed, sha_before:$sha_before, sha_after:$sha_after, head_moved:$moved}' \
              >> "$EVENTS_LOG" 2>/dev/null || true
      }

      save_state() {
          local tasks_run=$1
          local status=$2
          HANDOFF_STATUS="$status"  # captured for the T4 EXIT-trap HANDOFF.md write
          local actionable_now=$(actionable_count)
          local ip_now=$(in_progress_count)
          local pending_now=$(pending_count)
          local runtime=$(($(date +%s) - START_TIME))
          cat > "$STATE_FILE" << EOF
      LAST_RUN=$(date -Iseconds)
      TASKS_RUN=$tasks_run
      STATUS=$status
      ACTIONABLE_NOW=$actionable_now
      IN_PROGRESS_NOW=$ip_now
      PENDING_NOW=$pending_now
      RUNTIME_SECONDS=$runtime
      PLAN_FILE=$PLAN_FILE_ABS
      EOF
          # Mirror this transition into the append-only event journal (plan-045 T6).
          append_event "$status" "$EVENT_TASK_NAME" "$tasks_run"
      }

      format_runtime() {
          local seconds=$1
          local hours=$((seconds / 3600))
          local minutes=$(((seconds % 3600) / 60))
          local secs=$((seconds % 60))
          if [[ $hours -gt 0 ]]; then
              echo "''${hours}h ''${minutes}m"
          elif [[ $minutes -gt 0 ]]; then
              echo "''${minutes}m ''${secs}s"
          else
              echo "''${secs}s"
          fi
      }

      print_exit_summary() {
          local reason=$1
          local tasks_run=$2
          HANDOFF_REASON="$reason"  # captured for the T4 EXIT-trap HANDOFF.md write
          local runtime=$(($(date +%s) - START_TIME))
          local runtime_fmt=$(format_runtime $runtime)
          local ip=$(in_progress_count)
          local p=$(pending_count)

          echo ""
          echo -e "''${CYAN}===============================================''${NC}"
          echo -e "''${CYAN}  Session Summary''${NC}"
          echo -e "''${CYAN}===============================================''${NC}"
          echo -e "  Reason:    ''${reason}"
          echo -e "  Tasks:     ''${COMPLETED_COUNT} completed, ''${ip} in-progress, ''${p} pending (''${tasks_run} iterations)"
          echo -e "  Runtime:   ''${runtime_fmt}"
          echo -e "  Logs:      ''${LOG_DIR}/"
          echo -e "  Events:    ''${EVENTS_LOG}"
          echo -e "''${CYAN}===============================================''${NC}"
      }

      # --- 044 substrate integration (plan-045 T4) --------------------------------------
      # Point the per-worktree .session-state/active-plan at this run's plan, so a fresh session's
      # 044 SessionStart hook (Source B) and /next-task resolve the same plan with zero paste.
      # Idempotent; written once at run start after the opt-in gate passes (so we never point
      # at a plan we refused to run). Path stored relative to the worktree root when it lives
      # under it (the hook resolves relative paths against the worktree root), else absolute.
      write_active_plan() {
          local proj="$BURNDOWN_PROJECT_DIR"
          [[ -n "$proj" ]] || return 0
          ${pkgs.coreutils}/bin/mkdir -p "$proj/.session-state" 2>/dev/null || return 0
          local rel="$PLAN_FILE_ABS"
          case "$PLAN_FILE_ABS" in
              "$proj"/*) rel="''${PLAN_FILE_ABS#"$proj"/}" ;;
          esac
          printf '%s\n' "$rel" > "$proj/.session-state/active-plan" 2>/dev/null || return 0
      }

      # Write/refresh $BURNDOWN_PROJECT_DIR/.session-state/HANDOFF.md on ANY post-gate stop (blocking
      # failure, safety-limit, all-done, interrupt, normal completion). The 044 resume hook
      # surfaces this verbatim (Source A) so a fresh session - and a human - rehydrate why the
      # run stopped and what to do next. Installed as an EXIT trap (armed only after the gate)
      # so every exit path is covered, including unanticipated `set -e` aborts. Best-effort:
      # never fails the run if the write is impossible.
      write_handoff() {
          [[ "$HANDOFF_ARMED" == true ]] || return 0
          local proj="$BURNDOWN_PROJECT_DIR"
          [[ -n "$proj" ]] || return 0
          ${pkgs.coreutils}/bin/mkdir -p "$proj/.session-state" 2>/dev/null || return 0

          local next_task next_status branch now ip
          next_task="$(get_next_task_name 2>/dev/null || echo unknown)"
          ip="$(in_progress_count)"
          if [[ "$ip" != "0" ]]; then next_status="IN_PROGRESS"; else next_status="PENDING"; fi
          branch="$(get_current_branch)"
          now="$(date '+%Y-%m-%d %H:%M:%S %Z')"

          ${pkgs.coreutils}/bin/cat > "$proj/.session-state/HANDOFF.md" << EOF
      # Unattended burndown handoff (run-tasks-${accountName})

      _Written $now by the burndown driver on stop. The plan file is the source of truth for
      task status; this is the rehydration breadcrumb the 044 SessionStart hook surfaces._

      - **Worktree branch:** ''${branch:-<unknown>}
      - **Plan:** $PLAN_FILE_ABS
      - **Active task (resume here):** $next_task (TASK:$next_status)
      - **Why the run stopped:** ''${HANDOFF_REASON:-<unspecified>} (status: ''${HANDOFF_STATUS:-<unspecified>})
      - **Tasks completed this run:** ''${COMPLETED_COUNT:-0} (of ''${task_counter:-0} iterations attempted)
      - **Logs:** $LOG_DIR/
      - **State file:** $STATE_FILE

      ## Next concrete step

      Resume the burndown by re-running the driver (the IN_PROGRESS task, if any, is re-attempted first):

          run-tasks-${accountName} $PLAN_FILE_ABS --all

      If the stop was a BLOCKING-FAILURE, inspect the latest log under $LOG_DIR/ and resolve the
      hard error before re-running; the failing task was left TASK:IN_PROGRESS on purpose so a
      resume re-attempts it. If it was ENVIRONMENT_NOT_CAPABLE or USER_INPUT_REQUIRED, handle it
      interactively with /next-task instead.
      EOF
      }

      # --- Unattended Burndown opt-in gate + branch isolation (plan-045 T3) -------------
      # Two independent guards protect autonomous, bypassPermissions burndown runs:
      #
      #   1. BRANCH GUARD (ALWAYS enforced, even with --force): the current git branch
      #      must NOT be main/master. The driver runs `git commit` autonomously under
      #      --permission-mode bypassPermissions; committing on main/master would violate
      #      the project's "NEVER work on main" rule. There is no override for this.
      #
      #   2. OPT-IN GATE (bypassable with --force, interactive/testing ONLY): a plan is
      #      burndown-eligible only if its header carries `Burndown: SAFE` AND declares a
      #      `Working branch: <branch>`, and the current branch matches that declaration.
      #      This stops the driver from autonomously burning down any plan handed to it.
      #
      # On any violation: print a clear reason and exit non-zero, having done NO work.

      # Current git branch in the CWD repo (where the agent's commits will land); empty if
      # not inside a git work tree.
      get_current_branch() {
          ${pkgs.git}/bin/git rev-parse --abbrev-ref HEAD 2>/dev/null || echo ""
      }

      # First `Burndown:` header value (e.g. SAFE), trimmed. Empty if absent.
      burndown_plan_marker() {
          ${pkgs.ripgrep}/bin/rg -m1 '^Burndown:' "$PLAN_FILE" 2>/dev/null \
              | ${pkgs.gnused}/bin/sed -E 's/^Burndown:[[:space:]]*//; s/[[:space:]]+$//' || true
      }

      # Declared `Working branch:` value, trimmed. Matches the canonical marker line only
      # (NOT prose like "Working branch for execution:" which has no colon after "branch").
      burndown_plan_branch() {
          ${pkgs.ripgrep}/bin/rg -m1 '^Working branch:' "$PLAN_FILE" 2>/dev/null \
              | ${pkgs.gnused}/bin/sed -E 's/^Working branch:[[:space:]]*//; s/[[:space:]]+$//' || true
      }

      # Enforce both guards. Exits non-zero (no work done) on any violation.
      enforce_burndown_gate() {
          local current_branch
          current_branch=$(get_current_branch)

          # 1. BRANCH GUARD - never bypassable (not even by --force)
          if [[ -z "$current_branch" ]]; then
              echo -e "''${RED}✗ Refusing to run: not inside a git work tree (cannot verify branch).''${NC}"
              echo -e "  The burndown driver commits autonomously and must confirm it is not on main/master."
              exit 1
          fi
          if [[ "$current_branch" == "main" || "$current_branch" == "master" ]]; then
              echo -e "''${RED}✗ Refusing to run on branch: $current_branch (main/master is never allowed).''${NC}"
              echo -e "  The burndown driver commits autonomously under --permission-mode bypassPermissions."
              echo -e "  Switch to the plan's declared working branch first. This guard is NOT bypassable by --force."
              exit 1
          fi

          # 2. OPT-IN GATE - bypassable with --force (interactive/testing only)
          if [[ "$FORCE" == true ]]; then
              echo -e "''${YELLOW}⚠ --force: bypassing the Burndown opt-in gate. Branch guard still enforced (on: $current_branch).''${NC}"
              return 0
          fi

          local marker declared_branch
          marker=$(burndown_plan_marker)
          declared_branch=$(burndown_plan_branch)

          if [[ "$marker" != "SAFE" ]]; then
              echo -e "''${RED}✗ Refusing to run: plan is not opted in for unattended burndown.''${NC}"
              echo -e "  Required header line missing or not SAFE: 'Burndown: SAFE' (found: ''${marker:-<none>})."
              echo -e "  Add 'Burndown: SAFE' and 'Working branch: <branch>' to the plan header, or pass --force (testing only)."
              exit 1
          fi

          if [[ -z "$declared_branch" ]]; then
              echo -e "''${RED}✗ Refusing to run: plan declares no 'Working branch:'.''${NC}"
              echo -e "  A burndown-safe plan must declare its working branch, e.g. 'Working branch: plan-045-foo'."
              exit 1
          fi

          if [[ "$current_branch" != "$declared_branch" ]]; then
              echo -e "''${RED}✗ Refusing to run: current branch ($current_branch) != plan's declared Working branch ($declared_branch).''${NC}"
              echo -e "  Switch to $declared_branch (git switch $declared_branch), or correct the plan header."
              exit 1
          fi

          echo -e "''${GREEN}✓ Burndown gate: opted in (Burndown: SAFE) on declared working branch: $current_branch''${NC}"
      }

      # Parse JSON output from Claude CLI
      # Returns: sets global variables json_type, json_subtype, json_is_error, json_result
      parse_claude_json() {
          local json_output="$1"

          # Extract key fields using jq
          json_type=$(echo "$json_output" | ${pkgs.jq}/bin/jq -r '.type // "unknown"' 2>/dev/null) || json_type="parse_error"
          json_subtype=$(echo "$json_output" | ${pkgs.jq}/bin/jq -r '.subtype // "unknown"' 2>/dev/null) || json_subtype="unknown"
          json_is_error=$(echo "$json_output" | ${pkgs.jq}/bin/jq -r '.is_error // false' 2>/dev/null) || json_is_error="true"
          json_result=$(echo "$json_output" | ${pkgs.jq}/bin/jq -r '.result // ""' 2>/dev/null) || json_result=""
      }

      # Detect rate limiting from JSON output or error text
      # Uses structured JSON fields when available, falls back to text patterns with word boundaries
      is_rate_limited() {
          local json_output="$1"
          local raw_stderr="$2"

          # Check JSON subtype first (most reliable)
          local subtype
          subtype=$(echo "$json_output" | ${pkgs.jq}/bin/jq -r '.subtype // ""' 2>/dev/null) || subtype=""
          if [[ "$subtype" == "rate_limited" || "$subtype" == "rate_limit" ]]; then
              return 0
          fi

          # Check for rate limit in result message
          local result
          result=$(echo "$json_output" | ${pkgs.jq}/bin/jq -r '.result // ""' 2>/dev/null) || result=""
          if echo "$result" | ${pkgs.ripgrep}/bin/rg -qi '\brate.?limit|too many requests|\b429\b|hit your.*limit'; then
              return 0
          fi

          # Check raw stderr for API errors (word boundaries to avoid false positives like line numbers)
          if echo "$raw_stderr" | ${pkgs.ripgrep}/bin/rg -qi '\b429\b|rate.?limit.*error|error.*rate.?limit|too many requests'; then
              return 0
          fi

          return 1
      }

      # List all tasks with their status
      # Output: Task ID | Name | Status | Date | Model (tab-separated for fzf)
      list_all_tasks() {
          # Find all table rows with TASK: status markers
          ${pkgs.ripgrep}/bin/rg '\|\s*TASK:(PENDING|IN_PROGRESS|COMPLETE|SKIPPED|BLOCKED|DEFERRED)\s*\|' "$PLAN_FILE" 2>/dev/null | while read -r line; do
              # Extract columns: | Task | Name | Status | Date | Model |
              local task_id name status date model
              task_id=$(echo "$line" | ${pkgs.gnused}/bin/sed -n 's/^[[:space:]]*|[[:space:]]*\([^|]*\)[[:space:]]*|.*/\1/p' | ${pkgs.coreutils}/bin/tr -d ' ')
              name=$(echo "$line" | ${pkgs.gnused}/bin/sed -n 's/^[[:space:]]*|[^|]*|[[:space:]]*\([^|]*\)[[:space:]]*|.*/\1/p' | ${pkgs.coreutils}/bin/tr -d ' ')
              status=$(echo "$line" | ${pkgs.gnused}/bin/sed -n 's/.*|\s*\(TASK:[A-Z_]*\)\s*|.*/\1/p')
              date=$(echo "$line" | ${pkgs.gnused}/bin/sed -n 's/^[[:space:]]*|[^|]*|[^|]*|[^|]*|[[:space:]]*\([^|]*\)[[:space:]]*|.*/\1/p' | ${pkgs.coreutils}/bin/tr -d ' ')

              # Try to extract model from 5th column
              local col_count
              col_count=$(echo "$line" | ${pkgs.coreutils}/bin/tr -cd '|' | ${pkgs.coreutils}/bin/wc -c)
              if [[ $col_count -ge 6 ]]; then
                  model=$(echo "$line" | ${pkgs.gnused}/bin/sed -n 's/^[[:space:]]*|[^|]*|[^|]*|[^|]*|[^|]*|[[:space:]]*\([^|]*\)[[:space:]]*|.*/\1/p' | ${pkgs.coreutils}/bin/tr -d ' ')
              else
                  model=""
              fi

              # Output tab-separated for easy parsing
              printf "%s\t%s\t%s\t%s\t%s\n" "$task_id" "$name" "$status" "''${date:--}" "''${model:--}"
          done
      }

      # Display formatted task list with status highlighting
      show_task_list() {
          local pending_count=0
          local complete_count=0
          local next_actionable=""

          echo -e "''${CYAN}Tasks in: $PLAN_FILE_ABS''${NC}"
          echo ""
          printf "''${BLUE}%-8s %-30s %-15s %-12s %-10s''${NC}\n" "ID" "Name" "Status" "Date" "Model"
          echo "-------- ------------------------------ --------------- ------------ ----------"

          list_all_tasks | while IFS=$'\t' read -r task_id name status date model; do
              local status_color=""
              local marker=""
              case "$status" in
                  TASK:IN_PROGRESS)
                      status_color="''${MAGENTA}"
                      # IN_PROGRESS always gets priority marker
                      if [[ -z "$next_actionable" ]]; then
                          next_actionable="$task_id"
                      fi
                      marker="►"
                      ;;
                  TASK:PENDING)
                      status_color="''${YELLOW}"
                      pending_count=$((pending_count + 1))
                      if [[ -z "$next_actionable" ]]; then
                          next_actionable="$task_id"
                          marker="→"
                      fi
                      ;;
                  TASK:COMPLETE)
                      status_color="''${GREEN}"
                      complete_count=$((complete_count + 1))
                      ;;
                  TASK:BLOCKED|TASK:DEFERRED|TASK:SKIPPED)
                      status_color="''${RED}"
                      marker="⊘"
                      ;;
                  *)
                      status_color="''${NC}"
                      ;;
              esac
              printf "%-1s ''${CYAN}%-7s''${NC} %-30s ''${status_color}%-15s''${NC} %-12s %-10s\n" \
                  "$marker" "$task_id" "''${name:0:30}" "$status" "$date" "$model"
          done

          echo ""
          # Re-count since subshell vars don't persist
          local p=$(${pkgs.ripgrep}/bin/rg -c '\|\s*TASK:PENDING\s*\|' "$PLAN_FILE" 2>/dev/null || echo "0")
          local ip=$(${pkgs.ripgrep}/bin/rg -c '\|\s*TASK:IN_PROGRESS\s*\|' "$PLAN_FILE" 2>/dev/null || echo "0")
          local c=$(${pkgs.ripgrep}/bin/rg -c '\|\s*TASK:COMPLETE\s*\|' "$PLAN_FILE" 2>/dev/null || echo "0")
          echo -e "''${GREEN}Complete: $c''${NC}  ''${MAGENTA}In Progress: $ip''${NC}  ''${YELLOW}Pending: $p''${NC}"
      }

      # Interactive task selection with fzf
      select_task_with_fzf() {
          if ! command -v ${pkgs.fzf}/bin/fzf &>/dev/null; then
              echo -e "''${RED}fzf not available for interactive selection''${NC}" >&2
              return 1
          fi

          local selected
          selected=$(list_all_tasks | ${pkgs.fzf}/bin/fzf \
              --header="Select task (TAB to multi-select, ENTER to confirm)" \
              --preview="echo 'Task: {1}  Status: {3}'" \
              --preview-window=up:1 \
              --delimiter=$'\t' \
              --with-nth=1,2,3 \
              --ansi \
              --height=50% \
              --reverse \
              --prompt="Task> " \
              --bind="ctrl-a:select-all" \
              | ${pkgs.coreutils}/bin/cut -f1)

          if [[ -n "$selected" ]]; then
              echo "$selected"
          else
              return 1
          fi
      }

      # Get task line by ID, returns empty if not found
      get_task_line_by_id() {
          local target_id="$1"
          ${pkgs.ripgrep}/bin/rg "\|\s*$target_id\s*\|" "$PLAN_FILE" 2>/dev/null | ${pkgs.ripgrep}/bin/rg '\|\s*TASK:(PENDING|IN_PROGRESS|COMPLETE|SKIPPED|BLOCKED|DEFERRED)\s*\|' | head -1
      }

      # Check if a task ID exists and is actionable (PENDING or IN_PROGRESS)
      is_task_actionable() {
          local target_id="$1"
          local line
          line=$(get_task_line_by_id "$target_id")
          [[ -n "$line" ]] && echo "$line" | ${pkgs.ripgrep}/bin/rg -q '\|\s*TASK:(PENDING|IN_PROGRESS)\s*\|'
      }

      # Get model for specific task by ID
      get_task_model_by_id() {
          local target_id="$1"
          local line
          line=$(get_task_line_by_id "$target_id")
          if [[ -z "$line" ]]; then
              echo ""
              return
          fi

          local col_count
          col_count=$(echo "$line" | ${pkgs.coreutils}/bin/tr -cd '|' | ${pkgs.coreutils}/bin/wc -c)
          if [[ $col_count -ge 6 ]]; then
              echo "$line" | ${pkgs.gnused}/bin/sed -n 's/^[[:space:]]*|[^|]*|[^|]*|[^|]*|[^|]*|[[:space:]]*\([^|]*\)[[:space:]]*|.*/\1/p' | ${pkgs.coreutils}/bin/tr -d ' '
          else
              echo ""
          fi
      }

      # run_task: run ONE Claude CLI invocation and map its outcome to a return code. In the default
      # (no --task) path that invocation is a whole frontier LAYER (the orchestrator clears every
      # independent actionable task); with --task it is a single targeted task. (plan 059)
      #
      # Return-code table (consumed by the main-loop `case` below). These map 1:1 onto the
      # Unattended Burndown Contract outcome taxonomy (CLAUDE.md "Unattended Burndown Contract"):
      #
      #   0  COMPLETE              DoD met, changes committed            -> advance to next task
      #   2  RATE_LIMITED          transient API throttle                -> back off, retry (circuit-breaker bounded)
      #   3  ALL_TASKS_DONE        agent confirms nothing actionable     -> clean exit 0
      #   5  ENVIRONMENT_NOT_CAPABLE wrong host / missing toolchain      -> clean exit 0, leave task PENDING
      #   6  USER_INPUT_REQUIRED   needs a human decision                -> clean exit 0, leave task PENDING
      #   7  TASK_ALREADY_COMPLETE (--task) target already done          -> clean exit 0
      #   8  TASK_NOT_FOUND        (--task) target id absent             -> exit 1
      #   9  BLOCKING_FAILURE      task attempted, DoD unmet by a hard   -> default (--on-failure stop): STOP the
      #                            error: startup failure, non-rate-limit   whole run, leave task IN_PROGRESS, exit
      #                            API error, or non-zero CLI exit          non-zero. Legacy (--on-failure skip): log
      #                                                                     and advance.
      #   10 BLOCKED_BY_DEP        a declared dependency is not yet      -> NOT a failure; advance (bounded by a
      #                            COMPLETE; agent declined to attempt      consecutive-blocked guard in the loop)
      #
      # Historical note: prior to plan-045 T2 every `return N` here was collapsed onto its
      # `save_state` line (`save_state ... "status"   return N`), so `return`/`sleep` were passed
      # as positional args to save_state and never executed -- the entire dispatch silently fell
      # through to return 0 ("success"). T2 split the lines so the codes above actually fire.
      run_task() {
          local iteration=$1
          local rate_limit_count=''${2:-0}
          local target_task_id="''${3:-}"  # Optional: specific task ID to run
          local actionable_before=$(actionable_count)

          # Determine task name and model based on whether we have a specific task ID
          local task_name task_model
          if [[ -n "$target_task_id" ]]; then
              task_name="$target_task_id"
              task_model=$(get_task_model_by_id "$target_task_id")
          else
              task_name=$(get_next_task_name)
              task_model=$(get_next_task_model)
          fi

          # Event-journal context (plan-045 T6): record the task and the HEAD SHA *before*
          # this task runs, so the save_state-driven event emitter can show the commit the
          # agent produces (HEAD before -> after) and tag it with the right task name.
          EVENT_TASK_NAME="$task_name"
          EVENT_HEAD_BEFORE="$(git_head)"
          EVENT_COMPLETE_BEFORE="$(complete_count)"  # layer-start completed count (plan 059 T4)

          local timestamp=$(date +"%Y%m%d_%H%M%S")
          # Log file naming: LOG_DIR/YYYYMMDD_HHMMSS_TASKNAME.{log,json}
          # User can tail LOG_DIR/*.log for live output
          local log_base="''${LOG_DIR}/''${timestamp}_''${task_name}"

          # Determine which model to use: CLI override > Model column > account default
          local model_to_use=""
          if [[ -n "$MODEL_OVERRIDE" ]]; then
              model_to_use="$MODEL_OVERRIDE"
          elif [[ -n "$task_model" ]]; then
              model_to_use="$task_model"
          fi

          # Build model flag for claude command
          local model_flag=""
          if [[ -n "$model_to_use" ]]; then
              model_flag="--model $model_to_use"
          fi

          # Single-line compact header (plan 059 T2 - layer model). Default (no --task) = a frontier
          # LAYER: this ONE invocation launches an orchestrating claude -p that clears every
          # independent actionable task this iteration (fans out sub-agents, commits each task, edits
          # the plan TASK markers itself); the next iteration re-reads the plan for the newly-unblocked
          # layer. With --task it is a single targeted task. task_name is the log-file anchor either way
          # (the first actionable row); run_kind labels which mode this invocation is.
          local run_kind="task"
          [[ -z "$target_task_id" ]] && run_kind="frontier layer"
          if [[ -n "$model_to_use" ]]; then
              echo -e "''${GREEN}[''${iteration}] ''${CYAN}''${task_name}''${NC} (''${run_kind}) @ $(date '+%H:%M:%S') ''${YELLOW}(''${actionable_before} actionable)''${NC} ''${BLUE}→ ''${log_base##*/}.*''${NC} ''${YELLOW}[model: ''${model_to_use}]''${NC}"
          else
              echo -e "''${GREEN}[''${iteration}] ''${CYAN}''${task_name}''${NC} (''${run_kind}) @ $(date '+%H:%M:%S') ''${YELLOW}(''${actionable_before} actionable)''${NC} ''${BLUE}→ ''${log_base##*/}.*''${NC}"
          fi

          if [[ "$DRY_RUN" == true ]]; then
              if [[ -z "$target_task_id" ]]; then
                  echo -e "  ''${YELLOW}[DRY RUN] Would launch ONE orchestrating $CLAUDE_CMD -p $model_flag over the whole frontier (shared frontier prompt)''${NC}"
              else
                  echo -e "  ''${YELLOW}[DRY RUN] Would execute: $CLAUDE_CMD -p $model_flag for task $target_task_id''${NC}"
              fi
              return 0
          fi

          # Build prompt - either the single-task prompt (--task) or the shared frontier/layer prompt
          # ($PROMPT) that clears the whole independent frontier this invocation (plan 059)
          local task_prompt
          if [[ -n "$target_task_id" ]]; then
              task_prompt="Read ''${PLAN_FILE_ABS}, find the task with ID \"$target_task_id\" in the Progress Tracking table. Execute it following the task definition in that file. Document findings in the corresponding section. Status transitions: if PENDING, change to \"TASK:IN_PROGRESS\" first and commit, then work, then change to \"TASK:COMPLETE\" with today's date. If already IN_PROGRESS, resume work then change to \"TASK:COMPLETE\" with today's date. Report what you completed and what's next. Commit your changes when done. If the task is already TASK:COMPLETE, output on its own line: TASK_ALREADY_COMPLETE. If no such task ID found, output on its own line: TASK_NOT_FOUND. IMPORTANT: If the task is blocked because a declared dependency is not yet TASK:COMPLETE, do NOT attempt it; output on its own line: BLOCKED_BY_DEP followed by which dependency is incomplete. This is NOT a failure. IMPORTANT: If you determine the task cannot be executed on the current host (e.g., requires Nix but running on Termux, or requires specific tools not available), output on its own line: ENVIRONMENT_NOT_CAPABLE followed by a brief explanation. Do NOT mark the task complete - leave its status unchanged. IMPORTANT: If the task is marked as 'Interactive' in the plan file, or requires user decisions/choices before proceeding, output on its own line: USER_INPUT_REQUIRED followed by the questions/options. Do NOT mark it complete - leave its status unchanged for interactive session via /next-task. CRITICAL: Do NOT invent 'alternative approaches' or workarounds to tasks. If a task has prerequisites that aren't met, that task is ENVIRONMENT_NOT_CAPABLE. Complete the task as defined or mark it not capable - no workarounds. IMPORTANT: Do not include ready-to-paste prompts or continuation templates in your response."
          else
              task_prompt="$PROMPT"
          fi

          local json_output
          local raw_stderr
          local exit_code=0

          # Capture JSON output to stdout, stderr separately for error analysis
          # Using --output-format json for structured response parsing
          #
          # CLAUDE_BURNDOWN=1 (plan 045 T5/D7): tells the 044 SessionStart resume hook
          # to no-op. A fresh `claude -p` fires SessionStart with source=startup
          # (empirically verified 2026-06-21), which the hook's matcher
          # (startup|resume|clear|compact) matches; without this signal it would re-inject
          # the active-plan task block on top of the task prompt below (double-drive).
          # The env var propagates through the wrapper to the hook subprocess (verified).
          {
              json_output=$(CLAUDE_BURNDOWN=1 $CLAUDE_CMD -p $model_flag --output-format json --permission-mode bypassPermissions "$task_prompt" 2>"''${log_base}.stderr")
              exit_code=$?
          } || exit_code=$?

          raw_stderr=$(cat "''${log_base}.stderr" 2>/dev/null || echo "")

          # Save JSON output
          echo "$json_output" > "''${log_base}.json"

          # Create human-readable log with result text
          {
              echo "=== ''${task_name} - $(date '+%Y-%m-%d %H:%M:%S') ==="
              echo "Exit code: $exit_code"
              echo ""
              if [[ -n "$json_output" ]]; then
                  echo "=== Claude Response ==="
                  echo "$json_output" | ${pkgs.jq}/bin/jq -r '.result // "No result field"' 2>/dev/null || echo "$json_output"
              fi
              if [[ -n "$raw_stderr" ]]; then
                  echo ""
                  echo "=== Stderr ==="
                  echo "$raw_stderr"
              fi
          } > "''${log_base}.log"

          # Parse JSON response
          parse_claude_json "$json_output"

          # PRIORITY 1: Check for startup/configuration errors (non-zero exit before JSON)
          # These indicate Claude couldn't even start properly
          if [[ $exit_code -ne 0 && "$json_type" == "parse_error" ]]; then
              echo -e "  ''${RED}✗ ''${task_name}: Claude failed to start (exit: $exit_code)''${NC}"
              if [[ -n "$raw_stderr" ]]; then
                  echo -e "    ''${RED}$(echo "$raw_stderr" | head -1)''${NC}"
              fi

              # Check if it's a rate limit at the API level
              if is_rate_limited "$json_output" "$raw_stderr"; then
                  local next_attempt=$((rate_limit_count + 1))
                  echo -e "  ''${YELLOW}⏳ Rate limited (''${next_attempt}/''${MAX_CONSECUTIVE_RATE_LIMITS}), waiting ''${RATE_LIMIT_WAIT}s...''${NC}"
                  save_state "$iteration" "rate_limited"
                  sleep $RATE_LIMIT_WAIT
                  return 2
              fi

              save_state "$iteration" "startup_error"
              return 9
          fi

          # PRIORITY 2: Check JSON is_error field (most reliable for API errors)
          if [[ "$json_is_error" == "true" ]]; then
              echo -e "  ''${RED}✗ ''${task_name}: API error ($json_subtype)''${NC}"

              # Check for rate limiting via structured fields
              if is_rate_limited "$json_output" "$raw_stderr"; then
                  local next_attempt=$((rate_limit_count + 1))
                  echo -e "  ''${YELLOW}⏳ Rate limited (''${next_attempt}/''${MAX_CONSECUTIVE_RATE_LIMITS}), waiting ''${RATE_LIMIT_WAIT}s...''${NC}"
                  save_state "$iteration" "rate_limited"
                  sleep $RATE_LIMIT_WAIT
                  return 2
              fi

              save_state "$iteration" "api_error_$json_subtype"
              return 9
          fi

          # PRIORITY 3: Check protocol sentinels in result text (defined in our prompt)
          # IMPORTANT: Match only at line start to avoid false positives from code blocks,
          # ready-to-paste prompts, or quoted instructions that mention these tokens

          # PRIORITY 3a: orchestrator-signalled per-LAYER blocking failure (plan 059 T3). The frontier
          # orchestrator emits "BLOCKING_FAILURE <taskid>" on its own line when a task hit a HARD error
          # (build/test regression, crash, missing non-dependency prerequisite); it leaves that task
          # TASK:IN_PROGRESS and starts no further tasks, while the independents it already finished stay
          # committed. Map it to return 9 so the main-loop case applies the failure policy: --on-failure
          # stop (default) halts the whole run leaving the task IN_PROGRESS and the EXIT trap writes
          # HANDOFF.md; --on-failure skip advances. Checked before the other sentinels so a real failure is
          # never masked by a co-emitted line.
          if echo "$json_result" | ${pkgs.ripgrep}/bin/rg -q '^BLOCKING_FAILURE'; then
              local failed_task
              failed_task=$(echo "$json_result" | ${pkgs.ripgrep}/bin/rg -m1 '^BLOCKING_FAILURE' | ${pkgs.gnused}/bin/sed -E 's/^BLOCKING_FAILURE[[:space:]]*//; s/[[:space:]]+$//')
              echo -e "  ''${RED}✗ ''${task_name}: blocking failure in the layer (failed task: ''${failed_task:-unknown})''${NC}"
              save_state "$iteration" "blocking_failure"
              return 9
          fi

          # Blocked by an incomplete declared dependency - NOT a failure. The agent declined to
          # attempt the task because a task it depends on is not yet COMPLETE. Advance to the next
          # actionable task; the main loop bounds repeated blocks so a wholly-blocked frontier
          # cannot spin forever.
          if echo "$json_result" | ${pkgs.ripgrep}/bin/rg -q '^BLOCKED_BY_DEP'; then
              echo -e "  ''${YELLOW}⏸ ''${task_name}: blocked by an incomplete dependency''${NC}"
              save_state "$iteration" "blocked_by_dep"
              return 10
          fi

          # Environment not capable - skip this task, leave PENDING for another host
          if echo "$json_result" | ${pkgs.ripgrep}/bin/rg -q '^ENVIRONMENT_NOT_CAPABLE'; then
              echo -e "  ''${YELLOW}⊘ ''${task_name}: requires different host''${NC}"
              save_state "$iteration" "environment_not_capable"
              return 5
          fi

          # User input required - interactive task, needs manual completion via /next-task
          if echo "$json_result" | ${pkgs.ripgrep}/bin/rg -q '^USER_INPUT_REQUIRED'; then
              echo -e "  ''${YELLOW}⌨ ''${task_name}: requires user input (use /next-task interactively)''${NC}"
              save_state "$iteration" "user_input_required"
              return 6
          fi

          # All tasks done
          if echo "$json_result" | ${pkgs.ripgrep}/bin/rg -q '^ALL_TASKS_DONE'; then
              local actionable_after=$(actionable_count)
              if [[ "$actionable_after" == "0" ]]; then
                  echo -e "  ''${GREEN}✓ All tasks complete''${NC}"
                  save_state "$iteration" "all_complete"
                  return 3
              fi
          fi

          # Task already complete (--task specific)
          if echo "$json_result" | ${pkgs.ripgrep}/bin/rg -q '^TASK_ALREADY_COMPLETE'; then
              echo -e "  ''${YELLOW}⊘ ''${task_name}: already complete''${NC}"
              save_state "$iteration" "task_already_complete"
              return 7
          fi

          # Task not found (--task specific)
          if echo "$json_result" | ${pkgs.ripgrep}/bin/rg -q '^TASK_NOT_FOUND'; then
              echo -e "  ''${RED}✗ ''${task_name}: not found in plan file''${NC}"
              save_state "$iteration" "task_not_found"
              return 8
          fi

          # PRIORITY 4: Success path - exit code 0 and type is "result" with subtype "success"
          if [[ $exit_code -eq 0 && "$json_type" == "result" && "$json_subtype" == "success" ]]; then
              local actionable_after=$(actionable_count)
              echo -e "  ''${GREEN}✓ ''${task_name} complete''${NC} (''${actionable_before} → ''${actionable_after} actionable)"
              save_state "$iteration" "complete"
              return 0
          fi

          # PRIORITY 5: Non-zero exit code with valid JSON (task execution failed)
          if [[ $exit_code -ne 0 ]]; then
              echo -e "  ''${RED}✗ ''${task_name} failed''${NC} (exit: $exit_code)"
              save_state "$iteration" "failed"
              return 9
          fi

          # FALLBACK: Unexpected state - treat as success if we got here with exit 0
          local actionable_after=$(actionable_count)
          echo -e "  ''${YELLOW}? ''${task_name} completed (unexpected format)''${NC}"
          save_state "$iteration" "complete_unexpected"
          return 0
      }

      # Handle --list mode: show task status and optionally select with fzf
      if [[ "$LIST_TASKS" == true ]]; then
          show_task_list
          echo ""

          # If interactive terminal, offer fzf selection
          if [[ -t 0 && -t 1 ]]; then
              echo -e "''${BLUE}Press Enter to select a task with fzf, or Ctrl+C to exit...''${NC}"
              read -r
              selected=$(select_task_with_fzf) || exit 0
              if [[ -n "$selected" ]]; then
                  TASK_ID="$selected"
                  echo -e "''${GREEN}Selected: $TASK_ID''${NC}"
              fi
          fi

          # If no task selected (non-interactive or user cancelled), just exit
          if [[ -z "$TASK_ID" ]]; then
              exit 0
          fi
      fi

      # Header
      echo -e "''${GREEN}"
      cat << 'BANNER'
      ╔═══════════════════════════════════════════════════════╗
      ║       Claude Code Task Runner                         ║
      ║       Ctrl+C to gracefully stop                       ║
      ╚═══════════════════════════════════════════════════════╝
      BANNER
      echo -e "''${NC}"

      echo "Plan file: $PLAN_FILE_ABS"
      echo "Account: $ACCOUNT_DISPLAY ($CLAUDE_CMD)"

      # Display mode with task ID if specified
      if [[ -n "$TASK_ID" ]]; then
          echo "Mode: $MODE (starting with task: $TASK_ID)"
      else
          echo "Mode: $MODE $([ "$MODE" = "count" ] && echo "($COUNT)")"
      fi

      INITIAL_PENDING=$(pending_count)
      INITIAL_IN_PROGRESS=$(in_progress_count)
      INITIAL_ACTIONABLE=$(actionable_count)
      echo "Actionable tasks: $INITIAL_ACTIONABLE (in-progress: $INITIAL_IN_PROGRESS, pending: $INITIAL_PENDING)"
      echo "Delay: ''${DELAY_BETWEEN_TASKS}s"
      echo "Safety limits: ''${MAX_ITERATIONS} iterations, ''${MAX_RUNTIME_HOURS}h runtime"
      echo "Event log: $EVENTS_LOG (tail -f to watch transitions)"
      echo ""

      # Validate --task ID if specified
      if [[ -n "$TASK_ID" ]]; then
          if ! get_task_line_by_id "$TASK_ID" &>/dev/null || [[ -z "$(get_task_line_by_id "$TASK_ID")" ]]; then
              echo -e "''${RED}Error: Task '$TASK_ID' not found in plan file''${NC}"
              echo "Use --list to see available tasks"
              exit 1
          fi
          if ! is_task_actionable "$TASK_ID"; then
              echo -e "''${YELLOW}Warning: Task '$TASK_ID' is not PENDING or IN_PROGRESS (may already be complete)''${NC}"
          fi
      fi

      # Pre-flight validation
      if [[ "$INITIAL_ACTIONABLE" == "0" ]]; then
          echo -e "''${GREEN}No actionable tasks found (no PENDING or IN_PROGRESS). Nothing to do.''${NC}"
          save_state "0" "no_actionable"
          exit 0
      fi

      # Validate plan file format
      if ! ${pkgs.ripgrep}/bin/rg -q '^\|\s*(Task|#)\s*\|' "$PLAN_FILE"; then
          echo -e "''${YELLOW}Warning: Plan file may not have standard Progress Tracking table''${NC}"
      fi

      if ${pkgs.ripgrep}/bin/rg -q '\|\s*Pending\s*\|' "$PLAN_FILE" && ! ${pkgs.ripgrep}/bin/rg -q '\|\s*TASK:(PENDING|IN_PROGRESS)\s*\|' "$PLAN_FILE"; then
          echo -e "''${YELLOW}Warning: Plan file uses 'Pending' instead of 'TASK:PENDING'''''${NC}"
          echo -e "''${YELLOW}Please update status tokens for reliable matching''${NC}"
      fi

      # Enhanced dry-run: show detailed execution preview
      if [[ "$DRY_RUN" == true ]]; then
          echo -e "''${YELLOW}=== DRY RUN MODE ===''${NC}"
          echo ""

          # Determine which task would run (no 'local' - we're at script top level)
          preview_task_id=""
          preview_task_model=""
          preview_model_source=""
          preview_effective_model=""
          preview_scope=""

          if [[ -n "$TASK_ID" ]]; then
              preview_task_id="$TASK_ID"
              preview_task_model=$(get_task_model_by_id "$TASK_ID")
              preview_scope="single task: $TASK_ID"
          else
              preview_task_id=$(get_next_task_name)
              preview_task_model=$(get_next_task_model)
              # Default path is a frontier LAYER, not one row (plan 059 T2): the orchestrator clears
              # every independent actionable task this iteration. Show that, and note the model is
              # anchored on the first actionable row.
              preview_scope="frontier layer ($INITIAL_ACTIONABLE actionable; model anchored on first row: $preview_task_id)"
          fi

          # Determine effective model
          if [[ -n "$MODEL_OVERRIDE" ]]; then
              preview_model_source="CLI --model flag"
              preview_effective_model="$MODEL_OVERRIDE"
          elif [[ -n "$preview_task_model" ]]; then
              preview_model_source="Plan file Model column"
              preview_effective_model="$preview_task_model"
          else
              preview_model_source="Account default"
              preview_effective_model="(default)"
          fi

          echo -e "''${CYAN}Execution Preview:''${NC}"
          echo "  Scope:       $preview_scope"
          echo "  Model:       $preview_effective_model ($preview_model_source)"
          echo "  Claude cmd:  $CLAUDE_CMD"
          echo "  Event log:   $EVENTS_LOG"
          if [[ "$ON_FAILURE" == "stop" ]]; then
              echo "  On failure:  stop (a blocking failure halts the whole run, leaves task IN_PROGRESS)"
          else
              echo "  On failure:  skip (legacy: advance past a blocking failure)"
          fi
          # Burndown gate preview (plan-045 T3) - informational; dry-run does no work so it
          # never exits on a gate violation, but it shows what a real run would enforce.
          preview_branch=$(get_current_branch)
          echo "  Branch:      ''${preview_branch:-<not-a-git-repo>}"
          if [[ "$FORCE" == true ]]; then
              echo "  Burndown gate: BYPASSED (--force); branch guard (no main/master) still applies"
          else
              preview_marker=$(burndown_plan_marker)
              preview_declared=$(burndown_plan_branch)
              echo "  Burndown gate: marker=''${preview_marker:-<none>} declared-branch=''${preview_declared:-<none>}"
          fi
          echo ""
          echo -e "''${CYAN}Would execute:''${NC}"
          if [[ "$preview_effective_model" != "(default)" ]]; then
              echo "  CLAUDE_BURNDOWN=1 $CLAUDE_CMD -p --model $preview_effective_model --output-format json --permission-mode bypassPermissions <prompt>"
          else
              echo "  CLAUDE_BURNDOWN=1 $CLAUDE_CMD -p --output-format json --permission-mode bypassPermissions <prompt>"
          fi
          echo ""
          echo -e "''${CYAN}Frontier prompt (truncated):''${NC}"
          echo "  ''${PROMPT:0:200}..."
          exit 0
      fi

      # Burndown opt-in gate + branch isolation (plan-045 T3). Enforced HERE - after the
      # --dry-run early-exit (preview only) and the --list-only early-exit (inspection only),
      # but before the main loop touches anything. This is the single choke point for every
      # path that actually executes tasks (normal run, -n/-a/-c, and --list -> fzf -> run).
      # On a violation it exits non-zero having done NO work (no claude call, no commits).
      enforce_burndown_gate
      echo ""

      # Create the log directory only now that the gate has passed and a real run is
      # committed (a refused/aborted pre-flight leaves no empty dir). (plan-045 polish)
      mkdir -p "$LOG_DIR"

      # 044 substrate integration (plan-045 T4). Now that the gate has passed and we are
      # committed to a real run: (c) point .session-state/active-plan at this plan for the run's
      # duration, and (b) arm the HANDOFF.md EXIT trap so ANY subsequent stop leaves a
      # rehydration breadcrumb. Both are deliberately AFTER the gate so a refused/aborted
      # pre-flight never writes substrate files.
      write_active_plan
      HANDOFF_ARMED=true
      trap 'write_handoff' EXIT
      task_counter=0  # referenced by write_handoff (and the INT trap) before the main loop sets it

      # Open the event journal for this run (plan-045 T6): a run_start marker delimits this
      # run from prior ones in the durable, append-only events.jsonl and records the starting
      # HEAD + plan + branch + failure policy so a partial burndown is fully reconstructable.
      EVENT_HEAD_BEFORE="$(git_head)"
      EVENT_COMPLETE_BEFORE="$(complete_count)"  # so the run_start marker records completed=0 (plan 059 T4)
      append_event "run_start" "-" "0"

      # Trap Ctrl+C (the EXIT trap above also fires on this path's `exit 130`, writing HANDOFF.md)
      trap 'print_exit_summary "Interrupted by user (Ctrl+C)" "$task_counter"; save_state "$task_counter" "interrupted"; exit 130' INT

      # Main loop (task_counter initialized above, before the traps that reference it)
      retries=0
      consecutive_rate_limits=0
      consecutive_blocked=0  # Bounds BLOCKED_BY_DEP advances so a stuck frontier can't spin forever
      specific_task_done=false  # Track if we've run the --task specified task

      while true; do
          actionable=$(actionable_count)

          # Check: all complete (no PENDING or IN_PROGRESS tasks remain)
          if [[ "$actionable" == "0" ]]; then
              print_exit_summary "All tasks completed successfully" "$task_counter"
              save_state "$task_counter" "all_complete"
              exit 0
          fi

          # Check: max iterations
          if [[ $task_counter -ge $MAX_ITERATIONS ]]; then
              print_exit_summary "Iteration limit reached (''${MAX_ITERATIONS} tasks)" "$task_counter"
              save_state "$task_counter" "max_iterations"
              exit 1
          fi

          # Check: max runtime
          runtime=$(($(date +%s) - START_TIME))
          max_runtime_seconds=$((MAX_RUNTIME_HOURS * 3600))
          if [[ $runtime -ge $max_runtime_seconds ]]; then
              print_exit_summary "Runtime limit reached (''${MAX_RUNTIME_HOURS} hours)" "$task_counter"
              save_state "$task_counter" "max_runtime"
              exit 1
          fi

          # Check: mode limits
          if [[ "$MODE" == "single" && $task_counter -ge 1 ]]; then
              break
          fi

          if [[ "$MODE" == "count" && $task_counter -ge $COUNT ]]; then
              break
          fi

          task_counter=$((task_counter + 1))

          # Determine what this iteration runs (plan 059 T2 - layer model):
          # - With --task on the first iteration: run that ONE specific task (single-task path,
          #   deliberately unchanged - it stays per-task).
          # - Otherwise: launch ONE orchestrating claude -p over the whole independent FRONTIER (a
          #   layer). That single invocation clears every mutually-independent actionable task this
          #   iteration - fanning out sub-agents, committing each task, and editing the plan TASK
          #   markers itself (the shared frontier prompt in $PROMPT drives it). We no longer advance a
          #   cursor one row per iteration; the next iteration simply re-reads the plan to pick up the
          #   newly-unblocked layer. (Per-layer failure/journal/termination are refined in T3/T4/T5.)
          current_task_id=""
          if [[ -n "$TASK_ID" && "$specific_task_done" == false ]]; then
              current_task_id="$TASK_ID"
              specific_task_done=true
          fi

          # NOTE: run_task must not abort the script via `set -e` when it returns a non-zero
          # code (3/5/6/8/9/...). Capture the code with `|| result=$?` so the case below can
          # dispatch it. (Before plan-045 T2 the collapsed `return` bug made run_task always
          # return 0, which is why this guard was not previously needed.)
          # Progress snapshot for the layer-model termination guard (plan 059 T5): capture the actionable
          # count and HEAD before the orchestrator invocation, so the case below can tell whether this layer
          # actually made progress (a task reached COMPLETE -> actionable drops, or a commit landed -> HEAD
          # moves). Used to clean-exit a stalled or wholly-blocked frontier instead of spinning.
          iter_actionable_before=$(actionable_count)
          iter_head_before=$(git_head)

          result=0
          run_task $task_counter $consecutive_rate_limits "$current_task_id" || result=$?

          iter_actionable_after=$(actionable_count)
          iter_head_after=$(git_head)
          layer_made_progress=false
          if [[ "$iter_actionable_after" -lt "$iter_actionable_before" || "$iter_head_after" != "$iter_head_before" ]]; then
              layer_made_progress=true
          fi

          case $result in
              0)  # Success
                  retries=0
                  consecutive_rate_limits=0
                  consecutive_blocked=0
                  if [[ "$layer_made_progress" == true ]]; then
                      COMPLETED_COUNT=$((COMPLETED_COUNT + 1))  # a layer that actually advanced
                  elif [[ "$MODE" == "all" || "$MODE" == "continuous" ]]; then
                      # No-progress guard (plan 059 T5): under the layer model a successful iteration should
                      # have cleared at least one task or moved HEAD. If a layer returns success but made NO
                      # progress in a continuing mode, the frontier is stalled (e.g. everything remaining is
                      # Interactive, or the orchestrator could do nothing without emitting a sentinel);
                      # clean-exit rather than spin to the iteration limit. Not a failure.
                      print_exit_summary "Frontier stalled (layer completed with no progress)" "$task_counter"
                      save_state "$task_counter" "no_progress"
                      exit 0
                  fi
                  ;;
              2)  # Rate limited
                  task_counter=$((task_counter - 1))
                  retries=$((retries + 1))
                  consecutive_rate_limits=$((consecutive_rate_limits + 1))

                  # Circuit breaker
                  if [[ $consecutive_rate_limits -ge $MAX_CONSECUTIVE_RATE_LIMITS ]]; then
                      print_exit_summary "Rate limit circuit breaker (''${MAX_CONSECUTIVE_RATE_LIMITS} consecutive)" "$task_counter"
                      save_state "$task_counter" "rate_limit_circuit_breaker"
                      exit 1
                  fi

                  if [[ $retries -ge $MAX_RETRIES ]]; then
                      print_exit_summary "Retry limit reached (''${MAX_RETRIES} attempts)" "$task_counter"
                      save_state "$task_counter" "max_retries"
                      exit 1
                  fi
                  continue
                  ;;
              3)  # All complete
                  print_exit_summary "All tasks completed (confirmed by Claude)" "$task_counter"
                  exit 0
                  ;;
              4)  # Permission required - user interaction needed
                  task_counter=$((task_counter - 1))  # Don't count as attempt
                  print_exit_summary "Stopped: Claude requires write permission" "$task_counter"
                  save_state "$task_counter" "permission_required"
                  exit 1
                  ;;
              5)  # Environment not capable - task requires different host
                  task_counter=$((task_counter - 1))  # Don't count as attempt
                  print_exit_summary "Task requires different host (ENVIRONMENT_NOT_CAPABLE)" "$task_counter"
                  save_state "$task_counter" "environment_not_capable"
                  exit 0  # Exit cleanly - user should run on appropriate host
                  ;;
              6)  # User input required - interactive task
                  task_counter=$((task_counter - 1))  # Don't count as attempt
                  print_exit_summary "Task requires user input - run /next-task interactively" "$task_counter"
                  save_state "$task_counter" "user_input_required"
                  exit 0  # Exit cleanly - user should run /next-task manually
                  ;;
              7)  # Task already complete (--task specific)
                  task_counter=$((task_counter - 1))  # Don't count as attempt
                  print_exit_summary "Specified task already complete" "$task_counter"
                  save_state "$task_counter" "task_already_complete"
                  exit 0  # Exit cleanly - task was already done
                  ;;
              8)  # Task not found (--task specific)
                  task_counter=$((task_counter - 1))  # Don't count as attempt
                  print_exit_summary "Specified task not found in plan file" "$task_counter"
                  save_state "$task_counter" "task_not_found"
                  exit 1  # Exit with error - task ID was invalid
                  ;;
              9)  # BLOCKING-FAILURE - task attempted, DoD unmet by a hard error (§4 taxonomy)
                  if [[ "$ON_FAILURE" == "skip" ]]; then
                      # Legacy opt-in: advance despite the failure (Mode-A-style best-effort)
                      retries=0
                      consecutive_rate_limits=0
                      echo -e "''${YELLOW}⚠ ''${task_name:-task} failed; continuing (--on-failure skip)''${NC}"
                  else
                      # Default policy: STOP THE WHOLE RUN. Leave the task as the agent left it
                      # (typically TASK:IN_PROGRESS) so a resume re-attempts it; do NOT advance.
                      # The EXIT trap (plan-045 T4) writes .session-state/HANDOFF.md with this stop's
                      # reason/status as the run unwinds, so a fresh session rehydrates the failure.
                      echo -e "''${RED}✗ Blocking failure - stopping run (--on-failure stop). Task left IN_PROGRESS.''${NC}"
                      print_exit_summary "Blocking failure (stopped; task left IN_PROGRESS)" "$task_counter"
                      save_state "$task_counter" "blocking_failure"
                      exit 1
                  fi
                  ;;
              10) # BLOCKED-BY-DEP - a declared dependency is not yet COMPLETE; NOT a failure.
                  consecutive_rate_limits=0
                  # Layer-model termination (plan 059 T5): the orchestrator evaluated the WHOLE frontier this
                  # invocation. If the blocked layer made NO progress, the remaining frontier is wholly
                  # dep-blocked and re-invoking cannot help - clean-exit now (not a failure) instead of
                  # spinning. If it DID make progress (cleared some, only the remainder is blocked), continue:
                  # the next layer may be newly actionable. The consecutive-block bound stays as a backstop
                  # against a pathological blocked-with-progress loop.
                  if [[ "$layer_made_progress" == false ]]; then
                      print_exit_summary "Remaining frontier blocked by incomplete dependencies" "$task_counter"
                      save_state "$task_counter" "blocked_by_dep"
                      exit 0
                  fi
                  consecutive_blocked=$((consecutive_blocked + 1))
                  if [[ $consecutive_blocked -ge $MAX_RETRIES ]]; then
                      print_exit_summary "Remaining tasks blocked by incomplete dependencies" "$task_counter"
                      save_state "$task_counter" "blocked_by_dep"
                      exit 0  # Clean exit - not a failure; resolve the deps then re-run
                  fi
                  ;;
              *)  # Unknown/unexpected return code - treat as a blocking failure (fail safe = stop)
                  echo -e "''${RED}✗ Unexpected run_task result ($result) - treating as blocking failure''${NC}"
                  print_exit_summary "Unexpected failure (run_task returned $result)" "$task_counter"
                  save_state "$task_counter" "unexpected_$result"
                  exit 1
                  ;;
          esac

          # Delay before next
          if [[ "$DRY_RUN" == true ]]; then
              break
          fi

          if [[ "$MODE" != "single" ]]; then
              remaining=$(actionable_count)
              if [[ $remaining -gt 0 ]]; then
                  echo -e "''${BLUE}Next task in ''${DELAY_BETWEEN_TASKS}s... ($remaining actionable)''${NC}"
                  sleep $DELAY_BETWEEN_TASKS
              fi
          fi
      done

      # Normal exit
      print_exit_summary "Requested tasks completed" "$task_counter"
    '';

in
{
  options.programs.claude-code.taskAutomation = {
    enable = mkEnableOption "Claude Code task automation (run-tasks script and /next-task command)";

    safetyLimits = {
      maxIterations = mkOption {
        type = types.int;
        default = 100;
        description = "Maximum number of task iterations before stopping";
      };

      maxRuntimeHours = mkOption {
        type = types.int;
        default = 8;
        description = "Maximum total runtime in hours";
      };

      maxConsecutiveRateLimits = mkOption {
        type = types.int;
        default = 5;
        description = "Circuit breaker threshold for consecutive rate limits";
      };

      rateLimitWaitSeconds = mkOption {
        type = types.int;
        default = 300;
        description = "Seconds to wait after hitting a rate limit";
      };

      maxRetries = mkOption {
        type = types.int;
        default = 3;
        description = "Maximum retries for a single task after rate limits";
      };

      delayBetweenTasks = mkOption {
        type = types.int;
        default = 10;
        description = "Seconds to wait between tasks";
      };
    };

    logDirectory = mkOption {
      type = types.str;
      default = ".claude-task-logs";
      description = "Directory for task execution logs (relative to current working directory)";
    };

    stateFile = mkOption {
      type = types.str;
      default = ".claude-task-state";
      description = "File for persisting task runner state (relative to current working directory)";
    };
  };

  config = mkIf (cfg.enable && taskCfg.enable) {
    # Generate run-tasks-<account> scripts for each enabled account
    # e.g., run-tasks-max, run-tasks-pro, run-tasks-work
    home.packages = mapAttrsToList
      (accountName: account:
        mkRunTasksScript {
          inherit accountName;
          displayName = account.displayName or "Claude ${accountName}";
          claudeWrapper = "claude${accountName}";
        }
      )
      (filterAttrs (_: account: account.enable) cfg.accounts);

    # Deploy /next-task slash command to each enabled account's commands/ directory
    # Use cfg.nixcfgPath for consistency with memory-commands.nix (fixes symlink creation)
    home.file = mkMerge (
      # Slash commands
      (mapAttrsToList
        (accountName: account:
          if account.enable then {
            "${cfg.nixcfgPath}/claude-runtime/.claude-${accountName}/commands/next-task.md" = {
              text = nextTaskMd;
            };
          } else { }
        )
        cfg.accounts)
      ++
      # Zsh completions
      (mapAttrsToList
        (accountName: account:
          if account.enable then {
            ".local/share/zsh/site-functions/_run-tasks-${accountName}" = {
              source = mkZshCompletion { inherit accountName; };
            };
          } else { }
        )
        cfg.accounts)
      ++
      # Bash completions
      (mapAttrsToList
        (accountName: account:
          if account.enable then {
            ".local/share/bash-completion/completions/run-tasks-${accountName}" = {
              source = mkBashCompletion { inherit accountName; };
            };
          } else { }
        )
        cfg.accounts)
    );
  };
}
