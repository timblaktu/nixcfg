# Fixture test for decision-hook.sh (flake check `decision-capture`).
#   bash decision-capture-test.sh <decision-hook>
# Drives `post` with PostToolUse(AskUserQuestion) JSON in the shape confirmed on
# CC 2.1.332, then `stop` with a fixture transcript, in a temp git repo.
set -u
hook="$1"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
fails=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
expect() { if eval "$2"; then pass "$1"; else fail "$1"; fi; }

export HOME="$work/home" XDG_RUNTIME_DIR="$work/run"
mkdir -p "$HOME" "$XDG_RUNTIME_DIR"
unset CLAUDE_CODE_SESSION_ID CLAUDE_CODE_CHILD_SESSION
repo="$work/repo"
git init -q -b main "$repo"
export CLAUDE_PROJECT_DIR="$repo"
st="$repo/.session-state"; cf="$st/CONTINUE.md"
sid="bbbbbbbb-1111-2222-3333-444444444444"

# post_json ID RESULT_JSON -> hook input with tool_response = tool_input = RESULT
post_json() {
  jq -cn --arg id "$1" --arg sid "$sid" --arg cwd "$repo" --argjson r "$2" \
    '{hook_event_name: "PostToolUse", session_id: $sid, cwd: $cwd, tool_name: "AskUserQuestion",
      tool_use_id: $id, tool_input: $r, tool_response: $r}'
}
q1='Keep the lock or warn only?'
q2='Which name should the file have?'
q3='Skip me?'
r1="$(jq -cn --arg q1 "$q1" --arg q2 "$q2" --arg q3 "$q3" '{
  questions: [{question: $q1, header: "Lock", options: [], multiSelect: false},
              {question: $q2, header: "Name", options: [], multiSelect: false},
              {question: $q3, header: "Skip", options: [], multiSelect: false}],
  answers: {($q1): "Warn only (Recommended)", ($q2): "CONTINUE.md, \"quoted\" free text"},
  annotations: {($q1): {notes: "no enforcement please"}, ($q3): {unanswered: "skipped"}}}')"

# 1. post: file created with a hook stamp, entries newest-first in question order.
post_json toolu_A "$r1" | "$hook" post; rc=$?
expect "post exits 0" '[ $rc = 0 ]'
expect "file created" '[ -f "$cf" ]'
expect "hook stamp, never a close-out" 'head -n1 "$cf" | grep -q "^<!-- continue v1 written= sid= by=hook -->"'
expect "all six headings" '[ "$(grep "^## " "$cf" | tr "\n" "|")" = "## Now|## Next|## Where|## Decisions + why|## Open threads|## Proven vs claimed|" ]'
dec="$(awk '/^## Decisions/ { on = 1; next } /^## / { on = 0 } on && /^- /' "$cf")"
expect "two entries (skipped question left out)" '[ "$(printf "%s\n" "$dec" | grep -c .)" = 2 ]'
expect "q1 first with id, header, answer, notes" 'printf "%s\n" "$dec" | head -n1 | grep -qF "[bbbbbbbb] Lock: \"$q1\" -> \"Warn only (Recommended)\". Notes: no enforcement please <!-- d:toolu_A -->"'
expect "q2 free text verbatim, id -2" 'printf "%s\n" "$dec" | sed -n 2p | grep -qF "Name: \"$q2\" -> \"CONTINUE.md, \"quoted\" free text\" <!-- d:toolu_A-2 -->"'
expect "unanswered not captured" '! grep -qF "$q3" "$cf"'
expect "ids recorded as seen" '[ "$(sort "$st/decisions-seen" | tr "\n" " ")" = "toolu_A toolu_A-2 " ]'

# 2. same tool_use_id again -> no duplicate.
post_json toolu_A "$r1" | "$hook" post
expect "same id twice -> one entry" '[ "$(grep -c "d:toolu_A -->" "$cf")" = 1 ]'

# 3. a later decision goes on top; answers only in tool_input still captured.
r2="$(jq -cn '{questions: [{question: "Second?", header: "Two"}], answers: {"Second?": "Yes"}, annotations: {}}')"
jq -cn --arg sid "$sid" --argjson r "$r2" '{session_id: $sid, tool_name: "AskUserQuestion", tool_use_id: "toolu_B", tool_input: $r, tool_response: "text only"}' \
  | "$hook" post
expect "newest first" '[ "$(awk "/^## Decisions/ { on = 1; next } /^## / { on = 0 } on && /^- /" "$cf" | head -n1 | grep -c "d:toolu_B")" = 1 ]'

# 4. other tools and junk input are ignored, exit 0.
jq -cn '{tool_name: "Bash", tool_use_id: "toolu_X", tool_response: {answers: {"a": "b"}, questions: [{question: "a"}]}}' | "$hook" post; rc=$?
expect "other tool ignored" '[ $rc = 0 ] && ! grep -q "toolu_X" "$cf"'
printf 'not json' | "$hook" post; rc=$?
expect "junk input exits 0" '[ $rc = 0 ]'

# 5. Stop sweep: adds an answer the post hook missed, skips captured ones,
#    sidechain entries, and ids a close-out pruned (listed in decisions-seen).
tp="$work/t.jsonl"
tres() { # tres ID RESULT [sidechain]
  jq -cn --arg id "$1" --argjson r "$2" --argjson sc "${3:-false}" \
    '{type: "user", isSidechain: $sc, message: {role: "user", content: [{type: "tool_result", tool_use_id: $id, content: "x"}]}, toolUseResult: $r}'
}
r3="$(jq -cn '{questions: [{question: "Missed?", header: "Miss"}], answers: {"Missed?": "Caught by the sweep"}, annotations: {}}')"
r4="$(jq -cn '{questions: [{question: "Side?"}], answers: {"Side?": "no"}}')"
r5="$(jq -cn '{questions: [{question: "Pruned?"}], answers: {"Pruned?": "gone"}}')"
printf 'toolu_P\n' >>"$st/decisions-seen"
{ printf '{"type":"assistant","message":{"content":[{"type":"text","text":"hi"}]}}\n'
  tres toolu_A "$r1"; tres toolu_C "$r3"; tres toolu_S "$r4" true; tres toolu_P "$r5"
  printf '{"type":"user","toolUseResult":"Error: no answers"}\n'; } >"$tp"
jq -cn --arg tp "$tp" --arg sid "$sid" '{hook_event_name: "Stop", session_id: $sid, transcript_path: $tp}' | "$hook" stop; rc=$?
expect "stop exits 0" '[ $rc = 0 ]'
expect "sweep adds the missed answer" 'grep -qF "Miss: \"Missed?\" -> \"Caught by the sweep\" <!-- d:toolu_C -->" "$cf"'
expect "sweep does not duplicate" '[ "$(grep -c "d:toolu_A -->" "$cf")" = 1 ] && [ "$(grep -c "d:toolu_A-2 -->" "$cf")" = 1 ]'
expect "sweep skips sidechain" '! grep -q "toolu_S" "$cf"'
expect "sweep never re-adds a pruned decision" '! grep -q "toolu_P" "$cf"'
jq -cn --arg tp "$tp" --arg sid "$sid" '{session_id: $sid, transcript_path: $tp}' | "$hook" stop
expect "second sweep is a no-op" '[ "$(grep -c "d:toolu_C -->" "$cf")" = 1 ]'

# 6. a close-out-written file keeps its stamp; the hook only touches Decisions.
stamp='<!-- continue v1 written=2026-12-17T00:00:00Z epoch=1797465600 sid=cccc head= branch=main transcript= -->'
printf '%s\n# CONTINUE - repo\n\n## Now\nnow text\n\n## Next\nnext text\n\n## Where\n- Worktree: %s\n\n## Decisions + why\n\n## Open threads\n\n## Proven vs claimed\n' "$stamp" "$repo" >"$cf"
post_json toolu_D "$(jq -cn '{questions: [{question: "Third?"}], answers: {"Third?": "ok"}}')" | "$hook" post
expect "stamp untouched by the hook" '[ "$(head -n1 "$cf")" = "$stamp" ]'
expect "other sections untouched" 'grep -qx "next text" "$cf" && grep -qx "now text" "$cf"'
expect "decision added under its heading" 'awk "/^## Decisions/ { getline; print; exit }" "$cf" | grep -q "d:toolu_D -->"'

# 7. Decisions over budget -> oldest moved to decisions-archive.md.
export CONTINUE_DECISIONS_BUDGET=400
for i in 1 2 3 4 5 6; do
  post_json "toolu_E$i" "$(jq -cn --arg i "$i" '{questions: [{question: ("Budget question number " + $i + " with some padding text?")}], answers: {("Budget question number " + $i + " with some padding text?"): "answer"}}')" \
    | "$hook" post
done
unset CONTINUE_DECISIONS_BUDGET
expect "archive created" '[ -s "$st/decisions-archive.md" ]'
expect "oldest moved out" 'grep -q "d:toolu_D -->" "$st/decisions-archive.md" && ! grep -q "d:toolu_D -->" "$cf"'
expect "newest kept" 'grep -q "d:toolu_E6 -->" "$cf"'
post_json toolu_D "$(jq -cn '{questions: [{question: "Third?"}], answers: {"Third?": "ok"}}')" | "$hook" post
expect "archived id not re-added" '! grep -q "d:toolu_D -->" "$cf"'

# 8. outside a git repo with no .session-state: nothing is created.
plain="$work/plain"; mkdir -p "$plain"
CLAUDE_PROJECT_DIR="$plain" sh -c 'cat | "$1" post' _ "$hook" <<EOF
$(post_json toolu_Z "$r2")
EOF
expect "no .session-state outside a repo" '[ ! -e "$plain/.session-state" ]'

if [ "$fails" -gt 0 ]; then printf '%s FAILED\n' "$fails"; exit 1; fi
printf 'all decision-capture cases passed\n'
