# Fixture test for autopark-hook.sh (run by the flake check `autopark-hook`).
#   bash autopark-hook-test.sh <hook>
# Drives the real hook with fixture transcripts and a fake tmux that records
# every keystroke, so a busy session (the turn went on after the PARKED reply)
# must log SKIP and type nothing, while a normal park still gets /clear.
set -eu
hook="$1"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }

export XDG_RUNTIME_DIR="$work/run"
# The driver may itself run inside a Claude Code session: never inspect the
# real one. An empty fake /proc means "no background work" unless a case fills it.
unset CLAUDE_PID AUTOPARK_CLAUDE_PID
export AUTOPARK_PROC_ROOT="$work/noproc"
mkdir -p "$XDG_RUNTIME_DIR" "$work/bin" "$AUTOPARK_PROC_ROOT"
log="$XDG_RUNTIME_DIR/claude-autopark/autoclear.log"
keys="$work/keys"

# Fake tmux: an idle Claude Code input box; send-keys is recorded, and Enter
# stands in for SessionStart(clear) by removing the parked file. The shebang is
# this bash's own path: the Nix build sandbox has no /usr/bin/env.
{ printf '#!%s\n' "$BASH"; cat <<'EOF'; } >"$work/bin/tmux"
case "$1" in
  capture-pane)
    if [ -n "${FAKE_SCREEN:-}" ]; then cat -- "$FAKE_SCREEN"
    else printf '%s\n' 'some output' '----' '❯ ' '----'; fi ;;
  display) printf '000\n' ;;
  send-keys)
    printf '%s\n' "$*" >>"$FAKE_KEYS"
    # Enter = SessionStart(clear): resume-pending names the new transcript.
    if [ "${!#}" = Enter ] && [ -f "$FAKE_PARKED" ]; then
      printf '{"transcript":"%s"}\n' "${FAKE_NEWTP:-}" >"${FAKE_PARKED%/*}/resume-pending"
      rm -f "$FAKE_PARKED"
    fi ;;
esac
EOF
chmod +x "$work/bin/tmux"
export PATH="$work/bin:$PATH" FAKE_KEYS="$keys"
export AUTOPARK_AUTOCLEAR_SETTLE=0 AUTOPARK_TMUX_STATE='' AUTOPARK_THRESHOLD=150000 AUTOPARK_STOP_MARGIN=0 AUTOPARK_REASK_STEP=20000

P='PARKED - owner: /clear then /next-task'
u() { jq -cn --arg t "$1" '{type: "user", isSidechain: false, message: {role: "user", content: $t}}'; }
a() { jq -cn --arg t "$1" --argjson n "${2:-1000}" '{type: "assistant", isSidechain: false, message: {role: "assistant", content: [{type: "text", text: $t}], usage: {input_tokens: 10, cache_read_input_tokens: ($n - 10), cache_creation_input_tokens: 0}}}'; }
q() { jq -cn --arg o "$1" --arg c "${2:-}" '{type: "queue-operation", operation: $o, content: $c}'; }
s() { jq -cn --arg s "$1" '{type: "system", subtype: $s, isSidechain: false}'; }

# setup NAME: a fresh worktree root + parked file for session NAME, with a
# close-out by this session (closesess-ran stamp): without one, nothing is cleared.
setup() {
  sid="$1" root="$work/$1"
  mkdir -p "$root/.session-state"
  printf '%s\n' "$sid" >"$root/.session-state/closesess-ran"
  jq -n --arg s "$sid" --arg w "$root" '{worktree: $w, session_id: $s, context_tokens: 150000}' >"$root/.session-state/parked"
  tp="$root/transcript.jsonl"
  export FAKE_PARKED="$root/.session-state/parked"
  : >"$keys"
}
job() { "$hook" autoclear %9 "$sid" "$root" "$tp" 0; }
logged() { grep -F " $sid " "$log" 2>/dev/null | grep -qF "$1"; }

# 1. Normal park (a lone end-of-turn dequeue after the reply is fine): /clear.
setup normal
{ u 'do the thing'; a "done. $P" 150000; q dequeue; s stop_hook_summary; s turn_duration; } >"$tp"
job
if logged 'OK sent /clear' && grep -qx -- 'send-keys -t %9 -l /clear' "$keys"; then pass 'normal park is cleared'; else fail 'normal park is cleared'; fi

# 2. The 95c0e1a6 sequence: a <task-notification> queued during the turn, the
#    PARKED reply, then the queued input starts a new turn.
setup notif
{ u 'work'; q enqueue '<task-notification>x</task-notification>'; a "$P" 150000; q dequeue; s stop_hook_summary; u '<task-notification>x</task-notification>'; } >"$tp"
job
if logged 'SKIP session busy again: a new turn started' && [ ! -s "$keys" ]; then pass '95c0e1a6: new turn after park -> SKIP, nothing typed'; else fail '95c0e1a6: new turn after park -> SKIP, nothing typed'; fi
if [ ! -d "$XDG_RUNTIME_DIR/claude-autopark/notif.clearing" ]; then pass 'busy skip releases the job lock'; else fail 'busy skip releases the job lock'; fi

# 3. Same, caught at the instant of the park (input still pending, no new turn yet).
setup pending
{ u 'work'; q enqueue '<task-notification>x</task-notification>'; a "$P" 150000; } >"$tp"
job
if logged 'SKIP session busy again: input was queued when it parked' && [ ! -s "$keys" ]; then pass 'pending queued input -> SKIP'; else fail 'pending queued input -> SKIP'; fi

# 4. Another Stop hook blocked the turn after the PARKED reply.
setup blocked
{ u 'work'; a "$P" 150000; s stop_hook_summary; u 'Stop hook feedback: deliver the file'; a 'sending it' 151000; } >"$tp"
job
if logged 'SKIP session busy again: the last reply is not the PARKED reply' && [ ! -s "$keys" ]; then pass 'blocked stop -> SKIP'; else fail 'blocked stop -> SKIP'; fi

# 5. Input typed after the park (enqueued, not yet a turn).
setup typed
{ u 'work'; a "$P" 150000; s stop_hook_summary; q enqueue 'one more thing'; } >"$tp"
job
if logged 'SKIP session busy again: input queued after the park' && [ ! -s "$keys" ]; then pass 'input queued after park -> SKIP'; else fail 'input queued after park -> SKIP'; fi

# 6. Stop hook: the first ask's size is kept for the parked JSON across a re-ask.
export AUTOPARK_AUTOCLEAR=0
sid=askfirst root="$work/askfirst" tp="$work/askfirst/transcript.jsonl"
mkdir -p "$root"
stop() { jq -cn --arg s "$sid" --arg c "$root" --arg t "$tp" --arg m "$1" \
  '{session_id: $s, cwd: $c, transcript_path: $t, last_assistant_message: $m}' | CLAUDE_PROJECT_DIR="$root" "$hook" stop; }
{ u 'work'; a 'step' 160000; } >"$tp"
out1="$(stop step)"
{ u 'work'; a 'more' 185000; } >"$tp"
out2="$(stop more)"
out3="$(stop "$P")"
pj="$root/.session-state/parked"
if printf '%s' "$out3" | grep -qF 'has not written .session-state/CONTINUE.md since the park ask' && [ ! -f "$pj" ]; then
  pass 'PARKED without a close-out -> blocked once, not parked'
else fail "PARKED without a close-out -> blocked once ($out3)"; fi
out4="$(stop "$P")"
if [ -z "$out4" ] && [ -f "$pj" ]; then pass 'second PARKED without a close-out -> parks (bounded)'; else fail "second PARKED -> parks ($out4)"; fi
if printf '%s\n' "$out1" "$out2" | grep -c '"decision":"block"' | grep -qx 2 &&
  [ "$(jq -r '.first_ask_tokens' "$pj" 2>/dev/null)" = 160000 ] &&
  [ "$(jq -r '.context_tokens' "$pj" 2>/dev/null)" = 185000 ]; then
  pass 'parked JSON keeps first_ask_tokens (160000) and last ask (185000)'
else
  fail "parked JSON first/last ask: $(cat "$pj" 2>/dev/null)"
fi

# 6b. PARKED with a close-out (resume-next written after the ask): parks at once.
sid=asks2 root="$work/asks2" tp="$work/asks2/transcript.jsonl"
mkdir -p "$root/.session-state"
{ u 'work'; a 'step' 160000; } >"$tp"
stop step >/dev/null
printf 'side work, next: rerun\n' >"$root/.session-state/resume-next"
touch -d '+1 minute' "$root/.session-state/resume-next"
out="$(stop "$P")"
if [ -z "$out" ] && [ -f "$root/.session-state/parked" ]; then pass 'PARKED with resume-next after the ask -> parks at once'; else fail "PARKED with resume-next -> parks at once ($out)"; fi

# 6c. A close-out under way (claude-closeout snapshot marked it after the ask)
#     holds the re-ask; once the grace is over it is asked again.
sid=asks3 root="$work/asks3" tp="$work/asks3/transcript.jsonl"
mkdir -p "$root/.session-state/closeout-started"
{ u 'work'; a 'step' 160000; } >"$tp"
stop step >/dev/null
touch -d "-1 minute" "$XDG_RUNTIME_DIR/claude-autopark/$sid"
date +%s >"$root/.session-state/closeout-started/$sid"
{ u 'work'; a 'closing out' 185000; } >"$tp"
out="$(stop 'closing out')"
if [ -z "$out" ]; then pass 'close-out under way -> no re-ask'; else fail "close-out under way -> no re-ask ($out)"; fi
out="$(AUTOPARK_CLOSEOUT_GRACE=0 stop 'closing out')"
if printf '%s' "$out" | grep -q '"decision":"block"'; then pass 'close-out mark past its grace -> re-asked'; else fail "close-out mark past its grace -> re-asked ($out)"; fi

# 7. Already parked, and a woken turn ends on the PARKED line again: a new job
#    is started (its earlier busy skip released the lock) and clears.
export AUTOPARK_AUTOCLEAR=1 TMUX_PANE=%9
setup again
{ u 'work'; a "$P" 150000; u '<task-notification>x</task-notification>'; a "noted. $P" 152000; s stop_hook_summary; } >"$tp"
jq -cn --arg s "$sid" --arg c "$root" --arg t "$tp" --arg m "noted. $P" \
  '{session_id: $s, cwd: $c, transcript_path: $t, last_assistant_message: $m}' | CLAUDE_PROJECT_DIR="$root" "$hook" stop
i=0
until logged 'OK sent /clear' || [ "$i" -ge 100 ]; do sleep 0.1; i=$((i + 1)); done
if logged 'OK sent /clear' && grep -qx -- 'send-keys -t %9 -l /clear' "$keys"; then pass 're-parked turn starts a new job that clears'; else fail 're-parked turn starts a new job that clears'; fi

# 8-10. Resume: /next-task follows /clear with an existing active plan and this
#    session's close-out stamp; no plan -> /clear only; no close-out -> nothing.
export AUTOPARK_AUTOCLEAR_RESUME=1 AUTOPARK_RESUME_SETTLE=0
setup resume
{ u 'work'; a "$P" 150000; s stop_hook_summary; } >"$tp"
printf 'user-plans/001-x.md\n' >"$root/.session-state/active-plan"
mkdir -p "$root/user-plans" && : >"$root/user-plans/001-x.md"
printf '%s\n' "$sid" >"$root/.session-state/closesess-ran"
job
if logged 'OK sent /clear + /next-task' && [ "$(grep -c -- '-l /' "$keys")" = 2 ] && tail -n 2 "$keys" | grep -qx -- 'send-keys -t %9 -l /next-task'; then
  pass 'resume: /clear then /next-task'
else fail "resume: /clear then /next-task ($(tr '\n' '|' <"$keys"))"; fi

setup noplan
{ u 'work'; a "$P" 150000; } >"$tp"
printf '%s\n' "$sid" >"$root/.session-state/closesess-ran"
job
if logged 'SKIP no plan to resume: no resume-next and no active-plan pointer' && ! grep -q /next-task "$keys" && grep -q -- '-l /clear' "$keys"; then pass 'resume: no plan -> clear only'; else fail 'resume: no plan -> clear only'; fi

setup nocloseout
{ u 'work'; a "$P" 150000; } >"$tp"
printf '%s\n' "$root/plan.md" >"$root/.session-state/active-plan"; : >"$root/plan.md"
printf 'other-session\n' >"$root/.session-state/closesess-ran"
job
if logged 'SKIP no close-out' && [ ! -s "$keys" ]; then pass 'no close-out by this session -> nothing typed'; else fail "no close-out by this session -> nothing typed ($(tr '\n' '|' <"$keys"))"; fi

# 11-15. Without /closesess, /clear and the resume need a target written after
#    the first park ask: .session-state/resume-next (side work; no plan needed)
#    or the active plan file. A fresh HANDOFF.md alone does not count (/next-task
#    does not follow it), and an old resume-next does not either: nothing typed.
flags="$XDG_RUNTIME_DIR/claude-autopark"
mkdir -p "$flags"
# askref: the first park ask, one minute ago.
askref() { printf '150000\n' >"$flags/$sid.first"; touch -d '-1 minute' "$flags/$sid.first"; }
# plan: an active plan last edited two minutes ago (before the ask), stale stamp.
oldplan() {
  printf '%s\n' "$root/plan.md" >"$root/.session-state/active-plan"; : >"$root/plan.md"
  touch -d '-2 minutes' "$root/plan.md"
  printf 'other-session\n' >"$root/.session-state/closesess-ran"
}
resumed() { logged 'OK sent /clear + /next-task' && tail -n 2 "$keys" | grep -qx -- 'send-keys -t %9 -l /next-task'; }
cleared_only() { logged "SKIP no plan to resume: $1" && ! grep -q /next-task "$keys" && grep -q -- '-l /clear' "$keys"; }

setup resumenext
{ u 'work'; a "$P" 150000; } >"$tp"
askref
printf 'side work: check the EKS capacity, next step: rerun the query\n' >"$root/.session-state/resume-next"
job
if resumed; then pass 'resume: resume-next newer than the ask (no plan) -> /next-task'; else fail "resume: resume-next newer than the ask -> /next-task ($(tr '\n' '|' <"$keys"))"; fi

setup planedit
{ u 'work'; a "$P" 150000; } >"$tp"
oldplan; askref; touch "$root/plan.md"
job
if resumed; then pass 'resume: plan edited after the ask -> /next-task'; else fail 'resume: plan edited after the ask -> /next-task'; fi

setup handoff
{ u 'work'; a "$P" 150000; } >"$tp"
oldplan; askref; : >"$root/.session-state/HANDOFF.md"
job
if logged 'SKIP no close-out' && [ ! -s "$keys" ]; then pass 'only a fresh HANDOFF.md -> nothing typed'; else fail 'only a fresh HANDOFF.md -> nothing typed'; fi

setup oldcloseout
{ u 'work'; a "$P" 150000; } >"$tp"
touch -d '-2 minutes' "$root/.session-state/closesess-ran"
askref
job
if logged 'SKIP no close-out' && [ ! -s "$keys" ]; then pass '/closesess before the park ask -> nothing typed'; else fail '/closesess before the park ask -> nothing typed'; fi

setup oldresumenext
{ u 'work'; a "$P" 150000; } >"$tp"
oldplan
printf 'stale\n' >"$root/.session-state/resume-next"; touch -d '-2 minutes' "$root/.session-state/resume-next"
askref
job
if logged 'SKIP no close-out' && [ ! -s "$keys" ]; then pass 'resume-next older than the ask -> nothing typed'; else fail 'resume-next older than the ask -> nothing typed'; fi

setup emptyresumenext
{ u 'work'; a "$P" 150000; } >"$tp"
askref; : >"$root/.session-state/resume-next"
job
if cleared_only 'no resume-next and no active-plan pointer'; then pass 'resume: empty resume-next, no plan -> clear only'; else fail 'resume: empty resume-next, no plan -> clear only'; fi

# 15b. Tall pane just after /clear: the input box is near the top and the last
#      25 rows are blank (a 51-row pane, as captured live). Still resumes.
setup tallpane
{ u 'work'; a "$P" 150000; s stop_hook_summary; } >"$tp"
printf '%s\n' "$sid" >"$root/.session-state/closesess-ran"
printf 'user-plans/001-x.md\n' >"$root/.session-state/active-plan"
mkdir -p "$root/user-plans" && : >"$root/user-plans/001-x.md"
{ printf '%s\n' ' Claude Code' '' '❯ /clear' '' '────' '❯ ' '────' '  status line'; for _ in $(seq 43); do printf '\n'; done; } >"$work/tall-screen"
FAKE_SCREEN="$work/tall-screen" job
if resumed; then pass 'resume: tall pane, prompt above 25 trailing blank rows -> /next-task'; else fail "resume: tall pane -> /next-task ($(grep -F " $sid " "$log" | tail -n 1))"; fi

# 15c. The cleared session started a turn on its own (a <task-notification>
#      from work begun before the /clear): /next-task is not typed into it.
setup clearedbusy
{ u 'work'; a "$P" 150000; s stop_hook_summary; } >"$tp"
printf '%s\n' "$sid" >"$root/.session-state/closesess-ran"
printf 'user-plans/001-x.md\n' >"$root/.session-state/active-plan"
mkdir -p "$root/user-plans" && : >"$root/user-plans/001-x.md"
q enqueue '<task-notification>x</task-notification>' >"$root/new.jsonl"
FAKE_NEWTP="$root/new.jsonl" job
if logged 'STOP after /clear: the cleared session started a turn on its own' && grep -q -- '-l /clear' "$keys" && ! grep -q /next-task "$keys"; then
  pass 'resume: cleared session already busy -> /clear only, no /next-task'
else fail "resume: cleared session already busy ($(grep -F " $sid " "$log" | tail -n 1))"; fi
export AUTOPARK_AUTOCLEAR_RESUME=0

# 16. Background work: a child of the claude process whose stdout is a task
#     output file blocks the clear (fake /proc via AUTOPARK_PROC_ROOT); a child
#     writing elsewhere (an MCP server's pipe) does not.
proc="$work/proc"
mkdir -p "$proc/101/fd" "$proc/102/fd" "$proc/103/fd"
printf 'Name:\tzsh\nPPid:\t4242\n' >"$proc/101/status"
ln -s /tmp/claude-1000/key/sid/tasks/bgtask7.output "$proc/101/fd/1"
printf 'Name:\tnode\nPPid:\t4242\n' >"$proc/102/status"
ln -s 'pipe:[1234]' "$proc/102/fd/1"
printf 'Name:\tzsh\nPPid:\t999\n' >"$proc/103/status"
ln -s /tmp/claude-1000/key/other/tasks/notmine.output "$proc/103/fd/1"
export AUTOPARK_PROC_ROOT="$proc" AUTOPARK_CLAUDE_PID=4242
setup bgbash
{ u 'work'; u 'Command running in background with ID: bgtask7.'; a "$P" 150000; s stop_hook_summary; } >"$tp"
job
if logged 'SKIP session busy again: background task running: bgtask7' && [ ! -s "$keys" ]; then pass 'background Bash running -> SKIP, nothing typed'; else fail "background Bash running -> SKIP ($(grep -F " $sid " "$log" | tail -n 1))"; fi
# A background agent's Bash task is named only in its subagent transcript.
setup bgagent
{ u 'work'; a "$P" 150000; s stop_hook_summary; } >"$tp"
mkdir -p "${tp%.jsonl}/subagents"; u 'Command running in background with ID: bgtask7.' >"${tp%.jsonl}/subagents/agent-x.jsonl"
job
if logged 'SKIP session busy again: background task running: bgtask7' && [ ! -s "$keys" ]; then pass 'background agent Bash running -> SKIP'; else fail "background agent Bash running -> SKIP ($(grep -F " $sid " "$log" | tail -n 1))"; fi
rm -rf "${tp%.jsonl}/subagents"
# A task started before a /clear (its id is not in this conversation) does not block.
setup bgstale
{ u 'work'; a "$P" 150000; s stop_hook_summary; } >"$tp"
job
if logged 'NOTE ignoring background task(s) from an earlier conversation: bgtask7' && logged 'OK sent /clear'; then pass 'task from an earlier conversation -> ignored, cleared'; else fail "task from an earlier conversation -> ignored, cleared ($(grep -F " $sid " "$log" | tail -n 1))"; fi
rm -f "$proc/101/fd/1"; ln -s /dev/pts/3 "$proc/101/fd/1"
setup bgdone
{ u 'work'; a "$P" 150000; s stop_hook_summary; } >"$tp"
job
if logged 'OK sent /clear'; then pass 'no background task file open -> cleared'; else fail 'no background task file open -> cleared'; fi
export AUTOPARK_PROC_ROOT="$work/noproc"; unset AUTOPARK_CLAUDE_PID

# 17. After a successful /clear the parked session id's ask flags are removed.
setup flagclean
{ u 'work'; a "$P" 150000; } >"$tp"
printf '150000\n' >"$flags/$sid"; printf '150000\n' >"$flags/$sid.first"; : >"$flags/$sid.noclose"
touch -d '-1 minute' "$flags/$sid" "$flags/$sid.first" "$flags/$sid.noclose"
job
if logged 'OK sent /clear' && ! ls "$flags/$sid" "$flags/$sid.first" "$flags/$sid.noclose" >/dev/null 2>&1; then pass 'old session flags removed after /clear'; else fail "old session flags removed after /clear ($(ls "$flags" | tr '\n' ' '))"; fi

# 18. SessionStart: a fresh park becomes resume-pending; one older than 24 h is
#     only removed (a crash/restart leftover is not resurrected).
startev() { jq -cn --arg s "new-$sid" --arg c "$root" '{session_id: $s, cwd: $c, source: "startup"}' | CLAUDE_PROJECT_DIR="$root" "$hook" start; }
setup freshpark
startev
if [ -f "$root/.session-state/resume-pending" ] && [ ! -f "$root/.session-state/parked" ]; then pass 'fresh parked -> resume-pending'; else fail 'fresh parked -> resume-pending'; fi
setup stalepark
touch -d '-25 hours' "$root/.session-state/parked"
startev
if [ ! -f "$root/.session-state/resume-pending" ] && [ ! -f "$root/.session-state/parked" ]; then pass 'parked older than 24 h -> removed, no resume-pending'; else fail 'parked older than 24 h -> removed, no resume-pending'; fi

# 20. CONTINUE.md evidence (plan 074 S7): the close-out stamp of THIS session
#     at or after the ask counts; another session's, an older one, or a
#     hook-only stamp does not. Old carriers still count via shim S-EV (logged).
compat="$XDG_RUNTIME_DIR/claude-continuity-compat.log"
# stamp SID EPOCH [BY]: a CONTINUE.md with that line-1 stamp.
stamp() {
  if [ -n "${3:-}" ]; then printf '<!-- continue v1 written= sid= by=%s -->\n' "$3"
  else printf '<!-- continue v1 written=x epoch=%s sid=%s head=h branch=main transcript=/t/x.jsonl -->\n' "$2" "$1"; fi >"$root/.session-state/CONTINUE.md"
  printf '# CONTINUE - x\n\n## Now\nn\n\n## Next\ngo on\n' >>"$root/.session-state/CONTINUE.md"
}
nocarrier() { rm -f "$root/.session-state/closesess-ran" "$root/.session-state/resume-next" "$root/.session-state/active-plan"; }
grep -qF " S-EV $work/resumenext resumenext" "$compat" 2>/dev/null \
  && pass 'old carrier (resume-next) accepted via S-EV, logged' || fail 'old carrier (resume-next) accepted via S-EV, logged'
export AUTOPARK_AUTOCLEAR_RESUME=1
for c in "contok:self:0" "contold:self:-120" "contother:other:0" "conthook:self:0:hook"; do
  IFS=: read -r n who off by <<EOF
$c
EOF
  setup "$n"; nocarrier
  { u 'work'; a "$P" 150000; } >"$tp"
  askref
  w="$sid"; [ "$who" = self ] || w=someone-else
  stamp "$w" $(( $(date +%s) + off )) "$by"
  job
  if [ "$n" = contok ]; then
    if resumed && ! grep -qF " S-EV $root " "$compat" 2>/dev/null; then pass 'CONTINUE.md by this session after the ask -> /next-task, no S-EV'; else fail "CONTINUE.md by this session -> /next-task ($(tr '\n' '|' <"$keys"))"; fi
  else
    if logged 'SKIP no close-out' && [ ! -s "$keys" ]; then pass "CONTINUE.md $n -> nothing typed"; else fail "CONTINUE.md $n -> nothing typed"; fi
  fi
done
export AUTOPARK_AUTOCLEAR_RESUME=0
# Stop path: PARKED with CONTINUE.md written after the ask parks at once.
sid=asks3 root="$work/asks3" tp="$work/asks3/transcript.jsonl"
mkdir -p "$root/.session-state"
{ u 'work'; a 'step' 160000; } >"$tp"
stop step >/dev/null
stamp "$sid" $(( $(date +%s) + 5 ))
out="$(stop "$P")"
if [ -z "$out" ] && [ -f "$root/.session-state/parked" ]; then pass 'PARKED with CONTINUE.md after the ask -> parks at once'; else fail "PARKED with CONTINUE.md -> parks at once ($out)"; fi

# 21. Parked, then a turn (a queued /next-task) ends WITHOUT the PARKED line:
#     unparked and asked again at once, and the CONTINUE.md written before
#     the unpark no longer counts as the close-out.
export AUTOPARK_AUTOCLEAR=0
sid=unpark root="$work/unpark" tp="$work/unpark/transcript.jsonl"
mkdir -p "$root/.session-state"
{ u 'work'; a 'step' 160000; } >"$tp"
stop step >/dev/null
stamp "$sid" $(( $(date +%s) + 5 ))
stop "$P" >/dev/null
[ -f "$root/.session-state/parked" ] || fail 'unpark setup: session parked'
sleep 1
{ u 'work'; a "$P" 160000; u '/next-task'; a 'did more work' 165000; } >"$tp"
out="$(stop 'did more work')"
if printf '%s' "$out" | grep -q '"decision":"block"' && [ ! -f "$root/.session-state/parked" ] && grep -qF " $sid " "$log" && grep -F " $sid " "$log" | grep -qF 'UNPARK'; then
  pass 'parked, then a turn without PARKED -> unparked + asked again at once'
else fail "parked, then a turn without PARKED -> unparked + asked ($out)"; fi
stamp "$sid" $(( $(date +%s) - 60 ))
out="$(stop "$P")"
if printf '%s' "$out" | grep -qF 'has not written .session-state/CONTINUE.md since the park ask' && [ ! -f "$root/.session-state/parked" ]; then
  pass 'after unpark, the old CONTINUE.md does not count'
else fail "after unpark, the old CONTINUE.md does not count ($out)"; fi

# 22. Fact files for the watcher: panes/<pane>.json (SessionStart, every
#     source), turns/<sid>.json (prompt + turn end), asks/<sid>.json (each ask).
#     A subagent's hook (agent_id) records and asks nothing.
export AUTOPARK_AUTOCLEAR=0 TMUX_PANE=%9 CLAUDE_PID=4242
facts="$XDG_RUNTIME_DIR/claude-autopark"
sid=facts root="$work/facts" tp="$work/facts/transcript.jsonl"
mkdir -p "$root/.session-state"
{ u 'hi'; a 'hello' 50000; } >"$tp"
ev() { # ev MODE [JSON-EXTRA]
  evx="${2:-}"; [ -n "$evx" ] || evx='{}'
  jq -cn --arg s "$sid" --arg c "$root" --arg t "$tp" --argjson x "$evx" \
    '{session_id: $s, cwd: $c, transcript_path: $t} + $x' | CLAUDE_PROJECT_DIR="$root" "$hook" "$1"; }
jget() { jq -r "$2" "$1" 2>/dev/null; }
ev start '{"source":"startup"}'
pf="$facts/panes/9.json"
if [ "$(jget "$pf" '[.pane, .sid, .root, .claude_pid, .source, (.at | type)] | join(",")')" = "9,facts,$root,4242,startup,number" ] &&
  [ "$(jget "$pf" .transcript)" = "$tp" ]; then pass 'SessionStart writes panes/9.json'; else fail "SessionStart writes panes/9.json ($(cat "$pf" 2>/dev/null))"; fi
printf '{"session_id":"facts2"}\n' >"$root/.session-state/parked"
sid=facts2 ev start '{"source":"resume"}'
if [ "$(jget "$pf" '.sid + "," + .source')" = facts2,resume ] && [ -f "$root/.session-state/parked" ]; then
  pass 'SessionStart(resume) re-points the pane, keeps the park state'
else fail "SessionStart(resume) re-points the pane, keeps the park state ($(cat "$pf"))"; fi
rm -f "$root/.session-state/parked"
(unset TMUX_PANE; sid=facts3 ev start '{"source":"startup"}')
if [ "$(jget "$pf" .sid)" = facts2 ] && [ ! -e "$facts/panes/.json" ]; then pass 'no TMUX_PANE -> no pane file'; else fail 'no TMUX_PANE -> no pane file'; fi
tf="$facts/turns/$sid.json"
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
if [ ! -f "$af" ] && [ ! -f "$facts/$sid" ]; then pass 'SessionStart(clear) drops its own ask record and flag'; else fail 'SessionStart(clear) drops its own ask record'; fi

# 23. Auto-continue: under the margin and no owner gate -> block "keep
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
for s in AWAITING_OWNER ALL_TASKS_DONE USER_INPUT_REQUIRED BLOCKING_FAILURE "$P"; do
  out="$(ev stop "$(jq -cn --arg m "Plan presented.
$s" '{last_assistant_message: $m}')")"
  if [ -z "$out" ]; then pass "sentinel ${s%% *} -> stop allowed"; else fail "sentinel $s -> stop allowed ($out)"; fi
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

# 24. With the watcher on, SessionStart (every source) adds the context that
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

# 19. No job leaves its lock behind, whatever it skipped on.
left="$(ls -d "$flags"/*.clearing 2>/dev/null | tr '\n' ' ')"
if [ -z "$left" ]; then pass 'no .clearing lock left after any job'; else fail "no .clearing lock left after any job: $left"; fi

printf -- '--- log\n'; cat "$log" 2>/dev/null || true
[ "$fails" -eq 0 ] || { printf '%s test(s) failed\n' "$fails"; exit 1; }
printf 'all autopark-hook tests passed\n'
