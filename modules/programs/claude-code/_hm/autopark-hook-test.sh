# Fixture test for autopark-hook.sh (run by the flake check `autopark-hook`).
#   bash autopark-hook-test.sh <hook>
# Drives the real hook with fixture transcripts and fact files: the close-out
# ask policy (one ask record shared with the watcher), a stale close-out, the
# watcher's fact files and auto-continue. The hook never types into a pane.
set -eu
hook="$1"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }

export XDG_RUNTIME_DIR="$work/run"
# The driver may itself run inside a Claude Code session: never inspect the real one.
unset CLAUDE_PID TMUX_PANE
mkdir -p "$XDG_RUNTIME_DIR" "$work/bin"
facts="$XDG_RUNTIME_DIR/claude-autopark"
log="$facts/autoclear.log"
# Fake tmux-cmd-state writer: records the marker states it is asked for.
{ printf '#!%s\n' "$BASH"; printf '%s\n' 'printf "%s\n" "$1" >>"$FAKE_MARKS"'; } >"$work/bin/tmux-cmd-state"
chmod +x "$work/bin/tmux-cmd-state"
export FAKE_MARKS="$work/marks" AUTOPARK_TMUX_STATE="$work/bin/tmux-cmd-state"
export AUTOPARK_THRESHOLD=150000 AUTOPARK_STOP_MARGIN=0 AUTOPARK_REASK_STEP=20000 AUTOPARK_AUTOCONTINUE=0
# The CONTINUE.md stamp and the close-out marks are read through continue-lib
# (CONTINUE_LIB, exported by the flake check).

u() { jq -cn --arg t "$1" '{type: "user", isSidechain: false, message: {role: "user", content: $t}}'; }
a() { jq -cn --arg t "$1" --argjson n "${2:-1000}" '{type: "assistant", isSidechain: false, message: {role: "assistant", content: [{type: "text", text: $t}], usage: {input_tokens: 10, cache_read_input_tokens: ($n - 10), cache_creation_input_tokens: 0}}}'; }
ev() { # ev MODE [JSON-EXTRA]
  evx="${2:-}"; [ -n "$evx" ] || evx='{}'
  jq -cn --arg s "$sid" --arg c "$root" --arg t "$tp" --argjson x "$evx" \
    '{session_id: $s, cwd: $c, transcript_path: $t} + $x' | CLAUDE_PROJECT_DIR="$root" "$hook" "$1"; }
stop() { ev stop "$(jq -cn --arg m "$1" '{last_assistant_message: $m}')"; }
jget() { jq -r "$2" "$1" 2>/dev/null; }
blocks() { printf '%s' "$1" | grep -q '"decision":"block"'; }
now() { date +%s; }
# newsess NAME: a fresh worktree root and transcript for session NAME.
newsess() {
  sid="$1" root="$work/$1" tp="$work/$1/transcript.jsonl"
  mkdir -p "$root/.session-state/closeout-started" "$root/.session-state/closeout-done"
  af="$facts/asks/$sid.json" tf="$facts/turns/$sid.json"
}
# stamp EPOCH: a close-out CONTINUE.md by this session.
stamp() {
  printf '<!-- continue v1 written=x epoch=%s sid=%s head=h branch=main transcript=/t/x.jsonl -->\n# CONTINUE - x\n\n## Now\nn\n\n## Next\ngo on\n' "$1" "$sid" >"$root/.session-state/CONTINUE.md"
}
# socket_ask TOKENS EPOCH: the ask record as the watcher writes it for a socket ask.
socket_ask() {
  mkdir -p "$facts/asks"
  jq -cn --argjson t "$1" --argjson n "$2" '{first_tokens: $t, last_tokens: $t, last_at: $n, count: 1, via: "socket", socket: 1}' >"$af"
}
closeout() { # closeout START CONTINUE DONE: the three close-out records of /closesess
  printf '%s\n' "$1" >"$root/.session-state/closeout-started/$sid"
  stamp "$2"
  printf '%s\n' "$3" >"$root/.session-state/closeout-done/$sid"
}

# 1. Stop ask policy: the first crossing asks and records the ask; a repeat
#    needs +step tokens and is firmer.
newsess policy
{ u 'work'; a 'step' 160000; } >"$tp"
out="$(stop step)"
if blocks "$out" && printf '%s' "$out" | grep -qF 'run /closesess' && ! printf '%s' "$out" | grep -qF PARKED &&
  [ "$(jget "$af" '[.first_tokens, .last_tokens, .count, .via] | join(",")')" = "160000,160000,1,stop" ]; then
  pass 'over the threshold -> close-out ask (no PARKED line), recorded in asks/<sid>.json'
else fail "over the threshold -> close-out ask ($out)"; fi
a 'more' 170000 >>"$tp"
out="$(stop more)"
if [ -z "$out" ]; then pass 'asked, +10k only -> no repeat'; else fail "asked, +10k -> no repeat ($out)"; fi
a 'much more' 181000 >>"$tp"
out="$(stop 'much more')"
if blocks "$out" && printf '%s' "$out" | grep -qF 'REMINDER' && [ "$(jget "$af" '[.first_tokens, .last_tokens, .count] | join(",")')" = "160000,181000,2" ]; then
  pass 'asked, +21k -> REMINDER, first_tokens kept'
else fail "asked, +21k -> REMINDER ($out)"; fi
if [ ! -e "$facts/$sid" ] && [ ! -e "$facts/$sid.first" ] && [ ! -e "$root/.session-state/parked" ]; then
  pass 'no per-session flag files, no .session-state/parked'
else fail "no flag files ($(ls "$facts" | tr '\n' ' '))"; fi

# 2. The re-ask loop this record prevents: the watcher asked over the socket;
#    the close-out turn it started writes start mark, CONTINUE.md and end mark
#    and ends past +step tokens. Its own Stop must NOT ask again (an ask after
#    the start mark breaks ask <= start <= CONTINUE.md <= end mark).
newsess loop
t0=$(($(now) - 60))
{ u 'work'; a 'idle' 150000; } >"$tp"
socket_ask 150000 "$t0"
closeout $((t0 + 10)) $((t0 + 20)) $((t0 + 30))
{ u 'autopark: close out'; a 'closed out' 175000; } >>"$tp"
: >"$FAKE_MARKS"
out="$(stop 'closed out')"
if [ -z "$out" ] && [ "$(jget "$af" '.count')" = 1 ] && [ "$(jget "$tf" '.ended_at | type')" = number ]; then
  pass 'watcher-asked close-out turn ends without a second ask (turn end recorded)'
else fail "watcher-asked close-out turn -> no second ask ($out; $(cat "$af"))"; fi
if grep -qx parked "$FAKE_MARKS"; then pass 'closed out after the ask -> tmux parked marker'; else fail 'closed out after the ask -> tmux parked marker'; fi
# The same turn ending again after another Stop hook blocked it: still no ask.
a 'sent the file' 176000 >>"$tp"
out="$(ev stop '{"last_assistant_message":"sent the file","stop_hook_active":true}')"
if [ -z "$out" ] && [ "$(jget "$af" '.count')" = 1 ]; then pass 'close-out turn ending again after a block -> no ask'; else fail "close-out turn ending again -> no ask ($out)"; fi
out="$(ev tool-now '{"hook_event_name":"PreToolUse"}')"
if [ -z "$out" ]; then pass 'in-turn check after the close-out -> no ask'; else fail "in-turn check after the close-out -> no ask ($out)"; fi

# 3. A turn after the end mark (a woken or typed turn) voids the close-out:
#    asked again at once, by the prompt record or by a second turn end.
a 'woken by a notification' 177000 >>"$tp"
out="$(stop 'woken by a notification')"
if blocks "$out" && printf '%s' "$out" | grep -qF 'a new turn ran after the close-out' && [ "$(jget "$af" '.count')" = 2 ]; then
  pass 'second turn end after the end mark -> stale close-out, asked again'
else fail "second turn end after the end mark -> asked again ($out)"; fi
newsess voidp
t0=$(($(now) - 60))
{ u 'work'; a 'closed out' 160000; } >"$tp"
socket_ask 150000 "$t0"
closeout $((t0 + 10)) $((t0 + 20)) $((t0 + 30))
ev prompt
out="$(ev tool-now '{"hook_event_name":"PreToolUse"}')"
if printf '%s' "$out" | grep -qF 'a new turn ran after the close-out' && [ "$(jget "$af" '[.count, .via] | join(",")')" = 2,tool ]; then
  pass 'prompt after the end mark -> in-turn check asks again'
else fail "prompt after the end mark -> in-turn ask ($out)"; fi

# 4. A close-out under way (start mark after the ask) holds the re-ask; once
#    its grace is over it is asked again.
newsess grace
t0=$(($(now) - 60))
{ u 'work'; a 'closing out' 185000; } >"$tp"
socket_ask 160000 "$t0"
printf '%s\n' $((t0 + 10)) >"$root/.session-state/closeout-started/$sid"
out="$(stop 'closing out')"
if [ -z "$out" ]; then pass 'close-out under way -> no re-ask'; else fail "close-out under way -> no re-ask ($out)"; fi
out="$(AUTOPARK_CLOSEOUT_GRACE=0 stop 'closing out')"
if blocks "$out"; then pass 'close-out mark past its grace -> re-asked'; else fail "close-out mark past its grace -> re-asked ($out)"; fi

# 5. `tool` reads the transcript at most once per 10 s (chk_at in turns/<sid>.json).
newsess throttle
{ u 'work'; a 'x' 100000; } >"$tp"
ev tool '{"hook_event_name":"PostToolUse"}' >/dev/null
a 'y' 160000 >>"$tp"
out="$(ev tool '{"hook_event_name":"PostToolUse"}')"
if [ -z "$out" ] && [ "$(jget "$tf" '.chk_at | type')" = number ]; then pass 'tool check throttled within 10 s'; else fail "tool check throttled ($out)"; fi
jq -c '.chk_at = 1' "$tf" >"$tf.x" && mv -f "$tf.x" "$tf"
out="$(ev tool '{"hook_event_name":"PostToolUse"}')"
if printf '%s' "$out" | grep -q additionalContext; then pass 'tool check after 10 s -> asks'; else fail "tool check after 10 s -> asks ($out)"; fi

# 6. Fact files for the watcher: panes/<pane>.json (SessionStart, every
#     source), turns/<sid>.json (prompt + turn end), asks/<sid>.json (each ask).
#     A subagent's hook (agent_id) records and asks nothing.
export TMUX_PANE=%9 CLAUDE_PID=4242
sid=facts root="$work/facts" tp="$work/facts/transcript.jsonl"
mkdir -p "$root/.session-state"
{ u 'hi'; a 'hello' 50000; } >"$tp"
ev start '{"source":"startup"}'
pf="$facts/panes/9.json"
if [ "$(jget "$pf" '[.pane, .sid, .root, .claude_pid, .source, (.at | type)] | join(",")')" = "9,facts,$root,4242,startup,number" ] &&
  [ "$(jget "$pf" .transcript)" = "$tp" ]; then pass 'SessionStart writes panes/9.json'; else fail "SessionStart writes panes/9.json ($(cat "$pf" 2>/dev/null))"; fi
mkdir -p "$facts/asks"; printf '{"last_at":1,"last_tokens":1}\n' >"$facts/asks/facts2.json"
sid=facts2 ev start '{"source":"resume"}'
if [ "$(jget "$pf" '.sid + "," + .source')" = facts2,resume ] && [ -f "$facts/asks/facts2.json" ]; then
  pass 'SessionStart(resume) re-points the pane, keeps the ask record'
else fail "SessionStart(resume) re-points the pane, keeps the ask record ($(cat "$pf"))"; fi
rm -f "$facts/asks/facts2.json"
(unset TMUX_PANE; sid=facts3 ev start '{"source":"startup"}')
if [ "$(jget "$pf" .sid)" = facts2 ] && [ ! -e "$facts/panes/.json" ]; then pass 'no TMUX_PANE -> no pane file'; else fail 'no TMUX_PANE -> no pane file'; fi
# A session started before the watcher was deployed ran no recording
# SessionStart: its first prompt or turn end records the pane instead.
rm -f "$pf"
ev stop '{"last_assistant_message":"hello"}' >/dev/null
if [ "$(jget "$pf" '.sid + "," + .source + "," + (.claude_pid | tostring)')" = facts,hook,4242 ]; then pass 'Stop records a missing pane (pre-deploy session)'; else fail "Stop records a missing pane ($(cat "$pf" 2>/dev/null))"; fi
printf '{"pane":"9","sid":"other"}\n' >"$pf"
ev prompt
if [ "$(jget "$pf" '.sid + "," + .source')" = facts,hook ]; then pass 'prompt re-points a pane file naming another session'; else fail "prompt re-points the pane ($(cat "$pf" 2>/dev/null))"; fi
rm -f "$facts/turns/facts.json"
tf="$facts/turns/$sid.json"
for c in '/model claude-opus-5-6' '/effort medium' '/clear'; do
  ev prompt "$(jq -cn --arg p "$c" '{prompt: $p}')" >/dev/null
done
if [ ! -e "$tf" ]; then pass '/model, /effort, /clear record no turn start'; else fail "/model, /effort, /clear record no turn start ($(cat "$tf"))"; fi
ev prompt '{"prompt":"/modelx is not /model"}' >/dev/null
if [ -e "$tf" ]; then pass 'a prompt merely starting with /model... records a turn'; else fail 'a prompt starting with /modelx records a turn'; fi
rm -f "$tf"
ev prompt
if [ "$(jget "$tf" '(.started_at | type) + "," + (.continues | tostring)')" = number,0 ]; then pass 'prompt records started_at, continues=0'; else fail "prompt records started_at ($(cat "$tf" 2>/dev/null))"; fi
ev stop '{"last_assistant_message":"hello"}' >/dev/null
sz="$(stat -c %s "$tp")"
if [ "$(jget "$tf" '[(.ended_at | type), (.size | tostring), (.prev_ended_at | tostring)] | join(",")')" = "number,$sz,null" ]; then
  pass 'turn end records ended_at + transcript size'
else fail "turn end records ended_at + size ($(cat "$tf"))"; fi
e1="$(jget "$tf" .ended_at)"
a 'more' 51000 >>"$tp"
ev stop '{"last_assistant_message":"more"}' >/dev/null
if [ "$(jget "$tf" .prev_ended_at)" = "$e1" ] && [ "$(jget "$tf" .size)" = "$(stat -c %s "$tp")" ]; then pass 'second turn end keeps prev_ended_at'; else fail "second turn end keeps prev_ended_at ($(cat "$tf"))"; fi
jq -c '.prev_ended_at = 7 | .ended_at = 8' "$tf" >"$tf.x" && mv -f "$tf.x" "$tf"
a 'sent the file' 51500 >>"$tp"
ev stop '{"last_assistant_message":"sent the file","stop_hook_active":true}' >/dev/null
if [ "$(jget "$tf" .prev_ended_at)" = 7 ] && [ "$(jget "$tf" .ended_at)" != 8 ] && [ "$(jget "$tf" .size)" = "$(stat -c %s "$tp")" ]; then
  pass 'end after a block (stop_hook_active) = same turn: prev_ended_at kept'
else fail "end after a block keeps prev_ended_at ($(cat "$tf"))"; fi
af="$facts/asks/$sid.json"
a 'big' 160000 >>"$tp"
s2="$(jget "$tf" .size)"
out="$(ev stop '{"last_assistant_message":"big"}')"
if printf '%s' "$out" | grep -q '"decision":"block"' &&
  [ "$(jget "$af" '[.first_tokens, .last_tokens, .count, .via, (.last_at | type)] | join(",")')" = "160000,160000,1,stop,number" ] &&
  [ "$(jget "$tf" .size)" = "$s2" ]; then
  pass 'close-out ask writes asks/<sid>.json; a blocked stop is no turn end'
else fail "close-out ask writes asks/<sid>.json ($(cat "$af" 2>/dev/null))"; fi
a 'bigger' 185000 >>"$tp"
out="$(ev tool-now '{"hook_event_name":"PreToolUse","tool_name":"AskUserQuestion"}')"
if printf '%s' "$out" | grep -q additionalContext && [ "$(jget "$af" '[.first_tokens, .last_tokens, .count, .via] | join(",")')" = "160000,185000,2,tool" ]; then
  pass 'in-turn ask updates the same record (via tool)'
else fail "in-turn ask updates the same record ($(cat "$af"))"; fi
a 'huge' 210000 >>"$tp"
out="$(ev tool-now '{"hook_event_name":"PreToolUse","agent_id":"sub1"}')"
out2="$(ev stop '{"last_assistant_message":"huge","agent_id":"sub1"}')"
if [ -z "$out$out2" ] && [ "$(jget "$af" .count)" = 2 ]; then pass 'subagent hook (agent_id) -> no ask, no record'; else fail "subagent hook -> no ask ($out$out2)"; fi
ev start '{"source":"clear"}'
if [ ! -f "$af" ]; then pass 'SessionStart(clear) drops its own ask record'; else fail 'SessionStart(clear) drops its own ask record'; fi

# 7. Auto-continue: under the margin and no owner gate -> block "keep
#     working"; each brake lets the turn end.
export AUTOPARK_AUTOCONTINUE=1 AUTOPARK_STOP_MARGIN=25000
sid=cont root="$work/cont" tp="$work/cont/transcript.jsonl"
mkdir -p "$root/.session-state"
tf="$facts/turns/$sid.json"
at() { jq -cn --arg n "$1" '{type: "assistant", isSidechain: false, message: {role: "assistant", content: [{type: "tool_use", id: ("t-" + $n), name: $n, input: {}}], usage: {input_tokens: 10, cache_read_input_tokens: 60000, cache_creation_input_tokens: 0}}}'; }
tr_() { jq -cn --arg n "$1" --argjson e "${2:-false}" '{type: "user", isSidechain: false, message: {role: "user", content: [{type: "tool_result", tool_use_id: ("t-" + $n), content: "r", is_error: $e}]}}'; }
blocked() { printf '%s' "$1" | grep -q '"decision":"block"' && printf '%s' "$1" | grep -qF 'Auto-continue'; }
{ u 'do the plan'; a 'did task 1' 60000; } >"$tp"
ev prompt
out="$(ev stop '{"last_assistant_message":"did task 1"}')"
if blocked "$out" && [ "$(jget "$tf" .continues)" = 1 ] && [ "$(jget "$tf" .ended_at)" = null ]; then pass 'under the margin, no gate -> auto-continue (continues=1, no turn end)'; else fail "under the margin -> auto-continue ($out)"; fi
{ at Bash; tr_ Bash; a 'did task 2' 61000; } >>"$tp"
out="$(ev stop '{"last_assistant_message":"did task 2"}')"
if blocked "$out" && [ "$(jget "$tf" .continues)" = 2 ]; then pass 'tool call since the last continue -> continue again'; else fail "tool call since -> continue again ($out)"; fi
a 'nothing more to do' 61500 >>"$tp"
out="$(ev stop '{"last_assistant_message":"nothing more to do"}')"
if [ -z "$out" ] && [ "$(jget "$tf" '.ended_at | type')" = number ] && grep -F " $sid " "$log" | grep -qF 'CONTINUE-STOP no tool call'; then
  pass 'loop guard: no tool call since the last continue -> stop allowed'
else fail "loop guard: no tool call -> stop ($out)"; fi
ev prompt
if [ "$(jget "$tf" .continues)" = 0 ]; then pass "owner's prompt resets the counter"; else fail "owner's prompt resets the counter"; fi
for s in AWAITING_OWNER ALL_TASKS_DONE USER_INPUT_REQUIRED BLOCKING_FAILURE; do
  out="$(ev stop "$(jq -cn --arg m "Plan presented.
$s" '{last_assistant_message: $m}')")"
  if [ -z "$out" ]; then pass "sentinel $s -> stop allowed"; else fail "sentinel $s -> stop allowed ($out)"; fi
done
{ u 'next'; at AskUserQuestion; tr_ AskUserQuestion true; a 'ok, waiting' 62000; } >>"$tp"
out="$(ev stop '{"last_assistant_message":"ok, waiting"}')"
if [ -z "$out" ]; then pass 'declined AskUserQuestion in this turn -> stop allowed'; else fail "declined AskUserQuestion -> stop allowed ($out)"; fi
{ u 'next'; at AskUserQuestion; tr_ AskUserQuestion; a 'answered, done' 62500; } >>"$tp"
out="$(ev stop '{"last_assistant_message":"answered, done"}')"
if blocked "$out"; then pass 'answered AskUserQuestion -> auto-continue'; else fail "answered AskUserQuestion -> auto-continue ($out)"; fi
fact_set() { jq -c "$1" "$tf" >"$tf.x" && mv -f "$tf.x" "$tf"; }
fact_set '.continues = 20'
out="$(ev stop '{"last_assistant_message":"x"}')"
if [ -z "$out" ] && grep -F " $sid " "$log" | grep -qF 'CONTINUE-STOP 20 auto-continues'; then pass 'loop guard: 20 continues since the owner prompt -> stop'; else fail "loop guard: 20 continues -> stop ($out)"; fi
ev prompt
mkdir -p "$root/.session-state/closeout-done"; date +%s >"$root/.session-state/closeout-done/$sid"
out="$(ev stop '{"last_assistant_message":"closed out"}')"
if [ -z "$out" ]; then pass 'close-out done for this session -> stop allowed'; else fail "close-out done -> stop allowed ($out)"; fi
rm -rf "$root/.session-state/closeout-done"
a 'near the limit' 130000 >>"$tp"
out="$(ev stop '{"last_assistant_message":"near the limit"}')"
if printf '%s' "$out" | grep -q '"decision":"block"' && printf '%s' "$out" | grep -qF 'within 25000 of the park threshold' && ! printf '%s' "$out" | grep -qF 'Auto-continue'; then
  pass 'within the margin -> close-out ask, not auto-continue'
else fail "within the margin -> close-out ask ($out)"; fi
sid=cont2 root="$work/cont2" tp="$work/cont2/transcript.jsonl"; mkdir -p "$root"
{ u 'q'; a 'answer' 60000; } >"$tp"
out="$(AUTOPARK_AUTOCONTINUE=0 ev stop '{"last_assistant_message":"answer"}')"
if [ -z "$out" ]; then pass 'AUTOPARK_AUTOCONTINUE=0 -> stop allowed'; else fail "AUTOPARK_AUTOCONTINUE=0 -> stop allowed ($out)"; fi
export AUTOPARK_AUTOCONTINUE=0 AUTOPARK_STOP_MARGIN=0

# 8. With the watcher on, SessionStart (every source) adds the context that
#     makes its socket asks the owner's standing instruction; off, nothing.
sid=wctx root="$work/wctx" tp="$work/wctx/transcript.jsonl"; mkdir -p "$root"; : >"$tp"
out="$(AUTOPARK_WATCHER=1 ev start '{"source":"clear"}')"
out2="$(AUTOPARK_WATCHER=1 ev start '{"source":"resume"}')"
if [ "$(printf '%s' "$out" | jq -r .hookSpecificOutput.hookEventName)" = SessionStart ] &&
  printf '%s' "$out" | jq -r .hookSpecificOutput.additionalContext | grep -qF 'uds:autopark' &&
  printf '%s' "$out" | jq -r .hookSpecificOutput.additionalContext | grep -qF 'autopark: resume now - run the next-task skill' &&
  printf '%s' "$out2" | grep -qF 'uds:autopark'; then
  pass 'watcher on: SessionStart authorizes the uds:autopark asks'
else fail "watcher on: SessionStart authorizes the uds:autopark asks ($out | $out2)"; fi
out="$(AUTOPARK_WATCHER=0 ev start '{"source":"clear"}')"
out2="$(unset TMUX_PANE; AUTOPARK_WATCHER=1 ev start '{"source":"clear"}')"
if [ -z "$out$out2" ]; then pass 'watcher off (or no tmux pane): SessionStart adds nothing'; else fail "watcher off: SessionStart adds nothing ($out$out2)"; fi
unset CLAUDE_PID

printf -- '--- log\n'; cat "$log" 2>/dev/null || true
[ "$fails" -eq 0 ] || { printf '%s test(s) failed\n' "$fails"; exit 1; }
printf 'all autopark-hook tests passed\n'
