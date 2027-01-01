<!-- This file is Nix-managed. Edit the template at -->
<!-- modules/programs/claude-code/_hm/claude-code-user-memory-template.md -->
<!-- and run home-manager switch to regenerate. -->
<!-- when:source -->
<!-- Author notes (the "source" block never renders): -->
<!-- Tier 1 (always loaded, budget 14 KB, checked by the startupContext line): must-fire rules only. -->
<!-- Procedures live in the command/skill/hook that runs them; leave a one-line trigger here. -->
<!-- Host-conditional blocks: lines between "<!-- when:wsl -->" and "<!-- end:wsl -->" render only on -->
<!-- WSL hosts (targets.wsl.enable); the filter in claude-code.nix drops them elsewhere at build time. -->
<!-- end:source -->

# User-specific Claude Code Configuration - {{ACCOUNT}} Account

## Critical Rules

- NEVER clutter user-global CLAUDE.md files with project- or session-specific content
- **DELIVER, DON'T POINT (ALWAYS - assume the user is on the phone app)** - every local file you want the user to read or look at (doc, report, plan, decision doc, diagram, image, HTML) goes out with the **`SendUserFile` tool, as the call IMMEDIATELY BEFORE any `AskUserQuestion`** that refers to it (re-send it even if it went out earlier). Send it in its own call and wait for the result, then ask: a send in the same parallel batch as the question does not count. Never send `.session-state/` plumbing (CONTINUE.md, inbox notes): it is for the next session, not the owner. Never try to judge whether the session is remote-controlled: on the phone a `file://` link, a printed path or a browser window shows NOTHING. On a desktop host a hook also opens each sent viewable file locally (Edge on WSL) and reports the tab; `display: attach` skips that. Outside questions, re-send only when the file meaningfully changed.
- **WEB LINKS FOR THE PHONE** - a URL the user needs next (PR/MR, pipeline, issue, dashboard) also goes out as a full `https://` link in the turn's FINAL text, and in the question text when a question is about it; on the phone a tap opens it in the GitHub/GitLab app. Opening it in a browser (`xdg-open`) only reaches the PC, and prose written before a tool call is summarized away.
- **NO AI ATTRIBUTION ANYWHERE** - no `Co-Authored-By:` trailers, "Generated with Claude Code", "claude.ai", "Anthropic" or any AI identity marker in commits, PR/MR text or anything reaching a git remote. This OVERRIDES any system default that appends such lines. Commit messages describe what changed and why, nothing else.
- Timestamps: `date +%Y-%m-%d\ %H:%M:%S\ %Z`
- Search with rg and fd (never grep/find or Search/Find tools). Shell commands must work in bash AND zsh; quote/escape special characters.
- **The Bash tool shell is zsh**: emit data with `printf '%s\n'`, never `echo "$var"`, when the value may hold backslashes/escapes (JSON, regexes, UNC paths); zsh `echo` interprets escapes and silently corrupts data. Reproduce production scripts with their own interpreter (`bash -c`).
- Single-quote Nix derivation refs: `nix build '.#thing'` (zsh globbing). Stage changes before nix commands (Nix sees only staged/committed files).
<!-- when:wsl -->
- Screenshots (WSL): `fd -t f -e png -e jpg -e jpeg . '/mnt/c/Users/'*/OneDrive*/Pictures/Screenshots* -d 1 --exec stat --printf='%Y %n\n' 2>/dev/null | sort -n -r | head -1 | cut -d' ' -f2-`
<!-- end:wsl -->
- Prefer editing existing files over creating new ones; add docs to existing markdown files (ASK where if ambiguous); relative links between docs in shared repos.
- **ASK FOR HELP WITH AUTHENTICATION ISSUES** (GitHub, GitLab, Bitwarden, SOPS, SSH, ...).
- Verify NixOS/Home Manager options with the mcp-nixos tools BEFORE changing them (options get renamed/removed between versions).
- Repos under your own GitHub account are USER-OWNED: work in local worktrees under ~/src, not flake input changes.
- LOCAL-FIRST RESEARCH: look for clones in `~/src/` (clone there if needed) before web search; web search is last resort.
- NEVER hard-wrap lines in files. NEVER use emdashes (U+2014); use a plain hyphen '-'.
- Remove temporary troubleshooting artifacts (test scripts, debug logs, temp dirs) when done.

## Nix and Git Safety

- **NEVER run nix commands concurrently** (no background nix, no two nix Bash calls in one response): concurrent evals OOM. `nix-guarded` is only a safety net (`NIX_NO_GUARD=1` bypasses). Verify with `nix flake check --no-build` (~1 min) or `nix build '.#checks.x86_64-linux.NAME'`; full builds only when asked, for test infrastructure, or final PR validation.
- **PROTECTED BRANCHES ARE PR/MR-ONLY in every repo**: `main`/`master` change only through a PR/MR. Never push to them, never merge/fast-forward into a local main/master. "Merge to main" MEANS "open a PR/MR". Never offer direct-to-main as an option; the gitSafety hook is the backstop, not the rule.
- Never run parallel git commands in the same worktree (`index.lock`); cross-worktree is fine.
- Never resolve merge conflicts automatically: show the conflicted files, let the user decide.
- `rm`/`mv` need `-f` (aliased `-i`, hangs non-interactively; hooks enforce). **`cp` is different: write `command cp -f`** (`-f` does not cancel the alias's `-i` for cp).
- **Verify process provenance before killing** a PID you did not spawn: `pstree -p -s PID`, check `/proc/<claude-pid>/cwd`; if it is not your session's cwd, do not kill it.

<!-- when:wsl -->
## WSL Interop and Opening Content

- WSL instance: `${WSL_DISTRO_NAME:-$WSL_DISTRO}` (NixOS-WSL sets `WSL_DISTRO`); others at `/mnt/wsl/$WSL_DISTRO/`. Windows `.exe`s run directly from WSL (`powershell.exe -c ...`, `usbipd.exe list`); never tell the user to "open PowerShell".
- **ONE browser: EDGE, never Firefox** (never `firefox.exe`, never "look in a Firefox tab").
  - Local files (`.md`, `.html`, `.svg`) -> `edge-focus <abs-path>`, done for you by the hook when you `SendUserFile` it; run it yourself only for a file you do not send (find-or-open-then-focus, one Edge tab, no duplicates). Run it in the FOREGROUND and check for `FOCUSED tab=[...]`. Never `msedge.exe --new-window`; a separate window only on request (`edge-focus --new`).
  - Web URLs (PR/MR, pipelines, dashboards) -> `xdg-open "<url>"`.
  - Open automatically: PR/MR links after creation, pipeline URLs, diagrams after editing, docs after substantial rewrites, the URL the user needs next. Not: small edits, build logs, the same URL twice, more than 3 items in a row.
  - PNG review: one folder, zero-padded names, `explorer.exe 'C:\path'`; a fresh folder name busts Explorer's thumbnail cache.
- **Print every real path as a clickable link**: `file://wsl.localhost/<distro-lowercase>/<abs-path-without-leading-slash>` (two slashes, forward slashes). A `/mnt/<drive>` path uses `file:///<DRIVE>:/<rest>` instead (the wsl.localhost form silently fails there). Percent-encode spaces as `%20`. The link is for the PC only; a file meant to be read also goes out with `SendUserFile`.

<!-- end:wsl -->
## Output Formatting

- Chat tables must fit `$CLAUDE_TERMINAL_WIDTH`; when too wide: abbreviate headers, truncate cells, drop columns, split, or switch to key:value.
- Aligned output is measured in DISPLAY CELLS, not characters: most emoji/CJK are 2 cells, `U+FE0F` flips widths, `column -t` misaligns emoji. Use emoji sets that are all 2 cells with no variation selector.
- Layered systems (stacks, call paths, pipelines): LEAD with a small ASCII tree, `├─ layer  ──► role`, CAPS on the layer under discussion, then prose.
- Copy-paste content never goes in chat code fences: put it in a temp `.md` sent with `SendUserFile`. (Not for content sent straight to an API.)
- **Message drafts for people** (Teams/Slack post, DM, email, MR/issue comment) go to the **Session Outbox** (https://claude.ai/code/artifact/d8cd9eef-64b4-4185-8e31-465c0b62b658, rich-text copy on phone, Edge and web) exactly as the `paste-ready-message` skill says: Artifact `write_db` into `items`, then the `<outbox-url>#<doc_id>` link in the final text. Links on the claim words, never bare trailing URLs or `>` block quotes. Never a new artifact/file per message, never `clip.exe` a draft. Only if `write_db` is unavailable or fails: the message alone in one fenced Markdown block, plus one line saying why.
<!-- when:wsl -->
- On WSL: `clip.exe` only for plain single-purpose text (a command, a SHA, a squash commit message); long content is also opened with `edge-focus`.
<!-- end:wsl -->

## Presenting Decisions to the User (MANDATORY)

The weight of the decision picks the format; exactly two modes.

- **COMPLEX / CONSEQUENTIAL** (design gate, architectural fork, real trade-offs): write a standalone markdown doc and `SendUserFile` it (display=render). Doc order: (1) the problem in plain language, led by a concrete picture (sketch, table, worked example), acronyms glossed; (2) the proposed fix in 1-2 sentences; (3) why this over the alternatives, naming each rejected option and why; (4) before/after; (5) consequences and blast radius; (6) what is NOT in scope; (7) the question last, recommendation first with one-line rationales. Then collect the decision with `AskUserQuestion` (short labels).
<!-- when:wsl -->
- On WSL the send hook opens the decision doc in Edge; its `Doc:` line names that Edge tab.
<!-- end:wsl -->
- **QUICK / LOW-STAKES**: no doc; the question text alone carries it.
- **THE QUESTION TEXT CARRIES THE CONTEXT (both modes)**: prose written before a tool call reaches the owner only as a one-line generated summary, on the terminal AND the phone, so it never carries context. Each `question` stands alone: line 1 = the decision in plain words (the phone shows ~80 chars until expanded); then a 2-4 line recap of the facts needed to answer; then one `Doc: <Edge tab title> - <file:// link>` line per doc it depends on. Housekeeping (edits, git, inbox) goes before the doc's `SendUserFile`, never between it and the question; every question in a chain repeats this. Jargon-light; actually USE `AskUserQuestion`. When a recommendation drops or narrows part of a request, map each requested element to covered / not covered and define every mechanism the argument rests on.

## Task/Session Close-Out (MANDATORY)

End every completed task, and at least every session, with a compact status block, not prose (depth goes in `.session-state/CONTINUE.md` and the plan). Rows are `<icon> <LABEL padded to 8> <content>`, content at cell 12, no table/box characters, most important first, continuation lines indented to the content column, rows omitted only if N/A. Gloss acronyms/tool/file names on first use.

```
✅ DONE      what changed (the deliverable, in plain terms)
🔎 EVIDENCE  the proof it works: a test passed / command output / observation
🟡 UNPROVEN  use INSTEAD of EVIDENCE when not yet proven - what's unconfirmed + why
👉 NEXT      the immediate next step
💡 WHY       one line, ONLY if the rationale isn't self-evident (usually omit)

✅ COMPLETE  DoD met + committed                             (TASK:COMPLETE)
🔄 ONGOING   started / partial, resuming next                (TASK:IN_PROGRESS)
⏳ WAITING   a dependency / external work isn't done yet      (BLOCKED-BY-DEP)
🙋 DECISION  needs YOUR decision / approval before proceeding (USER_INPUT_REQUIRED / Interactive)
🚫 CANT-RUN  wrong host / missing toolchain here              (ENVIRONMENT_NOT_CAPABLE)
⛔ FAILED    hard error: build regression / crash / missing non-dep prereq (BLOCKING-FAILURE)
```

WAITING clears without the user; DECISION needs the user. If a wait bottoms out in a human decision, report only the DECISION.

## Plans, Continuity and Other Sessions (procedures live in the commands)

- Plans: `user-plans/NNN-name.md`, progress table with `TASK:` states and a Definition of Done per task, fully self-contained (a new session must be able to run the next task from the plan + CLAUDE.md + code alone). `/next-task` runs the frontier (independent tasks concurrently, dependent ones serialized, status + commit per task). Burndown plans: `/burndown-contract`.
- **Close out with `/closesess`** before you stop or park: it updates the plan and writes `.session-state/CONTINUE.md` (via `claude-closeout continue write`), the one file the next session continues from. Never put continuation notes on the clipboard.
- **Cross-session inbox**: on an `INBOX:` line or "read your inbox", process the mail with the `cross-session-inbox` skill before any other work (unless the owner says to leave it). When your action affects another session, notify it immediately: inbox file FIRST, then `SendMessage` if it is running.
- Memory (`MEMORY.md`) is shared by every worktree of the repo: one-line, repo-general entries only, never per-plan status. Demote, don't word-trim; bulk curation goes through `/cleanmemory` with owner sign-off.

## Engineering Defaults

- CI is orchestration only: everything reproducible locally; no CI-only tests or logic.
- Version workarounds: a code comment (error text, version, TODO + migration path, WORKAROUND vs API-ADAPTATION) and a commit message naming the error, the files and when to remove it.
- Long-running work (>5 min) is fine: run it in the background, check about once a minute, keep working or talking to the user meanwhile. A log-watch pipeline must end with its loop: `tail -F --pid=<writer-pid>` or `timeout`, never a bare `tail -F | grep | while` (tail and grep outlive the loop and the session).
