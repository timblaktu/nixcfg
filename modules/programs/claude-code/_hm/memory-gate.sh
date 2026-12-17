#!/usr/bin/env bash
# memory-gate.sh - PreToolUse Edit|MultiEdit|Write gate for the memory INDEX
# (MEMORY.md) of a Claude Code file-based memory store (plan 072 T4).
#
# Reads the tool-call JSON on stdin, computes the POST-write MEMORY.md text
# (Write = content; Edit/MultiEdit = old_string -> new_string applied to the
# current file, honoring replace_all) and refuses the write when it:
#   overwrite  is a whole-file Write onto an EXISTING MEMORY.md
#   budget     leaves the index over the byte/line budget AND larger than now
#              (a shrinking edit to an over-budget index is always allowed)
#   longline   introduces an index line over the char limit (pre-existing long
#              lines never block unrelated edits; shortening one is allowed)
#   planstatus introduces a per-plan status line (belongs in user-plans/NNN)
# Topic files (anything but MEMORY.md) are never blocked here.
#
# Contract with the Nix hook wrapper (hooks.nix memoryCurationHooks):
#   exit 2  BLOCK. stdout = the rule id (logged via gr_log), stderr = the
#           four-part WHAT/WHY/TO PROCEED NOW/TO AVOID IN FUTURE message.
#   exit 0  allow. ANY internal failure also ends in exit 0 (fail open): only
#           the explicit rules above may block.
# Env: MEMCHECK_SH (path to memcheck.sh), MEMCHECK_MAX_BYTES/LINES/CHARS
# (budgets, shared with memcheck.sh), MEMGATE_BLOCK_{OVERWRITE,BUDGET,LONGLINE,PLANSTATUS}
# (1 = rule on, default 1), CLAUDE_HOOKS_BYPASS (any value = allow everything).
set -u
export LC_ALL=C.UTF-8 2>/dev/null || true
[ -n "${CLAUDE_HOOKS_BYPASS:-}" ] && exit 0

max_bytes="${MEMCHECK_MAX_BYTES:-20480}"
max_lines="${MEMCHECK_MAX_LINES:-150}"
max_chars="${MEMCHECK_MAX_CHARS:-250}"
memcheck="${MEMCHECK_SH:-$(dirname -- "$0")/memcheck.sh}"
guide="See docs/claude-code-session-guardrails.md."

block() { # $1 rule id, $2 message
  printf '%s\n' "$1"
  printf '%s\n' "$2" >&2
  exit 2
}

input="$(cat)" || exit 0
tool="$(printf '%s' "$input" | jq -r '.tool_name // empty' 2>/dev/null)" || exit 0
fp="$(printf '%s' "$input" | jq -r '.tool_input.file_path // empty' 2>/dev/null)" || exit 0
case "$tool" in Edit | MultiEdit | Write) ;; *) exit 0 ;; esac
case "$fp" in
  */projects/*/memory/*.md | */shared-memory/*/*.md) ;;
  *) exit 0 ;;
esac
[ "${fp##*/}" = MEMORY.md ] || exit 0

# Rule: whole-file overwrite of an existing index.
if [ "$tool" = Write ] && [ -e "$fp" ] && [ "${MEMGATE_BLOCK_OVERWRITE:-1}" = 1 ]; then
  block overwrite "🚫 memoryCuration: whole-file Write onto an existing MEMORY.md. WHY: the memory store is shared across every worktree and account of this repo; a full overwrite silently drops lines another session added since you read it, while Edit's old_string match fails loudly instead (natural optimistic locking). TO PROCEED NOW: re-read MEMORY.md and make the change with Edit (one entry at a time); relaunch claude with CLAUDE_HOOKS_BYPASS=1 to override. TO AVOID IN FUTURE: only ever Edit the memory index; Write is for creating new topic files. $guide"
fi

tmp="$(mktemp -d 2>/dev/null)" || exit 0
trap 'rm -rf "$tmp"' EXIT
cur="$tmp/cur"
new="$tmp/new"
if [ -f "$fp" ]; then cat -- "$fp" > "$cur" 2>/dev/null || exit 0; else : > "$cur"; fi

# Post-write text. split/join is codepoint-safe (MEMORY.md is full of
# multibyte chars) and mirrors the Edit tool: replace_all=false replaces the
# first occurrence. A missing old_string means the tool call itself will fail,
# so we allow it (fail open) rather than guess.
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

export MEMCHECK_MAX_CHARS="$max_chars"
bash "$memcheck" --classify-index "$cur" > "$tmp/cur.tsv" 2>/dev/null || exit 0
bash "$memcheck" --classify-index "$new" > "$tmp/new.tsv" 2>/dev/null || exit 0

old_b=$(wc -c < "$cur" | tr -d ' ')
new_b=$(wc -c < "$new" | tr -d ' ')
old_l=$(wc -l < "$tmp/cur.tsv" | tr -d ' ')
new_l=$(wc -l < "$tmp/new.tsv" | tr -d ' ')

# Line-level diff on the classified TSVs. A line counts as INTRODUCED when its
# exact text is not in the old index (multiset), REMOVED vice versa. Output:
#   LONG  introduced_count introduced_chars removed_count removed_chars
#   PLAN  introduced_count removed_count
#   NEWLONG lineno chars          (each introduced long line)
#   NEWPLAN lineno text           (each introduced per-plan line)
diff_out="$(gawk -F'\t' '
  FNR == NR { t = $5; for (i = 6; i <= NF; i++) t = t "\t" $i
              OLD[t]++; OLONG[t] = $4; OPLAN[t] = $3; OCH[t] = $2; next }
  { t = $5; for (i = 6; i <= NF; i++) t = t "\t" $i
    NEWC[t]++
    if (NEWC[t] > OLD[t]) {
      if ($4 == 1) { il++; ic += $2; printf "NEWLONG\t%d\t%d\n", $1, $2 }
      if ($3 == 1) { ip++; printf "NEWPLAN\t%d\t%s\n", $1, substr(t, 1, 160) }
    }
  }
  END {
    for (t in OLD) {
      k = OLD[t] - NEWC[t]
      if (k > 0) { if (OLONG[t] == 1) { rl += k; rc += k * OCH[t] }; if (OPLAN[t] == 1) rp += k }
    }
    printf "LONG\t%d\t%d\t%d\t%d\n", il, ic, rl, rc
    printf "PLAN\t%d\t%d\n", ip, rp
  }' "$tmp/cur.tsv" "$tmp/new.tsv")" || exit 0

read -r _ il ic rl rc <<EOF
$(printf '%s\n' "$diff_out" | gawk -F'\t' '$1 == "LONG"')
EOF
read -r _ ip rp <<EOF
$(printf '%s\n' "$diff_out" | gawk -F'\t' '$1 == "PLAN"')
EOF

# Rule: per-plan status line introduced.
if [ "${MEMGATE_BLOCK_PLANSTATUS:-1}" = 1 ] && [ "${ip:-0}" -gt "${rp:-0}" ]; then
  lines="$(printf '%s\n' "$diff_out" | gawk -F'\t' '$1 == "NEWPLAN" { printf "  line %d: %s\n", $2, $3 }')"
  block planstatus "🚫 memoryCuration: this write adds a per-plan status line to MEMORY.md:
$lines
WHY: plan status (COMPLETE/DONE/LANDED/MERGED/NEXT/deployed) belongs in the plan file user-plans/NNN-*.md, which the resume hook and /next-task read; the index is one shared, size-capped file loaded into every session of every worktree, and status lines there go stale and crowd out durable lessons. TO PROCEED NOW: record the status in the plan file instead; if there is a durable, cross-plan lesson, index it as a one-liner WITHOUT the plan number + status word; relaunch claude with CLAUDE_HOOKS_BYPASS=1 to override. TO AVOID IN FUTURE: MEMORY.md holds only general feedback/reference/project constraints, never per-plan progress. $guide"
fi

# Rule: index line over the char limit introduced (or a long line grown).
if [ "${MEMGATE_BLOCK_LONGLINE:-1}" = 1 ] && [ "${il:-0}" -gt 0 ] \
   && { [ "$il" -gt "${rl:-0}" ] || [ "${ic:-0}" -gt "${rc:-0}" ]; }; then
  lines="$(printf '%s\n' "$diff_out" | gawk -F'\t' '$1 == "NEWLONG" { printf "  line %d: %d chars\n", $2, $3 }')"
  block longline "🚫 memoryCuration: this write puts an index line over ${max_chars} chars into MEMORY.md:
$lines
WHY: the index is a one-line-per-entry table of contents loaded in full every session; paragraphs there burn the shared size budget and hide the hook. Detail belongs in the topic file. TO PROCEED NOW: shorten the entry to '- [Title](slug.md) - short hook' (under ${max_chars} chars) and move the detail into slug.md; relaunch claude with CLAUDE_HOOKS_BYPASS=1 to override. TO AVOID IN FUTURE: write the one-liner from the start; never draft a paragraph in the index. $guide"
fi

# Rule: over budget AND growing.
if [ "${MEMGATE_BLOCK_BUDGET:-1}" = 1 ]; then
  over=""
  if [ "$new_b" -gt "$max_bytes" ] && [ "$new_b" -gt "$old_b" ]; then over="${new_b} bytes > ${max_bytes} budget"; fi
  if [ "$new_l" -gt "$max_lines" ] && [ "$new_l" -gt "$old_l" ]; then
    over="${over:+$over; }${new_l} lines > ${max_lines} budget"
  fi
  if [ -n "$over" ]; then
    cands="$(gawk -F'\t' '
      { t = $5; for (i = 6; i <= NF; i++) t = t "\t" $i; L[NR] = $2 "\t" $1 "\t" substr(t, 1, 70); if ($3 == 1) P[++np] = $1 "\t" substr(t, 1, 90) }
      END {
        n = 0; for (i in L) S[++n] = L[i]
        # sort by chars desc (numeric prefix)
        for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) { split(S[i], a, "\t"); split(S[j], b, "\t"); if (b[1] + 0 > a[1] + 0) { x = S[i]; S[i] = S[j]; S[j] = x } }
        print "  longest lines:"
        for (i = 1; i <= n && i <= 3; i++) { split(S[i], a, "\t"); printf "    line %d (%d chars): %s...\n", a[2], a[1], a[3] }
        if (np) { print "  per-plan status lines (demote to the plan file):"; for (i = 1; i <= np; i++) { split(P[i], a, "\t"); printf "    line %d: %s\n", a[1], a[2] } }
      }' "$tmp/new.tsv")"
    block budget "🚫 memoryCuration: this write grows MEMORY.md past its budget (${over}). Demotion candidates:
$cands
WHY: the harness loads the index in full every session and silently truncates past its read cap, so entries at the bottom stop reaching any session; the store is shared by every worktree and account of this repo. TO PROCEED NOW: first make room with Edits that DEMOTE or MERGE entries (drop completed/stale lines, move per-plan status to plan files, collapse paragraphs to one-liners; topic files stay on disk for on-demand recall), then add your entry; shrinking edits are always allowed. Relaunch claude with CLAUDE_HOOKS_BYPASS=1 to override. TO AVOID IN FUTURE: revise an existing entry instead of appending a new one; keep one short line per entry. $guide"
  fi
fi
exit 0
