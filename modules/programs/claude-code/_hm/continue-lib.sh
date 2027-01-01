# continue-lib.sh - the ONE parser and writer of .session-state/CONTINUE.md,
# the file a fresh session continues from. Sourced by closeout.sh
# (`claude-closeout continue ...`) and by the hooks that read or touch the file
# (resume injector, autopark, decision capture), so the format exists once.
#
# File layout (exact headings, in this order):
#   line 1  <!-- continue v1 written=ISO epoch=N sid=SID head=SHA branch=B transcript=PATH -->
#           (a file created by a hook before any close-out has
#            <!-- continue v1 written= sid= by=hook --> and never counts)
#   line 2  # CONTINUE - <repo>
#   line 4  Written <local time> by session <sid8> on <branch> at <head7>. ...
#   ## Now / ## Next / ## Where / ## Decisions + why / ## Owner said (latest) /
#   ## Open threads / ## Proven vs claimed
# Next must be non-empty; Where must hold "- Worktree:"; an optional
# "- Plan: /abs/path (task T..)" names the plan. Hard cap 6 KB, not counting
# "## Owner said (latest)": that section is HOOK-OWNED (the UserPromptSubmit
# capture keeps the owner's last few prompts there, each line ending
# "<!-- o:EPOCH -->"); `continue write` always keeps the file's copy and ignores
# one in the body, so the model never edits it.
#
# Needs on PATH: gawk, git, coreutils (date, mktemp, mv, wc, tr), flock
# (util-linux; optional - without it writes are unlocked).

CONTINUE_CAP=${CONTINUE_CAP:-6144}
CONTINUE_DECISIONS_BUDGET=${CONTINUE_DECISIONS_BUDGET:-3072}
CONTINUE_SECTION_BUDGET=${CONTINUE_SECTION_BUDGET:-1536}
CONTINUE_STALE_SECS=${CONTINUE_STALE_SECS:-259200}
CONTINUE_INJECT_MAX=${CONTINUE_INJECT_MAX:-8000}
CONTINUE_OWNER_KEEP=${CONTINUE_OWNER_KEEP:-5}
CONTINUE_OWNER_CHARS=${CONTINUE_OWNER_CHARS:-300}
CONTINUE_OWNER_PASTE=${CONTINUE_OWNER_PASTE:-1500}
CONTINUE_OWNER_HEADING="Owner said (latest)"
CONTINUE_HEADINGS="Now|Next|Where|Decisions + why|Owner said (latest)|Open threads|Proven vs claimed"
# Sections a body may omit: Decisions (kept from the file) and Owner said (hook-owned).
CONTINUE_OPTIONAL="Decisions + why|Owner said (latest)"

continue_now() { printf '%s\n' "${CONTINUE_NOW:-$(date +%s)}"; }

# continuity_compat_log SHIM WORKTREE [SID] - one line per crossover-shim use,
# so "the shim is unused" is measurable before it is removed.
continuity_compat_log() {
  local d="${XDG_RUNTIME_DIR:-/tmp}"
  printf '%s %s %s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "${3:-}" \
    >>"$d/claude-continuity-compat.log" 2>/dev/null || true
}

# continue_stamp FILE KEY -> value of KEY in the line-1 stamp ("" when absent).
# transcript= is last and may contain spaces, so it runs to the closing " -->".
continue_stamp() {
  [ -f "$1" ] || return 0
  head -n1 -- "$1" | gawk -v k="$2" '
    !/^<!-- continue v1 / { exit }
    {
      s = $0; sub(/ -->[[:space:]]*$/, "", s)
      if (k == "transcript") { if (match(s, / transcript=/)) print substr(s, RSTART + 12); exit }
      sub(/ transcript=.*$/, "", s)
      n = split(s, a, " ")
      for (i = 1; i <= n; i++) if (index(a[i], k "=") == 1) { print substr(a[i], length(k) + 2); exit }
    }'
}

# continue_headings FILE -> the "## " headings outside code fences, one per line.
continue_headings() {
  gawk '/^```/ { f = !f; next } !f && /^## / { sub(/^## /, ""); sub(/[[:space:]]+$/, ""); print }' "$1"
}

# continue_section FILE NAME -> the body of "## NAME" (outside fences), with
# leading and trailing blank lines dropped.
continue_section() {
  gawk -v want="$2" '
    /^```/ { f = !f }
    !f && /^## / { h = $0; sub(/^## /, "", h); sub(/[[:space:]]+$/, "", h); on = (h == want); next }
    on { buf[++n] = $0 }
    END {
      s = 1; while (s <= n && buf[s] ~ /^[[:space:]]*$/) s++
      e = n; while (e >= s && buf[e] ~ /^[[:space:]]*$/) e--
      for (i = s; i <= e; i++) print buf[i]
    }' "$1"
}

# continue_plan_path PROJ -> the plan named by CONTINUE.md "- Plan:" (absolute,
# existing). A "- Plan:" that names a missing file (plan archived or moved) is
# a WARN on stderr and exit 1, never a fallback: the old pointer could open the
# wrong plan. Only with no "- Plan:" line at all: the crossover pointer
# .session-state/active-plan (shim S-AP, logged). Exit 1 when nothing is found.
continue_plan_path() {
  local proj="$1" f="$1/.session-state/CONTINUE.md" p=""
  if [ -f "$f" ]; then
    p="$(continue_section "$f" Where | gawk '
      /^[[:space:]]*-[[:space:]]+Plan:/ {
        s = $0; sub(/^[[:space:]]*-[[:space:]]+Plan:[[:space:]]*/, "", s)
        gsub(/`/, "", s); sub(/[[:space:]]+\(.*$/, "", s); sub(/[[:space:]]+$/, "", s)
        print s; exit
      }')"
    if [ -n "$p" ]; then
      [ -f "$p" ] && { printf '%s\n' "$p"; return 0; }
      printf 'continue: WARN CONTINUE.md names "- Plan: %s", which does not exist (archived or moved?); no plan used - fix the "- Plan:" line\n' "$p" >&2
      return 1
    fi
  fi
  if [ -s "$proj/.session-state/active-plan" ]; then
    p="$(head -n1 -- "$proj/.session-state/active-plan")"
    case "$p" in /*) ;; *) p="$proj/$p" ;; esac
    if [ -f "$p" ]; then
      continuity_compat_log S-AP "$proj" "${CLAUDE_CODE_SESSION_ID:-}"
      printf '%s\n' "$p"; return 0
    fi
  fi
  return 1
}

# continue_written_by FILE SID SINCE_EPOCH -> exit 0 when the stamp says SID
# wrote the file by close-out at or after SINCE_EPOCH; prints the reason.
# The stamp, not the mtime, decides: a decision-hook edit never counts.
continue_written_by() {
  local f="$1" sid="$2" since="${3:-0}" s_sid s_by s_ep
  [ -f "$f" ] || { printf 'no CONTINUE.md\n'; return 1; }
  head -n1 -- "$f" | grep -q '^<!-- continue v1 ' || { printf 'no stamp on line 1\n'; return 1; }
  s_by="$(continue_stamp "$f" by)"; s_sid="$(continue_stamp "$f" sid)"; s_ep="$(continue_stamp "$f" epoch)"
  [ -z "$s_by" ] || { printf 'stamp by=%s is not a close-out\n' "$s_by"; return 1; }
  [ -n "$sid" ] && [ "$s_sid" = "$sid" ] || { printf 'written by session %s, not %s\n' "${s_sid:-?}" "$sid"; return 1; }
  case "$s_ep" in '' | *[!0-9]*) printf 'stamp has no epoch\n'; return 1 ;; esac
  [ "$s_ep" -ge "$since" ] || { printf 'written at %s, before %s\n' "$s_ep" "$since"; return 1; }
  printf 'written by %s at %s\n' "$sid" "$s_ep"
}

# _continue_locked LOCKFILE CMD... - run CMD under a short exclusive lock.
_continue_locked() {
  local lock="$1"; shift
  if command -v flock >/dev/null 2>&1; then
    ( flock -w 5 9 || { printf 'continue: lock busy: %s\n' "$lock" >&2; exit 1; }; "$@" ) 9>"$lock"
  else
    "$@"
  fi
}

# _continue_trim_decisions SECTION_FILE ARCHIVE - when the Decisions section is
# over budget, move the oldest entries (bottom; entries are newest-first) to
# the append-only archive until it fits. An entry is a "- " line plus its
# continuation lines.
_continue_trim_decisions() {
  local sec="$1" arch="$2" keep moved
  [ "$(wc -c <"$sec")" -gt "$CONTINUE_DECISIONS_BUDGET" ] || return 0
  keep="$(mktemp)"; moved="$(mktemp)"
  gawk -v budget="$CONTINUE_DECISIONS_BUDGET" -v keepf="$keep" -v movef="$moved" '
    /^- / { n++ } { if (n == 0) n = 1; e[n] = e[n] $0 "\n" }
    END {
      tot = 0
      for (i = 1; i <= n; i++) {
        if (tot + length(e[i]) <= budget || i == 1) { printf "%s", e[i] > keepf; tot += length(e[i]) }
        else printf "%s", e[i] > movef
      }
    }' "$sec"
  if [ -s "$moved" ]; then
    { [ -s "$arch" ] || printf '# Decisions archive (moved out of CONTINUE.md, newest block first within each move)\n\n'
      cat -- "$moved"; } >>"$arch"
    printf 'continue: moved %s older decision line(s) to %s\n' "$(wc -l <"$moved" | tr -d ' ')" "$arch" >&2
  fi
  cat -- "$keep" >"$sec"
  rm -f -- "$keep" "$moved"
}

# Close-out start marker: `claude-closeout snapshot` (step 1 of /closesess)
# records when session SID began its close-out, in
# .session-state/closeout-started/<SID> (one epoch line). The auto-park hook
# does not re-ask while it is fresh, and `continue write` uses it to tell
# decisions captured during the close-out from older ones the close-out pruned.
# continue_closeout_mark PROJ SID
continue_closeout_mark() {
  local d="$1/.session-state/closeout-started"
  [ -n "${2:-}" ] || return 1
  mkdir -p -- "$d" && printf '%s\n' "$(continue_now)" >"$d/$2"
}
# continue_closeout_started PROJ SID -> the marker's epoch; exit 1 when none.
continue_closeout_started() {
  local m="$1/.session-state/closeout-started/${2:-}" e
  [ -n "${2:-}" ] && [ -f "$m" ] || return 1
  e="$(head -n1 -- "$m")"
  case "$e" in '' | *[!0-9]*) return 1 ;; esac
  printf '%s\n' "$e"
}

# Close-out END marker: `claude-closeout done`, the LAST action of /closesess,
# records when session SID finished its close-out, in
# .session-state/closeout-done/<SID> (one epoch line). The auto-park watcher
# types /clear only after it (HARD GATE: start mark <= CONTINUE.md stamp <= end
# mark, and the turn that wrote it has ended).
# continue_closeout_done_mark PROJ SID
continue_closeout_done_mark() {
  local d="$1/.session-state/closeout-done"
  [ -n "${2:-}" ] || return 1
  mkdir -p -- "$d" && printf '%s\n' "$(continue_now)" >"$d/.$2.$$" && mv -f -- "$d/.$2.$$" "$d/$2"
}
# continue_closeout_done PROJ SID -> the end marker's epoch; exit 1 when none.
continue_closeout_done() {
  local m="$1/.session-state/closeout-done/${2:-}" e
  [ -n "${2:-}" ] && [ -f "$m" ] || return 1
  e="$(head -n1 -- "$m")"
  case "$e" in '' | *[!0-9]*) return 1 ;; esac
  printf '%s\n' "$e"
}

# continue_decision_entry ID QUESTION ANSWER [NOTES] [HEADER] -> one entry line.
continue_decision_entry() {
  local id="$1" q="$2" a="$3" n="${4:-}" h="${5:-}" sid8
  sid8="$(printf '%s' "${CLAUDE_CODE_SESSION_ID:-unknown}" | cut -c1-8)"
  q="$(printf '%s' "$q" | tr '\n' ' ')"; a="$(printf '%s' "$a" | tr '\n' ' ')"; n="$(printf '%s' "$n" | tr '\n' ' ')"
  printf -- '- %s [%s] %s"%s" -> "%s"%s <!-- d:%s -->\n' "$(date '+%Y-%m-%d %H:%M %Z')" "$sid8" \
    "${h:+$h: }" "$q" "$a" "${n:+. Notes: $n}" "$id"
}

# continue_add_decision PROJ ID BY ENTRY_LINE - prepend ENTRY_LINE to the
# Decisions section (newest first) unless an entry with the same d:ID exists.
# Creates the file with a by=BY stamp (never a close-out) when missing.
continue_add_decision() {
  local proj="$1" st="$1/.session-state"
  mkdir -p -- "$st" || return 1
  _continue_locked "$st/CONTINUE.md.lock" _continue_add_decision_locked "$@"
}
_continue_add_decision_locked() {
  local proj="$1" id="$2" by="$3" entry="$4" st="$1/.session-state" f tmp sec
  f="$st/CONTINUE.md"
  if [ -f "$f" ] && grep -qF -- "<!-- d:$id -->" "$f"; then return 0; fi
  if [ ! -f "$f" ]; then
    { printf '<!-- continue v1 written= sid= by=%s -->\n# CONTINUE - %s\n\n' "$by" "$(basename -- "$proj")"
      printf 'No close-out has written this file yet; only captured decisions.\n\n'
      printf '## Now\n\n## Next\n\n## Where\n\n## Decisions + why\n\n## Owner said (latest)\n\n## Open threads\n\n## Proven vs claimed\n'; } >"$f.tmp.$$" \
      && mv -f -- "$f.tmp.$$" "$f" || return 1
  fi
  sec="$(mktemp)"; tmp="$f.tmp.$$"
  { printf '%s\n' "$entry"; continue_section "$f" "Decisions + why"; } >"$sec"
  _continue_trim_decisions "$sec" "$st/decisions-archive.md"
  if continue_headings "$f" | grep -qxF 'Decisions + why'; then
    gawk -v secf="$sec" '
      /^```/ { f = !f }
      !f && /^## / { h = $0; sub(/^## /, "", h); sub(/[[:space:]]+$/, "", h)
        if (h == "Decisions + why") { print; while ((getline l < secf) > 0) print l; print ""; skip = 1; next }
        skip = 0 }
      !skip { print }' "$f" >"$tmp"
  else
    { cat -- "$f"; printf '\n## Decisions + why\n'; cat -- "$sec"; } >"$tmp"
  fi
  rm -f -- "$sec"
  mv -f -- "$tmp" "$f"
}

# _continue_put_section FILE NAME SECFILE - replace the body of "## NAME" with
# SECFILE (in place, atomic). A file without that heading (written before it
# existed) gets it inserted before the next canonical heading that is present,
# else appended.
_continue_put_section() {
  local f="$1" name="$2" secf="$3" tmp="$1.tmp.$$" after
  if ! continue_headings "$f" | grep -qxF -- "$name"; then
    after="$(printf '%s\n' "$CONTINUE_HEADINGS" | tr '|' '\n' | gawk -v n="$name" 'on { print } $0 == n { on = 1 }' \
      | while IFS= read -r h; do continue_headings "$f" | grep -qxF -- "$h" && { printf '%s\n' "$h"; break; }; done)"
    gawk -v name="$name" -v after="$after" -v secf="$secf" '
      function put() { print "## " name; while ((getline l < secf) > 0) print l; print ""; done = 1 }
      /^```/ { f = !f }
      !f && !done && after != "" && /^## / { h = $0; sub(/^## /, "", h); sub(/[[:space:]]+$/, "", h); if (h == after) put() }
      { print }
      END { if (!done) { print ""; put() } }' "$f" >"$tmp"
  else
    gawk -v name="$name" -v secf="$secf" '
      /^```/ { f = !f }
      !f && /^## / { h = $0; sub(/^## /, "", h); sub(/[[:space:]]+$/, "", h)
        if (h == name) { print; while ((getline l < secf) > 0) print l; print ""; skip = 1; next }
        skip = 0 }
      !skip { print }' "$f" >"$tmp"
  fi
  mv -f -- "$tmp" "$f"
}

# continue_owner_entry TEXT -> one "## Owner said (latest)" line, or nothing
# (exit 1) when TEXT is not worth keeping: empty, a slash command, a
# harness-injected event (<task-notification>, <cross-session-message>, ...)
# or a long paste (over CONTINUE_OWNER_PASTE chars). Whitespace collapses to one line,
# the text is cut at CONTINUE_OWNER_CHARS, and "<!--" is defused so the
# trailing o:EPOCH marker stays the only comment on the line.
continue_owner_entry() {
  local t="$1" ep sid8
  t="$(printf '%s' "$t" | tr '\n\r\t' '   ' | sed -e 's/  */ /g' -e 's/^ //' -e 's/ $//')"
  [ -n "$t" ] || return 1
  case "$t" in /*) return 1 ;; esac
  # Harness-injected events reach UserPromptSubmit too, but they are not the
  # owner speaking: background-task and subagent results, peer-session
  # messages, local-command echoes.
  case "$t" in
    '<task-notification'* | '<cross-session-message'* | '<agent-message'* | \
      '<local-command-'* | '<command-name'* | '<command-message'* | \
      '<system-reminder'* | '<bash-input'* | '<bash-stdout'* | '<bash-stderr'*) return 1 ;;
  esac
  [ "${#t}" -le "$CONTINUE_OWNER_PASTE" ] || return 1
  [ "${#t}" -le "$CONTINUE_OWNER_CHARS" ] || t="${t:0:$CONTINUE_OWNER_CHARS} [...]"
  t="$(printf '%s' "$t" | sed 's/<!--/< !--/g')"
  ep="$(continue_now)"; sid8="$(printf '%s' "${CLAUDE_CODE_SESSION_ID:-unknown}" | cut -c1-8)"
  printf -- '- %s [%s] %s <!-- o:%s -->\n' "$(date -d "@$ep" '+%Y-%m-%d %H:%M %Z')" "$sid8" "$t" "$ep"
}

# continue_add_owner PROJ ENTRY_LINE - prepend ENTRY_LINE to "## Owner said
# (latest)" and keep the newest CONTINUE_OWNER_KEEP entries (older ones are in
# the transcript). Creates the file with a by=hook stamp when missing.
continue_add_owner() {
  local proj="$1" st="$1/.session-state"
  mkdir -p -- "$st" || return 1
  _continue_locked "$st/CONTINUE.md.lock" _continue_add_owner_locked "$@"
}
_continue_add_owner_locked() {
  local proj="$1" entry="$2" st="$1/.session-state" f sec
  f="$st/CONTINUE.md"
  if [ ! -f "$f" ]; then
    { printf '<!-- continue v1 written= sid= by=hook -->\n# CONTINUE - %s\n\n' "$(basename -- "$proj")"
      printf 'No close-out has written this file yet; only captured owner input.\n\n'
      printf '## Now\n\n## Next\n\n## Where\n\n## Decisions + why\n\n## Owner said (latest)\n\n## Open threads\n\n## Proven vs claimed\n'; } >"$f.tmp.$$" \
      && mv -f -- "$f.tmp.$$" "$f" || return 1
  fi
  sec="$(mktemp)"
  { printf '%s\n' "$entry"; continue_section "$f" "$CONTINUE_OWNER_HEADING" | grep -E '^- '; } \
    | head -n "$CONTINUE_OWNER_KEEP" >"$sec"
  _continue_put_section "$f" "$CONTINUE_OWNER_HEADING" "$sec"
  rm -f -- "$sec"
}

# continue_owner_newer FILE EPOCH -> how many Owner said entries are newer than EPOCH.
continue_owner_newer() {
  continue_section "$1" "$CONTINUE_OWNER_HEADING" \
    | gawk -v ep="$2" 'match($0, /<!-- o:[0-9]+ -->[[:space:]]*$/) { v = substr($0, RSTART + 7, RLENGTH - 11) + 0; if (v > ep) n++ } END { print n + 0 }'
}

# continue_self_pid -> our claude process: CLAUDE_PID when numeric, else the
# nearest .claude-wrapped ancestor of $PPID (exit 1 when none within 12 hops).
# CONTINUE_PROC_ROOT is a test seam (default /proc).
continue_self_pid() {
  local pr="${CONTINUE_PROC_ROOT:-/proc}" wp="$PPID" wi=0
  case "${CLAUDE_PID:-}" in '' | *[!0-9]*) ;; *) printf '%s\n' "$CLAUDE_PID"; return 0 ;; esac
  while [ "${wp:-0}" -gt 1 ] && [ "$wi" -lt 12 ]; do
    if [ "$(cat "$pr/$wp/comm" 2>/dev/null)" = ".claude-wrapped" ]; then printf '%s\n' "$wp"; return 0; fi
    wp="$(gawk '/^PPid:/ { print $2 }' "$pr/$wp/status" 2>/dev/null)" wi=$((wi + 1))
  done
  return 1
}

# Session id per claude process (plan 074 review B5). CLAUDE_CODE_SESSION_ID
# is set by Claude Code in Bash tool commands but is not documented; the
# SessionStart hook input carries session_id for sure. The hook records it in
# $XDG_RUNTIME_DIR/claude-sid/<claude-pid> (rewritten on every start, clear
# and compact, so a /clear's new id replaces the old one); claude-closeout
# reads it back when the env var is unset. Files of dead pids are pruned.
continue_sid_dir() { printf '%s\n' "${XDG_RUNTIME_DIR:-/tmp/claude-$(id -u)}/claude-sid"; }
# continue_sid_record SID - store SID for our claude process (no-op without one).
continue_sid_record() {
  local sid="$1" pr="${CONTINUE_PROC_ROOT:-/proc}" d pid f
  case "$sid" in '' | */* | .*) return 1 ;; esac
  pid="$(continue_self_pid)" || return 1
  d="$(continue_sid_dir)"; mkdir -p -- "$d" 2>/dev/null || return 1
  printf '%s\n' "$sid" >"$d/.$pid.$$" && mv -f -- "$d/.$pid.$$" "$d/$pid" || return 1
  for f in "$d"/[0-9]*; do
    [ -e "$f" ] && [ ! -e "$pr/${f##*/}/comm" ] && rm -f -- "$f"
  done
  return 0
}
# continue_sid_lookup -> the recorded session id of our claude process (exit 1 when none).
continue_sid_lookup() {
  local pid sid
  pid="$(continue_self_pid)" || return 1
  sid="$(head -n1 "$(continue_sid_dir)/$pid" 2>/dev/null)"
  [ -n "$sid" ] || return 1
  printf '%s\n' "$sid"
}

# _continue_descends_from PROC_ROOT PID ANCESTOR -> exit 0 when ANCESTOR is
# on PID's parent chain (within 16 hops).
_continue_descends_from() {
  local pr="$1" p="$2" anc="$3" i=0
  while [ "${p:-0}" -gt 1 ] && [ "$i" -lt 16 ]; do
    p="$(gawk '/^PPid:/ { print $2 }' "$pr/$p/status" 2>/dev/null)" i=$((i + 1))
    [ "$p" = "$anc" ] && return 0
  done
  return 1
}

# continue_other_sessions PROJ -> space-separated pids of OTHER claude
# processes whose cwd is in PROJ's git worktree (exit 1, prints nothing, when
# none). A claude process is one whose comm is .claude-wrapped (the Nix-wrapped
# binary); a nested worktree or a sibling sharing a path prefix does not
# match. Our own process is CLAUDE_PID, else the nearest .claude-wrapped
# ancestor. CONTINUE_PROC_ROOT is a test seam (default /proc). Used by the
# start warning and by the `continue write` guard; never a lock.
continue_other_sessions() {
  local proj="$1" pr="${CONTINUE_PROC_ROOT:-/proc}" self top others="" commf pdir pid pcwd ptop
  self="$(continue_self_pid)" || self=""
  top="$(git -C "$proj" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$proj")"
  for commf in "$pr"/[0-9]*/comm; do
    [ "$(cat "$commf" 2>/dev/null)" = ".claude-wrapped" ] || continue
    pdir="${commf%/comm}" pid="${pdir##*/}"
    [ "$pid" = "$self" ] && continue
    # Claude Code runs its bundled search (ugrep) as its own binary, so a
    # search our session spawned is also .claude-wrapped: skip descendants.
    [ -n "$self" ] && _continue_descends_from "$pr" "$pid" "$self" && continue
    # A search left behind by a session that has gone (an orphaned background
    # pipeline, reparented away from its claude) is still no session: its
    # argv[0] is the search tool's name, a real session's is the claude binary.
    case "$({ tr '\0' '\n' <"$pdir/cmdline" | head -n1; } 2>/dev/null)" in
      ugrep | */ugrep | rg | */rg | grep | */grep | egrep | fgrep) continue ;;
    esac
    pcwd="$(readlink -- "$pdir/cwd" 2>/dev/null)" || continue
    case "$pcwd/" in "$top"/*) ;; *) continue ;; esac
    ptop="$(git -C "$pcwd" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$top")"
    [ "$ptop" = "$top" ] && others="$others $pid"
  done
  [ -n "$others" ] || return 1
  printf '%s\n' "${others# }"
}

# continue_session_kind PID -> one tab-separated line "KIND<TAB>ID<TAB>NAME<TAB>DETAIL"
# for a claude process found by continue_other_sessions. KIND is "bg" for a
# Claude Code background session (run by its daemon; it outlives the terminal
# that started it, e.g. after "send to background" in the exit dialog), else
# "interactive". A background session is a process, or a near ancestor, whose
# argv names bg-pty-host or bg-spare. ID is the daemon's short id (the one
# `claude attach|logs|stop` take): the first 8 chars of the process's
# --session-id, else the <id> in an ancestor's .../pty/<id>.sock; empty for a
# claimed spare worker. NAME/DETAIL come from $CLAUDE_CONFIG_DIR/jobs/ID/state.json
# when jq is available. Reads /proc and files only (it runs inside the
# time-limited SessionStart hook, so it never calls `claude`).
continue_session_kind() {
  local pid="$1" pr="${CONTINUE_PROC_ROOT:-/proc}" p="$1" i=0 args kind=interactive id="" sid="" name="" detail="" sf
  while [ "${p:-0}" -gt 1 ] && [ "$i" -lt 4 ]; do
    args="$({ tr '\0' ' ' <"$pr/$p/cmdline"; } 2>/dev/null)"
    case " $args " in
      *" bg-pty-host "* | *" --bg-pty-host "* | *" bg-spare "* | *" --bg-spare "*)
        kind=bg
        if [ -z "$id" ]; then
          case "$args" in */pty/*.sock*) id="${args#*/pty/}" id="${id%%.sock*}" ;; esac
        fi
        ;;
    esac
    if [ "$p" = "$pid" ]; then
      case " $args " in *" --session-id "*)
        sid="${args#* --session-id }" sid="${sid%% *}" ;;
      esac
    fi
    p="$(gawk '/^PPid:/ { print $2 }' "$pr/$p/status" 2>/dev/null)" i=$((i + 1))
  done
  if [ "$kind" = bg ]; then
    [ -n "$sid" ] && id="${sid:0:8}"
    case "$id" in *[!0-9a-f]*) id="" ;; esac
    sf="${CLAUDE_CONFIG_DIR:-$HOME/.claude}/jobs/$id/state.json"
    if [ -n "$id" ] && [ -f "$sf" ] && command -v jq >/dev/null 2>&1; then
      name="$(jq -j '.name // empty | gsub("[\t\n]"; " ")' "$sf" 2>/dev/null)"
      detail="$(jq -j '.detail // .needs // empty | gsub("[\t\n]"; " ") | .[0:160]' "$sf" 2>/dev/null)"
    fi
  else
    id=""
  fi
  printf '%s\t%s\t%s\t%s\n' "$kind" "$id" "$name" "$detail"
}

# continue_write PROJ BODY_FILE TRANSCRIPT - validate BODY_FILE, merge
# Decisions, stamp and atomically replace CONTINUE.md. Prints one summary line;
# exit 1 (file untouched) on any validation error, naming the problem.
continue_write() {
  local proj="$1" st="$1/.session-state"
  mkdir -p -- "$st" || return 1
  _continue_locked "$st/CONTINUE.md.lock" _continue_write_locked "$@"
}
_continue_write_locked() {
  local proj="$1" body="$2" transcript="${3:-}" st="$1/.session-state" f tmpd err=0
  local sid="${CLAUDE_CODE_SESSION_ID:-}" sid8 h order expect plan head branch epoch iso big bigsz sz
  f="$st/CONTINUE.md"; sid8="$(printf '%s' "$sid" | cut -c1-8)"
  # 0. two sessions in one worktree (plan 074 review gap 3): refuse to overwrite
  #    another session's close-out while another claude process is live here.
  local osid others
  osid=""; [ -f "$f" ] && [ -z "$(continue_stamp "$f" by)" ] && osid="$(continue_stamp "$f" sid)"
  if [ -n "$osid" ] && [ "$osid" != "$sid" ] && [ "${CONTINUE_FORCE:-0}" != 1 ] \
    && others="$(continue_other_sessions "$proj")"; then
    printf 'continue: refused: CONTINUE.md holds the close-out of session %s and another claude session runs in this worktree (pid %s); overwriting would lose its carrier. Tell the owner; rerun with --force only if the owner says this session owns the worktree.\n' \
      "$(printf '%s' "$osid" | cut -c1-8)" "$others" >&2
    return 1
  fi
  tmpd="$(mktemp -d)" || return 1
  # 1. headings: known ones only, in canonical order; Decisions may be omitted.
  order="$(continue_headings "$body")"
  printf '%s\n' "$order" | gawk -v canon="$CONTINUE_HEADINGS" -v opt="$CONTINUE_OPTIONAL" '
    BEGIN { n = split(canon, c, "|"); for (i = 1; i <= n; i++) pos[c[i]] = i
            m = split(opt, o, "|"); for (i = 1; i <= m; i++) optional[o[i]] = 1 }
    NF == 0 { next }
    !($0 in pos) { printf "unknown heading \"## %s\" (allowed: %s)\n", $0, canon; bad = 1; next }
    ($0 in seen) { printf "heading \"## %s\" appears twice\n", $0; bad = 1; next }
    { seen[$0] = 1; if (pos[$0] < last) { printf "heading \"## %s\" is out of order (order: %s)\n", $0, canon; bad = 1 } last = pos[$0] }
    END {
      for (i = 1; i <= n; i++) if (!(c[i] in optional) && !(c[i] in seen)) { printf "missing heading \"## %s\"\n", c[i]; bad = 1 }
      exit bad
    }' >&2 || err=1
  # 2. per-section content into tmpd/<i>.
  local i=0 name
  while IFS= read -r name; do
    i=$((i + 1))
    continue_section "$body" "$name" >"$tmpd/$i"
  done <<EOF
$(printf '%s\n' "$CONTINUE_HEADINGS" | tr '|' '\n')
EOF
  [ -s "$tmpd/2" ] || { printf 'continue: "## Next" is empty; say the exact next step\n' >&2; err=1; }
  grep -qE '^[[:space:]]*-[[:space:]]+Worktree:' "$tmpd/3" || { printf 'continue: "## Where" needs a "- Worktree:" line\n' >&2; err=1; }
  plan="$(gawk '/^[[:space:]]*-[[:space:]]+Plan:/ { s = $0; sub(/^[[:space:]]*-[[:space:]]+Plan:[[:space:]]*/, "", s); gsub(/`/, "", s); sub(/[[:space:]]+\(.*$/, "", s); sub(/[[:space:]]+$/, "", s); print s; exit }' "$tmpd/3")"
  if [ -n "$plan" ]; then
    case "$plan" in /*) [ -f "$plan" ] || { printf 'continue: "- Plan: %s" does not exist\n' "$plan" >&2; err=1; } ;;
      *) printf 'continue: "- Plan: %s" must be an absolute path\n' "$plan" >&2; err=1 ;; esac
  fi
  if [ "$err" != 0 ]; then rm -rf -- "$tmpd"; return 1; fi
  # 3. Decisions: absent/empty in the body -> keep the current section; present ->
  #    authoritative, but entries this session captured are re-added if missing:
  #    with a close-out start mark (continue_closeout_mark) only those captured
  #    at or after it (answers given during the close-out; older ones the
  #    close-out dropped stay dropped); without a mark, all of them. Entry
  #    times have minute resolution, so the mark is rounded down to its minute.
  if [ -f "$f" ]; then
    continue_section "$f" "Decisions + why" >"$tmpd/cur-dec"
    if [ ! -s "$tmpd/4" ]; then
      cat -- "$tmpd/cur-dec" >"$tmpd/4"
    elif [ -n "$sid8" ]; then
      local since; since="$(continue_closeout_started "$proj" "$sid" 2>/dev/null || true)"
      gawk -v sid8="$sid8" -v bodyf="$tmpd/4" -v since="${since:-0}" '
        BEGIN { while ((getline l < bodyf) > 0) { have[l] = 1; if (match(l, /<!-- d:[^ ]+ -->/)) ids[substr(l, RSTART, RLENGTH)] = 1 }
                since = since - since % 60 }
        /^- / && index($0, "[" sid8 "]") {
          if (since > 0 && $2 ~ /^[0-9]{4}-[0-9]{2}-[0-9]{2}$/ && $3 ~ /^[0-9]{2}:[0-9]{2}$/) {
            t = mktime(gensub(/-/, " ", "g", $2) " " gensub(/:/, " ", "g", $3) " 00")
            if (t >= 0 && t < since) next
          }
          if (match($0, /<!-- d:[^ ]+ -->/)) { if (substr($0, RSTART, RLENGTH) in ids) next }
          else if ($0 in have) next
          print
        }' "$tmpd/cur-dec" >"$tmpd/readd"
      if [ -s "$tmpd/readd" ]; then cat -- "$tmpd/readd" "$tmpd/4" >"$tmpd/4n" && mv -f -- "$tmpd/4n" "$tmpd/4"; fi
    fi
  fi
  _continue_trim_decisions "$tmpd/4" "$st/decisions-archive.md"
  # 3b. Owner said is hook-owned: always the file's copy, never the body's.
  : >"$tmpd/5"; [ -f "$f" ] && continue_section "$f" "$CONTINUE_OWNER_HEADING" >"$tmpd/5"
  # 4. stamp + assemble.
  epoch="$(continue_now)"; iso="$(date -u -d "@$epoch" +%Y-%m-%dT%H:%M:%SZ)"
  head="$(git -C "$proj" rev-parse HEAD 2>/dev/null || true)"
  branch="$(git -C "$proj" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  {
    printf '<!-- continue v1 written=%s epoch=%s sid=%s head=%s branch=%s transcript=%s -->\n' \
      "$iso" "$epoch" "$sid" "$head" "$branch" "$transcript"
    printf '# CONTINUE - %s\n\n' "$(basename -- "$proj")"
    printf 'Written %s by session %s on %s at %s.%s\n' "$(date -d "@$epoch" '+%Y-%m-%d %H:%M %Z')" \
      "$sid8" "${branch:-?}" "$(printf '%s' "$head" | cut -c1-7)" "${transcript:+ Previous conversation: $transcript}"
    i=0
    while IFS= read -r name; do
      i=$((i + 1))
      printf '\n## %s\n' "$name"
      [ -s "$tmpd/$i" ] && cat -- "$tmpd/$i"
    done <<EOF
$(printf '%s\n' "$CONTINUE_HEADINGS" | tr '|' '\n')
EOF
  } >"$tmpd/out"
  # 5. budgets: hard cap refuses (naming the largest section); others WARN.
  #    The hook-owned Owner said section is bounded by its own keep/chars limits
  #    and does not count against the cap the model has to meet.
  sz=$(($(wc -c <"$tmpd/out") - $(wc -c <"$tmpd/5"))); big=""; bigsz=0; i=0
  while IFS= read -r name; do
    i=$((i + 1))
    [ "$name" = "$CONTINUE_OWNER_HEADING" ] && continue
    local s; s="$(wc -c <"$tmpd/$i")"
    [ "$s" -gt "$bigsz" ] && { bigsz="$s"; big="$name"; }
    [ "$name" != "Decisions + why" ] && [ "$s" -gt "$CONTINUE_SECTION_BUDGET" ] \
      && printf 'continue: WARN "## %s" is %s bytes (soft budget %s)\n' "$name" "$s" "$CONTINUE_SECTION_BUDGET" >&2
  done <<EOF
$(printf '%s\n' "$CONTINUE_HEADINGS" | tr '|' '\n')
EOF
  if [ "$sz" -gt "$CONTINUE_CAP" ]; then
    printf 'continue: refused: %s bytes is over the %s-byte cap; largest section "## %s" (%s bytes) - shorten it\n' \
      "$sz" "$CONTINUE_CAP" "$big" "$bigsz" >&2
    rm -rf -- "$tmpd"; return 1
  fi
  mv -f -- "$tmpd/out" "$f.tmp.$$" && mv -f -- "$f.tmp.$$" "$f" || { rm -rf -- "$tmpd"; return 1; }
  rm -rf -- "$tmpd"
  printf 'CONTINUE.md written: %s bytes, sid %s, head %s\n' "$sz" "${sid:-?}" "$(printf '%s' "$head" | cut -c1-7)"
}

# _continue_age SECS -> "2 h 14 min" / "4 d 3 h" / "5 min".
_continue_age() {
  local s="$1"
  if [ "$s" -ge 86400 ]; then printf '%s d %s h' $((s / 86400)) $((s % 86400 / 3600))
  elif [ "$s" -ge 3600 ]; then printf '%s h %s min' $((s / 3600)) $((s % 3600 / 60))
  else printf '%s min' $((s / 60)); fi
}

# continue_render PROJ [SOURCE] -> the header line(s) + the file body without
# its stamp, bounded. SOURCE (startup|clear|compact|resume|show) only changes
# the compact/resume note. Exit 1 (prints nothing) when there is no file.
continue_render() {
  local proj="$1" src="${2:-show}" f="$1/.session-state/CONTINUE.md" ep sid head branch tr by now age
  local cur n log dirty msg
  [ -f "$f" ] || return 1
  by="$(continue_stamp "$f" by)"; ep="$(continue_stamp "$f" epoch)"; sid="$(continue_stamp "$f" sid)"
  head="$(continue_stamp "$f" head)"; branch="$(continue_stamp "$f" branch)"; tr="$(continue_stamp "$f" transcript)"
  now="$(continue_now)"
  if [ "$by" = import ]; then
    msg="CONTINUE.md for this worktree (.session-state/CONTINUE.md) was imported from an old HANDOFF.md (by=import); no close-out has written it yet, so check its Next against the plan and git before acting."
  elif [ -n "$by" ] || [ -z "$ep" ]; then
    msg="CONTINUE.md for this worktree (.session-state/CONTINUE.md) holds only what the hooks captured (decisions and owner prompts, by=${by:-unknown}); no close-out has written it yet."
  else
    age=$((now - ep)); [ "$age" -lt 0 ] && age=0
    msg="CONTINUE.md for this worktree (.session-state/CONTINUE.md), written $(_continue_age "$age") ago by session $(printf '%s' "$sid" | cut -c1-8) on ${branch:-?} at $(printf '%s' "$head" | cut -c1-7)."
    if git -C "$proj" rev-parse --git-dir >/dev/null 2>&1; then
      cur="$(git -C "$proj" rev-parse --abbrev-ref HEAD 2>/dev/null)"
      dirty="$(git -C "$proj" status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
      if [ -z "$head" ]; then
        msg="$msg Since then: $dirty files dirty, branch now ${cur:-?}."
      elif git -C "$proj" merge-base --is-ancestor "$head" HEAD 2>/dev/null; then
        n="$(git -C "$proj" rev-list --count "$head..HEAD" 2>/dev/null || printf 0)"
        log="$(git -C "$proj" log --format='%h %s' -3 "$head..HEAD" 2>/dev/null | gawk '{ printf "%s%s", (NR > 1 ? "; " : ""), substr($0, 1, 72) }')"
        msg="$msg Since then: $n commits${log:+ ($log)}, $dirty files dirty, branch now ${cur:-?}."
      else
        msg="$msg Since then: head $(printf '%s' "$head" | cut -c1-7) is no longer in this branch's history, $dirty files dirty, branch now ${cur:-?}."
      fi
      [ -n "$branch" ] && [ -n "$cur" ] && [ "$branch" != "$cur" ] \
        && msg="$msg [BRANCH CHANGED: written on $branch, now on $cur.]"
    fi
    [ "$age" -gt "$CONTINUE_STALE_SECS" ] \
      && msg="$msg [STALE: written $((age / 86400)) days ago; confirm with the owner before acting.]"
  fi
  if [ -n "$ep" ] && { [ -z "$by" ] || [ "$by" = import ]; }; then
    n="$(continue_owner_newer "$f" "$ep")"
    [ "${n:-0}" -gt 0 ] && msg="$msg [The Now/Next below predate $n owner message(s) in \"## Owner said (latest)\"; where they disagree, the owner's latest word wins.]"
  fi
  case "$src" in compact | resume) msg="$msg [$src: your conversation may be newer than this file.]" ;; esac
  [ -n "$tr" ] && msg="$msg Previous conversation: $tr (search it with \`claude-closeout digest --transcript PATH\` when you need nuance)."
  msg="$msg Decisions are in the file. To continue, run /next-task or do what Next says."
  printf '%s\n\n' "$msg"
  tail -n +2 -- "$f" | gawk -v max="$CONTINUE_INJECT_MAX" -v path="$f" '
    { if (tot + length($0) + 1 > max) { printf "[... truncated; read the full file at %s]\n", path; exit } print; tot += length($0) + 1 }'
}

# continue_import_handoff PROJ - one-shot crossover helper (plan 074 S8): seed
# CONTINUE.md from the old .session-state/HANDOFF.md "## Next" (whole file when
# it has no Next). Stamp by=import with epoch=now, so it never counts as a
# close-out but hides the same HANDOFF from the injector's S-A fallback until an
# old session rewrites it. Keeps captured decisions of a hook-only file. Refuses
# when a close-out already wrote CONTINUE.md. A non-empty .session-state/
# resume-next (parked side work) goes FIRST in Next, labelled, above the HANDOFF
# Next: it is the live work when both exist. HANDOFF.md and resume-next are left
# alone (shim S-RN still reads resume-next).
continue_import_handoff() {
  local proj="$1" st="$1/.session-state"
  local f="$st/CONTINUE.md" h="$st/HANDOFF.md"
  [ -s "$h" ] || [ -s "$st/resume-next" ] || { printf 'continue import-handoff: no %s or resume-next to import\n' "$h" >&2; return 1; }
  _continue_locked "$st/CONTINUE.md.lock" _continue_import_locked "$proj"
}
_continue_import_locked() {
  local proj="$1" st="$1/.session-state" f h rn nxt hn plan dec own hmod ep iso tmp src
  f="$st/CONTINUE.md"; h="$st/HANDOFF.md"; rn="$st/resume-next"
  # Under the lock, so a close-out written concurrently is never overwritten.
  if [ -f "$f" ] && [ -z "$(continue_stamp "$f" by)" ] && [ -n "$(continue_stamp "$f" epoch)" ]; then
    printf 'continue import-handoff: %s already holds a close-out; nothing imported\n' "$f" >&2
    return 1
  fi
  hn=""
  if [ -s "$h" ]; then
    hn="$(continue_section "$h" Next)"
    [ -n "$hn" ] || hn="$(cat -- "$h")"
  fi
  if [ -s "$rn" ]; then
    nxt="$(printf 'From resume-next (parked work; do this first):\n%s\n' "$(cat -- "$rn")")"
    [ -n "$hn" ] && nxt="$(printf '%s\n\nFrom the old HANDOFF.md Next:\n%s\n' "$nxt" "$hn")"
  else
    nxt="$hn"
  fi
  nxt="$(printf '%s\n' "$nxt" | gawk -v max="$CONTINUE_SECTION_BUDGET" -v path="$h" '
    { if (tot + length($0) + 1 > max) { printf "[... truncated; the full text is in %s]\n", path; exit } print; tot += length($0) + 1 }')"
  plan="$(continue_plan_path "$proj" 2>/dev/null)" || plan=""
  dec=""; [ -f "$f" ] && dec="$(continue_section "$f" "Decisions + why")"
  own=""; [ -f "$f" ] && own="$(continue_section "$f" "$CONTINUE_OWNER_HEADING")"
  hmod="?"; [ -s "$h" ] && hmod="$(date -u -d "@$(stat -c %Y -- "$h")" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null)"
  src=""; [ -s "$h" ] && src="the old .session-state/HANDOFF.md (modified ${hmod:-?})"
  [ -s "$rn" ] && src="${src:+$src and }.session-state/resume-next"
  ep="$(continue_now)"; iso="$(date -u -d "@$ep" +%Y-%m-%dT%H:%M:%SZ)"
  tmp="$f.tmp.$$"
  { printf '<!-- continue v1 written=%s epoch=%s sid= by=import -->\n# CONTINUE - %s\n\n' "$iso" "$ep" "$(basename -- "$proj")"
    printf 'Imported from %s by claude-closeout continue import-handoff; no close-out has written this file yet.\n\n' "$src"
    printf '## Now\nImported from old state files; the next close-out (/closesess) replaces this.\n\n'
    printf '## Next\n%s\n\n' "$nxt"
    printf '## Where\n- Worktree: %s\n' "$proj"
    [ -n "$plan" ] && printf -- '- Plan: %s\n' "$plan"
    [ -s "$h" ] && printf -- '- Old handoff: %s\n' "$h"
    [ -s "$rn" ] && printf -- '- Parked work: %s\n' "$rn"
    printf '\n'
    printf '## Decisions + why\n%s\n\n## Owner said (latest)\n%s\n\n## Open threads\n\n## Proven vs claimed\n' "$dec" "$own"
  } >"$tmp" && mv -f -- "$tmp" "$f" || { rm -f -- "$tmp"; return 1; }
  printf 'CONTINUE.md imported from %s (by=import, not a close-out)%s\n' "$src" "${plan:+; plan $plan}"
}

# continue_legacy PROJ [MIN_AGE_SECS] - one-shot crossover cleanup (plan 074
# S8): move files nothing reads any more (compact-*.md, resume-next.done,
# last-session.json) and closesess-ran to .session-state/legacy/. Never
# deletes; an existing legacy copy is kept as NAME.N. closesess-ran is moved
# only when older than MIN_AGE_SECS (default 86400): a session still running
# old code may read a fresh one. Prints one line per move.
continue_legacy() {
  local proj="$1" min="${2:-86400}" st="$1/.session-state" lg x b dst i now age moved=0
  [ -d "$st" ] || { printf 'continue legacy: no %s\n' "$st"; return 0; }
  lg="$st/legacy"; now="$(continue_now)"
  for x in "$st"/compact-*.md "$st/resume-next.done" "$st/last-session.json" "$st/closesess-ran"; do
    [ -f "$x" ] || continue
    b="$(basename -- "$x")"
    if [ "$b" = closesess-ran ]; then
      age=$((now - $(stat -c %Y -- "$x" 2>/dev/null || printf 0)))
      [ "$age" -ge "$min" ] || { printf 'kept %s (younger than %ss; a running old session may still read it)\n' "$x" "$min"; continue; }
    fi
    mkdir -p -- "$lg" || return 1
    dst="$lg/$b"; i=1
    while [ -e "$dst" ]; do dst="$lg/$b.$i"; i=$((i + 1)); done
    mv -f -- "$x" "$dst" || return 1
    printf 'moved %s -> %s\n' "$x" "$dst"; moved=$((moved + 1))
  done
  [ "$moved" -gt 0 ] || printf 'continue legacy: nothing to move in %s\n' "$st"
}
