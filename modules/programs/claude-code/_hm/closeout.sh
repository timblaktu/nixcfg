#!/usr/bin/env bash
# closeout.sh - deterministic helpers for the /closesess command (installed as
# `claude-closeout`). The command does the judging; this script only computes
# facts so the judging starts from evidence, not from the model's recollection.
#
# Usage: claude-closeout <subcommand> [args]
#   check [DIR]        continuity check of the resume pointer + plan cursor
#                      (exit 1 when any WARN); DIR defaults to the project
#   rubric             print the session rubric (single KEEP/DROP source)
#   breadcrumb         summarize .session-state/last-session.json (written by
#                      the SessionEnd hook for the PREVIOUS session) and say
#                      whether it is eligible for `/closesess --from-last`
#   digest [--current | --from-last | --transcript PATH] [--corrections] [--max N]
#                      compact view of a transcript: one line per human (U) and
#                      assistant (A) prose message, oldest first. EVERY U line
#                      of the whole transcript is kept; N (default 150) caps
#                      only the A lines (newest kept). --corrections keeps only
#                      human messages that look like corrections (same rule as
#                      the breadcrumb), all of them.
#                      Default source: --current.
#   memdir             print the resolved memory store directory for this repo
#   snapshot [MEMDIR]  copy the store's *.md to .session-state/closeout-memsnap/
#                      (taken at the START of a close-out)
#   memdiff [--full] [MEMDIR]
#                      compare the store against the snapshot: index bytes and
#                      lines before/after, topic files added/deleted/modified,
#                      changed-line counts; --full also prints the unified diff
#   plan-head [PLAN] [MAX_BYTES]
#                      bounded extract of a plan (banner, table, open task
#                      blocks, outline with line ranges); PLAN defaults to the
#                      .session-state/active-plan pointer. Used by /next-task.
#   archive [PLAN] [--dry-run]
#                      move finished task blocks and old banner journal entries
#                      to the sibling <plan>-archive.md (stubs stay); never
#                      rewrites text or table rows. Used by /closesess.
#   shape [PLAN] [--excess]
#                      report where the plan breaks the lean shape (long open
#                      rows, big banner / open task blocks, finished blocks
#                      still inline); exit 1 when anything is reported
#   mark              record that /closesess completed in THIS session
#                      (first line of .session-state/closesess-ran = session id)
#   mark --from-last   record that the previous session was reflected on
#                      (stamps reflected_by/reflected_at into last-session.json
#                      so the resume hook stops offering --from-last)
#
# Environment: CLAUDE_CODE_SESSION_ID (set by Claude Code in Bash tool
# commands), CLAUDE_PROJECT_DIR, CLAUDE_CONFIG_DIR. The Nix wrapper exports
# CONTINUITY_CHECK, SESSION_RUBRIC, TRANSCRIPT_LIB and MEMCHECK_SH.
#
# Read-only except: snapshot (writes the snapshot dir), mark (writes the marker
# or stamps the breadcrumb), archive (moves whole blocks from the plan into its
# archive file). Never edits memory or HANDOFF.md.
set -u
export LC_ALL=C.UTF-8 2>/dev/null || true

here="$(dirname -- "$0")"
usage() { gawk '/^set -u/ { exit } /^# / || /^#$/ { sub(/^# ?/, ""); print }' "$0" >&2; exit 2; }
die() { printf 'claude-closeout: %s\n' "$*" >&2; exit 2; }

proj="${CLAUDE_PROJECT_DIR:-}"
if [ -z "$proj" ]; then
  proj="$(git rev-parse --show-toplevel 2>/dev/null)" || proj=""
  [ -n "$proj" ] || proj="$PWD"
fi
state_dir="$proj/.session-state"
crumb="$state_dir/last-session.json"
snapdir="$state_dir/closeout-memsnap"
cfgdir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"

# Memory store for this repo, keyed like Claude Code: git-common-dir's parent
# with '/' -> '-' (shared by every worktree of the repo; may be a symlink into
# claude-runtime/shared-memory/).
memdir_default() {
  local root key
  if root="$(git -C "$proj" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
    root="$(dirname -- "$root")"
  else
    root="$(cd "$proj" 2>/dev/null && pwd -P)" || return 1
  fi
  key="$(printf '%s' "$root" | tr '/' '-')"
  printf '%s\n' "$cfgdir/projects/$key/memory"
}
resolve_memdir() {
  local d="${1:-}"
  [ -n "$d" ] || d="$(memdir_default)" || die "cannot resolve the memory store"
  [ -d "$d" ] || die "no memory store at $d"
  (cd -P -- "$d" && pwd)
}

tlib() { cat "${TRANSCRIPT_LIB:-$here/transcript-lib.jq}" 2>/dev/null || die "transcript-lib.jq not found"; }

current_transcript() {
  local sid="${CLAUDE_CODE_SESSION_ID:-}" f
  [ -n "$sid" ] || die "CLAUDE_CODE_SESSION_ID is not set (run this from a Claude Code Bash tool call)"
  for f in "$cfgdir"/projects/*/"$sid".jsonl; do
    [ -f "$f" ] && { printf '%s\n' "$f"; return 0; }
  done
  die "no transcript for session $sid under $cfgdir/projects"
}

cmd="${1:-}"
[ -n "$cmd" ] || usage
shift

case "$cmd" in
  check)
    cc="${CONTINUITY_CHECK:-$here/continuity-check.sh}"
    [ -r "$cc" ] || die "continuity-check not found"
    exec bash "$cc" "${1:-$proj}"
    ;;

  rubric)
    cat "${SESSION_RUBRIC:-$here/session-rubric.md}" 2>/dev/null || die "session rubric not found"
    ;;

  breadcrumb)
    if [ ! -f "$crumb" ]; then
      printf 'no breadcrumb (%s): the SessionEnd hook has not run in this worktree yet\n' "$crumb"
      exit 0
    fi
    jq -r --arg cur "${CLAUDE_CODE_SESSION_ID:-}" --argjson now "$(date -u +%s)" '
      def age: (($now - ((.ended_at_epoch // 0) | tonumber)) / 3600 | floor);
      "previous session: \(.session_id)  ended \(.ended_at) (\(age) h ago, reason \(.reason))",
      "transcript:       \(.transcript_path)",
      "closesess ran:    \(.closesess_ran)",
      (if .reflected_by then "reflected on by:  \(.reflected_by) at \(.reflected_at)" else empty end),
      "correction candidates (\(.correction_count // 0)):",
      (.correction_candidates[]? | "  - " + (gsub("\\s+"; " ") | .[0:300])),
      "",
      (if .session_id == $cur then "eligible for --from-last: NO (this breadcrumb is the CURRENT session)"
       elif .closesess_ran then "eligible for --from-last: NO (close-out already ran in that session)"
       elif .reflected_by then "eligible for --from-last: NO (already reflected on)"
       else "eligible for --from-last: YES" end)
    ' "$crumb" 2>/dev/null || die "unreadable breadcrumb $crumb"
    ;;

  digest)
    src="current"; tpath=""; only_corr=0; max=150
    while [ $# -gt 0 ]; do
      case "$1" in
        --current) src="current" ;;
        --from-last) src="last" ;;
        --transcript) src="path"; tpath="${2:-}"; shift ;;
        --corrections) only_corr=1 ;;
        --max) max="${2:-150}"; shift ;;
        *) usage ;;
      esac
      shift
    done
    case "$src" in
      current) tpath="$(current_transcript)" || exit 2 ;;
      last)
        [ -f "$crumb" ] || die "no breadcrumb at $crumb"
        tpath="$(jq -r '.transcript_path // empty' "$crumb")"
        ;;
    esac
    [ -n "$tpath" ] && [ -f "$tpath" ] || die "transcript not found: ${tpath:-<none>}"
    lib="$(tlib)" || exit 2
    printf '# digest of %s (%s bytes)\n' "$tpath" "$(wc -c <"$tpath")"
    # Human (U) lines are ALWAYS kept, from the whole transcript: in a long
    # session the real correction is often early, and a tail cap dropped it.
    # --max bounds only the assistant (A) lines (newest kept); with
    # --corrections there are no A lines, so every candidate is listed.
    if [ "$only_corr" = 1 ]; then
      jq -rR "$lib"'
        fromjson? // empty
        | (.timestamp // "")[0:16] as $ts
        | human_text | correction_like
        | "[U \($ts)] " + (gsub("\\s+"; " ") | .[0:400])' "$tpath" 2>/dev/null
    else
      jq -rR "$lib"'
        fromjson? // empty
        | (.timestamp // "")[0:16] as $ts
        | ( (human_text | "[U \($ts)] " + (gsub("\\s+"; " ") | .[0:600])),
            (assistant_text | "[A \($ts)] " + (gsub("\\s+"; " ") | .[0:400])) )' \
        "$tpath" 2>/dev/null \
        | awk -v max="$max" '
            { line[NR] = $0; if (substr($0, 1, 3) == "[A ") na++ }
            END {
              skip = na - max; seen = 0
              for (i = 1; i <= NR; i++) {
                if (substr(line[i], 1, 3) == "[A ") { seen++; if (seen <= skip) continue }
                print line[i]
              }
            }'
    fi
    ;;

  memdir)
    resolve_memdir "${1:-}"
    ;;

  snapshot)
    md="$(resolve_memdir "${1:-}")" || exit 2
    rm -rf -- "$snapdir"
    mkdir -p -- "$snapdir" || die "cannot create $snapdir"
    n=0
    for f in "$md"/*.md; do
      [ -f "$f" ] || continue
      cp -f -- "$f" "$snapdir/" && n=$((n + 1))
    done
    { printf 'memdir=%s\n' "$md"; printf 'session=%s\n' "${CLAUDE_CODE_SESSION_ID:-}"
      printf 'taken=%s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"; } >"$snapdir/.meta"
    ib=0; il=0
    [ -f "$md/MEMORY.md" ] && { ib="$(wc -c <"$md/MEMORY.md")"; il="$(wc -l <"$md/MEMORY.md")"; }
    printf 'snapshot: %s files from %s -> %s (index %s bytes / %s lines)\n' "$n" "$md" "$snapdir" "$ib" "$il"
    ;;

  memdiff)
    full=0
    [ "${1:-}" = "--full" ] && { full=1; shift; }
    md="$(resolve_memdir "${1:-}")" || exit 2
    [ -f "$snapdir/.meta" ] || die "no snapshot; run 'claude-closeout snapshot' at the start of the close-out"
    sb=0; sl=0; nb=0; nl=0
    [ -f "$snapdir/MEMORY.md" ] && { sb="$(wc -c <"$snapdir/MEMORY.md")"; sl="$(wc -l <"$snapdir/MEMORY.md")"; }
    [ -f "$md/MEMORY.md" ] && { nb="$(wc -c <"$md/MEMORY.md")"; nl="$(wc -l <"$md/MEMORY.md")"; }
    added=""; deleted=""; modified=""; plus=0; minus=0
    for f in "$md"/*.md; do
      [ -f "$f" ] || continue
      b="$(basename -- "$f")"
      if [ ! -f "$snapdir/$b" ]; then
        added="$added $b"; plus=$((plus + $(wc -l <"$f")))
      elif ! cmp -s "$snapdir/$b" "$f"; then
        modified="$modified $b"
        counts="$(diff -- "$snapdir/$b" "$f" | gawk '/^>/ { p++ } /^</ { m++ } END { printf "%d %d", p, m }')"
        plus=$((plus + ${counts% *})); minus=$((minus + ${counts#* }))
      fi
    done
    for f in "$snapdir"/*.md; do
      [ -f "$f" ] || continue
      b="$(basename -- "$f")"
      [ -f "$md/$b" ] || { deleted="$deleted $b"; minus=$((minus + $(wc -l <"$f"))); }
    done
    printf 'memory store: %s (snapshot %s)\n' "$md" "$(sed -n 's/^taken=//p' "$snapdir/.meta")"
    printf 'index MEMORY.md: %s -> %s bytes (%+d), %s -> %s lines (%+d)\n' "$sb" "$nb" $((nb - sb)) "$sl" "$nl" $((nl - sl))
    printf 'topic files added:   %s\n' "${added:- none}"
    printf 'topic files deleted: %s\n' "${deleted:- none}"
    printf 'files modified:      %s\n' "${modified:- none}"
    printf 'lines: +%s -%s\n' "$plus" "$minus"
    if [ -z "$added$deleted$modified" ]; then
      printf 'verdict: NO CHANGE\n'
    elif [ "$minus" -eq 0 ]; then
      printf 'verdict: APPEND-ONLY (no line modified or removed; check that no existing entry should have been revised instead)\n'
    else
      printf 'verdict: REVISED (existing lines modified or removed)\n'
    fi
    printf 'note: the store is shared by every worktree and account; changes made by other sessions since the snapshot also show here.\n'
    if [ "$full" = 1 ]; then
      printf '\n'
      diff -ruN -x .meta -- "$snapdir" "$md" 2>/dev/null | grep -v '^diff -ruN' || true
    fi
    ;;

  plan-head)
    p="${1:-}"
    if [ -z "$p" ]; then
      [ -s "$state_dir/active-plan" ] || die "no plan given and no $state_dir/active-plan pointer"
      p="$(head -n1 "$state_dir/active-plan")"
    fi
    case "$p" in /*) ;; *) [ -r "$p" ] || p="$proj/$p" ;; esac
    exec bash "${PLAN_HEAD:-$here/plan-head.sh}" "$p" "${2:-40000}"
    ;;

  archive | shape)
    p=""; flag=""
    for a in "$@"; do case "$a" in --*) flag="$a" ;; *) p="$a" ;; esac; done
    if [ -z "$p" ]; then
      [ -s "$state_dir/active-plan" ] || die "no plan given and no $state_dir/active-plan pointer"
      p="$(head -n1 "$state_dir/active-plan")"
    fi
    case "$p" in /*) ;; *) [ -r "$p" ] || p="$proj/$p" ;; esac
    exec bash "${PLAN_ARCHIVE:-$here/plan-archive.sh}" "$cmd" "$p" ${flag:+"$flag"}
    ;;

  mark)
    mkdir -p -- "$state_dir" || die "cannot create $state_dir"
    if [ "${1:-}" = "--from-last" ]; then
      [ -f "$crumb" ] || die "no breadcrumb at $crumb"
      tmp="$crumb.$$"
      jq --arg by "${CLAUDE_CODE_SESSION_ID:-unknown}" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '. + {reflected_by: $by, reflected_at: $at}' "$crumb" >"$tmp" && mv -f -- "$tmp" "$crumb" \
        || { rm -f -- "$tmp"; die "could not stamp $crumb"; }
      printf 'marked: previous session %s reflected on\n' "$(jq -r .session_id "$crumb")"
    else
      sid="${CLAUDE_CODE_SESSION_ID:-}"
      [ -n "$sid" ] || die "CLAUDE_CODE_SESSION_ID is not set (run this from a Claude Code Bash tool call)"
      printf '%s\n' "$sid" >"$state_dir/closesess-ran" || die "cannot write marker"
      printf 'marked: close-out ran in session %s\n' "$sid"
    fi
    ;;

  -h|--help|help) usage ;;
  *) usage ;;
esac
