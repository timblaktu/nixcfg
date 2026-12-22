# Claude Code Statusline Integration
# Implements 5 statusline styles using pkgs.writers with proper CLI tool dependencies
{ config, lib, pkgs, ... }:

with lib;

let
  cfg = config.programs.claude-code.statusline;
  inherit (pkgs) writers;

  # The context limit the status line measures against: the auto-park
  # threshold (the size at which a session is asked to close out and park),
  # or 0 when auto-park is off, which falls back to the model's full window.
  parkCfg = config.programs.claude-code.autoPark;
  contextLimit = if parkCfg.enable then parkCfg.thresholdTokens else 0;

  # CLI tool dependencies - leverage the rich nixcfg environment
  commonDeps = with pkgs; [
    jq # JSON parsing (required for all statuslines)
    coreutils # Basic utilities (date, basename, etc.)
    gnugrep # Pattern matching and text processing
    gnused # Stream editing
    gawk # Text processing
  ];

  gitDeps = with pkgs; [
    git # Git operations
  ] ++ commonDeps;

  hashingDeps = with pkgs; [
    coreutils # Contains sha256sum, md5sum
  ] ++ commonDeps;

  advancedDeps = with pkgs; [
    bc # Floating point calculations
    python3 # Advanced hashing and calculations
    findutils # find command for caching
  ] ++ gitDeps ++ hashingDeps;

  # Shared prelude: terse labels so onlookers can't read the account tier or
  # exact model from the status line (statusline.obfuscate). cc_model_abbrev
  # maps a display name to family initial + version digits ("Opus 5.5" -> O55,
  # "Claude 3.5 Sonnet" -> S35, "Opus 4.6 (1M context)" -> O46);
  # cc_acct_abbrev keeps only the first letter of the account label (MAX -> M).
  obfuscatePrelude = /* bash */ ''
    cc_model_abbrev() {
      local m="$1"
      ${optionalString (!cfg.obfuscate) ''printf '%s' "$m"; return 0''}
      m="''${m#Claude }"; m="''${m%% (*}"
      local fam="" w
      for w in $m; do
        case "$w" in [A-Za-z]*) fam="''${w:0:1}"; break ;; esac
      done
      printf '%s%s' "$(printf '%s' "$fam" | tr '[:lower:]' '[:upper:]')" "$(printf '%s' "$m" | tr -cd '0-9')"
    }
    cc_acct_abbrev() {
      ${optionalString (!cfg.obfuscate) ''printf '%s' "$1"; return 0''}
      printf '%s' "''${1:0:1}"
    }
    # The directory the session was STARTED in (workspace.project_dir), not the
    # agent's current directory (workspace.current_dir): a `cd` into a subfolder
    # must not change what the status line shows, since the owner reads it to
    # tell sessions apart. current_dir is only a fallback for older versions.
    cc_session_dir() {
      printf '%s' "$1" | jq -r '.workspace.project_dir // .workspace.current_dir // "~"'
    }
    # The session's name: the basename of its start directory, the same name
    # the account wrapper passes as `--name` (Remote Control title). Constant
    # for the life of the session.
    cc_session_name() {
      if [[ "$1" == "$HOME" || "$1" == "~" ]]; then printf '~'; else printf '%s' "''${1##*/}"; fi
    }
  '';

  # Create statusline scripts using pkgs.writers
  mkStatuslineScript = { name, style, deps ? commonDeps, optimized ? false }:
    let
      scriptText =
        if style == "powerline" then powerlineScriptText
        else if style == "minimal" then minimalScriptText
        else if style == "context" then contextAwareScriptText
        else if style == "box" then boxDrawingScriptText
        else if style == "fast" then performanceOptimizedScriptText
        else throw "Unknown statusline style: ${style}";
    in
    writers.writeBashBin name ''
      #!/usr/bin/env bash
      set -euo pipefail

      ${obfuscatePrelude}
      ${scriptText}
    '';

  # 1. Powerline Style - Segment-based with powerline separators
  powerlineScriptText = /* bash */ ''
    # Read JSON input from Claude Code
    JSON_INPUT=$(cat)
    
    # Extract account by inspecting configuration directory context
    RAW_ACCOUNT=""
    
    # Try to detect account from CLAUDE_CONFIG_DIR environment variable
    if [[ -n "''${CLAUDE_CONFIG_DIR:-}" ]]; then
      RAW_ACCOUNT=$(basename "$CLAUDE_CONFIG_DIR" | sed 's/^\.claude-//')
    fi
    
    # Fallback: inspect current working directory and parent directories for .claude-* pattern
    if [[ -z "$RAW_ACCOUNT" ]]; then
      # Look in current directory and parent directories for .claude-* directories
      DIR_TO_CHECK="$(pwd)"
      while [[ "$DIR_TO_CHECK" != "/" ]]; do
        for config_dir in "$DIR_TO_CHECK"/.claude-*; do
          if [[ -d "$config_dir" ]]; then
            RAW_ACCOUNT=$(basename "$config_dir" | sed 's/^\.claude-//')
            break 2
          fi
        done
        DIR_TO_CHECK="$(dirname "$DIR_TO_CHECK")"
      done
    fi
    
    # Final fallback
    if [[ -z "$RAW_ACCOUNT" ]]; then
      RAW_ACCOUNT="claude"
    fi
    
    # Create user-friendly account name
    if [[ "$RAW_ACCOUNT" == "max" ]]; then
      ACCOUNT="MAX"
    elif [[ "$RAW_ACCOUNT" == "pro" ]]; then
      ACCOUNT="PRO"
    elif [[ "$RAW_ACCOUNT" =~ @.*\. ]]; then
      # If it looks like an email, extract the username part
      ACCOUNT=$(echo "$RAW_ACCOUNT" | cut -d'@' -f1 | tr '[:lower:]' '[:upper:]')
    else
      ACCOUNT=$(echo "$RAW_ACCOUNT" | tr '[:lower:]' '[:upper:]')
    fi
    
    MODEL=$(cc_model_abbrev "$(echo "$JSON_INPUT" | jq -r '.model.display_name // "Claude"')")
    
    ACCT_KEY="$ACCOUNT"  # full name (MAX/PRO/WORK), picks the pill colour
    ACCOUNT=$(cc_acct_abbrev "$ACCOUNT")
    DIR=$(cc_session_dir "$JSON_INPUT")
    # Tokens currently in this session's context (input + cache read + cache
    # creation of the last response, the same count the auto-park hook uses),
    # measured against the auto-park threshold, else the model's full window.
    CTX_USED=$(echo "$JSON_INPUT" | jq -r '.context_window.total_input_tokens // 0')
    CTX_SIZE=${toString contextLimit}
    if [[ "$CTX_SIZE" -eq 0 ]]; then
      CTX_SIZE=$(echo "$JSON_INPUT" | jq -r '.context_window.context_window_size // 0')
    fi
    # Auto-park: a session that parked and was cleared waits for the owner's
    # /next-task. The hooks keep <project>/.session-state/resume-pending until
    # the next prompt; show it, since /clear wiped the screen and token count.
    PROJ=$(echo "$JSON_INPUT" | jq -r '.workspace.project_dir // .workspace.current_dir // empty')
    PARK_SEGMENT=""
    if [[ -n "$PROJ" && -f "$PROJ/.session-state/resume-pending" ]]; then
      PARK_SEGMENT="\033[48;5;33m\033[38;5;16m\033[1m ⏸ PARKED - type /next-task \033[0m"
    fi

    # Colours are 24-bit (true colour): Solarized accent hues pushed to full
    # saturation, alternating deep-blue and dark-teal segments with bright
    # white text, so the bar stays vivid against the Solarized-dark terminal
    # background (#00222b). Muted Solarized tones read as pastel on screen.
    # Account pill: a FIXED colour per account (a hash of the abbreviated name
    # gave MAX and PRO the same colour, defeating the point of the pill).
    case "$ACCT_KEY" in
      MAX)  ACCT_BG="108;60;230"; ACCT_FG="255;255;255" ;;  # violet
      PRO)  ACCT_BG="20;110;220"; ACCT_FG="255;255;255" ;;  # blue
      WORK) ACCT_BG="210;70;20";  ACCT_FG="255;255;255" ;;  # orange-rust
      *)    ACCT_BG="0;150;140";  ACCT_FG="255;255;255" ;;  # teal
    esac
    DIR_BG="0;95;135";     DIR_FG="255;255;255"
    GIT_BG="7;54;66"
    MODEL_BG="0;95;135";   MODEL_FG="140;255;245"
    CTX_BG="7;54;66";      CTX_FG="255;255;255"; CTX_BOLD=""
    bg() { printf '\033[48;2;%sm' "$1"; }
    fg() { printf '\033[38;2;%sm' "$1"; }
    # Powerline arrow from one segment colour into the next ("" = terminal bg)
    arrow() { if [[ -n "$2" ]]; then printf '%s%s%s' "$(bg "$2")" "$(fg "$1")" "$SEP"; else printf '\033[49m%s%s' "$(fg "$1")" "$SEP"; fi; printf '\033[0m'; }
    SEP=$'\ue0b0'      # powerline arrow (Nerd Font)
    BRANCH_ICON=$'\ue725'  # git branch (Nerd Font)
    RESET="\033[0m"

    # Session name (basename of the start directory)
    DIR_ABBR=$(cc_session_name "$DIR")

    # Git branch: green when clean, yellow with a dot when there are
    # uncommitted changes
    cd "$DIR" 2>/dev/null || true
    GIT_BRANCH="$(git symbolic-ref --short HEAD 2>/dev/null || git describe --tags --always 2>/dev/null || echo "")"
    GIT_TEXT=""
    if [[ -n "$GIT_BRANCH" ]]; then
      GIT_BRANCH="''${GIT_BRANCH:0:15}"
      if [[ -n $(git status --porcelain 2>/dev/null) ]]; then
        GIT_FG="255;205;0"; GIT_TEXT=" ''${BRANCH_ICON} ''${GIT_BRANCH} ●"
      else
        GIT_FG="170;220;0"; GIT_TEXT=" ''${BRANCH_ICON} ''${GIT_BRANCH}"
      fi
    fi

    # Model abbreviation using sed
    MODEL_ABBR=$(echo "$MODEL" | sed -E 's/Claude 3\.5 Sonnet/C3.5-S/; s/Claude 3 Opus/C3-O/; s/Claude 3 Haiku/C3-H/; s/Claude Opus 4\.1/C4.1-O/; s/Claude Opus 4/C4-O/; s/Claude Sonnet 4/C4-S/')

    # Format context tokens compactly: 950, 12k, 359k, 1.2M
    human_count() {
      awk -v n="$1" 'BEGIN { if (n >= 1000000) { s = sprintf("%.1fM", n / 1000000); sub(/\.0M$/, "M", s); print s } else if (n >= 1000) printf "%dk\n", n / 1000; else printf "%d\n", n }'
    }
    # The used count in the limit's unit, without repeating it: 105/150k
    count_in_unit_of() {
      awk -v n="$1" -v s="$2" 'BEGIN { if (s >= 1000000) { v = sprintf("%.1f", n / 1000000); sub(/\.0$/, "", v); print v } else if (s >= 1000) printf "%d\n", n / 1000; else printf "%d\n", n }'
    }
    if [[ "$CTX_SIZE" =~ ^[0-9]+$ && "$CTX_SIZE" -gt 0 && "$CTX_USED" =~ ^[0-9]+$ ]]; then
      CTX_FMT="$(count_in_unit_of "$CTX_USED" "$CTX_SIZE")/$(human_count "$CTX_SIZE")"
      # The whole block changes colour: orange from 75% of the limit, red over it
      if (( CTX_USED > CTX_SIZE )); then
        CTX_BG="220;20;20"; CTX_FG="255;255;255"; CTX_BOLD="\033[1m"
      elif (( CTX_USED * 4 >= CTX_SIZE * 3 )); then
        CTX_BG="255;140;0"; CTX_FG="0;0;0"; CTX_BOLD="\033[1m"
      fi
    else
      CTX_FMT=$(human_count "$CTX_USED")
    fi

    # Build statusline - make account name bold and prominent
    echo -en "$(bg "$ACCT_BG")$(fg "$ACCT_FG")\033[1m ● ''${ACCOUNT} ''${RESET}$(arrow "$ACCT_BG" "$DIR_BG")"
    echo -en "$(bg "$DIR_BG")$(fg "$DIR_FG")  ''${DIR_ABBR} ''${RESET}"
    if [[ -n "$GIT_TEXT" ]]; then
      echo -en "$(arrow "$DIR_BG" "$GIT_BG")$(bg "$GIT_BG")$(fg "$GIT_FG")\033[1m''${GIT_TEXT} ''${RESET}$(arrow "$GIT_BG" "$MODEL_BG")"
    else
      echo -en "$(arrow "$DIR_BG" "$MODEL_BG")"
    fi
    echo -en "$(bg "$MODEL_BG")$(fg "$MODEL_FG") ''${MODEL_ABBR} ''${RESET}$(arrow "$MODEL_BG" "$CTX_BG")"
    echo -e "$(bg "$CTX_BG")$(fg "$CTX_FG")''${CTX_BOLD} ''${CTX_FMT} ''${RESET}$(arrow "$CTX_BG" "")''${PARK_SEGMENT}"
  '';

  # 2. Minimal Style - Clean single-line with smart abbreviations (plain text for Claude Code compatibility)
  minimalScriptText = /* bash */ ''
    # Parse JSON input
    JSON=$(cat)
    
    # Extract account by inspecting configuration directory context
    RAW_ACCOUNT=""
    
    # Try to detect account from CLAUDE_CONFIG_DIR environment variable
    if [[ -n "''${CLAUDE_CONFIG_DIR:-}" ]]; then
      RAW_ACCOUNT=$(basename "$CLAUDE_CONFIG_DIR" | sed 's/^\.claude-//')
    fi
    
    # Fallback: inspect current working directory and parent directories for .claude-* pattern
    if [[ -z "$RAW_ACCOUNT" ]]; then
      # Look in current directory and parent directories for .claude-* directories
      DIR_TO_CHECK="$(pwd)"
      while [[ "$DIR_TO_CHECK" != "/" ]]; do
        for config_dir in "$DIR_TO_CHECK"/.claude-*; do
          if [[ -d "$config_dir" ]]; then
            RAW_ACCOUNT=$(basename "$config_dir" | sed 's/^\.claude-//')
            break 2
          fi
        done
        DIR_TO_CHECK="$(dirname "$DIR_TO_CHECK")"
      done
    fi
    
    # Final fallback
    if [[ -z "$RAW_ACCOUNT" ]]; then
      RAW_ACCOUNT="claude"
    fi
    
    # Create user-friendly account name
    if [[ "$RAW_ACCOUNT" == "max" ]]; then
      ACCOUNT="MAX"
    elif [[ "$RAW_ACCOUNT" == "pro" ]]; then
      ACCOUNT="PRO"
    elif [[ "$RAW_ACCOUNT" =~ @.*\. ]]; then
      ACCOUNT=$(echo "$RAW_ACCOUNT" | cut -d'@' -f1 | tr '[:lower:]' '[:upper:]')
    else
      ACCOUNT=$(echo "$RAW_ACCOUNT" | tr '[:lower:]' '[:upper:]')
    fi
    
    MODEL=$(cc_model_abbrev "$(echo "$JSON" | jq -r '.model.display_name // "Claude"')")
    
    ACCOUNT=$(cc_acct_abbrev "$ACCOUNT")
    DIR=$(cc_session_dir "$JSON")
    COST=$(echo "$JSON" | jq -r '.cost.total_cost_usd // 0')

    # Session name (basename of the start directory)
    DIR_DISPLAY=$(cc_session_name "$DIR")
    
    # Git branch/worktree detection
    cd "$DIR" 2>/dev/null || true
    if git rev-parse --git-dir >/dev/null 2>&1; then
      if [[ -f .git ]]; then
        # Worktree
        BRANCH=$(git symbolic-ref --short HEAD 2>/dev/null || git rev-parse --short HEAD)
        GIT_ICON="⚡"
      else
        # Regular repo
        BRANCH=$(git branch --show-current 2>/dev/null || git describe --tags 2>/dev/null || echo "")
        GIT_ICON="⎇"
      fi
      [[ -n "$BRANCH" ]] && GIT=" | $GIT_ICON $BRANCH"
    else
      GIT=""
    fi
    
    # Model shortening
    MODEL_SHORT=$(echo "$MODEL" | sed -E 's/Claude Opus 4\.1/4.1-O/; s/Claude Opus 4/4-O/; s/Claude Sonnet 4/4-S/; s/Claude 3\.5 Sonnet/3.5-S/; s/Claude 3 Opus/3-O/; s/Claude 3 Haiku/3-H/; s/Claude //g')
    
    # Output (plain text, no ANSI colors) - make account name more prominent
    printf "● %s ❯ %s%s | %s | \$%.2f\n" \
      "$ACCOUNT" "$DIR_DISPLAY" "$GIT" "$MODEL_SHORT" "$COST"
  '';

  # 3. Context-Aware Style - Information-dense with truecolor
  contextAwareScriptText = /* bash */ ''
    # Read and parse JSON
    JSON_INPUT=$(cat)
    
    # Extract account by inspecting configuration directory context
    RAW_ACCOUNT=""
    
    # Try to detect account from CLAUDE_CONFIG_DIR environment variable
    if [[ -n "''${CLAUDE_CONFIG_DIR:-}" ]]; then
      RAW_ACCOUNT=$(basename "$CLAUDE_CONFIG_DIR" | sed 's/^\.claude-//')
    fi
    
    # Fallback: inspect current working directory and parent directories for .claude-* pattern
    if [[ -z "$RAW_ACCOUNT" ]]; then
      # Look in current directory and parent directories for .claude-* directories
      DIR_TO_CHECK="$(pwd)"
      while [[ "$DIR_TO_CHECK" != "/" ]]; do
        for config_dir in "$DIR_TO_CHECK"/.claude-*; do
          if [[ -d "$config_dir" ]]; then
            RAW_ACCOUNT=$(basename "$config_dir" | sed 's/^\.claude-//')
            break 2
          fi
        done
        DIR_TO_CHECK="$(dirname "$DIR_TO_CHECK")"
      done
    fi
    
    # Final fallback
    if [[ -z "$RAW_ACCOUNT" ]]; then
      RAW_ACCOUNT="claude"
    fi
    
    # Create user-friendly account name
    if [[ "$RAW_ACCOUNT" == "max" ]]; then
      ACCOUNT="MAX"
    elif [[ "$RAW_ACCOUNT" == "pro" ]]; then
      ACCOUNT="PRO"
    elif [[ "$RAW_ACCOUNT" =~ @.*\. ]]; then
      ACCOUNT=$(echo "$RAW_ACCOUNT" | cut -d'@' -f1 | tr '[:lower:]' '[:upper:]')
    else
      ACCOUNT=$(echo "$RAW_ACCOUNT" | tr '[:lower:]' '[:upper:]')
    fi
    
    MODEL=$(cc_model_abbrev "$(echo "$JSON_INPUT" | jq -r '.model.display_name // "Claude"')")
    
    ACCOUNT=$(cc_acct_abbrev "$ACCOUNT")
    DIR=$(cc_session_dir "$JSON_INPUT")
    COST=$(echo "$JSON_INPUT" | jq -r '.cost.total_cost_usd // 0')
    SESSION_ID=$(echo "$JSON_INPUT" | jq -r '.session_id // ""')
    DURATION=$(echo "$JSON_INPUT" | jq -r '.cost.total_duration_ms // 0')
    
    # Account color generation using SHA1
    ACCT_HASH=$(echo -n "$ACCOUNT" | sha1sum | cut -c1-6)
    HUE=$((0x''${ACCT_HASH:0:2} * 360 / 255))
    
    # Simple RGB approximation
    R=$((128 + (HUE % 128)))
    G=$((128 + ((HUE * 2) % 128)))
    B=$((128 + ((HUE * 3) % 128)))
    
    COLOR="\033[38;2;''${R};''${G};''${B}m"
    RESET='\033[0m'
    DIM='\033[2m'
    BOLD='\033[1m'
    
    # Session name (basename of the start directory)
    DIR_DISPLAY=$(cc_session_name "$DIR")
    
    # Enhanced git info
    cd "$DIR" 2>/dev/null || true
    GIT_INFO=""
    if git rev-parse --git-dir >/dev/null 2>&1; then
      BRANCH=$(git symbolic-ref --short HEAD 2>/dev/null || git describe --always 2>/dev/null)
      BRANCH="''${BRANCH:0:15}"
      
      # Git stats
      STAGED=$(git diff --cached --numstat 2>/dev/null | wc -l)
      UNSTAGED=$(git diff --numstat 2>/dev/null | wc -l)
      UNTRACKED=$(git ls-files --others --exclude-standard 2>/dev/null | wc -l)
      
      GIT_STATS=""
      [[ $STAGED -gt 0 ]] && GIT_STATS+="+$STAGED"
      [[ $UNSTAGED -gt 0 ]] && GIT_STATS+="~$UNSTAGED"
      [[ $UNTRACKED -gt 0 ]] && GIT_STATS+="?$UNTRACKED"
      
      GIT_INFO=" ''${DIM}git:''${RESET}''${COLOR}$BRANCH''${RESET}"
      [[ -n "$GIT_STATS" ]] && GIT_INFO+="''${DIM}($GIT_STATS)''${RESET}"
    fi
    
    # Model emoji and shortening
    case "$MODEL" in
      *"Opus"*) MODEL_ICON="🧠" ;;
      *"Sonnet"*) MODEL_ICON="🎵" ;;
      *"Haiku"*) MODEL_ICON="⚡" ;;
      *) MODEL_ICON="🤖" ;;
    esac
    
    MODEL_SHORT=$(echo "$MODEL" | sed -E 's/Claude //; s/Opus 4\.1/O4.1/; s/Opus 4/O4/; s/Sonnet 4/S4/; s/3\.5 Sonnet/3.5S/; s/3 Opus/3O/; s/3 Haiku/3H/')
    
    # Session time formatting
    if [[ $DURATION -gt 0 ]]; then
      MINS=$((DURATION / 60000))
      SECS=$(( (DURATION % 60000) / 1000 ))
      SESSION_TIME=" ''${DIM}⏱''${RESET} ''${MINS}m''${SECS}s"
    else
      SESSION_TIME=""
    fi
    
    # Build statusline
    echo -en "''${BOLD}''${COLOR}▶ $ACCOUNT''${RESET} "
    echo -en "''${DIM}│''${RESET} 📂 $DIR_DISPLAY$GIT_INFO "
    echo -en "''${DIM}│''${RESET} $MODEL_ICON $MODEL_SHORT "
    echo -en "''${DIM}│''${RESET} ''${COLOR}\$''${RESET}$(printf "%.2f" "$COST")"
    echo -e "$SESSION_TIME"
  '';

  # 4. Box Drawing Style - Multi-line with Unicode box characters
  boxDrawingScriptText = /* bash */ ''
    # Parse JSON
    JSON=$(cat)
    ACCOUNT=$(echo "$JSON" | jq -r '.account // "user"')
    MODEL=$(cc_model_abbrev "$(echo "$JSON" | jq -r '.model.display_name // "Claude"')")
    ACCOUNT=$(cc_acct_abbrev "$ACCOUNT")
    DIR=$(cc_session_dir "$JSON")
    COST=$(echo "$JSON" | jq -r '.cost.total_cost_usd // 0')
    LINES_ADDED=$(echo "$JSON" | jq -r '.cost.total_lines_added // 0')
    LINES_REMOVED=$(echo "$JSON" | jq -r '.cost.total_lines_removed // 0')
    
    # Account color from checksum (using cksum as fallback to python3)
    if command -v python3 >/dev/null 2>&1; then
      COLOR_CODE=$(python3 -c "import binascii; print(binascii.crc32(b'$ACCOUNT') % 6 + 31)")
    else
      COLOR_CODE=$(($(echo -n "$ACCOUNT" | cksum | cut -d' ' -f1) % 6 + 31))
    fi
    
    COLOR="\033[1;''${COLOR_CODE}m"
    RESET='\033[0m'
    DIM='\033[2m'
    BOLD='\033[1m'
    
    # Session name (basename of the start directory)
    DIR_NAME=$(cc_session_name "$DIR")
    DIR_PARENT=""
    
    # Git info with ahead/behind indicators
    cd "$DIR" 2>/dev/null || true
    GIT_LINE=""
    if git rev-parse --git-dir >/dev/null 2>&1; then
      BRANCH=$(git symbolic-ref --short HEAD 2>/dev/null || echo "detached")
      REMOTE=$(git config --get "branch.$BRANCH.remote" 2>/dev/null || echo "")
      AHEAD_BEHIND=""
      
      if [[ -n "$REMOTE" ]] && [[ "$BRANCH" != "detached" ]]; then
        AHEAD=$(git rev-list --count HEAD..."$REMOTE/$BRANCH" 2>/dev/null || echo 0)
        BEHIND=$(git rev-list --count "$REMOTE/$BRANCH"...HEAD 2>/dev/null || echo 0)
        [[ $AHEAD -gt 0 ]] && AHEAD_BEHIND+=" ↑$AHEAD"
        [[ $BEHIND -gt 0 ]] && AHEAD_BEHIND+=" ↓$BEHIND"
      fi
      
      GIT_LINE="''${DIM}├─''${RESET} ''${COLOR}⎇''${RESET} $BRANCH$AHEAD_BEHIND"
    fi
    
    # Model display
    MODEL_DISPLAY=$(echo "$MODEL" | sed -E 's/Claude //; s/Opus 4\.1/Opus-4.1/; s/Opus 4/Opus-4/; s/Sonnet 4/Sonnet-4/')
    
    # Format cost with color using bc
    COST_COLOR=""
    if command -v bc >/dev/null 2>&1; then
      if (( $(echo "$COST > 1" | bc -l) )); then
        COST_COLOR="\033[38;5;196m"  # Red for high cost
      elif (( $(echo "$COST > 0.5" | bc -l) )); then
        COST_COLOR="\033[38;5;214m"  # Orange for medium
      else
        COST_COLOR="\033[38;5;82m"   # Green for low
      fi
    else
      # Fallback without bc
      COST_COLOR="\033[38;5;82m"   # Default green
    fi
    
    # Lines changed
    LINES_INFO=""
    if [[ $LINES_ADDED -gt 0 ]] || [[ $LINES_REMOVED -gt 0 ]]; then
      LINES_INFO=" ''${DIM}(+''${LINES_ADDED}/-''${LINES_REMOVED})''${RESET}"
    fi
    
    # Build multi-line display
    echo -e "''${DIM}╭──''${RESET} ''${BOLD}''${COLOR}$ACCOUNT''${RESET} ''${DIM}──────────────╮''${RESET}"
    echo -e "''${DIM}├─''${RESET} 📍 ''${DIR_PARENT:+$DIR_PARENT/}''${BOLD}$DIR_NAME''${RESET}"
    [[ -n "$GIT_LINE" ]] && echo -e "$GIT_LINE"
    echo -e "''${DIM}├─''${RESET} 🤖 $MODEL_DISPLAY"
    echo -e "''${DIM}╰─''${RESET} ''${COST_COLOR}\$$(printf "%.3f" "$COST")''${RESET}$LINES_INFO ''${DIM}──────────────╯''${RESET}"
  '';

  # 5. Performance-Optimized Style - Fast with caching
  performanceOptimizedScriptText = /* bash */ ''
    # Cache directory for expensive operations
    CACHE_DIR="/tmp/claude-statusline-cache"
    mkdir -p "$CACHE_DIR"
    
    # Read JSON once
    JSON=$(cat)
    ACCOUNT=$(echo "$JSON" | jq -r '.account // "user"')
    MODEL=$(cc_model_abbrev "$(echo "$JSON" | jq -r '.model.display_name // "Claude"')")
    ACCOUNT=$(cc_acct_abbrev "$ACCOUNT")
    DIR=$(cc_session_dir "$JSON")
    COST=$(echo "$JSON" | jq -r '.cost.total_cost_usd // 0')

    # Fast hash-based color (no external commands)
    HASH=0
    for ((i=0; i<''${#ACCOUNT}; i++)); do
      HASH=$(( (HASH * 31 + $(printf "%d" "'''${"ACCOUNT:$i:1"}")) % 256 ))
    done
    COLOR_INDEX=$((HASH % 6))
    
    # Pre-computed ANSI colors
    COLORS=('\033[38;5;39m' '\033[38;5;42m' '\033[38;5;208m' '\033[38;5;201m' '\033[38;5;226m' '\033[38;5;51m')
    COLOR="''${COLORS[$COLOR_INDEX]}"
    RESET='\033[0m'
    
    # Session name (basename of the start directory)
    DIR_DISPLAY=$(cc_session_name "$DIR")
    
    # Cached git info (updates every 5 seconds)
    GIT_CACHE="$CACHE_DIR/git-$(echo -n "$DIR" | md5sum | cut -c1-8)"
    GIT_INFO=""
    
    if [[ ! -f "$GIT_CACHE" ]] || [[ $(find "$GIT_CACHE" -mmin +0.083 2>/dev/null) ]]; then
      # Update cache
      if cd "$DIR" 2>/dev/null && git rev-parse --git-dir >/dev/null 2>&1; then
        BRANCH=$(git symbolic-ref --short HEAD 2>/dev/null || echo "HEAD")
        echo "$BRANCH" > "$GIT_CACHE"
        GIT_INFO=" | $BRANCH"
      else
        echo "" > "$GIT_CACHE"
      fi
    elif [[ -s "$GIT_CACHE" ]]; then
      # Use cache
      GIT_INFO=" | $(cat "$GIT_CACHE")"
    fi
    
    # Model abbreviation (optimized)
    case "$MODEL" in
      *"Opus 4.1"*) M="O4.1" ;;
      *"Opus 4"*) M="O4" ;;
      *"Sonnet 4"*) M="S4" ;;
      *"3.5 Sonnet"*) M="3.5S" ;;
      *"3 Opus"*) M="3O" ;;
      *"3 Haiku"*) M="3H" ;;
      *) M="''${MODEL:0:8}" ;;
    esac
    
    # Single printf for output (fastest)
    printf "''${COLOR}%s''${RESET} › %s%s | %s | \$%.2f\n" "$ACCOUNT" "$DIR_DISPLAY" "$GIT_INFO" "$M" "$COST"
  '';

  # Available statusline scripts
  statuslineScripts = {
    claude-statusline-powerline = mkStatuslineScript {
      name = "claude-statusline-powerline";
      style = "powerline";
      deps = gitDeps ++ hashingDeps;
    };

    claude-statusline-minimal = mkStatuslineScript {
      name = "claude-statusline-minimal";
      style = "minimal";
      deps = gitDeps ++ hashingDeps;
    };

    claude-statusline-context = mkStatuslineScript {
      name = "claude-statusline-context";
      style = "context";
      deps = gitDeps ++ hashingDeps;
    };

    claude-statusline-box = mkStatuslineScript {
      name = "claude-statusline-box";
      style = "box";
      deps = advancedDeps;
    };

    claude-statusline-fast = mkStatuslineScript {
      name = "claude-statusline-fast";
      style = "fast";
      deps = gitDeps ++ hashingDeps;
      optimized = true;
    };
  };

in
{
  options.programs.claude-code.statusline = {
    enable = mkOption {
      type = types.bool;
      default = false;
      description = "Enable Claude Code statusline integration with multiple styles";
    };

    style = mkOption {
      type = types.enum [ "powerline" "minimal" "context" "box" "fast" ];
      default = "minimal";
      description = ''
        Statusline style to use:
        - powerline: Segment-based with powerline separators and colors
        - minimal: Clean single-line with smart abbreviations  
        - context: Information-dense with context tracking
        - box: Multi-line display with Unicode box drawing
        - fast: Performance-optimized with caching
      '';
    };

    enableAllStyles = mkOption {
      type = types.bool;
      default = false;
      description = "Install all statusline styles for testing and switching";
    };

    obfuscate = mkOption {
      type = types.bool;
      default = true;
      description = ''
        Show terse, cryptic labels so onlookers can't read the account tier or
        exact model: account as its first letter (MAX -> M, PRO -> P) and model
        as family initial + version digits ("Opus 5.5" -> O55).
      '';
    };

    testMode = mkOption {
      type = types.bool;
      default = false;
      description = "Enable test mode with mock JSON data generation";
    };

    # Plan 046 T7 — statusLine.refreshInterval / padding. Verified against
    # code.claude.com/docs/en/statusline + CHANGELOG v2.1.97 (refreshInterval
    # re-runs the status line command every N seconds).
    refreshInterval = mkOption {
      type = types.nullOr types.ints.positive;
      default = null;
      example = 5;
      description = ''
        Re-run the status line command every N seconds
        (`statusLine.refreshInterval`, CC >= 2.1.97). Null = upstream default
        (refresh on session events only).
      '';
    };

    padding = mkOption {
      type = types.int;
      default = 0;
      example = 1;
      description = "Horizontal padding around the status line (`statusLine.padding`).";
    };
  };

  # Add statusline configuration to the internal settings system
  options.programs.claude-code._internal.statuslineSettings = mkOption {
    type = types.attrs;
    internal = true;
    default = { };
  };

  config = mkIf cfg.enable {
    # Configure Claude Code statusline through the internal settings system
    # Use stable command name instead of absolute paths to avoid breakage on rebuilds
    programs.claude-code._internal.statuslineSettings = {
      statusLine = {
        type = "command";
        command = "claude-statusline-${cfg.style}";
        inherit (cfg) padding;
      } // optionalAttrs (cfg.refreshInterval != null) {
        inherit (cfg) refreshInterval;
      };
    };

    # Install the selected statusline script and test scripts
    home.packages = [
      statuslineScripts."claude-statusline-${cfg.style}"
    ] ++ optionals cfg.enableAllStyles (attrValues statuslineScripts)
    ++ optionals cfg.testMode [
      (writers.writeBashBin "test-claude-statusline" ''
        #!/usr/bin/env bash
        # Test Claude Code statusline with mock data
        
        echo "Testing Claude Code statusline styles..."
        echo
        
        # Generate mock JSON data
        MOCK_JSON='{
          "hook_event_name": "Status",
          "session_id": "test-session-123",
          "account": "test@example.com",
          "model": {
            "id": "claude-opus-4-1",
            "display_name": "Claude Opus 4.1"
          },
          "workspace": {
            "current_dir": "'$(pwd)'",
            "project_dir": "'$(pwd)'"
          },
          "version": "1.0.80",
          "cost": {
            "total_cost_usd": 0.42,
            "total_duration_ms": 45000,
            "total_lines_added": 156,
            "total_lines_removed": 23
          },
          "context_window": {
            "total_input_tokens": 358866,
            "total_output_tokens": 1200,
            "context_window_size": 1000000
          }
        }'
        
        # Test selected style
        echo "=== Current Style: ${cfg.style} ==="
        echo "$MOCK_JSON" | claude-statusline-${cfg.style}
        echo
        
        ${optionalString cfg.enableAllStyles ''
        # Test all styles if enabled
        for style in powerline minimal context box fast; do
          if [[ "$style" != "${cfg.style}" ]]; then
            echo "=== Style: $style ==="
            echo "$MOCK_JSON" | claude-statusline-$style
            echo
          fi
        done
        ''}
        
        echo "Testing complete! Configure your Claude Code settings.json with:"
        echo "{" 
        echo '  "statusLine": {'
        echo '    "type": "command",'
        echo '    "command": "'${statuslineScripts."claude-statusline-${cfg.style}"}/bin/claude-statusline-${cfg.style}'",'
        echo '    "padding": 0'
        echo '  }'
        echo "}"
      '')
    ];
  };
}
