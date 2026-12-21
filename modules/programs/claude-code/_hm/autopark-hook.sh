# Auto-park (programs.claude-code.autoPark): a session that has grown past the
# context threshold closes out and parks, so the owner only has to type
# /clear then /next-task. Never compacts, never exits the process.
#
#   autopark-hook stop    Stop hook. Reads the hook JSON on stdin.
#     1. Parked already (.session-state/parked exists for this session):
#        re-assert the tmux `parked` marker (a new prompt set `running`); if
#        this turn again ends on the PARKED line, start the auto-clear job anew.
#     2. Asked already (flag for this session_id) and the reply ends with the
#        PARKED line: write .session-state/parked + set the marker.
#     3. Over the threshold and never asked, or asked and since grown by
#        AUTOPARK_REASK_STEP: write the flag (= tokens at this ask) and block with
#        the park instruction. Repeats are bounded: each needs +step tokens, and
#        none while /closesess is already running for this session.
#     4. Under the margin (AUTOPARK_AUTOCONTINUE=1): block with "keep working"
#        unless an owner gate is pending (see auto_continue), so a session
#        works on until it needs the owner. Otherwise record the turn end.
#   Every mode also writes the watcher's fact files (see fact_put below), and
#   none acts for a subagent (hook input with agent_id).
#   autopark-hook tool | tool-now
#                         PostToolUse / PreToolUse(AskUserQuestion). The same check
#                         while a turn runs, injected as additionalContext.
#                         `tool` reads the transcript at most once per 10 s.
#   autopark-hook start   SessionStart: record panes/<pane>.json (every source),
#                         and with the watcher on, the context authorizing its asks;
#                         startup|clear only: remove the parked file
#                         and this session's flag. If it was parked, write
#                         .session-state/resume-pending and re-set the blue
#                         marker, so the session stays visibly "waiting for
#                         /next-task" (a /clear wipes the screen and token gauge).
#   autopark-hook prompt  UserPromptSubmit: remove resume-pending; record the
#                         turn start and reset the auto-continue counter.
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
#   AUTOPARK_AUTOCONTINUE 1 = Stop step 4; AUTOPARK_CONTINUE_MAX its loop cap (20)
#   AUTOPARK_WATCHER     1 = the auto-park watcher runs: SessionStart adds the
#                        context that authorizes its socket asks
# Any failure degrades to "do nothing" (exit 0): parking must never wedge a session.
set -u

mode="${1:-}"
park_line='PARKED - owner: /clear then /next-task'

# CONTINUE_LIB (continue-lib.sh) is the one reader of the CONTINUE.md stamp.
if [ -r "${CONTINUE_LIB:-}" ]; then
  # shellcheck source=/dev/null
  . "$CONTINUE_LIB"
fi

# continue_since ROOT SID ASK_REF: 0 when this session wrote
# .session-state/CONTINUE.md by close-out (stamp sid = SID, not by=hook) at or
# after the ask (ASK_REF mtime). The stamp, not the file mtime, decides.
continue_since() {
  command -v continue_written_by >/dev/null 2>&1 || return 1
  cs_ep=0
  [ -f "$3" ] && cs_ep="$(stat -c %Y -- "$3" 2>/dev/null || printf 0)"
  continue_written_by "$1/.session-state/CONTINUE.md" "$2" "$cs_ep" >/dev/null 2>&1
}

# closeout_evidence ROOT ASK_REF SID: 0 when this session wrote CONTINUE.md
# after its first park ask (ASK_REF = the ask flag file). Shim S-EV (plan 074,
# logged, removed in S9): also accepts the old carriers of sessions still
# running an old /closesess body: a non-empty .session-state/resume-next or the
# active plan file written after the ask, or closesess-ran = SID and newer.
# A fresh HANDOFF.md alone never counts. Without evidence nothing is cleared,
# so a session that printed PARKED without saving its state keeps its context.
closeout_evidence() {
  continue_since "$1" "$3" "$2" && return 0
  closeout_evidence_old "$@" || return 1
  if command -v continuity_compat_log >/dev/null 2>&1; then continuity_compat_log S-EV "$1" "$3"; fi
  return 0
}
closeout_evidence_old() {
  ce_rn="$1/.session-state/resume-next"
  ce_ap="$(head -n 1 -- "$1/.session-state/active-plan" 2>/dev/null)"
  case "$ce_ap" in '' | /*) ;; *) ce_ap="$1/$ce_ap" ;; esac
  ce_cr="$1/.session-state/closesess-ran"
  if [ "$(cat "$ce_cr" 2>/dev/null)" = "$3" ]; then
    [ ! -f "$2" ] || [ "$ce_cr" -nt "$2" ] && return 0
  fi
  [ -f "$2" ] || return 1
  [ -s "$ce_rn" ] && [ "$ce_rn" -nt "$2" ] && return 0
  [ -n "$ce_ap" ] && [ -f "$ce_ap" ] && [ "$ce_ap" -nt "$2" ] && return 0
  return 1
}

# Phase 2 (autoPark.autoClear, opt-in): a detached job started when the session
# parks. `autopark-hook autoclear <pane> <session_id> <root> <transcript> <secs>`
# waits, then re-checks EVERY guard and only then types /clear and /next-task
# into its own pane. Any failed guard = do nothing (the PARKED marker stays).
if [ "$mode" = autoclear ]; then
  pane="$2" sid="$3" root="$4" tp="$5" secs="$6"
  log="${XDG_RUNTIME_DIR:-/tmp}/claude-autopark/autoclear.log"
  say() { printf '%s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$sid" "$pane" "$*" >>"$log" 2>/dev/null; }
  # One job per park: a session that started before an install keeps its old hook
  # entries next to the new ones, so two Stop hooks each start a job, and two jobs
  # typing at once submit `/clear/clear` as a prompt (nothing cleared). mkdir is
  # atomic: the first job wins, any other exits while it runs. Every exit of
  # the winning job releases the lock (a lock left behind by a skip blocked every
  # later job for that session id). Only copies of this script that have the
  # lock honour it.
  mkdir -p "${log%/*}" 2>/dev/null
  mkdir -- "${log%/*}/$sid.clearing" 2>/dev/null || { say "SKIP duplicate auto-clear job"; exit 0; }
  trap 'rmdir -- "${log%/*}/$sid.clearing" 2>/dev/null' EXIT
  t="$(command -v tmux 2>/dev/null)" || { say "SKIP no tmux"; exit 0; }
  parked_file="$root/.session-state/parked"
  sig() { stat -c '%s:%Y' -- "$tp" 2>/dev/null; }
  # Busy guard: the session must still be AT its park. Prints "idle" or why not.
  # A turn can go on after the PARKED reply: another Stop hook blocks the turn,
  # or input queued during the turn (a <task-notification>, a typed prompt)
  # starts a new one. The input box then still looks empty, so /clear typed now
  # would only be queued behind a turn that keeps growing the context. Idle =
  # the last main-thread user/assistant entry is the PARKED reply, nothing was
  # pending in the input queue at that point (popAll empties it), and nothing
  # was enqueued after it. (A lone dequeue after the reply is end-of-turn
  # bookkeeping, not a new turn.)
  busy_reason() {
    tail -n 400 -- "$tp" 2>/dev/null | jq -nRr --arg p "$park_line" '
      def pending: reduce (.[] | select(.type == "queue-operation") | .operation) as $o (0;
        if $o == "enqueue" then . + 1 elif $o == "popAll" then 0 elif . > 0 then . - 1 else 0 end);
      [inputs | fromjson? | objects] as $e
      | ([$e | to_entries[] | select((.value.type == "user" or .value.type == "assistant") and (.value.isSidechain | not)) | .key] | last) as $l
      | if $l == null then "no conversation in the transcript tail"
        elif $e[$l].type != "assistant" then "a new turn started after the park"
        elif ([$e[$l].message.content] | flatten | map(if type == "string" then . else (.text? // "") end) | join("") | contains($p) | not)
          then "the last reply is not the PARKED reply"
        elif ($e[: $l + 1] | pending) > 0 then "input was queued when it parked"
        elif ([$e[$l + 1 :][] | select(.type == "queue-operation" and .operation == "enqueue")] | length) > 0
          then "input queued after the park"
        else "idle" end' 2>/dev/null || printf 'transcript unreadable'
  }
  # Background work guard (kernel-exact): a background Bash command (also a
  # Monitor, or a background agent's own Bash call) is a child of the claude
  # process whose stdout is a Claude Code task file .../tasks/<id>.output. At
  # the park no foreground command runs, so any such child is background work
  # whose result would land in a session that was just cleared. Prints the
  # reason, or nothing. AUTOPARK_CLAUDE_PID is set by the Stop hook that started
  # this job; AUTOPARK_PROC_ROOT is a test seam (default /proc).
  # Only tasks of THIS conversation count: a background command keeps running
  # across /clear, and one started before it (a forgotten `while :` poll) would
  # otherwise block every later park of the worktree for good. A task belongs to
  # this conversation when its id appears in the transcript or in one of its
  # subagent transcripts (<transcript-without-.jsonl>/subagents/*.jsonl), where
  # the tool result that started it names it. The tasks/ directory does not
  # tell: it is keyed by the claude process's first session id, not the current one.
  bg_reason() {
    pr="${AUTOPARK_PROC_ROOT:-/proc}" cp="${AUTOPARK_CLAUDE_PID:-}"
    case "$cp" in '' | *[!0-9]*) return 0 ;; esac
    ids="" stale=""
    for st in "$pr"/[0-9]*/status; do
      [ "$(sed -n 's/^PPid:[[:space:]]*//p' "$st" 2>/dev/null)" = "$cp" ] || continue
      out="$(readlink -- "${st%/status}/fd/1" 2>/dev/null)" || continue
      case "$out" in */tasks/*.output) ;; *) continue ;; esac
      id="${out##*/}" id="${id%.output}"
      # An unreadable transcript keeps the task counted (fail safe: no clear).
      if [ -r "$tp" ] && ! grep -qF -- "$id" "$tp" "${tp%.jsonl}"/subagents/*.jsonl 2>/dev/null; then
        stale="$stale $id"
      else
        ids="$ids $id"
      fi
    done
    [ -z "$stale" ] || say "NOTE ignoring background task(s) from an earlier conversation:$stale"
    [ -z "$ids" ] || printf 'background task running:%s' "$ids"
  }
  # A busy skip ends the job (the EXIT trap releases the lock): when the woken
  # turn ends on the PARKED line again, its Stop hook starts a fresh job (stop,
  # case 1). A background task's completion notice is such a wake-up.
  skip_busy() { say "SKIP session busy again: $1"; exit 0; }
  busy_or_bg() {
    why="$(busy_reason)"
    [ "$why" = idle ] || skip_busy "$why"
    why="$(bg_reason)"
    [ -z "$why" ] || skip_busy "$why"
  }
  # Settle: this job starts inside the Stop hook, before the turn has ended and
  # the transcript has its last writes. Take the baseline only after it.
  sleep "${AUTOPARK_AUTOCLEAR_SETTLE:-2}"
  before="$(sig)"
  [ "$secs" -le 0 ] || sleep "$secs"
  # Guard 1: still parked, by this session.
  [ "$(jq -r '.session_id // empty' "$parked_file" 2>/dev/null)" = "$sid" ] || { say "SKIP not parked any more"; exit 0; }
  # Guard 1b: not busy again, and no background task still running.
  busy_or_bg
  # Guard 2 (AUTOPARK_AUTOCLEAR_SKIP_INVIEW=1 only): nobody is looking at the pane.
  if [ "${AUTOPARK_AUTOCLEAR_SKIP_INVIEW:-0}" = 1 ]; then
    [ "$("$t" display -p -t "$pane" '#{pane_active}#{window_active}#{session_attached}' 2>/dev/null)" != 111 ] || { say "SKIP pane is in view"; exit 0; }
  fi
  # Guard 3: the session did nothing since parking.
  [ "$(sig)" = "$before" ] || { say "SKIP transcript changed"; exit 0; }
  # Guard 4: empty input box and no dialog. Claude Code draws the input as a
  # line starting with U+276F between two rules; a dialog replaces it.
  # Trailing blank lines are dropped first: right after /clear the fresh input
  # box sits near the top of a tall pane, below it only blank rows.
  idle_input() {
    screen="$("$t" capture-pane -p -t "$pane" 2>/dev/null |
      awk '{ l[NR] = $0 } /[^[:space:]]/ { n = NR } END { for (i = 1; i <= n; i++) print l[i] }' |
      tail -n 25)" || return 1
    case "$screen" in *"Do you want"* | *"❯ 1."*) return 1 ;; esac
    printf '%s\n' "$screen" | sed 's/\xc2\xa0/ /g' | grep -qx '❯ *'
  }
  # The turn that parked may still be finishing: retry for up to 20 s.
  i=0
  until idle_input; do
    i=$((i + 1))
    [ "$i" -lt 20 ] || { say "SKIP input not empty or a prompt is showing"; exit 0; }
    sleep 1
  done
  # Resume (/next-task after /clear) only when this session wrote
  # .session-state/CONTINUE.md after its first park ask: the start hook
  # injects it and /next-task follows it. (Shim S-EV: the old carriers -
  # resume-next, the active plan, closesess-ran - still count, logged.)
  # Decided before /clear, while the session's state is still the one that
  # parked (SessionStart(clear) removes the ask flags).
  # No close-out, no /clear (the Stop hook already re-asked once before it
  # parked): the session stays parked with its context for the owner.
  ask_ref="${log%/*}/$sid.first"
  [ -f "$ask_ref" ] || ask_ref="${log%/*}/$sid"
  closeout_evidence "$root" "$ask_ref" "$sid" ||
    { say "SKIP no close-out: CONTINUE.md not written by this session since the park ask (nor resume-next, plan edit or closesess-ran); nothing typed"; exit 0; }
  resume=no
  if [ "${AUTOPARK_AUTOCLEAR_RESUME:-0}" = 1 ] && continue_since "$root" "$sid" "$ask_ref"; then
    resume=yes
  elif [ "${AUTOPARK_AUTOCLEAR_RESUME:-0}" = 1 ]; then
    ap="$(head -n 1 -- "$root/.session-state/active-plan" 2>/dev/null)"
    case "$ap" in '' | /*) ;; *) ap="$root/$ap" ;; esac
    rn="$root/.session-state/resume-next"
    if [ -f "$ask_ref" ] && [ -s "$rn" ] && [ "$rn" -nt "$ask_ref" ]; then resume=yes
    elif [ -z "$ap" ]; then resume_skip="no resume-next and no active-plan pointer"
    elif [ ! -f "$ap" ]; then resume_skip="no resume-next and active plan $ap missing"
    elif [ "$(cat "$root/.session-state/closesess-ran" 2>/dev/null)" = "$sid" ]; then resume=yes
    elif [ -f "$ask_ref" ] && [ "$ap" -nt "$ask_ref" ]; then resume=yes
    else resume_skip="no resume target by this session (no resume-next or plan edit after the park ask, no closesess-ran stamp)"; fi
  fi
  # Re-check right before typing: the retry loop above can take seconds.
  [ "$(jq -r '.session_id // empty' "$parked_file" 2>/dev/null)" = "$sid" ] || { say "SKIP not parked any more"; exit 0; }
  busy_or_bg
  "$t" send-keys -t "$pane" -l '/clear' && "$t" send-keys -t "$pane" Enter || { say "FAIL send /clear"; exit 0; }
  # Wait for SessionStart(clear) to remove the parked file.
  i=0
  while [ -f "$parked_file" ] && [ "$i" -lt 60 ]; do sleep 1; i=$((i + 1)); done
  [ ! -f "$parked_file" ] || { say "STOP /clear sent but parked file remained"; exit 0; }
  # The cleared session has a new id; SessionStart(clear) removes only ITS
  # flags, so the parked id's ask flags would stay behind forever.
  rm -f -- "${log%/*}/$sid" "${log%/*}/$sid.first" "${log%/*}/$sid.chk" "${log%/*}/$sid.noclose" "${log%/*}/$sid.reask"
  if [ "${AUTOPARK_AUTOCLEAR_RESUME:-0}" != 1 ]; then say "OK sent /clear"; exit 0; fi
  [ "$resume" = yes ] || { say "OK sent /clear; SKIP no plan to resume: $resume_skip"; exit 0; }
  # The SessionStart hooks of the cleared session (resume context, startup
  # checks) can take several seconds, and the input box is drawn before they
  # finish. Type only once the box has been empty, with no dialog, on two checks
  # in a row a second apart, after a settle; give up after 60 s.
  # The input box is drawn even while a turn runs, so the screen alone does not
  # prove idle: a <task-notification> from work started before the /clear can
  # wake the cleared session, and /next-task typed then is queued behind that
  # turn (and later lands after its PARKED reply). resume-pending (written by
  # SessionStart(clear), removed by the next prompt) names the new transcript.
  cleared_busy() {
    rp="$root/.session-state/resume-pending"
    [ -f "$rp" ] || { printf 'resume-pending gone: the cleared session got a prompt'; return; }
    ntp="$(jq -r '.transcript // empty' "$rp" 2>/dev/null)"
    [ -r "$ntp" ] || return 0
    n="$(jq -nR '[inputs | fromjson? | objects | select((.type == "assistant" and (.isSidechain | not)) or (.type == "queue-operation" and .operation == "enqueue"))] | length' <"$ntp" 2>/dev/null)"
    [ "${n:-0}" = 0 ] || printf 'the cleared session started a turn on its own'
  }
  sleep "${AUTOPARK_RESUME_SETTLE:-3}"
  i=0 ok=0
  while [ "$ok" -lt 2 ]; do
    why="$(cleared_busy)"
    [ -z "$why" ] || { say "STOP after /clear: $why; /next-task not typed"; exit 0; }
    if idle_input; then ok=$((ok + 1)); else ok=0; fi
    [ "$ok" -ge 2 ] && break
    i=$((i + 1))
    [ "$i" -lt 60 ] || {
      # Keep the screen it gave up on, so the stall can be diagnosed.
      shot="${log%/*}/$sid.stop-screen"
      "$t" capture-pane -p -t "$pane" >"$shot" 2>/dev/null || shot=none
      say "STOP after /clear: input not idle (screen: $shot)"
      exit 0
    }
    sleep 1
  done
  "$t" send-keys -t "$pane" -l '/next-task' && "$t" send-keys -t "$pane" Enter || { say "FAIL send /next-task"; exit 0; }
  say "OK sent /clear + /next-task"
  exit 0
fi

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
parked_file="$state_dir/parked"
flag_dir="${XDG_RUNTIME_DIR:-/tmp}/claude-autopark"
flag="$flag_dir/$sid"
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
# threshold is asked to park too, because the next prompt would cross it at once
# and leave room for nothing but /closesess. Mid-turn checks keep the full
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

# Phase 2 (opt-in): schedule this pane's own guarded /clear (+ /next-task).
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

start_autoclear() {
  if [ "${AUTOPARK_AUTOCLEAR:-0}" = 1 ] && [ -n "${TMUX_PANE:-}" ]; then
    AUTOPARK_CLAUDE_PID="${AUTOPARK_CLAUDE_PID:-$(claude_pid)}" setsid -f "$0" autoclear "$TMUX_PANE" "$sid" "$root" "$(field transcript_path)" \
      "${AUTOPARK_AUTOCLEAR_SECS:-0}" </dev/null >/dev/null 2>&1 || true
  fi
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
#   asks/<sid>.json    every close-out ask: {first_tokens, last_tokens, last_at, count, via}
#                      (the old flag files below are still written for the old job)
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
# turn_get KEY -> the number in turns/<sid>.json (0 when none).
turn_get() { jq -r --arg k "$1" '(.[$k] // 0) | if type == "number" then . else 0 end' "$turns_file" 2>/dev/null || printf 0; }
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
    --argjson c "$rp_pid" --arg src "$(field source)" --argjson n "$(now_s)" || true
}

# record_ask TOKENS [VIA]: the flag holds the size at the LAST ask (drives re-asks);
# flag.first keeps the FIRST ask's size for the parked JSON. asks/<sid>.json
# holds the same as one record for the watcher.
record_ask() {
  mkdir -p "$flag_dir" || return 1
  [ -f "$flag" ] || printf '%s\n' "$1" >"$flag.first"
  printf '%s\n' "$1" >"$flag"
  rm -f -- "$flag.reask"
  fact_put "$asks_file" \
    '.first_tokens = (.first_tokens // $t) | .last_tokens = $t | .last_at = $n | .count = ((.count // 0) + 1) | .via = $v' \
    --argjson t "$1" --argjson n "$(now_s)" --arg v "${2:-stop}" || true
}

# unpark WHY: the session did not stay at its park (a queued prompt, a
# <task-notification> or the owner started a turn that ended without the
# PARKED line). Left parked, it would never be asked again however large it
# grew, and its auto-clear job had already skipped it as busy. So: not parked
# any more, the next check asks at once (flag.reask), and only a CONTINUE.md
# written after now counts as its close-out (flag.first is re-stamped).
unpark() {
  rm -f -- "$parked_file" "$flag.noclose"
  mkdir -p "$flag_dir" 2>/dev/null && : >"$flag.reask"
  [ ! -f "$flag.first" ] || touch -- "$flag.first"
  # The watcher's "last ask": a close-out before now no longer counts.
  [ ! -f "$asks_file" ] || fact_put "$asks_file" '.last_at = $n' --argjson n "$(now_s)" || true
  printf '%s %s %s UNPARK %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$sid" "${TMUX_PANE:-?}" "$1" \
    >>"$flag_dir/autoclear.log" 2>/dev/null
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

is_parked() {
  [ -f "$parked_file" ] && [ "$(jq -r '.session_id // empty' "$parked_file" 2>/dev/null)" = "$sid" ]
}

# ask_needed TOKENS [LIMIT]: 0 = ask now. First crossing of LIMIT (default the
# threshold), or a REPEAT once the context is `step` tokens above the size at
# the last ask (an ignored ask is not final). No repeat once this session wrote
# CONTINUE.md after the last ask, nor while its close-out is under way:
# `claude-closeout snapshot` (step 1 of /closesess) marks the start in
# .session-state/closeout-started/<sid>; a mark at or after the last ask holds
# the repeat for AUTOPARK_CLOSEOUT_GRACE seconds (default 1800), so a
# close-out abandoned half-way is asked again later.
ask_needed() {
  [ "$1" -ge "${2:-$threshold}" ] || return 1
  [ -f "$flag" ] || return 0
  [ ! -f "$flag.reask" ] || return 0
  prev="$(cat "$flag" 2>/dev/null)"
  case "$prev" in '' | *[!0-9]*) prev=0 ;; esac
  [ "$1" -ge $((prev + step)) ] || return 1
  continue_since "$root" "$sid" "$flag" && return 1
  if command -v continue_closeout_started >/dev/null 2>&1 && an_m="$(continue_closeout_started "$root" "$sid")"; then
    an_f="$(stat -c %Y -- "$flag" 2>/dev/null || printf 0)"
    [ "$an_m" -ge "$an_f" ] && [ "$(continue_now)" -lt $((an_m + ${AUTOPARK_CLOSEOUT_GRACE:-1800})) ] && return 1
  fi
  return 0
}

# The close-out steps, shared by every ask (plan 074 section 2.7). After
# /clear the start hook injects .session-state/CONTINUE.md and /next-task
# follows it, so the session must write that file before it parks.
closeout_steps='finish or checkpoint the current step (do not abandon a running pipeline watch without recording it in Open threads). Then run /closesess (the cheap mode is fine if context is tight); its step 5 writes .session-state/CONTINUE.md. If context is too tight for /closesess, at least write CONTINUE.md with `claude-closeout continue write`. Background agents or background commands may keep running: the auto /clear waits for them; when their notification wakes you, record the result in CONTINUE.md and end that reply with the PARKED line again. The auto /clear (and /next-task after it) happens only when this session wrote CONTINUE.md after this ask; otherwise you keep this context and are asked again'

# ask_text TOKENS: the instruction, firmer on a repeat. Call BEFORE the flag is rewritten.
ask_text() {
  if [ -f "$flag" ]; then
    printf 'REMINDER: context is now %s tokens (park threshold %s) and you were already asked to park at %s. Stop starting new work. Now %s. End your reply with one line: %s' \
      "$1" "$threshold" "$(cat "$flag" 2>/dev/null)" "$closeout_steps" "$park_line"
  elif [ "$1" -lt "$threshold" ]; then
    printf 'Context is %s tokens, within %s of the park threshold %s: the next prompt would cross it and leave room for nothing but the close-out. Close out now instead: %s. End your reply with one line: %s' \
      "$1" "$margin" "$threshold" "$closeout_steps" "$park_line"
  else
    printf 'Context is %s tokens (park threshold %s). At the next safe point, %s. End your reply with one line: %s' \
      "$1" "$threshold" "$closeout_steps" "$park_line"
  fi
}

# Auto-continue (AUTOPARK_AUTOCONTINUE=1; the owner's standing instruction):
# a main-thread turn that ends UNDER the margin, with no owner gate pending, is
# told to keep working instead of stopping. The session then waits for the
# owner only when it needs guidance (AskUserQuestion) or ends on a gate
# sentinel. Brakes (each lets the turn end):
#   - a gate sentinel in the last reply (or the PARKED line);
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
  [ ! -f "$flag" ] || return 0
  for ac_s in $continue_sentinels; do
    case "$2" in *"$ac_s"*) return 0 ;; esac
  done
  case "$2" in *"$park_line"*) return 0 ;; esac
  if command -v continue_closeout_done >/dev/null 2>&1 && continue_closeout_done "$root" "$sid" >/dev/null; then return 0; fi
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
    # A parked session being cleared (or relaunched) still waits for the owner's
    # /next-task. Keep that visible: resume-pending (the parked JSON + cleared_at)
    # drives the status line segment, and the blue marker is re-set after the
    # tmuxStatus SessionStart `clear` (hooks of one event run in parallel, so
    # wait it out in a detached job). The next UserPromptSubmit removes both.
    # A park older than 24 h (left by a crash or a host restart) is not
    # resurrected as "waiting for /next-task": it is only removed.
    # Every source records who is in this pane now; resume and compact keep
    # the session's park state (same conversation), so they stop there.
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
    case "$(field source)" in resume | compact) exit 0 ;; esac
    pk_m="$(stat -c %Y -- "$parked_file" 2>/dev/null)" || pk_m=0
    if [ -f "$parked_file" ] && [ $(($(date +%s) - pk_m)) -lt 86400 ]; then
      # transcript: the cleared session's own, so the auto-clear job can see a
      # turn it started on its own before typing /next-task.
      jq --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" --arg tp "$(field transcript_path)" \
        '. + {cleared_at: $at, transcript: $tp}' "$parked_file" \
        >"$state_dir/.resume-pending.$$" 2>/dev/null &&
        mv -f -- "$state_dir/.resume-pending.$$" "$state_dir/resume-pending"
      rm -f -- "$state_dir/.resume-pending.$$"
      if [ -n "${AUTOPARK_TMUX_STATE:-}" ] && [ -f "$state_dir/resume-pending" ]; then
        setsid -f sh -c 'sleep 2; [ -f "$1" ] && "$2" parked' _ "$state_dir/resume-pending" "$AUTOPARK_TMUX_STATE" \
          </dev/null >/dev/null 2>&1 || true
      fi
    fi
    rm -f -- "$parked_file" "$flag" "$flag.first" "$flag.chk" "$flag.noclose" "$flag.reask" "$asks_file"
    ;;

  # UserPromptSubmit: the owner typed into the session (normally /next-task), so
  # it no longer waits. tmuxStatus maps the same event to `running`. A new turn
  # starts, and the owner's own prompt resets the auto-continue counter.
  prompt)
    rm -f -- "$state_dir/resume-pending"
    fact_put "$turns_file" '.sid = $s | .started_at = $n | .continues = 0 | del(.cont_size, .cont_at)' \
      --arg s "$sid" --argjson n "$(now_s)" || true
    ;;

  # PostToolUse / PreToolUse(AskUserQuestion): the same check while a turn is
  # still running (Stop only fires when a turn ENDS, so a long autonomous turn or
  # a turn parked on a dialog crossed the threshold unnoticed). Injects the ask as
  # additionalContext. `tool` is throttled to one transcript read per 10 s;
  # `tool-now` (the pre-dialog hook) always checks. A session ALREADY sitting in a
  # dialog runs no hook: that case needs an outside watcher.
  tool | tool-now)
    is_parked && exit 0
    if [ "$mode" = tool ]; then
      now="$(date +%s)"
      last_chk="$(stat -c %Y -- "$flag.chk" 2>/dev/null || echo 0)"
      [ $((now - last_chk)) -ge 10 ] || exit 0
      mkdir -p "$flag_dir" && : >"$flag.chk" || exit 0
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
    last="$(field last_assistant_message)"
    # 1. Already parked: keep the marker showing until /clear. A turn that woke
    #    up after the park (the auto-clear job then skipped it as busy) and ends
    #    on the PARKED line again gets a new job; the lock stops a duplicate.
    #    One that ends WITHOUT it is unparked and asked again below (step 3).
    if is_parked; then
      case "$last" in *"$park_line"*) turn_end; marker parked; start_autoclear; exit 0 ;; esac
      unpark "a turn ended after the park without the PARKED line"
    fi

    # 2. Asked earlier: park once the reply carries the PARKED line.
    if [ -f "$flag" ]; then
      case "$last" in
        *"$park_line"*)
          # PARKED without a close-out: block once with what is missing, so the
          # session saves its state now. A second PARKED without it parks anyway
          # (bounded), but the auto-clear job then types nothing.
          ask_ref="$flag.first"
          [ -f "$ask_ref" ] || ask_ref="$flag"
          if ! closeout_evidence "$root" "$ask_ref" "$sid" && [ ! -f "$flag.noclose" ]; then
            : >"$flag.noclose" 2>/dev/null || exit 0
            jq -cn --arg r "You ended with the PARKED line, but this session has not written .session-state/CONTINUE.md since the park ask, so /clear would lose this work. Now $closeout_steps. End your reply with one line: $park_line" \
              '{decision: "block", reason: $r}'
            exit 0
          fi
          tokens="$(cat "$flag" 2>/dev/null)"
          case "$tokens" in '' | *[!0-9]*) tokens=0 ;; esac
          first="$(cat "$flag.first" 2>/dev/null)"
          case "$first" in '' | *[!0-9]*) first="$tokens" ;; esac
          mkdir -p "$state_dir" || exit 0
          tmp="$(mktemp "$state_dir/.parked.XXXXXX")" || exit 0
          jq -n --arg w "$root" --arg s "$sid" --argjson c "$tokens" --argjson f "$first" --argjson t "$threshold" \
            --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            '{worktree: $w, session_id: $s, context_tokens: $c, first_ask_tokens: $f, threshold: $t, parked_at: $at}' >"$tmp" &&
            mv -f -- "$tmp" "$parked_file"
          turn_end
          marker parked
          start_autoclear
          exit 0
          ;;
      esac
    fi

    # 3. Over the threshold, or within the margin of it (a turn ending here leaves
    #    the next one no room), and asked never (or ignored, +step since): block with the ask.
    #    A block here is not a turn end (the turn goes on).
    tokens="$(context_tokens)"
    case "$tokens" in '' | *[!0-9]*) turn_end; exit 0 ;; esac
    if ask_needed "$tokens" "$stop_limit"; then
      reason="$(ask_text "$tokens")"
      record_ask "$tokens" stop || exit 0
      jq -cn --arg r "$reason" '{decision: "block", reason: $r}'
      exit 0
    fi

    # 4. Under the margin: keep working unless an owner gate is pending
    #    (auto_continue blocks and exits), else the turn ends.
    auto_continue "$tokens" "$last"
    turn_end
    ;;
esac
exit 0
