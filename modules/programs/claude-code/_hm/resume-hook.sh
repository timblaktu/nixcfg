# Claude Code SessionStart plan-rehydration hook (nixcfg plan 044 T3, plan 072 T3).
#
# Surfaces a lean, FACTUAL resume payload as hookSpecificOutput.additionalContext
# so a fresh/resumed/cleared/compacted session re-acquires "what plan, which task,
# next step" with zero clipboard paste. This is the PUSH half of a dual-channel
# design (CC #10373: SessionStart stdout can silently fail to inject); the
# readable .session-state/active-plan + .session-state/HANDOFF.md files and the
# next-task skill are the PULL backstop, so this hook is never load-bearing alone.
#
# Sources (matcher startup|resume|clear|compact; `clear` is the common reset):
#   B  .session-state/active-plan -> the current task heading + first paragraph
#   A  .session-state/HANDOFF.md "## Next" section (TOGETHER with B, not instead)
#   V  breadcrumb verdict from .session-state/last-session.json (written by the
#      SessionEnd hook): one line when the previous session skipped /closesess,
#      has possible corrections, and was not yet reflected on via
#      `/closesess --from-last` (which stamps reflected_by)
#   W  continuity-check WARN lines (pointer, branch, cursor, shadow copies)
#   C  latest OTHER per-cwd transcript's last assistant text: fallback ONLY when
#      neither B nor A produced anything
# Total output is bounded (each part truncated, overall under ~9000 chars, below
# the hook-output cap). Always exits 0. Emits ONLY the JSON payload, no stray
# plain stdout (plain stdout ALSO enters model context). Memory facts are never
# duplicated here; native auto-memory already injects them.
#
# Env from the Nix wrapper: PATH (jq, fd, coreutils, gawk, gnugrep, git, bash),
# CONTINUITY_CHECK (path to continuity-check.sh; optional).

set -u

stdin_json="$(cat)"

# Plan 045 T5/D7: no-op under the headless unattended burndown driver.
# `run-tasks-<account>` drives each task via its own `claude -p "<prompt>"`, and a
# fresh `-p` session fires SessionStart with source=startup (empirically verified
# 2026-06-21), which this hook's matcher also matches. Without this guard the hook
# would re-inject the active-plan task block on top of the driver's own task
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

# --- B: explicit plan pointer -> current task ---
part_b=""
active_plan_file="$state_dir/active-plan"
if [ -f "$active_plan_file" ]; then
  plan_rel="$(head -n1 "$active_plan_file" 2>/dev/null | tr -d '[:space:]')"
  if [ -n "$plan_rel" ]; then
    case "$plan_rel" in
      /*) plan_path="$plan_rel" ;;
      *)  plan_path="$proj/$plan_rel" ;;
    esac
    if [ -f "$plan_path" ]; then
      # Prefer the first "### ...TASK:IN_PROGRESS" section, else the first
      # "### ...TASK:PENDING" section: its heading plus its FIRST paragraph
      # (by convention the Depends/DoD lines). The rest of the block is read
      # on demand from the plan (/next-task reads it anyway), so it is not
      # paid for in every session's startup context (plan 072 T14).
      task_block="$(awk '
        function grab(file, status,   line, found, out, body) {
          found = 0; out = ""; body = 0
          while ((getline line < file) > 0) {
            if (!found) {
              if (line ~ /^### / && line ~ ("TASK:" status)) { found = 1; out = line }
              continue
            }
            if (line ~ /^### /) break
            if (line ~ /^[[:space:]]*$/) { if (body) break; continue }
            body = 1
            out = out "\n" line
          }
          close(file)
          return out
        }
        BEGIN {
          b = grab(ARGV[1], "IN_PROGRESS")
          if (b == "") b = grab(ARGV[1], "PENDING")
          printf "%s", b
          exit
        }' "$plan_path" 2>/dev/null)"
      # Fallback for plans without "###" task sections: the first actionable
      # progress-table row.
      if [ -z "$task_block" ]; then
        task_block="$(awk '/^[[:space:]]*\|/ && /TASK:IN_PROGRESS/ { print; exit }' "$plan_path" 2>/dev/null)"
        [ -n "$task_block" ] || task_block="$(awk '/^[[:space:]]*\|/ && /TASK:PENDING/ { print; exit }' "$plan_path" 2>/dev/null)"
      fi
      if [ -n "$task_block" ]; then
        task_block="$(printf '%s' "$task_block" | trunc 1200 "$plan_path")"
        part_b="The active plan for this worktree is ${plan_rel} (resolved path: ${plan_path}). The current task is the first IN_PROGRESS (else PENDING) task in that plan; its heading and opening paragraph follow. Read its full task block in the plan before working on it. The plan file is the source of truth for task status; the next-task skill acts on it.

${task_block}"
      fi
    fi
  fi
fi

# --- A: distilled handoff (together with B) ---
part_a=""
handoff="$state_dir/HANDOFF.md"
if [ -f "$handoff" ] && [ -s "$handoff" ]; then
  # Only the "## Next" section (what to do now) is injected; the full handoff
  # is one Read away (plan 072 T14). Handoffs without that heading fall back
  # to their opening text.
  handoff_next="$(awk '
    /^## / { if (inside) exit; if ($0 ~ /^## Next/) { inside = 1; print; next } }
    inside { print }' "$handoff" 2>/dev/null)"
  if [ -n "$handoff_next" ]; then
    handoff_txt="$(printf '%s' "$handoff_next" | trunc 1200 "$handoff")"
    handoff_what='Its "## Next" section follows; read the whole file for what was done and the notify map'
  else
    handoff_txt="$(trunc 1200 "$handoff" <"$handoff")"
    handoff_what='Its opening follows; read the whole file for the rest'
  fi
  hmod="$(date -u -r "$handoff" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
  part_a="A distilled handoff exists for this worktree at ${handoff} (last modified ${hmod:-unknown}). If it disagrees with the plan file, the plan file wins. ${handoff_what}:

${handoff_txt}"
fi

# --- V: breadcrumb verdict (previous session skipped close-out) ---
part_v=""
crumb="$state_dir/last-session.json"
if [ "$source_kind" != "compact" ] && [ -f "$crumb" ]; then
  part_v="$(jq -r --arg cur "$cur_sid" --argjson now "$(date -u +%s)" '
    select(.session_id != $cur)
    | select(((.ended_at_epoch // 0) | tonumber) > ($now - 7 * 86400))
    | select(.closesess_ran == false)
    | select(.reflected_by == null)
    | select((.correction_count // 0) > 0)
    | "Last session ended without close-out and has \(.correction_count) possible corrections. Run `/closesess --from-last` to reflect on it."
  ' "$crumb" 2>/dev/null)"
fi

# --- W: continuity-check WARN lines ---
part_w=""
if [ -f "$active_plan_file" ] && [ -n "${CONTINUITY_CHECK:-}" ] && [ -r "${CONTINUITY_CHECK}" ]; then
  part_w="$(timeout 5 bash "$CONTINUITY_CHECK" "$proj" 2>/dev/null | grep '^WARN:' | head -n 6)"
  [ -n "$part_w" ] && part_w="Continuity check found problems (fix before relying on the resume pointer):
${part_w}"
fi

# --- C: transcript fallback, only when neither B nor A produced anything ---
part_c=""
if [ -z "$part_b" ] && [ -z "$part_a" ] && [ -n "$cur_transcript" ]; then
  tdir="$(dirname "$cur_transcript")"
  if [ -d "$tdir" ]; then
    latest="$(fd -I -e jsonl . "$tdir" -d 1 --exec stat --printf '%Y %n\n' 2>/dev/null \
      | grep -v -F "$cur_transcript" \
      | sort -n -r | head -n1 | cut -d' ' -f2-)"
    if [ -n "$latest" ] && [ -f "$latest" ]; then
      last_text="$(tail -n 2000 "$latest" 2>/dev/null | jq -R 'fromjson? // empty' 2>/dev/null \
        | jq -rs '[ .[] | select(.type=="assistant") | .message.content[]? | select(.type=="text") | .text ] | last // empty' 2>/dev/null)"
      if [ -n "$last_text" ]; then
        last_text="$(printf '%s' "$last_text" | trunc 3000 "$latest")"
        part_c="No .session-state/active-plan pointer or .session-state/HANDOFF.md was found for this worktree. The most recent prior session in this directory ended with the following assistant message, surfaced as a fallback (it may be stale):

${last_text}"
      fi
    fi
  fi
fi

# --- Assemble: I, B, A, V, W, C (empty parts skipped; the INBOX notice leads) ---
ctx=""
for part in "$part_i" "$part_b" "$part_a" "$part_v" "$part_w" "$part_c"; do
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
