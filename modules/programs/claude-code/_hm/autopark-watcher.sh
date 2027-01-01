# Auto-park watcher (programs.claude-code.autoPark.autoClear): one long-running
# process (systemd user service) that, every AUTOPARK_INTERVAL seconds (20),
# looks at every tmux pane running Claude Code, derives its state from the
# fact files the hooks write (autopark-hook.sh) and takes AT MOST ONE step per
# pane. The decision is the pure function autopark-decide.jq; this script only
# gathers facts and acts. See docs/claude-code-autopark.md.
#
#   claude-autopark run      the service loop (one instance: flock on the state dir)
#   claude-autopark pass     one pass over every pane, then exit (waits for the lock)
#   claude-autopark status   a table of every pane: tokens, state, since, why
#                            (a dry run of the decision: reads, never acts)
#
# Steps (decide.jq `step`):
#   ask         socket close-out ask: one JSON line to the session's socket
#               $XDG_RUNTIME_DIR/cc-socks/<claude_pid>.sock (queued with priority
#               next, never touches the input box). Recorded in asks/<sid>.json
#               BEFORE it is sent.
#   clear       type `/clear` + Enter into the pane: the ONLY keystroke this
#               watcher ever sends. Facts are gathered and decided again right
#               before; watch.cleared_from = sid is written before typing, so
#               it is never typed twice for the same sid.
#   resume-ask  socket ask "run the next-task skill" to the cleared session
#               (slash text over the socket is not executed; a named skill is).
#   drop        the claude process is gone: remove the pane's fact files.
# Every pass writes watch/<pane>.json (the watcher's memory) and logs one line
# per action, state change or STUCK onset to autoclear.log. A STUCK pane gets
# the tmux `error` marker (through the one tmux-cmd-state writer); it is
# removed when the pane is no longer stuck.
#
# The Nix wrapper exports PATH (jq, coreutils, gawk, gnused, gnugrep,
# util-linux, socat, tmux) and:
#   AUTOPARK_DECIDE       path to autopark-decide.jq
#   CONTINUE_LIB          continue-lib.sh (CONTINUE.md stamp + close-out marks)
#   AUTOPARK_THRESHOLD, AUTOPARK_STOP_MARGIN  as for the hook (same runtime
#                         and per-worktree override files)
#   AUTOPARK_TMUX_STATE   the tmux-cmd-state writer ("" = no STUCK marker)
#   AUTOPARK_INTERVAL     seconds between passes (20)
#   AUTOPARK_MODEL, AUTOPARK_EFFORT  what to type with /model and /effort after
#                         the watcher's own /clear ("" = never switch)
#   AUTOPARK_SWITCH_ACCOUNTS  account names whose panes may be switched
#                         (space-separated; unset = every account)
# Test seams: AUTOPARK_NOW (clock), AUTOPARK_PROC_ROOT (/proc),
# AUTOPARK_SOCK_DIR ($XDG_RUNTIME_DIR/cc-socks).
set -u

mode="${1:-status}"
self="$0"
dir="${XDG_RUNTIME_DIR:-/tmp}/claude-autopark"
log="$dir/autoclear.log"
proc="${AUTOPARK_PROC_ROOT:-/proc}"
sockdir="${AUTOPARK_SOCK_DIR:-${XDG_RUNTIME_DIR:-/tmp}/cc-socks}"
decide_jq="${AUTOPARK_DECIDE:-${0%/*}/autopark-decide.jq}"

if [ -r "${CONTINUE_LIB:-}" ]; then
  # shellcheck source=/dev/null
  . "$CONTINUE_LIB"
fi

now_s() { printf '%s\n' "${AUTOPARK_NOW:-$(date +%s)}"; }
num() { case "${1:-}" in '' | *[!0-9]*) return 1 ;; esac; }

# say SID PANE TEXT: one log line, in the format of the hooks' lines.
say() {
  mkdir -p -- "$dir" 2>/dev/null
  printf '%s %s %%%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${1:--}" "$2" "$3" >>"$log" 2>/dev/null || true
}

# jfile FILE: its JSON object, or null (missing, unreadable, not one object).
jfile() {
  jf_o="$(jq -cs 'if length == 1 and (.[0] | type) == "object" then .[0] else null end' -- "$1" 2>/dev/null)" || jf_o=null
  printf '%s' "${jf_o:-null}"
}

# put FILE JSON: atomic replace.
put() {
  mkdir -p -- "${1%/*}" 2>/dev/null || return 1
  printf '%s\n' "$2" >"$1.tmp.$$" && mv -f -- "$1.tmp.$$" "$1" && return 0
  rm -f -- "$1.tmp.$$"
  return 1
}

# fact_put FILE FILTER [JQ-ARGS...]: FILTER applied to FILE's object (or {}).
fact_put() {
  fp_f="$1" fp_flt="$2"
  shift 2
  fp_v="$(jfile "$fp_f" | jq -c "$@" "(if type == \"object\" then . else {} end) | $fp_flt" 2>/dev/null)" || return 1
  put "$fp_f" "$fp_v"
}

# ---- facts -------------------------------------------------------------------

# tokens_of TRANSCRIPT: context size of the last main-thread assistant entry.
tokens_of() {
  [ -r "$1" ] || return 0
  tail -n 1000 -- "$1" 2>/dev/null | jq -Rr '
    fromjson?
    | select(.type == "assistant" and (.isSidechain | not) and (.message.usage | type) == "object")
    | .message.usage
    | ((.input_tokens // 0) + (.cache_read_input_tokens // 0) + (.cache_creation_input_tokens // 0))
  ' 2>/dev/null | tail -n 1
}

# seen_of TRANSCRIPT: "MODEL<TAB>EFFORT" the last main-thread reply ran with
# (requestedModel, else message.model; effort), "-" for an unknown field.
# Nothing when the transcript has no real reply yet (just after /clear).
seen_of() {
  [ -r "$1" ] || return 0
  tail -n 1000 -- "$1" 2>/dev/null | jq -Rr '
    fromjson?
    | select(.type == "assistant" and (.isSidechain | not))
    | [(.requestedModel // .message.model // null), (.effort // null)]
    | select(.[0] != null and .[0] != "<synthetic>")
    | map(if . == null or . == "" then "-" else tostring end) | @tsv
  ' 2>/dev/null | tail -n 1
}

# switch_of SEEN_MODEL SEEN_EFFORT: the switch facts for decide.jq, from the
# wanted AUTOPARK_MODEL / AUTOPARK_EFFORT ("" = do not switch). A wanted alias
# (opus, sonnet, ...) matches any full id that contains it; an unknown seen
# value ("-") counts as different.
switch_of() {
  jq -cn --arg wm "${AUTOPARK_MODEL:-}" --arg we "${AUTOPARK_EFFORT:-}" --arg sm "$1" --arg se "$2" '
    def same($w; $s): $s == $w or (($w | startswith("claude-") | not) and ($s | contains($w)));
    {model: (if $wm == "" or same($wm; $sm) then null else $wm end),
     effort: (if $we == "" or $we == $se then null else $we end)}'
}

# switch_account TRANSCRIPT: true when the pane's account may be switched.
# AUTOPARK_SWITCH_ACCOUNTS is a space-separated list of account names; unset =
# every account. The account is read from the transcript path
# (<config dir>/.claude-<account>/projects/...).
switch_account() {
  [ -n "${AUTOPARK_SWITCH_ACCOUNTS+set}" ] || return 0
  for sa_a in $AUTOPARK_SWITCH_ACCOUNTS; do
    case "$1" in */.claude-"$sa_a"/projects/*) return 0 ;; esac
  done
  return 1
}

# local_cmd (jq def): the echo of a built-in /clear, /model or /effort (its
# caveat, command-name and stdout user entries) - not a turn. The watcher types
# /model and /effort into a cleared session before its resume ask.
# shellcheck disable=SC2016
local_cmd='def local_cmd: .type == "user" and (.message.content | type) == "string"
  and (.message.content | test("<command-name>/(clear|model|effort)</command-name>") or test("^\\s*<local-command-")); '

# running_of TRANSCRIPT SIZE [ENDED]: true when a turn runs. With SIZE
# (transcript bytes at the last turn end, from the Stop hook): the bytes after
# it hold a main-thread user/assistant entry or a queue enqueue that is not
# from before ENDED (the turn end, epoch seconds). Claude Code writes the
# turn's final assistant entry to disk AFTER the Stop hook has read the size
# (seen live on 8 of 9 idle sessions, 2026-12-21), so that late entry,
# stamped before the turn end, must not count as a new turn; without ENDED, or
# for an entry with no timestamp, every entry counts. Without SIZE (no turn
# record yet): the tail's last main-thread entry is a prompt or tool result,
# or a tool call, or something was enqueued after it.
running_of() {
  [ -r "$1" ] || { printf false; return; }
  if num "${2:-}"; then
    ro_end="${3:-}"
    num "$ro_end" || ro_end=-1
    tail -c +"$(($2 + 1))" -- "$1" 2>/dev/null | head -n 500 | jq -nR --argjson e "$ro_end" "$local_cmd"'
      def after_end: ([.timestamp | strings | sub("\\.[0-9]+"; "") | fromdateiso8601?] | first) as $t
        | $t == null or $t > $e;
      any(inputs | fromjson? | objects | select(local_cmd | not);
        (((.type == "user" or .type == "assistant") and (.isSidechain | not))
         or (.type == "queue-operation" and .operation == "enqueue"))
        and after_end)' 2>/dev/null || printf false
  else
    tail -n 200 -- "$1" 2>/dev/null | jq -nR "$local_cmd"'
      [inputs | fromjson? | objects | select(local_cmd | not)] as $e
      | ([$e | to_entries[] | select((.value.type == "user" or .value.type == "assistant") and (.value.isSidechain | not)) | .key] | last) as $l
      | if $l == null then false
        else ($e[$l].type == "user"
          or ([$e[$l].message.content] | flatten | any(.[]; (.type? // "") == "tool_use"))
          or ([$e[$l + 1 :][] | select(.type == "queue-operation" and .operation == "enqueue")] | length) > 0) end' 2>/dev/null || printf false
  fi
}

# has_turn_of TRANSCRIPT: the conversation has started a turn, or the owner
# has typed into it: a main-thread assistant entry, a queued prompt (enqueue),
# or a real prompt. Not a prompt: a meta entry (hook context), the echo of the
# /clear that opened this conversation, or a local command's output. A typed
# slash command such as /next-task IS one (its entry names the command before
# any reply exists). A large transcript has turns.
has_turn_of() {
  [ -r "$1" ] || { printf false; return; }
  [ "$(stat -c %s -- "$1" 2>/dev/null || printf 0)" -lt 2000000 ] || { printf true; return; }
  jq -nR '
    any(inputs | fromjson? | objects | select(.isSidechain | not);
      .type == "assistant"
      or (.type == "queue-operation" and .operation == "enqueue")
      or (.type == "user" and (.isMeta | not)
          and ((.message.content | type) != "string"
               or (.message.content
                   | (test("<command-name>/(clear|model|effort)</command-name>") or test("^\\s*<local-command-")) | not))))' \
    <"$1" 2>/dev/null || printf false
}

# children_of PID: the direct children of ONE process, from the kernel's
# per-thread child lists (/proc/PID/task/*/children, CONFIG_PROC_CHILDREN).
# Each pane reads only its own claude process, never the whole process table:
# a pane's work stays proportional to that pane. (The first version ran one sed
# per /proc/*/status file for every pane, ~1 s per pane at ~340 processes; a
# shared one-awk table read was ~11 ms per pass; this is ~3 ms per pane, run in
# the pane's own lane. Measured 2026-12-22.) A process that is gone reads empty.
children_of() {
  cat "$proc/$1"/task/*/children 2>/dev/null || true
}

# bg_count CLAUDE_PID TRANSCRIPT: background tasks of THIS conversation still
# running: children of the claude process whose stdout is a Claude Code task
# file .../tasks/<id>.output, where <id> appears in the transcript or one of its
# subagent transcripts (a task from before an earlier /clear does not count).
bg_count() {
  bc_n=0
  num "$1" || { printf 0; return; }
  for bc_c in $(children_of "$1"); do
    out="$(readlink -- "$proc/$bc_c/fd/1" 2>/dev/null)" || continue
    case "$out" in */tasks/*.output) ;; *) continue ;; esac
    id="${out##*/}" id="${id%.output}"
    # An unreadable transcript keeps the task counted (fail safe: no clear).
    if [ -r "$2" ] && ! grep -qF -- "$id" "$2" "${2%.jsonl}"/subagents/*.jsonl 2>/dev/null; then continue; fi
    bc_n=$((bc_n + 1))
  done
  printf '%s' "$bc_n"
}

# screen_of PANE: "DIALOG INPUT_EMPTY" from one capture-pane. Claude Code draws
# the input box as a line starting with U+276F between two rules; a dialog
# replaces it. Trailing blank rows are dropped first (a tall pane after /clear
# shows the box near the top). A failed capture is "false false" (not safe).
# The capture keeps colours (-e) because an idle box is not always blank: Claude
# Code draws placeholder / suggested-prompt ghost text there, DIM (SGR 2) with
# the cursor (reverse video) on its first letter, e.g.
#   ❯ <ESC>[7mR<ESC>[0;2mesend your message to try again<ESC>[0m
# A plain capture reads that as a typed draft, so the /clear never came (seen
# live 2026-12-21). typed_of drops dim text and a reverse-video cursor cell
# that runs straight into dim text; whatever remains is what the owner typed.
screen_of() {
  so_s="$(tmux capture-pane -p -e -t "%$1" 2>/dev/null)" || { printf 'false false'; return; }
  so_s="$(printf '%s\n' "$so_s" | LC_ALL=C awk '
    { l[NR] = $0; p = $0; gsub(/\033\[[0-9;]*m/, "", p) } p ~ /[^[:space:]]/ { n = NR }
    END { for (i = 1; i <= n; i++) print l[i] }' | tail -n 25)"
  so_p="$(printf '%s\n' "$so_s" | sed 's/\x1b\[[0-9;]*m//g')"
  case "$so_p" in *"Do you want"* | *"❯ 1."*) printf 'true false'; return ;; esac
  if printf '%s\n' "$so_s" | typed_of | grep -qx '❯ *'; then printf 'false true'; else printf 'false false'; fi
}

# typed_of: stdin = coloured capture lines; stdout = each line with its SGR
# codes removed, dim (ghost) text dropped, a reverse-video run dropped when dim
# text follows it directly (the cursor sitting on ghost text), NBSP -> space.
typed_of() {
  LC_ALL=C awk '
  function sgr(s,   k, a, m) {
    m = split(s, a, ";"); if (m == 0) { dim = 0; rev = 0; return }
    for (k = 1; k <= m; k++) {
      if (a[k] == "38" || a[k] == "48" || a[k] == "58") { k += (a[k + 1] == "2") ? 4 : 2; continue }
      if (a[k] == "" || a[k] == "0") { dim = 0; rev = 0 }
      else if (a[k] == "2") dim = 1
      else if (a[k] == "22") dim = 0
      else if (a[k] == "7") rev = 1
      else if (a[k] == "27") rev = 0
    }
  }
  {
    dim = 0; rev = 0; out = ""; pend = ""
    n = split($0, part, /\033\[[0-9;]*m/, sep)
    for (i = 1; i <= n; i++) {
      if (part[i] != "") {
        if (dim) pend = ""
        else if (rev) pend = pend part[i]
        else { out = out pend part[i]; pend = "" }
      }
      if (i < n) { s = sep[i]; sub(/^\033\[/, "", s); sub(/m$/, "", s); sgr(s) }
    }
    out = out pend; gsub(/\302\240/, " ", out); print out
  }'
}

# closeout_of ROOT SID: {started, continue_at, done} (epochs or null).
closeout_of() {
  co_st=null co_dn=null co_ca=null
  if command -v continue_closeout_started >/dev/null 2>&1; then
    co_st="$(continue_closeout_started "$1" "$2" 2>/dev/null)" || co_st=null
    co_dn="$(continue_closeout_done "$1" "$2" 2>/dev/null)" || co_dn=null
  fi
  co_f="$1/.session-state/CONTINUE.md"
  if [ -f "$co_f" ] && command -v continue_stamp >/dev/null 2>&1 &&
    [ -z "$(continue_stamp "$co_f" by)" ] && [ "$(continue_stamp "$co_f" sid)" = "$2" ]; then
    co_ca="$(continue_stamp "$co_f" epoch)"
    num "$co_ca" || co_ca=null
  fi
  num "$co_st" || co_st=null
  num "$co_dn" || co_dn=null
  printf '{"started":%s,"continue_at":%s,"done":%s}' "$co_st" "$co_ca" "$co_dn"
}

# limits_of ROOT: "THRESHOLD MARGIN" with the hook's override files.
limits_of() {
  lo_t="${AUTOPARK_THRESHOLD:-150000}"
  lo_o="$(cat "$dir/threshold" 2>/dev/null)"
  num "$lo_o" && [ "$lo_o" != 0 ] && lo_t="$lo_o"
  lo_o="$(cat "$1/.session-state/autopark-threshold" 2>/dev/null)"
  num "$lo_o" && [ "$lo_o" != 0 ] && lo_t="$lo_o"
  lo_m="${AUTOPARK_STOP_MARGIN:-25000}"
  lo_o="$(cat "$dir/stop-margin" 2>/dev/null)"
  num "$lo_o" && lo_m="$lo_o"
  num "$lo_m" || lo_m=0
  [ "$lo_m" -lt "$lo_t" ] || lo_m=0
  printf '%s %s' "$lo_t" "$lo_m"
}

# gather PANE: sets g_facts, the facts JSON for decide.jq (plus pane,
# transcript, root, claude_pid, which decide ignores), and g_sid, g_pid,
# g_wsid. Runs in the caller's shell (not in $(...)) so those stay set.
# Exit 1 = no pane file.
gather() {
  g_p="$1"
  g_pj="$(jfile "$dir/panes/$g_p.json")"
  [ "$g_pj" != null ] || return 1
  IFS='	' read -r g_sid g_tp g_root g_pid <<EOF
$(printf '%s' "$g_pj" | jq -r 'def d: if . == null or . == "" then "-" else tostring end; [(.sid | d), (.transcript | d), (.root | d), (.claude_pid | d)] | @tsv')
EOF
  g_w="$(jfile "$dir/watch/$g_p.json")"
  IFS='	' read -r g_wsid g_wsize g_wtok g_whas g_wtp g_wroot g_wsm g_wse <<EOF
$(printf '%s' "$g_w" | jq -r 'def d: if . == null or . == "" then "-" else tostring end; [(.sid | d), (.transcript_size | d), (.tokens | d), (.has_turn // false | tostring), (.transcript | d), (.root | d), (.seen_model | d), (.seen_effort | d)] | @tsv')
EOF
  g_now="$(now_s)"
  g_alive=false
  num "$g_pid" && [ -d "$proc/$g_pid" ] && g_alive=true
  if [ "$g_alive" = false ]; then
    g_facts="$(jq -cn --argjson now "$g_now" --arg p "$g_p" --arg s "$g_sid" --argjson w "$g_w" --argjson pj "$g_pj" \
      '{now: $now, alive: false, pane: $p, sid: $s, watch: $w, root: $pj.root, transcript: $pj.transcript, claude_pid: $pj.claude_pid}')"
    return 0
  fi
  g_size="$(stat -c %s -- "$g_tp" 2>/dev/null || printf 0)"
  g_turn="$(jfile "$dir/turns/$g_sid.json")"
  g_ask="$(jfile "$dir/asks/$g_sid.json")"
  # Tokens and has_turn are cached in the watch file for an unchanged transcript.
  if [ "$g_wsid" = "$g_sid" ] && [ "$g_wsize" = "$g_size" ] && num "$g_wtok"; then g_tok="$g_wtok"
  else g_tok="$(tokens_of "$g_tp")"; fi
  num "$g_tok" || g_tok=null
  # Model/effort the pane last ran with: from this transcript when it changed,
  # else the watch file's, which carries the old session's across a /clear (a
  # cleared transcript has no reply yet).
  g_sm="$g_wsm" g_se="$g_wse"
  if [ "$g_wsid" != "$g_sid" ] || [ "$g_wsize" != "$g_size" ] || [ "$g_sm" = - ]; then
    g_seen="$(seen_of "$g_tp")"
    if [ -n "$g_seen" ]; then
      IFS='	' read -r g_sm g_se <<EOF
$g_seen
EOF
    fi
  fi
  if [ -n "${AUTOPARK_MODEL:-}${AUTOPARK_EFFORT:-}" ] && switch_account "$g_tp"; then g_switch="$(switch_of "$g_sm" "$g_se")"; else g_switch=null; fi
  [ -n "$g_switch" ] || g_switch=null
  # has_turn: the transcript shows a turn, or UserPromptSubmit already recorded
  # a prompt for this sid (the owner typed; the transcript may lag behind).
  if [ "$g_wsid" = "$g_sid" ] && [ "$g_whas" = true ]; then g_has=true
  elif [ "$(printf '%s' "$g_turn" | jq -r '.started_at // empty | numbers' 2>/dev/null)" != "" ]; then g_has=true
  else g_has="$(has_turn_of "$g_tp")"; fi
  g_tsz="$(printf '%s' "$g_turn" | jq -r '.size // empty' 2>/dev/null)"
  g_run="$(running_of "$g_tp" "$g_tsz" "$(printf '%s' "$g_turn" | jq -r '.ended_at // empty' 2>/dev/null)")"
  g_co="$(closeout_of "$g_root" "$g_sid")"
  g_bg="$(bg_count "$g_pid" "$g_tp")"
  read -r g_dialog g_empty <<EOF
$(screen_of "$g_p")
EOF
  read -r g_thr g_mar <<EOF
$(limits_of "$g_root")
EOF
  g_prev=null
  # The pane sid changed since the last pass (a /clear): the old sid's facts,
  # so decide can tell an owner-typed /clear after a full close-out.
  if [ "$g_wsid" != - ] && [ "$g_wsid" != "$g_sid" ]; then
    [ "$g_wroot" != - ] || g_wroot="$g_root"
    g_pturn="$(jfile "$dir/turns/$g_wsid.json")"
    g_prun="$(running_of "$g_wtp" "$(printf '%s' "$g_pturn" | jq -r '.size // empty' 2>/dev/null)" \
      "$(printf '%s' "$g_pturn" | jq -r '.ended_at // empty' 2>/dev/null)")"
    g_prev="$(jq -cn --arg s "$g_wsid" --argjson a "$(jfile "$dir/asks/$g_wsid.json")" \
      --argjson c "$(closeout_of "$g_wroot" "$g_wsid")" --argjson t "$g_pturn" --argjson r "${g_prun:-false}" \
      '{sid: $s, ask: $a, closeout: $c, turn: $t, running: $r}')"
  fi
  g_facts="$(jq -cn --argjson now "$g_now" --arg p "$g_p" --arg s "$g_sid" --argjson tok "$g_tok" \
    --argjson thr "$g_thr" --argjson mar "$g_mar" --argjson size "$g_size" --argjson run "${g_run:-false}" \
    --argjson has "${g_has:-false}" --argjson turn "$g_turn" --argjson ask "$g_ask" --argjson co "$g_co" \
    --argjson bg "$g_bg" --argjson dialog "$g_dialog" --argjson empty "$g_empty" --argjson w "$g_w" \
    --argjson prev "$g_prev" --argjson pj "$g_pj" --argjson sw "$g_switch" --arg sm "$g_sm" --arg se "$g_se" '
    {now: $now, alive: true, pane: $p, sid: $s, tokens: $tok, threshold: $thr, margin: $mar,
     transcript_size: $size, running: $run, has_turn: $has, turn: $turn, ask: $ask, closeout: $co,
     bg_tasks: $bg, dialog: $dialog, input_empty: $empty, watch: $w, prev: $prev, switch: $sw,
     seen: {model: (if $sm == "-" then null else $sm end), effort: (if $se == "-" then null else $se end)},
     root: $pj.root, transcript: $pj.transcript, claude_pid: $pj.claude_pid}')"
  [ -n "$g_facts" ]
}

decide() { printf '%s' "$1" | jq -c -f "$decide_jq" 2>/dev/null; }

# ---- actions -----------------------------------------------------------------

# ask_text TOKENS THRESHOLD [HINT]: HINT (decide's .hint) names what is wrong
# with an earlier close-out and the exact remedy; it replaces the generic steps.
ask_text() {
  if [ -n "${3:-}" ]; then
    printf 'autopark (owner'"'"'s standing instruction): context is %s tokens (park threshold %s) and this session'"'"'s close-out is not valid yet. %s Once it is and this turn has ended, the watcher clears this session and resumes it with the next-task skill.' "$1" "$2" "$3"
  else
    printf 'autopark (owner'"'"'s standing instruction): context is %s tokens (park threshold %s). Close out now: finish or checkpoint the current step and start no new work, then run the closesess skill (/closesess); its last step writes the end mark (`claude-closeout done`). Once the close-out is complete and this turn has ended, the watcher clears this session and resumes it with the next-task skill.' "$1" "$2"
  fi
}
resume_text='autopark: resume now - run the next-task skill'

# send_sock CLAUDE_PID TEXT: one JSON line to the session's socket.
send_sock() {
  ss_m="$(jq -cn --arg t "$2" '{type: "user", message: {role: "user", content: $t}, priority: "next", from: "uds:autopark"}')"
  printf '%s\n' "$ss_m" | timeout 10 socat -t 2 - "UNIX-CONNECT:$sockdir/$1.sock" >/dev/null 2>&1
}

# record_socket_ask SID TOKENS: the ask record, written before the ask is sent.
# The hooks read the same record, so the session's own Stop hook does not ask
# again at the end of the close-out turn this ask starts.
record_socket_ask() {
  fact_put "$dir/asks/$1.json" \
    '.first_tokens = (.first_tokens // $t) | .last_tokens = $t | .last_at = $n | .count = ((.count // 0) + 1) | .via = "socket" | .socket = ((.socket // 0) + 1)' \
    --argjson t "$2" --argjson n "$(now_s)"
}

# switch_pane PANE TRANSCRIPT MODEL EFFORT: type `/model MODEL` and/or
# `/effort EFFORT` (an empty one is skipped) into a just-cleared pane; stdout =
# one line saying what happened, exit 1 = not done. One pane at a time (a host
# lock, $dir/switch.lock): each command rewrites the session's --settings file,
# which every pane of an account shares. Each command must show its
# <local-command-stdout> in the transcript within AUTOPARK_SWITCH_WAIT (15) s
# before the next is typed. Right after /clear Claude Code asks nothing for
# either; a dialog that shows anyway (a warm cache asks "Switch model?") is
# dismissed with Escape (= keep the model) and nothing more is typed.
switch_pane() {
  exec 8>"$dir/switch.lock"
  if ! flock -w "${AUTOPARK_SWITCH_LOCK_WAIT:-60}" 8; then
    exec 8>&-
    printf 'another pane held the switch lock for %s s; nothing typed' "${AUTOPARK_SWITCH_LOCK_WAIT:-60}"
    return 1
  fi
  sp_done=""
  for sp_c in "${3:+/model $3}" "${4:+/effort $4}"; do
    [ -n "$sp_c" ] || continue
    read -r sp_dialog sp_empty <<EOF
$(screen_of "$1")
EOF
    if [ "$sp_dialog" = true ] || [ "$sp_empty" != true ]; then
      printf '%sstopped before %s: input box not empty or a dialog shows' "${sp_done:+$sp_done; }" "$sp_c"
      exec 8>&-
      return 1
    fi
    sp_sz="$(stat -c %s -- "$2" 2>/dev/null || printf 0)"
    if ! { tmux send-keys -t "%$1" -l "$sp_c" && tmux send-keys -t "%$1" Enter; }; then
      printf '%ssend-keys failed for %s' "${sp_done:+$sp_done; }" "$sp_c"
      exec 8>&-
      return 1
    fi
    sp_ok=false sp_i=0
    while [ "$sp_i" -lt $((${AUTOPARK_SWITCH_WAIT:-15} * 2)) ]; do
      if tail -c +"$((sp_sz + 1))" -- "$2" 2>/dev/null | grep -qF '<local-command-stdout>'; then sp_ok=true; break; fi
      sleep 0.5
      sp_i=$((sp_i + 1))
    done
    if [ "$sp_ok" != true ]; then
      sp_why="no reply in ${AUTOPARK_SWITCH_WAIT:-15} s"
      if [ "$(screen_of "$1" | cut -d' ' -f1)" = true ]; then
        tmux send-keys -t "%$1" Escape
        sp_why="a dialog showed; Escape sent (model kept)"
      fi
      printf '%s%s: %s' "${sp_done:+$sp_done; }" "$sp_c" "$sp_why"
      exec 8>&-
      return 1
    fi
    sp_done="${sp_done:+$sp_done, }$sp_c"
  done
  exec 8>&-
  printf 'typed %s' "$sp_done"
}

# marker PANE STATE: the tmux-cmd-state writer for another pane: it addresses
# the pane through TMUX/TMUX_PANE, which a service does not have.
tmux_sock=""
marker() {
  [ -n "${AUTOPARK_TMUX_STATE:-}" ] || return 0
  [ -n "$tmux_sock" ] || tmux_sock="$(tmux display -p '#{socket_path}' 2>/dev/null)" || return 0
  [ -n "$tmux_sock" ] || return 0
  TMUX="$tmux_sock,0,0" TMUX_PANE="%$1" "$AUTOPARK_TMUX_STATE" "$2" >/dev/null 2>&1 || true
}
marker_now() { tmux display -p -t "%$1" '#{@cmd_state}' 2>/dev/null; }

# pass_one PANE: gather, decide, at most one step, watch file, log, marker.
pass_one() {
  p="$1"
  gather "$p" || return 0
  facts="$g_facts"
  d="$(decide "$facts")"
  [ -n "$d" ] || { say "$g_sid" "$p" "FAIL decide: no decision for these facts"; return 0; }
  step="$(printf '%s' "$d" | jq -r .step)"
  if [ "$step" = clear ] || [ "$step" = resume-ask ] || [ "$step" = switch ]; then
    # Right before acting: gather and decide again; only the same step acts.
    # For the resume ask this is the last look at the owner: a prompt typed
    # into the cleared session since the first gather (the owner ran
    # /next-task first) means a turn started, and no resume ask is sent.
    # gather reads this pane's claude children again too (a background task
    # may have started), and nothing beyond this pane.
    gather "$p" || return 0
    facts="$g_facts"
    d="$(decide "$facts")"
    [ -n "$d" ] || return 0
    step="$(printf '%s' "$d" | jq -r .step)"
  fi
  w_old="$(printf '%s' "$facts" | jq -c '.watch // {}')"
  if [ "$step" = drop ]; then
    # Only when the pane file still names the dead process (a new session may
    # have just taken the pane).
    if [ "$(jfile "$dir/panes/$p.json" | jq -r '.claude_pid // "-" | tostring')" = "$g_pid" ]; then
      rm -f -- "$dir/panes/$p.json" "$dir/watch/$p.json" "$dir/asks/$g_sid.json" "$dir/turns/$g_sid.json"
      say "$g_sid" "$p" "DROP GONE: $(printf '%s' "$d" | jq -r .why)"
      [ "$(printf '%s' "$w_old" | jq -r '.marked // false')" != true ] || [ "$(marker_now "$p")" != error ] || marker "$p" clear
    fi
    return 0
  fi
  # The watch record, written BEFORE the step acts (cleared_from, attempts).
  w_new="$(jq -cn --argjson f "$facts" --argjson d "$d" --argjson now "$(now_s)" \
    --argjson mk "$([ -n "${AUTOPARK_TMUX_STATE:-}" ] && printf true || printf false)" '
    ($f.watch // {}) as $w | $d.step as $st
    | $w + {
        state: $d.state,
        since: (if $w.state == $d.state then ($w.since // $now) else $now end),
        sid: $f.sid, root: $f.root, transcript: $f.transcript,
        transcript_size: $f.transcript_size, tokens: $f.tokens, has_turn: $f.has_turn,
        seen_model: $f.seen.model, seen_effort: $f.seen.effort,
        input_empty_since: (if $f.input_empty then (if $w.sid == $f.sid then ($w.input_empty_since // $now) else $now end) else null end),
        why: $d.why, stuck: ($d.stuck // false), marked: (($d.stuck // false) and $mk), pass_at: $now}
    | if ($st == "ask" or $st == "clear" or $st == "resume-ask" or $st == "switch") then .last_step = $st | .step_at = $now else . end
    | if $st == "clear" then
        .clear_tries = ((if $w.clear_sid == $f.sid then ($w.clear_tries // 0)
                         elif $w.cleared_from == $f.sid then 1 else 0 end) + 1)
        | .clear_sid = $f.sid
      else . end
    | if $st == "switch" then .switched_sid = $f.sid else . end
    | if $d.state == "CLEARED" then
        .attempts = ((if $w.resume_sid == $f.sid then ($w.attempts // 0) else 0 end) + (if $st == "resume-ask" then 1 else 0 end))
        | .auto_cleared = (if $w.resume_sid == $f.sid then ($w.auto_cleared // false)
                           else ($w.sid != $f.sid and $w.cleared_from != null and $w.cleared_from == $w.sid) end)
        | .resume_sid = $f.sid
      else . end')"
  state="$(printf '%s' "$d" | jq -r .state)"
  why="$(printf '%s' "$d" | jq -r .why)"
  case "$step" in
    ask)
      tok="$(printf '%s' "$facts" | jq -r '.tokens // 0')"
      record_socket_ask "$g_sid" "$tok" || { say "$g_sid" "$p" "FAIL ask: cannot write the ask record"; return 0; }
      put "$dir/watch/$p.json" "$w_new"
      if send_sock "$g_pid" "$(ask_text "$tok" "$(printf '%s' "$facts" | jq -r .threshold)" "$(printf '%s' "$d" | jq -r '.hint // empty')")"; then
        say "$g_sid" "$p" "ASK $state: $why"
      else say "$g_sid" "$p" "FAIL ask $state: socket $sockdir/$g_pid.sock not reachable"; fi
      ;;
    clear)
      # The try is counted BEFORE typing (a pass killed mid-typing still
      # counts it); cleared_from only once both keys are typed, so a /clear
      # that never reached the pane is retried (autopark-decide.jq clear_max).
      # Each tmux call is capped: a hung tmux (seen live 2027-01-01) must not
      # run into the per-pane timeout.
      put "$dir/watch/$p.json" "$w_new" || { say "$g_sid" "$p" "FAIL clear: cannot write the watch record; nothing typed"; return 0; }
      if timeout "${AUTOPARK_TYPE_TIMEOUT:-10}" tmux send-keys -t "%$p" -l '/clear' &&
        timeout "${AUTOPARK_TYPE_TIMEOUT:-10}" tmux send-keys -t "%$p" Enter; then
        put "$dir/watch/$p.json" "$(printf '%s' "$w_new" | jq -c --arg s "$g_sid" '.cleared_from = $s')" ||
          say "$g_sid" "$p" "FAIL clear: typed, but cannot record it in the watch record"
        say "$g_sid" "$p" "CLEAR $state: $why"
      else say "$g_sid" "$p" "FAIL clear: send-keys failed or took over ${AUTOPARK_TYPE_TIMEOUT:-10} s (try $(printf '%s' "$w_new" | jq -r .clear_tries))"; fi
      ;;
    switch)
      # switched_sid is in the watch record BEFORE anything is typed: whatever
      # happens next, the next pass goes on to the resume ask.
      put "$dir/watch/$p.json" "$w_new" || { say "$g_sid" "$p" "FAIL switch: cannot write the watch record; nothing typed"; return 0; }
      if sw_r="$(switch_pane "$p" "$g_tp" "$(printf '%s' "$facts" | jq -r '.switch.model // empty')" \
        "$(printf '%s' "$facts" | jq -r '.switch.effort // empty')")"; then
        say "$g_sid" "$p" "SWITCH $state: $why: $sw_r"
      else say "$g_sid" "$p" "FAIL switch $state: $sw_r"; fi
      ;;
    resume-ask)
      put "$dir/watch/$p.json" "$w_new"
      if send_sock "$g_pid" "$resume_text"; then
        say "$g_sid" "$p" "RESUME $state: $why"
      else say "$g_sid" "$p" "FAIL resume $state: socket $sockdir/$g_pid.sock not reachable"; fi
      ;;
    *)
      put "$dir/watch/$p.json" "$w_new"
      [ "$(printf '%s' "$w_old" | jq -r '.state // "-"')" = "$state" ] ||
        say "$g_sid" "$p" "STATE $(printf '%s' "$w_old" | jq -r '.state // "-"') -> $state: $why"
      ;;
  esac
  # The pane's previous session id was looked at for the last time on this pass
  # (its facts decide only an owner-typed /clear, on the pass that sees the
  # change; later passes go by watch.resume_sid): drop its fact files.
  if [ "$g_wsid" != - ] && [ "$g_wsid" != "$g_sid" ]; then
    rm -f -- "$dir/asks/$g_wsid.json" "$dir/turns/$g_wsid.json"
  fi
  # STUCK overlay: one log line at its onset; the red marker while it lasts.
  stuck="$(printf '%s' "$d" | jq -r '.stuck // false')"
  if [ "$stuck" = true ]; then
    [ "$(printf '%s' "$w_old" | jq -r '.stuck // false')" = true ] || say "$g_sid" "$p" "STUCK $state: $why"
    [ -z "${AUTOPARK_TMUX_STATE:-}" ] || [ "$(marker_now "$p")" = error ] || marker "$p" error
  elif [ "$(printf '%s' "$w_old" | jq -r '.marked // false')" = true ] && [ "$(marker_now "$p")" = error ]; then
    marker "$p" clear
  fi
}

panes() {
  for pf in "$dir"/panes/*.json; do
    [ -f "$pf" ] || continue
    pf="${pf##*/}" pf="${pf%.json}"
    num "$pf" && printf '%s\n' "$pf"
  done | sort -n
}

# fan_out SUBCOMMAND [PARALLEL-OPTS...]: run `$self SUBCOMMAND PANE` for every
# pane, AUTOPARK_JOBS (8) at a time, each killed after AUTOPARK_PANE_TIMEOUT
# (120) seconds, with GNU parallel. Each pane is its own process (they share no
# fact file: each writes its own watch/<pane> and asks|turns/<sid>; log lines
# are one O_APPEND printf each; each reads only its own claude process's
# children, see children_of). Per-pane start, runtime and exit go to
# watch/.joblog-SUBCOMMAND; a pane that timed out or failed gets one FAIL line
# (in the log for a pass, on stderr for status, which writes no log).
fan_out() {
  fo_sub="$1"
  shift
  mkdir -p -- "$dir/watch" || return 1
  panes | PARALLEL_HOME="$dir/parallel" parallel --will-cite \
    -j "${AUTOPARK_JOBS:-8}" --timeout "${AUTOPARK_PANE_TIMEOUT:-120}" \
    --joblog "$dir/watch/.joblog-$fo_sub" "$@" "$self" "$fo_sub" {} || true
  # Joblog columns: Seq Host Starttime JobRuntime Send Receive Exitval Signal Command.
  awk -F'\t' 'NR > 1 && ($7 != 0 || $8 != 0) { n = split($9, c, " "); print c[n], $7, $8, $4 }' \
    "$dir/watch/.joblog-$fo_sub" 2>/dev/null |
    while read -r fo_p fo_x fo_s fo_t; do
      fo_m="FAIL $fo_sub: exit $fo_x, signal $fo_s after ${fo_t%.*} s (timeout ${AUTOPARK_PANE_TIMEOUT:-120} s)"
      if [ "$fo_sub" = pass-one ]; then say - "$fo_p" "$fo_m"; else printf '%%%s %s\n' "$fo_p" "$fo_m" >&2; fi
    done
}

# pass_all: every pane once, in parallel (fan_out); the heartbeat after all.
pass_all() {
  fan_out pass-one
  mkdir -p -- "$dir/watch" && now_s >"$dir/watch/.pass"
}

# dur SECONDS: 45s, 12m, 3h05m.
dur() {
  if [ "$1" -lt 0 ]; then printf 0s
  elif [ "$1" -lt 60 ]; then printf '%ss' "$1"
  elif [ "$1" -lt 3600 ]; then printf '%sm' $(($1 / 60))
  else printf '%sh%02dm' $(($1 / 3600)) $((($1 % 3600) / 60)); fi
}

status() {
  st_now="$(now_s)"
  if [ -f "$dir/watch/.pass" ]; then
    st_hb="$(cat -- "$dir/watch/.pass" 2>/dev/null)"
    num "$st_hb" || st_hb="$st_now"
    printf 'watcher: last pass %s ago\n' "$(dur $((st_now - st_hb)))"
  else printf 'watcher: no pass recorded (is the claude-autopark service running?)\n'; fi
  printf '%-6s %-28s %7s %-21s %7s  %s\n' PANE WORKTREE TOKENS STATE SINCE WHY
  # Rows are gathered in parallel, printed in pane order (-k).
  export st_now
  st_out="$(fan_out status-row -k)"
  [ -z "$st_out" ] || printf '%s\n' "$st_out"
  st_rows="$(printf '%s' "$st_out" | grep -c .)"
  [ "$st_rows" -gt 0 ] || printf '(no Claude Code session in a tmux pane is tracked)\n'
}

# status_row PANE: its status line, or nothing (no pane file, no decision).
status_row() {
  gather "$1" || return 0
  facts="$g_facts"
  d="$(decide "$facts")"
  [ -n "$d" ] || return 0
  printf '%s\n%s\n' "$facts" "$d" | jq -rs --argjson now "$st_now" '
    .[0] as $f | .[1] as $d
    | ($f.watch // {}) as $w
    | [ "%\($f.pane)",
        (($f.root // "-") | split("/") | last | .[0:28]),
        (if ($f.tokens | type) == "number" then "\(($f.tokens / 1000) | floor)k" else "-" end),
        ($d.state + (if $d.stuck then " STUCK" else "" end)),
        (if $w.state == $d.state and ($w.since | type) == "number" then $now - $w.since else 0 end),
        $d.why ] | @tsv' |
    while IFS='	' read -r c1 c2 c3 c4 c5 c6; do
      printf '%-6s %-28s %7s %-21s %7s  %s\n' "$c1" "$c2" "$c3" "$c4" "$(dur "$c5")" "$c6"
    done
}

case "$mode" in
  run)
    mkdir -p -- "$dir/watch" || exit 1
    exec 9>"$dir/watch.lock"
    flock -n 9 || { say - - "SKIP watcher: another watcher holds $dir/watch.lock"; exit 1; }
    say - - "START watcher (every ${AUTOPARK_INTERVAL:-20} s)"
    # A tmux the watcher cannot reach reads every input box as busy: say so
    # (e.g. TMUX_TMPDIR missing from the service environment).
    tmux display -p '#{socket_path}' >/dev/null 2>&1 ||
      say - - "WARN tmux server not reachable (TMUX_TMPDIR=${TMUX_TMPDIR:-unset}): nothing can be cleared until it is"
    while :; do
      pass_all
      sleep "${AUTOPARK_INTERVAL:-20}"
    done
    ;;
  pass)
    mkdir -p -- "$dir/watch" || exit 1
    exec 9>"$dir/watch.lock"
    flock -w 60 9 || { printf 'claude-autopark: another watcher holds the lock\n' >&2; exit 1; }
    pass_all
    ;;
  status) status ;;
  # One pane, run by fan_out under GNU parallel (internal).
  pass-one) num "${2:-}" && pass_one "$2" ;;
  status-row) num "${2:-}" && status_row "$2" ;;
  *)
    printf 'usage: claude-autopark status | pass | run\n' >&2
    exit 2
    ;;
esac
exit 0
