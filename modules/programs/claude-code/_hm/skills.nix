# Skills module for Claude Code
# Manages built-in and custom skills that extend Claude's capabilities
#
# Skills are deployed to each account's skills/ directory and are
# automatically discovered by Claude Code.
#
# Usage:
#   programs.claude-code.skills = {
#     enable = true;
#     builtins.adr-writer = true;  # Enable the ADR writing skill
#     custom = {
#       my-skill = {
#         description = "Does something useful";
#         skillContent = "# My Skill\n\nContent here...";
#       };
#     };
#   };

{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.programs.claude-code;
  skillsCfg = cfg.skills;
  inherit (cfg) nixcfgPath;
  runtimePath = "${nixcfgPath}/claude-runtime";

  # Built-in skill definitions - files stored alongside this module
  builtinSkillDefs = {
    adr-writer = {
      name = "adr-writer";
      description = "Guide writing Architecture Decision Records (ADRs) following the Design It! methodology. Use when creating ADRs, documenting architecture decisions, recording technical decisions, or when someone asks about ADR format or templates.";
      files = {
        "SKILL.md" = ./skills/adr-writer/SKILL.md;
        "REFERENCE.md" = ./skills/adr-writer/REFERENCE.md;
      };
    };
    mikrotik-management = {
      name = "mikrotik-management";
      description = "Automate Mikrotik RouterOS configuration for VLANs, bridges, ports, and IP addressing. Use for network infrastructure setup, switch configuration, or RouterOS management tasks.";
      files = {
        "SKILL.md" = ./skills/mikrotik-management/SKILL.md;
        "REFERENCE.md" = ./skills/mikrotik-management/REFERENCE.md;
        "test-cases.md" = ./skills/mikrotik-management/test-cases.md;
        "examples/README.md" = ./skills/mikrotik-management/examples/README.md;
        "commands/README.md" = ./skills/mikrotik-management/commands/README.md;
      };
    };
    diagram = {
      name = "diagram";
      description = "Create, edit, and convert diagrams. Auto-selects format: Mermaid for simple flows/trees, DrawIO for complex architecture/comparisons. Supports .drawio, .drawio.svg, Mermaid, and ASCII input. Use for architecture diagrams, flowcharts, visualizations, or any diagram task.";
      files = {
        "SKILL.md" = ./skills/diagram/SKILL.md;
        "REFERENCE.md" = ./skills/diagram/REFERENCE.md;
        "drawio_gen.py" = ./skills/diagram/drawio_gen.py;
        # Deterministic structural linter (pre-render gate) and Graphviz
        # auto-layout for dense graphs. Vendored+adapted from drawio-skill (MIT).
        "validate.py" = ./skills/diagram/validate.py;
        "autolayout.py" = ./skills/diagram/autolayout.py;
        # Official draw.io shape search + AI/LLM brand logos. Scripts MIT;
        # bundled data Apache-2.0 (shapes) / MIT (icon names) — see data/.
        "shapesearch.py" = ./skills/diagram/shapesearch.py;
        "aiicons.py" = ./skills/diagram/aiicons.py;
        "data/shape-index.json.gz" = ./skills/diagram/data/shape-index.json.gz;
        "data/lobe-icons.json" = ./skills/diagram/data/lobe-icons.json;
        "data/SHAPE-INDEX-NOTICE.md" = ./skills/diagram/data/SHAPE-INDEX-NOTICE.md;
      };
    };
    screencast = {
      name = "screencast";
      description = "Record terminal sessions and post-process them into standalone, narration-free screencasts. Use when asked to record a terminal demo, capture a CLI session for a presentation, compress/annotate a recording, turn a session into a GIF/MP4, or embed a terminal recording in an HTML deck. Built on asciinema + agg + ffmpeg.";
      files = {
        "SKILL.md" = ./skills/screencast/SKILL.md;
        "scripts/record.sh" = ./skills/screencast/scripts/record.sh;
        "scripts/annotate.py" = ./skills/screencast/scripts/annotate.py;
        "scripts/embed.sh" = ./skills/screencast/scripts/embed.sh;
      };
    };
    windows-vpn-dns = {
      name = "windows-vpn-dns";
      description = "Diagnose and fix Windows-host DNS / name resolution failing while WSL resolves fine, when a corporate VPN (GlobalProtect / PANGP) is connected. Use when internet or internal/corporate names work inside WSL but intermittently fail in Windows browsers/apps, when the VPN is up and Windows name resolution is flaky, or for the classic \"works in WSL, not in Windows\" split-tunnel DNS race.";
      files = {
        "SKILL.md" = ./skills/windows-vpn-dns/SKILL.md;
        "diagnose.sh" = ./skills/windows-vpn-dns/diagnose.sh;
        "fix-dns.ps1" = ./skills/windows-vpn-dns/fix-dns.ps1;
      };
    };
    ci-pipeline-monitoring = {
      name = "ci-pipeline-monitoring";
      description = "Monitor a CI/CD pipeline by PROGRESS (not poll-for-completion) - event-driven watcher that wakes on stage transitions and failures, gives heartbeat updates during long jobs, and validates artifacts as it goes. Use when watching/babysitting a GitLab or GitHub Actions pipeline, waiting on a build/deploy/test job, or reporting CI progress to the user.";
      files = {
        "SKILL.md" = ./skills/ci-pipeline-monitoring/SKILL.md;
        "scripts/pipeline-watch.sh" = ./skills/ci-pipeline-monitoring/scripts/pipeline-watch.sh;
      };
    };
    jira-bulk-issues = {
      name = "jira-bulk-issues";
      description = "Turn a Jira XML issue export into a validated bulk-import file (CSV or Jira importer JSON) that matches the team's real fields, custom field IDs, and allowed values. Use whenever someone wants to create, stage, or update Jira issues in bulk, has a Jira XML export to build from, or asks to turn a backlog or plan or spreadsheet into Jira tickets.";
      files = {
        "SKILL.md" = ./skills/jira-bulk-issues/SKILL.md;
        "references/csv-format.md" = ./skills/jira-bulk-issues/references/csv-format.md;
        "references/json-format.md" = ./skills/jira-bulk-issues/references/json-format.md;
        "references/rich-text.md" = ./skills/jira-bulk-issues/references/rich-text.md;
        "scripts/inventory_export.py" = ./skills/jira-bulk-issues/scripts/inventory_export.py;
        "scripts/md_to_wiki.py" = ./skills/jira-bulk-issues/scripts/md_to_wiki.py;
        "scripts/validate_import.py" = ./skills/jira-bulk-issues/scripts/validate_import.py;
      };
    };
    gnu-parallel = {
      name = "gnu-parallel";
      description = "Master GNU parallel for shell fan-out - run a command over many inputs concurrently with correct quoting, ordered/tagged output, bounded concurrency, error-halting, and joblog/resume. Use when a loop over files/hosts/IDs/lines should run in parallel, when deciding between parallel vs xargs -P vs background jobs, when a fan-out needs retries or resumability, or when debugging parallel quoting/output-interleaving.";
      files = {
        "SKILL.md" = ./skills/gnu-parallel/SKILL.md;
      };
    };
    # Modular skill: one shared core (SKILL.md + OS-agnostic analyze.sh) plus
    # environment modules (references/<env>.md + scripts/os/<env>.sh) loaded on
    # demand via runtime dispatch. All environment modules ship; progressive
    # disclosure makes unused ones cost ~0 tokens, so there is no build-time
    # per-OS trimming. Evals live in the source tree but are NOT deployed.
    # The analyzer's toolset (dust/duf) is nix-managed via home.packages below.
    disk-doctor = {
      name = "disk-doctor";
      description = "Diagnose and reclaim local disk space on Linux, WSL, and macOS - audits the Nix store and GC-roots, caches, temp, and build directories, then proposes a ranked, safe reclaim plan. Use when a disk or filesystem is full or low on space, the Nix store is huge, a build fails for lack of space, or someone asks to free up / clean up / reclaim disk.";
      files = {
        "SKILL.md" = ./skills/disk-doctor/SKILL.md;
        "scripts/analyze.sh" = ./skills/disk-doctor/scripts/analyze.sh;
        "scripts/os/linux.sh" = ./skills/disk-doctor/scripts/os/linux.sh;
        "scripts/os/wsl.sh" = ./skills/disk-doctor/scripts/os/wsl.sh;
        "scripts/os/darwin.sh" = ./skills/disk-doctor/scripts/os/darwin.sh;
        "references/linux.md" = ./skills/disk-doctor/references/linux.md;
        "references/wsl.md" = ./skills/disk-doctor/references/wsl.md;
        "references/darwin.md" = ./skills/disk-doctor/references/darwin.md;
      };
    };
    fix-user-plans = {
      name = "fix-user-plans";
      description = "Migrate a worktree session-workflow files OUT of `.claude/` so Claude Code stops prompting on every plan edit. Use when editing a plan file repeatedly triggers an uncancellable permission prompt, when a repo keeps plans under `.claude/user-plans/`, when someone hand-patches `.claude/settings.local.json` to allow plan edits, or asks to fix user-plans. Idempotent and safe to re-run.";
      files = {
        "SKILL.md" = ./skills/fix-user-plans/SKILL.md;
      };
    };
    # Moved out of the always-loaded global CLAUDE.md (Tier 2): the full
    # inbox procedure loads only when an INBOX line or "read your inbox"
    # calls for it; the template keeps a one-line trigger.
    cross-session-inbox = {
      name = "cross-session-inbox";
      description = "Read, process, send and reply to cross-session inbox messages (the drop-a-file bus between Claude sessions on this host). Use when an `INBOX:` line appears, when the owner says \"read your inbox\" / \"check inbox\", or before messaging or notifying another session.";
      files = {
        "SKILL.md" = ./skills/cross-session-inbox/SKILL.md;
      };
    };
    # The d2 CLI toolchain for this skill rides in home.packages below
    # (gated on the same switch), matching the screencast/disk-doctor pattern.
    d2-animator = {
      name = "d2-animator";
      description = "Generates, refactors, and compiles progressive, multi-step technical architecture diagrams and animations using the D2 declarative diagramming language. Use whenever the user asks to create, animate, step through, or visualize a system workflow, architecture diagram, or `.d2` file.";
      files = {
        "SKILL.md" = ./skills/d2-animator/SKILL.md;
        # The bundled d2 doc corpus (tour + examples + 235 worked .d2 sources +
        # INDEX.md/PROVENANCE.md/cheat_sheet.pdf + the learning log) that SKILL.md
        # Part B routes INTO before web/recall. A DIRECTORY-valued entry: the deploy
        # loop copies it recursively (see the isDir branch below), so the ~300-file
        # corpus ships without listing every file by hand.
        "references" = ./skills/d2-animator/references;
      };
    };
  };

  # Custom skill submodule
  customSkillModule = types.submodule {
    options = {
      description = mkOption {
        type = types.str;
        description = "Skill description for discovery (shown to Claude for triggering)";
        example = "Generate commit messages following conventional commits format";
      };

      skillContent = mkOption {
        type = types.str;
        description = ''
          SKILL.md content (without frontmatter - it will be generated).
          This is the main instruction content that Claude uses when the skill is invoked.
        '';
        example = ''
          # Commit Message Generator

          ## Instructions
          1. Analyze the staged changes
          2. Generate a conventional commit message
          ...
        '';
      };

      referenceContent = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Optional REFERENCE.md content for extended documentation.
          Use for detailed guidance that would make SKILL.md too long.
        '';
      };

      # ─────────────────────────────────────────────────────────────────────
      # Plan 046 T6 — enriched SKILL.md frontmatter. Field names verified
      # against code.claude.com/docs/en/skills (2026-06-24). All optional and
      # emitted only when set, so the generated frontmatter stays minimal.
      # Upstream merged custom slash commands INTO skills, so these fields also
      # cover command-style frontmatter (argument-hint/arguments/model/...).
      # ─────────────────────────────────────────────────────────────────────
      whenToUse = mkOption {
        type = types.nullOr types.str;
        default = null;
        description = ''
          Extra context for when Claude should invoke the skill (trigger
          phrases / example requests). Serializes as the `when_to_use`
          frontmatter key; appended to `description` in the skill listing
          (counts toward the 1,536-char cap). Null = omit.
        '';
      };

      argumentHint = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "[issue-number] [format]";
        description = "Autocomplete hint for expected arguments (`argument-hint`).";
      };

      arguments = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "issue branch";
        description = ''
          Named positional arguments for `$name` substitution in the skill
          body (`arguments` frontmatter key). Space-separated string; names map
          to argument positions in order.
        '';
      };

      allowedTools = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = null;
        example = [ "Read" "Grep" "Bash(git status *)" ];
        description = ''
          Tools Claude may use without prompting while this skill is active
          (`allowed-tools`). Rendered as a YAML list. Null = omit.
        '';
      };

      disallowedTools = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = null;
        example = [ "AskUserQuestion" ];
        description = ''
          Tools removed from Claude's pool while this skill is active
          (`disallowed-tools`). Rendered as a YAML list. Null = omit.
        '';
      };

      model = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "haiku";
        description = ''
          Model to use while this skill is active (`model`). Same values as
          `/model`, or `inherit`. Null = omit (inherit session model).
        '';
      };

      disableModelInvocation = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = ''
          Set true to prevent Claude from auto-loading this skill
          (`disable-model-invocation`); only `/name` invocation works.
          Null = omit (upstream default false).
        '';
      };

      userInvocable = mkOption {
        type = types.nullOr types.bool;
        default = null;
        description = ''
          Set false to hide the skill from the `/` menu (`user-invocable`);
          use for background knowledge. Null = omit (upstream default true).
        '';
      };

      effort = mkOption {
        type = types.nullOr (types.enum [ "low" "medium" "high" "xhigh" "max" ]);
        default = null;
        description = "Effort level while this skill is active (`effort`).";
      };

      context = mkOption {
        type = types.nullOr (types.enum [ "fork" ]);
        default = null;
        description = ''
          Set to `fork` to run the skill in a forked subagent context
          (`context`). The skill body becomes the subagent's prompt.
        '';
      };

      agent = mkOption {
        type = types.nullOr types.str;
        default = null;
        example = "Explore";
        description = "Subagent type to use when `context: fork` is set (`agent`).";
      };

      paths = mkOption {
        type = types.nullOr (types.listOf types.str);
        default = null;
        example = [ "src/**/*.ts" ];
        description = ''
          Glob patterns limiting when the skill auto-activates (`paths`).
          Rendered as a YAML list. Null = omit.
        '';
      };

      shell = mkOption {
        type = types.nullOr (types.enum [ "bash" "powershell" ]);
        default = null;
        description = ''
          Shell for inline `` !`command` `` blocks in this skill (`shell`).
          `powershell` requires CLAUDE_CODE_USE_POWERSHELL_TOOL=1.
        '';
      };

      hooks = mkOption {
        type = types.attrs;
        default = { };
        description = ''
          Hooks scoped to this skill's lifecycle (`hooks` frontmatter key).
          Freeform attrs serialized as inline JSON (valid YAML flow). Empty
          attrset = omit. See the hooks reference for the entry format.
        '';
      };

      extraFiles = mkOption {
        type = types.attrsOf types.str;
        default = { };
        description = ''
          Additional files as filename -> content attrset.
          Useful for templates, examples, or configuration files.
        '';
        example = {
          "templates/feature.md" = "# Feature Template\n...";
          "examples/good-commit.md" = "feat(auth): add OAuth support\n...";
        };
      };
    };
  };

  # Render one frontmatter value as YAML. Scalars inline; lists/attrs as JSON
  # flow style (valid YAML), so structured fields (allowed-tools, paths, hooks)
  # serialize without a hand-rolled YAML emitter.
  mkFmValue = v:
    if isBool v then (if v then "true" else "false")
    else if isList v then builtins.toJSON v
    else if isAttrs v then builtins.toJSON v
    else if isInt v || isFloat v then toString v
    else toString v;

  # Build a frontmatter block from ordered { name; value; } pairs, dropping
  # null values and empty attrsets/lists so only set fields are emitted.
  mkFrontmatter = pairs:
    concatStringsSep "\n"
      (map (p: "${p.name}: ${mkFmValue p.value}")
        (filter (p: p.value != null && p.value != { } && p.value != [ ]) pairs));

  # Generate SKILL.md with enriched frontmatter from custom skill options
  # (Plan 046 T6). Order mirrors the upstream docs frontmatter reference.
  mkSkillFile = name: skill: ''
    ---
    ${mkFrontmatter [
      { name = "name"; value = name; }
      { name = "description"; value = skill.description; }
      { name = "when_to_use"; value = skill.whenToUse; }
      { name = "argument-hint"; value = skill.argumentHint; }
      { name = "arguments"; value = skill.arguments; }
      { name = "allowed-tools"; value = skill.allowedTools; }
      { name = "disallowed-tools"; value = skill.disallowedTools; }
      { name = "model"; value = skill.model; }
      { name = "disable-model-invocation"; value = skill.disableModelInvocation; }
      { name = "user-invocable"; value = skill.userInvocable; }
      { name = "effort"; value = skill.effort; }
      { name = "context"; value = skill.context; }
      { name = "agent"; value = skill.agent; }
      { name = "paths"; value = skill.paths; }
      { name = "shell"; value = skill.shell; }
      { name = "hooks"; value = skill.hooks; }
    ]}
    ---

    ${skill.skillContent}
  '';

  # Get list of enabled builtin skills
  enabledBuiltins = filterAttrs (_name: enabled: enabled) skillsCfg.builtins;

  # Combine builtin and custom skills
  allSkills = (mapAttrs
    (name: _: {
      inherit (builtinSkillDefs.${name}) files;
      isBuiltin = true;
    })
    enabledBuiltins) // (mapAttrs
    (name: skill: {
      files = {
        "SKILL.md" = pkgs.writeText "${name}-SKILL.md" (mkSkillFile name skill);
      } // optionalAttrs (skill.referenceContent != null) {
        "REFERENCE.md" = pkgs.writeText "${name}-REFERENCE.md" skill.referenceContent;
      } // (mapAttrs
        (fileName: content: pkgs.writeText "${name}-${replaceStrings ["/"] ["-"] fileName}" content)
        skill.extraFiles);
      isBuiltin = false;
    })
    skillsCfg.custom);

in
{
  options.programs.claude-code.skills = {
    enable = mkEnableOption "Claude Code skills management";

    builtins = {
      adr-writer = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the ADR (Architecture Decision Record) writing skill.
          Helps create well-structured ADRs following the "Design It!" methodology.
        '';
      };
      mikrotik-management = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the Mikrotik RouterOS management skill for network infrastructure configuration.
          Automates switch configuration including VLANs, bridges, ports, and IP addressing.
        '';
      };
      diagram = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the diagram creation and editing skill.
          Auto-selects Mermaid for simple diagrams, DrawIO for complex architecture.
          Supports .drawio, .drawio.svg, Mermaid, and ASCII input formats.
        '';
      };
      screencast = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the screencast skill: record terminal sessions with asciinema and
          post-process them (compress idle gaps, add title cards + scrubber markers)
          into standalone, narration-free screencasts that embed in an HTML deck or
          export to GIF/MP4. Pulls asciinema, agg, ffmpeg, and vhs into the profile.
        '';
      };
      windows-vpn-dns = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the Windows VPN DNS fix skill. Diagnoses and fixes the case where
          DNS resolves inside WSL but intermittently fails in native Windows apps
          while a corporate VPN (GlobalProtect / PANGP) is connected - the
          split-tunnel "smart multi-homed name resolution" race. Ships a read-only
          diagnose.sh (WSL-side) and an elevated fix-dns.ps1 (Windows-side).
        '';
      };
      ci-pipeline-monitoring = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the CI pipeline progress-monitoring skill. Ships pipeline-watch.sh,
          an event-driven GitLab/glab watcher that wakes on job transitions and
          failures, heartbeats during long deploy/test jobs, and drives validating
          artifacts as they land instead of polling for completion.
        '';
      };
      jira-bulk-issues = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the Jira bulk-issues skill: turn a Jira XML search export (a
          schema oracle) into a validated bulk-import file (CSV or the Jira
          importer's JSON) matching the instance's real fields, custom field IDs,
          and allowed select values. Ships helper scripts (inventory_export.py,
          md_to_wiki.py, validate_import.py) and CSV/JSON/rich-text references.
        '';
      };
      gnu-parallel = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the GNU parallel mastery skill: idioms for shell fan-out with
          parallel - input sources (:::/::::/stdin/-0/--colsep), replacement
          strings ({} {.} {/} {//} {#} {%}), -j concurrency, grouped/-k/--tag/
          --line-buffer output, --halt/--retries error handling, --joblog/
          --resume, safe quoting + exported functions, and the parallel vs
          xargs -P vs background-jobs decision guide.
        '';
      };
      disk-doctor = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the disk-doctor skill: diagnose and reclaim local disk space on
          Linux, WSL, and macOS. A shared core (read-only analyzer covering the
          Nix store, GC-roots audit, caches, and large directories) dispatches at
          runtime to an environment module for OS-specific levers (systemd-tmpfiles
          and ZFS/btrfs on Linux; the .vhdx sparse-growth trap on WSL; APFS local
          snapshots, Xcode DerivedData, and Homebrew on macOS). Analysis is
          read-only; deletions are always proposed and confirmed, never automatic.
          Pulls the analyzer's toolset (dust, duf, ncdu) into the profile.
        '';
      };
      fix-user-plans = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the fix-user-plans skill: migrate a worktree's session-workflow
          files OUT of `.claude/` onto the plan-056 storage convention (numbered
          plans in `user-plans/`, per-worktree pointers + handoff in
          `.session-state/`, both at the repo root). Claude Code hard-gates every
          write under `.claude/` - no `permissions.allow` rule can silence it - so
          parking plans there makes every plan-status edit prompt forever; this
          skill performs the one-time, idempotent migration that removes the gate.
        '';
      };
      cross-session-inbox = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the cross-session-inbox skill: the full procedure for the
          drop-a-file message bus between Claude sessions (layout, message
          format, read/act/archive/reply, file-first-then-SendMessage). The
          global CLAUDE.md keeps only a one-line trigger pointing here, so the
          procedure costs context only when mail is actually waiting.
        '';
      };
      d2-animator = mkOption {
        type = types.bool;
        default = true;
        description = ''
          Enable the d2-animator skill: build progressive, finale-first technical
          architecture animations with the D2 declarative diagramming language.
          Declares all nodes at the root so layout coordinates lock, then reveals
          them step-by-step via D2's native `steps` (opacity 0 -> 1, animated
          active edges), with a `d2 fmt` + compile/self-heal loop. Pulls the `d2`
          CLI (bundling the dagre + elk layout engines) into the profile.
        '';
      };
    };

    custom = mkOption {
      type = types.attrsOf customSkillModule;
      default = { };
      description = ''
        Custom skill definitions.
        Each skill is deployed as a directory with SKILL.md and optional supporting files.
      '';
      example = literalExpression ''
        {
          commit-message = {
            description = "Generate conventional commit messages from staged changes";
            skillContent = '''
              # Commit Message Generator

              Generate commit messages following the Conventional Commits specification.

              ## Format
              <type>(<scope>): <description>

              [optional body]

              [optional footer(s)]
            ''';
          };
        }
      '';
    };
  };

  config = mkIf (cfg.enable && skillsCfg.enable) {
    # Toolchain for the screencast skill (record/annotate/embed/export).
    home.packages = lib.optionals skillsCfg.builtins.screencast [
      pkgs.asciinema # record / convert / play terminal sessions
      pkgs.asciinema-agg # .cast -> animated GIF
      pkgs.ffmpeg # GIF -> MP4/WebM
      pkgs.vhs # optional: scripted deterministic .tape recordings
    ]
    # Nix-managed toolset for the disk-doctor analyzer (cross-platform;
    # coreutils/nix provide the fallbacks the script degrades to).
    ++ lib.optionals skillsCfg.builtins.disk-doctor [
      pkgs.dust # du, but more intuitive (largest-dirs scan)
      pkgs.duf # df replacement (filesystem usage overview)
      pkgs.ncdu # interactive disk usage (manual deep-dives)
    ]
    # The d2 CLI for the d2-animator skill (bundles the dagre + elk layout
    # engines; the proprietary tala layout is intentionally not included).
    ++ lib.optionals skillsCfg.builtins.d2-animator [
      pkgs.d2 # text -> diagrams; progressive `steps` animation (d2lang.com)
    ];

    # Extend the activation script to deploy skills
    home.activation.claudeSkillsDeployment = lib.hm.dag.entryAfter [ "claudeConfigTemplates" ] ''
      echo "🎯 Deploying Claude Code skills..."

      # Known skill names for pruning stale directories
      declaredSkills=(${concatStringsSep " " (attrNames allSkills)})

      # Deploy skills to each enabled account
      ${concatStringsSep "\n" (mapAttrsToList (accountName: account: ''
        if [[ "${toString account.enable}" == "1" ]]; then
          accountSkillsDir="${runtimePath}/.claude-${accountName}/skills"
          $DRY_RUN_CMD mkdir -p "$accountSkillsDir"

          # claude.ai skill sync writes <config>/skills/synced/ at session start;
          # a skills dir that is (or links into) the read-only store blocks it.
          case "$(readlink -f "$accountSkillsDir" 2>/dev/null)" in
            /nix/store/*)
              echo "  ⚠️  $accountSkillsDir resolves into /nix/store: claude.ai skill sync cannot create synced/" >&2
              ;;
          esac

          # Prune skill directories that are no longer declared
          if [[ -d "$accountSkillsDir" ]]; then
            for existing in "$accountSkillsDir"/*/; do
              [[ -d "$existing" ]] || continue
              skillName="$(basename "$existing")"
              # synced/ is owned by Claude Code's claude.ai skill sync: never prune,
              # clean or replace it (docs: code.claude.com/docs/en/skills).
              [[ "$skillName" == "synced" ]] && continue
              found=0
              for declared in "''${declaredSkills[@]}"; do
                if [[ "$skillName" == "$declared" ]]; then
                  found=1
                  break
                fi
              done
              if [[ "$found" -eq 0 ]]; then
                echo "  🗑️  Removing stale skill: $skillName from ${accountName}"
                $DRY_RUN_CMD rm -rf "$existing"
              fi
            done
          fi

          ${concatStringsSep "\n" (mapAttrsToList (skillName: skillDef: ''
            skillDir="$accountSkillsDir/${skillName}"
            $DRY_RUN_CMD mkdir -p "$skillDir"

            ${concatStringsSep "\n" (mapAttrsToList (fileName: filePath:
              let
                # Handle both path (builtins) and derivation (custom) files
                sourceFile = if isPath filePath then filePath else filePath;
                # Script files need executable permission
                fileMode = if hasSuffix ".py" fileName || hasSuffix ".sh" fileName then "755" else "644";
              in
              # A DIRECTORY-valued source (e.g. d2-animator's references/ corpus) is
              # copied recursively, then made readable (store paths are read-only).
              # This branch only fires for dir entries; file entries are unchanged.
              if isPath filePath && pathIsDirectory filePath then ''
                $DRY_RUN_CMD mkdir -p "$skillDir/${fileName}"
                $DRY_RUN_CMD cp -r "${sourceFile}/." "$skillDir/${fileName}/"
                $DRY_RUN_CMD chmod -R u+rwX,go+rX "$skillDir/${fileName}"
              '' else ''
                # Create parent directories if needed (for nested paths like templates/foo.md)
                $DRY_RUN_CMD mkdir -p "$(dirname "$skillDir/${fileName}")"
                $DRY_RUN_CMD cp "${sourceFile}" "$skillDir/${fileName}"
                $DRY_RUN_CMD chmod ${fileMode} "$skillDir/${fileName}"
              ''
            ) skillDef.files)}

            echo "  ✅ Deployed skill: ${skillName} to ${accountName}"
          '') allSkills)}
        fi
      '') cfg.accounts)}

      # Skills used to be copied a second time into ${runtimePath}/.claude/skills
      # when defaultAccount was set. Nothing reads that dir as a config dir (bare
      # `claude` runs on .claude-<defaultAccount>), but a session whose cwd is
      # under claude-runtime/ discovers it as a project skills dir and lists
      # every skill twice. Remove the leftover copy; it only ever held
      # generated files.
      if [[ -d "${runtimePath}/.claude/skills" ]]; then
        echo "  🗑️  Removing leftover base skills copy: ${runtimePath}/.claude/skills"
        $DRY_RUN_CMD rm -rf "${runtimePath}/.claude/skills"
      fi

      echo "✅ Skills deployment complete"
    '';

    # Add assertions for skill validation
    assertions = [
      {
        assertion = all (name: builtinSkillDefs ? ${name}) (attrNames enabledBuiltins);
        message = "Unknown builtin skill(s) enabled. Available: ${concatStringsSep ", " (attrNames builtinSkillDefs)}";
      }
      {
        assertion = !(allSkills ? synced);
        message = "programs.claude-code.skills: no skill may be named 'synced' (reserved for Claude Code's claude.ai skill sync directory).";
      }
    ];
  };
}
