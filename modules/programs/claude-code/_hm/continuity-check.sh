#!/usr/bin/env bash
# continuity-check.sh [PROJECT_DIR]
#
# Verifies that a fresh session in PROJECT_DIR will resume the right plan at the
# right task. Called by the SessionStart resume hook (WARN lines are injected)
# and by /closesess (full output). Read-only, local-only (no network), bounded.
#
# PROJECT_DIR defaults to $CLAUDE_PROJECT_DIR, else the git toplevel of $PWD,
# else $PWD.
#
# Checks:
#   1. <project>/.session-state/CONTINUE.md: carries a close-out stamp, has
#      every heading and a non-empty ## Next; the plan it names ("- Plan:"
#      in ## Where, else the crossover pointer .session-state/active-plan,
#      shim S-AP) resolves to an existing file. No plan named: nothing more.
#   2. The plan's `Working branch:` header (if present) matches the branch
#      checked out in the worktree that contains the plan file.
#   3. Progress table (lines starting with `|` carrying a TASK: status): reports
#      the first actionable row (first IN_PROGRESS, else first PENDING) and the
#      IN_PROGRESS row count (WARN when more than one).
#   4. No shadow copy: no other worktree (`git worktree list --porcelain`) holds
#      an UNTRACKED user-plans/<same basename> with DIFFERENT content (WARN).
#      A differing copy that is tracked there is normal branch divergence and
#      is reported as an OK note only.
#   5. Deploy-state claims: plan lines saying "not pushed / live / switched /
#      rolled out" (quoted text ignored) are listed as an OK note so the
#      /closesess status sweep verifies each; never a WARN (see the section).
#   6. Lean plan shape (plan-archive.sh shape: long open rows, banner or open
#      task block over budget, finished blocks inline): one WARN line.
#
# Output: one `OK: ...` or `WARN: ...` line per finding.
# Exit:   0 when there is no WARN, 1 otherwise. Internal errors never hang.
#
# Needs: git, coreutils (head, tr, cmp, timeout, dirname, basename), gawk;
# CONTINUE_LIB = continue-lib.sh (the one CONTINUE.md parser).

set -u

proj="${1:-${CLAUDE_PROJECT_DIR:-}}"
if [ -z "$proj" ]; then
  proj="$(git rev-parse --show-toplevel 2>/dev/null)" || proj=""
  [ -n "$proj" ] || proj="$PWD"
fi

warns=0
ok()   { printf 'OK: %s\n' "$*"; }
warn() { printf 'WARN: %s\n' "$*"; warns=$((warns + 1)); }
g()    { timeout 5 git "$@" 2>/dev/null; }

# --- 1. CONTINUE.md shape, and the plan it names ---
continue_lib="${CONTINUE_LIB:-$(dirname -- "$0")/continue-lib.sh}"
# shellcheck source=/dev/null
. "$continue_lib" 2>/dev/null || { warn "continue-lib.sh not found ($continue_lib)"; exit 1; }
cfile="$proj/.session-state/CONTINUE.md"
if [ -f "$cfile" ]; then
  if [ -z "$(continue_stamp "$cfile" epoch)" ]; then
    warn "CONTINUE.md has no close-out stamp (only hook-captured decisions); /closesess step 5 writes it with claude-closeout continue write"
  else
    missing=""
    hs="$(continue_headings "$cfile")"
    IFS='|' read -r -a want_h <<<"$CONTINUE_HEADINGS"
    for h in "${want_h[@]}"; do
      printf '%s\n' "$hs" | grep -qxF -- "$h" || missing="$missing, $h"
    done
    [ -z "$missing" ] || warn "CONTINUE.md lacks heading(s): ${missing#, }"
    [ -n "$(continue_section "$cfile" Next)" ] || warn "CONTINUE.md ## Next is empty: name the exact next step"
    [ -n "$missing" ] || ok "CONTINUE.md present (written $(continue_stamp "$cfile" written))"
  fi
else
  ok "no .session-state/CONTINUE.md in $proj yet"
fi
plan="$(continue_plan_path "$proj" 2>/dev/null)" || plan=""
if [ -z "$plan" ]; then
  ok "no plan named (CONTINUE.md has no '- Plan:' line); plan checks skipped"
  [ "$warns" -eq 0 ]; exit
fi
ok "plan resolves: $plan"

# --- 2. Working branch header vs the branch of the worktree holding the plan ---
plan_dir="$(dirname "$plan")"
plan_wt="$(g -C "$plan_dir" rev-parse --show-toplevel)" || plan_wt=""
want_branch="$(awk '
  /^[[:space:]]*Working branch:/ {
    sub(/^[[:space:]]*Working branch:[[:space:]]*/, "")
    gsub(/[*`]/, "")
    split($0, a, /[[:space:]]+/)
    b = a[1]; sub(/[.,;]+$/, "", b)
    print b; exit
  }' "$plan" 2>/dev/null)"
# "none" / "none yet" / "TBD" mean no branch is chosen yet: nothing to compare.
case "$want_branch" in none | None | NONE | TBD | tbd | n/a | -) want_branch="" ;; esac
if [ -n "$want_branch" ]; then
  if [ -z "$plan_wt" ]; then
    warn "plan declares Working branch '$want_branch' but is not inside a git worktree"
  else
    have_branch="$(g -C "$plan_wt" branch --show-current)"
    if [ "$have_branch" = "$want_branch" ]; then
      ok "plan worktree $plan_wt is on its Working branch '$want_branch'"
    else
      warn "plan declares Working branch '$want_branch' but its worktree $plan_wt is on '${have_branch:-detached HEAD}'"
    fi
  fi
fi

# --- 3. Progress table cursor ---
# Per row, the status is the LAST TASK:<WORD> token on the line.
table="$(awk '
  /^[[:space:]]*\|/ && /TASK:[A-Z_]+/ {
    s = $0; st = ""
    while (match(s, /TASK:[A-Z_]+/)) { st = substr(s, RSTART + 5, RLENGTH - 5); s = substr(s, RSTART + RLENGTH) }
    split($0, c, "|"); id = c[2]; gsub(/^[[:space:]]+|[[:space:]]+$/, "", id)
    print st "\t" id
  }' "$plan" 2>/dev/null)"
if [ -z "$table" ]; then
  warn "no progress-table rows with a TASK: status found in $plan"
else
  n_ip="$(printf '%s\n' "$table" | awk -F'\t' '$1 == "IN_PROGRESS"' | awk 'END { print NR }')"
  first_ip="$(printf '%s\n' "$table" | awk -F'\t' '$1 == "IN_PROGRESS" { print $2; exit }')"
  first_pe="$(printf '%s\n' "$table" | awk -F'\t' '$1 == "PENDING" { print $2; exit }')"
  if [ -n "$first_ip" ]; then
    ok "next task: $first_ip (first IN_PROGRESS row)"
  elif [ -n "$first_pe" ]; then
    ok "next task: $first_pe (first PENDING row)"
  else
    ok "no IN_PROGRESS or PENDING rows (plan complete or fully blocked)"
  fi
  if [ "$n_ip" -gt 1 ]; then
    ids="$(printf '%s\n' "$table" | awk -F'\t' '$1 == "IN_PROGRESS" { printf "%s%s", sep, $2; sep = ", " }')"
    warn "$n_ip rows are IN_PROGRESS ($ids); /next-task resumes only the first. Close or revert the others."
  fi
fi

# --- 4. Shadow copies of the plan in other worktrees ---
if [ -n "$plan_wt" ]; then
  base="$(basename "$plan")"
  shadows=0
  while IFS= read -r wt; do
    [ -n "$wt" ] || continue
    [ "$wt" = "$plan_wt" ] && continue
    cand="$wt/user-plans/$base"
    [ -f "$cand" ] || continue
    if ! cmp -s "$cand" "$plan"; then
      if g -C "$wt" ls-files --error-unmatch "user-plans/$base" >/dev/null; then
        # Committed on another branch: normal divergence between branches.
        ok "note: tracked copy on another branch differs: $cand"
      else
        warn "UNTRACKED shadow copy with different content: $cand (a session there would resume a stale plan)"
        shadows=$((shadows + 1))
      fi
    fi
  done <<EOF
$(g -C "$plan_wt" worktree list --porcelain | awk '/^worktree / { sub(/^worktree /, ""); print }')
EOF
  [ "$shadows" -eq 0 ] && ok "no untracked diverging copies of $base in other worktrees"
fi

# --- 5. Stale deploy-state claims in the plan text ---
# Quoted "..." and `...` spans are ignored (text that discusses the phrases).
# Never a WARN: a plan names several repos/branches, so the script cannot tell
# which one a claim is about (2026-12-06: a correct "nixcfg-work branch not
# pushed" line was flagged against the plan's own pushed nixcfg branch). The
# line numbers feed the /closesess status sweep, which judges each one.
claim_lines="$(awk '
  {
    s = $0
    gsub(/"[^"]*"/, "", s); gsub(/`[^`]*`/, "", s)
    l = tolower(s)
    if (l ~ /not (yet )?(pushed|live|switched|rolled out)|unpushed/) { printf "%s%s", sep, NR; sep = "," }
  }' "$plan" 2>/dev/null)"
if [ -n "$claim_lines" ]; then
  ok "note: deploy-state claims (not pushed/live/switched) on plan lines $claim_lines; verify each against the live state"
fi

# --- 6. Lean plan shape (plan 072 T14 step 4) ---
# One summary line each, so the resume hook's injected text stays short; the
# per-item list is `claude-closeout shape`.
pa="${PLAN_ARCHIVE:-$(dirname -- "$0")/plan-archive.sh}"
if [ -r "$pa" ]; then
  shape="$(timeout 10 bash "$pa" shape "$plan" 2>/dev/null)" || true
  if [ -n "$shape" ]; then
    what="$(printf '%s\n' "$shape" | awk '
      /^SHAPE: row / { r++; if (r <= 4) ids = ids (ids ? "," : "") $3; next }
      /^SHAPE: banner/ { b = 1; next }
      /^SHAPE: open task block/ { o++; next }
      /finished task blocks/ { f = $2 }
      END {
        s = ""
        if (r) s = s sprintf("%d long open rows (%s%s); ", r, ids, r > 4 ? ",..." : "")
        if (b) s = s "banner over budget; "
        if (o) s = s sprintf("%d open task blocks over budget; ", o)
        if (f) s = s sprintf("%s finished blocks inline; ", f)
        sub(/; $/, "", s); print s
      }')"
    warn "plan shape: $what. List: claude-closeout shape; /closesess fixes it (claude-closeout archive, then one-line rows + current-state banner)."
  fi
fi
[ "$warns" -eq 0 ]
