#!/usr/bin/env bash
# tier1-budget-warn.sh - PreToolUse Edit|MultiEdit|Write WARNING (never blocks)
# when an edit grows an always-loaded (Tier 1) context file and leaves its
# group over the startup budget (plan 072 T14 step 3).
#
# Tier 1 groups and budgets come from memcheck.sh (--tier1-group, the
# MEMCHECK_BUDGET_*_KB env): global (the generated CLAUDE.md or its template
# source), project (CLAUDE.md / .claude/CLAUDE.md / CLAUDE.local.md, summed per
# directory), rules (.claude/rules/**/*.md without `paths:`, summed per rules
# dir), memory (MEMORY.md; its hard 20 KB block is memory-gate.sh's job).
# An edit that shrinks the file, or adds `paths:` to a rule (making it Tier 2),
# is always silent.
#
# Plan files (*/user-plans/NNN-*.md, never *-archive.md): WARN when the edit
# raises plan-archive.sh's shape excess (bytes over the row / banner / open
# task block budgets), whatever the file size (plan 072 T14 step 4).
#
# Output: PreToolUse JSON with additionalContext (the tool call proceeds), or
# nothing. Any internal failure exits 0 silently. CLAUDE_HOOKS_BYPASS = silent.
set -u
export LC_ALL=C.UTF-8 2>/dev/null || true
[ -n "${CLAUDE_HOOKS_BYPASS:-}" ] && exit 0
memcheck="${MEMCHECK_SH:-$(dirname -- "$0")/memcheck.sh}"

input="$(cat)" || exit 0
tool="$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)" || exit 0
fp="$(printf '%s' "$input" | jq -r '.tool_input.file_path // empty' 2>/dev/null)" || exit 0
case "$tool" in Edit | MultiEdit | Write) ;; *) exit 0 ;; esac
case "$fp" in
  *.md) ;;
  *) exit 0 ;;
esac
# Plan files (user-plans/NNN-*.md, not their -archive.md) get the lean-shape
# check instead of a Tier 1 group (plan 072 T14 step 4).
group=""
case "$fp" in
  *-archive.md) ;;
  */user-plans/[0-9]*.md) group=plan ;;
esac
if [ "$group" != plan ]; then
  group="$(bash "$memcheck" --tier1-group "$fp" 2>/dev/null)" || exit 0
fi
# A rule file that does not exist yet has no frontmatter to test: classify it
# on the new content below.
case "$fp" in */.claude/rules/*.md) group=rules ;; esac
[ -n "$group" ] || exit 0

tmp="$(mktemp -d 2>/dev/null)" || exit 0
trap 'rm -rf "$tmp"' EXIT
cur="$tmp/cur"
new="$tmp/new.md"
if [ -f "$fp" ]; then cat -- "$fp" > "$cur" 2>/dev/null || exit 0; else : > "$cur"; fi
# Same post-write computation as memory-gate.sh (first occurrence unless
# replace_all; a missing old_string fails the tool call itself, so stay quiet).
printf '%s' "$input" | jq -j --rawfile cur "$cur" '
  def rep($s; $o; $n; $all):
    if $o == "" then (if $s == "" then $n else error("empty old_string") end)
    else ($s | split($o)) as $p
      | if ($p | length) < 2 then error("old_string not found")
        elif $all then $p | join($n)
        else $p[0] + $n + ($p[1:] | join($o)) end
    end;
  .tool_name as $t | .tool_input as $i
  | if $t == "Write" then ($i.content // "")
    elif $t == "Edit" then rep($cur; $i.old_string // ""; $i.new_string // ""; ($i.replace_all // false))
    else reduce ($i.edits // [])[] as $e ($cur;
           rep(.; $e.old_string // ""; $e.new_string // ""; ($e.replace_all // false)))
    end' > "$new" 2>/dev/null || exit 0

if [ "$group" = plan ]; then
  pa="${PLAN_ARCHIVE:-$(dirname -- "$0")/plan-archive.sh}"
  [ -r "$pa" ] || exit 0
  ox="$(bash "$pa" shape "$cur" --excess 2>/dev/null)" || exit 0
  nx="$(bash "$pa" shape "$new" --excess 2>/dev/null)" || exit 0
  [ -n "$nx" ] && [ "${nx:-0}" -gt "${ox:-0}" ] || exit 0
  items="$(bash "$pa" shape "$new" 2>/dev/null | sed 's/^SHAPE: //' | head -n 5 | paste -sd ';' -)"
  msg="WARN planShape: this edit makes ${fp##*/} less lean (bytes over the shape budgets $ox -> $nx). Lean shape: table row = ID, short title, type, deps, status (<= ${PLAN_ROW_CHARS:-400} chars; progress notes go in the task block); banner = current state only, revised in place (<= ${PLAN_BANNER_KB:-4} KB); open task block = current state + DoD + remaining (<= ${PLAN_TASK_BLOCK_KB:-6} KB); history goes to the plan archive (claude-closeout archive). Proceeding is fine; /closesess reshapes. Now: $items"
  jq -n --arg ctx "$msg" '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$ctx}}'
  exit 0
fi

old_b=$(wc -c < "$cur" | tr -d ' ')
new_b=$(wc -c < "$new" | tr -d ' ')
[ "$new_b" -gt "$old_b" ] || exit 0

if [ "$group" = rules ]; then
  # The new content decides: a `paths:` frontmatter makes the rule Tier 2.
  mkdir -p "$tmp/x/.claude/rules" && cp -- "$new" "$tmp/x/.claude/rules/new.md" || exit 0
  [ -n "$(bash "$memcheck" --tier1-group "$tmp/x/.claude/rules/new.md" 2>/dev/null)" ] || exit 0
fi

case "$group" in
  global) kb="${MEMCHECK_BUDGET_GLOBAL_KB:-14}" ;;
  project) kb="${MEMCHECK_BUDGET_PROJECT_KB:-10}" ;;
  rules) kb="${MEMCHECK_BUDGET_RULES_KB:-4}" ;;
  memory) kb="${MEMCHECK_BUDGET_MEMORY_KB:-10}" ;;
  *) exit 0 ;;
esac
budget=$((kb * 1024))

# Group total after the edit: siblings that load together with this file.
others=0
shopt -s globstar nullglob
case "$group" in
  project)
    d="$(dirname -- "$fp")"
    case "$d" in */.claude) d="${d%/.claude}" ;; esac
    for f in "$d/CLAUDE.md" "$d/.claude/CLAUDE.md" "$d/CLAUDE.local.md"; do
      [ "$f" = "$fp" ] && continue
      [ -f "$f" ] && others=$((others + $(wc -c < "$f" | tr -d ' ')))
    done ;;
  rules)
    rdir="${fp%%/.claude/rules/*}/.claude/rules"
    for f in "$rdir"/**/*.md; do
      [ "$f" = "$fp" ] && continue
      [ -n "$(bash "$memcheck" --tier1-group "$f" 2>/dev/null)" ] || continue
      others=$((others + $(wc -c < "$f" | tr -d ' ')))
    done ;;
esac
shopt -u globstar nullglob
total=$((others + new_b))
[ "$total" -gt "$budget" ] || exit 0

kbs() { gawk -v b="$1" 'BEGIN { printf "%.1f", b / 1024 }'; }
case "$group" in
  global) home="a skill or a doc the hooks point at (the global template is loaded in EVERY session of every repo)" ;;
  project) home="a path-scoped .claude/rules/<topic>.md with a paths: frontmatter, a nested CLAUDE.md in the subdirectory it is about, or a skill" ;;
  rules) home="this rule file with a paths: frontmatter so it loads only when matching files are touched" ;;
  memory) home="the topic file (keep the index line to one short hook)" ;;
esac
msg="WARN startupBudget ($group): this edit grows ${fp##*/} by $((new_b - old_b)) bytes and leaves the always-loaded $group group at $(kbs "$total") KB, over its $(kbs "$budget") KB budget. Every session pays for this at startup (~$((total * 100 / 235 / 1000))k tokens for the group). Unless the content must fire with NO trigger (safety, git, delivery, never-do-X), put it in Tier 2 instead: $home. Proceeding is fine when it is a must-fire rule; then trim something else in the group. Report: claude-memcheck --startup."
jq -n --arg ctx "$msg" '{hookSpecificOutput:{hookEventName:"PreToolUse",additionalContext:$ctx}}'
exit 0
