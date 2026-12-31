# deliver-check.sh MODE - "deliver, don't point": catch a local doc the user
# was pointed at but never sent with SendUserFile. On the phone app a path, a
# file:// link or a browser window shows nothing; only SendUserFile does. And
# prose written right before a tool call reaches the user only as a one-line
# generated summary (terminal and phone), so a question must carry its own
# context: a Doc: line per doc, the doc's SendUserFile right before it.
#
#   MODE ask   PreToolUse hook (matcher AskUserQuestion). DENY the call once,
#              with reason codes, when its question text (questions[].question):
#                a  names a doc not sent with SendUserFile since the turn began
#                   (the last real user message) or since the last answered
#                   question in this turn, whichever is later;
#                b  depends on docs (named, or sent in that window) but has no
#                   "Doc:" line and no file:// link;
#                c  follows docs sent in that window, but the tool call right
#                   before it is not SendUserFile.
#              The same question (by content hash) is never denied twice, so
#              it cannot loop, and a re-ask of the same text always passes.
#   MODE stop  Stop hook. When the turn's final message points at an existing
#              local doc that this session never sent, block the stop ONCE
#              with the same instruction. Never blocks when stop_hook_active
#              is set (Claude Code sets it on the stop that follows a block).
#   MODE scan  Test helper: read text on stdin, print the doc paths found
#              (existing files only), one per line. With CWD set, bare file
#              names are resolved too (see resolve_bare).
#
# What counts as a doc: an absolute path (or a file:// URI of the three forms
# used here: file://wsl.localhost/<distro>/..., file://///wsl.localhost/...,
# file:///C:/...) ending in .md .html .htm .svg .png .jpg .jpeg .gif .pdf,
# that exists as a regular file and is not under /nix/store or a
# .session-state/ dir. In ask mode a bare name (decision.md) counts too when
# it resolves to such a file (see resolve_bare). "Sent" in stop mode means a
# SendUserFile tool_use anywhere in the session transcript listed that path.
#
# Every deny / stop block is appended to
# ${XDG_STATE_HOME:-~/.local/state}/claude-deliver-check/denies.log
# (ts, session, mode, codes, cwd, docs; tab-separated) for re-measurement.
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
    | while IFS= read -r p; do is_doc "$p" && printf '%s\n' "$p"; done \
    | sort -u
}

# An existing regular file outside the excluded trees. .session-state/
# (CONTINUE.md, inbox notes) is session plumbing the owner does not read;
# sending it only opens a browser tab.
is_doc() {
  case "$1" in /nix/store/* | */.session-state/*) return 1 ;; esac
  [ -f "$1" ]
}

# Nearest ancestor of $1 holding .git (dir or file), or nothing.
git_root() {
  d="$1"
  while [ -n "$d" ] && [ "$d" != "/" ]; do
    [ -e "$d/.git" ] && { printf '%s\n' "$d"; return; }
    d="${d%/*}"
  done
}

# Bare or relative doc names in stdin text (decision.md, user-plans/x.md),
# resolved against $1 (cwd), its git root, <either>/user-plans, then (bare
# names only) the basenames of the newline list $2 (files this session sent
# or wrote). First hit wins; unresolved names are dropped. Bare well-known
# rule/config names (CLAUDE.md, MEMORY.md, AGENTS.md, CONTINUE.md) are skipped.
resolve_bare() {
  [ -n "$1" ] || return 0
  rcwd="$1" known="${2:-}" rroot="$(git_root "$1")"
  grep -oE '(^|[][[:space:]`"'"'"'(<{,;*])[A-Za-z0-9._-][A-Za-z0-9._/-]*\.(md|html|htm|svg|png|jpg|jpeg|gif|pdf)\b' 2>/dev/null \
    | sed -E 's#^[^A-Za-z0-9._-]##' \
    | while IFS= read -r t; do
        # Well-known rule/config file names, written bare, name the KIND of
        # file ("the CLAUDE.md rule"), not a doc to deliver: resolving them
        # to the repo's copy false-denied asks. Given as a path, they count.
        case "$t" in CLAUDE.md | MEMORY.md | AGENTS.md | CONTINUE.md) continue ;; esac
        for c in "$rcwd/$t" "$rcwd/user-plans/$t" ${rroot:+"$rroot/$t" "$rroot/user-plans/$t"}; do
          is_doc "$c" && { printf '%s\n' "$c"; continue 2; }
        done
        case "$t" in */*) continue ;; esac
        printf '%s\n' "$known" | while IFS= read -r k; do
          [ "${k##*/}" = "$t" ] && is_doc "$k" && { printf '%s\n' "$k"; break; }
        done
      done
}

# Normalize a newline list of paths (relative to $1) to absolute, deduped.
norm() {
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    case "$p" in /*) ;; *) p="$1/$p" ;; esac
    realpath -ms -- "$p" 2>/dev/null
  done | sort -u
}

if [ "$mode" = "scan" ]; then
  text="$(cat)"
  { printf '%s' "$text" | scan_docs
    printf '%s' "$text" | resolve_bare "${CWD:-}" "${KNOWN:-}"; } | norm / 
  exit 0
fi

input="$(cat 2>/dev/null)" || exit 0
jget() { printf '%s' "$input" | jq -r "$1 // empty" 2>/dev/null; }

transcript="$(jget .transcript_path)"
[ -n "$transcript" ] && [ -r "$transcript" ] || exit 0
cwd="$(jget .cwd)"
[ -n "$cwd" ] || cwd="$PWD"
sid="$(jget .session_id)"

# Every deny / block, for T6-style re-measurement. Never fails the hook.
log_deny() { # MODE CODES DOCS
  ld="${XDG_STATE_HOME:-$HOME/.local/state}/claude-deliver-check"
  mkdir -p "$ld" 2>/dev/null || return 0
  printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$sid" "$1" "$2" "$cwd" \
    "$(printf '%s' "$3" | paste -sd ',' -)" >> "$ld/denies.log" 2>/dev/null || true
}

# Paths this session already sent (SendUserFile .files[], any position).
sent_paths() {
  jq -r 'select(.type == "assistant") | .message.content[]?
         | select(.type == "tool_use" and .name == "SendUserFile")
         | .input.files[]? // empty' "$transcript" 2>/dev/null | norm "$cwd"
}

# Docs in $1 (newline list) that are not in the newline list $2.
minus() {
  [ -n "$1" ] || return 0
  printf '%s\n' "$1" | grep -vxF -f <(printf '%s\n' "$2" '/dev/null') || true
}

list() { printf '%s' "$1" | paste -sd ',' - | sed 's/,/, /g'; }

reason_for() {
  printf 'DELIVER, DON'"'"'T POINT: you pointed the user at local file(s) never sent with SendUserFile: %s. The user may be on the phone app, where paths, file:// links and browser windows show nothing. Send each file the user should read with SendUserFile (display=render) now' "$(list "$1")"
}

case "$mode" in
  ask)
    qtext="$(printf '%s' "$input" | jq -r '[.tool_input.questions[]?.question // empty] | join("\n")' 2>/dev/null)"
    [ -n "$qtext" ] || qtext="$(printf '%s' "$input" | jq -r '.tool_input | tostring' 2>/dev/null)"
    # One pass over the transcript. Turn start = the last real user message
    # (text, not isMeta, no origin: stop-hook feedback, peer messages and task
    # notifications carry one of those). Window = tool calls after the later
    # of the turn start and the last ANSWERED question (a denied question's
    # result is an error, so it does not open a new window).
    summary="$(jq -cs --arg cur "$(jget .tool_use_id)" '
      def realuser: .type == "user" and (.isMeta != true) and (.origin == null)
        and (.message.content | if type == "string" then length > 0
             else any(.[]?; .type == "text") end);
      . as $all
      | ([$all | to_entries[] | select(.value | realuser) | .key] | last // -1) as $ts
      | [$all[$ts + 1:][] | select(.type == "assistant") | .message.content[]?
         | select(.type == "tool_use" and .id != $cur)] as $tus
      | ([$all[$ts + 1:][] | select(.type == "user") | .message.content[]?
          | select(type == "object" and .type == "tool_result")
          | {key: .tool_use_id, value: (.is_error == true)}] | from_entries) as $err
      | ([$tus | to_entries[] | select(.value.name == "AskUserQuestion"
          and $err[.value.id] == false) | .key] | last // -1) as $pa
      | { sent: [$tus[$pa + 1:][] | select(.name == "SendUserFile") | .input.files[]? | strings],
          prev: ($tus | last | .name // ""),
          known: [$all[] | select(.type == "assistant") | .message.content[]?
                  | select(.type == "tool_use") | (.input.files[]?, .input.file_path?)
                  | strings] | unique }' "$transcript" 2>/dev/null)" || exit 0
    [ -n "$summary" ] || exit 0
    known="$(printf '%s' "$summary" | jq -r '.known[]')"
    sentwin="$(printf '%s' "$summary" | jq -r '.sent[]' | norm "$cwd")"
    prev="$(printf '%s' "$summary" | jq -r '.prev')"
    refs="$({ printf '%s' "$qtext" | scan_docs
              printf '%s' "$qtext" | resolve_bare "$cwd" "$known"; } | norm "$cwd")"
    missing="$(minus "$refs" "$sentwin")"
    codes="" why=""
    if [ -n "$missing" ]; then
      codes="${codes}a"
      why="${why} [a] Not sent with SendUserFile since the turn began or the last answered question: $(list "$missing"). The user may be on the phone app, where paths, file:// links and browser windows show nothing; send each doc (display=render), even if it went out earlier. A SendUserFile in the same parallel batch as the question does not count (the two run at once, so the card can land after the question): send in its own call, wait for its result, then ask."
    fi
    if [ -n "$refs$sentwin" ] && ! printf '%s' "$qtext" | grep -qE '(^|[[:space:]])Doc:|file://'; then
      codes="${codes}b"
      why="${why} [b] The question text has no 'Doc: <Edge tab title> - <file:// link>' line for the doc(s) it depends on. Prose before a tool call reaches the user only as a one-line summary, so the question text must carry the context: line 1 = the decision, then a short recap, then one Doc: line per doc."
    fi
    if [ -n "$sentwin" ] && [ "$prev" != "SendUserFile" ]; then
      codes="${codes}c"
      why="${why} [c] The call right before the question was ${prev:-none}, not SendUserFile. Make the doc's SendUserFile the call immediately before the question; housekeeping goes before the send."
    fi
    [ -n "$codes" ] || exit 0
    [ -n "$sid" ] || exit 0
    state="${XDG_RUNTIME_DIR:-/tmp}/claude-deliver-check"
    mkdir -p "$state" 2>/dev/null || exit 0
    key="$(printf '%s' "$qtext" | sha256sum | cut -c1-16)"
    seen="$state/$sid.denied"
    grep -qxF "$key" "$seen" 2>/dev/null && exit 0
    printf '%s\n' "$key" >> "$seen"
    log_deny ask "$codes" "$refs"
    jq -n --arg r "QUESTION CONTEXT CHECK ($codes):$why Fix this, then ask again. If a named file is not meant for the user to read, ask the same question again unchanged; it will not be denied twice." \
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
    missing="$(minus "$(printf '%s' "$last" | scan_docs | norm /)" "$(sent_paths)")"
    [ -n "$missing" ] || exit 0
    log_deny stop s "$missing"
    jq -n --arg r "$(reason_for "$missing"). If a file is not meant to be read (e.g. a source file you only edited), say nothing and finish; this check will not block again this turn." \
      '{decision: "block", reason: $r}'
    ;;
esac
exit 0
