#!/usr/bin/env bash
# plan-archive.sh - keep a user-plan lean: move history out of it, and report
# where it breaks the lean shape.
#
# Usage:
#   plan-archive.sh archive PLAN.md [--dry-run]
#   plan-archive.sh shape PLAN.md [--excess]
#
# archive: mechanical, deterministic moves only (never rewrites text, never
#   touches table rows):
#   1. every FINISHED task block (a heading whose first word is a task ID whose
#      progress-table row is TASK:COMPLETE; the block runs to the next heading
#      of the same or higher level) is appended verbatim to the sibling archive
#      <plan-basename>-archive.md and replaced in the plan by its heading plus
#      one "Detail moved to [archive](...)" line, so IDs, links and plan-head
#      keep working. Already-stubbed blocks are skipped (idempotent).
#   2. dated journal paragraphs in the ACTIVE FOCUS / RESUME SCOPE banner
#      (a paragraph whose first line starts with **>>> SESSION, **SESSION,
#      **(prior) SESSION, **>>> UPDATE <date>, **UPDATE <date>, **[HISTORY]
#      or **[SUPERSEDED),
#      except the FIRST (newest) one, are appended to the archive. Standing
#      notices, objectives and "resume here" paragraphs stay.
#   Prints before/after bytes. --dry-run prints the same and writes nothing.
#
# shape: reports, one line each, where the plan breaks the lean shape
#   (budgets from env, defaults in brackets):
#     open table row longer than PLAN_ROW_CHARS [400]
#     banner section larger than PLAN_BANNER_KB [4]
#     open task block larger than PLAN_TASK_BLOCK_KB [6]
#     finished task blocks still inline (run archive)
#   Exit 1 when anything is reported. --excess prints only one number: bytes
#   over budget summed over rows, banner and open blocks (the PreToolUse
#   advisory compares it before/after an edit).
set -u
export LC_ALL=C.UTF-8 2>/dev/null || true

mode="${1:-}"; plan="${2:-}"; opt="${3:-}"
case "$mode" in archive | shape) ;; *) sed -n '2,31p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2 ;; esac
[ -n "$plan" ] && [ -r "$plan" ] || { printf 'plan-archive: cannot read plan %s\n' "$plan" >&2; exit 2; }

row_chars="${PLAN_ROW_CHARS:-400}"
banner_b=$(( ${PLAN_BANNER_KB:-4} * 1024 ))
block_b=$(( ${PLAN_TASK_BLOCK_KB:-6} * 1024 ))

# Shared parse: headings, section ends, task IDs and their table status.
# shellcheck disable=SC2016 # gawk program, not shell
parse_awk='
function idof(s,   t) {
  gsub(/[*`]/, "", s); sub(/^[ \t]+/, "", s); sub(/^Task[ \t]+/, "", s)
  t = s; sub(/[ \t:,(].*/, "", t); sub(/[-.]+$/, "", t)
  return t
}
{ L[NR] = $0; B[NR] = length($0) + 1 }
/^#{1,4} / { nh++; H[nh] = NR; lvl = $0; sub(/[^#].*/, "", lvl); HL[nh] = length(lvl) }
/^\|/ && /TASK:/ {
  split($0, c, "|"); id = idof(c[2])
  if (id != "" && length(id) <= 16) {
    s = $0; st = ""
    while (match(s, /TASK:[A-Z_]+/)) { st = substr(s, RSTART + 5, RLENGTH - 5); s = substr(s, RSTART + RLENGTH) }
    S[id] = (st == "COMPLETE") ? "C" : "O"; ROW[NR] = id
  }
}
function setup(   i, j, h) {
  for (i = 1; i <= nh; i++) {
    E[i] = NR; for (j = i + 1; j <= nh; j++) if (HL[j] <= HL[i]) { E[i] = H[j] - 1; break }
    h = L[H[i]]; sub(/^#+[ \t]+/, "", h); HID[i] = idof(h)
  }
  ban = 0
  for (i = 1; i <= nh; i++) if (tolower(L[H[i]]) ~ /active focus|resume scope/) { ban = i; break }
}
function bytes(a, b,   n, t) { t = 0; for (n = a; n <= b; n++) t += B[n]; return t }
function stubbed(i,   n, body) {   # block body is only our stub line (and blanks)
  body = 0
  for (n = H[i] + 1; n <= E[i]; n++) {
    if (L[n] ~ /^[ \t]*$/) continue
    if (L[n] ~ /^Detail moved to \[/) { body++; continue }
    return 0
  }
  return body > 0
}
function finished(i,   j) {        # a finished task block with no open task inside
  if (!(HID[i] in S) || S[HID[i]] != "C" || i == ban) return 0
  for (j = i + 1; j <= nh && H[j] <= E[i]; j++) if ((HID[j] in S) && S[HID[j]] == "O") return 0
  # table rows never move, and nothing that still carries an open status
  for (j = H[i] + 1; j <= E[i]; j++) if ((j in ROW) || (L[j] ~ /TASK:[A-Z_]+/ && L[j] !~ /TASK:COMPLETE/)) return 0
  return 1
}
function journal(s) {
  return s ~ /^\*\*(>>> )?(\(prior\) )?SESSION [0-9]/ || s ~ /^\*\*(>>> )?UPDATE [0-9][0-9][0-9][0-9]-/ || s ~ /^\*\*\[(HISTORY|SUPERSEDED)/
}
'

if [ "$mode" = shape ]; then
  gawk -v RC="$row_chars" -v BB="$banner_b" -v KB="$block_b" -v EXCESS="$([ "$opt" = --excess ] && echo 1 || echo 0)" "$parse_awk"'
END {
  setup(); x = 0; nout = 0
  for (n = 1; n <= NR; n++) if ((n in ROW) && S[ROW[n]] == "O" && length(L[n]) > RC) {
    x += length(L[n]) - RC
    out[++nout] = sprintf("row %s (line %d) is %d chars (budget %d): keep ID, short title, type, deps, status; move the progress notes into its task block", ROW[n], n, length(L[n]), RC)
  }
  if (ban) { b = bytes(H[ban], E[ban]); if (b > BB) { x += b - BB
    out[++nout] = sprintf("banner \"%s\" is %.1f KB (budget %.0f KB): current state only, revised in place; older entries go to the archive", substr(L[H[ban]], 1, 60), b / 1024, BB / 1024) } }
  nf = 0; fb = 0
  for (i = 1; i <= nh; i++) {
    if (i == ban) continue
    if ((HID[i] in S) && S[HID[i]] == "O") { b = bytes(H[i], E[i]); if (b > KB) { x += b - KB
      out[++nout] = sprintf("open task block %s (lines %d-%d) is %.1f KB (budget %.0f KB): keep current state + DoD + remaining; move session history to the archive", HID[i], H[i], E[i], b / 1024, KB / 1024) } }
    else if (finished(i) && !stubbed(i)) { nf++; fb += bytes(H[i], E[i]) }
  }
  if (nf) out[++nout] = sprintf("%d finished task blocks still inline (%.1f KB): run claude-closeout archive", nf, fb / 1024)
  if (EXCESS) { print x; exit 0 }
  for (k = 1; k <= nout; k++) print "SHAPE: " out[k]
  exit (nout > 0)
}' "$plan"
  exit $?
fi

# --- archive ---
dry=0; [ "$opt" = --dry-run ] && dry=1
dir="$(dirname -- "$plan")"; base="$(basename -- "$plan" .md)"
arch="$dir/$base-archive.md"
tmp="$(mktemp -d)" || exit 2
trap 'rm -rf "$tmp"' EXIT
today="$(date +%Y-%m-%d)"

gawk -v ARCHNAME="$base-archive.md" -v PLANNAME="$base.md" -v TODAY="$today" \
  -v NEWPLAN="$tmp/plan" -v CHUNK="$tmp/chunk" -v SUM="$tmp/sum" "$parse_awk"'
END {
  setup()
  # 1. finished task blocks
  nb = 0; tb = 0
  for (i = 1; i <= nh; i++) {
    if (!finished(i) || stubbed(i)) continue
    if (i > 1 && skipto >= H[i]) continue           # nested inside a block already moved
    nb++; MV[i] = 1; skipto = E[i]; tb += bytes(H[i], E[i])
  }
  # 2. banner journal paragraphs except the newest
  np = 0; pb = 0
  if (ban) {
    seen = 0; n = H[ban] + 1
    while (n <= E[ban]) {
      if (L[n] ~ /^[ \t]*$/ || L[n] ~ /^#/) { n++; continue }
      a = n; while (n <= E[ban] && L[n] !~ /^[ \t]*$/ && L[n] !~ /^#/) n++
      if (journal(L[a])) { if (seen) { np++; PA[np] = a; PZ[np] = n - 1; for (k = a; k <= n - 1; k++) DROP[k] = 1; pb += bytes(a, n - 1) }; seen = 1 }
    }
  }
  # new plan
  for (n = 1; n <= NR; n++) {
    if (DROP[n]) { if (L[n + 1] ~ /^[ \t]*$/ && !DROP[n + 1]) DROPBLANK[n + 1] = 1; continue }
    if (DROPBLANK[n]) continue
    hi = 0; for (i = 1; i <= nh; i++) if (H[i] == n) { hi = i; break }
    if (hi && MV[hi]) {
      print L[n] > NEWPLAN
      print "Detail moved to [" ARCHNAME "](" ARCHNAME ") (archived " TODAY ")." > NEWPLAN
      if (E[hi] < NR) print "" > NEWPLAN
      n = E[hi]; continue
    }
    print L[n] > NEWPLAN
  }
  # archive chunk
  if (nb) {
    print "" > CHUNK; print "## Task history (archived " TODAY " from " PLANNAME ")" > CHUNK
    for (i = 1; i <= nh; i++) if (MV[i]) { print "" > CHUNK; for (n = H[i]; n <= E[i]; n++) print L[n] > CHUNK }
  }
  if (np) {
    print "" > CHUNK; print "## Banner history (archived " TODAY " from " PLANNAME ", newest first)" > CHUNK
    for (k = 1; k <= np; k++) { print "" > CHUNK; for (n = PA[k]; n <= PZ[k]; n++) print L[n] > CHUNK }
  }
  printf "%d %d %d %d\n", nb, tb, np, pb > SUM
}' "$plan" || exit 2
: >> "$tmp/plan"; : >> "$tmp/chunk"

read -r nb tb np pb < "$tmp/sum"
before=$(wc -c < "$plan" | tr -d ' ')
after=$(wc -c < "$tmp/plan" | tr -d ' ')
printf 'plan-archive: %s: %d finished task blocks (%d B), %d banner journal entries (%d B) -> %s\n' \
  "$plan" "$nb" "$tb" "$np" "$pb" "$arch"
printf 'plan-archive: plan %d -> %d bytes%s\n' "$before" "$after" "$([ "$dry" = 1 ] && echo ' (dry run, nothing written)')"
[ "$nb" -eq 0 ] && [ "$np" -eq 0 ] && exit 0
[ "$dry" = 1 ] && exit 0
if [ ! -f "$arch" ]; then
  # shellcheck disable=SC2016 # literal backticks (markdown)
  printf '# Archive of %s\n\nHistory moved out of [%s](%s) by `claude-closeout archive`. Append-only; newest section last.\n' \
    "$base" "$base.md" "$base.md" > "$arch" || exit 2
fi
cat -- "$tmp/chunk" >> "$arch" || exit 2
cat -- "$tmp/plan" > "$plan" || exit 2
exit 0
