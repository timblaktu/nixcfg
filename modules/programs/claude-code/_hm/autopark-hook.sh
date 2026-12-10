# Auto-park (programs.claude-code.autoPark): a session that has grown past the
# context threshold closes out and parks, so the owner only has to type
# /clear then /next-task. Never compacts, never exits the process.
#
#   autopark-hook stop    Stop hook. Reads the hook JSON on stdin.
#     1. Parked already (.session-state/parked exists for this session):
#        re-assert the tmux `parked` marker (a new prompt set `running`).
#     2. Asked already (flag for this session_id) and the reply ends with the
#        PARKED line: write .session-state/parked + set the marker.
#     3. Not asked yet and context >= threshold: write the flag and block ONCE
#        with the park instruction. The flag makes a second ask impossible, so
#        it cannot loop.
#   autopark-hook start   SessionStart (startup|clear): remove the parked file
#                         and this session's flag (the marker is cleared by the
#                         tmuxStatus SessionStart mapping).
#
# Context size = input + cache_read + cache_creation tokens of the LAST
# non-sidechain assistant entry in the transcript (Claude Code passes no
# context-size field to hooks as of 2.1.332). Only the transcript's tail is read.
#
# The Nix wrapper exports PATH (jq, coreutils) plus:
#   AUTOPARK_THRESHOLD   tokens
#   AUTOPARK_TMUX_STATE  path to the tmux-cmd-state writer ("" = no marker)
# Any failure degrades to "do nothing" (exit 0): parking must never wedge a session.
set -u

mode="${1:-}"
input="$(cat)"
field() { printf '%s' "$input" | jq -r --arg k "$1" '.[$k] // empty' 2>/dev/null; }

sid="$(field session_id)"
[ -n "$sid" ] || exit 0
case "$sid" in *[!A-Za-z0-9_-]*) exit 0 ;; esac
root="${CLAUDE_PROJECT_DIR:-$(field cwd)}"
[ -n "$root" ] || exit 0
state_dir="$root/.session-state"
parked_file="$state_dir/parked"
flag_dir="${XDG_RUNTIME_DIR:-/tmp}/claude-autopark"
flag="$flag_dir/$sid"
threshold="${AUTOPARK_THRESHOLD:-200000}"
park_line='PARKED - owner: /clear then /next-task'

marker() {
  if [ -n "${AUTOPARK_TMUX_STATE:-}" ]; then "$AUTOPARK_TMUX_STATE" "$1" >/dev/null 2>&1 || true; fi
}

context_tokens() {
  tp="$(field transcript_path)"
  [ -r "$tp" ] || return 0
  tail -n 2000 -- "$tp" 2>/dev/null | jq -Rr '
    fromjson?
    | select(.type == "assistant" and (.isSidechain | not) and (.message.usage | type) == "object")
    | .message.usage
    | ((.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0))
  ' 2>/dev/null | tail -n 1
}

case "$mode" in
  start)
    rm -f -- "$parked_file" "$flag"
    ;;

  stop)
    # 1. Already parked: keep the marker showing until /clear.
    if [ -f "$parked_file" ] && [ "$(jq -r '.session_id // empty' "$parked_file" 2>/dev/null)" = "$sid" ]; then
      marker parked
      exit 0
    fi

    # 2. Asked earlier: park once the reply carries the PARKED line.
    if [ -f "$flag" ]; then
      last="$(field last_assistant_message)"
      case "$last" in
        *"$park_line"*)
          tokens="$(cat "$flag" 2>/dev/null)"
          case "$tokens" in '' | *[!0-9]*) tokens=0 ;; esac
          mkdir -p "$state_dir" || exit 0
          tmp="$(mktemp "$state_dir/.parked.XXXXXX")" || exit 0
          jq -n --arg w "$root" --arg s "$sid" --argjson c "$tokens" --argjson t "$threshold" \
            --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            '{worktree: $w, session_id: $s, context_tokens: $c, threshold: $t, parked_at: $at}' >"$tmp" &&
            mv -f -- "$tmp" "$parked_file"
          marker parked
          ;;
      esac
      exit 0
    fi

    # 3. First crossing: ask once.
    tokens="$(context_tokens)"
    case "$tokens" in '' | *[!0-9]*) exit 0 ;; esac
    [ "$tokens" -ge "$threshold" ] || exit 0
    mkdir -p "$flag_dir" && printf '%s\n' "$tokens" >"$flag" || exit 0
    reason="Context is $tokens tokens (park threshold $threshold). At the next safe point (finish or checkpoint the current step; do not abandon a running pipeline watch without recording it), run /closesess, then end your reply with one line: $park_line"
    jq -cn --arg r "$reason" '{decision: "block", reason: $r}'
    ;;
esac
exit 0
