---
description: Read-only worktree overview - the objective as a stack tree, what is done, what remains in order, and the sibling sessions/worktrees we work with
---
# Overview: this worktree's objective, what is done, what remains, and who we work with

Produce a clear, scannable OVERVIEW for an owner who runs many concurrent sessions: what this worktree is for, what is done, what remains (in order, with blockers), and which sibling sessions/worktrees we collaborate with and how. READ-ONLY: never edit, commit, push, or message anyone while producing it. It is a snapshot to read, not a work step.

`/reorient` is the sibling command for "are we still on track?" (it audits the session against the branch's git lineage). `/overview` is the status-and-collaborators overview. If the user asks for both, run /reorient's audit after this report.

## Plan selection (same precedence as /next-task)

1. Run `claude-closeout continue plan`: it prints the plan named by the `- Plan:` line of `$CLAUDE_PROJECT_DIR/.session-state/CONTINUE.md` (absolute, existing; during the crossover it also accepts a legacy `.session-state/active-plan` pointer). Use it if it prints one.
2. Otherwise auto-detect: the plan in `user-plans/` with an IN_PROGRESS task, most recent session date first; else the most recent PENDING; else ask.
3. No plan at all: build the report from git + CONTINUE.md + session-state only, and say so.

## Gather (read-only; rg/fd/git; never mutate)

- **The plan**: the "ACTIVE FOCUS / RESUME SCOPE" banner, any "RESUME HERE" / "CURRENT FRONTIER" / "UPDATE" blocks, the NOTIFY MAP, and the Progress Tracking table (status of every row). The banner scopes the active track; parked tracks are listed as parked, not as work.
- **`claude-closeout continue show`** (prints `$CLAUDE_PROJECT_DIR/.session-state/CONTINUE.md`, the last session's distilled state: Now, Next, Where, Decisions + why, Open threads, Proven vs claimed). If it disagrees with the plan on task status, the plan wins. Do not write it.
- **Git**: current branch, `git status -sb` (ahead/behind origin, unpushed local commits), `git log --oneline -10`, and the default branch it will merge into.
- **CI** (only if a CLI for the forge is available and authenticated; skip silently otherwise): status of the latest pipeline on this branch and any pipeline the plan says is running. Never trigger anything.
- **Siblings and collaborators**:
  - `ListAgents` (live sessions: name, busy/idle).
  - `git worktree list` for this repo (and for any other repo the plan names).
  - The plan's NOTIFY MAP and any "cross-session" / "handed to this worktree" sections.
  - `.session-state/inbox/from-*/` (unread and `archive/`): who has messaged us, and about what (headers only: `From`, `Re`, `Action`).
  - Messages we sent: `fd` for `.session-state/inbox/from-<this-worktree-basename>/` under the sibling worktrees the plan names.
  - Producer/consumer repos the plan says we change or depend on.
- Verify anything you state as current (a pipeline status, a pushed commit) with a command in this run; mark anything you could not verify as "per plan, not re-checked".

## Output - use exactly this structure, in this order

1. **Header line**: `# This worktree: <basename>` then one line: repo, branch, what it merges into.
2. **"The objective, as one picture"**: an annotated ASCII stack tree (`├─ LAYER  ──► role`), the layer being worked on marked `<== CURRENT WORK` (or similar). The objective is the durable reason the branch exists, not the newest task.
3. **"What's done"**: a two-column table (Area | State). One line per area, outcome-first, with the proof (pipeline/test/commit) in a few words.
4. **"What remains, in order"**: a numbered list, dependency order. Each item says what it is, what blocks it (another item, a CI run, an owner decision, another session), and nest sub-steps only when they are real.
5. **"Sibling sessions and worktrees"**: a table (Worktree / session | What it's doing | Our relationship). Include our own helper worktrees (sub-branches, forks), live sibling sessions from ListAgents that the plan or inbox connects to us, and external repos we change. Relationship = what flows between us (we notify it about X; it tells us Y; we owe it Z).
6. **"Housekeeping"**: short bullets only for real loose ends (several IN_PROGRESS rows, unpushed commits, memory over budget, pre-existing failures found, stale notes). Omit the section if there are none.

## Writing rules

- Plain language. Name things by what they DO, never by opaque labels: no plan numbers, no task IDs (U-A2, T7, "Phase B"), no "option A/B". Name sessions and worktrees by worktree basename (plus the live session name when it differs).
- Gloss every acronym on first use.
- Fit tables to `$CLAUDE_TERMINAL_WIDTH` (abbreviate, then split, then switch to key: value lists).
- Render any real filesystem path as a clickable `file://wsl.localhost/<distro>/<abs-path-without-leading-slash>` link (distro lowercase from `${WSL_DISTRO_NAME:-$WSL_DISTRO}`).
- No em dashes; use a normal hyphen.
- Keep it to one screenful or two. Depth stays in the plan and CONTINUE.md; this report points at them.
- Do not end with a question or offer unless something genuinely needs the owner's decision; if it does, say what and why in one line.
