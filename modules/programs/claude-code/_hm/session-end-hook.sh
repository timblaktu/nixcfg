# Claude Code SessionEnd hook: write a factual breadcrumb for the next session.
#
# Contract (verified empirically on CC 2.1.332):
#   - SessionEnd fires on /clear (reason "clear") and on exit (reason
#     "prompt_input_exit"); /compact does NOT fire it. Other documented reasons:
#     resume, logout, other.
#   - On /clear the NEW session's SessionStart (source "clear") waits for this
#     hook, so the breadcrumb is on disk before the resume hook reads it.
#   - The default SessionEnd timeout is short (~1.5 s; a 3 s hook was killed on
#     both /clear and exit). Nix sets an explicit per-hook timeout; this script
#     still stays well under a second by reading only the transcript tail.
#   - Output is not model-facing; it only lands in the debug log.
#
# Writes <project>/.session-state/last-session.json:
#   session_id, transcript_path, cwd, reason, ended_at (UTC ISO), ended_at_epoch,
#   closesess_ran (bool), last_assistant_message (<= ~1500 chars),
#   correction_candidates (<= 5 recent user text messages that look like
#   corrections), correction_count.
#
# CLOSESESS MARKER CONTRACT (written by /closesess, read here):
#   File:    <project>/.session-state/closesess-ran
#   Content: the session id of the session in which /closesess completed, on
#            the first line (e.g. `printf '%s\n' "$CLAUDE_CODE_SESSION_ID" >
#            .session-state/closesess-ran`; CC exports CLAUDE_CODE_SESSION_ID
#            to Bash tool commands and it equals the hook's .session_id).
#   Meaning: closesess_ran is true ONLY when the marker's first line equals this
#            ending session's id; a marker left by an older session is ignored.
#
# Never blocks or fails loudly: every error path exits 0. PATH (jq, coreutils,
# git) is prepended by the Nix writeShellScript wrapper.

set -u

input="$(cat 2>/dev/null)" || exit 0
[ "${CLAUDE_BURNDOWN:-}" = "1" ] && exit 0

jget() { printf '%s' "$input" | jq -r "$1 // empty" 2>/dev/null; }

sid="$(jget .session_id)"
[ -n "$sid" ] || exit 0   # malformed payload: keep any existing breadcrumb
transcript="$(jget .transcript_path)"
reason="$(jget .reason)"
cwd="$(jget .cwd)"

proj="${CLAUDE_PROJECT_DIR:-}"
if [ -z "$proj" ]; then
  base="${cwd:-$PWD}"
  proj="$(git -C "$base" rev-parse --show-toplevel 2>/dev/null)" || proj=""
  [ -n "$proj" ] || proj="$base"
fi
[ -d "$proj" ] || exit 0
state_dir="$proj/.session-state"
mkdir -p "$state_dir" 2>/dev/null || exit 0

closesess_ran=false
marker="$state_dir/closesess-ran"
if [ -n "$sid" ] && [ -f "$marker" ]; then
  msid="$(head -n1 "$marker" 2>/dev/null | tr -d '[:space:]')"
  [ "$msid" = "$sid" ] && closesess_ran=true
fi

# Transcript-derived facts from the TAIL only (bounded work on huge sessions:
# last 2000 lines, at most 16 MB). `fromjson?` tolerates a partial first line.
derived='{"last":"","cands":[]}'
if [ -n "$transcript" ] && [ -f "$transcript" ]; then
  derived="$(tail -n 2000 "$transcript" 2>/dev/null | tail -c 16000000 2>/dev/null \
    | jq -R 'fromjson? // empty' 2>/dev/null \
    | jq -s '
        def utext:
          if (.message.content | type) == "string" then .message.content
          else ([.message.content[]? | select(.type == "text") | .text] | join("\n"))
          end;
        {
          last: ([ .[] | select(.type == "assistant")
                   | .message.content[]? | select(.type == "text") | .text ]
                 | last // "" | .[0:1500]),
          cands: ([ .[]
                    | select(.type == "user")
                    | select((.isMeta // false) | not)
                    | select((.isCompactSummary // false) | not)
                    | select(.toolUseResult == null)
                    | utext
                    | select(length > 0 and length <= 300)
                    | select(test("^\\s*(<|\\[Request interrupted|Caveat:|This session is being continued)") | not)
                    | select(test("\\b(no|wrong|don[\u2019'"'"']?t|instead|i said|actually|not what)\\b"; "i"))
                    | .[0:400] ]
                  | .[-5:])
        }' 2>/dev/null)" || derived='{"last":"","cands":[]}'
  [ -n "$derived" ] || derived='{"last":"","cands":[]}'
fi

now_epoch="$(date -u +%s)"
now_iso="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
tmp="$state_dir/.last-session.json.$$"

printf '%s' "$derived" | jq \
  --arg sid "$sid" --arg tp "$transcript" --arg reason "$reason" --arg cwd "$cwd" \
  --arg iso "$now_iso" --argjson epoch "$now_epoch" --argjson ran "$closesess_ran" \
  '{session_id: $sid, transcript_path: $tp, cwd: $cwd, reason: $reason,
    ended_at: $iso, ended_at_epoch: $epoch, closesess_ran: $ran,
    last_assistant_message: .last,
    correction_candidates: .cands,
    correction_count: (.cands | length)}' >"$tmp" 2>/dev/null \
  && mv -f "$tmp" "$state_dir/last-session.json" 2>/dev/null
rm -f "$tmp" 2>/dev/null
exit 0
