# Claude Code session continuity

How a Claude Code session on this machine hands its work to the next session in the same worktree, on every way a session can end. This is the reference for the design. Every mechanism named here is code in [`modules/programs/claude-code/_hm/`](../modules/programs/claude-code/_hm/); the [source map](#source-map) at the end links each file.

## The idea in one picture

There is **one file per worktree** that says what to continue: `.session-state/CONTINUE.md`. Code writes part of it the moment things happen, the model writes the rest at close-out, and one hook puts it in front of every new session.

```mermaid
flowchart LR
  subgraph W["Writers"]
    CO["/closesess<br/>(model, at close-out)"]
    DH["Decision hook<br/>(AskUserQuestion answers)"]
    OH["Owner-prompt hook<br/>(your typed prompts)"]
  end
  C[(".session-state/<br/>CONTINUE.md")]
  subgraph R["Readers"]
    SS["SessionStart hook<br/>(injects it on every start)"]
    NT["/next-task<br/>(does what Next says)"]
    AP["Auto-park<br/>(checks it was written)"]
  end
  CO -- "Now, Next, Where,<br/>Open threads, Proven" --> C
  DH -- "Decisions + why" --> C
  OH -- "Owner said (latest)" --> C
  C --> SS
  C --> NT
  C --> AP
```

The rules that make this work:

- **One carrier.** Only `CONTINUE.md` says what to do next. Plans are optional and are named from it (`- Plan:`), they do not carry the next step.
- **Mechanism over memory.** Your answers and typed instructions are captured by hooks as they happen, not by the model remembering to write them down. The model writes only what needs judgment: Now, Next, Open threads.
- **Same reading on every path.** A `/clear`, a closed pane, a crash, an auto-park and a compaction all start the next session the same way: the [SessionStart hook](https://code.claude.com/docs/en/hooks#sessionstart) injects the file, with a header that says how old and how trustworthy it is.
- **Redirect = one operation.** To point a worktree at different work, rewrite `CONTINUE.md` (`claude-closeout continue write`).

Words used below: **close-out** = `/closesess`, the end-of-session command that verifies claims, updates the plan, curates memory and writes `CONTINUE.md`. **Park** = the automatic close-out-then-`/clear` when the context gets large. **Hook** = a script Claude Code runs on an event ([hooks reference](https://code.claude.com/docs/en/hooks)). **sid** = the Claude Code session id; it changes at every `/clear`.

## Anatomy of CONTINUE.md

```markdown
<!-- continue v1 written=2026-12-17T13:36:09Z epoch=1797514569 sid=b28397d4-... head=46155be... branch=main transcript=/.../b28397d4-....jsonl -->
# CONTINUE - nixcfg

Written 2026-12-17 05:36 PST by session b28397d4 on main at 46155be. Previous conversation: /.../b28397d4-....jsonl

## Now
Reviewing plan 074 S8b.
## Next
Review the S8b commit against the gap review, then watch T6 deploy.
## Where
- Worktree: /home/tim/src/nixcfg (branch main)
- Plan: /home/tim/src/nixcfg-plan-074/user-plans/074-session-continuity-simplified.md (task T5)
## Decisions + why
- 2026-12-17 05:23 PST [b28397d4] 074 review: "Which gaps ...?" -> "All three (Recommended)". Why: ... <!-- d:toolu_01... -->
## Owner said (latest)
- 2026-12-17 05:40 PST [b28397d4] can you now do another round of analysis ... <!-- o:1797514800 -->
## Open threads
- Waiting on plan-074 for T6 deploy.
## Proven vs claimed
- S8b fixture cases pass (continue-cli, decision-capture).
```

| part | written by | when | limits |
|---|---|---|---|
| line 1 **stamp** (HTML comment, not rendered) | `continue write` only | each close-out | the hooks never touch it |
| `## Now`, `## Next`, `## Where`, `## Open threads`, `## Proven vs claimed` | the model, through `continue write` | close-out (or any time the model checkpoints) | Next must be non-empty; Where needs `- Worktree:`; an optional `- Plan:` must be an existing absolute path; 1.5 KB soft budget each |
| `## Decisions + why` | the [decision hook](#decision-capture), newest first; the model adds the why | the moment you answer an `AskUserQuestion` | 3 KB; older entries move to `.session-state/decisions-archive.md` (never injected) |
| `## Owner said (latest)` | the [owner-prompt hook](#owner-prompt-capture), hook-owned | every prompt you type | last 5 prompts, 300 chars each; the model never edits it |

Whole file: **6 KB hard cap** on what the model writes (`continue write` refuses and names the largest section); the hook-owned Owner said section is not counted. Every write replaces the file atomically (temp file + `mv`) under a short `flock` on `.session-state/CONTINUE.md.lock`. The file lives in `.session-state/`, which is gitignored machine-wide, so it never reaches git.

### What the stamp means

The stamp decides whether the file is a real close-out, never the file's modification time (hooks rewrite the file all the time):

| stamp | meaning |
|---|---|
| `... epoch=N sid=S` (no `by=`) | a close-out by session S at time N |
| `... sid= by=hook` / `by=manual` | no close-out yet; the file holds only captured decisions or prompts |
| `... epoch=N sid= by=import` | seeded once from the old `HANDOFF.md` / `resume-next` during the crossover |

## Who writes it

```mermaid
sequenceDiagram
  autonumber
  actor You
  participant CC as Claude Code
  participant H as decision-hook.sh
  participant F as CONTINUE.md
  You->>CC: type a prompt
  CC->>H: UserPromptSubmit (prompt)
  H->>F: prepend to "Owner said (latest)", keep 5
  CC->>You: AskUserQuestion
  You->>CC: pick an answer
  CC->>H: PostToolUse(AskUserQuestion) (questions + answers)
  H->>F: prepend to "Decisions + why" (dedupe by tool_use_id)
  CC->>H: Stop (end of turn)
  H->>F: sweep the transcript for answers the PostToolUse hook missed
  Note over CC,F: later: /closesess writes CONTINUE.draft.md, then<br/>claude-closeout continue write stamps and replaces the file,<br/>keeping captured decisions and Owner said
```

### Close-out

[`/closesess`](../modules/programs/claude-code/_hm/commands/closesess.md) step 5 has the model write `.session-state/CONTINUE.draft.md` with the model-owned headings, then run `claude-closeout continue write`. That command validates the headings, enforces the cap, keeps the captured decisions (a draft without `## Decisions + why` keeps the file's; a draft with it is authoritative, but this session's own captured entries are re-added if missing: only those captured at or after the close-out start mark that `claude-closeout snapshot` wrote, so a close-out can prune its own older entries; without a mark, all of them), always keeps the file's `## Owner said (latest)`, stamps sid, time, git HEAD, branch and transcript path, and deletes the draft. It refuses without a session id, and a PreToolUse Bash hook (`claude-decision-hook guard`) refuses it inside a subagent, recognized by the `agent_id` field that Claude Code puts in the hook input only there. No environment variable can tell a subagent apart: `CLAUDE_CODE_CHILD_SESSION=1` is set in the main session's Bash environment too.

The close-out also promotes the real decisions from Owner said into Decisions + why, with the reason.

### Decision capture

A [PostToolUse](https://code.claude.com/docs/en/hooks#posttooluse) hook on [`AskUserQuestion`](https://code.claude.com/docs/en/tools-reference#askuserquestion-tool-behavior) receives the questions and your answers (including "Other" free text and notes) and prepends one entry per question: time, short sid, header, question, answer, notes, and a `<!-- d:ID -->` marker (`ID` = the `tool_use_id`, `-N` for question N >= 2). A [Stop](https://code.claude.com/docs/en/hooks#stop) hook sweeps the end of the transcript for answers the PostToolUse hook missed. `.session-state/decisions-seen` records every id ever added, so an entry the close-out pruned or the budget archived is never re-added.

### Owner-prompt capture

A [UserPromptSubmit](https://code.claude.com/docs/en/hooks#userpromptsubmit) hook keeps your last 5 typed prompts in `## Owner said (latest)`, each on one line, cut at 300 chars, timestamped, ending in `<!-- o:EPOCH -->`. It skips slash commands (so the `/clear` and `/next-task` that auto-park types are not recorded), pastes over 1500 chars, unattended runs (`CLAUDE_BURNDOWN=1`), and events the harness injects through the same hook (`<task-notification>`, `<cross-session-message>`, `<agent-message>`, `<local-command-...>`, `<command-name>`, `<system-reminder>`), which are not you speaking. This is what keeps plain-prompt steering ("stop that, first do X") alive across a `/clear` or a closed pane that had no close-out.

## Who reads it

### The SessionStart injector

[`resume-hook.sh`](../modules/programs/claude-code/_hm/resume-hook.sh) runs on [SessionStart](https://code.claude.com/docs/en/hooks#sessionstart) with source `startup`, `resume`, `clear` and `compact`, and returns its text as [`additionalContext`](https://code.claude.com/docs/en/hooks#add-context-for-claude). In order:

1. **Inbox:** unread [cross-session inbox](../modules/programs/claude-code/_hm/skills/cross-session-inbox/SKILL.md) messages.
2. **Two-sessions warning:** one line when another Claude process runs in this worktree ([below](#two-sessions-in-one-worktree)).
3. **CONTINUE.md** with a computed header, then the file body (cut at 8000 chars with a pointer to the file).

The header turns the stamp into trust signals, so a stale or foreign file is visible instead of silently believed:

```
CONTINUE.md for this worktree (.session-state/CONTINUE.md), written 2 h 14 min ago
by session b28397d4 on main at 46155be. Since then: 3 commits (abc1234 msg; ...),
2 files dirty. [BRANCH CHANGED: written on main, now on feat-x.]
[STALE: written 4 days ago; confirm with the owner before acting.]
[The Now/Next below predate 2 owner message(s) in "## Owner said (latest)";
where they disagree, the owner's latest word wins.]
[compact|resume: your conversation may be newer than this file.]
Previous conversation: <transcript> (search it with `claude-closeout digest --transcript PATH`).
Decisions are in the file. To continue, run /next-task or do what Next says.
```

Stale means older than 3 days. A file with only a `by=hook` stamp is announced as "holds only what the hooks captured (decisions and owner prompts)"; a `by=import` file says to check its Next against the plan and git. No file prints "No CONTINUE.md in this worktree yet".

### /next-task

[`/next-task`](../modules/programs/claude-code/_hm/task-automation.nix) reads `CONTINUE.md` first (`claude-closeout continue show` when it was not injected). `## Next` wins, whether or not it is plan work; Open threads and Decisions are binding; STALE or BRANCH CHANGED means ask first. When Next is plan work, the plan is whatever `claude-closeout continue plan` prints (the `- Plan:` line), and the plan's own frontier rules take over. With no plan and a Next that needs one, it asks.

### Everything else that needs "the plan"

`claude-closeout plan-head | archive | shape`, `continuity-check`, `/reorient`, `/overview` and `/burndownify` all resolve the plan through the same function, `continue_plan_path` in [`continue-lib.sh`](../modules/programs/claude-code/_hm/continue-lib.sh). There is no other plan pointer.

## Hook wiring

All hooks are declared in [`hooks.nix`](../modules/programs/claude-code/_hm/hooks.nix) and run from stable paths under `~/.local/share/claude-code/hooks/` (symlinks into the Nix store), so a `home-manager switch` updates the code of sessions that are already running. Every entry has `continueOnError = true`: a broken hook never blocks a session.

| Claude Code event | matcher | runs | option |
|---|---|---|---|
| [SessionStart](https://code.claude.com/docs/en/hooks#sessionstart) | `startup\|resume\|clear\|compact` | `claude-resume-hook` (the injector) | `hooks.resume.enable` |
| [UserPromptSubmit](https://code.claude.com/docs/en/hooks#userpromptsubmit) | all | `claude-decision-hook prompt` | `hooks.decisionCapture.enable` |
| [PostToolUse](https://code.claude.com/docs/en/hooks#posttooluse) | `AskUserQuestion` | `claude-decision-hook post` | `hooks.decisionCapture.enable` |
| [Stop](https://code.claude.com/docs/en/hooks#stop) | all | `claude-decision-hook stop` (sweep) | `hooks.decisionCapture.enable` |
| Stop / PostToolUse / PreToolUse(`AskUserQuestion`) / SessionStart(`startup\|clear`) / UserPromptSubmit | all | `claude-autopark-hook stop\|tool\|tool-now\|start\|prompt` | `autoPark.enable` |
| PreCompact | all | prints the KEEP/DROP rubric for [`/compact`](https://code.claude.com/docs/en/commands) | `hooks.sessionCapture.preCompactRubric` |

How hooks are written and configured in general: [hooks guide](https://code.claude.com/docs/en/hooks-guide), [settings](https://code.claude.com/docs/en/settings#settings-precedence).

## Every way a session ends

| # | close path | can the old session write first? | what the next session gets |
|---|---|---|---|
| C0 | `/closesess`, then `/clear` | yes, a full close-out | fresh close-out, age ~0 |
| C1 | `/clear` typed with no close-out | no | the last close-out + decisions and prompts captured since; header: "the Now/Next below predate N owner message(s)" |
| C2 | pane closed / process killed | no | same as C1 (the final Stop sweep may not run) |
| C3 | crash or host restart, tmux restores with [`claude --continue`](https://code.claude.com/docs/en/cli-reference#cli-flags) | no | the whole old conversation, plus the file with a `[resume: ...]` note |
| C4 | auto-park (context over the threshold) | yes, it is asked to | like C0, then `/next-task` is typed for it |
| C5 | compaction ([`/compact`](https://code.claude.com/docs/en/commands) or automatic) | same session continues | the file re-injected with a `[compact: ...]` note |

On every path the reading side is the same injector. What differs is only how fresh the model-written part is, and the header says so. The hook-captured parts (decisions, your prompts) are current on every path.

## Startup after a host restart

A host restart (C3) is the one path where many sessions start at the same moment, so it is the one path where the injector's time limit matters.

### One pane coming back

[tmux-resurrect](https://github.com/tmux-plugins/tmux-resurrect) restores each pane and replays its command through `claude-tmux-restore` ([`tmux.nix`](../modules/programs/tmux/tmux.nix)). That script relaunches Claude through the account wrapper (`claudemax`, ...), so the session gets its config dir and history back, in one of two modes. A pane whose last command was `/next-task` comes back as a **fresh** session, and a detached *typer* types `/next-task` into it once the input box is idle (it is not passed as a startup prompt, because sessions booting together used to handle it before their commands were loaded). Any other pane comes back with `claude --continue`, which reopens its last conversation.

```mermaid
sequenceDiagram
  autonumber
  participant TR as tmux-resurrect
  participant R as claude-tmux-restore
  participant T as typer (detached)
  participant CC as Claude Code
  participant MH as memory hook
  participant RH as resume hook (injector)
  participant M as model
  TR->>R: replay pane command
  alt pane last ran /next-task
    R-)T: fork the typer
    R->>CC: exec claudemax (fresh session)
  else any other pane
    R->>CC: exec claudemax --continue
  end
  Note over CC,RH: SessionStart (source startup or resume):<br/>every matching hook starts in parallel,<br/>each with its own timeout
  par
    CC->>MH: SessionStart JSON
    MH-->>CC: startupContext line
  and
    CC->>RH: SessionStart JSON
    RH-->>CC: inbox + warning + CONTINUE.md
  end
  CC->>M: additionalContext from the hooks that finished in time
  T->>T: poll the pane until the input box is idle twice
  T->>CC: send-keys /next-task + Enter
  CC->>M: /next-task
  M->>M: reads CONTINUE.md again (claude-closeout continue show)
```

Steps 6-9 are the **push** channel: the hook puts CONTINUE.md in front of the model before you type anything. Steps 12-13 are the **pull** channel: `/next-task` reads the file itself. The design has both because SessionStart output can fail to arrive (Claude Code issue #10373), and the next subsection shows a second way it can fail.

### Many panes at once: the time limit

Every SessionStart hook has a `timeout` in [`hooks.nix`](../modules/programs/claude-code/_hm/hooks.nix). The injector's limit is in the `SessionStart` entry whose command is `resumeHookPath`. When a hook passes its limit, Claude Code cancels it, logs `hook_cancelled ... timedOut` in the transcript, and **drops its output**. Because of `continueOnError = true` the session starts anyway, without that hook's context. On an idle machine the injector takes about one second. After a restart, every saved pane (30+) runs its hooks inside the same half minute, all competing for CPU and disk, and a single run can take several times longer than usual.

```mermaid
sequenceDiagram
  autonumber
  participant P as 30+ restored panes
  participant CC as Claude Code (one of them)
  participant RH as resume hook (injector)
  participant M as model
  P->>P: all start within ~30 s, all run their SessionStart hooks
  CC->>RH: SessionStart JSON (timer starts)
  Note over RH: slow: CPU and disk shared with every<br/>other pane's hooks and startup
  CC--xRH: timer expires: hook cancelled, output dropped
  CC->>M: start without inbox notice, warning or CONTINUE.md
  Note over M: --continue pane: has its old conversation<br/>/next-task pane: the typer's /next-task reads the file (pull)
```

What a cancelled injector costs, part by part:

| part | lost for this start? | what still covers it |
|---|---|---|
| inbox notice | yes | the UserPromptSubmit and Stop inbox hooks announce unread mail at the next prompt or turn end (the files were never marked surfaced) |
| two-sessions warning | yes | the `continue write` guard still refuses to overwrite another session's close-out |
| CONTINUE.md | yes | a `--continue` pane has its whole old conversation; a `/next-task` pane gets the file through the pull channel. A fresh session that nobody gives `/next-task` has neither until someone does. |

How to check one session: search its transcript (`~/.claude-<acct>/projects/<key>/<sid>.jsonl`) for `hookName":"SessionStart` near its start. If the injector finished, a `hook_success` for `claude-resume-hook` and a `hook_additional_context` that begins with `CONTINUE.md for this worktree` are both there. If it was cancelled, a `hook_cancelled` with `"timedOut":true` is there instead.

## Auto-park

When a session's context passes `autoPark.thresholdTokens` (default 150000), the autopark hook ([`autopark-hook.sh`](../modules/programs/claude-code/_hm/autopark-hook.sh)) asks it to close out, and once it has, clears it and resumes it without you.

How auto-park works end to end (auto-continue, the watcher's states, the HARD GATE and every edge case, with diagrams): [Claude Code auto-park](claude-code-autopark.md).

```mermaid
stateDiagram-v2
  [*] --> Working
  Working --> Asked: context >= threshold<br/>(end of turn, or mid-turn)
  Asked --> Asked: +20k tokens and still no close-out<br/>(asked again)
  Asked --> ParkedNoEvidence: reply ends "PARKED"<br/>but CONTINUE.md not written
  ParkedNoEvidence --> Asked: blocked once
  Asked --> Parked: reply ends "PARKED" and CONTINUE.md<br/>was written by this sid after the ask
  Parked --> Waiting: background task or agent running,<br/>input box not empty, or a dialog open
  Waiting --> Parked: next PARKED turn
  Parked --> Cleared: job types /clear
  Cleared --> Resumed: job types /next-task<br/>(when idle twice in a row)
  Resumed --> [*]
```

- **The evidence rule** ("closed out properly"): the stamp has no `by=`, its sid is this session's, and its epoch is at or after the first park ask. One rule, from the stamp only.
- **The clear never kills work:** the detached job types `/clear` only when the transcript has not moved, the input box is empty, no dialog is open and no background Bash task or agent is running (a child of the claude process writing to a `tasks/*.output` file whose id appears in this conversation's transcript or its subagent transcripts; a background command left running from before an earlier `/clear` is logged and ignored, so a forgotten poll loop cannot block parking forever). Otherwise it does nothing, and the next PARKED turn starts a new job.
- **A park the model ignored** is asked again every `reaskStepTokens` (20000) tokens. Not while a close-out runs: `claude-closeout snapshot` (step 1 of `/closesess`) writes `.session-state/closeout-started/<sid>`, and a mark made at or after the last ask holds the re-ask for 30 minutes (`AUTOPARK_CLOSEOUT_GRACE`), so a close-out abandoned half-way is asked again later.
- Tuning: `autoPark.thresholdTokens`, `stopMarginTokens`, `reaskStepTokens`, `autoClear.{enable,delaySeconds,resume,skipInView}`; a per-worktree override in `.session-state/autopark-threshold`.

## Two sessions in one worktree

The design assumes one Claude session per worktree, but does not enforce it (no lock). Two guards cover the case:

- **Warning at start:** the injector prints one line when another Claude process (`comm` = `.claude-wrapped`) has its working directory in the same git worktree. Nested worktrees do not count.
- **Write guard:** `claude-closeout continue write` refuses to overwrite another session's close-out while another Claude process runs in the worktree, and says so. `--force` overrides, only when you say this session owns the worktree.

The evidence rule above is per session id, so another session's close-out never counts as this session's.

## Operating it

| you want to | run |
|---|---|
| see what a worktree will continue with | `claude-closeout continue show` |
| redirect a worktree to other work | ask the session to rewrite Next (it runs `continue write`), or edit `.session-state/CONTINUE.md` by hand |
| record a decision by hand | `claude-closeout continue decision --question Q --answer A [--notes N]` |
| check which plan a worktree points at | `claude-closeout continue plan` |
| check a close-out from a script | `claude-closeout continue check --sid SID [--since EPOCH]` |
| read the conversation behind a file | `claude-closeout digest --transcript PATH` (the path is in the header) |

`continue write` needs a session id, so it runs from inside a Claude Code session. It reads `CLAUDE_CODE_SESSION_ID`, which Claude Code sets in its Bash tool environment but does not document. Because that variable might go away, the SessionStart hook also records the `session_id` from its input in `$XDG_RUNTIME_DIR/claude-sid/<claude-pid>`. It rewrites that file on every start, resume, clear and compact, and prunes the files of processes that have exited. When the variable is unset, `claude-closeout` finds its ancestor claude process and uses the recorded id. From a plain shell there is no claude ancestor, so edit the file by hand.

## Guarantees and limits

What is guaranteed by code:

- Your `AskUserQuestion` answers and typed prompts are on disk within one hook run, on every close path except a kill that lands between the answer and the hook.
- Every start, clear, resume and compaction injects the same file with the same header; there is no other resume source.
- Auto-park never clears without a close-out by this session, and never while background work runs.

What is still judgment (the model writes it, and it can be stale or wrong): Now, Next, Open threads and Proven vs claimed. The header makes staleness visible (age, commits since, owner messages since, branch change) instead of hiding it.

Known limits by design:

- **A crash loses the model-written part since the last close-out.** `--continue` brings the conversation back; the file's hook-owned parts are current.
- **No enforcement of one session per worktree.** The warning only reaches the session that starts second; the write guard protects the file, not the work.
- **The injector has a time limit.** When many sessions start at once (a host restart), a slow run can be cancelled and that session starts without the injected context; the pull channel and `--continue` cover it ([details](#many-panes-at-once-the-time-limit)).
- **The Previous conversation link** names the transcript of the session that wrote the last close-out, not of a session cleared without one.

## Tests

Fixture checks in [`modules/flake-parts/tests.nix`](../modules/flake-parts/tests.nix), run by `nix flake check` (one at a time: `nix build '.#checks.x86_64-linux.NAME'`):

| check | covers |
|---|---|
| `continue-cli` | the `claude-closeout continue` subcommands: validation, cap, decision merge, Owner said preservation, write guard, import, legacy |
| `continue-inject` | the SessionStart output per source, the header signals, the two-sessions warning |
| `decision-capture` | PostToolUse, Stop sweep and UserPromptSubmit capture, dedupe, skips |
| `autopark-hook` | ask, re-ask, evidence rule, background-task hold, typed `/clear` + `/next-task` |

## Crossover from the old carriers (temporary)

Before this design, five places carried the next step (`HANDOFF.md`, `resume-next`, the `active-plan` pointer, `closesess-ran`, `last-session.json`). Until every running session has restarted on the new code, small shims keep the old ones readable, and each use is logged to `$XDG_RUNTIME_DIR/claude-continuity-compat.log`:

| shim | does | in |
|---|---|---|
| S-A | shows `HANDOFF.md ## Next` when it is newer than the close-out | `resume-hook.sh` |
| S-RN | `/next-task` still does a live `resume-next` first | `task-automation.nix` |
| S-AP | falls back to `.session-state/active-plan` when there is no `- Plan:` line (a `- Plan:` naming a missing file is a WARN and no plan, never a fallback) | `continue-lib.sh` |
| S-EV, S-MK | auto-park accepts old close-out evidence; `mark` still writes `closesess-ran` | `autopark-hook.sh`, `closeout.sh` |

One-shot helpers: `claude-closeout continue import-handoff` seeds `CONTINUE.md` from `resume-next` (first) and `HANDOFF.md ## Next`; `claude-closeout continue legacy` moves dead files to `.session-state/legacy/`. The shims are deleted once the compat log shows no use after the restart of all panes; this section goes with them.

## Source map

| file | role |
|---|---|
| [`continue-lib.sh`](../modules/programs/claude-code/_hm/continue-lib.sh) | the library: stamp, sections, write, decisions, owner prompts, render, plan path, other-session detector |
| [`closeout.sh`](../modules/programs/claude-code/_hm/closeout.sh) | `claude-closeout`, including the `continue` subcommands |
| [`resume-hook.sh`](../modules/programs/claude-code/_hm/resume-hook.sh) | the SessionStart injector |
| [`decision-hook.sh`](../modules/programs/claude-code/_hm/decision-hook.sh) | decision and owner-prompt capture |
| [`autopark-hook.sh`](../modules/programs/claude-code/_hm/autopark-hook.sh) | auto-park ask, evidence rule, clear-and-resume job |
| [`commands/closesess.md`](../modules/programs/claude-code/_hm/commands/closesess.md) | the close-out procedure (step 5 writes the file) |
| [`task-automation.nix`](../modules/programs/claude-code/_hm/task-automation.nix) | `/next-task` |
| [`hooks.nix`](../modules/programs/claude-code/_hm/hooks.nix) | hook wiring and options |

Related: [session guardrails](claude-code-session-guardrails.md), [Claude Code memory](https://code.claude.com/docs/en/memory) (durable lessons, separate from continuity), [subagents](https://code.claude.com/docs/en/sub-agents) and [background Bash](https://code.claude.com/docs/en/interactive-mode#background-bash-commands) (why auto-park waits for them).
