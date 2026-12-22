# deliver-check.sh MODE - "deliver, don't point": catch a local doc the user
# was pointed at but never sent with SendUserFile. On the phone app a path, a
# file:// link or a browser window shows nothing; only SendUserFile does.
#
#   MODE ask   PreToolUse hook (matcher AskUserQuestion). When the question
#              refers to an existing local doc that this session never sent
#              with SendUserFile, DENY the call once with a reason telling the
#              model to send it first and then ask again. The same question
#              (by content hash) is never denied twice, so it cannot loop.
#   MODE stop  Stop hook. When the turn's final message points at an existing
#              local doc that this session never sent, block the stop ONCE
#              with the same instruction. Never blocks when stop_hook_active
#              is set (Claude Code sets it on the stop that follows a block).
#   MODE scan  Test helper: read text on stdin, print the doc paths found
#              (existing files only), one per line.
#
# What counts as a doc: an absolute path (or a file:// URI of the three forms
# used here: file://wsl.localhost/<distro>/..., file://///wsl.localhost/...,
# file:///C:/...) ending in .md .html .htm .svg .png .jpg .jpeg .gif .pdf,
# that exists as a regular file and is not under /nix/store or a .session-state/ dir. "Sent" means a
# SendUserFile tool_use anywhere in the session transcript listed that path.
#
# Silent when nothing is missing. Skipped under the unattended burndown driver
# (CLAUDE_BURNDOWN=1). Every error path exits 0 with no output.
#
# Env from the Nix wrapper: PATH (jq, coreutils, gnugrep, gnused).

set -u
mode="${1:-}"
[ "${CLAUDE_BURNDOWN:-}" = "1" ] && exit 0

# Doc paths mentioned in stdin text, normalized to absolute WSL paths,
# deduped, existing regular files only.
scan_docs() {
  grep -oE '(file:/+[^[:space:]`"'"'"'<>()]+|/[A-Za-z0-9._~%+@:/-]+)\.(md|html|htm|svg|png|jpg|jpeg|gif|pdf)\b' 2>/dev/null \
    | sed -E \
        -e 's#^file:/+wsl\.localhost/[^/]+/#/#' \
        -e 's#^file:/+([A-Za-z]):/#/mnt/\L\1/#' \
        -e 's#^file:/+#/#' \
        -e 's#%20# #g' \
    | while IFS= read -r p; do
        # .session-state/ (CONTINUE.md, inbox notes) is session plumbing the
        # owner does not read; sending it only opens a browser tab.
        case "$p" in /nix/store/* | */.session-state/*) continue ;; esac
        [ -f "$p" ] && printf '%s\n' "$p"
      done \
    | sort -u
}

if [ "$mode" = "scan" ]; then
  scan_docs
  exit 0
fi

input="$(cat 2>/dev/null)" || exit 0
jget() { printf '%s' "$input" | jq -r "$1 // empty" 2>/dev/null; }

transcript="$(jget .transcript_path)"
[ -n "$transcript" ] && [ -r "$transcript" ] || exit 0

# Paths this session already sent (SendUserFile .files[], any position).
sent_paths() {
  jq -r 'select(.type == "assistant") | .message.content[]?
         | select(.type == "tool_use" and .name == "SendUserFile")
         | .input.files[]? // empty' "$transcript" 2>/dev/null | sort -u
}

# Docs in $1 (newline list) that are not in the sent list.
unsent() {
  [ -n "$1" ] || return 0
  printf '%s\n' "$1" | grep -vxF -f <(sent_paths; printf '%s\n' '/dev/null') || true
}

reason_for() {
  printf 'DELIVER, DON'"'"'T POINT: you pointed the user at local file(s) never sent with SendUserFile: %s. The user may be on the phone app, where paths, file:// links and browser windows show nothing. Send each file the user should read with SendUserFile (display=render) now' "$(printf '%s' "$1" | paste -sd ',' - | sed 's/,/, /g')"
}

case "$mode" in
  ask)
    text="$(printf '%s' "$input" | jq -r '.tool_input | tostring' 2>/dev/null)"
    missing="$(unsent "$(printf '%s' "$text" | scan_docs)")"
    [ -n "$missing" ] || exit 0
    sid="$(jget .session_id)"
    [ -n "$sid" ] || exit 0
    state="${XDG_RUNTIME_DIR:-/tmp}/claude-deliver-check"
    mkdir -p "$state" 2>/dev/null || exit 0
    key="$(printf '%s' "$text" | sha256sum | cut -c1-16)"
    seen="$state/$sid.denied"
    grep -qxF "$key" "$seen" 2>/dev/null && exit 0
    printf '%s\n' "$key" >> "$seen"
    jq -n --arg r "$(reason_for "$missing"), then ask the same question again." \
      '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $r}}'
    ;;
  stop)
    [ "$(jget .stop_hook_active)" = "true" ] && exit 0
    last="$(jget .last_assistant_message)"
    if [ -z "$last" ]; then
      last="$(jq -rs '[.[] | select(.type == "assistant")
                       | [.message.content[]? | select(.type == "text") | .text] | join("\n")
                       | select(length > 0)] | last // empty' "$transcript" 2>/dev/null)"
    fi
    missing="$(unsent "$(printf '%s' "$last" | scan_docs)")"
    [ -n "$missing" ] || exit 0
    jq -n --arg r "$(reason_for "$missing"). If a file is not meant to be read (e.g. a source file you only edited), say nothing and finish; this check will not block again this turn." \
      '{decision: "block", reason: $r}'
    ;;
esac
exit 0
