#!/usr/bin/env bash
# memory-warn.sh - PostToolUse Write advisory for NEW memory topic files
# (plan 072 T4). Never blocks: it can only add one block of
# hookSpecificOutput.additionalContext for the model.
#
# When a Write CREATES a topic file in a memory store (not MEMORY.md), it asks
# memcheck.sh --topic for:
#   near-duplicates  existing topic files sharing >= 2 rare keywords
#                    -> "candidate overlaps: X, Y. Revise one of those instead,
#                        or say why this is new"
#   orphan           not yet indexed in MEMORY.md nor [[linked]] from another
#                    topic file -> reminder to add the index line / link
# All analysis lives in memcheck.sh (single engine); this script only formats.
# Env: MEMCHECK_SH, MEMWARN_DUPLICATES (1/0, default 1), MEMWARN_ORPHANS (1/0,
# default 1). Any internal failure exits 0 silently.
set -u
export LC_ALL=C.UTF-8 2>/dev/null || true

memcheck="${MEMCHECK_SH:-$(dirname -- "$0")/memcheck.sh}"
want_dup="${MEMWARN_DUPLICATES:-1}"
want_orph="${MEMWARN_ORPHANS:-1}"

input="$(cat)" || exit 0
tool="$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)" || exit 0
[ "$tool" = Write ] || exit 0
fp="$(printf '%s' "$input" | jq -r '.tool_input.file_path // empty' 2>/dev/null)" || exit 0
case "$fp" in
  */projects/*/memory/*.md | */shared-memory/*/*.md) ;;
  *) exit 0 ;;
esac
base="${fp##*/}"
[ "$base" = MEMORY.md ] && exit 0
# Only freshly CREATED files (tool_response.type == "create"); an overwrite of
# an existing topic file is a revision, which is exactly what we want.
kind="$(printf '%s' "$input" | jq -r '.tool_response.type // "create"' 2>/dev/null)" || exit 0
[ "$kind" = create ] || exit 0
[ -f "$fp" ] || exit 0

dir="${fp%/*}"
slug="${base%.md}"
res="$(bash "$memcheck" --json --topic "$slug" -- "$dir" 2>/dev/null)" || exit 0

msg="$(printf '%s' "$res" | jq -r --arg want_dup "$want_dup" --arg want_orph "$want_orph" --arg slug "$slug" '
  [ (if $want_dup == "1" and (.overlaps | length) > 0 then
       "memoryCuration: new memory file \($slug).md - candidate overlaps: "
       + (.overlaps[:5] | map(.file + " (" + (.shared | join(", ")) + ")") | join("; "))
       + ". Revise one of those instead (delete this new file), or say in one line why this is new."
     else empty end),
    (if $want_orph == "1" and .orphan == true then
       "memoryCuration: \($slug).md is not yet reachable: add a one-line entry to MEMORY.md (- [Title](\($slug).md) - short hook, under the char limit) or a [[\($slug)]] link from a related topic file, or it becomes an orphan no session loads."
     else empty end)
  ] | join("\n")' 2>/dev/null)" || exit 0

[ -n "$msg" ] || exit 0
jq -n --arg ctx "$msg" '{hookSpecificOutput:{hookEventName:"PostToolUse",additionalContext:$ctx}}'
exit 0
