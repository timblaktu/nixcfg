# Fixture test for the SessionStart continuation hook (flake check `continue-inject`).
#   bash continue-inject-test.sh <resume-hook> <continue-lib.sh>
# Drives the real resume-hook.sh with SessionStart JSON per source in a temp git
# repo: CONTINUE.md header (age, commits since, rebased head, branch change,
# stale), compact/resume note, inbox first, crossover shim S-A, bounds.
set -u
hook="$1"
clib="$2"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
expect() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

export HOME="$work/home" XDG_RUNTIME_DIR="$work/run"
mkdir -p "$HOME" "$XDG_RUNTIME_DIR"
unset CLAUDE_BURNDOWN CONTINUE_NOW CLAUDE_PID
# Empty fake /proc so a run inside a live claude session sees no other session.
export CONTINUE_PROC_ROOT="$work/proc-empty"
mkdir -p "$CONTINUE_PROC_ROOT"
gc() { git -C "$repo" -c user.name=t -c user.email=t@t "$@"; }
repo="$work/repo"
git init -q -b main "$repo"
gc commit -q --allow-empty -m base
export CLAUDE_PROJECT_DIR="$repo"
st="$repo/.session-state"; cf="$st/CONTINUE.md"
sid="dddddddd-1111-2222-3333-444444444444"

# run SOURCE -> the injected context ("" when the hook printed nothing)
run() {
  out="$(jq -cn --arg s "$1" --arg sid "$sid" '{hook_event_name: "SessionStart", source: $s, session_id: $sid}' | "$hook")"
  rc=$?
  ctx="$(printf '%s' "$out" | jq -r '.hookSpecificOutput.additionalContext // empty' 2>/dev/null)"
}
has() { printf '%s' "$ctx" | grep -qF -- "$1"; }

# 1. nothing at all -> silent.
run startup
expect "no state dir -> no output" '[ $rc = 0 ] && [ -z "$out" ]'
mkdir -p "$st"
run startup
expect "state dir, no file -> none-yet line" 'has "No CONTINUE.md in this worktree yet"'

# write_continue HEAD BRANCH EPOCH [BODY_EXTRA] - a close-out-stamped file.
write_continue() {
  { printf '<!-- continue v1 written=x epoch=%s sid=%s head=%s branch=%s transcript=/t/%s.jsonl -->\n' "$3" "$sid" "$1" "$2" "$sid"
    printf '# CONTINUE - repo\n\nWritten ... by session dddddddd.\n\n## Now\nbuilding S5\n\n## Next\nrun the inject check\n\n'
    printf '## Where\n- Worktree: %s (branch main)\n\n## Decisions + why\n- d1 <!-- d:x -->\n\n## Open threads\n%s\n\n## Proven vs claimed\nnone\n' "$repo" "${4:-none}"
  } >"$cf"
}
base="$(git -C "$repo" rev-parse HEAD)"
ep=$(( $(date +%s) - 1000 ))
write_continue "$base" main "$ep"
for i in 1 2 3; do gc commit -q --allow-empty -m "change $i"; done
printf 'x\n' >"$repo/dirty.txt"

# 2. header: age, commits since, dirty count, previous transcript, body.
export CONTINUE_NOW=$((ep + 8040))
run clear
expect "clear: exit 0, valid JSON" '[ $rc = 0 ] && printf "%s" "$out" | jq -e ".hookSpecificOutput.hookEventName == \"SessionStart\"" >/dev/null'
expect "age rendered" 'has "written 2 h 14 min ago by session dddddddd on main at ${base:0:7}"'
expect "commits since" 'has "Since then: 3 commits (" && has "change 3"'
expect "dirty count" 'has "files dirty, branch now main." && printf "%s" "$ctx" | grep -q "), 2 files dirty"'
expect "previous transcript named" 'has "Previous conversation: /t/$sid.jsonl"'
expect "body without stamp" 'has "## Next" && has "run the inject check" && ! has "<!-- continue v1"'
expect "no compact note on clear" '! has "conversation may be newer"'
expect "no stale flag when fresh" '! has "STALE"'
expect "no close-out nag" '! has "ended without close-out" && ! has "from-last"'
expect "no plan-pointer or transcript-guess parts" '! has "active plan for this worktree" && ! has "most recent prior session"'

# 3. per source.
run startup; expect "startup: injected, no note" 'has "run the inject check" && ! has "may be newer"'
run compact; expect "compact: note" 'has "[compact: your conversation may be newer than this file.]"'
run resume; expect "resume: note" 'has "[resume: your conversation may be newer than this file.]"'

# 4. branch change, stale, rebased head.
write_continue "$base" feature "$ep"
run clear; expect "branch changed line" 'has "[BRANCH CHANGED: written on feature, now on main.]"'
export CONTINUE_NOW=$((ep + 4 * 86400))
run clear; expect "stale after 3 days" 'has "[STALE: written 4 days ago"'
export CONTINUE_NOW=$((ep + 60))
orphan="$(gc commit-tree -m orphan "$(git -C "$repo" rev-parse HEAD^{tree})")"
write_continue "$orphan" main "$ep"
run clear; expect "rebased head named" 'has "head ${orphan:0:7} is no longer in this branch'"'"'s history"'

# 5. inbox leads.
mkdir -p "$st/inbox/from-peer"; printf 'hi\n' >"$st/inbox/from-peer/001-hello.md"
run clear
expect "inbox first" 'printf "%s" "$ctx" | head -n1 | grep -q "^INBOX: you have 1 unread" && has "run the inject check"'
rm -rf "$st/inbox"

# 6. crossover shim S-A.
printf '# Handoff\n\n## Done\nold\n\n## Next\nold-style next step\n\n## Notes\nx\n' >"$st/HANDOFF.md"
touch -d "@$((ep - 500))" "$st/HANDOFF.md"
run clear
expect "HANDOFF older than stamp -> not shown" '! has "CROSSOVER FALLBACK" && ! has "old-style next step"'
touch -d "@$((ep + 500))" "$st/HANDOFF.md"
: >"$XDG_RUNTIME_DIR/claude-continuity-compat.log"
run clear
expect "HANDOFF newer than stamp -> shown after CONTINUE" 'has "CROSSOVER FALLBACK" && has "old-style next step" && ! has "## Notes" \
  && [ "$(printf "%s" "$ctx" | grep -n "CROSSOVER" | cut -d: -f1)" -gt "$(printf "%s" "$ctx" | grep -n "run the inject check" | cut -d: -f1)" ]'
expect "close-out present -> no import offer" '! has "continue import-handoff"'
expect "S-A use logged" 'grep -q " S-A $repo $sid\$" "$XDG_RUNTIME_DIR/claude-continuity-compat.log"'
rm -f "$cf"
run startup
expect "no CONTINUE + HANDOFF -> fallback, none-yet line" 'has "CROSSOVER FALLBACK" && has "no CONTINUE.md close-out yet" && has "No CONTINUE.md in this worktree yet"'
expect "no CONTINUE + HANDOFF -> import offered" 'has "claude-closeout continue import-handoff"'
printf '<!-- continue v1 written= sid= by=hook -->\n# CONTINUE - repo\n\n## Now\n\n## Next\n\n## Where\n\n## Decisions + why\n- d <!-- d:y -->\n\n## Open threads\n\n## Proven vs claimed\n' >"$cf"
run startup
expect "hook-only CONTINUE + HANDOFF -> both shown" 'has "holds only what the hooks captured" && has "old-style next step"'
expect "hook-only CONTINUE + HANDOFF -> import offered" 'has "claude-closeout continue import-handoff"'
CONTINUE_NOW=$((ep + 1000)) CLAUDE_CODE_SESSION_ID= bash -c '. "$1"; continue_import_handoff "$2"' _ "$clib" "$repo" >/dev/null 2>&1
run startup
expect "after import: one file, no fallback" 'has "imported from an old HANDOFF.md" && has "old-style next step" && ! has "CROSSOVER FALLBACK" && has "- d <!-- d:y -->"'
rm -f "$st/HANDOFF.md"

# 7. bounded output.
big="$(head -c 9000 /dev/zero | tr '\0' 'z')"
write_continue "$base" main "$ep" "$big"
printf '# H\n## Next\n%s\n' "$big" >"$st/HANDOFF.md"
run clear
expect "truncated with pointer" 'has "[... truncated; read the full file at $cf]"'
expect "output under the hook cap" '[ "${#ctx}" -lt 9500 ]'
rm -f "$st/HANDOFF.md"

# 9. warn-only check: another claude process in this worktree (fake /proc).
fp="$work/proc"
fakeproc() { # PID COMM CWD PPID
  mkdir -p "$fp/$1"; printf '%s\n' "$2" >"$fp/$1/comm"
  printf 'Name:\t%s\nPPid:\t%s\n' "$2" "$4" >"$fp/$1/status"; ln -sfn "$3" "$fp/$1/cwd"
}
mkdir -p "$repo/sub"
git init -q -b main "$repo/nested"
other_repo="$work/repo-other"; mkdir -p "$other_repo"
fakeproc 100 .claude-wrapped "$repo" 1          # self
fakeproc 200 .claude-wrapped "$other_repo" 1    # other worktree
fakeproc 201 .claude-wrapped "$repo-other" 1    # sibling with shared prefix
fakeproc 202 .claude-wrapped "$repo/nested" 1   # nested git repo
fakeproc 203 bash "$repo" 1                     # not claude
fakeproc 204 zsh "$repo" 100                    # our Bash tool shell
fakeproc 205 .claude-wrapped "$repo" 204        # our own ugrep search (same comm)
fakeproc 206 .claude-wrapped "$repo" 1          # orphaned ugrep of a gone session
printf '%s\0' ugrep -G -E --line-buffered 'PASSED|FAILED' >"$fp/206/cmdline"
CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=100 run clear
expect "no other session -> no warning" '! has "another claude session"'
fakeproc 300 .claude-wrapped "$repo/sub" 1
CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=100 run clear
expect "other session in worktree -> warning names pid" 'has "WARNING: another claude session already runs in this worktree (pid 300)" && has "Nothing is blocked"'
expect "warning before CONTINUE body" '[ "$(printf "%s" "$ctx" | grep -n "WARNING: another" | cut -d: -f1)" -lt "$(printf "%s" "$ctx" | grep -n "run the inject check" | cut -d: -f1)" ]'
expect "self, own child search, orphaned search, prefix sibling, nested repo, non-claude not named" 'has "(pid 300)."'
fakeproc 301 .claude-wrapped "$repo" 1
CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=100 run clear
expect "two others -> both named" 'has "(pid 300 301)."'
expect "interactive others -> no background hint" '! has "background session"'
# Background sessions (Claude Code daemon): named, with attach/stop commands.
fakecmd() { pid="$1"; shift; printf '%s\0' "$@" >"$fp/$pid/cmdline"; }
rm -rf "$fp/300" "$fp/301"
export CLAUDE_CONFIG_DIR="$work/cfg"
mkdir -p "$CLAUDE_CONFIG_DIR/jobs/24acc915"
printf '{"name":"deploy fixes","detail":"awaiting OK to land T41"}\n' >"$CLAUDE_CONFIG_DIR/jobs/24acc915/state.json"
fakeproc 400 claude "$work" 1
fakecmd 400 claude bg-pty-host --bg-pty-host /tmp/d/pty/24acc915.sock 80 24 -- claude
fakeproc 401 .claude-wrapped "$repo" 400
fakecmd 401 .claude-wrapped --session-id 24acc915-eb44-4504-9e5d-d04c9544a8e9
CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=100 run clear
expect "bg session -> named with id, name, status" 'has "pid 401 is Claude Code background session 24acc915 (\"deploy fixes\"), last status: awaiting OK to land T41"'
expect "bg session -> attach and stop commands" 'has "CLAUDE_CONFIG_DIR=$CLAUDE_CONFIG_DIR claude attach 24acc915" && has "claude stop 24acc915"'
expect "bg session -> generic warning kept" 'has "(pid 401)." && has "Nothing is blocked"'
rm -rf "$fp/400" "$fp/401"
fakeproc 402 .claude-wrapped "$repo" 1
fakecmd 402 claude bg-spare --bg-spare /tmp/d/spare/4d0c1a7a.claim.sock
CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=100 run clear
expect "claimed spare -> bg without id, agents hint" 'has "pid 402 is a Claude Code background session" && has "claude agents --cwd $repo"'
rm -rf "$fp/402"
unset CLAUDE_CONFIG_DIR
rm -rf "$fp" "$repo/nested"

# 8. headless burndown driver -> silent.
CLAUDE_BURNDOWN=1 run clear
expect "CLAUDE_BURNDOWN=1 -> no output" '[ -z "$out" ]'

# Session id record (review B5): the hook stores session_id for its claude
# process (fake pid 300 via CLAUDE_PID) and prunes records of dead pids.
fp="$work/proc-sid"; mkdir -p "$fp/300" "$XDG_RUNTIME_DIR/claude-sid"; printf '.claude-wrapped\n' >"$fp/300/comm"
printf 'old\n' >"$XDG_RUNTIME_DIR/claude-sid/999"
CONTINUE_PROC_ROOT="$fp" CLAUDE_PID=300 run clear
expect "sid record: written per claude pid" '[ "$(cat "$XDG_RUNTIME_DIR/claude-sid/300" 2>/dev/null)" = "$sid" ]'
expect "sid record: dead pid pruned" '[ ! -e "$XDG_RUNTIME_DIR/claude-sid/999" ]'
# Without CLAUDE_PID the hook walks its ancestors to the .claude-wrapped
# process: a parent bash marks its own pid as claude in the fake /proc
# (the trailing `true` keeps bash from exec'ing the hook in its place).
fa="$work/proc-anc"; mkdir -p "$fa"
jq -cn --arg sid "$sid-anc" '{hook_event_name: "SessionStart", source: "clear", session_id: $sid}' \
  | CONTINUE_PROC_ROOT="$fa" bash -c 'mkdir -p "$1/$$"; printf ".claude-wrapped\n" >"$1/$$/comm"; printf "%s\n" $$ >"$1/claude-pid"; "$2" >/dev/null; true' _ "$fa" "$hook"
expect "sid record: ancestor walk finds the claude pid" '[ "$(cat "$XDG_RUNTIME_DIR/claude-sid/$(cat "$fa/claude-pid")" 2>/dev/null)" = "$sid-anc" ]'

if [ "$fails" -gt 0 ]; then printf '%s FAILED\n' "$fails"; exit 1; fi
printf 'all continue-inject cases passed\n'
