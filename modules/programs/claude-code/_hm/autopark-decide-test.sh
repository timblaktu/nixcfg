# Table test for autopark-decide.jq (flake check `autopark-decide`).
#   bash autopark-decide-test.sh <autopark-decide.jq>
# Each row: a name, the expected state / step / stuck, and a jq update applied
# to BASE (a session whose close-out is complete and idle: READY-TO-CLEAR).
# Covers every state, each HARD GATE clause false alone (-> never "clear"),
# SAFE-TO-TYPE, the ask/resume limits, and the four stall classes seen live:
# tall pane, parked-then-woke, busy-after-clear, background task.
set -u
decide="$1"
fails=0 n=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }

BASE='{
  "now": 100000, "alive": true, "sid": "s1",
  "tokens": 160000, "threshold": 150000, "margin": 25000,
  "transcript_size": 5000, "running": false, "has_turn": true,
  "turn": {"started_at": 90000, "ended_at": 99000, "prev_ended_at": 80000, "size": 5000, "continues": 0},
  "ask": {"first_tokens": 150000, "last_tokens": 150000, "last_at": 95000, "count": 1, "via": "stop", "socket": 0},
  "closeout": {"started": 96000, "continue_at": 97000, "done": 98000},
  "bg_tasks": 0, "dialog": false, "input_empty": true,
  "watch": {"state": "WAITING", "since": 99500, "sid": "s1", "input_empty_since": 99000, "transcript_size": 5000, "attempts": 0},
  "prev": null
}'
# A previous sid whose close-out passed HARD GATE 1-3 (for owner-typed /clear).
PREV='{"sid": "s0", "ask": {"last_at": 95000}, "closeout": {"started": 96000, "continue_at": 97000, "done": 98000},
       "turn": {"ended_at": 99000}, "running": false}'
# After a /clear: new sid s1 with nothing in it yet; the pane showed s0 before.
CLEARED='.sid = "s1" | .tokens = 20000 | .has_turn = false | .ask = null | .turn = null
  | .closeout = {"started": null, "continue_at": null, "done": null}
  | .watch = {"state": "WAITING", "since": 99900, "sid": "s0", "cleared_from": "s0", "last_step": "clear", "step_at": 99950}'

# row NAME STATE STEP STUCK JQ-UPDATE
row() {
  n=$((n + 1))
  got="$(printf '%s' "$BASE" | jq -c --argjson prev "$PREV" "$5" | jq -c -f "$decide" 2>&1)"
  want="$2|$3|$4"
  have="$(printf '%s' "$got" | jq -r '"\(.state)|\(.step)|\(.stuck)"' 2>/dev/null)"
  if [ "$have" = "$want" ]; then pass "$1 -> $want"; else fail "$1: want $want, got $got"; fi
}

# --- every state
row 'complete, idle, safe'                    READY-TO-CLEAR clear      false '.'
row 'claude process dead'                     GONE           drop       false '.alive = false'
row 'under the limits, never asked'           OK             none       false '.tokens = 50000 | .ask = null | .closeout = {}'
row 'voluntary close-out, never asked'        OK             none       false '.tokens = 50000 | .ask = null'
row 'over threshold, not asked, idle'         NEEDS-CLOSEOUT ask        false '.ask = null | .closeout = {}'
row 'over threshold, not asked, running'      NEEDS-CLOSEOUT wait       false '.ask = null | .closeout = {} | .running = true'
row 'within margin at a turn end'             NEEDS-CLOSEOUT ask        false '.tokens = 130000 | .ask = null | .closeout = {}'
row 'within margin, turn running'             OK             none       false '.tokens = 130000 | .ask = null | .closeout = {} | .running = true'
row 'asked 60 s ago, no close-out yet'        NEEDS-CLOSEOUT wait       false '.ask.last_at = 99940 | .closeout = {}'
row 'asked 11 min ago, no close-out'          NEEDS-CLOSEOUT ask        false '.ask.last_at = 99300 | .closeout = {}'
row 'socket asks spent'                       NEEDS-CLOSEOUT none       true  '.ask.last_at = 99300 | .ask.socket = 3 | .closeout = {}'
row 'close-out running'                       CLOSING        wait       false '.closeout.done = null | .closeout.continue_at = null'
row 'close-out running 31 min'                CLOSING        wait       true  '.closeout.done = null | .watch.state = "CLOSING" | .watch.since = 98000'
row 'old /closesess without end mark'         CLOSING        wait       true  '.closeout.done = null | .watch.state = "CLOSING" | .watch.since = 90000'
row 'second close-out started after an end'   CLOSING        wait       false '.closeout.started = 98500 | .closeout.continue_at = 98600'
row 'CLEARED by the watcher'                  CLEARED        resume-ask false "$CLEARED"
row 'CLEARED, resume asked 60 s ago'          CLEARED        wait       false "$CLEARED"' | .watch.resume_sid = "s1" | .watch.attempts = 1 | .watch.step_at = 99940'
row 'CLEARED, no turn 3 min after ask'        CLEARED        resume-ask false "$CLEARED"' | .watch.resume_sid = "s1" | .watch.attempts = 1 | .watch.step_at = 99800'
row 'CLEARED, asked twice, nothing'           CLEARED        none       true  "$CLEARED"' | .watch.resume_sid = "s1" | .watch.attempts = 2 | .watch.step_at = 99800'
row 'CLEARED, resumed (turn started)'         OK             none       false "$CLEARED"' | .watch.resume_sid = "s1" | .watch.attempts = 1 | .has_turn = true'
row 'owner /clear after a gated close-out'    CLEARED        resume-ask false "$CLEARED"' | .watch.cleared_from = null | .prev = $prev'
row 'owner /clear, old sid never closed out'  OK             none       false "$CLEARED"' | .watch.cleared_from = null | .prev = ($prev | .closeout.done = null)'
row 'owner /clear, old CONTINUE.md missing'   OK             none       false "$CLEARED"' | .watch.cleared_from = null | .prev = ($prev | .closeout.continue_at = null)'
row 'owner /clear, old turn not ended'        OK             none       false "$CLEARED"' | .watch.cleared_from = null | .prev = ($prev | .turn.ended_at = 97500)'
row 'owner /clear, no ask (voluntary)'        CLEARED        resume-ask false "$CLEARED"' | .watch.cleared_from = null | .prev = ($prev | .ask = null)'
row 'owner /clear: clause 4 not checked'      CLEARED        resume-ask false "$CLEARED"' | .watch.cleared_from = null | .prev = ($prev | .bg_tasks = 2 | .dialog = true)'
# --- model/effort switch after the watcher's own /clear
SW='.switch = {"model": "claude-opus-5-6", "effort": null}'
row 'switch wanted after watcher /clear'      CLEARED        switch     false "$CLEARED | $SW"
row 'switch: effort only'                     CLEARED        switch     false "$CLEARED"' | .switch = {"model": null, "effort": "medium"}'
row 'switch: nothing differs'                 CLEARED        resume-ask false "$CLEARED"' | .switch = {"model": null, "effort": null}'
row 'switch: no switch facts'                 CLEARED        resume-ask false "$CLEARED"' | .switch = null'
row 'switch: already typed for this sid'      CLEARED        resume-ask false "$CLEARED | $SW"' | .watch.switched_sid = "s1"'
row 'switch: later pass, auto_cleared kept'   CLEARED        switch     false "$CLEARED | $SW"' | .watch.sid = "s1" | .watch.resume_sid = "s1" | .watch.auto_cleared = true'
row 'switch: later pass, owner clear'         CLEARED        resume-ask false "$CLEARED | $SW"' | .watch.sid = "s1" | .watch.resume_sid = "s1" | .watch.auto_cleared = false'
row 'switch: never after an owner /clear'     CLEARED        resume-ask false "$CLEARED | $SW"' | .watch.cleared_from = null | .prev = $prev'
row 'switch: input box not empty -> skip'     CLEARED        resume-ask false "$CLEARED | $SW"' | .input_empty = false'
row 'switch: dialog showing -> skip'          CLEARED        resume-ask false "$CLEARED | $SW"' | .dialog = true'
row 'switch: not before a retry ask'          CLEARED        resume-ask false "$CLEARED | $SW"' | .watch.resume_sid = "s1" | .watch.auto_cleared = true | .watch.attempts = 1 | .watch.step_at = 99800'
row 'VOIDED: prompt after the end mark'       VOIDED         ask        false '.turn.started_at = 98500'
row 'VOIDED: a 2nd turn ended after it'       VOIDED         ask        false '.turn.prev_ended_at = 98800'
row 'VOIDED, turn running'                    VOIDED         wait       false '.turn.started_at = 98500 | .running = true'
row 'VOIDED, socket asks spent'               VOIDED         none       true  '.turn.started_at = 98500 | .ask.socket = 3'
row 'VOIDED, then re-asked (no start yet)'    NEEDS-CLOSEOUT wait       false '.turn.started_at = 98500 | .ask.last_at = 99900'
# Re-ask answered with only `claude-closeout done` (live: %17, %21, %62).
RECONF='.ask.count = 2 | .ask.last_at = 99800 | .closeout.done = 99850 | .turn.started_at = 99800 | .turn.ended_at = 99860 | .turn.prev_ended_at = 99000'
row 're-ask, re-confirmed with done only'     READY-TO-CLEAR clear      false "$RECONF"
row 'first ask, done only (old close-out)'    NEEDS-CLOSEOUT wait       false "$RECONF"' | .ask.count = 1'
row 'first ask, done only, 11 min later'      NEEDS-CLOSEOUT ask        false "$RECONF"' | .ask.count = 1 | .now = 100500'
row 're-ask, stale CONTINUE.md -> no clear'   NEEDS-CLOSEOUT wait       false "$RECONF"' | .closeout.continue_at = 95500'
row 're-ask, stale CONTINUE.md, 11 min later' NEEDS-CLOSEOUT ask        false "$RECONF"' | .closeout.continue_at = 95500 | .now = 100500'
row 're-confirmed, then voided again'         VOIDED         ask        false "$RECONF"' | .turn.started_at = 99900 | .now = 100500'
# First ask landed while a voluntary close-out ran (live 2026-12-30, wupdedup).
INFL='.closeout.started = 94700 | .closeout.continue_at = 94900'
row 'in flight at the ask, then completed'    READY-TO-CLEAR clear      false "$INFL"
row 'in flight, CONTINUE.md after the ask'    READY-TO-CLEAR clear      false '.closeout.started = 94700'
row 'in flight at the ask, no end mark yet'   CLOSING        wait       false "$INFL"' | .closeout.done = null'
row 'in flight, end mark before the ask'      NEEDS-CLOSEOUT ask        false "$INFL"' | .closeout.done = 94950'
row 'start 11 min before the ask, no end'     NEEDS-CLOSEOUT ask        false '.closeout.started = 94300 | .closeout.continue_at = null | .closeout.done = null'
hint_of() { printf '%s' "$BASE" | jq -c "$1" | jq -r -f "$decide" | jq -r '.hint // "-"'; }
n=$((n + 1)); case "$(hint_of "$RECONF"' | .closeout.continue_at = 95500 | .now = 100500')" in
  *'CONTINUE.md (written '*') is older than'*'claude-closeout continue write'*) pass 'hint: stale CONTINUE.md names the file and the remedy' ;;
  *) fail "hint: stale CONTINUE.md ($(hint_of "$RECONF"' | .closeout.continue_at = 95500 | .now = 100500'))" ;; esac
n=$((n + 1)); case "$(hint_of '.turn.started_at = 98500')" in
  *'`claude-closeout done` is enough'*) pass 'hint: voided says done is enough when nothing changed' ;;
  *) fail "hint: voided ($(hint_of '.turn.started_at = 98500'))" ;; esac
n=$((n + 1)); if [ "$(hint_of '.ask = null | .closeout = {}')" = - ]; then pass 'hint: none on a first ask'; else fail 'hint: first ask has a hint'; fi

# --- HARD GATE: each clause false alone -> no /clear
row 'gate 1 false: no end mark'               CLOSING        wait       false '.closeout.done = null'
row 'gate 2 false: close-out before the ask'  NEEDS-CLOSEOUT ask        false '.closeout.started = 94000 | .closeout.done = 94800 | .closeout.continue_at = 94500'
row 'gate 2 false: start > 10 min before ask' NEEDS-CLOSEOUT ask        false '.closeout.started = 94000'
row 'gate 2 false: no CONTINUE.md stamp'      NEEDS-CLOSEOUT ask        false '.closeout.continue_at = null'
row 'gate 2 false: CONTINUE.md before start'  NEEDS-CLOSEOUT ask        false '.closeout.continue_at = 95500'
row 'gate 2 false: CONTINUE.md after end'     NEEDS-CLOSEOUT ask        false '.closeout.continue_at = 98500'
row 'gate 3 false: turn not ended after end'  WAITING        wait       false '.turn.ended_at = 97900'
row 'gate 3 false: a turn is running'         WAITING        wait       false '.running = true'
row 'gate 4 false: background task'           WAITING        wait       false '.bg_tasks = 1'
row 'gate 4 false: dialog open'               WAITING        wait       false '.dialog = true'
row 'gate held but never asked'               OK             none       false '.ask = null | .tokens = 100000'

# --- SAFE-TO-TYPE and the /clear guard
row 'input box not empty'                     WAITING        wait       false '.input_empty = false'
row 'input empty only 10 s'                   WAITING        wait       false '.watch.input_empty_since = 99990'
row 'input empty, no earlier capture'         WAITING        wait       false '.watch.input_empty_since = null'
row 'transcript grew since last pass'         WAITING        wait       false '.transcript_size = 5200'
row 'waiting 31 min -> STUCK, still waiting'  WAITING        wait       true  '.bg_tasks = 1 | .watch.since = 98000'
row '/clear sent 30 s ago, same sid'          READY-TO-CLEAR wait       false '.watch.cleared_from = "s1" | .watch.step_at = 99970'
row '/clear sent 90 s ago, same sid: retry'   READY-TO-CLEAR clear      false '.watch.cleared_from = "s1" | .watch.step_at = 99910'
row '/clear retry, old record (no clear_sid)' READY-TO-CLEAR clear      false '.watch.cleared_from = "s1" | .watch.step_at = 90000'
row '/clear sent twice, same sid: dead end'   READY-TO-CLEAR none       true  '.watch.cleared_from = "s1" | .watch.clear_sid = "s1" | .watch.clear_tries = 2 | .watch.step_at = 99910'
row '/clear typing failed once: retry'        READY-TO-CLEAR clear      false '.watch.clear_sid = "s1" | .watch.clear_tries = 1 | .watch.step_at = 99980'
row '/clear typing failed twice: dead end'    READY-TO-CLEAR none       true  '.watch.clear_sid = "s1" | .watch.clear_tries = 2 | .watch.step_at = 99980'
row '/clear retry waits for an empty box'     WAITING        wait       false '.watch.cleared_from = "s1" | .watch.step_at = 99910 | .input_empty = false'
row '/clear tries of an older sid ignored'    READY-TO-CLEAR clear      false '.watch.clear_sid = "s0" | .watch.clear_tries = 2'

# --- the four stall classes seen live
row 'stall: tall pane after /clear (screen misread)' CLEARED resume-ask false "$CLEARED"' | .input_empty = false | .watch.input_empty_since = null'
row 'stall: parked-then-woke (turn after end)'       VOIDED  ask        false '.turn.prev_ended_at = 98500 | .turn.ended_at = 99500'
row 'stall: busy-after-clear (woke on its own)'      OK      none       false "$CLEARED"' | .has_turn = true | .running = true'
row 'stall: background task at the park'             WAITING wait       false '.bg_tasks = 1'

# No row of the gate/stall sections may type /clear: enforced by the expected
# steps above; also check that "clear" appears only where SAFE and gated.
clears="$(for u in '.' '.closeout.done = null' '.bg_tasks = 1' '.running = true' '.input_empty = false' '.turn.started_at = 98500'; do
  printf '%s' "$BASE" | jq -c "$u" | jq -r -f "$decide" | jq -r .step; done | grep -c '^clear$')"
if [ "$clears" = 1 ]; then pass 'only the fully gated, safe pass types /clear'; else fail "clear steps: $clears (want 1)"; fi

printf '%s rows\n' "$n"
[ "$fails" = 0 ] || { printf '%s row(s) failed\n' "$fails"; exit 1; }
printf 'all autopark-decide rows passed\n'
