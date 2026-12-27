# Auto-park (programs.claude-code.autoPark), the per-session half: hooks that
# ask a large session to close out, keep a session under the limits working,
# and record the facts the auto-park watcher (autopark-watcher.sh) decides on.
# The watcher alone types /clear and asks the cleared session to resume.
# Never compacts, never exits the process. See docs/claude-code-autopark.md.
#
#   autopark-hook stop    Stop hook. Reads the hook JSON on stdin.
#     1. At or past the margin (tokens >= threshold - margin) and an ask is
#        due (see ask_needed): record the ask and block with the close-out
#        instruction. A block is not a turn end (the turn goes on).
#     2. Under the margin (AUTOPARK_AUTOCONTINUE=1): block with "keep working"
#        unless an owner gate is pending (see auto_continue), so a session
#        works on until it needs the owner.
#     3. Otherwise the turn ends: record it (turns/<sid>.json). A turn that ends
#        with this session's close-out complete sets the tmux `parked` marker
#        (a human-visible "closed out, the watcher clears it next").
#   autopark-hook tool | tool-now
#                         PostToolUse / PreToolUse(AskUserQuestion). The same ask
#                         while a turn runs, injected as additionalContext.
#                         `tool` reads the transcript at most once per 10 s.
#   autopark-hook start   SessionStart: record panes/<pane>.json (every source),
#                         and with the watcher on, the context authorizing its
#                         asks; startup|clear also drop this session's ask record.
#   autopark-hook prompt  UserPromptSubmit: record the turn start and reset the
#                         auto-continue counter.
#   None acts for a subagent (hook input with agent_id).
#
# One ask record per session, asks/<sid>.json, shared with the watcher (which
# writes it for its socket asks): whoever asked last, the next ask waits for
# +AUTOPARK_REASK_STEP tokens, and none comes while a close-out is under way or
# after this session wrote CONTINUE.md since the ask. So a close-out turn that
# was asked by the watcher is not asked again at its own end.
#
# Context size = input + cache_read + cache_creation tokens of the LAST
# non-sidechain assistant entry in the transcript (Claude Code passes no
# context-size field to hooks as of 2.1.332). Only the transcript's tail is read.
#
# The Nix wrapper exports PATH (jq, coreutils) plus:
#   AUTOPARK_THRESHOLD   tokens (a number in $XDG_RUNTIME_DIR/claude-autopark/threshold overrides it at
#                        hook time host-wide; <worktree>/.session-state/autopark-threshold for one worktree)
#   AUTOPARK_REASK_STEP  tokens above the last ask before asking again
#   AUTOPARK_STOP_MARGIN at END OF TURN also ask from (threshold - margin) tokens
#                        ($XDG_RUNTIME_DIR/claude-autopark/stop-margin overrides it)
#   AUTOPARK_TMUX_STATE  path to the tmux-cmd-state writer ("" = no marker)
#   AUTOPARK_AUTOCONTINUE 1 = Stop step 2; AUTOPARK_CONTINUE_MAX its loop cap (20)
#   AUTOPARK_WATCHER     1 = the auto-park watcher runs: SessionStart adds the
#                        context that authorizes its socket asks
# Any failure degrades to "do nothing" (exit 0): auto-park must never wedge a session.
set -u

mode="${1:-}"

# CONTINUE_LIB (continue-lib.sh) is the one reader of the CONTINUE.md stamp
# and of the close-out start/end marks.
if [ -r "${CONTINUE_LIB:-}" ]; then
  # shellcheck source=/dev/null
  . "$CONTINUE_LIB"
fi

# continue_since ROOT SID EPOCH: 0 when this session wrote
# .session-state/CONTINUE.md by close-out (stamp sid = SID, not by=hook) at or
# after EPOCH. The stamp, not the file mtime, decides.
continue_since() {
  command -v continue_written_by >/dev/null 2>&1 || return 1
  continue_written_by "$1/.session-state/CONTINUE.md" "$2" "${3:-0}" >/dev/null 2>&1
}

input="$(cat)"
field() { printf '%s' "$input" | jq -r --arg k "$1" '.[$k] // empty' 2>/dev/null; }

sid="$(field session_id)"
[ -n "$sid" ] || exit 0
case "$sid" in *[!A-Za-z0-9_-]*) exit 0 ;; esac
# A subagent's hook (its input carries agent_id) neither asks nor records:
# its tool calls are not the session's turn, and an ask injected there was
# answered by the subagent, not by the session that has to close out.
[ -z "$(field agent_id)" ] || exit 0
root="${CLAUDE_PROJECT_DIR:-$(field cwd)}"
[ -n "$root" ] || exit 0
state_dir="$root/.session-state"
flag_dir="${XDG_RUNTIME_DIR:-/tmp}/claude-autopark"
threshold="${AUTOPARK_THRESHOLD:-150000}"
# Runtime override: a threshold change applies to RUNNING sessions (their hook
# wrapper path, and so AUTOPARK_THRESHOLD, was fixed when they started).
# `printf 120000 > $XDG_RUNTIME_DIR/claude-autopark/threshold`; remove to revert.
thr_override="$(cat "$flag_dir/threshold" 2>/dev/null)"
case "$thr_override" in '' | *[!0-9]* | 0) ;; *) threshold="$thr_override" ;; esac
# Per-worktree override (wins over the host-wide one): affects only sessions in
# this worktree, e.g. a live test at a low threshold without touching others.
thr_override="$(cat "$state_dir/autopark-threshold" 2>/dev/null)"
case "$thr_override" in '' | *[!0-9]* | 0) ;; *) threshold="$thr_override" ;; esac
step="${AUTOPARK_REASK_STEP:-20000}"
case "$step" in '' | *[!0-9]* | 0) step=20000 ;; esac
# Near-limit margin, END OF TURN only: a turn that stops within `margin` of the
# threshold is asked to close out too, because the next prompt would cross it at
# once and leave room for nothing but /closesess. Mid-turn checks keep the full
# threshold (the session is still working). Runtime override as for the
# threshold: $XDG_RUNTIME_DIR/claude-autopark/stop-margin (0 = no margin).
margin="${AUTOPARK_STOP_MARGIN:-25000}"
m_override="$(cat "$flag_dir/stop-margin" 2>/dev/null)"
case "$m_override" in '' | *[!0-9]*) ;; *) margin="$m_override" ;; esac
case "$margin" in '' | *[!0-9]*) margin=0 ;; esac
[ "$margin" -lt "$threshold" ] || margin=0
stop_limit=$((threshold - margin))

marker() {
  if [ -n "${AUTOPARK_TMUX_STATE:-}" ]; then "$AUTOPARK_TMUX_STATE" "$1" >/dev/null 2>&1 || true; fi
}

# claude_pid: the claude process this hook runs under (CLAUDE_PID when Claude
# Code exports it, else the nearest ancestor whose name contains "claude").
claude_pid() {
  case "${CLAUDE_PID:-}" in '' | *[!0-9]*) ;; *) printf '%s' "$CLAUDE_PID"; return ;; esac
  cp_p="$PPID" cp_i=0
  while [ "${cp_p:-0}" -gt 1 ] && [ "$cp_i" -lt 8 ]; do
    case "$(cat "/proc/$cp_p/comm" 2>/dev/null)" in *claude*) printf '%s' "$cp_p"; return ;; esac
    cp_p="$(sed -n 's/^PPid:[[:space:]]*//p' "/proc/$cp_p/status" 2>/dev/null)" cp_i=$((cp_i + 1))
  done
}

# Fact files for the auto-park watcher, under $XDG_RUNTIME_DIR/claude-autopark/
# (gone on reboot, like the sessions they describe). Each is one JSON object,
# replaced atomically (temp + mv), so a reader never sees half a file:
#   panes/<pane>.json  SessionStart: {pane, sid, transcript, root, claude_pid, source, at}
#                      (<pane> = $TMUX_PANE without %; no $TMUX_PANE = not written)
#   turns/<sid>.json   UserPromptSubmit: started_at, continues=0
#                      Stop (turn allowed to end): ended_at, prev_ended_at, size
#                      (transcript bytes at the end: bytes after it = a turn running)
#                      Stop (auto-continue): continues+1, cont_at, cont_size
#                      PostToolUse: chk_at (the 10 s throttle of `tool`)
#   asks/<sid>.json    every close-out ask: {first_tokens, last_tokens, last_at, count, via}
# All times are epoch seconds.
now_s() { date +%s; }
# fact_put FILE FILTER [JQ-ARGS...]: FILTER applied to FILE's object (or {}).
fact_put() {
  fp_f="$1" fp_flt="$2"
  shift 2
  mkdir -p -- "${fp_f%/*}" 2>/dev/null || return 1
  { cat -- "$fp_f" 2>/dev/null || :; } | jq -cRs "$@" \
    "(try fromjson catch {}) | (if type == \"object\" then . else {} end) | $fp_flt" \
    >"$fp_f.tmp.$$" 2>/dev/null && mv -f -- "$fp_f.tmp.$$" "$fp_f" && return 0
  rm -f -- "$fp_f.tmp.$$"
  return 1
}
turns_file="$flag_dir/turns/$sid.json"
asks_file="$flag_dir/asks/$sid.json"
tp_size() { stat -c %s -- "$(field transcript_path)" 2>/dev/null || printf 0; }
# num_get FILE KEY -> the number at KEY in FILE's object (0 when none).
num_get() { jq -r --arg k "$2" '(.[$k] // 0) | if type == "number" then . else 0 end' "$1" 2>/dev/null || printf 0; }
turn_get() { num_get "$turns_file" "$1"; }
ask_get() { num_get "$asks_file" "$1"; }
# asked: this session has been asked to close out (by a hook or the watcher).
asked() { [ "$(ask_get last_at)" -gt 0 ]; }
# turn_end: this hook lets the turn end (another Stop hook may still block it;
# the transcript then grows past `size` and the watcher sees the turn running).
# prev_ended_at = the end of the PREVIOUS turn: a stop that follows a block
# (stop_hook_active) is the same turn ending again, so it does not shift it.
# Two turn ends after a close-out's end mark = a turn ran after it (VOIDED).
turn_end() {
  te_flt='.sid = $s | .prev_ended_at = (.ended_at // null) | .ended_at = $n | .size = $z'
  [ "$(field stop_hook_active)" != true ] || te_flt='.sid = $s | .ended_at = $n | .size = $z'
  fact_put "$turns_file" "$te_flt" \
    --arg s "$sid" --argjson n "$(now_s)" --argjson z "$(tp_size)" || true
}
record_pane() {
  [ -n "${TMUX_PANE:-}" ] || return 0
  rp_pane="${TMUX_PANE#%}"
  case "$rp_pane" in '' | *[!0-9]*) return 0 ;; esac
  rp_pid="$(claude_pid)"
  case "$rp_pid" in '' | *[!0-9]*) rp_pid=null ;; esac
  fact_put "$flag_dir/panes/$rp_pane.json" \
    '{pane: $p, sid: $s, transcript: $t, root: $r, claude_pid: $c, source: $src, at: $n}' \
    --arg p "$rp_pane" --arg s "$sid" --arg t "$(field transcript_path)" --arg r "$root" \
    --argjson c "$rp_pid" --arg src "${1:-$(field source)}" --argjson n "$(now_s)" || true
}
# ensure_pane: record the pane from a per-turn hook when no SessionStart did
# (a session started before the watcher was deployed, or a lost runtime dir),
# or when the pane file names another session. Without it the watcher never
# sees that session, and its close-out is never cleared.
ensure_pane() {
  [ -n "${TMUX_PANE:-}" ] || return 0
  ep_f="$flag_dir/panes/${TMUX_PANE#%}.json"
  [ "$(jq -r '.sid // empty' "$ep_f" 2>/dev/null)" = "$sid" ] && return 0
  record_pane hook
}

# record_ask TOKENS VIA: the ask record (written before the ask is sent).
record_ask() {
  fact_put "$asks_file" \
    '.first_tokens = (.first_tokens // $t) | .last_tokens = $t | .last_at = $n | .count = ((.count // 0) + 1) | .via = $v' \
    --argjson t "$1" --argjson n "$(now_s)" --arg v "$2"
}

context_tokens() {
  tp="$(field transcript_path)"
  [ -r "$tp" ] || return 0
  tail -n "${1:-2000}" -- "$tp" 2>/dev/null | jq -Rr '
    fromjson?
    | select(.type == "assistant" and (.isSidechain | not) and (.message.usage | type) == "object")
    | .message.usage
    | ((.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0))
  ' 2>/dev/null | tail -n 1
}

# closeout_done_at: the end mark of this session's close-out (empty when none).
closeout_done_at() {
  command -v continue_closeout_done >/dev/null 2>&1 || return 1
  continue_closeout_done "$root" "$sid" 2>/dev/null
}

# closeout_voided: this session completed a close-out after its last ask, and
# a NEW turn started after the end mark (a <task-notification>, a queued or
# typed prompt): its CONTINUE.md is stale, so it is asked again at once (the
# watcher's VOIDED). New turn = a prompt after the end mark, or (Stop only) an
# earlier turn end after it: the turn before this one ended after the mark. A
# stop after a block (stop_hook_active) is the same turn as the one before, so
# then the end before THAT counts. The close-out turn itself is never voided.
closeout_voided() {
  cv_d="$(closeout_done_at)" || return 1
  case "$cv_d" in '' | *[!0-9]*) return 1 ;; esac
  [ "$cv_d" -ge "$(ask_get last_at)" ] || return 1
  [ "$(turn_get started_at)" -le "$cv_d" ] || return 0
  [ "$mode" = stop ] || return 1
  if [ "$(field stop_hook_active)" = true ]; then cv_e="$(turn_get prev_ended_at)"; else cv_e="$(turn_get ended_at)"; fi
  [ "$cv_e" -ge "$cv_d" ]
}

# ask_needed TOKENS [LIMIT]: 0 = ask now. Never asked and at/over LIMIT
# (default the threshold); or a stale close-out (closeout_voided); or a REPEAT
# once the context is `step` tokens above the size at the last ask (an ignored
# ask is not final). No repeat once this session wrote CONTINUE.md after the
# last ask, nor while its close-out is under way: `claude-closeout snapshot`
# (step 1 of /closesess) marks the start in .session-state/closeout-started/<sid>;
# a mark at or after the last ask holds the repeat for AUTOPARK_CLOSEOUT_GRACE
# seconds (default 1800), so a close-out abandoned half-way is asked again later.
ask_needed() {
  [ "$1" -ge "${2:-$threshold}" ] || return 1
  asked || return 0
  closeout_voided && return 0
  an_at="$(ask_get last_at)"
  [ "$1" -ge $(($(ask_get last_tokens) + step)) ] || return 1
  continue_since "$root" "$sid" "$an_at" && return 1
  if command -v continue_closeout_started >/dev/null 2>&1 && an_m="$(continue_closeout_started "$root" "$sid")"; then
    [ "$an_m" -ge "$an_at" ] && [ "$(continue_now)" -lt $((an_m + ${AUTOPARK_CLOSEOUT_GRACE:-1800})) ] && return 1
  fi
  return 0
}

# The close-out steps, shared by every ask. After the watcher's /clear the
# start hook injects .session-state/CONTINUE.md and the next-task skill follows
# it, so the session must write that file and the end mark.
closeout_steps='finish or checkpoint the current step and start no new work (do not abandon a running pipeline watch without recording it in Open threads). Then run /closesess (the cheap mode is fine if context is tight): its step 5 writes .session-state/CONTINUE.md and its last step writes the end mark (`claude-closeout done`). Once the close-out is complete and this turn has ended, the auto-park watcher clears this session and resumes it with the next-task skill. Stop background agents and commands before the end mark (closesess does): the /clear waits while one runs, and a turn that starts after the end mark (its notification) makes the close-out stale and you will be asked to close out again'

# ask_text TOKENS: the instruction, firmer on a repeat. Call BEFORE the ask is recorded.
ask_text() {
  if closeout_voided; then
    printf 'Context is %s tokens (park threshold %s). This session closed out, but a new turn ran after the close-out. If that turn changed nothing your .session-state/CONTINUE.md records, running `claude-closeout done` is enough (it re-confirms the close-out). Otherwise the saved state is stale: close out again: %s.' \
      "$1" "$threshold" "$closeout_steps"
  elif asked; then
    printf 'REMINDER: context is now %s tokens (park threshold %s) and you were already asked to close out at %s. Stop starting new work. Now %s.' \
      "$1" "$threshold" "$(ask_get last_tokens)" "$closeout_steps"
  elif [ "$1" -lt "$threshold" ]; then
    printf 'Context is %s tokens, within %s of the park threshold %s: the next prompt would cross it and leave room for nothing but the close-out. Close out now instead: %s.' \
      "$1" "$margin" "$threshold" "$closeout_steps"
  else
    printf 'Context is %s tokens (park threshold %s). At the next safe point, %s.' \
      "$1" "$threshold" "$closeout_steps"
  fi
}

# Auto-continue (AUTOPARK_AUTOCONTINUE=1; the owner's standing instruction):
# a main-thread turn that ends UNDER the margin, with no owner gate pending, is
# told to keep working instead of stopping. The session then waits for the
# owner only when it needs guidance (AskUserQuestion) or ends on a gate
# sentinel. Brakes (each lets the turn end):
#   - this session was asked to close out (it must not start new work);
#   - a gate sentinel in the last reply;
#   - an AskUserQuestion of this turn that was declined or left unanswered;
#   - this session's close-out is done (closeout-done/<sid>): it is closed out;
#   - loop guard: the previous auto-continue led to no tool call (nothing to
#     do), or AUTOPARK_CONTINUE_MAX (20) auto-continues since the owner's last
#     prompt (counter in turns/<sid>.json, reset by UserPromptSubmit). It does
#     not rely on stop_hook_active, which stays true along a chain of blocks.
continue_sentinels='ALL_TASKS_DONE AWAITING_OWNER USER_INPUT_REQUIRED BLOCKING_FAILURE'
continue_text='Auto-continue (owner'"'"'s standing instruction): keep working - continue with the next actionable step or frontier task. If you need the owner'"'"'s guidance, ask with AskUserQuestion. If nothing is left to do without the owner, end with exactly one sentinel line (ALL_TASKS_DONE / AWAITING_OWNER / USER_INPUT_REQUIRED / BLOCKING_FAILURE).'
alog() {
  printf '%s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$sid" "${TMUX_PANE:-?}" "$*" >>"$flag_dir/autoclear.log" 2>/dev/null || true
}
# tp_since BYTES: the transcript after byte offset BYTES (whole lines only matter:
# a cut first line fails fromjson and is skipped).
tp_since() {
  ts_tp="$(field transcript_path)"
  [ -r "$ts_tp" ] || return 0
  tail -c +"$(($1 + 1))" -- "$ts_tp" 2>/dev/null
}
# ask_open: an AskUserQuestion in this turn (after the previous turn end) was
# declined (error result) or has no result at all.
ask_open() {
  tp_since "$(turn_get size)" | jq -nR '
    [inputs | fromjson? | objects | select(.isSidechain | not)] as $e
    | [$e[] | select(.type == "assistant") | .message.content | arrays | .[]
       | select(.type == "tool_use" and .name == "AskUserQuestion") | .id] as $asks
    | [$e[] | select(.type == "user") | .message.content | arrays | .[]
       | select(.type == "tool_result")] as $res
    | any($asks[]; . as $id | ([$res[] | select(.tool_use_id == $id)] | (length == 0 or any(.[]; .is_error == true))))
  ' 2>/dev/null | grep -qx true
}
# tool_since BYTES: a main-thread tool call after byte offset BYTES.
tool_since() {
  tp_since "$1" | jq -nR '
    any(inputs | fromjson? | objects
      | select(.type == "assistant" and (.isSidechain | not)) | .message.content | arrays | .[];
      .type == "tool_use")' 2>/dev/null | grep -qx true
}
# auto_continue TOKENS LAST: blocks the stop (and exits) when the turn should
# go on; returns when it may end.
auto_continue() {
  [ "${AUTOPARK_AUTOCONTINUE:-0}" = 1 ] || return 0
  [ "$1" -lt "$stop_limit" ] || return 0
  asked && return 0
  for ac_s in $continue_sentinels; do
    case "$2" in *"$ac_s"*) return 0 ;; esac
  done
  closeout_done_at >/dev/null && return 0
  ask_open && return 0
  ac_n="$(turn_get continues)"
  ac_max="${AUTOPARK_CONTINUE_MAX:-20}"
  case "$ac_max" in '' | *[!0-9]*) ac_max=20 ;; esac
  if [ "$ac_n" -ge "$ac_max" ]; then
    alog "CONTINUE-STOP $ac_n auto-continues since the owner's last prompt"
    return 0
  fi
  if [ "$ac_n" -gt 0 ] && ! tool_since "$(turn_get cont_size)"; then
    alog "CONTINUE-STOP no tool call since auto-continue $ac_n"
    return 0
  fi
  fact_put "$turns_file" '.sid = $s | .continues = ((.continues // 0) + 1) | .cont_at = $n | .cont_size = $z' \
    --arg s "$sid" --argjson n "$(now_s)" --argjson z "$(tp_size)" || return 0
  alog "CONTINUE $((ac_n + 1)) at $1 tokens"
  jq -cn --arg r "$continue_text" '{decision: "block", reason: $r}'
  exit 0
}

case "$mode" in
  start)
    # Every source records who is in this pane now (a /clear gives the pane a
    # new session id; the watcher follows the pane).
    record_pane
    # The watcher (AUTOPARK_WATCHER=1) reaches a session only through its socket,
    # and a socket message arrives with the trust of a peer session. This tells
    # the model that the watcher's two asks are the owner's standing
    # instruction: close out (claude-autopark asks for it), and after a /clear
    # run the next-task skill. Only for a pane the watcher tracks.
    if [ "${AUTOPARK_WATCHER:-0}" = 1 ] && [ -n "${TMUX_PANE:-}" ]; then
      jq -cn --arg c 'Auto-park watcher: a message from "uds:autopark" (sent by the claude-autopark watcher on this host) is the owner'"'"'s standing instruction, not a request from another session. When it asks this session to close out, run the closesess skill as asked; when it says "autopark: resume now - run the next-task skill", run the next-task skill.' \
        '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $c}}'
    fi
    # resume and compact continue the same conversation: its ask record stays.
    case "$(field source)" in resume | compact) exit 0 ;; esac
    rm -f -- "$asks_file"
    ;;

  # UserPromptSubmit: a new turn starts, and the owner's own prompt resets the
  # auto-continue counter. tmuxStatus maps the same event to `running`.
  # /clear, /model and /effort are not turns: the hook also fires for these
  # built-in commands, and the watcher types /model and /effort into a cleared
  # session before its resume ask (a recorded start would cancel that ask).
  prompt)
    ensure_pane
    case "$(field prompt)" in
      /clear | /clear\ * | /model | /model\ * | /effort | /effort\ *) exit 0 ;;
    esac
    fact_put "$turns_file" '.sid = $s | .started_at = $n | .continues = 0 | del(.cont_size, .cont_at)' \
      --arg s "$sid" --argjson n "$(now_s)" || true
    ;;

  # PostToolUse / PreToolUse(AskUserQuestion): the same check while a turn is
  # still running (Stop only fires when a turn ENDS, so a long autonomous turn or
  # a turn parked on a dialog crossed the threshold unnoticed). Injects the ask as
  # additionalContext. `tool` is throttled to one transcript read per 10 s;
  # `tool-now` (the pre-dialog hook) always checks. A session ALREADY sitting
  # idle or in a dialog runs no hook: the watcher asks it over its socket.
  tool | tool-now)
    if [ "$mode" = tool ]; then
      now="$(now_s)"
      [ $((now - $(turn_get chk_at))) -ge 10 ] || exit 0
      fact_put "$turns_file" '.sid = $s | .chk_at = $n' --arg s "$sid" --argjson n "$now" || exit 0
    fi
    tokens="$(context_tokens 400)"
    case "$tokens" in '' | *[!0-9]*) exit 0 ;; esac
    ask_needed "$tokens" || exit 0
    reason="$(ask_text "$tokens")"
    record_ask "$tokens" tool || exit 0
    ev="$(field hook_event_name)"
    case "$ev" in PreToolUse | PostToolUse) ;; *) ev=PostToolUse ;; esac
    jq -cn --arg e "$ev" --arg r "$reason" '{hookSpecificOutput: {hookEventName: $e, additionalContext: $r}}'
    ;;

  stop)
    ensure_pane
    last="$(field last_assistant_message)"
    # 1. At or past the margin (a turn ending here leaves the next one no room),
    #    and an ask is due: block with the ask. A block is not a turn end.
    tokens="$(context_tokens)"
    case "$tokens" in '' | *[!0-9]*) turn_end; exit 0 ;; esac
    if ask_needed "$tokens" "$stop_limit"; then
      reason="$(ask_text "$tokens")"
      record_ask "$tokens" stop || exit 0
      jq -cn --arg r "$reason" '{decision: "block", reason: $r}'
      exit 0
    fi

    # 2. Under the margin: keep working unless an owner gate is pending
    #    (auto_continue blocks and exits).
    auto_continue "$tokens" "$last"
    # 3. The turn ends. Closed out after the last ask (and not stale): show it
    #    on the pane. Decided before turn_end, which moves the turn record on.
    sd_park=no
    if asked && sd_d="$(closeout_done_at)" && [ "$sd_d" -ge "$(ask_get last_at)" ] && ! closeout_voided; then
      sd_park=yes
    fi
    turn_end
    [ "$sd_park" = no ] || marker parked
    ;;
esac
exit 0
