# decision-hook.sh - capture the owner's AskUserQuestion answers into the
# "## Decisions + why" section of .session-state/CONTINUE.md as they are made,
# so a decision survives /clear, compaction and a session that never closes out.
#
#   decision-hook post   PostToolUse(AskUserQuestion). Reads the hook JSON on
#                        stdin: tool_response (else tool_input) = {questions,
#                        answers, annotations}, answers keyed by question text
#                        (shape confirmed on CC 2.1.332). One entry per answered
#                        question; annotations[q].unanswered -> skipped.
#   decision-hook stop   Stop. Sweeps the tail of transcript_path for
#                        AskUserQuestion results (toolUseResult.answers) whose
#                        ids were never captured, e.g. a PostToolUse that did not
#                        fire or hit its timeout.
#   decision-hook prompt UserPromptSubmit. Keeps the owner's last few typed
#                        prompts (.prompt) in the hook-owned "## Owner said
#                        (latest)" section, so steering that is not an
#                        AskUserQuestion answer survives a /clear or a closed
#                        pane without a close-out. Skips slash commands, long
#                        pastes, unattended runs (CLAUDE_BURNDOWN=1) and
#                        harness-injected events (<task-notification>,
#                        <cross-session-message>, ...), which are not the owner.
#   decision-hook guard  PreToolUse(Bash). Blocks (exit 2) a
#                        `claude-closeout continue write` issued from inside a
#                        subagent: the hook JSON carries agent_id only there.
#                        No env var can tell: a subagent's Bash env is the same
#                        as the main session's (CLAUDE_CODE_CHILD_SESSION=1 is
#                        set in both, verified on CC 2.1.332). The only mode
#                        that can block; CLAUDE_HOOKS_BYPASS=1 skips it.
#
# Entry ids: the tool_use_id for the first question of a call, "<id>-N" for the
# N-th (N >= 2). Each captured id is appended to .session-state/decisions-seen,
# and both modes skip ids listed there or already marked <!-- d:ID --> in
# CONTINUE.md or decisions-archive.md, so the same answer is never added twice
# and a decision a close-out pruned is never re-added by the sweep.
#
# Writes only through continue-lib.sh (continue_add_decision: short flock,
# atomic rename, by=hook stamp when it has to create the file, which never
# counts as a close-out). Never blocks (except guard's deliberate exit 2):
# every failure exits 0 silently.
#
# The Nix wrapper exports PATH (jq, gawk, git, coreutils, gnused, util-linux) and
# CONTINUE_LIB. DECISION_SWEEP_BYTES (default 4 MB) bounds the transcript tail.
set -u
mode="${1:-}"
case "$mode" in post | stop | prompt | guard) ;; *) exit 0 ;; esac
export LC_ALL=C.UTF-8 2>/dev/null || true
if [ "$mode" = guard ]; then
  [ -n "${CLAUDE_HOOKS_BYPASS:-}" ] && exit 0
  input="$(cat)" || exit 0
  aid="$(printf '%s' "$input" | jq -r '.agent_id // empty' 2>/dev/null)"
  [ -n "$aid" ] || exit 0
  cmd="$(printf '%s' "$input" | jq -r '.tool_input.command // empty' 2>/dev/null)"
  printf '%s' "$cmd" | grep -Eq 'claude-closeout[[:space:]]+continue[[:space:]]+write' || exit 0
  printf '%s\n' "continue write: refused in a subagent (hook input carries agent_id $aid); the main session writes CONTINUE.md. Report what the next step is to the main session instead." >&2
  exit 2
fi
[ -n "${CONTINUE_LIB:-}" ] && [ -f "$CONTINUE_LIB" ] || exit 0
# shellcheck source=/dev/null
. "$CONTINUE_LIB" || exit 0

input="$(cat)" || exit 0
[ -n "$input" ] || exit 0
jf() { printf '%s' "$input" | jq -r "$1 // empty" 2>/dev/null; }

sid="$(jf .session_id)"
[ -n "$sid" ] && export CLAUDE_CODE_SESSION_ID="$sid"
cwd="$(jf .cwd)"
proj="${CLAUDE_PROJECT_DIR:-}"
if [ -z "$proj" ]; then
  proj="$(git -C "${cwd:-$PWD}" rev-parse --show-toplevel 2>/dev/null)" || proj=""
fi
[ -n "$proj" ] && [ -d "$proj" ] || exit 0
# Never invent a .session-state outside a repo (e.g. a session in $HOME).
[ -d "$proj/.session-state" ] || git -C "$proj" rev-parse --git-dir >/dev/null 2>&1 || exit 0
st="$proj/.session-state"
seen="$st/decisions-seen"

already() { # already ID -> 0 when captured before
  { [ -f "$seen" ] && grep -qxF -- "$1" "$seen"; } && return 0
  grep -qsF -- "<!-- d:$1 -->" "$st/CONTINUE.md" "$st/decisions-archive.md"
}

# jq program: one result object {id, questions, answers, annotations} on stdin
# -> NUL-separated records "id header question answer notes" per answered
# question, in REVERSE question order (each is prepended, so question 1 ends
# on top of the newest-first list).
# shellcheck disable=SC2016
records='
  def s: if type == "array" then map(tostring) | join(", ")
         elif type == "string" then . elif . == null then "" else tostring end;
  . as $r
  | [ ($r.questions // []) | to_entries[]
      | .key as $i | .value as $q
      | ($q.question // "") as $qt
      | (($r.annotations // {})[$qt] // {}) as $an
      | (($r.answers // {})[$qt]) as $a
      | select($qt != "" and $a != null and (($a | s) != "") and ($an.unanswered == null))
      | [ (if $i == 0 then $r.id else "\($r.id)-\($i + 1)" end),
          ($q.header // "" | s), $qt, ($a | s), ($an.notes // "" | s) ] ]
  | reverse[] | .[] | ., "\u0000"'

add_from() { # add_from <<< JSON-object stream
  local id h q a n
  while IFS= read -r -d '' id && IFS= read -r -d '' h && IFS= read -r -d '' q \
    && IFS= read -r -d '' a && IFS= read -r -d '' n; do
    [ -n "$id" ] || continue
    already "$id" && continue
    continue_add_decision "$proj" "$id" hook "$(continue_decision_entry "$id" "$q" "$a" "$n" "$h")" 2>/dev/null \
      && printf '%s\n' "$id" >>"$seen"
  done
}

case "$mode" in
  prompt)
    [ "${CLAUDE_BURNDOWN:-0}" = 1 ] && exit 0
    entry="$(continue_owner_entry "$(jf .prompt)")" || exit 0
    continue_add_owner "$proj" "$entry" 2>/dev/null
    ;;
  post)
    tn="$(jf .tool_name)"
    [ -z "$tn" ] || [ "$tn" = AskUserQuestion ] || exit 0
    printf '%s' "$input" | jq -j '
      (.tool_response | if type == "object" and has("answers") then . else null end) as $r
      | ($r // .tool_input // {}) + {id: (.tool_use_id // "")}
      | select(.id != "" and (.answers | type) == "object")' 2>/dev/null \
      | jq -j "$records" 2>/dev/null | add_from
    ;;
  stop)
    tp="$(jf .transcript_path)"
    [ -n "$tp" ] && [ -f "$tp" ] || exit 0
    max="${DECISION_SWEEP_BYTES:-4000000}"
    # A tail that starts mid-file starts mid-line: drop that partial line.
    if [ "$(wc -c <"$tp")" -gt "$max" ]; then skip=2; else skip=1; fi
    tail -c "$max" -- "$tp" 2>/dev/null | tail -n "+$skip" \
      | jq -cj 'select(.isSidechain != true and (.toolUseResult | type) == "object"
                       and (.toolUseResult.answers | type) == "object")
                | ([.message.content[]? | select(.type == "tool_result") | .tool_use_id][0] // "") as $id
                | select($id != "")
                | .toolUseResult + {id: $id}' 2>/dev/null \
      | jq -j "$records" 2>/dev/null | add_from
    ;;
esac
exit 0
