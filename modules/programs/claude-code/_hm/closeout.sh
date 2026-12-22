#!/usr/bin/env bash
# closeout.sh - deterministic helpers for the /closesess command (installed as
# `claude-closeout`). The command does the judging; this script only computes
# facts so the judging starts from evidence, not from the model's recollection.
#
# Usage: claude-closeout <subcommand> [args]
#   check [DIR]        continuity check of the resume pointer + plan cursor
#                      (exit 1 when any WARN); DIR defaults to the project
#   rubric             print the session rubric (single KEEP/DROP source)
#   digest [--current | --transcript PATH] [--corrections] [--max N]
#                      compact view of a transcript: one line per human (U) and
#                      assistant (A) prose message, oldest first. EVERY U line
#                      of the whole transcript is kept; N (default 150) caps
#                      only the A lines (newest kept). --corrections keeps only
#                      human messages that look like corrections, all of them.
#                      Default source: --current.
#   memdir             print the resolved memory store directory for this repo
#   snapshot [MEMDIR]  copy the store's *.md to .session-state/closeout-memsnap/
#                      (taken at the START of a close-out)
#   done               mark the close-out COMPLETE for this session
#                      (.session-state/closeout-done/<sid> = epoch); the LAST
#                      action of /closesess, the auto-park end mark
#   memdiff [--full] [MEMDIR]
#                      compare the store against the snapshot: index bytes and
#                      lines before/after, topic files added/deleted/modified,
#                      changed-line counts; --full also prints the unified diff
#   plan-head [PLAN] [MAX_BYTES]
#                      bounded extract of a plan (banner, table, open task
#                      blocks, outline with line ranges); PLAN defaults to the
#                      plan CONTINUE.md names. Used by /next-task.
#   archive [PLAN] [--dry-run]
#                      move finished task blocks and old banner journal entries
#                      to the sibling <plan>-archive.md (stubs stay); never
#                      rewrites text or table rows. Used by /closesess.
#   shape [PLAN] [--excess]
#                      report where the plan breaks the lean shape (long open
#                      rows, big banner / open task blocks, finished blocks
#                      still inline); exit 1 when anything is reported
#   mark              DEPRECATED (shim S-MK): close-out state is CONTINUE.md
#                      (first line of .session-state/closesess-ran = session id)
#   continue write [--force] [FILE|-]
#                      validate, stamp and atomically replace
#                      .session-state/CONTINUE.md from the section body in FILE
#                      (default .session-state/CONTINUE.draft.md, deleted on
#                      success) or stdin; refuses in subagents, over 6 KB, and
#                      over another session's close-out while another claude
#                      process runs in this worktree (--force overrides that)
#   continue show [--inject SOURCE]
#                      print CONTINUE.md with the rendered age/commits header
#   continue check --sid SID [--since EPOCH]
#                      exit 0 when SID's close-out wrote it at/after EPOCH
#   continue decision --question Q --answer A [--notes N]
#                      record a decision (newest first) in "## Decisions + why"
#   continue plan      print the plan CONTINUE.md names (crossover: the
#                      active-plan pointer); exit 1 when none
#   continue import-handoff
#                      one-shot: seed a missing (or hook-only) CONTINUE.md
#                      from the old HANDOFF.md "## Next" (stamp by=import,
#                      never a close-out); refuses over a close-out
#   continue legacy [WORKTREE...]
#                      one-shot: move compact-*.md, resume-next.done,
#                      last-session.json and a day-old closesess-ran to
#                      .session-state/legacy/ (never deletes)
#
# Environment: CLAUDE_CODE_SESSION_ID (set by Claude Code in Bash tool
# commands; when unset, the id the SessionStart hook recorded for the
# ancestor claude process), CLAUDE_PROJECT_DIR, CLAUDE_CONFIG_DIR. The Nix wrapper exports
# CONTINUITY_CHECK, SESSION_RUBRIC, TRANSCRIPT_LIB, MEMCHECK_SH and CONTINUE_LIB.
#
# Read-only except: snapshot (writes the snapshot dir), done (the end mark), mark (writes the
# marker), archive (moves whole blocks from the plan into its
# archive file), continue write/decision/import-handoff (CONTINUE.md and its
# decisions archive), continue legacy (moves old state files to legacy/). Never edits memory or HANDOFF.md.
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
snapdir="$state_dir/closeout-memsnap"
cfgdir="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"

# CLAUDE_CODE_SESSION_ID is undocumented: when it is unset, fall back to the
# id the SessionStart hook recorded for our claude process (continue-lib.sh
# continue_sid_lookup), so write/decision/snapshot/digest all still get it.
if [ -z "${CLAUDE_CODE_SESSION_ID:-}" ] && . "${CONTINUE_LIB:-$here/continue-lib.sh}" 2>/dev/null \
  && _sid="$(continue_sid_lookup)"; then
  export CLAUDE_CODE_SESSION_ID="$_sid"
fi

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

# Like current_transcript, but never fatal: "" when there is none.
find_transcript() {
  local sid="${CLAUDE_CODE_SESSION_ID:-}" f
  [ -n "$sid" ] || return 0
  for f in "$cfgdir"/projects/*/"$sid".jsonl; do
    [ -f "$f" ] && { printf '%s\n' "$f"; return 0; }
  done
}

cmd="${1:-}"
[ -n "$cmd" ] || usage
shift

# default_plan -> the plan CONTINUE.md names (continue_plan_path; shim S-AP
# falls back to the .session-state/active-plan pointer, logged).
default_plan() {
  # shellcheck source=continue-lib.sh
  . "${CONTINUE_LIB:-$here/continue-lib.sh}" 2>/dev/null || return 1
  continue_plan_path "$proj"
}

case "$cmd" in
  check)
    cc="${CONTINUITY_CHECK:-$here/continuity-check.sh}"
    [ -r "$cc" ] || die "continuity-check not found"
    exec bash "$cc" "${1:-$proj}"
    ;;

  rubric)
    cat "${SESSION_RUBRIC:-$here/session-rubric.md}" 2>/dev/null || die "session rubric not found"
    ;;

  digest)
    src="current"; tpath=""; only_corr=0; max=150
    while [ $# -gt 0 ]; do
      case "$1" in
        --current) src="current" ;;
        --transcript) src="path"; tpath="${2:-}"; shift ;;
        --corrections) only_corr=1 ;;
        --max) max="${2:-150}"; shift ;;
        *) usage ;;
      esac
      shift
    done
    [ "$src" != current ] || tpath="$(current_transcript)" || exit 2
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
    # The close-out has started: mark it for this session (the auto-park hook
    # stops re-asking; `continue write` keeps decisions captured from now on).
    if [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] && . "${CONTINUE_LIB:-$here/continue-lib.sh}" 2>/dev/null \
      && continue_closeout_mark "$proj" "$CLAUDE_CODE_SESSION_ID"; then
      printf 'close-out started: marked for session %s\n' "$(printf '%s' "$CLAUDE_CODE_SESSION_ID" | cut -c1-8)"
    fi
    ;;

  done)
    # The end mark: the auto-park watcher clears a session only after it, so
    # it must be the very last thing /closesess does. Same sid resolution as
    # snapshot (CLAUDE_CODE_SESSION_ID, else the id recorded for our process).
    sid="${CLAUDE_CODE_SESSION_ID:-}"
    [ -n "$sid" ] || die "done: no session id (CLAUDE_CODE_SESSION_ID unset and none recorded for this claude process)"
    case "$sid" in */* | .*) die "done: bad session id $sid" ;; esac
    . "${CONTINUE_LIB:-$here/continue-lib.sh}" 2>/dev/null || die "continue-lib.sh not found"
    # Refuse an end mark the watcher would not accept (its gate: start mark <=
    # CONTINUE.md stamp <= end mark, stamp by this sid): a session that skips
    # `continue write` ("the file is still accurate") would otherwise sit
    # WAITING forever with a done mark that never counts.
    sid8="$(printf '%s' "$sid" | cut -c1-8)"
    started="$(continue_closeout_started "$proj" "$sid")" ||
      die "done: no close-out start mark for session $sid8; run the closesess skill (its 'claude-closeout snapshot' step marks the start), then 'claude-closeout continue write', then done"
    cf="$state_dir/CONTINUE.md"
    [ -f "$cf" ] || die "done: no CONTINUE.md; run 'claude-closeout continue write' first"
    [ -z "$(continue_stamp "$cf" by)" ] ||
      die "done: CONTINUE.md was not written by a close-out (by=$(continue_stamp "$cf" by)); run 'claude-closeout continue write' first"
    cs="$(continue_stamp "$cf" sid)"
    [ "$cs" = "$sid" ] ||
      die "done: CONTINUE.md was written by session $(printf '%s' "$cs" | cut -c1-8), not $sid8; run 'claude-closeout continue write' (even when its content is still accurate)"
    ce="$(continue_stamp "$cf" epoch)"
    case "$ce" in '' | *[!0-9]*) die "done: CONTINUE.md stamp has no epoch; run 'claude-closeout continue write' first" ;; esac
    [ "$ce" -ge "$started" ] ||
      die "done: CONTINUE.md predates this close-out's start ($ce < $started); run 'claude-closeout continue write' (even when its content is still accurate)"
    continue_closeout_done_mark "$proj" "$sid" || die "done: cannot write $state_dir/closeout-done/$sid"
    printf 'close-out done: marked for session %s\n' "$(printf '%s' "$sid" | cut -c1-8)"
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
      p="$(default_plan)" || die "no plan given and CONTINUE.md names none (no '- Plan:' line in ## Where)"
    fi
    case "$p" in /*) ;; *) [ -r "$p" ] || p="$proj/$p" ;; esac
    exec bash "${PLAN_HEAD:-$here/plan-head.sh}" "$p" "${2:-40000}"
    ;;

  archive | shape)
    p=""; flag=""
    for a in "$@"; do case "$a" in --*) flag="$a" ;; *) p="$a" ;; esac; done
    if [ -z "$p" ]; then
      p="$(default_plan)" || die "no plan given and CONTINUE.md names none (no '- Plan:' line in ## Where)"
    fi
    case "$p" in /*) ;; *) [ -r "$p" ] || p="$proj/$p" ;; esac
    exec bash "${PLAN_ARCHIVE:-$here/plan-archive.sh}" "$cmd" "$p" ${flag:+"$flag"}
    ;;

  mark)
    mkdir -p -- "$state_dir" || die "cannot create $state_dir"
    sid="${CLAUDE_CODE_SESSION_ID:-}"
    [ -n "$sid" ] || die "CLAUDE_CODE_SESSION_ID is not set (run this from a Claude Code Bash tool call)"
    # Shim S-MK (plan 074, removed in S9): old /closesess bodies still call
    # this. Auto-park no longer reads closesess-ran (only the CONTINUE.md stamp
    # and the close-out marks count as a close-out).
    printf '%s\n' "$sid" >"$state_dir/closesess-ran" || die "cannot write marker"
    printf 'deprecated: close-out state is .session-state/CONTINUE.md (claude-closeout continue write); marked session %s for old readers\n' "$sid"
    ;;

  continue)
    # shellcheck source=continue-lib.sh
    . "${CONTINUE_LIB:-$here/continue-lib.sh}" || die "continue-lib.sh not found"
    sub="${1:-}"; [ $# -gt 0 ] && shift
    case "$sub" in
      write)
        # A subagent is refused by the decision-hook guard (PreToolUse Bash,
        # hook JSON agent_id). No env var can tell: CLAUDE_CODE_CHILD_SESSION
        # is set in the main session's Bash env too (CC 2.1.332).
        [ -n "${CLAUDE_CODE_SESSION_ID:-}" ] || die "CLAUDE_CODE_SESSION_ID is not set (run this from a Claude Code Bash tool call)"
        [ "${1:-}" = --force ] && { export CONTINUE_FORCE=1; shift; }
        src="${1:-$state_dir/CONTINUE.draft.md}"
        if [ "$src" = - ]; then
          tmpb="$(mktemp)"; cat >"$tmpb"
          continue_write "$proj" "$tmpb" "$(find_transcript)"; rc=$?
          rm -f -- "$tmpb"; exit "$rc"
        fi
        [ -f "$src" ] || die "continue write: no body file $src (Write it first, or pipe the body to 'continue write -')"
        continue_write "$proj" "$src" "$(find_transcript)" || exit 1
        [ "$(basename -- "$src")" = CONTINUE.draft.md ] && rm -f -- "$src"
        exit 0
        ;;
      show)
        isrc=show
        [ "${1:-}" = --inject ] && isrc="${2:-show}"
        continue_render "$proj" "$isrc" || { printf 'No CONTINUE.md in this worktree yet (%s).\n' "$state_dir/CONTINUE.md"; exit 1; }
        ;;
      check)
        csid=""; since=0
        while [ $# -gt 0 ]; do
          case "$1" in
            --sid) csid="${2:-}"; shift ;;
            --since) since="${2:-0}"; shift ;;
            *) usage ;;
          esac
          shift
        done
        [ -n "$csid" ] || die "continue check: --sid SID is required"
        continue_written_by "$state_dir/CONTINUE.md" "$csid" "$since"
        ;;
      decision)
        q=""; a=""; n=""
        while [ $# -gt 0 ]; do
          case "$1" in
            --question) q="${2:-}"; shift ;;
            --answer) a="${2:-}"; shift ;;
            --notes) n="${2:-}"; shift ;;
            *) usage ;;
          esac
          shift
        done
        [ -n "$q" ] && [ -n "$a" ] || die "continue decision: --question and --answer are required"
        id="manual-$(date +%s)-$$"
        continue_add_decision "$proj" "$id" manual "$(continue_decision_entry "$id" "$q" "$a" "$n")" \
          || die "continue decision: could not write $state_dir/CONTINUE.md"
        printf 'decision recorded in %s\n' "$state_dir/CONTINUE.md"
        ;;
      plan) continue_plan_path "$proj" ;;
      import-handoff) continue_import_handoff "$proj" ;;
      legacy)
        if [ $# -eq 0 ]; then continue_legacy "$proj"; exit $?; fi
        rc=0; for wt in "$@"; do continue_legacy "$wt" || rc=1; done; exit "$rc"
        ;;
      *) usage ;;
    esac
    ;;

  -h|--help|help) usage ;;
  *) usage ;;
esac
