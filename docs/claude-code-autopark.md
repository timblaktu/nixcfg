# Claude Code auto-park

How a Claude Code session on this machine keeps working on its own while its context is small, and, once the context gets large, closes out, clears itself and resumes in a fresh context, without you typing anything. It waits for you only when it truly needs a decision. This page is the reference for that machinery; what the close-out writes and how the next session reads it is in [session continuity](claude-code-session-continuity.md).

Words used below: **context** = the conversation Claude Code sends to the model on each turn, measured in tokens. **Turn** = one round of model work, from a prompt to the point where the session waits again. **Close-out** = `/closesess`, the end-of-session command that writes `.session-state/CONTINUE.md`. **Hook** = a script Claude Code runs on an event ([hooks reference](https://code.claude.com/docs/en/hooks)). **sid** = the Claude Code session id; it changes at every `/clear`. **Pane** = the tmux pane the session runs in. **Threshold** = `autoPark.thresholdTokens` (default 150000). **Margin** = `autoPark.stopMarginTokens` (default 25000): a turn that ends within this many tokens of the threshold is treated as being at it, because the next turn could cross it.

## What it does

```
├─ HOOKS (in each session)     ──► record facts; auto-continue under the margin; ask for a close-out at it
│   ├─ SessionStart            ──► which session is in this pane now
│   ├─ UserPromptSubmit        ──► a turn started (you spoke); resets the auto-continue count
│   ├─ Stop                    ──► a turn ended (and where in the transcript); AUTO-CONTINUE or close-out ask
│   └─ PreToolUse/PostToolUse  ──► close-out ask in the middle of a long turn (main thread only)
├─ /closesess                  ──► start mark, CONTINUE.md stamp, END mark (its very last action)
├─ WATCHER (systemd user service, every 20 s)
│   └─ per pane: gather facts ──► decide the state ──► take at most one step ──► one log line
└─ claude-autopark status      ──► one row per pane: tokens, state, since when, why it waits
```

Two jobs, split by context size:

- **Under the margin, keep going.** When a turn ends, the Stop hook tells the model to continue with the next step or task, unless the turn ended on a question for you. You no longer type `/next-task` to keep a session moving.
- **At the margin, park.** The session is asked to close out. A watcher then sees the finished close-out, types `/clear` into the pane when that is safe, and asks the fresh session to run the next-task skill, which continues from `CONTINUE.md`.

Why a watcher rather than one-shot triggers: a job started by one moment (one line of model output) runs its checks once, and any missed moment strands the session. The watcher is level-triggered: it looks at the current facts every 20 seconds, so a missed moment is simply handled on the next pass, and a session that stays stuck is flagged instead of failing silently.

## Auto-continue at the end of a turn

On every main-thread Stop (the hook input has no `agent_id`, so subagents are excluded), the Stop hook checks, in this order, and the first match wins:

| # | Condition | Hook does |
|---|-----------|-----------|
| 1 | context >= threshold - margin | blocks the stop with the close-out ask; the model runs `/closesess` in the same turn; from there the watcher takes over |
| 2 | an owner gate is pending: the last assistant message has a gate sentinel (`USER_INPUT_REQUIRED`, `BLOCKING_FAILURE`, `ALL_TASKS_DONE`, `AWAITING_OWNER`), or the turn called `AskUserQuestion` and it went unanswered | allows the stop: the session waits for you |
| 3 | loop guard: the previous auto-continue produced no tool call, or 20 auto-continues have run since your last own prompt | allows the stop |
| 4 | anything else | blocks the stop with: keep working on the next actionable step or frontier task; ask with `AskUserQuestion` if you need the owner; otherwise end with exactly one sentinel line |

The model decides whether more work exists, because it has the plan in its context. If it wrongly thinks there is more, the cost is one short extra turn, which the loop guard bounds. The next-task skill prints `AWAITING_OWNER` at each Present/STOP point, so a task that needs your approval always stops for it.

Auto-continue runs in every session under the margin, not only in `/next-task` runs. A session waits for you only when it needs or wants your guidance, and then it asks in the normal way.

## The whole process

The watcher derives each pane's state from facts on every pass, then takes at most one step.

```mermaid
---
title: "Auto-park: one pane's states, as the watcher sees them every 20 s"
---
stateDiagram-v2
  direction TB
  state "OK" as OK
  state "NEEDS-CLOSEOUT" as NEEDS
  state "CLOSING" as CLOSING
  state "READY-TO-CLEAR" as READY
  state "WAITING" as WAITING
  state "VOIDED" as VOIDED
  state "CLEARED" as CLEARED

  [*] --> OK
  OK --> OK: turn ends under the margin,<br/>Stop hook auto-continues
  OK --> NEEDS: context reaches<br/>threshold - margin
  NEEDS --> NEEDS: no close-out yet,<br/>asked again (in-turn or socket)
  NEEDS --> CLOSING: /closesess writes its start mark
  CLOSING --> READY: end mark written and<br/>the turn ended after it
  READY --> WAITING: background task, dialog,<br/>or input box not safe
  WAITING --> READY: the hold is gone
  READY --> VOIDED: a turn starts after the end mark<br/>(also from WAITING)
  VOIDED --> NEEDS: close out again
  READY --> CLEARED: watcher types /clear<br/>(or you do)
  CLEARED --> OK: socket ask runs the<br/>next-task skill

  note left of CLOSING: STUCK overlay - any non-OK state<br/>unchanged for 30 min turns the<br/>status-bar marker red
```

What each state means and what the watcher does in it. The watcher checks these top to bottom and the first match wins:

| State | Defined by | Watcher step |
|-------|------------|--------------|
| GONE | the claude process of the pane has exited | delete the pane's fact files |
| CLEARED | the pane has a new sid after a gated `/clear` (typed by the watcher, or typed by you when the old sid's close-out had passed the HARD GATE), and the fresh session has no turn yet: no reply, no queued prompt, no prompt you typed (a typed `/next-task` counts), and no turn start recorded by UserPromptSubmit | socket ask "autopark: resume now - run the next-task skill"; once more after 3 min; then STUCK |
| CLOSING | a close-out start mark at or after the last ask, and no end mark newer than it | wait |
| VOIDED | an end mark exists, but a main-thread turn started after it | handled as NEEDS-CLOSEOUT: the old close-out is stale, close out again |
| READY-TO-CLEAR | all four HARD GATE clauses hold | type `/clear` if SAFE-TO-TYPE holds, otherwise WAITING |
| WAITING | the close-out is complete, but a background task, a dialog or the input box holds the clear | wait; checked again on the next pass |
| NEEDS-CLOSEOUT | context >= threshold, or the last turn ended within the margin, and no valid close-out since the last ask | no turn running: socket ask (see [ask policy](#ask-policy)); turn running: wait, the in-turn hooks ask |
| OK | everything else | none |

**STUCK** is an overlay, not a state of its own: any state other than OK that has not changed for 30 minutes is logged once and turns the tmux status-bar marker red (it uses the existing `error` colour). The watcher keeps evaluating, so a session that becomes unblocked carries on by itself.

The decision is a pure function (`decide.jq`: facts JSON and the current time in, `{state, step, why}` out), so it is tested as a table of fact sets rather than with timing-dependent fixtures (check `autopark-decide`). The watcher around it is tested against a fake tmux, a fake socket, a fake `/proc` and a fake clock (check `autopark-watcher`).

## The rules that protect your work

### HARD GATE: when `/clear` may happen

All four clauses must hold on the same pass:

1. `closeout-done/<sid>` exists (`/closesess` writes it as its very last action).
2. The order is right: last ask <= start mark <= `CONTINUE.md` stamp (this sid, not written by a hook) <= end mark. On a re-ask (the second ask or later), a re-confirmation also counts: start mark <= `CONTINUE.md` stamp <= end mark with the last ask <= end mark. That is a session that judged its `CONTINUE.md` still current and ran only `claude-closeout done`, which is the rule the hooks already use to show "parked".
3. The turn that ran the close-out ended after the end mark, and no turn has run since.
4. No background task of this conversation is running, and no dialog is open.

A close-out that is abandoned half-way, or that more work happened after, never passes, so `/clear` never throws away work that `CONTINUE.md` does not describe.

### SAFE-TO-TYPE: when the watcher may type into the pane

- The input box was empty on this pass AND on a capture at least 30 s earlier, with no non-empty capture in between.
- The transcript has not grown since the last pass. Input from your phone (Remote Control) never touches tmux; this clause catches it.

Right before typing `/clear`, and right before sending the resume ask, the watcher gathers the facts again and re-runs the decision; only the same step goes ahead. Before typing it records `cleared_from=<sid>` first, then types `/clear` and Enter. If the pane's sid has not changed 60 s later, it logs a failure and marks the pane STUCK. It never types `/clear` twice for the same sid. `/clear` is the only thing ever typed; everything else goes through the session socket.

### Is a turn running?

Not read from the screen (the input box is drawn even while a turn runs). The Stop hook records the transcript size in bytes and the time when a turn ends. The watcher reads only the bytes after that offset: a turn is running when they contain a main-thread `user` or `assistant` entry or a queued prompt (`enqueue`) stamped after the turn end. Claude Code writes the turn's final reply to disk after the Stop hook has read the size, so that entry, stamped before the turn end, does not count. Bookkeeping the harness writes after a turn (dequeues, summaries) does not count either.

### Other facts

- **Context size**: the token count of the last model reply, from the transcript tail.
- **Background task**: a child process of the claude process writing a `tasks/*.output` file whose task this conversation started. A task left running from before an earlier `/clear` is ignored.
- **Dialog and input box**: one `tmux capture-pane`, trailing blank rows dropped, so a tall pane reads the same as a short one.

## Fact files

The hooks only record facts; the watcher only reads them (plus its own memory), and removes a sid's `turns` and `asks` files once the pane has moved on to a new sid or its process has exited. Runtime files live under `$XDG_RUNTIME_DIR/claude-autopark/` and disappear on reboot, as the sessions do. Every write is atomic (temp file + `mv`).

| File | Writer | Content | Notes |
|------|--------|---------|-------|
| `panes/<pane>.json` | SessionStart (startup, clear, resume, compact) | pane, sid, transcript, worktree root, claude pid, source, time | `<pane>` is `$TMUX_PANE` without `%`; a `/clear` overwrites it, so the watcher follows the pane, not the sid. No `$TMUX_PANE` = not tracked. |
| `turns/<sid>.json` | UserPromptSubmit, Stop, PostToolUse | started_at, ended_at, prev_ended_at, size (transcript bytes at turn end), continues, chk_at | `continues` is the auto-continue count, reset by your prompt; `chk_at` throttles the PostToolUse check to one per 10 s |
| `asks/<sid>.json` | whoever asks (Stop, tool hooks, watcher) | first_tokens, last_tokens, last_at, count, via, socket | one record shared by all three senders; removed by SessionStart(startup/clear) of that sid |
| `watch/<pane>.json` | watcher only | state, since, last_step, step_at, attempts, cleared_from, input_empty_since | the watcher's memory; losing it only resets timers |
| `<root>/.session-state/closeout-started/<sid>` | `/closesess` step 1 (`claude-closeout snapshot`) | epoch | start mark |
| `<root>/.session-state/closeout-done/<sid>` | `/closesess` last step (`claude-closeout done`) | epoch | end mark, HARD GATE clause 1 |
| `CONTINUE.md` stamp | `/closesess` step 5 (`claude-closeout continue write`) | sid, by, epoch | see [session continuity](claude-code-session-continuity.md) |

## Ask policy

One ask record per sid (`asks/<sid>.json`), three senders:

- **In-turn** (Stop hook, tool hooks): at the first crossing (the threshold mid-turn, threshold - margin at a turn end), then again every `autoPark.reaskStepTokens` (default 20000) tokens without a close-out, and at once when a turn has run after a completed close-out (VOIDED). Never while a close-out is under way (a start mark at or after the last ask holds the re-ask for 30 minutes, so a close-out abandoned half-way is asked again later), and never once this session wrote `CONTINUE.md` after the last ask. Tool hooks skip subagents (hook input with `agent_id`).
- **Watcher, over the session socket**: for an idle session in NEEDS-CLOSEOUT, which no hook can reach because no turn ends. Every Claude Code process listens on `$XDG_RUNTIME_DIR/cc-socks/<pid>.sock`; a message posted there joins the session's queue with priority `next`, never touches the input box, and is delivered after the current turn. The watcher asks when there is no ask yet, or when the last ask is 10 min old and either no start mark followed it or the close-out that followed it is not valid (VOIDED, or out of order). Never sooner, so a session that answers with only `claude-closeout done` is not re-asked on every pass. A re-ask about an invalid close-out names what is wrong and the exact remedy (for example "your `CONTINUE.md` (written 15:20) is older than this close-out's start mark (15:43): rewrite it, then run `claude-closeout done`", or after VOIDED "if nothing changed, `claude-closeout done` is enough"). At most 3 socket asks per sid, then STUCK.
- **After `/clear`**: the watcher posts "autopark: resume now - run the next-task skill" over the socket. A slash command sent over the socket is not run, but a skill it names is.

Because the record is shared, a close-out the watcher asked for is not asked for again by the Stop hook when the close-out turn ends (an ask after the start mark would break the HARD GATE order and start the close-out over).

A socket message reaches the model with the trust of a message from another session. So, with the watcher on, every SessionStart of a session in a tmux pane adds context saying that a message from `uds:autopark` is your standing instruction: close out when it asks, run the next-task skill when it says so.

Every step is either harmless to repeat (wait, log) or guarded by a record written before it acts: an ask by `asks/<sid>.json`, `/clear` by `cleared_from`, the resume ask by `attempts`. Only one watcher runs (one systemd unit, plus `flock` on the state directory).

## The watcher service

`systemd --user` unit `claude-autopark`, installed by the claude-code Home Manager module when `autoPark.autoClear.enable` is on (Linux only). It runs `claude-autopark run`: a pass over every tracked pane every `autoPark.autoClear.intervalSeconds` (default 20). Per pane, one pass:

1. gathers the facts (fact files, transcript tail, `/proc`, one `capture-pane`);
2. runs `decide.jq` on them;
3. writes `watch/<pane>.json`, then takes the step, if any: socket ask, `/clear`, resume ask, or dropping a dead pane's files;
4. logs one line to `$XDG_RUNTIME_DIR/claude-autopark/autoclear.log` for each step taken, each state change and each STUCK onset (`<time> <sid> %<pane> ASK|CLEAR|RESUME|DROP|STATE|STUCK|FAIL ...`);
5. sets the red `error` marker on a STUCK pane through the shared `tmux-cmd-state` writer, and removes it once the pane moves on.

The blue `parked` marker is set by the Stop hook, not the watcher: a turn that ends with this session's close-out complete shows it, so you can see at a glance which panes are closed out and about to be cleared. The `/clear` resets it.

`claude-autopark pass` runs a single pass by hand. tmux is taken from your profile, so the watcher talks to your running tmux server.

## One pass: panes checked in parallel

A pass looks at every tracked pane once: gather the facts, decide, take at most one step. The panes do not depend on each other, so the watcher checks up to 8 of them at the same time, each in its own process, with [GNU parallel](https://www.gnu.org/software/parallel/). A pass then takes about as long as its slowest pane rather than the sum of all panes, and a pane that hangs is killed after 120 s instead of holding up every other session.

```mermaid
---
title: "One watcher pass: panes fanned out with GNU parallel"
---
flowchart TD
  B["list every tracked pane, in number order"]
  B --> C["GNU parallel: 8 slots, 120 s limit per pane"]
  C --> D["one process per pane: claude-autopark pass-one PANE"]
  D --> E["gather facts: this pane only (its fact files, transcript tail, its claude children, one capture-pane)"]
  E --> F["decide (decide.jq)"]
  F --> G{"step is /clear or the resume ask?"}
  G -- no --> H["write watch/pane.json, take the step if any (ask, drop), log"]
  G -- yes --> I["gather this pane again and decide again"]
  I --> J{"same step?"}
  J -- yes --> K["type /clear or send the resume ask, log"]
  J -- no --> L["no step this pass"]
  H --> M["joblog row: start, runtime, exit 0"]
  K --> M
  L --> M
  D -. "still running at 120 s" .-> N["parallel kills the pane process"]
  N --> O["joblog row: exit and signal"]
  M --> P["all panes done"]
  O --> P
  P --> Q["each failed joblog row becomes one FAIL pass-one line"]
  Q --> R["heartbeat: watch/.pass"]
```

Each pane process reads only what belongs to its own pane: its fact files, the tail of its transcript, one `capture-pane`, and the direct children of its own `claude` process, from the kernel list `/proc/<claude-pid>/task/*/children` (about 3 ms; it never scans the whole process table). The background-task check needs nothing more: a background task is a child of that `claude` process whose output is a `tasks/<id>.output` file. Right before a `/clear` or a resume ask the pane gathers again, its child list included, so a background task started a moment ago still holds the clear. No lane does work that belongs to another pane, so adding panes adds lanes, not work per lane.

An illustration of one pass (not to scale: a real pane takes about 0.1 s, the limit is 120 s). GNU parallel starts the panes in number order, each in the first slot that frees up, so a slot has no fixed set of panes. Pane 5 hangs; the other 22 panes still get their turn in the 7 free slots, and the pass ends when pane 5 is killed:

```mermaid
---
title: "Illustrative: 23 panes in 8 slots, pane 5 hangs until the time limit"
---
gantt
  dateFormat X
  axisFormat %S
  section slot 1
  pane 1                    :t01, 0, 2s
  pane 12                   :t12, after t01, 1s
  pane 17                   :t17, after t12, 2s
  section slot 2
  pane 2                    :t02, 0, 1s
  pane 9                    :t09, after t02, 2s
  pane 18                   :t18, after t09, 2s
  section slot 3
  pane 3                    :t03, 0, 2s
  pane 13                   :t13, after t03, 2s
  pane 22                   :t22, after t13, 1s
  section slot 4
  pane 4                    :t04, 0, 1s
  pane 10                   :t10, after t04, 2s
  pane 19                   :t19, after t10, 2s
  section slot 5
  pane 5 hangs until killed :crit, t05, 0, 12s
  section slot 6
  pane 6                    :t06, 0, 2s
  pane 14                   :t14, after t06, 2s
  pane 23                   :t23, after t14, 2s
  section slot 7
  pane 7                    :t07, 0, 1s
  pane 11                   :t11, after t07, 1s
  pane 15                   :t15, after t11, 1s
  pane 20                   :t20, after t15, 2s
  section slot 8
  pane 8                    :t08, 0, 2s
  pane 16                   :t16, after t08, 1s
  pane 21                   :t21, after t16, 1s
  section after all
  FAIL line and heartbeat   :milestone, m1, after t05, 0s

```

Measured with `claude-autopark status` (the same gathering and decision as a pass) on about 23 panes:

| version | status time | why |
|---|---|---|
| serial, one `sed` per process per pane | 26.4 s | ~1.02 s per pane in the background-task check: one `sed` over each of ~340 `/proc/*/status` files for every pane, ~7,800 forks per pass |
| serial, process table read once | 3.2 s | the rest of a pane costs ~0.1 s |
| 8 at a time, hand-written bash job control | 0.54 s (0.73 s deployed) | |
| 8 at a time, GNU parallel (current) | 0.74-1.2 s live (same 24 rows) | adds ~0.3-0.5 s of perl start-up per pass (23 no-op jobs) |

Before the change a pass took ~26 s, so with the 20 s sleep a cycle was ~46 s and parking one session took ~3 min. Now a cycle is close to the 20 s interval.

### Why panes can run at once

- **No shared fact file.** Each pane process writes only its own `watch/<pane>.json` and the `asks/<sid>.json` and `turns/<sid>.json` of its own session.
- **Log lines do not interleave.** Every log line is one `printf` to a file opened for append (`O_APPEND`), so each line lands whole.
- **Still one watcher.** The pane processes inherit the run loop's `flock` on the state directory, so a second watcher still cannot start while a pass runs.
- **A killed pane is safe.** A pane process killed mid-action is decided again from the facts on the next pass, exactly as after a watcher restart: every step is either harmless to repeat or guarded by a record written before it acts (see [ask policy](#ask-policy)).

### Settings

| setting | default | meaning |
|---|---|---|
| `AUTOPARK_JOBS` | 8 | panes checked at the same time |
| `AUTOPARK_PANE_TIMEOUT` | 120 | seconds before a pane process is killed |

Each pane runs as an internal subcommand, `claude-autopark pass-one PANE` (a pass) or `claude-autopark status-row PANE` (`status`). GNU parallel writes one row per pane to `$XDG_RUNTIME_DIR/claude-autopark/watch/.joblog-pass-one` or `watch/.joblog-status-row`, overwritten each run, with the columns `Seq Host Starttime JobRuntime Send Receive Exitval Signal Command`. After a pass, every row with a nonzero `Exitval` or `Signal` becomes one log line, `<time> - %<pane> FAIL pass-one: exit X, signal S after T s (timeout 120 s)`. `status` keeps pane order (`-k`), writes no log, and prints its FAIL lines on stderr.

### Why GNU parallel

- **It has what a long-running fan-out needs**: a per-job time limit (`--timeout`), a record of each job's runtime and exit (`--joblog`), output kept in input order (`-k`) and each job's output printed whole, not interleaved.
- **Hand-written bash job control** (background subshells counted down with `wait -n`, a temp directory to print status rows in order) worked, but had no time limit and no per-pane record, and took ~24 more lines.
- **`xargs -P`** runs jobs at once but has no time limit, no job log and no ordered output, so all three would be hand-written again.
- **Cost**: ~0.4 s of perl start-up per pass, against a 20 s interval; perl is already in git's closure.

## `claude-autopark status`

The answer to "why didn't this session park?". It runs the same fact gathering and decision as the watcher, but only reads: it types nothing, sends nothing and writes no file. A first line says how long ago the watcher's last pass was. Then one row per tracked pane:

| Column | Meaning |
|--------|---------|
| pane | tmux pane |
| worktree | the session's worktree (its directory name) |
| tokens | context size now |
| state | the state above, with `STUCK` added when the overlay applies |
| since | how long it has been in that state |
| why | the decision's reason, e.g. "background task bash_3 running" or "input box not empty" |

The watcher's log shows the same reasons over time.

## Edge cases

### You are typing, or a draft sits in the input box

```mermaid
---
title: "Edge case: owner typing or a draft in the input box"
---
sequenceDiagram
  autonumber
  actor Owner
  participant Pane as tmux pane (input box)
  participant Watcher
  Note over Watcher: close-out complete, HARD GATE holds
  Owner->>Pane: types a draft (not sent)
  Watcher->>Pane: capture-pane
  Pane-->>Watcher: input box not empty
  Note over Watcher: SAFE-TO-TYPE fails, state WAITING, nothing typed
  Owner->>Pane: deletes the draft
  Watcher->>Pane: capture-pane (next pass)
  Pane-->>Watcher: empty, but empty for less than 30 s
  Note over Watcher: still WAITING
  Watcher->>Pane: capture-pane, 30 s or more later
  Pane-->>Watcher: still empty, transcript unchanged
  Note over Watcher: re-gather facts, re-run decide,<br/>record cleared_from
  Watcher->>Pane: types /clear + Enter
```

If you send the draft instead, a new turn starts after the end mark and the pane becomes VOIDED (see below): nothing you typed is ever overwritten or cleared.

### A socket ask arrives while a turn is running

```mermaid
---
title: "Edge case: socket ask arrives mid-turn"
---
sequenceDiagram
  autonumber
  actor Owner
  participant Session as Claude session
  participant Watcher
  Note over Watcher: pass N: session idle and over the threshold (NEEDS-CLOSEOUT)
  Owner->>Session: sends a prompt (a turn starts)
  Watcher->>Session: socket ask "close out" (priority next)
  Note over Session: queued, the input box is untouched,<br/>the running turn is not interrupted
  Note over Session: finishes the owner's turn,<br/>then dequeues the ask and runs /closesess
  Note over Watcher: next passes: CLOSING, then READY-TO-CLEAR
```

### A turn is woken after the end mark

```mermaid
---
title: "Edge case: turn woken after the end mark voids the gate"
---
sequenceDiagram
  autonumber
  participant Session as Claude session
  participant Files as fact files
  participant Watcher
  Session->>Files: /closesess: start mark, CONTINUE stamp, end mark
  Session->>Files: Stop: turn ended (after the end mark)
  Note over Session: a task notification arrives (or you send a prompt)
  Session->>Files: transcript grows: a new main-thread turn
  Watcher->>Files: read facts
  Note over Watcher: turn started after the end mark: VOIDED<br/>the close-out no longer describes the work
  Note over Watcher: no /clear on a stale close-out
  Watcher->>Session: close-out ask again (in-turn hook, or socket once idle)
  Session->>Files: /closesess again: new start, stamp, end marks
  Note over Watcher: HARD GATE holds for the new marks: READY-TO-CLEAR
```

### A background task is running

```mermaid
---
title: "Edge case: background task holds the clear"
---
sequenceDiagram
  autonumber
  participant Session as Claude session
  participant Task as background task
  participant Watcher
  Session->>Task: starts a long background command
  Note over Session: /closesess completes, turn ends
  loop every 20 s while the task runs
    Watcher->>Task: /proc: still writing tasks/*.output?
    Note over Watcher: HARD GATE clause 4 fails: WAITING
  end
  Task-->>Session: exits
  alt its notification wakes a turn
    Note over Watcher: turn after the end mark: VOIDED, close out again
  else no new turn
    Watcher->>Session: SAFE-TO-TYPE holds: types /clear
  end
```

A task left running from before an earlier `/clear` is not this conversation's and does not hold the gate.

### A close-out that never writes the end mark

```mermaid
---
title: "Edge case: close-out without the end mark goes STUCK, never cleared"
---
sequenceDiagram
  autonumber
  participant Session as Claude session
  participant Files as fact files
  participant Watcher
  participant Bar as tmux status bar
  Session->>Files: start mark (step 1)
  Session->>Files: CONTINUE.md stamp (step 5)
  Note over Session: the close-out stops before its last step<br/>(an old /closesess, an error, an interrupt)
  loop every 20 s
    Watcher->>Files: start mark, no end mark
    Note over Watcher: CLOSING: wait
  end
  Note over Watcher: 30 min in CLOSING
  Watcher->>Bar: marker turns red (STUCK), one log line
  Note over Watcher: never types /clear without the end mark
  Note over Session: you finish or re-run /closesess: end mark written,<br/>the watcher carries on from READY-TO-CLEAR
```

### A tall pane

```mermaid
---
title: "Edge case: tall pane after /clear"
---
sequenceDiagram
  autonumber
  participant Pane as tall tmux pane
  participant Watcher
  participant Transcript as new transcript
  participant New as fresh session
  Watcher->>Pane: types /clear
  Note over Pane: screen is mostly blank rows,<br/>input box near the top
  Watcher->>Pane: capture-pane
  Pane-->>Watcher: whole screen
  Note over Watcher: drop trailing blank rows,<br/>then read the input box and dialogs
  Watcher->>Transcript: is a turn running? (bytes, not screen)
  Transcript-->>Watcher: no main-thread turn yet: CLEARED
  Watcher->>New: resume ask over the socket (nothing typed)
```

Neither the "turn running" check nor the resume depends on what the bottom of the screen shows.

### Subagent tool calls

```mermaid
---
title: "Edge case: subagent tool calls neither ask nor record"
---
sequenceDiagram
  autonumber
  participant Main as main thread
  participant Sub as subagent
  participant Hook as tool / Stop hooks
  participant Files as fact files
  Main->>Sub: starts a subagent (context over the margin)
  Sub->>Hook: PostToolUse (input has agent_id)
  Hook-->>Sub: exits: no ask, no record
  Sub->>Hook: Stop (input has agent_id)
  Hook-->>Sub: exits: no auto-continue, no record
  Sub-->>Main: result
  Main->>Hook: PostToolUse (no agent_id)
  Hook->>Files: due? write asks/sid
  Hook-->>Main: close-out ask
```

The close-out ask therefore reaches only the session that has to close out, never a research agent it started.

### You type `/clear` yourself after a full close-out

```mermaid
---
title: "Edge case: owner-typed /clear auto-resumes only after a full close-out"
---
sequenceDiagram
  autonumber
  actor Owner
  participant Pane as tmux pane
  participant Files as fact files
  participant Watcher
  participant New as fresh session
  Owner->>Pane: types /clear
  Pane->>Files: SessionStart(clear): new sid in panes/pane.json
  Watcher->>Files: sid changed, no cleared_from
  Watcher->>Files: check the old sid's close-out (clauses 1-3)
  alt the old close-out had passed the HARD GATE
    Note over Watcher: CLEARED
    Watcher->>New: socket ask: run the next-task skill
    Note over New: continues from CONTINUE.md
    opt no turn after 3 min
      Watcher->>New: asks once more, then STUCK
    end
  else no complete close-out for the old sid
    Note over Watcher: OK: nothing happens, the fresh session waits for you
  end
```

### You type `/next-task` yourself right after the `/clear`

```mermaid
---
title: "Edge case: you type first after /clear, no second /next-task"
---
sequenceDiagram
  autonumber
  actor Owner
  participant New as fresh session
  participant Files as fact files + transcript
  participant Watcher
  Watcher->>New: types /clear (sid changes)
  Owner->>New: types /next-task before the next pass
  New->>Files: UserPromptSubmit writes turn started_at, transcript gets the typed command
  Watcher->>Files: read facts (next pass)
  Note over Watcher: the fresh session already has a turn:<br/>not CLEARED, no resume ask
  Note over Watcher: the same check runs again right before a resume ask is sent
```

The resume ask only ever goes to a fresh session nobody has spoken to, so a second `/next-task` is never queued behind yours.

### Auto-continue: the loop guard and gate sentinels

```mermaid
---
title: "Edge case: auto-continue stops on a sentinel or the loop guard"
---
sequenceDiagram
  autonumber
  actor Owner
  participant Model
  participant Stop as Stop hook
  Owner->>Model: prompt (continue count reset to 0)
  Model->>Stop: turn ends under the margin
  Stop-->>Model: block: continue with the next step (count 1)
  Note over Model: works (tool calls)
  Model->>Stop: turn ends
  alt context reached threshold - margin
    Stop-->>Model: block: close out now (watcher takes over)
  else last message has a sentinel (AWAITING_OWNER, ...)<br/>or an unanswered AskUserQuestion
    Stop-->>Owner: allow the stop: waits for you
  else the previous auto-continue made no tool call
    Stop-->>Owner: allow the stop: nothing left to do
  else 20 auto-continues since your last prompt
    Stop-->>Owner: allow the stop: loop guard
  else otherwise
    Stop-->>Model: block: continue (count + 1)
  end
```

The branches are checked top to bottom, in the same order as the table in [auto-continue](#auto-continue-at-the-end-of-a-turn).

### Model and effort after the watcher's `/clear`

A running session keeps the model and effort it started with: a settings.json change does not reach it, not even after `/clear`; only `/model` and `/effort` typed into the session do. So the watcher sets them at the one moment it is already typing into a pane nobody is using: right after its own `/clear`, before the resume ask.

```mermaid
---
title: "Model/effort switch between the watcher's /clear and its resume ask"
---
sequenceDiagram
  autonumber
  participant Watcher
  participant New as fresh session
  participant Files as watch file + transcript
  Watcher->>New: types /clear (sid changes)
  Watcher->>Files: last model/effort of the OLD session (kept in watch/<pane>.json)
  alt differs from autoClear.model / autoClear.effort, input box empty, no dialog
    Watcher->>Files: switched_sid = new sid (written before typing)
    Watcher->>New: /model <id>, waits for its output (15 s), then /effort <level>
    Note over Watcher: one pane at a time (switch.lock): each command rewrites the shared --settings file
  else already the same, or not safe to type
    Note over Watcher: nothing typed
  end
  Watcher->>New: resume ask (next pass)
```

| setting | default | meaning |
|---|---|---|
| `autoPark.autoClear.model` | `defaultModel` | `/model` target; an alias (`opus`) matches any full id containing it, a full id (`claude-...`) must match exactly; null = never switch |
| `autoPark.autoClear.effort` | `ux.effortLevel` | `/effort` target; null = never switch |
| `autoPark.autoClear.switchAccounts` | enabled accounts with no `api.baseUrl` | accounts whose panes get the switch (read from the transcript path `.claude-<account>/projects/`); other panes resume on the model they had; null = every account |

Rules: only after a `/clear` the watcher typed itself (a `/clear` you typed means you are at that pane), at most once per sid, and a switch that fails, finds a dialog, or gets no output in 15 s is logged (`FAIL switch`) and skipped: the resume ask always follows. The echoes of `/clear`, `/model` and `/effort` never count as a turn. The wanted values are global (one watcher serves every account), but only panes of `switchAccounts` are switched: by default an account behind a custom API endpoint, where `opus` may map to another model, is left alone. `defaultModel` and an account's `model` also accept a full id, so a restarted session and a switched one agree.

## Guarantees and limits

Guaranteed by code:

- `/clear` is only ever typed after this session's own complete close-out (HARD GATE), into an input box that has been empty for 30 s, and never twice for the same sid.
- `/model` and `/effort` are only typed right after the watcher's own `/clear`, at most once per sid, and never delay the resume ask.
- A turn that started after the close-out (a task notification, your prompt) invalidates that close-out.
- The resume ask is never sent to a fresh session that already has a turn or that you have typed into.
- No background task of the conversation is cut off by a clear.
- Every non-OK state that does not move for 30 minutes becomes visible (red marker, log line, `claude-autopark status`).
- One hung pane cannot stall the pass: it is killed after `AUTOPARK_PANE_TIMEOUT` (120 s) and logged as a FAIL line, while the other panes are checked and acted on in the free slots.

Known limits:

- Only sessions in tmux are tracked (the pane is the key).
- Auto-continue runs in every session, including one you drive from the phone. The gate sentinels and the loop guard are the brakes.
- The other Stop hooks (delivery checks, inbox notice) skip while Claude Code reports a chain of blocked stops, so during a long auto-continue chain they run at the chain's final stop.
- Close-out content, compaction and the threshold values are out of scope here; tune them with `autoPark.thresholdTokens`, `autoPark.stopMarginTokens`, `autoPark.reaskStepTokens` and the per-worktree override `.session-state/autopark-threshold`.

## Source map

| file | role |
|---|---|
| [`autopark-hook.sh`](../modules/programs/claude-code/_hm/autopark-hook.sh) | the hooks: fact recording, auto-continue, in-turn close-out ask |
| [`autopark-decide.jq`](../modules/programs/claude-code/_hm/autopark-decide.jq) | the watcher's pure decision function (facts in, state and step out) |
| [`autopark-watcher.sh`](../modules/programs/claude-code/_hm/autopark-watcher.sh) | the watcher: gathers facts, runs the decision, takes the step; also `claude-autopark status`. `children_of` reads one claude process's children per pane; `fan_out` runs the panes under GNU parallel |
| [`autopark-watcher-test.sh`](../modules/programs/claude-code/_hm/autopark-watcher-test.sh) | watcher tests against fake tmux, socket, `/proc` and clock; section L: 24 panes with `AUTOPARK_JOBS=4` take the same steps as a serial pass, with no interleaved log lines, a pane-scoped child list that still holds a clear, and the heartbeat; section M: a hung pane is killed at the time limit and logged as FAIL, the other pane still acts, every pane has a joblog row; section S: the model/effort switch after the watcher's own `/clear` |
| [`commands/closesess.md`](../modules/programs/claude-code/_hm/commands/closesess.md) | the close-out procedure (start mark, stamp, end mark) |
| [`task-automation.nix`](../modules/programs/claude-code/_hm/task-automation.nix) | the next-task skill (`AWAITING_OWNER` at each Present/STOP) |
| [`hooks.nix`](../modules/programs/claude-code/_hm/hooks.nix) | hook wiring, the watcher service and the `autoPark.*` options |

Related: [session continuity](claude-code-session-continuity.md) (what the close-out writes and how the next session reads it), [session guardrails](claude-code-session-guardrails.md), [hooks reference](https://code.claude.com/docs/en/hooks).
