# Fixture test for deliver-check.sh (run by the flake check `deliver-check`).
#   bash deliver-check-test.sh <hook>
# Drives the real hook with fixture transcripts: doc detection (absolute,
# file://, bare and relative names), the ask-mode reason codes a/b/c, the
# turn/answered-question window, deny-once dedupe, the deny log and stop mode.
# No `set -e`: each assertion's exit status is passed to check().
set -u
hook="$1"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { # check NAME COND-EXIT-STATUS
  if [ "$2" -eq 0 ]; then pass "$1"; else fail "$1"; fi
}

export XDG_RUNTIME_DIR="$work/run" XDG_STATE_HOME="$work/state"
unset CLAUDE_BURNDOWN
mkdir -p "$XDG_RUNTIME_DIR"
log="$XDG_STATE_HOME/claude-deliver-check/denies.log"

# A repo with docs; the session cwd is a subdir of it.
repo="$work/repo"
mkdir -p "$repo/.git" "$repo/user-plans" "$repo/sub" "$repo/.session-state" "$work/elsewhere"
for f in "$repo/README.md" "$repo/user-plans/078-decision.md" "$repo/sub/diagram.svg" "$repo/sub/CLAUDE.md" \
  "$repo/.session-state/CONTINUE.md" "$work/elsewhere/report.html" "$work/my doc.md"; do
  printf 'x\n' >"$f"
done

# --- scan mode -------------------------------------------------------------
scan() { printf '%s' "$1" | CWD="${2:-}" KNOWN="${3:-}" "$hook" scan; }
out="$(scan "see $repo/README.md and $repo/nope.md")"
[ "$out" = "$repo/README.md" ]; check "scan: absolute path, missing file dropped" $?
out="$(scan "file://wsl.localhost/nixos$repo/README.md")"
[ "$out" = "$repo/README.md" ]; check "scan: file://wsl.localhost URI" $?
out="$(scan "file://wsl.localhost/nixos${work}/my%20doc.md")"
[ "$out" = "$work/my doc.md" ]; check "scan: %20 decoded" $?
out="$(scan "$repo/.session-state/CONTINUE.md")"
[ -z "$out" ]; check "scan: .session-state excluded" $?
out="$(scan "Doc: 078-decision.md (tab) and README.md, also sub/diagram.svg." "$repo/sub")"
[ "$out" = "$(printf '%s\n' "$repo/README.md" "$repo/sub/diagram.svg" "$repo/user-plans/078-decision.md" | sort)" ]
check "scan: bare + relative names via cwd, git root, user-plans" $?
out="$(scan "the report.html is ready" "$repo/sub" "$work/elsewhere/report.html")"
[ "$out" = "$work/elsewhere/report.html" ]; check "scan: bare name via known (sent/written) basenames" $?
out="$(scan "nothing.md here" "$repo/sub")"
[ -z "$out" ]; check "scan: unresolved bare name dropped" $?
out="$(scan "per the CLAUDE.md rule and MEMORY.md" "$repo/sub")"
[ -z "$out" ]; check "scan: bare well-known rule file names ignored" $?
out="$(scan "edit sub/CLAUDE.md" "$repo")"
[ "$out" = "$repo/sub/CLAUDE.md" ]; check "scan: rule file name given as a path still counts" $?
out="$(scan "x/README.md and $repo/README.md" "")"
[ "$out" = "$repo/README.md" ]; check "scan: no CWD -> no bare resolution" $?

# --- transcript builders ----------------------------------------------------
n=0
u() { jq -cn --arg t "$1" '{type: "user", message: {role: "user", content: $t}}'; }
meta() { jq -cn --arg t "$1" '{type: "user", isMeta: true, message: {role: "user", content: [{type: "text", text: $t}]}}'; }
tu() { # tu NAME INPUT-JSON [ID]
  n=$((n + 1))
  jq -cn --arg nm "$1" --argjson in "$2" --arg id "${3:-t$n}" \
    '{type: "assistant", message: {role: "assistant", content: [{type: "tool_use", id: $id, name: $nm, input: $in}]}}'; }
tr() { # tr ID [error]
  jq -cn --arg id "$1" --argjson e "$([ "${2:-}" = error ] && echo true || echo false)" \
    '{type: "user", message: {role: "user", content: [{type: "tool_result", tool_use_id: $id, is_error: $e, content: "r"}]}}'; }
send() { tu SendUserFile "$(jq -cn --arg f "$1" '{files: [$f]}')" "${2:-}"; }
bash_tu() { tu Bash '{"command":"git status"}' "${1:-}"; }

sid=s0
newsess() { sid="$1"; tp="$work/$1.jsonl"; : >"$tp"; }
add() { printf '%s\n' "$@" >>"$tp"; }
ask() { # ask QUESTION-TEXT [CWD] -> hook stdout
  jq -cn --arg s "$sid" --arg t "$tp" --arg c "${2:-$repo}" --arg q "$1" \
    '{session_id: $s, transcript_path: $t, cwd: $c, tool_use_id: "cur",
      tool_input: {questions: [{question: $q, header: "h", options: [], multiSelect: false}]}}' | "$hook" ask; }
denied() { [ "$(printf '%s' "$1" | jq -r '.hookSpecificOutput.permissionDecision // empty' 2>/dev/null)" = deny ]; }
codes() { printf '%s' "$1" | jq -r '.hookSpecificOutput.permissionDecisionReason' | sed -nE 's/^QUESTION CONTEXT CHECK \(([a-c]*)\).*/\1/p'; }

D="$repo/user-plans/078-decision.md"
GOODQ="Pick the design?
Recap line.
Doc: 078-decision - file://wsl.localhost/nixos$D"

# --- ask mode ---------------------------------------------------------------
newsess good; add "$(u "go")" "$(bash_tu)" "$(send "$D")"
out="$(ask "$GOODQ")"; [ -z "$out" ]; check "ask: send right before + Doc line -> pass" $?

newsess plain; add "$(u "go")" "$(bash_tu)"
out="$(ask "Rename the branch to foo?")"; [ -z "$out" ]; check "ask: no docs anywhere -> pass" $?

newsess a1; add "$(u "go")" "$(bash_tu)"
out="$(ask "$GOODQ")"; denied "$out" && [ "$(codes "$out")" = "a" ]; check "ask: doc never sent -> a" $?

# Parallel batch: the sibling SendUserFile is not in the transcript yet when
# the question's PreToolUse hook runs; only the question's own tool_use is.
newsess apar; add "$(u "go")" "$(bash_tu)" "$(tu AskUserQuestion '{"questions":[]}' cur)"
out="$(ask "$GOODQ")"; denied "$out" && [ "$(codes "$out")" = "a" ] \
  && printf '%s' "$out" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'same parallel batch'
check "ask: send in the same parallel batch -> a, reason says send in its own call" $?

newsess a2; add "$(u "first turn")" "$(send "$D")" "$(u "second turn")" "$(bash_tu)"
out="$(ask "$GOODQ")"; denied "$out" && [ "$(codes "$out")" = "a" ]; check "ask: sent only in an earlier turn -> a" $?

newsess a3; add "$(u "go")" "$(send "$D")" "$(tu AskUserQuestion '{"questions":[]}' q1)" "$(tr q1)" "$(bash_tu)"
out="$(ask "$GOODQ")"; denied "$out" && [ "$(codes "$out")" = "a" ]; check "ask: sent before the previous ANSWERED question -> a" $?

newsess a4; add "$(u "go")" "$(send "$D")" "$(tu AskUserQuestion '{"questions":[]}' q1)" "$(tr q1 error)" "$(send "$D")"
out="$(ask "$GOODQ")"; [ -z "$out" ]; check "ask: denied earlier question does not open a new window" $?

newsess meta; add "$(u "go")" "$(send "$D")" "$(meta "Stop hook feedback: keep going")"
out="$(ask "$GOODQ")"; [ -z "$out" ]; check "ask: isMeta user entry does not start a new turn" $?

newsess b1; add "$(u "go")" "$(send "$D")"
out="$(ask "Pick the design in 078-decision.md?")"; denied "$out" && [ "$(codes "$out")" = "b" ]; check "ask: bare doc name, no Doc line -> b" $?

newsess b2; add "$(u "go")" "$(send "$D")"
out="$(ask "Pick option 1?")"; denied "$out" && [ "$(codes "$out")" = "b" ]; check "ask: doc sent this turn but question has no Doc line -> b" $?

newsess c1; add "$(u "go")" "$(send "$D")" "$(bash_tu)"
out="$(ask "$GOODQ")"; denied "$out" && [ "$(codes "$out")" = "c" ]; check "ask: housekeeping between send and question -> c" $?

newsess abc; add "$(u "go")" "$(send "$work/elsewhere/report.html")" "$(bash_tu)"
out="$(ask "Ship it? see README.md")"; denied "$out" && [ "$(codes "$out")" = "abc" ]; check "ask: all three codes" $?

newsess cur; add "$(u "go")" "$(send "$D")" "$(tu AskUserQuestion '{"questions":[]}' cur)"
out="$(ask "$GOODQ")"; [ -z "$out" ]; check "ask: the current tool_use (by id) is excluded" $?

newsess once; add "$(u "go")" "$(bash_tu)"
out1="$(ask "$GOODQ")"; out2="$(ask "$GOODQ")"
denied "$out1" && [ -z "$out2" ]; check "ask: same question denied only once" $?
[ "$(grep -c "	once	ask	a	" "$log")" = "1" ]; check "ask: deny logged once with session/mode/codes" $?

newsess burn; add "$(u "go")" "$(bash_tu)"
out="$(printf '%s' "" | CLAUDE_BURNDOWN=1 "$hook" ask)"; [ -z "$out" ]; check "ask: skipped under CLAUDE_BURNDOWN=1" $?

# --- stop mode --------------------------------------------------------------
stop() { jq -cn --arg s "$sid" --arg t "$tp" --arg c "$repo" --arg m "$1" --argjson a "${2:-false}" \
  '{session_id: $s, transcript_path: $t, cwd: $c, last_assistant_message: $m, stop_hook_active: $a}' | "$hook" stop; }
newsess st1; add "$(u "go")"
out="$(stop "Wrote $D")"; [ "$(printf '%s' "$out" | jq -r '.decision // empty')" = block ]; check "stop: unsent doc -> block" $?
grep -q "	st1	stop	s	" "$log"; check "stop: block logged" $?
out="$(stop "Wrote $D" true)"; [ -z "$out" ]; check "stop: stop_hook_active -> no block" $?
newsess st2; add "$(u "go")" "$(send "$D")"
out="$(stop "Wrote $D")"; [ -z "$out" ]; check "stop: doc sent earlier in session -> pass" $?

if [ "$fails" -gt 0 ]; then
  printf '%s failure(s)\n' "$fails"
  exit 1
fi
printf 'all deliver-check tests passed\n'
