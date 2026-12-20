# modules/programs/claude-code/lib.nix
# Shared library functions for Claude Code wrapper generation
#
# Usage in development.nix or platform files:
#   let
#     claudeLib = import ./modules/programs/claude-code/lib.nix { inherit lib pkgs config; };
#   in
#     claudeLib.mkClaudeWrapperScript { ... }

{ lib, pkgs, config }:

let
  # Import shared rbw helper library for consistent credential handling
  # Location: modules/lib/ (dendritic structure)
  rbwLib = import ../../../lib/rbw.nix { inherit pkgs lib; };

  # systemd cgroup nix guard — prevents OOM from runaway nix evaluations
  nixGuardedPkg = import ../../../lib/nix-guarded.nix { inherit pkgs; };
in
{
  # Generate a Claude Code wrapper script for an account
  # Handles API proxy configuration, authentication, environment setup,
  # and V2.0 coalescence for Nix-managed config merging
  mkClaudeWrapperScript =
    {
      # Required parameters
      account
    , # Account name (e.g., "max", "pro", "work")
      displayName
    , # Human-readable name for messages
      configDir
    , # Path to account config directory
      runtimePath ? null
    , # Path holding .claude-<name>/ and the shared-memory/ store (plan 064).
      # When null, account-agnostic memory sharing is skipped (no-op).
      claudeBin ? "${pkgs.claude-code}/bin/claude"
    , # Path to claude binary

      # Optional API configuration (from account.api options)
      api ? { }
    , # Optional secrets configuration (from account.secrets options)
      secrets ? { }
    , # Optional extra environment variables (from account.extraEnvVars)
      extraEnvVars ? { }
    , # When true (account has Remote Control enabled), name each interactive RC
      # session after its launch directory's basename, so the Claude app's Code
      # list shows a stable, unambiguous title instead of a prompt-derived summary.
      remoteControlAutoName ? false
    }:
    let
      # Remote Control auto-naming (only for RC-enabled accounts): give an
      # interactive session an explicit name = its launch directory's basename, so
      # the Claude app's Code list shows a stable, unambiguous title. An explicit
      # name takes precedence over - and is not overwritten by - the prompt-derived
      # summary. Emitted only for the interactive path (server mode + headless have
      # already exec'd); a name the caller passed explicitly is respected.
      # `--remote-control <name>` only names the link created AT LAUNCH. A link
      # created later (a bare `/remote-control` after a failed start, or Remote
      # Control re-activating after /clear) takes the session's custom title, else
      # the AI title derived from the first prompt (e.g. "Next task from
      # CONTINUE.md"). So also pass `--name <basename>`, which sets that custom title
      # (claude-code 2.1.332: bridge title = launch RC name, else custom title, else
      # AI title).
      rcAutoNameBlock = lib.optionalString remoteControlAutoName ''
        __rc_name="''${PWD##*/}"
        if [ -n "$__rc_name" ]; then
          if [[ ! "$*" =~ (^|[[:space:]])(-n|--name)([[:space:]]|=|$) ]]; then
            set -- --name "$__rc_name" "$@"
          fi
          if [[ ! "$*" =~ (^|[[:space:]])(--remote-control|--rc)([[:space:]]|=|$) ]]; then
            set -- --remote-control "$__rc_name" "$@"
          fi
        fi
      '';

      # Extract API options with defaults
      baseUrl = api.baseUrl or null;
      authMethod = api.authMethod or "api-key";
      disableApiKey = api.disableApiKey or false;
      modelMappings = api.modelMappings or { };

      # Extract secrets options
      bearerToken = secrets.bearerToken or null;

      # Generate API environment variable exports
      # NOTE: Claude Code requires ANTHROPIC_API_KEY for third-party proxies (not ANTHROPIC_AUTH_TOKEN)
      # ANTHROPIC_AUTH_TOKEN is for Anthropic's OAuth flow; API_KEY is used for both Anthropic API
      # and third-party endpoints when ANTHROPIC_BASE_URL is set.
      apiEnvVars = lib.concatStringsSep "\n" (lib.filter (s: s != "") [
        # ANTHROPIC_BASE_URL - set if custom baseUrl specified
        (lib.optionalString (baseUrl != null) ''
          export ANTHROPIC_BASE_URL="${baseUrl}"'')

        # ANTHROPIC_API_KEY - retrieve via rbw if bearer auth + bitwarden configured
        # For third-party proxies, use API_KEY for x-api-key header
        # Uses shared rbw library with time-based sync (default 5 min staleness)
        (lib.optionalString (authMethod == "bearer" && bearerToken != null && bearerToken.bitwarden or null != null) (
          let
            bwItem = bearerToken.bitwarden.item;
            bwField = bearerToken.bitwarden.field or null;
          in
          rbwLib.mkRbwExportWithDiagnostics {
            item = bwItem;
            field = if bwField == "" then null else bwField;
            varName = "ANTHROPIC_API_KEY";
            # Use default 300s staleness; could make configurable via secrets.rbwSyncInterval
          }
        ))

        # ANTHROPIC_AUTH_TOKEN - retrieve via rbw for Bedrock proxy auth
        # CC v2 Bedrock guide: ANTHROPIC_AUTH_TOKEN for bearer, ANTHROPIC_API_KEY="" #gitleaks:allow
        (lib.optionalString (authMethod == "bedrock" && bearerToken != null && bearerToken.bitwarden or null != null) (
          let
            bwItem = bearerToken.bitwarden.item;
            bwField = bearerToken.bitwarden.field or null;
          in
          ''
            ${rbwLib.mkRbwExportWithDiagnostics {
              item = bwItem;
              field = if bwField == "" then null else bwField;
              varName = "ANTHROPIC_AUTH_TOKEN";
            }}
            export ANTHROPIC_API_KEY=""
          ''
        ))

        # ANTHROPIC_API_KEY - set to empty string only if disableApiKey is true AND no bearer/bedrock auth
        (lib.optionalString (disableApiKey && authMethod != "bearer" && authMethod != "bedrock") ''
          export ANTHROPIC_API_KEY=""'')
      ]);

      # Generate model mapping environment variables
      # Maps: sonnet -> ANTHROPIC_DEFAULT_SONNET_MODEL, etc.
      modelEnvVars = lib.concatStringsSep "\n" (lib.mapAttrsToList
        (model: mapping: ''
          export ANTHROPIC_DEFAULT_${lib.toUpper model}_MODEL="${mapping}"'')
        modelMappings);

      # Generate extra environment variable exports
      extraEnvExports = lib.concatStringsSep "\n" (lib.mapAttrsToList
        (k: v: ''
          export ${k}="${v}"'')
        extraEnvVars);

      # Combined environment setup block
      envSetupBlock = lib.concatStringsSep "\n" (lib.filter (s: s != "") [
        apiEnvVars
        modelEnvVars
        extraEnvExports
      ]);

      # Plan 064 — account-agnostic memory sharing. Sourced verbatim so the
      # wrapper and the behavioural test share one source of truth.
      memoryShareLib = builtins.readFile ./memory-share.sh;

    in
    ''
      account="${account}"
      config_dir="${configDir}"
      cc_runtime_path="${if runtimePath == null then "" else runtimePath}"
      settings_file="$config_dir/settings.json"
      pidfile="/tmp/claude-''${account}.pid"

      # Plan 064 — account-agnostic memory sharing helpers (defines functions only).
      ${memoryShareLib}

      # V2.0 Coalescence: Merge Nix-managed config with runtime state
      coalesce_config() {
        if [[ -f "$config_dir/.claude.json" && -f "$settings_file" ]]; then
          # Preserve runtime fields while applying Nix settings
          ${pkgs.jq}/bin/jq -s '.[0] as $runtime | .[1] as $settings |
            $runtime + {
              permissions: $settings.permissions,
              env: $settings.env,
              hooks: $settings.hooks,
              statusLine: $settings.statusLine
            }' "$config_dir/.claude.json" "$settings_file" > "$config_dir/.claude.json.tmp" && \
            mv "$config_dir/.claude.json.tmp" "$config_dir/.claude.json"
        fi
      }

      # Setup environment variables
      setup_environment() {
        export CLAUDE_CONFIG_DIR="$config_dir"
        # Plan 064 — fold this account's memory for the current repo key into the
        # shared store and symlink all accounts to it. Best-effort, never fatal.
        if [[ -n "$cc_runtime_path" ]]; then
          _cc_share_memory "$cc_runtime_path" || true
        fi
        # Capture terminal width from real TTY before launching Claude Code
        # Claude's subprocesses cannot detect terminal dimensions (no real PTY)
        export CLAUDE_TERMINAL_WIDTH="''${COLUMNS:-$(tput cols 2>/dev/null || echo 80)}"
        # Prepend nix concurrency guard to PATH so agent nix invocations
        # run under systemd cgroup memory limits (prevents OOM from evals)
        export PATH="${nixGuardedPkg}/bin:$PATH"
        ${envSetupBlock}
      }

      # --next-task: seed an interactive session with the /next-task slash
      # command so an attended run executes the plan cursor with one command
      # (claudemax --next-task). Strip the flag and append /next-task as the
      # positional prompt; set -- so every downstream exec path forwards it
      # unchanged. Interactive only - claude treats a positional as the first
      # prompt. No short alias on purpose: claude already uses -n/--name.
      claude_args=()
      seed_next_task=""
      for arg in "$@"; do
        if [[ "$arg" == "--next-task" ]]; then
          seed_next_task="/next-task"
        else
          claude_args+=("$arg")
        fi
      done
      if [[ -n "$seed_next_task" ]]; then
        claude_args+=("$seed_next_task")
      fi
      set -- "''${claude_args[@]}"

      # Remote Control SERVER mode: `claude<acct> remote-control [flags]` (alias `rc`).
      # A global flag placed BEFORE the `remote-control` subcommand makes the server
      # refuse to start (only --verbose/--model are tolerated), so this wrapper must
      # NOT prepend its usual --settings/--mcp-config here. Instead pass --settings
      # AFTER the subcommand (supported on claude-code >= 2.1.321, which this config
      # pins) and rely on the exported CLAUDE_CONFIG_DIR for MCP + user-settings
      # discovery. The interactive `--rc`/`--remote-control` FLAG is unaffected: it
      # rides in "$@" through the normal exec paths below.
      case "''${1:-}" in
        remote-control|rc)
          coalesce_config
          setup_environment
          subcmd="$1"; shift
          exec "${claudeBin}" "$subcmd" "$@" --settings="$settings_file"
          ;;
      esac

      # Check for headless mode - bypass PID check for stateless operations
      if [[ "$*" =~ (^|[[:space:]])-p([[:space:]]|$) || "$*" =~ (^|[[:space:]])--print([[:space:]]|$) ]]; then
        coalesce_config
        setup_environment
        exec "${claudeBin}" --settings="$settings_file" --mcp-config="$config_dir/.mcp.json" "$@"
      fi

      ${rcAutoNameBlock}
      # Pane naming convention: an interactive session inside tmux stamps its pane
      # with @handle = the worktree's directory name (git toplevel basename, else
      # $PWD's). tmux-pane-links resolves tmuxpane:<handle> links by this name at
      # click time, so links survive pane/window/server restarts. One session per
      # worktree is the norm; warn when another pane already holds the handle.
      if [[ -n "''${TMUX_PANE:-}" ]] && command -v tmux >/dev/null 2>&1; then
        __handle="$(git rev-parse --show-toplevel 2>/dev/null || printf '%s' "$PWD")"
        __handle="''${__handle##*/}"
        if [[ -n "$__handle" ]]; then
          __dup="$(tmux list-panes -a -F '#{pane_id} #{@handle} #{session_name}:#{window_name}' 2>/dev/null |
            awk -v h="$__handle" -v me="$TMUX_PANE" '$1 != me && $2 == h { print $1 " (" $3 ")"; exit }')"
          if [[ -n "$__dup" ]]; then
            echo "WARNING: pane $__dup is already named '$__handle'; tmuxpane:$__handle links pick the most recently active one." >&2
          fi
          tmux set-option -p -t "$TMUX_PANE" @handle "$__handle" 2>/dev/null || true
        fi
      fi
      # Production Claude detection logic (v2.0: check for --settings flag)
      if pgrep -f "claude.*--settings.*$settings_file" > /dev/null 2>&1; then
        coalesce_config
        setup_environment
        exec "${claudeBin}" --settings="$settings_file" --mcp-config="$config_dir/.mcp.json" "$@"
      fi

      # PID-based coalescence trigger (silent - multiple instances are allowed)
      # Note: This does NOT enforce single-instance; it ensures coalescence runs
      # when another instance exists. Per-worktree isolation planned for future.
      if [[ -f "$pidfile" ]]; then
        pid=$(cat "$pidfile")
        if kill -0 "$pid" 2>/dev/null; then
          # Another instance exists - coalesce and launch (no blocking)
          coalesce_config
          setup_environment
          exec "${claudeBin}" --settings="$settings_file" --mcp-config="$config_dir/.mcp.json" "$@"
        else
          # Stale PID file - clean up silently
          rm -f "$pidfile"
        fi
      fi

      # Launch new instance with environment setup
      echo "Launching Claude (${displayName})..."
      setup_environment

      # Create config directory if it doesn't exist
      mkdir -p "$config_dir"

      # Apply coalescence before launch
      coalesce_config

      # Store PID and execute
      echo $$ > "$pidfile"
      exec "${claudeBin}" --settings="$settings_file" --mcp-config="$config_dir/.mcp.json" "$@"
    '';

  # Generate a Termux-specific wrapper (simpler, no rbw dependency, no coalescence)
  mkTermuxWrapperScript =
    { account
    , displayName
    , api ? { }
    , extraEnvVars ? { }
    }:
    let
      baseUrl = api.baseUrl or null;
      authMethod = api.authMethod or "api-key";
      disableApiKey = api.disableApiKey or false;
      modelMappings = api.modelMappings or { };
    in
    ''
      #!/data/data/com.termux/files/usr/bin/bash
      set -euo pipefail

      # ─── API Configuration ───────────────────────────────────────────
      ${lib.optionalString (baseUrl != null) ''
      export ANTHROPIC_BASE_URL="${baseUrl}"
      ''}
      ${lib.optionalString (authMethod == "bearer") ''
      # API key for third-party proxy - read from local secrets file on Termux
      # NOTE: Claude Code uses ANTHROPIC_API_KEY (not AUTH_TOKEN) for proxy endpoints
      TOKEN_FILE="$HOME/.secrets/claude-${account}-token"
      if [[ -f "$TOKEN_FILE" ]]; then
        ANTHROPIC_API_KEY="$(cat "$TOKEN_FILE")"
        export ANTHROPIC_API_KEY
      else
        echo "Warning: API key not found at $TOKEN_FILE" >&2
        echo "   Create it with: mkdir -p ~/.secrets && echo 'your-token' > $TOKEN_FILE" >&2
      fi
      ''}
      ${lib.optionalString (disableApiKey && authMethod != "bearer") ''
      export ANTHROPIC_API_KEY=""
      ''}
      ${lib.concatStringsSep "\n" (lib.mapAttrsToList (model: mapping: ''
      export ANTHROPIC_DEFAULT_${lib.toUpper model}_MODEL="${mapping}"
      '') modelMappings)}

      # ─── Extra Environment Variables ─────────────────────────────────
      ${lib.concatStringsSep "\n" (lib.mapAttrsToList (k: v: ''
      export ${k}="${v}"
      '') extraEnvVars)}

      # ─── Config Directory ────────────────────────────────────────────
      export CLAUDE_CONFIG_DIR="$HOME/.claude-${account}"
      mkdir -p "$CLAUDE_CONFIG_DIR"

      # ─── Terminal Width ────────────────────────────────────────────────
      # Capture from real TTY before Claude launches (subprocesses can't detect)
      export CLAUDE_TERMINAL_WIDTH="''${COLUMNS:-$(tput cols 2>/dev/null || echo 80)}"

      # ─── Launch Claude ───────────────────────────────────────────────
      exec claude "$@"
    '';
}
