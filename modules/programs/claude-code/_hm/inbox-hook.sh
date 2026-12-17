# inbox-hook.sh MODE - surface NEW cross-session inbox messages mid-session.
#
#   MODE stop    Stop hook. When the session's worktree inbox holds unread
#                messages not yet surfaced in this session, block the stop ONCE
#                with an INBOX reason so the model processes them before ending
#                its turn. Never blocks when stop_hook_active is true (Claude
#                Code sets it on the stop that follows a block), and each
#                message blocks at most once per session (surfaced list), so a
#                message the session chooses to leave does not block forever.
#   MODE prompt  UserPromptSubmit hook. Same "new since surfaced" set, added as
#                one line of additionalContext to the user's next prompt.
#
# Contract (verified with `claude -p --settings` on CC 2.1.332): Stop
# {"decision":"block","reason":...} makes the model continue with the reason;
# the next Stop input has stop_hook_active: true. UserPromptSubmit
# hookSpecificOutput.additionalContext reaches the model.
#
# Silent and cheap when the inbox is empty or absent (one fd call). Skipped
# under the unattended burndown driver (CLAUDE_BURNDOWN=1). Every error path
# exits 0 with no output. SubagentStop is not wired: the inbox belongs to the
# main session.
#
# Env from the Nix wrapper: PATH (jq, fd, coreutils, gawk, gnugrep, findutils),
# INBOX_LIB (path to inbox-lib.sh).

set -u
mode="${1:-}"
input="$(cat 2>/dev/null)" || exit 0
[ "${CLAUDE_BURNDOWN:-}" = "1" ] && exit 0

lib="${INBOX_LIB:-$(dirname -- "$0")/inbox-lib.sh}"
[ -r "$lib" ] || exit 0
# shellcheck source=/dev/null
. "$lib"

jget() { printf '%s' "$input" | jq -r "$1 // empty" 2>/dev/null; }

if [ "$mode" = "stop" ] && [ "$(jget .stop_hook_active)" = "true" ]; then
  exit 0
fi

sid="$(jget .session_id)"
# No session id = nowhere to record what was surfaced, so a block could repeat
# on every stop: stay silent instead (SessionStart part I still announces).
[ -n "$sid" ] || exit 0
proj="${CLAUDE_PROJECT_DIR:-$(jget .cwd)}"
[ -n "$proj" ] || proj="$PWD"
state_dir="$proj/.session-state"
[ -d "$state_dir/inbox" ] || exit 0

new="$(inbox_new "$state_dir" "$sid")"
[ -n "$new" ] || exit 0

n="$(printf '%s\n' "$new" | inbox_count)"
senders="$(printf '%s\n' "$new" | inbox_senders)"
total="$(inbox_unread "$state_dir" | inbox_count)"
printf '%s\n' "$new" | inbox_mark_surfaced "$state_dir" "$sid"

case "$mode" in
  stop)
    reason="INBOX: ${n} new unread cross-session message(s) arrived from: ${senders} (${total} unread in total). Before ending your turn, $(inbox_protocol | sed 's/^Run/run/') If you decide to leave one for later, say so in your reply; this stop check will not block again for the same message."
    jq -n --arg r "$reason" '{decision: "block", reason: $r}'
    ;;
  prompt)
    note="INBOX: ${n} new unread cross-session message(s) arrived from: ${senders} (${total} unread in total). $(inbox_protocol)"
    jq -n --arg c "$note" '{hookSpecificOutput: {hookEventName: "UserPromptSubmit", additionalContext: $c}}'
    ;;
esac
exit 0
