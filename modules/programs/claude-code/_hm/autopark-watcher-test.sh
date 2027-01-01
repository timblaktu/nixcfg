# Fixture test for autopark-watcher.sh (flake check `autopark-watcher`).
#   bash autopark-watcher-test.sh <watcher>
# Drives the real watcher (gather -> autopark-decide.jq -> one step) against
# fact files, a fake tmux (records keystrokes and markers), a fake socat (a
# "socket" is a file the message is appended to), a fake /proc and a fake
# clock (AUTOPARK_NOW). Never touches a real tmux server or Claude session.
set -u
w="$1"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0 n=0
pass() { n=$((n + 1)); printf 'ok   %s\n' "$1"; }
fail() { n=$((n + 1)); printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

export XDG_RUNTIME_DIR="$work/run"
export AUTOPARK_PROC_ROOT="$work/proc" AUTOPARK_SOCK_DIR="$work/socks"
export AUTOPARK_THRESHOLD=150000 AUTOPARK_STOP_MARGIN=25000
export FAKE="$work/fake"
unset CLAUDE_PID TMUX TMUX_PANE
dir="$XDG_RUNTIME_DIR/claude-autopark"
log="$dir/autoclear.log"
mkdir -p "$dir/panes" "$dir/turns" "$dir/asks" "$dir/watch" "$AUTOPARK_PROC_ROOT" "$AUTOPARK_SOCK_DIR" "$FAKE" "$work/bin"
: >"$FAKE/keys"
: >"$FAKE/marks"
: >"$log"

# Fake tmux. capture-pane prints $FAKE/screen.<pane> (default: an empty input
# box); with screen.<pane>.once present the NEXT capture shows that file instead
# (a draft typed between two captures); $FAKE/oncapture.<pane> runs once after
# a capture (the owner typing between two looks). send-keys is recorded; Enter runs
# $FAKE/onenter.<pane> (stands in for SessionStart(clear)). display answers the
# socket path and the pane's @cmd_state (kept by the fake marker writer).
{ printf '#!%s\n' "$BASH"; cat <<'EOF'; } >"$work/bin/tmux"
pane=""
for a in "$@"; do case "$a" in %*) pane="${a#%}" ;; esac; done
[ ! -f "$FAKE/hang.$pane" ] || sleep 8 # a pane whose tmux never answers
case "$1" in
  capture-pane)
    if [ -f "$FAKE/screen.$pane" ]; then cat -- "$FAKE/screen.$pane"
    else printf '%s\n' 'some output' '----' '❯ ' '----' '' '' ''; fi
    if [ -f "$FAKE/screen.$pane.once" ]; then mv -f -- "$FAKE/screen.$pane.once" "$FAKE/screen.$pane"; fi
    if [ -f "$FAKE/oncapture.$pane" ]; then bash "$FAKE/oncapture.$pane"; rm -f -- "$FAKE/oncapture.$pane"; fi ;;
  send-keys)
    [ ! -f "$FAKE/hangkeys.$pane" ] || exec sleep 8 # typing hangs, nothing lands
    printf '%s\n' "$*" >>"$FAKE/keys"
    if [ "${!#}" = Enter ] && [ -f "$FAKE/onenter.$pane" ]; then bash "$FAKE/onenter.$pane"; fi ;;
  display)
    case "$*" in
      *socket_path*) printf '%s\n' "$FAKE/tmux-sock" ;;
      *cmd_state*) cat -- "$FAKE/state.$pane" 2>/dev/null || printf '\n' ;;
    esac ;;
  *) exit 1 ;;
esac
EOF
# Fake socat: `socat -t 2 - UNIX-CONNECT:<path>`; the socket must exist.
{ printf '#!%s\n' "$BASH"; cat <<'EOF'; } >"$work/bin/socat"
s="${!#}"; s="${s#UNIX-CONNECT:}"
[ -e "$s" ] || exit 1
cat >>"$s"
EOF
# Fake tmux-cmd-state writer: records TMUX + TMUX_PANE + state.
{ printf '#!%s\n' "$BASH"; cat <<'EOF'; } >"$work/bin/tmux-cmd-state"
printf '%s %s %s\n' "${TMUX:-}" "${TMUX_PANE:-}" "$1" >>"$FAKE/marks"
if [ "$1" = clear ]; then rm -f -- "$FAKE/state.${TMUX_PANE#%}"; else printf '%s\n' "$1" >"$FAKE/state.${TMUX_PANE#%}"; fi
EOF
chmod +x "$work/bin/tmux" "$work/bin/socat" "$work/bin/tmux-cmd-state"
export PATH="$work/bin:$PATH" AUTOPARK_TMUX_STATE="$work/bin/tmux-cmd-state"

N=1000000
u() { jq -cn --arg t "$1" '{type: "user", isSidechain: false, message: {role: "user", content: $t}}'; }
a() { jq -cn --arg t "$1" --argjson n "${2:-1000}" '{type: "assistant", isSidechain: false, message: {role: "assistant", content: [{type: "text", text: $t}], usage: {input_tokens: 10, cache_read_input_tokens: ($n - 10), cache_creation_input_tokens: 0}}}'; }
size() { stat -c %s -- "$1"; }
run_pass() { AUTOPARK_NOW="$1" "$w" pass; }
keys_for() { grep -c -- "-t %$1 " "$FAKE/keys" || true; }
clears_for() { grep -c -- "-t %$1 -l /clear" "$FAKE/keys" || true; }
sock_lines() { if [ -f "$AUTOPARK_SOCK_DIR/$1.sock" ]; then wc -l <"$AUTOPARK_SOCK_DIR/$1.sock"; else printf 0; fi; }
watch() { jq -r "$2" "$dir/watch/$1.json" 2>/dev/null; }
loglines() { grep -c -- "$1" "$log" || true; }
stamp() { # stamp ROOT SID EPOCH: a close-out CONTINUE.md stamp
  printf '<!-- continue v1 written=x epoch=%s sid=%s head=abc branch=b transcript=/t -->\n# CONTINUE - x\n' "$3" "$2" >"$1/.session-state/CONTINUE.md"
}
# session PANE PID SID: a live claude process with a socket, a worktree and a
# transcript at 160k tokens whose last turn ended and nothing ran since.
session() {
  sp="$1" spid="$2" ssid="$3"
  root="$work/$ssid" tp="$work/$ssid/t.jsonl"
  mkdir -p "$root/.session-state/closeout-started" "$root/.session-state/closeout-done" "$AUTOPARK_PROC_ROOT/$spid"
  : >"$AUTOPARK_SOCK_DIR/$spid.sock"
  { u 'work on the plan'; a 'did it' 160000; } >"$tp"
  jq -cn --arg p "$sp" --arg s "$ssid" --arg t "$tp" --arg r "$root" --argjson c "$spid" \
    '{pane: $p, sid: $s, transcript: $t, root: $r, claude_pid: $c, source: "startup", at: 1}' >"$dir/panes/$sp.json"
  jq -cn --argjson e $((N - 2000)) --argjson z "$(size "$tp")" '{started_at: ($e - 100), ended_at: $e, size: $z}' >"$dir/turns/$ssid.json"
}
# complete PANE PID SID: session + a complete close-out after an ask, the turn
# ended after the end mark, and the watcher saw an empty box for 100 s.
complete() {
  session "$@"
  printf '%s\n' $((N - 500)) >"$root/.session-state/closeout-started/$3"
  stamp "$root" "$3" $((N - 400))
  printf '%s\n' $((N - 300)) >"$root/.session-state/closeout-done/$3"
  jq -cn --argjson n $((N - 600)) '{first_tokens: 150000, last_tokens: 150000, last_at: $n, count: 1, via: "stop"}' >"$dir/asks/$3.json"
  jq -cn --argjson n $((N - 700)) --argjson e $((N - 200)) --argjson z "$(size "$tp")" \
    '{started_at: $n, ended_at: $e, prev_ended_at: ($n - 100), size: $z}' >"$dir/turns/$3.json"
  jq -cn --arg s "$3" --argjson n $((N - 100)) --argjson z "$(size "$tp")" --arg r "$root" --arg t "$tp" \
    '{state: "WAITING", since: $n, sid: $s, input_empty_since: $n, transcript_size: $z, root: $r, transcript: $t}' >"$dir/watch/$1.json"
}

# --- A. Full cycle: ask -> close-out -> guarded /clear -> resume ask -> STUCK -> resumed
session 5 4242 s1
root5="$root" tp5="$tp"
run_pass $N
msg="$(head -n 1 "$AUTOPARK_SOCK_DIR/4242.sock" 2>/dev/null)"
check 'idle over the threshold -> one socket close-out ask' '[ "$(sock_lines 4242)" = 1 ]'
check 'socket ask is one JSON user line, priority next, from uds:autopark' \
  '[ "$(printf "%s" "$msg" | jq -r "[.type, .message.role, .priority, .from] | join(\",\")")" = "user,user,next,uds:autopark" ]'
check 'socket ask names the closesess skill' 'printf "%s" "$msg" | jq -r .message.content | grep -q "closesess skill"'
check 'ask recorded: asks/<sid>.json socket=1 via socket, no other file' \
  '[ "$(jq -r "[.socket, .via, .count, .last_tokens] | join(\",\")" "$dir/asks/s1.json")" = "1,socket,1,160000" ] && [ ! -e "$dir/s1" ] && [ ! -e "$dir/s1.first" ]'
check 'ASK logged' '[ "$(loglines "s1 %5 ASK NEEDS-CLOSEOUT")" = 1 ]'
check 'nothing typed for the ask' '[ "$(keys_for 5)" = 0 ]'
run_pass $((N + 20))
check 'asked 20 s ago -> no second ask' '[ "$(sock_lines 4242)" = 1 ] && [ "$(watch 5 .state)" = NEEDS-CLOSEOUT ]'
# The session closes out: start mark, CONTINUE.md stamp, end mark, then the turn ends.
printf '%s\n' $((N + 30)) >"$root5/.session-state/closeout-started/s1"
stamp "$root5" s1 $((N + 40))
printf '%s\n' $((N + 50)) >"$root5/.session-state/closeout-done/s1"
# Real Claude Code order: the Stop hook reads the size BEFORE the turn's final
# assistant entry (stamped before the turn end) reaches the transcript.
jq -c --argjson e $((N + 60)) --argjson z "$(size "$tp5")" '.ended_at = $e | .size = $z' "$dir/turns/s1.json" >"$work/x" && mv -f "$work/x" "$dir/turns/s1.json"
a 'closed out' 165000 | jq -c --arg ts "$(jq -rn --argjson t $((N + 59)) '$t | todate | sub("Z$"; ".934Z")')" '.timestamp = $ts' >>"$tp5"
# Coloured capture (capture-pane -e): a typed draft with the cursor cell after it.
printf '%b\n' 'output' '----' '\033[39m❯\302\240half-typed draft\033[7m \033[0m' '----' >"$FAKE/screen.5"
run_pass $((N + 70))
check 'draft in the input box -> WAITING, nothing typed' '[ "$(watch 5 .state)" = WAITING ] && [ "$(watch 5 .why)" = "input box not empty" ] && [ "$(keys_for 5)" = 0 ]'
# From here the idle box shows Claude Code's DIM ghost text (placeholder or
# suggested prompt, cursor on its first letter): that is an EMPTY box.
printf '%b\n' 'output' '----' '\033[39m❯\302\240\033[7mR\033[0;2mesend your message to try again\033[0m' '----' >"$FAKE/screen.5"
run_pass $((N + 90))
run_pass $((N + 110))
check 'box empty for 20 s only -> still WAITING' '[ "$(watch 5 .state)" = WAITING ] && [ "$(keys_for 5)" = 0 ]'
# Enter = SessionStart(clear): the pane gets a new sid and a fresh transcript
# holding only the echo of the /clear command.
cat >"$FAKE/onenter.5" <<EOF
u2='{"type":"user","isSidechain":false,"message":{"role":"user","content":"<command-name>/clear</command-name>"}}'
printf '%s\n' "\$u2" >"$root5/t2.jsonl"
jq -cn --arg t "$root5/t2.jsonl" --arg r "$root5" '{pane: "5", sid: "s2", transcript: \$t, root: \$r, claude_pid: 4242, source: "clear", at: 2}' >"$dir/panes/5.json"
EOF
run_pass $((N + 125))
check 'empty >= 30 s, gate holds -> /clear + Enter typed once' \
  '[ "$(clears_for 5)" = 1 ] && grep -qx -- "send-keys -t %5 Enter" "$FAKE/keys" && [ "$(keys_for 5)" = 2 ]'
check 'cleared_from written, CLEAR logged' '[ "$(watch 5 .cleared_from)" = s1 ] && [ "$(loglines "s1 %5 CLEAR READY-TO-CLEAR")" = 1 ]'
run_pass $((N + 130))
check 'old sid fact files dropped once the pane moved on' '[ ! -e "$dir/asks/s1.json" ] && [ ! -e "$dir/turns/s1.json" ]'
check 'new sid after the gated /clear -> resume ask over the socket' \
  '[ "$(sock_lines 4242)" = 2 ] && [ "$(tail -n 1 "$AUTOPARK_SOCK_DIR/4242.sock" | jq -r .message.content)" = "autopark: resume now - run the next-task skill" ]'
check 'resume recorded (resume_sid, attempts=1), RESUME logged' \
  '[ "$(watch 5 "[.state, .resume_sid, .attempts] | join(\",\")")" = "CLEARED,s2,1" ] && [ "$(loglines "s2 %5 RESUME CLEARED")" = 1 ]'
run_pass $((N + 150))
check 'resume asked 20 s ago -> wait' '[ "$(sock_lines 4242)" = 2 ]'
run_pass $((N + 320))
check 'no turn 3 min after the resume ask -> asked once more' '[ "$(sock_lines 4242)" = 3 ] && [ "$(watch 5 .attempts)" = 2 ]'
run_pass $((N + 520))
check 'still no turn -> STUCK logged, red (error) marker via the writer with the tmux socket' \
  '[ "$(loglines "s2 %5 STUCK CLEARED")" = 1 ] && grep -qx -- "$FAKE/tmux-sock,0,0 %5 error" "$FAKE/marks" && [ "$(sock_lines 4242)" = 3 ]'
run_pass $((N + 540))
check 'STUCK logged once, marker not re-written' '[ "$(loglines "s2 %5 STUCK")" = 1 ] && [ "$(grep -c "%5 error" "$FAKE/marks")" = 1 ]'
{ u 'Another Claude session sent a message: autopark: resume now - run the next-task skill'; a 'resuming' 40000; } >>"$root5/t2.jsonl"
run_pass $((N + 560))
check 'the next-task turn started -> OK, marker cleared' '[ "$(watch 5 .state)" = OK ] && grep -qx -- "$FAKE/tmux-sock,0,0 %5 clear" "$FAKE/marks"'
check '/clear was the only keystroke, typed once in the whole cycle' '[ "$(keys_for 5)" = 2 ]'

N=$((N + 10000)) # each section later than the last: every pass visits every pane
# --- B. The facts are gathered again right before typing: a draft typed
#     between the decision and the keystroke stops the /clear.
complete 6 4343 b1
printf '%s\n' 'output' '----' '❯ ' '----' >"$FAKE/screen.6"
printf '%s\n' 'output' '----' '❯ typed just now' '----' >"$FAKE/screen.6.once"
run_pass $N
check 're-gather before typing sees the draft -> nothing typed' '[ "$(keys_for 6)" = 0 ] && [ "$(watch 6 .state)" = WAITING ] && [ "$(watch 6 .cleared_from)" = null ]'

N=$((N + 10000)) # each section later than the last: every pass visits every pane
# --- C. /clear is typed at most twice for the same sid.
complete 7 4545 c1
run_pass $N
run_pass $((N + 20))
check '/clear sent, sid unchanged -> wait, no second /clear' '[ "$(clears_for 7)" = 1 ] && [ "$(watch 7 .state)" = READY-TO-CLEAR ]'
run_pass $((N + 90))
check '/clear not taking after 60 s -> typed once more' '[ "$(clears_for 7)" = 2 ] && [ "$(watch 7 .clear_tries)" = 2 ]'
run_pass $((N + 180))
check 'second /clear not taking either -> STUCK, no third /clear' '[ "$(clears_for 7)" = 2 ] && [ "$(loglines "c1 %7 STUCK READY-TO-CLEAR")" = 1 ]'

N=$((N + 10000)) # each section later than the last: every pass visits every pane
# --- C2. tmux hangs while typing /clear (seen live 2027-01-01): the typing is
#     cut off, nothing is recorded as sent, and the next pass types it again.
complete 9 4747 c2
: >"$FAKE/hangkeys.9"
c2_t0=$(date +%s)
AUTOPARK_TYPE_TIMEOUT=1 run_pass $N
c2_dt=$(($(date +%s) - c2_t0))
rm -f "$FAKE/hangkeys.9"
check 'hung typing cut off by the type timeout, not the pane timeout' '[ "$c2_dt" -lt 6 ] && [ "$(loglines " %9 FAIL pass-one")" = 0 ]'
check 'hung typing -> FAIL clear logged, no cleared_from, try counted' \
  '[ "$(loglines "c2 %9 FAIL clear: send-keys failed")" = 1 ] && [ "$(watch 9 .cleared_from)" = null ] && [ "$(watch 9 .clear_tries)" = 1 ]'
run_pass $((N + 20))
check 'next pass types /clear again and records it' '[ "$(clears_for 9)" = 1 ] && [ "$(watch 9 .cleared_from)" = c2 ] && [ "$(watch 9 .clear_tries)" = 2 ]'

N=$((N + 10000)) # each section later than the last: every pass visits every pane
# --- D. A background task of this conversation holds the clear; one from an
#     earlier conversation does not.
complete 8 4646 d1
mkdir -p "$AUTOPARK_PROC_ROOT/5555/fd"
mkdir -p "$AUTOPARK_PROC_ROOT/4646/task/4646" && printf "%s " 5555 >>"$AUTOPARK_PROC_ROOT/4646/task/4646/children"
ln -s /tmp/claude/tasks/bgtask1.output "$AUTOPARK_PROC_ROOT/5555/fd/1"
printf '%s\n' '{"type":"user","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","content":"started bgtask1"}]}}' >>"$work/d1/t.jsonl"
jq -c --argjson z "$(size "$work/d1/t.jsonl")" '.size = $z' "$dir/turns/d1.json" >"$work/x" && mv -f "$work/x" "$dir/turns/d1.json"
jq -c --argjson z "$(size "$work/d1/t.jsonl")" '.transcript_size = $z' "$dir/watch/8.json" >"$work/x" && mv -f "$work/x" "$dir/watch/8.json"
run_pass $N
check 'background task of this conversation -> WAITING, nothing typed' \
  '[ "$(keys_for 8)" = 0 ] && [ "$(watch 8 .why)" = "background task running (1)" ]'
rm -f "$AUTOPARK_PROC_ROOT/5555/fd/1"
ln -s /tmp/claude/tasks/oldtask9.output "$AUTOPARK_PROC_ROOT/5555/fd/1"
run_pass $((N + 20))
check 'a task from an earlier conversation does not count -> /clear' '[ "$(clears_for 8)" = 1 ]'
rm -rf "$AUTOPARK_PROC_ROOT/5555" "$AUTOPARK_PROC_ROOT/4646/task"

N=$((N + 10000)) # each section later than the last: every pass visits every pane
# --- E. The owner typed /next-task into the cleared session before the
#     watcher's resume ask: no resume ask, ever (a second /next-task would be
#     queued behind the owner's). Three ways the watcher can see it:
#     E1 the transcript has the typed command (no reply yet);
#     E2 only UserPromptSubmit recorded it (turns/<sid>.json started_at);
#     E3 it is typed between the first look and the send (re-gather).
# cleared PANE PID OLD NEW: a gated close-out of OLD, the watcher typed /clear,
# and the pane now holds NEW, whose transcript has only the /clear echo.
cleared() {
  complete "$1" "$2" "$3"
  jq -c --arg s "$3" '.cleared_from = $s | .last_step = "clear"' "$dir/watch/$1.json" >"$work/x" && mv -f "$work/x" "$dir/watch/$1.json"
  ntp="$work/$3/new.jsonl"
  printf '%s\n' '{"type":"user","isSidechain":false,"message":{"role":"user","content":"<command-name>/clear</command-name>\n<command-message>clear</command-message>\n<command-args></command-args>"}}' \
    '{"type":"user","isSidechain":false,"message":{"role":"user","content":"<local-command-stdout></local-command-stdout>"}}' \
    '{"type":"user","isSidechain":false,"isMeta":true,"message":{"role":"user","content":"hook context"}}' >"$ntp"
  jq -cn --arg p "$1" --arg s "$4" --arg t "$ntp" --arg r "$work/$3" --argjson c "$2" \
    '{pane: $p, sid: $s, transcript: $t, root: $r, claude_pid: $c, source: "clear", at: 4}' >"$dir/panes/$1.json"
}
nexttask='{"type":"user","isSidechain":false,"message":{"role":"user","content":"<command-message>next-task is running…</command-message>\n<command-name>/next-task</command-name>"}}'
# Control: nobody typed -> the resume ask goes out.
cleared 15 5252 e0 e0n
run_pass $N
check 'cleared, nobody typed -> resume ask' '[ "$(sock_lines 5252)" = 1 ] && [ "$(watch 15 .state)" = CLEARED ]'
cleared 16 5353 e1 e1n
printf '%s\n' "$nexttask" >>"$work/e1/new.jsonl"
run_pass $N
run_pass $((N + 200))
check 'E1 owner typed /next-task first (transcript) -> no resume ask, OK' '[ "$(sock_lines 5353)" = 0 ] && [ "$(watch 16 .state)" = OK ] && [ "$(keys_for 16)" = 0 ]'
cleared 17 5454 e2 e2n
jq -cn --argjson n $((N - 5)) '{sid: "e2n", started_at: $n, continues: 0}' >"$dir/turns/e2n.json"
run_pass $N
check 'E2 owner prompt recorded by UserPromptSubmit only -> no resume ask' '[ "$(sock_lines 5454)" = 0 ] && [ "$(watch 17 .state)" = OK ]'
cleared 18 5555 e3 e3n
printf '%s\n' "printf '%s\\n' '$nexttask' >>'$work/e3/new.jsonl'" >"$FAKE/oncapture.18"
run_pass $N
run_pass $((N + 200))
check 'E3 owner typed between the first look and the send -> no resume ask' \
  '[ ! -e "$FAKE/oncapture.18" ] && [ "$(sock_lines 5555)" = 0 ] && [ "$(watch 18 .state)" = OK ] && [ "$(loglines "e3n %18 RESUME")" = 0 ]'

N=$((N + 10000)) # each section later than the last: every pass visits every pane
# --- F. A dialog holds the clear.
complete 13 4848 f1
printf '%s\n' 'Bash command' '' 'Do you want to proceed?' '❯ 1. Yes' '  2. No' >"$FAKE/screen.13"
run_pass $N
check 'dialog open -> WAITING, nothing typed' '[ "$(keys_for 13)" = 0 ] && [ "$(watch 13 .why)" = "a dialog is open" ]'

N=$((N + 10000)) # each section later than the last: every pass visits every pane
# --- G. The claude process is gone: the pane's files are dropped.
session 10 9999 g1
rm -rf "$AUTOPARK_PROC_ROOT/9999"
printf '{"state":"OK","sid":"g1"}\n' >"$dir/watch/10.json"
run_pass $N
check 'dead claude process -> pane + watch files removed, DROP logged' \
  '[ ! -e "$dir/panes/10.json" ] && [ ! -e "$dir/watch/10.json" ] && [ "$(loglines "g1 %10 DROP GONE")" = 1 ]'

N=$((N + 10000)) # each section later than the last: every pass visits every pane
# --- H. An unreachable socket is logged as a failure (and counted as an ask).
session 11 4949 h1
rm -f "$AUTOPARK_SOCK_DIR/4949.sock"
run_pass $N
check 'socket missing -> FAIL logged, ask recorded' '[ "$(loglines "h1 %11 FAIL ask NEEDS-CLOSEOUT")" = 1 ] && [ "$(jq -r .socket "$dir/asks/h1.json")" = 1 ]'

N=$((N + 10000)) # each section later than the last: every pass visits every pane
# --- I. The owner typed /clear after a full close-out: resume; without a full
#     close-out: nothing.
complete 12 5050 i0
mkdir -p "$work/i1"
printf '%s\n' '{"type":"user","isSidechain":false,"isMeta":true,"message":{"role":"user","content":"hook context"}}' >"$work/i1/t.jsonl"
jq -cn --arg t "$work/i1/t.jsonl" --arg r "$work/i0" '{pane: "12", sid: "i1", transcript: $t, root: $r, claude_pid: 5050, source: "clear", at: 3}' >"$dir/panes/12.json"
run_pass $N
check 'owner /clear after a gated close-out -> resume ask' \
  '[ "$(sock_lines 5050)" = 1 ] && [ "$(watch 12 .state)" = CLEARED ] && [ "$(keys_for 12)" = 0 ]'
N=$((N + 10000))
complete 14 5151 j0
rm -f "$work/j0/.session-state/closeout-done/j0"
mkdir -p "$work/j1"
: >"$work/j1/t.jsonl"
jq -cn --arg t "$work/j1/t.jsonl" --arg r "$work/j0" '{pane: "14", sid: "j1", transcript: $t, root: $r, claude_pid: 5151, source: "clear", at: 3}' >"$dir/panes/14.json"
run_pass $N
check 'owner /clear without an end mark -> OK, no resume ask' '[ "$(sock_lines 5151)" = 0 ] && [ "$(watch 14 .state)" = OK ]'

N=$((N + 10000)) # each section later than the last: every pass visits every pane
# --- J. status: one row per pane, read-only.
before="$(cat "$dir"/watch/*.json | md5sum)"
out="$(AUTOPARK_NOW=$((N + 40)) "$w" status)"
printf '%s\n' "$out"
check 'status: header and the watcher heartbeat' 'printf "%s\n" "$out" | grep -q "^PANE  *WORKTREE  *TOKENS  *STATE  *SINCE  *WHY" && printf "%s\n" "$out" | grep -q "^watcher: last pass"'
check 'status: a row per pane with state, tokens and why' \
  'printf "%s\n" "$out" | grep -q "^%13 .*160k *WAITING.*a dialog is open"'
check 'status: STUCK shown' 'printf "%s\n" "$out" | grep -q "^%7 .*READY-TO-CLEAR STUCK"'
check 'status acts on nothing' '[ "$(cat "$dir"/watch/*.json | md5sum)" = "$before" ] && [ "$(clears_for 13)" = 0 ]'

N=$((N + 10000)) # each section later than the last: every pass visits every pane
# --- L. A parallel pass (AUTOPARK_JOBS=4) over 24 panes takes the same steps a
#     serial one would: one ask per over-threshold session, one /clear per
#     complete close-out, none where a background task of that conversation
#     runs (each pane reads only its own claude children), and every log line whole.
for i in $(seq 60 71); do session "$i" $((7000 + i)) "pa$i"; done
for i in $(seq 72 83); do complete "$i" $((7000 + i)) "pc$i"; done
mkdir -p "$AUTOPARK_PROC_ROOT/7999/fd"
mkdir -p "$AUTOPARK_PROC_ROOT/7083/task/7083" && printf "%s " 7999 >>"$AUTOPARK_PROC_ROOT/7083/task/7083/children"
ln -s /tmp/claude/tasks/bgpar.output "$AUTOPARK_PROC_ROOT/7999/fd/1"
printf '%s\n' '{"type":"user","isSidechain":false,"message":{"role":"user","content":[{"type":"tool_result","content":"started bgpar"}]}}' >>"$work/pc83/t.jsonl"
jq -c --argjson z "$(size "$work/pc83/t.jsonl")" '.size = $z' "$dir/turns/pc83.json" >"$work/x" && mv -f "$work/x" "$dir/turns/pc83.json"
jq -c --argjson z "$(size "$work/pc83/t.jsonl")" '.transcript_size = $z' "$dir/watch/83.json" >"$work/x" && mv -f "$work/x" "$dir/watch/83.json"
AUTOPARK_JOBS=4 run_pass $N
ok_ask=0 ok_clr=0
for i in $(seq 60 71); do [ "$(sock_lines $((7000 + i)))" = 1 ] && [ "$(keys_for "$i")" = 0 ] && ok_ask=$((ok_ask + 1)); done
for i in $(seq 72 82); do [ "$(clears_for "$i")" = 1 ] && ok_clr=$((ok_clr + 1)); done
check 'parallel pass: one ask to each of 12 sessions' '[ "$ok_ask" = 12 ] && [ "$(loglines " %[67][0-9] ASK NEEDS-CLOSEOUT")" = 12 ]'
check 'parallel pass: one /clear for each of 11 close-outs' '[ "$ok_clr" = 11 ] && [ "$(grep -cE " pc[0-9]+ %[78][0-9] CLEAR READY-TO-CLEAR" "$log")" = 11 ]'
check 'parallel pass: background task (pane-scoped child list) holds its clear' \
  '[ "$(keys_for 83)" = 0 ] && [ "$(watch 83 .why)" = "background task running (1)" ]'
check 'parallel pass: every log line whole (no interleaving)' \
  '[ "$(grep -cvE "^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z [^ ]+ %[^ ]+ [A-Z]" "$log")" = 0 ]'
check 'parallel pass: heartbeat written after every pane' '[ -s "$dir/watch/.pass" ]'
rm -rf "$AUTOPARK_PROC_ROOT/7999" "$AUTOPARK_PROC_ROOT/7083/task"

N=$((N + 10000))
# --- M. GNU parallel per-pane timeout: a pane whose tmux hangs is killed after
#     AUTOPARK_PANE_TIMEOUT and logged as FAIL; the other panes' steps still
#     happen; every pane gets a joblog row (start, runtime, exit).
session 90 7090 hang90
session 91 7091 ok91
: >"$FAKE/hang.90"
m_t0=$(date +%s)
AUTOPARK_PANE_TIMEOUT=2 run_pass $N
m_dt=$(($(date +%s) - m_t0))
rm -f "$FAKE/hang.90"
check 'timeout: the hung pane is killed, the pass does not wait for it' '[ "$m_dt" -lt 8 ]'
check 'timeout: one FAIL line names the hung pane' '[ "$(loglines " %90 FAIL pass-one: exit")" = 1 ]'
check 'timeout: the other pane still got its ask' '[ "$(sock_lines 7091)" = 1 ]'
check 'joblog: a row per pane with runtime and exit' \
  '[ "$(awk -F"\t" "NR > 1" "$dir/watch/.joblog-pass-one" | wc -l)" = "$(ls "$dir"/panes/*.json | wc -l)" ]'

N=$((N + 10000))
# --- S. Model/effort switch after the watcher's OWN /clear (AUTOPARK_MODEL /
#     AUTOPARK_EFFORT set): typed once, then the resume ask; never when the
#     pane already runs the wanted model, never after an owner-typed /clear,
#     never into a dialog; a switch that gets no reply still leads to the ask.
# stdout_on_enter PANE TRANSCRIPT: each Enter appends the built-in command's
# <local-command-stdout> echo (what /model and /effort write).
stdout_on_enter() {
  printf '%s\n' "printf '%s\\n' '{\"type\":\"user\",\"isSidechain\":false,\"message\":{\"role\":\"user\",\"content\":\"<local-command-stdout>Set model</local-command-stdout>\"}}' >>'$2'" >"$FAKE/onenter.$1"
}
seen_set() { # seen_set PANE MODEL EFFORT: the watch file's last-seen model/effort
  jq -c --arg m "$2" --arg e "$3" '.seen_model = $m | .seen_effort = $e' "$dir/watch/$1.json" >"$work/x" && mv -f "$work/x" "$dir/watch/$1.json"
}
sw() { AUTOPARK_MODEL=opus AUTOPARK_EFFORT=high run_pass "$1"; }
# S1: seen sonnet/medium -> /model opus + /effort high, each once, then resume.
cleared 20 6020 s1o s1n
seen_set 20 claude-sonnet-5-5 medium
stdout_on_enter 20 "$work/s1o/new.jsonl"
sw $N
check 'S1 own /clear, other model+effort -> /model opus and /effort high typed once each' \
  '[ "$(grep -c -- "-t %20 -l /model opus" "$FAKE/keys")" = 1 ] && [ "$(grep -c -- "-t %20 -l /effort high" "$FAKE/keys")" = 1 ] && [ "$(keys_for 20)" = 4 ]'
check 'S1 switch: switched_sid written, SWITCH logged, no resume ask yet' \
  '[ "$(watch 20 .switched_sid)" = s1n ] && [ "$(loglines "s1n %20 SWITCH CLEARED")" = 1 ] && [ "$(sock_lines 6020)" = 0 ]'
check 'S1 the /model and /effort echoes are not a turn' '[ "$(watch 20 .has_turn)" = false ]'
sw $((N + 10))
check 'S1 next pass -> resume ask, nothing more typed' \
  '[ "$(sock_lines 6020)" = 1 ] && [ "$(keys_for 20)" = 4 ] && [ "$(loglines "s1n %20 RESUME CLEARED")" = 1 ]'
sw $((N + 300))
check 'S1 resume re-ask: still no second switch for this sid' '[ "$(sock_lines 6020)" = 2 ] && [ "$(keys_for 20)" = 4 ]'
# S2: an alias matches the full id it names; effort equal -> nothing to switch.
cleared 21 6021 s2o s2n
seen_set 21 claude-opus-5-5 high
sw $N
check 'S2 already on the wanted model/effort -> no switch, resume ask' '[ "$(keys_for 21)" = 0 ] && [ "$(sock_lines 6021)" = 1 ]'
# S3: only the effort differs -> only /effort typed.
cleared 22 6022 s3o s3n
seen_set 22 claude-opus-5-5 low
stdout_on_enter 22 "$work/s3o/new.jsonl"
sw $N
check 'S3 only effort differs -> only /effort high typed' \
  '[ "$(grep -c -- "-t %22 -l /effort high" "$FAKE/keys")" = 1 ] && [ "$(keys_for 22)" = 2 ]'
# S4: the owner typed /clear after a gated close-out -> resume ask, no switch.
complete 23 6023 s4o
seen_set 23 claude-sonnet-5-5 medium
mkdir -p "$work/s4n"
printf '%s\n' '{"type":"user","isSidechain":false,"isMeta":true,"message":{"role":"user","content":"hook context"}}' >"$work/s4n/t.jsonl"
jq -cn --arg t "$work/s4n/t.jsonl" --arg r "$work/s4o" '{pane: "23", sid: "s4n", transcript: $t, root: $r, claude_pid: 6023, source: "clear", at: 3}' >"$dir/panes/23.json"
sw $N
check 'S4 owner-typed /clear -> resume ask, nothing typed' '[ "$(keys_for 23)" = 0 ] && [ "$(sock_lines 6023)" = 1 ]'
# S5: a dialog on screen -> no switch, the resume ask still goes out.
cleared 24 6024 s5o s5n
seen_set 24 claude-sonnet-5-5 medium
printf '%s\n' 'Switch model?' '' '❯ 1. Yes' '  2. No' >"$FAKE/screen.24"
sw $N
check 'S5 dialog open -> no switch typed, resume ask' '[ "$(keys_for 24)" = 0 ] && [ "$(sock_lines 6024)" = 1 ]'
# S6: /model typed but no echo within AUTOPARK_SWITCH_WAIT -> FAIL logged,
#     /effort not typed, next pass still asks to resume.
cleared 25 6025 s6o s6n
seen_set 25 claude-sonnet-5-5 medium
AUTOPARK_SWITCH_WAIT=1 sw $N
check 'S6 no reply to /model -> FAIL switch logged, /effort not typed' \
  '[ "$(loglines "s6n %25 FAIL switch CLEARED")" = 1 ] && [ "$(keys_for 25)" = 2 ] && [ "$(watch 25 .switched_sid)" = s6n ]'
sw $((N + 10))
check 'S6 next pass -> resume ask anyway, nothing more typed' '[ "$(sock_lines 6025)" = 1 ] && [ "$(keys_for 25)" = 2 ]'
# S7: AUTOPARK_MODEL/EFFORT unset -> the switch step never happens.
cleared 26 6026 s7o s7n
seen_set 26 claude-sonnet-5-5 medium
run_pass $N
check 'S7 nothing wanted -> no switch, resume ask' '[ "$(keys_for 26)" = 0 ] && [ "$(sock_lines 6026)" = 1 ]'
# in_account PANE ACCOUNT: move the pane's transcript under .claude-ACCOUNT/projects/.
in_account() {
  ia_t="$(jq -r .transcript "$dir/panes/$1.json")"
  mkdir -p "$work/.claude-$2/projects"
  ia_n="$work/.claude-$2/projects/$(basename "$(dirname "$ia_t")").jsonl"
  mv -f "$ia_t" "$ia_n"
  jq -c --arg t "$ia_n" '.transcript = $t' "$dir/panes/$1.json" >"$work/x" && mv -f "$work/x" "$dir/panes/$1.json"
}
# S8: AUTOPARK_SWITCH_ACCOUNTS set, the pane's account (from its transcript
#     path) is not listed -> no switch, the resume ask still goes out.
cleared 27 6027 s8o s8n
in_account 27 work
seen_set 27 claude-sonnet-5-5 medium
AUTOPARK_SWITCH_ACCOUNTS='max pro' sw $N
check 'S8 account not in AUTOPARK_SWITCH_ACCOUNTS -> no switch, resume ask' '[ "$(keys_for 27)" = 0 ] && [ "$(sock_lines 6027)" = 1 ]'
# S9: the pane's account is listed -> the switch is typed as in S1.
cleared 28 6028 s9o s9n
in_account 28 max
seen_set 28 claude-sonnet-5-5 medium
stdout_on_enter 28 "$work/.claude-max/projects/s9o.jsonl"
AUTOPARK_SWITCH_ACCOUNTS='max pro' sw $N
check 'S9 account listed -> /model opus typed' '[ "$(grep -c -- "-t %28 -l /model opus" "$FAKE/keys")" = 1 ] && [ "$(sock_lines 6028)" = 0 ]'

# --- K. One watcher: `run` exits while another holds the lock.
exec 8>"$dir/watch.lock"
flock -n 8
AUTOPARK_INTERVAL=1 timeout 5 "$w" run
rc=$?
check 'second watcher exits (lock held)' '[ "$rc" = 1 ] && [ "$(loglines "SKIP watcher: another watcher")" = 1 ]'
exec 8>&-

printf '%s checks\n' "$n"
[ "$fails" = 0 ] || { printf '%s check(s) failed\n' "$fails"; printf -- '--- log\n'; cat "$log"; exit 1; }
printf 'all autopark-watcher checks passed\n'
