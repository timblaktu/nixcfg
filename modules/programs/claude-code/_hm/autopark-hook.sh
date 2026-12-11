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

# Phase 2 (autoPark.autoClear, opt-in): a detached job started when the session
# parks. `autopark-hook autoclear <pane> <session_id> <root> <transcript> <secs>`
# waits, then re-checks EVERY guard and only then types /clear and /next-task
# into its own pane. Any failed guard = do nothing (the PARKED marker stays).
if [ "$mode" = autoclear ]; then
  pane="$2" sid="$3" root="$4" tp="$5" secs="$6"
  log="${XDG_RUNTIME_DIR:-/tmp}/claude-autopark/autoclear.log"
  say() { printf '%s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$sid" "$pane" "$*" >>"$log" 2>/dev/null; }
  t="$(command -v tmux 2>/dev/null)" || { say "SKIP no tmux"; exit 0; }
  parked_file="$root/.session-state/parked"
  sig() { stat -c '%s:%Y' -- "$tp" 2>/dev/null; }
  before="$(sig)"
  sleep "$secs"
  # Guard 1: still parked, by this session.
  [ "$(jq -r '.session_id // empty' "$parked_file" 2>/dev/null)" = "$sid" ] || { say "SKIP not parked any more"; exit 0; }
  # Guard 2: nobody is looking at the pane (active pane of the active window of an attached session).
  [ "$("$t" display -p -t "$pane" '#{pane_active}#{window_active}#{session_attached}' 2>/dev/null)" != 111 ] || { say "SKIP pane is in view"; exit 0; }
  # Guard 3: the session did nothing since parking.
  [ "$(sig)" = "$before" ] || { say "SKIP transcript changed"; exit 0; }
  # Guard 4: empty input box and no dialog. Claude Code draws the input as a
  # line starting with U+276F between two rules; a dialog replaces it.
  idle_input() {
    screen="$("$t" capture-pane -p -t "$pane" 2>/dev/null | tail -n 25)" || return 1
    case "$screen" in *"Do you want"* | *"❯ 1."*) return 1 ;; esac
    printf '%s\n' "$screen" | sed 's/\xc2\xa0/ /g' | grep -qx '❯ *'
  }
  idle_input || { say "SKIP input not empty or a prompt is showing"; exit 0; }
  "$t" send-keys -t "$pane" -l '/clear' && "$t" send-keys -t "$pane" Enter || { say "FAIL send /clear"; exit 0; }
  # Wait for SessionStart(clear) to remove the parked file, then resume.
  i=0
  while [ -f "$parked_file" ] && [ "$i" -lt 60 ]; do sleep 1; i=$((i + 1)); done
  [ ! -f "$parked_file" ] || { say "STOP /clear sent but parked file remained"; exit 0; }
  sleep 2
  idle_input || { say "STOP after /clear: input not idle"; exit 0; }
  "$t" send-keys -t "$pane" -l '/next-task' && "$t" send-keys -t "$pane" Enter || { say "FAIL send /next-task"; exit 0; }
  say "OK sent /clear + /next-task"
  exit 0
fi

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
threshold="${AUTOPARK_THRESHOLD:-150000}"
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
          # Phase 2 (opt-in): schedule this pane's own guarded /clear + /next-task.
          if [ "${AUTOPARK_AUTOCLEAR_SECS:-0}" -gt 0 ] && [ -n "${TMUX_PANE:-}" ]; then
            setsid -f "$0" autoclear "$TMUX_PANE" "$sid" "$root" "$(field transcript_path)" \
              "$AUTOPARK_AUTOCLEAR_SECS" </dev/null >/dev/null 2>&1 || true
          fi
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
