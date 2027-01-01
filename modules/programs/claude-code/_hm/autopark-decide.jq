# autopark-decide.jq - the auto-park watcher's decision, as a PURE function.
#   jq -c -f autopark-decide.jq <facts.json
# One pane per call: facts in, {state, step, why, stuck} out. No I/O, no
# clock: everything comes from the facts, so a table of fact objects tests it.
#
# FACTS (gathered by the watcher on one pass; all times are epoch seconds,
# a missing record is null):
# {
#   "now": N,
#   "alive": BOOL,              claude_pid of panes/<pane>.json is running
#   "sid": S,                   panes/<pane>.json .sid (who is in the pane now)
#   "tokens": N|null,           context size (last main-thread assistant usage)
#   "threshold": N, "margin": N park threshold and end-of-turn margin
#   "transcript_size": N,       transcript bytes now
#   "running": BOOL,            a turn is running: the transcript bytes after
#                               turn.size hold a main-thread user/assistant
#                               entry or a queue enqueue (no turn record:
#                               judged from the whole transcript tail)
#   "has_turn": BOOL,           a turn has started in this conversation, or the
#                               owner typed into it: a main-thread assistant
#                               entry, a queued prompt, a real prompt (a typed
#                               /next-task counts; the /clear echo and hook
#                               context do not), or UserPromptSubmit recorded
#                               turn.started_at. After /clear: no resume ask.
#   "turn": {started_at, ended_at, prev_ended_at, size, continues} | null
#                               turns/<sid>.json (hooks)
#   "ask": {first_tokens, last_tokens, last_at, count, via, socket} | null
#                               asks/<sid>.json (socket = close-out asks the
#                               watcher sent over the session socket)
#   "closeout": {
#     "started": N|null,        .session-state/closeout-started/<sid>
#     "continue_at": N|null,    CONTINUE.md stamp epoch, only when the stamp's
#                               sid = sid and it is not by=hook
#     "done": N|null            .session-state/closeout-done/<sid>
#   },
#   "bg_tasks": N,              background tasks of this conversation running
#   "dialog": BOOL,             a dialog is showing in the pane
#   "input_empty": BOOL,        the input box is empty on this pass
#   "watch": {                  watch/<pane>.json, the watcher's own memory
#     "state", "since",         last decided state and since when
#     "sid",                    pane sid seen on the last pass
#     "last_step", "step_at",   last step taken and when
#     "attempts",               resume asks sent to resume_sid
#     "cleared_from",           sid the watcher typed /clear for (written once typed)
#     "clear_sid", "clear_tries", sid of the last /clear try and its tries (typed
#                               or typing failed; retried up to clear_max)
#     "resume_sid",             sid owed a resume (set on entering CLEARED)
#     "input_empty_since",      input box empty on every capture since (null = not)
#     "transcript_size"         transcript bytes on the last pass
#     "auto_cleared",           resume_sid's /clear was typed by the watcher
#     "switched_sid"            sid the model/effort switch was typed for (written first)
#   } | null,
#   "switch": {model, effort} | null
#                               what to type after the watcher's /clear: the
#                               wanted model / effort where it differs from what
#                               the pane last ran (null = nothing to switch)
#   "prev": {sid, ask, closeout, turn, running} | null
#                               the previous pane sid's facts, given when the
#                               pane sid changed since the last pass
# }
#
# OUTPUT: {state, step, why, stuck}
#   step: "none" | "wait" | "drop" (GONE: drop pane + watch files) |
#         "ask" (socket close-out ask) | "clear" (type /clear) |
#         "resume-ask" (socket ask: run the next-task skill) |
#         "switch" (type /model and/or /effort, then resume-ask next pass)
#   The watcher re-gathers the facts and re-runs this right before "clear",
#   "switch" and "resume-ask".
#
# STATES, first match wins:
#   GONE            claude process dead
#   CLEARED         the pane sid changed after a gated /clear and no turn has
#                   started in the new conversation: after the watcher's own
#                   /clear, first the model/effort switch when one is wanted
#                   (once, only while the box is empty and no dialog shows);
#                   then resume ask, once more
#                   after 3 min, then STUCK. Gated = the watcher typed it
#                   (watch.cleared_from = old sid), or the owner typed it and
#                   the OLD sid passed HARD GATE clauses 1-3 (clause 4, no
#                   background task / no dialog, cannot be checked after the
#                   fact; an owner clear without any ask also counts).
#   CLOSING         a close-out started at/after the last ask (or at most
#                   inflight_window before it: the ask landed while it ran), no
#                   end mark newer than its start: wait (STUCK after 30 min)
#   VOIDED          the end mark exists but a turn started after it: the
#                   close-out is stale, ask again (as NEEDS-CLOSEOUT)
#   READY-TO-CLEAR  HARD GATE 1-4 hold: type /clear when SAFE-TO-TYPE
#   WAITING         gate 1-2 hold but 3 or 4 does not yet, or not SAFE-TO-TYPE
#   NEEDS-CLOSEOUT  over the threshold, within the margin at a turn end, or
#                   asked: socket ask when idle and due (max 3, then STUCK)
#   OK              everything else
# STUCK overlay: any state but OK unchanged for 30 min (or an explicit dead
# end: resume never started, /clear not taking, socket asks exhausted).
#
# HARD GATE (all on the same pass):
#   1 closeout.done exists
#   2 ask.last_at <= started <= continue_at <= done; also started <=
#     continue_at <= done with ask.last_at <= done when either
#     - a RE-ask (ask.count >= 2): the session re-confirmed its CONTINUE.md is
#       current with `claude-closeout done` (the hook's "parked" rule) instead
#       of redoing the whole close-out, or
#     - the close-out was IN FLIGHT at the ask: started at most inflight_window
#       before it (a session that began /closesess on its own just under the
#       threshold, then crossed it mid-close-out; seen live 2026-12-30: the
#       finished close-out was refused as out of order and sat idle)
#   3 turn.ended_at >= done and no turn running since
#   4 no background task, no dialog
# SAFE-TO-TYPE: input empty now and continuously for >= 30 s
#   (watch.input_empty_since), and the transcript has not grown since the last pass.

def num: if type == "number" then . else null end;
def stuck_after: 1800;
def resume_retry: 180;
def clear_timeout: 60;
def clear_max: 2;
def ask_retry: 600;
def socket_max: 3;
def resume_max: 2;
def safe_quiet: 30;
def inflight_window: 600;

def done($f): $f.closeout.done | num;
def started($f): $f.closeout.started | num;
def cont($f): $f.closeout.continue_at | num;
def ask_at($f): $f.ask.last_at | num;
# The close-out started at the ask or at most inflight_window before it.
def started_for_ask($f):
  started($f) != null and ask_at($f) != null and started($f) >= ask_at($f) - inflight_window;

# HARD GATE clauses on a fact object (the current sid's, or .prev).
def g1($f): done($f) != null;
# $need_ask: a watcher-typed /clear needs an ask; an owner-typed one does not.
def g2($f; $need_ask):
  done($f) != null and started($f) != null and cont($f) != null
  and (if ask_at($f) == null then ($need_ask | not)
       else ask_at($f) <= started($f)
            or (ask_at($f) <= done($f) and ((($f.ask.count | num) // 1) >= 2 or started_for_ask($f))) end)
  and started($f) <= cont($f) and cont($f) <= done($f);
def g3($f): done($f) != null and (($f.turn.ended_at | num) // -1) >= done($f) and (($f.running // false) | not);
def g4($f): (($f.bg_tasks // 0) == 0) and (($f.dialog // false) | not);
# A turn started after the end mark: a prompt (started_at), or a second turn
# end after it (prev_ended_at = the end before the latest turn end).
def voided($f):
  done($f) != null
  and ((($f.turn.started_at | num) // -1) > done($f) or (($f.turn.prev_ended_at | num) // -1) >= done($f));

def base:
  . as $f
  | .now as $now
  | (.watch // {}) as $w
  | (.ask // null) as $ask
  | ((.tokens | num) // 0) as $tok
  | (.threshold // 150000) as $thr
  | (.margin // 0) as $mar
  | (($w.sid // .sid) != .sid) as $sid_changed
  | (.prev != null and .prev.sid == $w.sid and g1(.prev) and g2(.prev; false) and g3(.prev)) as $prev_gate
  | ($w.resume_sid == .sid
     or ($sid_changed and ($w.cleared_from != null and $w.cleared_from == $w.sid or $prev_gate))) as $owed
  | (if $w.resume_sid == .sid then ($w.attempts // 0) else 0 end) as $att
  # The watcher typed this /clear itself (not the owner): on the pass that sees
  # the sid change, cleared_from = the old sid; later passes go by the
  # watcher's record of that (watch.auto_cleared, written on entering CLEARED).
  | (if $w.resume_sid == .sid then ($w.auto_cleared // false)
     else ($sid_changed and $w.cleared_from != null and $w.cleared_from == $w.sid) end) as $auto_cleared
  # Model/effort switch before the first resume ask: only after the watcher's
  # own /clear (the owner may be at a pane they cleared), once per sid, only
  # while it is safe to type (empty input box, no dialog); otherwise skipped,
  # never at the cost of the resume ask.
  | ($auto_cleared and $w.switched_sid != .sid
     and ((.switch.model // null) != null or (.switch.effort // null) != null)
     and .input_empty and ((.dialog // false) | not)) as $switch_due
  | ($now - (($w.step_at | num) // 0)) as $since_step
  # /clear tries for this sid (typed, or typing failed).
  | (if $w.clear_sid == .sid then (($w.clear_tries | num) // 0)
     elif $w.cleared_from != null and $w.cleared_from == .sid then 1 else 0 end) as $clear_tries
  # A close-out ask is due: none yet; or the last ask is 10 min old and either
  # a close-out finished since it (voided or out of order: last ask <= end
  # mark) or no close-out started since it. Never sooner: a session that
  # answers with only `claude-closeout done` would otherwise be re-asked every
  # pass and go STUCK in a minute (seen live 2026-12-21).
  | ($ask == null
     or (($now - (ask_at($f) // 0)) >= ask_retry
         and ((done($f) != null and ask_at($f) != null and ask_at($f) <= done($f))
              or started($f) == null or started($f) < ask_at($f)))) as $ask_due
  # What is wrong with the close-out, for the re-ask text.
  | def hm: strflocaltime("%H:%M");
    (if $ask == null or done($f) == null then null
     elif voided($f) then "A turn ran after your close-out's end mark. If nothing changed since your CONTINUE.md, running `claude-closeout done` is enough; otherwise run the closesess skill again."
     elif cont($f) == null then "No .session-state/CONTINUE.md stamp was found for this session: run the closesess skill (its step 5 writes it), then `claude-closeout done`."
     elif started($f) != null and cont($f) < started($f) then "Your .session-state/CONTINUE.md (written \(cont($f) | hm)) is older than this close-out's start mark (\(started($f) | hm)): rewrite it (`claude-closeout continue write`, step 5 of the closesess skill), then run `claude-closeout done`."
     elif cont($f) > done($f) then "Your .session-state/CONTINUE.md was rewritten after the end mark: run `claude-closeout done` again."
     elif ask_at($f) > done($f) then "Your last close-out ended before this ask: run the closesess skill again (or, if nothing changed since your CONTINUE.md, `claude-closeout done`)."
     else null end) as $hint
  | (($ask.socket // 0) >= socket_max) as $socket_spent
  | def ask_step($state; $why):
      if .running then {state: $state, step: "wait", why: "\($why); a turn is running (the in-turn hooks ask)"}
      elif ($ask_due | not) then {state: $state, step: "wait", why: "\($why); asked \($now - ask_at($f)) s ago, waiting for the close-out"}
      elif $socket_spent then {state: $state, step: "none", why: "\($why); \(socket_max) socket asks unanswered", stuck: true}
      else {state: $state, step: "ask", why: $why} + (if $hint != null then {hint: $hint} else {} end) end;
  if (.alive | not) then {state: "GONE", step: "drop", why: "claude process gone"}

  elif $owed and (.has_turn | not) then
    (if $att == 0 and $switch_due then
       {state: "CLEARED", step: "switch",
        why: "cleared; switching to \([.switch.model, .switch.effort | strings] | join(" / ")) before the resume ask"}
     elif $att == 0 then {state: "CLEARED", step: "resume-ask", why: "cleared; asking it to run the next-task skill"}
     elif $since_step < resume_retry then {state: "CLEARED", step: "wait", why: "resume asked \($since_step) s ago, no turn yet"}
     elif $att < resume_max then {state: "CLEARED", step: "resume-ask", why: "no turn \(resume_retry) s after the resume ask; asking again"}
     else {state: "CLEARED", step: "none", why: "resume asked \($att) times, no turn started", stuck: true} end)

  elif $ask != null and started_for_ask($f)
       and (done($f) == null or done($f) < started($f)) then
    {state: "CLOSING", step: "wait", why: "close-out started, no end mark yet"}

  # done >= ask also covers a re-confirmed close-out (start mark before the
  # ask) that a later turn voided again.
  elif $ask != null and done($f) != null and done($f) >= ask_at($f) and voided($f) then
    ask_step("VOIDED"; "a turn ran after the close-out's end mark: close out again")

  elif $ask != null and g1($f) and g2($f; true) then
    (if (g3($f) | not) then
       {state: "WAITING", step: "wait",
        why: (if .running then "a turn is running after the end mark" else "the close-out turn has not ended yet" end)}
     elif (g4($f) | not) then
       {state: "WAITING", step: "wait",
        why: (if (.bg_tasks // 0) > 0 then "background task running (\(.bg_tasks))" else "a dialog is open" end)}
     elif $w.cleared_from != null and $w.cleared_from == .sid and $since_step < clear_timeout then
       {state: "READY-TO-CLEAR", step: "wait", why: "/clear sent, waiting for the new session"}
     # A /clear that did not take (the sid is unchanged) or whose typing failed
     # is typed again while the gate and the checks below still hold, up to
     # clear_max tries per sid; then a dead end. Seen live 2027-01-01: tmux
     # hung on the typing, the pass was killed and the session sat STUCK for
     # good. Old watch records (no clear_sid) count a recorded /clear as 1 try.
     elif $clear_tries >= clear_max then
       {state: "READY-TO-CLEAR", step: "none", stuck: true,
        why: (if $w.cleared_from == .sid then "/clear sent \($clear_tries) times but the session id did not change"
              else "typing /clear failed \($clear_tries) times" end)}
     elif (.input_empty | not) then {state: "WAITING", step: "wait", why: "input box not empty"}
     elif ($w.input_empty_since | num) == null or ($now - $w.input_empty_since) < safe_quiet then
       {state: "WAITING", step: "wait", why: "input box not empty for \(safe_quiet) s yet"}
     elif ($w.transcript_size | num) != null and $w.transcript_size != .transcript_size then
       {state: "WAITING", step: "wait", why: "transcript grew since the last pass"}
     else {state: "READY-TO-CLEAR", step: "clear", why: "close-out complete, session idle"} end)

  elif $tok >= $thr or ($tok >= ($thr - $mar) and (.running | not)) or $ask != null then
    ask_step("NEEDS-CLOSEOUT";
      if $ask == null then "context \($tok) tokens, not asked yet"
      elif g1($f) then "close-out ended out of order (ask <= start <= CONTINUE.md <= end mark fails)"
      else "context \($tok) tokens, no close-out since the ask" end)

  else {state: "OK", step: "none", why: "under the limits"} end;

. as $f
| base
| .stuck = ((.stuck // false)
    or (.state != "OK" and .state != "GONE" and ($f.watch.state // null) == .state
        and ($f.now - (($f.watch.since | num) // $f.now)) >= stuck_after))
