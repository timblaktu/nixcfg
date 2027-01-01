# open-local.sh MODE - open files sent with SendUserFile on THIS machine too.
#
# SendUserFile reaches the phone app / claude.ai, but on a desktop host the
# owner also wants the doc in front of them on the PC. Leaving that to the
# model failed (2026-12: only 42% of sent docs were also opened in Edge), so
# this PostToolUse hook (matcher SendUserFile) does it deterministically with
# the platform recipe:
#
#   WSL            edge-focus PATH   (find-or-open, one Edge tab; quiet: flashes
#                                     the taskbar instead of stealing focus)
#   macOS          open PATH         (default viewer)
#   Linux desktop  xdg-open PATH     (DISPLAY or WAYLAND_DISPLAY set)
#   anything else  nothing           (headless, ssh, Termux, web sessions)
#
#   MODE hook    PostToolUse hook. Reads the hook JSON on stdin. Opens each
#                file in tool_input.files[] that exists, has a viewable type
#                (.md .html .htm .svg .png .jpg .jpeg .gif .pdf) and was not
#                sent with display "attach" (= a file to save, not to view).
#                Openers run in the background; the hook waits up to
#                CLAUDE_OPEN_LOCAL_WAIT seconds (default 15) and reports each
#                result to the session as additionalContext.
#   MODE detect  Print the opener command that would be used (empty = none).
#
# Knobs: CLAUDE_OPEN_LOCAL=0 disables it. CLAUDE_OPEN_LOCAL_CMD overrides the
# opener (a command name or path; called with the file as its one argument).
# Skipped under the unattended burndown driver (CLAUDE_BURNDOWN=1).
# Every error path exits 0 with no output.
#
# Env from the Nix wrapper: PATH (jq, coreutils).

set -u
mode="${1:-}"
# Early exit that still drains the hook JSON, so the writer never sees EPIPE.
bail() {
  [ "$mode" = "hook" ] && cat > /dev/null 2>&1
  exit 0
}
[ "${CLAUDE_OPEN_LOCAL:-1}" = "0" ] && bail
[ "${CLAUDE_BURNDOWN:-}" = "1" ] && bail

is_wsl() {
  [ -n "${WSL_DISTRO_NAME:-}" ] || [ -n "${WSL_DISTRO:-}" ] || [ -e /proc/sys/fs/binfmt_misc/WSLInterop ]
}

detect_opener() {
  if [ -n "${CLAUDE_OPEN_LOCAL_CMD:-}" ]; then
    printf '%s\n' "$CLAUDE_OPEN_LOCAL_CMD"
  elif is_wsl; then
    command -v edge-focus 2>/dev/null || true
  elif [ "$(uname -s 2>/dev/null)" = "Darwin" ]; then
    command -v open 2>/dev/null || true
  elif [ -n "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
    command -v xdg-open 2>/dev/null || true
  fi
}

opener="$(detect_opener)"
if [ "$mode" = "detect" ]; then
  [ -n "$opener" ] && printf '%s\n' "$opener"
  exit 0
fi
[ "$mode" = "hook" ] || exit 0
[ -n "$opener" ] || bail

input="$(cat 2>/dev/null)" || exit 0
jget() { printf '%s' "$input" | jq -r "$1" 2>/dev/null; }

[ "$(jget '.tool_input.display // empty')" = "attach" ] && exit 0
cwd="$(jget '.cwd // empty')"
[ -n "$cwd" ] || cwd="$PWD"

work="$(mktemp -d 2>/dev/null)" || exit 0
n=0
while IFS= read -r f; do
  [ -n "$f" ] || continue
  case "$f" in /*) ;; *) f="$cwd/$f" ;; esac
  case "$f" in
    *.md | *.html | *.htm | *.svg | *.png | *.jpg | *.jpeg | *.gif | *.pdf) ;;
    *) continue ;;
  esac
  [ -f "$f" ] || continue
  n=$((n + 1))
  printf '%s\n' "$f" > "$work/$n.path"
  # Background, with NO fd on the hook's stdout/stderr pipes, so the hook can
  # return (and Claude Code stop reading) while a slow opener still runs.
  # EDGE_FOCUS_QUIET=1: a hook open must not steal focus while the owner works
  # (edge-focus flashes the taskbar instead); other openers ignore it.
  ( EDGE_FOCUS_QUIET=1 "$opener" "$f" > "$work/$n.out" 2>&1 < /dev/null; printf '%s\n' "$?" > "$work/$n.rc" ) \
    > /dev/null 2>&1 < /dev/null &
done <<EOF
$(jget '.tool_input.files[]? // empty')
EOF
[ "$n" -gt 0 ] || { rm -rf "$work"; exit 0; }

# Wait for every opener, at most CLAUDE_OPEN_LOCAL_WAIT seconds.
deadline=$(( $(date +%s) + ${CLAUDE_OPEN_LOCAL_WAIT:-15} ))
while :; do
  done_n=0
  for i in $(seq 1 "$n"); do [ -e "$work/$i.rc" ] && done_n=$((done_n + 1)); done
  [ "$done_n" -ge "$n" ] && break
  [ "$(date +%s)" -ge "$deadline" ] && break
  sleep 0.2
done

msg="Opened locally with $(basename "$opener") (PostToolUse hook; no need to open these yourself):"
for i in $(seq 1 "$n"); do
  p="$(cat "$work/$i.path")"
  if [ -e "$work/$i.rc" ]; then
    rc="$(cat "$work/$i.rc")"
    last="$(tail -n 1 "$work/$i.out" 2>/dev/null | tr -d '\r' | cut -c1-200)"
    if [ "$rc" = "0" ]; then
      msg="$msg
- $p: ${last:-ok}"
    else
      msg="$msg
- $p: FAILED (exit $rc) ${last}"
    fi
  else
    # Not a failure: a cold open (no Edge tab for this file yet) routinely
    # takes ~20s, longer than the wait. The opener keeps running and the tab
    # does appear, so say so plainly rather than inviting a retry.
    msg="$msg
- $p: opening in background (no result within ${CLAUDE_OPEN_LOCAL_WAIT:-15}s; a first open of a file can take ~20s - normal, no action needed, do not reopen)"
  fi
done
# Openers still running keep writing into $work; leave it for the OS temp
# cleanup in that case, remove it otherwise.
[ "$(ls "$work"/*.rc 2>/dev/null | wc -l)" -ge "$n" ] && rm -rf "$work"

jq -n --arg c "$msg" '{hookSpecificOutput: {hookEventName: "PostToolUse", additionalContext: $c}}'
exit 0
