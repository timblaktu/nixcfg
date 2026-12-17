#!/usr/bin/env bash
# memory-sessionstart.sh - SessionStart memory-index health warning (plan 072
# T4). Same shape as disk-warn-hook.sh: silent when healthy, otherwise ONE line
# of SessionStart hookSpecificOutput.additionalContext; never blocks.
#
# Resolves the current repo's memory store the way Claude Code (and
# memory-share.sh's _cc_memory_key) does: git-common-dir of the session cwd ->
# its parent -> '/' replaced by '-' = <key>; store =
# $CLAUDE_CONFIG_DIR/projects/<key>/memory (a symlink into shared-memory/ when
# plan-064 sharing is active). Runs memcheck.sh --json on it and warns when the
# index is over its byte/line budget or has index lines over the char limit.
# Env: MEMCHECK_SH, MEMCHECK_MAX_BYTES/LINES/CHARS.
set -u
export LC_ALL=C.UTF-8 2>/dev/null || true

memcheck="${MEMCHECK_SH:-$(dirname -- "$0")/memcheck.sh}"

input="$(cat 2>/dev/null)" || input=""
cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null)" || cwd=""
[ -n "$cwd" ] || cwd="$PWD"

if root="$(git -C "$cwd" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
  root="$(dirname -- "$root")"
else
  root="$(cd "$cwd" 2>/dev/null && pwd -P)" || exit 0
fi
key="$(printf '%s' "$root" | tr '/' '-')"
store="${MEMCHECK_STORE:-${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/$key/memory}"

# Plan 072 T14: one startupContext line with the always-loaded total vs budget
# (shown at every start, even when under budget, so growth is visible).
# MEMCHECK_STARTUP_LINE=0 turns it off.
startup=""
if [ "${MEMCHECK_STARTUP_LINE:-1}" = 1 ]; then
  startup="$(bash "$memcheck" --json --startup "$cwd" 2>/dev/null | jq -r '
    def kb: (. / 1024 * 10 | floor) / 10 | tostring;
    [ .groups | to_entries[] | select(.value.over and (.key != "plan") and (.key != "handoff"))
      | "\(.key) \(.value.bytes | kb)/\(.value.budget | kb) KB" ] as $over
    | .groups.handoff as $h
    | "startupContext: always-loaded files \(.total.bytes | kb) KB (~\(.total.tokens / 1000 | floor)k tok) / \(.total.budget | kb) KB budget"
      + (if ($over | length) > 0 then " - over: " + ($over | join(", ")) else " - all within budget" end)
      + (if $h.over then "; continuation note (CONTINUE.md) \($h.bytes | kb)/\($h.budget | kb) KB (distill it)" else "" end)
      + ". Run claude-memcheck --startup for the per-file report; move non-must-fire content to Tier 2 (path-scoped rule, skill, memory topic file)."
    ' 2>/dev/null)" || startup=""
fi

msg=""
if [ -f "$store/MEMORY.md" ] && res="$(bash "$memcheck" --json -- "$store" 2>/dev/null)"; then
msg="$(printf '%s' "$res" | jq -r '
  if .over_budget or (.long_lines | length) > 0 then
    "memoryCuration: this repo'"'"'s memory index (MEMORY.md) needs curation: "
    + "\(.index.bytes) bytes / \(.index.max_bytes) budget, \(.index.lines) lines / \(.index.max_lines) budget"
    + (if .over_budget then " (OVER BUDGET)" else "" end)
    + "; \(.long_lines | length) index lines over \(.index.max_chars) chars"
    + "; \(.plan_status_lines | length) per-plan status lines. "
    + (if .over_budget then "Index growth is blocked until it is back under budget, so demote/merge entries before adding any. "
       else "New over-long index lines are blocked; collapse existing paragraphs to one-liners when you touch them. " end)
    + "Run /memcheck for the report, /cleanmemory to curate."
  else empty end' 2>/dev/null)" || msg=""
fi

ctx="$(printf '%s\n%s' "$startup" "$msg" | gawk 'NF')"
[ -n "$ctx" ] || exit 0
jq -n --arg ctx "$ctx" '{hookSpecificOutput:{hookEventName:"SessionStart",additionalContext:$ctx}}'
exit 0
