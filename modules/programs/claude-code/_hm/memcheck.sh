#!/usr/bin/env bash
# memcheck.sh - READ-ONLY health engine for a Claude Code file-based memory store.
#
# One engine shared by the /memcheck command, the memoryCuration hooks
# (PreToolUse gate, PostToolUse warnings, SessionStart over-budget warning) and
# any backlog sweep, so the classification rules (per-plan status line, long
# index line, orphan, near-duplicate) live in exactly one place.
#
# Usage:
#   memcheck.sh [--json] [opts] DIR            full report for the store in DIR
#   memcheck.sh [--json] [opts] --topic SLUG DIR
#                                              near-duplicate candidates + orphan
#                                              status for ONE topic file (SLUG.md)
#   memcheck.sh [opts] --classify-index FILE   TSV per index line:
#                                              lineno<TAB>chars<TAB>plan(0|1)<TAB>long(0|1)<TAB>text
#   memcheck.sh [--json] --startup [CWD]       startup-context budget report for a
#                                              session started in CWD (default $PWD):
#                                              every always-loaded (Tier 1) file with
#                                              bytes, ~tokens and its group budget, plus
#                                              the continuation note (CONTINUE.md) and plan head
#   memcheck.sh --tier1-group FILE             print the Tier 1 group FILE belongs to
#                                              (global|project|rules|memory) or nothing
#                                              (path + frontmatter test only)
# Startup groups (always loaded) and budgets in KB = 1024 bytes:
#   global   $CLAUDE_CONFIG_DIR/CLAUDE.md                   MEMCHECK_BUDGET_GLOBAL_KB  (14)
#   project  CLAUDE.md, .claude/CLAUDE.md, CLAUDE.local.md  MEMCHECK_BUDGET_PROJECT_KB (10)
#            in CWD and every ancestor directory
#   rules    .claude/rules/**/*.md WITHOUT a `paths:`        MEMCHECK_BUDGET_RULES_KB   (4)
#            frontmatter key (user + project rules)
#   memory   the repo's memory MEMORY.md                     MEMCHECK_BUDGET_MEMORY_KB  (10)
#   total    sum of the four groups                          MEMCHECK_BUDGET_TOTAL_KB   (34)
# Continuation (reported, not part of the total): handoff = .session-state/CONTINUE.md
# (plus a legacy HANDOFF.md during the plan 074 crossover) (MEMCHECK_BUDGET_HANDOFF_KB, 8),
# plan = the plan named by CONTINUE.md "- Plan:" (else the legacy .session-state/active-plan
# pointer) (no budget).
# ~tokens = bytes / 2.35 (measured with /context on CLAUDE.md-style markdown).
# Options:
#   --max-bytes N   index byte budget        (env MEMCHECK_MAX_BYTES, default 20480)
#   --max-lines N   index line budget        (env MEMCHECK_MAX_LINES, default 150)
#   --max-chars N   max chars per index line (env MEMCHECK_MAX_CHARS, default 250)
#   --top N         near-duplicate pairs shown in the human report (default 15)
#
# Definitions:
#   per-plan status line  an index line naming a plan number (`plan NNN`, `plan-NNN`)
#                         AND a status word (complete/done/landed/merged/next/
#                         in_progress/deployed), case-insensitive. `/next-task` and
#                         similar hyphenated compounds do not count as a status word.
#   orphan                a topic file neither linked from MEMORY.md nor linked
#                         (`[[slug]]` or `](slug.md)`) from another topic file.
#   near-duplicate pair   two topic files sharing >= 2 RARE keywords. Keywords come
#                         from the slug, the frontmatter name + description and the
#                         index-line title. A keyword is >= 3 chars, contains a
#                         letter, is not a stopword, and appears in at most
#                         max(4, ceil(topics/100)) topic files ("rare").
#
# Exit status: 0 on success (health is reported, never signalled by exit code),
# 1 on usage error / missing store.
set -u
export LC_ALL=C.UTF-8 2>/dev/null || true

max_bytes="${MEMCHECK_MAX_BYTES:-20480}"
max_lines="${MEMCHECK_MAX_LINES:-150}"
max_chars="${MEMCHECK_MAX_CHARS:-250}"
top=15
json=0
topic=""
classify=""
dir=""
startup=0
t1group=""

# Print the header comment block (works with or without the Nix PATH prefix).
usage() { gawk '/^set -u/ { exit } /^# / || /^#$/ { sub(/^# ?/, ""); print }' "$0" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --json) json=1 ;;
    --max-bytes) max_bytes="$2"; shift ;;
    --max-lines) max_lines="$2"; shift ;;
    --max-chars) max_chars="$2"; shift ;;
    --top) top="$2"; shift ;;
    --topic) topic="${2%.md}"; shift ;;
    --classify-index) classify="$2"; shift ;;
    --startup) startup=1 ;;
    --tier1-group) t1group="$2"; shift ;;
    -h | --help) usage ;;
    --) shift; dir="${1:-}"; break ;;
    -*) printf 'memcheck: unknown option %s\n' "$1" >&2; usage ;;
    *) dir="$1" ;;
  esac
  shift
done

# --- startup-context budget (plan 072 T14) ---------------------------------
# A rules file is Tier 2 (loaded on matching file access) when its leading
# YAML frontmatter has a `paths:` key; otherwise it loads at startup.
rule_is_scoped() {
  gawk 'NR == 1 { if ($0 !~ /^---[ \t]*\r?$/) exit 1; next }
        /^---[ \t]*\r?$/ { exit 1 }
        /^paths[ \t]*:/ { found = 1; exit 0 }
        END { exit found ? 0 : 1 }' "$1" 2>/dev/null
}
# Tier 1 group of a path (no size check). The global group matches both the
# generated $CLAUDE_CONFIG_DIR/CLAUDE.md and the template it is built from.
tier1_group() {
  local f="$1"
  case "$f" in
    */claude-code-user-memory-template.md) printf 'global\n'; return ;;
    */projects/*/memory/MEMORY.md | */shared-memory/*/MEMORY.md) printf 'memory\n'; return ;;
    */.claude/rules/*.md)
      if [ -f "$f" ] && rule_is_scoped "$f"; then return; fi
      printf 'rules\n'; return ;;
  esac
  local cfg="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
  [ "$f" = "$cfg/CLAUDE.md" ] && { printf 'global\n'; return; }
  case "${f##*/}" in
    CLAUDE.md | CLAUDE.local.md) printf 'project\n' ;;
  esac
}
if [ -n "$t1group" ]; then
  tier1_group "$t1group"
  exit 0
fi

fsize() { wc -c < "$1" 2>/dev/null | tr -d ' '; }

startup_report() {
  local cwd="${dir:-$PWD}" cfg="${CLAUDE_CONFIG_DIR:-$HOME/.claude}" rows="" d f top common key store seen=""
  cwd="$(cd "$cwd" 2>/dev/null && pwd -P)" || cwd="$PWD"
  add() { # group path
    local real; real="$(readlink -f -- "$2" 2>/dev/null || printf '%s' "$2")"
    case " $seen " in *" $real "*) return ;; esac
    seen="$seen $real"
    rows="${rows}$1	$(fsize "$2")	$2
"
  }
  [ -f "$cfg/CLAUDE.md" ] && add global "$cfg/CLAUDE.md"
  shopt -s globstar nullglob
  for f in "$cfg"/rules/**/*.md; do rule_is_scoped "$f" || add rules "$f"; done
  d="$cwd"
  while :; do
    for f in "$d/CLAUDE.md" "$d/.claude/CLAUDE.md" "$d/CLAUDE.local.md"; do
      [ -f "$f" ] && add project "$f"
    done
    for f in "$d"/.claude/rules/**/*.md; do rule_is_scoped "$f" || add rules "$f"; done
    [ "$d" = / ] && break
    d="$(dirname -- "$d")"
  done
  shopt -u globstar nullglob
  if common="$(git -C "$cwd" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
    key="$(dirname -- "$common" | tr '/' '-')"
    top="$(git -C "$cwd" rev-parse --show-toplevel 2>/dev/null)" || top="$cwd"
  else
    key="$(printf '%s' "$cwd" | tr '/' '-')"; top="$cwd"
  fi
  store="${MEMCHECK_STORE:-$cfg/projects/$key/memory}"
  [ -f "$store/MEMORY.md" ] && add memory "$store/MEMORY.md"
  [ -f "$top/.session-state/CONTINUE.md" ] && add handoff "$top/.session-state/CONTINUE.md"
  [ -f "$top/.session-state/HANDOFF.md" ] && add handoff "$top/.session-state/HANDOFF.md"
  # Plan: the "- Plan:" line of CONTINUE.md's "## Where" section (same parse as
  # continue-lib.sh continue_plan_path), else the legacy active-plan pointer.
  f=""
  if [ -f "$top/.session-state/CONTINUE.md" ]; then
    f="$(awk '
      /^```/ { fence = !fence }
      !fence && /^## / { on = ($0 ~ /^## Where[[:space:]]*$/); next }
      on && /^[[:space:]]*-[[:space:]]+Plan:/ {
        s = $0; sub(/^[[:space:]]*-[[:space:]]+Plan:[[:space:]]*/, "", s)
        gsub(/`/, "", s); sub(/[[:space:]]+\(.*$/, "", s); sub(/[[:space:]]+$/, "", s)
        print s; exit
      }' "$top/.session-state/CONTINUE.md")"
    [ -n "$f" ] && [ -f "$f" ] || f=""
  fi
  if [ -z "$f" ] && [ -s "$top/.session-state/active-plan" ]; then
    f="$(head -n 1 "$top/.session-state/active-plan")"
    case "$f" in /*) ;; *) f="$top/$f" ;; esac
  fi
  [ -n "$f" ] && [ -f "$f" ] && add plan "$f"
  printf '%s' "$rows" | jq -R -s \
    --arg cwd "$cwd" \
    --argjson g "${MEMCHECK_BUDGET_GLOBAL_KB:-14}" --argjson p "${MEMCHECK_BUDGET_PROJECT_KB:-10}" \
    --argjson r "${MEMCHECK_BUDGET_RULES_KB:-4}" --argjson m "${MEMCHECK_BUDGET_MEMORY_KB:-10}" \
    --argjson t "${MEMCHECK_BUDGET_TOTAL_KB:-34}" --argjson h "${MEMCHECK_BUDGET_HANDOFF_KB:-8}" '
    def tok: (. / 2.35 | floor);
    ([split("\n")[] | select(length > 0) | split("\t")
      | {group: .[0], bytes: (.[1] | tonumber? // 0), path: .[2]}]) as $files
    | {global: $g, project: $p, rules: $r, memory: $m, handoff: $h} as $kb
    | [ "global", "project", "rules", "memory", "handoff", "plan" ] as $order
    | ($order | map(. as $k
        | ([$files[] | select(.group == $k) | .bytes] | add // 0) as $b
        | {key: $k,
           value: {bytes: $b, tokens: ($b | tok),
                   budget: (if $kb[$k] then $kb[$k] * 1024 else null end),
                   over: (if $kb[$k] then $b > $kb[$k] * 1024 else false end)}})
        | from_entries) as $groups
    | ([$groups.global, $groups.project, $groups.rules, $groups.memory] | map(.bytes) | add) as $tb
    | {cwd: $cwd, files: $files, groups: $groups,
       total: {bytes: $tb, tokens: ($tb | tok), budget: ($t * 1024), over: ($tb > $t * 1024)}}'
}

if [ "$startup" -eq 1 ]; then
  res="$(startup_report)" || exit 1
  if [ "$json" -eq 1 ]; then printf '%s\n' "$res"; exit 0; fi
  printf '%s' "$res" | jq -r '
    def kb: (. / 1024 * 10 | floor) / 10 | tostring + " KB";
    def row($k; $g): "  \($k | . + "         " | .[0:9]) \($g.bytes | kb) (~\($g.tokens) tok)"
      + (if $g.budget then " / \($g.budget | kb) budget" + (if $g.over then "  OVER" else "" end) else "" end);
    "Startup context for \(.cwd)",
    "",
    "Always loaded (Tier 1):",
    row("global"; .groups.global), row("project"; .groups.project),
    row("rules"; .groups.rules), row("memory"; .groups.memory),
    "  TOTAL     \(.total.bytes | kb) (~\(.total.tokens) tok) / \(.total.budget | kb) budget"
      + (if .total.over then "  OVER" else "" end),
    "",
    "Continuation (CONTINUE.md, injected at start) and plan:",
    row("handoff"; .groups.handoff), row("plan"; .groups.plan),
    "",
    "Files:",
    (.files[] | "  \(.group | . + "         " | .[0:9]) \(.bytes | kb)  \(.path)")'
  exit 0
fi

# --- shared awk library: line classification + tokenizer -------------------
# Kept in one string so --classify-index and the store scan use identical rules.
read -r -d '' AWK_LIB <<'AWK'
function is_plan_status(s,   t) {
  t = tolower(s)
  if (t !~ /plan[ _-]?[0-9][0-9]+/) return 0
  # status word as a standalone token: not glued to letters/digits/_/-//
  return (t ~ /(^|[^a-z0-9_\/-])(complete|completed|done|landed|merged|next|in[_ ]progress|deployed)([^a-z0-9_-]|$)/) ? 1 : 0
}
function is_long(s) { return (length(s) > MAXC) ? 1 : 0 }
function init_stop(   w, n, i) {
  n = split("the and for with from that this not but are was were have has had " \
            "its into onto via use used using when then than over under after before " \
            "also only just more most some any all can cannot must never always should " \
            "does did done how what why who which where while each per one two out off " \
            "our you your they them their there here been being both same other new old " \
            "md memory note notes file files topic index see like via run runs make " \
            "plan plans task tasks step steps fix fixed issue issues work works working " \
            "true false yes way get got set sets need needs instead without within " \
            "type node_type metadata name description originsessionid feedback project reference user", w, " ")
  for (i = 1; i <= n; i++) STOP[w[i]] = 1
}
# Append unique keyword tokens of string s into array kw (kw[token]=1).
function tokens(s, kw,   t, n, i, a) {
  t = tolower(s)
  gsub(/[^a-z0-9]+/, " ", t)
  n = split(t, a, " ")
  for (i = 1; i <= n; i++) {
    if (length(a[i]) < 3) continue
    if (a[i] !~ /[a-z]/) continue
    if (a[i] in STOP) continue
    kw[a[i]] = 1
  }
}
AWK

if [ -n "$classify" ]; then
  [ -f "$classify" ] || classify=/dev/null
  gawk -v MAXC="$max_chars" "$AWK_LIB"'
    { sub(/\r$/, ""); printf "%d\t%d\t%d\t%d\t%s\n", NR, length($0), is_plan_status($0), is_long($0), $0 }
  ' "$classify"
  exit 0
fi

[ -n "$dir" ] || usage
[ -d "$dir" ] || { printf 'memcheck: no such store dir: %s\n' "$dir" >&2; exit 1; }
idx="$dir/MEMORY.md"
has_idx=1
[ -f "$idx" ] || { has_idx=0; idx=/dev/null; }

shopt -s nullglob
topics=()
for f in "$dir"/*.md; do
  [ "${f##*/}" = MEMORY.md ] && continue
  topics+=("$f")
done
shopt -u nullglob

idx_bytes=0
[ "$has_idx" -eq 1 ] && idx_bytes=$(wc -c < "$idx" | tr -d ' ')

# --- single gawk pass over index + all topic files --------------------------
# Emits TSV records:
#   S  idx_lines  topic_count
#   I  lineno  chars  plan  long  text            (every index line)
#   O  slug                                        (orphan topic)
#   B  slug                                        (broken index pointer)
#   D  a  b  shared_count  kw1,kw2,...             (near-duplicate pair)
#   T  slug  orphan(0|1)                           (--topic mode only)
scan() {
  gawk -v MAXC="$max_chars" -v TOPIC="$topic" -v HASIDX="$has_idx" "$AWK_LIB"'
    BEGIN { init_stop(); ntop = 0; il = 0 }
    BEGINFILE {
      fname = FILENAME; sub(/^.*\//, "", fname)
      isidx = (HASIDX == 1 && fname == "MEMORY.md" && FILENAME == IDXPATH) ? 1 : 0
      if (!isidx) {
        slug = fname; sub(/\.md$/, "", slug)
        ntop++; SLUGS[ntop] = slug; HAVE[slug] = 1
        tokens(slug, KW_tmp); for (k in KW_tmp) { K[slug, k] = 1 }; delete KW_tmp
      }
      infm = 0
    }
    {
      line = $0; sub(/\r$/, "", line)
      if (isidx) {
        il++
        printf "I\t%d\t%d\t%d\t%d\t%s\n", FNR, length(line), is_plan_status(line), is_long(line), line
        # every store-local markdown link (`slug.md` / `./slug.md`) counts as
        # indexed; links into other dirs (e.g. ../user-plans/NNN.md) do not
        rest = line
        while (match(rest, /\]\(([^)]+\.md)\)/, m)) {
          tgt = m[1]; sub(/^\.\//, "", tgt)
          if (tgt ~ /\// || tgt ~ /^[a-z]+:/) { rest = substr(rest, RSTART + RLENGTH); continue }
          sub(/\.md$/, "", tgt)
          INDEXED[tgt] = 1
          # remember the [Title] for keyword enrichment (save RSTART/RLENGTH:
          # the nested match() below overwrites them)
          rs = RSTART; rl = RLENGTH
          pre = substr(rest, 1, rs)
          if (match(pre, /\[([^]]*)\]$/, tm)) TITLE[tgt] = TITLE[tgt] " " tm[1]
          rest = substr(rest, rs + rl)
        }
        rest = line
        while (match(rest, /\[\[([^]]+)\]\]/, m)) { INDEXED[m[1]] = 1; rest = substr(rest, RSTART + RLENGTH) }
        next
      }
      if (FNR == 1 && line == "---") { infm = 1; next }
      if (infm) {
        if (line == "---") { infm = 0; next }
        if (match(line, /^(name|description):[ \t]*(.*)$/, m)) {
          tokens(m[2], KW_tmp); for (k in KW_tmp) { K[slug, k] = 1 }; delete KW_tmp
        }
        next
      }
      rest = line
      while (match(rest, /\[\[([^]]+)\]\]/, m)) {
        if (m[1] != slug) LINKED[m[1]] = 1
        rest = substr(rest, RSTART + RLENGTH)
      }
      rest = line
      while (match(rest, /\]\(([^)]+\.md)\)/, m)) {
        tgt = m[1]; sub(/^.*\//, "", tgt); sub(/\.md$/, "", tgt)
        if (tgt != slug) LINKED[tgt] = 1
        rest = substr(rest, RSTART + RLENGTH)
      }
    }
    END {
      printf "S\t%d\t%d\n", il, ntop
      for (t in INDEXED) if (!(t in HAVE)) printf "B\t%s\n", t
      for (i = 1; i <= ntop; i++) {
        s = SLUGS[i]
        if (s in TITLE) { tokens(TITLE[s], KW_tmp); for (k in KW_tmp) K[s, k] = 1; delete KW_tmp }
        orph = (!(s in INDEXED) && !(s in LINKED)) ? 1 : 0
        if (orph && TOPIC == "") printf "O\t%s\n", s
        if (TOPIC != "" && s == TOPIC) printf "T\t%s\t%d\n", s, orph
      }
      # document frequency per keyword
      for (sk in K) { split(sk, p, SUBSEP); DF[p[2]]++; POST[p[2]] = POST[p[2]] SUBSEP p[1] }
      rare = int((ntop + 99) / 100); if (rare < 4) rare = 4
      for (k in DF) {
        if (DF[k] < 2 || DF[k] > rare) continue
        n = split(substr(POST[k], 2), L, SUBSEP)
        for (a = 1; a <= n; a++) for (b = a + 1; b <= n; b++) {
          x = L[a]; y = L[b]; if (x > y) { tmp = x; x = y; y = tmp }
          if (TOPIC != "" && x != TOPIC && y != TOPIC) continue
          PC[x, y]++; PK[x, y] = PK[x, y] "," k
        }
      }
      for (xy in PC) if (PC[xy] >= 2) {
        split(xy, p, SUBSEP)
        printf "D\t%s\t%s\t%d\t%s\n", p[1], p[2], PC[xy], substr(PK[xy], 2)
      }
    }
  ' IDXPATH="$idx" "$idx" ${topics[@]+"${topics[@]}"}
}

raw="$(scan)" || { printf 'memcheck: scan failed\n' >&2; exit 1; }

# --- --topic mode -------------------------------------------------------------
if [ -n "$topic" ]; then
  if [ "$json" -eq 1 ]; then
    printf '%s\n' "$raw" | jq -R -s --arg t "$topic" '
      split("\n") | map(select(length > 0) | split("\t")) as $r
      | ($r | map(select(.[0] == "T")) | first) as $me
      | { slug: $t,
          exists: ($me != null),
          orphan: (if $me then ($me[2] == "1") else null end),
          overlaps: ($r | map(select(.[0] == "D"))
                        | map({file: ((if .[1] == $t then .[2] else .[1] end) + ".md"),
                               shared: (.[4] | split(","))})
                        | sort_by(-(.shared | length))) }'
  else
    printf '%s\n' "$raw" | gawk -F'\t' -v t="$topic" '
      $1 == "T" { seen = 1; orph = $3 }
      $1 == "D" { o = ($2 == t) ? $3 : $2; printf "overlap: %s.md (shared: %s)\n", o, $5; n++ }
      END {
        if (!seen) { printf "topic %s.md not found in store\n", t; exit }
        if (!n) print "overlap: none"
        printf "orphan: %s\n", (orph == 1 ? "yes" : "no")
      }'
  fi
  exit 0
fi

# --- full report ----------------------------------------------------------------
if [ "$json" -eq 1 ]; then
  printf '%s\n' "$raw" | jq -R -s \
    --argjson bytes "$idx_bytes" --argjson maxb "$max_bytes" \
    --argjson maxl "$max_lines" --argjson maxc "$max_chars" \
    --argjson hasidx "$has_idx" --arg dir "$dir" '
    split("\n") | map(select(length > 0) | split("\t")) as $r
    | ($r | map(select(.[0] == "S")) | first) as $s
    | ($r | map(select(.[0] == "I")) | map({line: (.[1]|tonumber), chars: (.[2]|tonumber),
         plan: (.[3] == "1"), long: (.[4] == "1"), text: (.[5:] | join("\t"))})) as $I
    | { dir: $dir,
        index: { exists: ($hasidx == 1), bytes: $bytes, lines: ($s[1]|tonumber),
                 max_bytes: $maxb, max_lines: $maxl, max_chars: $maxc,
                 over_bytes: ($bytes > $maxb), over_lines: (($s[1]|tonumber) > $maxl),
                 longest: ($I | sort_by(-.chars) | .[:3] | map({line, chars})) },
        long_lines: ($I | map(select(.long)) | map({line, chars})),
        plan_status_lines: ($I | map(select(.plan)) | map({line, chars, text: .text[:120]})),
        topics: ($s[2]|tonumber),
        orphans: ($r | map(select(.[0] == "O")) | map(.[1] + ".md") | sort),
        broken_pointers: ($r | map(select(.[0] == "B")) | map(.[1] + ".md") | sort),
        near_duplicates: ($r | map(select(.[0] == "D"))
           | map({a: (.[1] + ".md"), b: (.[2] + ".md"), shared: (.[4] | split(","))})
           | sort_by(-(.shared | length), .a, .b)) }
    | .over_budget = (.index.over_bytes or .index.over_lines)
    | .verdict = (if .over_budget or (.plan_status_lines|length) > 0 or (.broken_pointers|length) > 0 then "RED"
                  elif (.long_lines|length) > 0 or (.orphans|length) > 0
                       or .index.bytes > ($maxb * 0.85) or .index.lines > ($maxl * 0.85) then "AMBER"
                  else "GREEN" end)'
  exit 0
fi

printf '%s\n' "$raw" | gawk -F'\t' -v bytes="$idx_bytes" -v maxb="$max_bytes" -v maxl="$max_lines" \
  -v maxc="$max_chars" -v top="$top" -v dir="$dir" -v hasidx="$has_idx" '
  $1 == "S" { lines = $2; ntop = $3 }
  $1 == "I" { if ($4 == 1) { plan[++np] = $2 "\t" $3 "\t" substr($6, 1, 100) }
              if ($5 == 1) { lng[++nl] = $2 "\t" $3 } }
  $1 == "O" { orph[++no] = $2 }
  $1 == "B" { brk[++nb] = $2 }
  $1 == "D" { dup[++nd] = sprintf("%03d\t%s.md <-> %s.md (shared: %s)", 999 - $4, $2, $3, $5) }
  END {
    printf "memory store: %s\n", dir
    if (hasidx != 1) print "MEMORY.md: missing"
    over = (bytes > maxb || lines > maxl)
    printf "index: %d bytes / %d budget (%d%%), %d lines / %d budget (%d%%)%s\n", \
      bytes, maxb, (maxb ? bytes * 100 / maxb : 0), lines, maxl, (maxl ? lines * 100 / maxl : 0), \
      (over ? "  OVER BUDGET" : "")
    printf "index lines over %d chars: %d\n", maxc, nl
    for (i = 1; i <= nl && i <= 20; i++) { split(lng[i], a, "\t"); printf "  line %d: %d chars\n", a[1], a[2] }
    if (nl > 20) printf "  ... %d more (use --json for the full list)\n", nl - 20
    printf "per-plan status lines in index: %d\n", np
    for (i = 1; i <= np; i++) { split(plan[i], a, "\t"); printf "  line %d: %s\n", a[1], a[3] }
    printf "topic files: %d   orphans: %d\n", ntop, no
    for (i = 1; i <= no && i <= 20; i++) printf "  %s.md\n", orph[i]
    if (no > 20) printf "  ... %d more (use --json for the full list)\n", no - 20
    printf "broken index pointers: %d\n", nb
    for (i = 1; i <= nb; i++) printf "  %s.md\n", brk[i]
    printf "near-duplicate candidate pairs: %d\n", nd
    if (nd) { n = asort(dup, sd); for (i = 1; i <= n && i <= top; i++) { sub(/^[0-9]+\t/, "", sd[i]); printf "  %s\n", sd[i] } }
    if (nd > top) printf "  ... %d more (use --json or --top N)\n", nd - top
    v = (over || np || nb) ? "RED" : ((nl || no || bytes > maxb * 0.85 || lines > maxl * 0.85) ? "AMBER" : "GREEN")
    printf "verdict: %s\n", v
  }'
