# Claude Code SessionStart continuation hook (plans 044, 072, 074).
#
# Injects, as hookSpecificOutput.additionalContext, what a fresh / cleared /
# compacted / resumed session needs to continue: the ONE continuation file
# .session-state/CONTINUE.md, rendered by continue-lib.sh with a computed
# header (age, commits since, branch change, stale flag). The PUSH half of a
# dual-channel design (CC #10373: SessionStart output can silently fail to
# inject); /next-task reading CONTINUE.md is the PULL backstop.
#
# Parts (matcher startup|resume|clear|compact; `clear` is the common reset):
#   I    unread cross-session inbox messages (leads when present)
#   W    one-line warning when another claude process runs in this worktree
#   N   .session-state/CONTINUE.md (or a one-line "none yet" in a worktree
#        that has a .session-state/ directory)
#   S-A  crossover shim: HANDOFF.md "## Next" when it is newer than the
#        CONTINUE.md close-out stamp; logged, removed in plan 074 S9
# Bounded (CONTINUE body <= 6000 chars, shim <= 1200), always exits 0, emits
# ONLY the JSON payload (plain stdout would also enter model context).
#
# Env from the Nix wrapper: PATH (jq, fd, coreutils, gawk, gnugrep, git, bash),
# INBOX_LIB, CONTINUE_LIB.

set -u

stdin_json="$(cat)"

# Plan 045 T5/D7: no-op under the headless unattended burndown driver.
# `run-tasks-<account>` drives each task via its own `claude -p "<prompt>"`, and a
# fresh `-p` session fires SessionStart with source=startup (empirically verified
# 2026-06-21), which this hook's matcher also matches. Without this guard the hook
# would re-inject the continuation context on top of the driver's own task
# prompt (double-drive). The driver exports CLAUDE_BURNDOWN=1, which propagates
# to this hook subprocess; honor it by emitting nothing.
if [ "${CLAUDE_BURNDOWN:-}" = "1" ]; then
  exit 0
fi

jget() { printf '%s' "$stdin_json" | jq -r "$1 // empty" 2>/dev/null; }
source_kind="$(jget .source)"
cur_sid="$(jget .session_id)"
cur_transcript="$(jget .transcript_path)"

proj="${CLAUDE_PROJECT_DIR:-$PWD}"
state_dir="$proj/.session-state"

# --- I: cross-session inbox bus: surface unread messages at session start ---
# The per-worktree message bus lives at .session-state/inbox/from-<sender>/*.md
# (see .session-state/inbox/README.md). This scan makes EVERY session bus-aware
# with no per-worktree opt-in: if any unread message exists, the INBOX notice
# leads the injected context (and is emitted alone if there is nothing else).
# The scan lives in inbox-lib.sh (shared with the Stop/UserPromptSubmit inbox
# hooks); the files announced here are recorded as surfaced for this session,
# so those hooks only react to messages that arrive later.
part_i=""
inbox_lib="${INBOX_LIB:-$(dirname -- "$0")/inbox-lib.sh}"
if [ -d "$state_dir/inbox" ] && [ -r "$inbox_lib" ]; then
  # shellcheck source=/dev/null
  . "$inbox_lib"
  unread_files="$(inbox_unread "$state_dir")"
  if [ -n "$unread_files" ]; then
    unread="$(printf '%s\n' "$unread_files" | inbox_count)"
    senders="$(printf '%s\n' "$unread_files" | inbox_senders)"
    part_i="INBOX: you have ${unread} unread cross-session message(s) from: ${senders}. Process them NOW, before any other work (including /next-task), then continue the task. $(inbox_protocol)"
    printf '%s\n' "$unread_files" | inbox_mark_surfaced "$state_dir" "$cur_sid"
  fi
fi

# Truncate stdin to N characters (UTF-8 safe), appending a pointer when cut.
trunc() {
  jq -Rrs --argjson n "$1" --arg where "$2" \
    'if length > $n then .[0:$n] + "\n[... truncated; read the full text at " + $where + "]" else . end' \
    2>/dev/null
}

# --- N: the continuation file .session-state/CONTINUE.md ---
# Rendered by continue-lib.sh (the one parser): a computed header (age,
# commits since, dirty files, branch change, stale flag, compact/resume note,
# previous transcript) followed by the file body, bounded.
part_n=""
continue_lib="${CONTINUE_LIB:-$(dirname -- "$0")/continue-lib.sh}"
cfile="$state_dir/CONTINUE.md"
stamp_epoch=0
if [ -r "$continue_lib" ]; then
  # shellcheck source=/dev/null
  . "$continue_lib"
  if [ -f "$cfile" ]; then
    part_n="$(continue_render "$proj" "${source_kind:-startup}" 2>/dev/null)"
    stamp_epoch="$(continue_stamp "$cfile" epoch 2>/dev/null)"
    case "$stamp_epoch" in '' | *[!0-9]*) stamp_epoch=0 ;; esac
  fi
fi

# --- S-A (crossover shim): HANDOFF.md "## Next" from sessions that still run
# the old /closesess body. Shown only when HANDOFF.md is newer than the
# CONTINUE.md close-out stamp (or there is no close-out stamp). Each use is
# logged to $XDG_RUNTIME_DIR/claude-continuity-compat.log. Remove (plan 074
# S9) once every claude process started after the S7 switch and the log shows
# no S-A line.
part_a=""
handoff="$state_dir/HANDOFF.md"
if [ -s "$handoff" ]; then
  hm_epoch="$(stat -c %Y -- "$handoff" 2>/dev/null || printf 0)"
  if [ "$hm_epoch" -gt "$stamp_epoch" ]; then
    handoff_next="$(awk '
      /^## / { if (inside) exit; if ($0 ~ /^## Next/) { inside = 1; print; next } }
      inside { print }' "$handoff" 2>/dev/null)"
    if [ -n "$handoff_next" ]; then
      handoff_txt="$(printf '%s' "$handoff_next" | trunc 1200 "$handoff")"
    else
      handoff_txt="$(trunc 1200 "$handoff" <"$handoff")"
    fi
    hmod="$(date -u -d "@$hm_epoch" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
    if [ -n "$part_n" ]; then hwhy="it is newer than CONTINUE.md's close-out stamp"; else hwhy="this worktree has no CONTINUE.md close-out yet"; fi
    part_a="CROSSOVER FALLBACK: an old-style handoff exists at ${handoff} (last modified ${hmod:-unknown}); it is shown because ${hwhy}. Its next step follows; the close-out now writes .session-state/CONTINUE.md instead:

${handoff_txt}"
    # S8: offer the one-shot import when no close-out (and no import) has
    # written CONTINUE.md yet, so the next start reads one file.
    cby=""; [ -f "$cfile" ] && command -v continue_stamp >/dev/null 2>&1 && cby="$(continue_stamp "$cfile" by 2>/dev/null)"
    if [ ! -f "$cfile" ] || { [ -n "$cby" ] && [ "$cby" != import ]; }; then
      part_a="$part_a

To carry this into the new format once, run \`claude-closeout continue import-handoff\` (seeds .session-state/CONTINUE.md from it; not a close-out)."
    fi
    if command -v continuity_compat_log >/dev/null 2>&1; then
      continuity_compat_log S-A "$proj" "$cur_sid"
    fi
  fi
fi

if [ -z "$part_n" ] && [ -d "$state_dir" ]; then
  part_n="No CONTINUE.md in this worktree yet (.session-state/CONTINUE.md); /closesess writes it."
fi

# --- W: warn-only check for another claude session in this worktree (plan 074
# section 7: no lock, nothing blocked). A claude process is one whose comm is
# .claude-wrapped (the Nix-wrapped binary); it counts when its cwd lies in the
# same git worktree (same toplevel, so a nested worktree does not match). Our
# own process is CLAUDE_PID, else the nearest .claude-wrapped ancestor.
# CONTINUE_PROC_ROOT is a test seam (default /proc).
part_w=""
proc_root="${CONTINUE_PROC_ROOT:-/proc}"
self_pid="${CLAUDE_PID:-}"
case "$self_pid" in '' | *[!0-9]*)
  self_pid="" wp="$PPID" wi=0
  while [ "${wp:-0}" -gt 1 ] && [ "$wi" -lt 8 ]; do
    if [ "$(cat "$proc_root/$wp/comm" 2>/dev/null)" = ".claude-wrapped" ]; then self_pid="$wp"; break; fi
    wp="$(awk '/^PPid:/ { print $2 }' "$proc_root/$wp/status" 2>/dev/null)" wi=$((wi + 1))
  done ;;
esac
proj_top="$(git -C "$proj" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$proj")"
others=""
for commf in "$proc_root"/[0-9]*/comm; do
  [ "$(cat "$commf" 2>/dev/null)" = ".claude-wrapped" ] || continue
  pdir="${commf%/comm}" pid="${pdir##*/}"
  [ "$pid" = "$self_pid" ] && continue
  pcwd="$(readlink -- "$pdir/cwd" 2>/dev/null)" || continue
  case "$pcwd/" in "$proj_top"/*) ;; *) continue ;; esac
  ptop="$(git -C "$pcwd" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$proj_top")"
  [ "$ptop" = "$proj_top" ] && others="$others $pid"
done
if [ -n "$others" ]; then
  part_w="WARNING: another claude session already runs in this worktree (pid${others}). Two sessions in one worktree race on git and on .session-state/; tell the owner, and prefer a separate worktree. Nothing is blocked."
fi

# --- Assemble: I, W, N, S-A (empty parts skipped; the INBOX notice leads) ---
ctx=""
for part in "$part_i" "$part_w" "$part_n" "$part_a"; do
  [ -n "$part" ] || continue
  if [ -n "$ctx" ]; then
    ctx="${ctx}

---

${part}"
  else
    ctx="$part"
  fi
done

[ -n "$ctx" ] || exit 0
jq -n --arg ctx "$ctx" \
  '{hookSpecificOutput:{hookEventName:"SessionStart",additionalContext:$ctx}}'
exit 0
