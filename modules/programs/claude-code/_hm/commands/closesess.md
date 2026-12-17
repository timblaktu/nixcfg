---
description: Session close-out - verify done-claims, integrate decisions into the plan, learn from the session by REVISING memory (not appending), write the handoff, and say exactly how to resume. Args - (none)=cheap, deep, --from-last
---

You are closing out a session. Mode from the argument: `$ARGUMENTS`
- empty = **CHEAP** (default; aim for 1-2 minutes of work, skip a step only where it says so)
- `deep` = **DEEP** (milestone reached, plan finished, or the user asked): CHEAP plus the deep pass in step 4
- `--from-last` = reflect on the PREVIOUS session, which ended without a close-out (see the last section)

Ground rules: VERIFY, never assert. Investigate now (run the command, re-read the file, re-fetch the live state) instead of answering from memory. Be skeptical of your own earlier claims. Every fact this command needs from disk comes from `claude-closeout` (on PATH; `claude-closeout help` lists subcommands), so start from its output, not recollection. Read the plan through `claude-closeout plan-head` (bounded extract + line-ranged OUTLINE) and Read only the line ranges you edit (offset/limit); never Read a whole plan file.

## 1. Baseline

Run `claude-closeout snapshot` (memory store before you touch it) and `claude-closeout check` (resume pointer, plan branch, plan cursor, shadow copies). Keep both outputs; WARN lines are things to fix in step 5. If there is no `.session-state/active-plan`, this session has no tracked plan: say so and skip the plan-specific parts of steps 3 and 5.

## 2. Re-verify what was claimed

- **Done-claims.** For every task or goal treated as complete this session, name the proof: a command that exited zero, a file actually inspected, a test that PASSED. Anything resting on "should work" is downgraded to unfinished, in the plan too.
- **External claims.** Every claim about something outside the repo (CI pipeline, MR/PR, review thread, published version, deployed resource): re-check it against the live source now and correct the record if it moved.
- **Loose ends.** For every MR/PR, thread, pipeline or job touched: its current state and what or whom it waits on. Call out anything a reader would assume is finished but is not.

## 3. Integrate into the REMAINING work

Decisions, findings and changed assumptions from this session must land where the next session will act on them: the task blocks of the remaining (not yet complete) plan tasks, not only the finished task's notes. For each remaining task ask: does anything learned today change its scope, inputs, order, dependencies or Definition of Done? Edit those task blocks. Then make the plan's next task unambiguous: exactly one first actionable task, no stray in-progress row, a task's status matches reality.

- **Status sweep (every task block, COMPLETED ones too).** Find each deploy/status claim ("not live", "not pushed", "NOT switched", "pending rollout", cited commit hashes) and reconcile it with the live state you re-checked in step 2: rebased or superseded hashes, a branch since pushed, a switch since done. Keep deploy state in ONE place (a "Rollout state" section when the plan has one) and point task blocks at it instead of repeating it. `claude-closeout check` lists the line numbers of "not pushed / live / switched" claims as a starting point; hashes and other wording are on you.
- **Every decided follow-up is a task row.** Anything decided this session that someone still has to do (a PR, a lock bump, a cleanup, a re-run) gets a progress-table row with its dependencies and a Definition of Done, never only HANDOFF prose.
- **Shape (lean plan).** Run `claude-closeout archive` (moves finished task blocks and old banner journal entries to the sibling `<plan>-archive.md`, leaves stubs; never rewrites text), then `claude-closeout shape` and fix what it lists: rewrite each over-long open table row to ID, short title, type, deps, status (its notes move into the task block); rewrite the banner to the CURRENT state only (revise in place, never prepend a new session entry); cut an over-budget open task block to current state + DoD + remaining (its session history moves to the archive file, appended). Budgets: row 400 chars, banner 4 KB, open block 6 KB.
- **Verify tasks carry a protocol.** If the next task is a verify/prove task, its block must have numbered steps and a place to record results (e.g. a results table) that a fresh session can follow without this transcript.

## 4. Learn: revise knowledge, do not log events

Gather evidence first, from the transcript, not from memory of it:
- `claude-closeout digest --corrections` = the user's messages that look like corrections (a heuristic with false positives AND misses: judge each, quote the real ones).
- ALWAYS also read the user's last ~20 messages (`claude-closeout digest --max 80`, the U lines). The heuristic misses clarification-style corrections, e.g. "why does X satisfy what I asked?" or "I don't understand Y": a question that exposes a gap in an explanation or a recommendation is a correction.

Answer, briefly:
1. What did the user correct, and what was I assuming that made the correction necessary?
2. Which memory entry, rule or instruction was wrong, missing, stale, or ignored?
3. What took longest, and what fact would have made it fast?
4. Does a lesson generalize beyond this case? Which existing entry does it subsume?

CHEAP mode: if no candidate is a real correction and no rule turned out wrong, say "no lessons this session" with one line of why, and go to step 5.

Tier 2 first: a NEW lesson goes where it loads only when relevant (a topic file reached from an existing index line, a path-scoped `.claude/rules/<topic>.md` with `paths:`, a skill). Add an index line only for something that must fire at startup with no other trigger; the index is loaded in every session.

For each lesson: search the store for entries it overlaps (`rg -n -i '<keywords>' "$(claude-closeout memdir)"`, also CLAUDE.md files and skills if the lesson is about a rule there), then apply exactly ONE op, in this order of preference:

| op | when | what you do |
|---|---|---|
| CORRECT | an existing entry is wrong | fix it in place |
| SHARPEN | an entry is right but vague or missed its trigger | tighten it (exact trigger, exact command) |
| GENERALIZE | 2+ specific entries are one rule | write the one rule, delete the others |
| DEMOTE | an entry is right but does not need to load at startup | move its content to an on-demand home (de-indexed topic file linked from a related entry, path-scoped rule, skill); drop or shorten its index line; never word-trim to fit |
| DELETE | an entry is proven wrong or obsolete | remove the file and its index line |
| NEW | none of the above found an overlapping entry | new topic file + one index line |

Each edit cites its evidence in the topic file body (the quoted correction, or the failing command). Per-plan status never goes into memory; it belongs in the plan file. Deleting more than 3 entries needs the user's sign-off first (ask with the AskUserQuestion tool). If the memory gate blocks a write, it is right: demote or merge, do not route around it.

DEEP mode additionally: review every memory entry touched by this plan's sessions (`rg -n -i '<plan number or topic>'` in the store), generalize clusters of specific lessons into one rule each, delete what this work proved wrong, and run `claude-memcheck "$(claude-closeout memdir)"` to report store health.

## 5. Write the continuity state

- **Plan file**: task status + what was done / what remains folded into the task blocks (step 3 already handled remaining tasks).
- **Pointer**: `.session-state/active-plan` = the plan's ABSOLUTE path.
- **Resume target**: the next `/next-task` (often typed automatically after an auto-park `/clear`) must resume what this session was doing last. If that was a plan task, its task block names the exact next step. If it was NOT a plan task (owner-requested side work still in flight), write `.session-state/resume-next`: plain text, what was being done, the exact next step, where the files are. `/next-task` follows it first, once, then the plan. Skip it when the side work is finished.
- **HANDOFF.md** (`.session-state/HANDOFF.md`): apply `claude-closeout rubric` (KEEP / DROP). Self-contained: worktree + branch, commits, what was NOT done, the exact next step, blockers. It MUST have a `## Next` section (the resume hook injects it) and stay <= 8 KB (`claude-closeout check` WARNs above): detail belongs in the plan, the handoff points at it. Revise the existing handoff, do not append a new section under a stale one. Never reference "previous session context".
- Re-run `claude-closeout check`; it must be free of WARN lines, or each remaining WARN is explained in the report.

## 6. Measure and mark

Run `claude-closeout memdiff` and include its numbers in the report. A verdict of APPEND-ONLY needs one line per NEW entry saying which overlapping entries you checked. Index bytes should be flat or down; say why if not. Then run `claude-closeout mark` (records that the close-out ran in this session; the next session's resume hook reads it).

## 7. Report

Use the compact close-out status block from your instructions (DONE / EVIDENCE or UNPROVEN / NEXT, then task-state rows), then:
- **Learned**: each op applied as `OP slug - one line` (or "no lessons" + why), plus the memdiff line.
- **Verdict**: clear to end here, or what is unfinished and who owns it.
- **Next steps**: an ordered list, one line each: the task (plan task ID when there is one), who acts (the next session on its own, or the user), and the decision or dependency that blocks it, if any. Include every open follow-up, not only the next task.
- **Resume**: which worktree to launch in and the exact command (e.g. `cd <worktree> && <wrapper> --next-task`), and whether the next task will run on its own or will stop for a user decision.
- Always send the deliverables (HANDOFF.md, decision docs, reports) with SendUserFile, before the report's questions: the user may be on the phone app, where paths and links show nothing.

## --from-last

Run `claude-closeout breadcrumb`. If it says not eligible, report why and stop. Otherwise reflect on the previous session instead of this one: use `claude-closeout digest --from-last --corrections` and `claude-closeout digest --from-last --max 120` as the evidence, run step 1, then steps 3 and 4 against what that session did (check the plan and HANDOFF.md still match its outcome; fix them if not), then step 6's `claude-closeout memdiff`. Finish with `claude-closeout mark --from-last` (NOT plain `mark`: this session's own close-out has not run) and a short report: lessons applied, memdiff line, any plan or handoff fixes.
