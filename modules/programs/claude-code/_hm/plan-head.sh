#!/usr/bin/env bash
# plan-head.sh - print the bounded "head" of a user-plan: what a session needs to
# pick and run the next task, without reading the whole (often 100-230 KB) file.
#
# Usage: plan-head.sh PLAN.md [MAX_BYTES]
#
# Prints, in file order:
#   1. the preamble before the first "## " heading
#   2. the ACTIVE FOCUS / RESUME SCOPE banner (or the first section whose heading
#      says "read first" / "current state"), capped: banners grow newest-first,
#      so the cap keeps the current state and drops the oldest entries
#   3. the progress table rows (lines with TASK:); COMPLETE rows cut to 160 chars,
#      open rows to 1200
#   4. constraint / rollout sections (heading matches constraint|rollout), capped
#   5. the full block of every NOT-COMPLETE task (heading starts with its ID), capped
#   6. an OUTLINE of every heading with its line range, so anything else is one
#      Read with offset/limit away
# Every cut says "[... N bytes cut; Read lines A-B]". Total output is capped at
# MAX_BYTES (default 40000). Read-only.
set -u
export LC_ALL=C.UTF-8 2>/dev/null || true
plan="${1:-}"
max="${2:-40000}"
[ -n "$plan" ] && [ -r "$plan" ] || { printf 'plan-head: cannot read plan %s\n' "$plan" >&2; exit 2; }

gawk -v MAX="$max" -v PLAN="$plan" '
function idof(s,   t) {               # first word of a table cell / heading, normalized
  gsub(/[*`]/, "", s); sub(/^[ \t]+/, "", s); sub(/^Task[ \t]+/, "", s)
  t = s; sub(/[ \t:,(].*/, "", t); sub(/[-.]+$/, "", t)
  return t
}
function cut(s, n, a, b) {
  if (length(s) <= n) return s
  return substr(s, 1, n) sprintf(" [... %d chars cut; Read line %d]", length(s) - n, a)
}
function emit(s) { if (outlen + length(s) + 1 > MAXB) { trunc = 1; return }; print s; outlen += length(s) + 1 }
{ L[NR] = $0 }
/^#{1,4} / {
  nh++; H[nh] = NR; lvl = $0; sub(/[^#].*/, "", lvl); HL[nh] = length(lvl)
}
/^\|/ && /TASK:/ {
  split($0, c, "|"); id = idof(c[2])
  if (id != "" && length(id) <= 16) { st = ($0 ~ /TASK:COMPLETE/) ? "C" : "O"; if (!(id in S) || st == "O") S[id] = st }
}
END {
  # section end line for each heading (next heading of same or higher level)
  for (i = 1; i <= nh; i++) { E[i] = NR; for (j = i + 1; j <= nh; j++) if (HL[j] <= HL[i]) { E[i] = H[j] - 1; break } }
  # reserve room for the outline so it always prints
  ores = 200; for (i = 1; i <= nh; i++) ores += (length(L[H[i]]) > 110 ? 110 : length(L[H[i]])) + 20
  MAXB = MAX - ores; if (MAXB < 4000) MAXB = 4000
  first2 = 0; for (i = 1; i <= nh; i++) if (HL[i] <= 2) { first2 = H[i]; break }
  pre = first2 ? first2 - 1 : NR; if (pre > 40) pre = 40
  emit("# PLAN HEAD of " PLAN " (" NR " lines; bounded extract by claude-closeout plan-head)")
  for (n = 1; n <= pre; n++) emit(L[n])
  # banner
  for (i = 1; i <= nh; i++) if (tolower(L[H[i]]) ~ /active focus|resume scope|read (this )?first|current state/) { ban = i; break }
  if (ban) {
    budget = 6000; used = 0
    for (n = H[ban]; n <= E[ban]; n++) {
      if (used + length(L[n]) > budget) { emit(sprintf("[... banner cut: %d more lines (oldest entries); Read lines %d-%d]", E[ban] - n + 1, n, E[ban])); break }
      emit(cut(L[n], 2500, n)); used += length(L[n]) + 1
    }
    done[ban] = 1
  }
  # progress table rows
  emit(""); emit("## PROGRESS TABLE (TASK: rows; COMPLETE rows abbreviated)")
  for (n = 1; n <= NR; n++) if (L[n] ~ /^\|/ && (L[n] ~ /TASK:/ || L[n] ~ /^\| *(ID|Task|#) *\|/)) {
    if (L[n] ~ /TASK:COMPLETE/) emit(cut(L[n], 160, n)); else emit(cut(L[n], 1200, n))
  }
  # constraints / rollout
  for (i = 1; i <= nh; i++) if (!done[i] && tolower(L[H[i]]) ~ /constraint|rollout|frontier|next (actions|steps)/) {
    emit(""); used = 0
    for (n = H[i]; n <= E[i]; n++) { if (used > 3000) { emit(sprintf("[... cut; Read lines %d-%d]", n, E[i])); break }; emit(cut(L[n], 1200, n)); used += length(L[n]) + 1 }
    done[i] = 1
  }
  # open task blocks
  for (i = 1; i <= nh; i++) {
    if (done[i]) continue
    h = L[H[i]]; sub(/^#+[ \t]+/, "", h); id = idof(h)
    if (!(id in S) || S[id] != "O") continue
    emit(""); used = 0
    for (n = H[i]; n <= E[i]; n++) { if (used > 12000) { emit(sprintf("[... task block cut; Read lines %d-%d]", n, E[i])); break }; emit(cut(L[n], 3000, n)); used += length(L[n]) + 1 }
    done[i] = 1
  }
  # outline
  if (trunc) print sprintf("[plan-head: body cap reached (%d bytes); use the OUTLINE line ranges with Read offset/limit]", MAXB)
  print ""; print "## OUTLINE (every heading, line range; * = printed above)"
  for (i = 1; i <= nh; i++) print(sprintf("%s L%d-%d %s", done[i] ? "*" : " ", H[i], E[i], substr(L[H[i]], 1, 110)))
}' "$plan"
