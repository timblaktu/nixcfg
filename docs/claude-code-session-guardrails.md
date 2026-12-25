# Working with the Claude Code session guardrails

This machine's Claude Code accounts come with a small set of built-in guardrails. They exist to turn a handful of "please always remember to..." rules into things the tools simply will not let you do by accident. When a guardrail trips, Claude stops before running the risky command and tells you why, so nothing dangerous happens silently.

You do not have to configure anything to get them. They are on by default for every account on this machine. This guide explains what they do from your point of view, what to do when one blocks you, and how to turn one off if it gets in your way.

## The idea in one paragraph

A few of our working conventions are important enough that a gentle reminder in a config file is not good enough. "Never commit on main", "never leak an AI-attribution trailer into a public repo", "never dump a password into the chat" are the kind of rule where a single slip has a real cost. Each of these is now a guardrail: before Claude runs a matching command, a check looks at what is about to happen and blocks it if it violates the rule. The block is not a punishment. It is a message back to Claude explaining what was wrong and what to do instead, so the work continues correctly.

## When you hit a block

A blocked action looks like a short message beginning with a category name (for example `gitSafety:` or `secretSafety:`). Every message follows the same shape so you can act on it quickly: what was refused, then **WHY** (the rule behind it), then **TO PROCEED NOW** (one to three concrete options), then **TO AVOID IN FUTURE** (the durable change that stops it recurring). Each message ends with a pointer to this guide. Claude will normally read the message and correct course on its own (switch to a feature branch, re-run a command with the right flag, pipe a secret instead of printing it).

**Some guardrails ask instead of hard-blocking.** The two "judgment" guardrails - committing on `main` and marking a plan task complete - behave differently depending on whether a person is at the keyboard. When you are in an interactive session, instead of refusing outright they surface Claude Code's normal approval prompt, so you can allow the one action in the moment without ending the session. When Claude is running unattended (a headless or burndown run with no terminal), there is nobody to answer that prompt, so the same guardrails fall back to a hard block. This gives you in-the-moment control when you are present and safe, deterministic behavior when you are not. (An unattended launcher can also force the hard-block path explicitly by setting `CLAUDE_HOOKS_NONINTERACTIVE=1`.)

You have two escape hatches, and both are set when you launch `claude`, not in the middle of a session:

- **`CLAUDE_HOOKS_BYPASS=1`** turns off every guardrail for that session. Use it when you genuinely need to do the thing a rule normally prevents (for example, landing a merge commit on `main`). Launch with `CLAUDE_HOOKS_BYPASS=1 claude`.
- **`CLAUDE_TASK_SIGNOFF=1`** is specific to the plan-workflow guardrail below. It attests that you (the human) have reviewed the work and are signing off on marking a plan task complete. Launch with `CLAUDE_TASK_SIGNOFF=1 claude`.

These have to be set at launch because the guardrails inherit the environment Claude started with. Exporting a variable from inside a session (in a shell command Claude runs for you) will not reach them. If you realize mid-session that you need a bypass, end the session and relaunch with the variable set.

Every rule is also individually switchable in your Home Manager config (see "Turning a rule off" at the end), so if a guardrail is wrong for how you work, you can disable just that one permanently rather than bypassing everything each session.

### Seeing what fired

Every time a guardrail acts - whether it hard-blocks or routes an action to an approval prompt - it appends one line to a log so you can see, after the fact, which guardrail fired and when. By default the log lives at `<your Claude config dir>/logs/guardrails.log` (set `CLAUDE_GUARDRAIL_LOG` to put it elsewhere). Each line is just a timestamp, the verdict (`BLOCK` or `ASK`), and the rule name, so a quick `tail` tells you whether a guardrail is getting in your way more than you expected.

## The four categories, in plain terms

### Git safety (`gitSafety`)

Keeps common git mistakes from reaching a remote.

- **Won't skip pre-commit / pre-push checks** (`gitSafety.blockNoVerify`). A `git commit --no-verify` or `git push --no-verify` (and the `-n` short form on commit) is refused, so the checks that are supposed to run before code lands actually run.
- **Won't leak AI attribution into a commit** (`gitSafety.blockAttribution`). A commit message containing an attribution signature - a `Co-Authored-By:` trailer, "Generated with Claude Code", a `claude.ai` link, the Anthropic noreply address, or the robot emoji - is refused. Commits must read as solely human-authored. Note this matches only those leak signatures; simply mentioning "Claude" or "Anthropic" in a message is fine.
- **Won't commit or push on `main`/`master`** (`gitSafety.blockCommitOnMain`). Do your work on a feature branch. This checks the branch of the repository the command actually targets, so committing into another worktree (`git -C other-worktree commit`, or `cd other-worktree && git commit`) is judged against that worktree, not wherever you launched Claude. This is the guardrail with the widest reach - it applies to every repository on the machine - and it is one of the two that ask for approval in an interactive session rather than refusing outright (see "When you hit a block"). A scratch repo where committing straight to `main` is fine is a good candidate for a launch-time bypass.
- **Won't force-add ignored files** (`gitSafety.blockAddForce`). A `git add -f` is refused so `.gitignore` is respected.
- **Won't commit internal identifiers into the public repo** (`gitSafety.blockInternalTokens`). When you commit to the public `nixcfg` repository, the staged content and the commit message are scanned for internal-identifier classes - corporate domains, real internal IPs/hostnames/emails, client or product codenames, internal ticket keys, internal build/board IDs - and the commit is refused if one appears. It is scoped two ways so it never gets in the way where those identifiers are legitimate: the actual list of patterns is kept private (it is empty in the public module and supplied from the private `nixcfg-work` config, so the public repo never ships the very tokens it guards), and the scan runs only when the repository you are committing to has the public `nixcfg` remote. A commit into `nixcfg-work` or any other repo, where these identifiers are expected, is never touched. If a match is a genuine false positive or an approved exception, relaunch with `CLAUDE_HOOKS_BYPASS=1`; the durable fix is to genericize the identifier to a placeholder (the real value lives in `nixcfg-work`).
- **Won't commit real credential values into any repo** (`gitSafety.blockSecretValues`). Any `git commit` is refused when its staged content or the commit message contains a real credential VALUE - a token or key whose structural signature marks it as an actual secret (GitHub, GitLab, and AWS tokens, JFrog/npm/PyPI registry tokens, age private keys, JWTs, cloud/SaaS API keys, and PEM private-key blocks). It matches VALUES only, never the NAME of a secret: a field label, or a word that merely describes or sits next to a secret, is not itself a secret - and name-matching proved an unwinnable false-positive generator (it blocked ordinary words and dated doc anchors), so it was removed. The classes are scanned case-sensitively, because real tokens are case-exact - which also stops the scan from matching random base64 inside editor-payload blobs. Unlike the internal-identifier guard above, this one fires on every repository on the machine - a real credential never belongs in git anywhere - and its pattern list and allowlist are generic, publicly-documented provider formats (the same universal credential shapes a public secret-scanner ships; they name nothing personal). Canonical placeholders and test fixtures are allowlisted so they never trip it, and public keys and encrypted-at-rest blobs (committed by design) are deliberately not matched. For a genuine false positive add the term to `gitSafety.secretValueAllowlist`, or relaunch with `CLAUDE_HOOKS_BYPASS=1`; the durable fix is to keep real tokens out of tracked files and in a secret store.

### Bash safety (`bashSafety`)

- **Won't run a bare `rm`, `cp`, or `mv`** (`bashSafety.blockBareRm`). Your interactive shell aliases these to their `-i` ("ask me first") form. In the non-interactive shell the tools use, that prompt never gets answered and the command hangs forever. The fix is to run the command with `-f`; the guardrail tells Claude to do exactly that. It deliberately does not silently rewrite your command (a past auto-rewrite experiment corrupted output, so we never rewrite - we block and explain). Related forms with a different leading word, like `rmdir`, `git rm`, or `sudo rm`, are not affected.
- **Won't let `ripgrep` run with a grep-style `-rn`** (`bashSafety.blockRgReplace`). In grep, `-rn` means "recursive, with line numbers"; in ripgrep, `-r` means `--replace`, so `rg -rn 'PATTERN'` silently replaces every match with the literal text `n` and hands back corrupted search results that look real. ripgrep already searches recursively by default, so the `-r` is never needed for that. The guardrail asks before (or, in an unattended run, blocks) any `rg` call carrying a bundled `-r` flag (`-rn`/`-rln`/`-nr`...) among its own arguments (flags of other commands in the same pipeline, such as `jq -r` or `sort -rn`, and quoted text do not count); the fix is to drop the `-r` and use `rg -n 'PATTERN'`. A deliberate replace written the explicit way (`rg --replace=TEXT`, or a lone `-r TEXT`) is allowed.
- **Won't make a recursive bind mount that can leak an unmount back to the host** (`bashSafety.blockSharedRbind`). systemd mounts `/` and `/sys/fs/cgroup` as *shared*, which means mounts and unmounts propagate between copies. A chroot set up with `mount --rbind /sys ROOT/sys` therefore creates copies tied to the host's own mounts, and the usual cleanup `umount -R ROOT/sys` also unmounts the host's `/sys/fs/cgroup`. From then on systemd cannot start anything new, and the next daemon reload takes the whole machine down. The guardrail blocks any `mount` with `--rbind`, `-R` or `-o rbind` unless the same command also cuts propagation (`mount --make-rslave ROOT/sys`, or `--make-rprivate`) or runs inside `unshare`. The fix is to add `&& mount --make-rslave DST` right after the rbind, or to do the whole chroot inside `unshare -m --propagation private`.

### Secret safety (`secretSafety`)

Stops a password or token from ending up in the chat transcript, where it would be stored and searchable.

- **Won't dump the vault into the chat** (`secretSafety.blockVaultDump`). `rbw --full` (which prints every field of an entry, including free-text notes) is always refused. A plain `rbw get` or `rbw code` is refused only when its output would be printed to the screen or written to a file. The safe, intended forms still work: pipe the secret straight to the tool that needs it (`rbw get NAME | some-tool --password-stdin`) or capture it in a variable (`$(rbw get NAME)`). Vault management commands like `sync`, `lock`, and `list` are untouched.
- **Won't echo a secret-shaped variable** (`secretSafety.blockSecretEnvEcho`). An `echo` or `printf` of a variable whose name looks like a secret (contains TOKEN, SECRET, PASSWORD, PASSPHRASE, API_KEY, ACCESS_KEY, PRIVATE_KEY, or CREDENTIAL), and `printenv` of such a variable, is refused. The normal way of feeding a token to a command still works, because it is an assignment and not an echo: `GH_TOKEN=$(gh auth token) git push`.

### Plan integrity (`planIntegrity`)

Protects the discipline behind our numbered plan files (the ones under `user-plans/`).

- **Won't mark a task complete without your sign-off** (`planIntegrity.requireSignoffBeforeComplete`). Flipping a task to `TASK:COMPLETE` needs your attestation that the "present it and stop for review" step actually happened. In an interactive session this guardrail asks you to approve the completion in the moment; unattended, or when launched with `CLAUDE_TASK_SIGNOFF=1`, it uses that launch-time variable as the attestation instead. Either way Claude cannot sign off purely on its own - a person either approves the prompt or set the variable at launch. One thing to know: the launch variable is per session, not per task - once set, it green-lights every completion marked in that session.
- **Won't allow a malformed status change** (`planIntegrity.enforceStatusTransitions`). A task cannot jump straight from `TASK:PENDING` to `TASK:COMPLETE` (it has to pass through `IN_PROGRESS` first), and a completion has to record a date like `(2026-09-14)`. This enforces the shape of a status change, not whether the underlying work is truly finished - that judgment is still yours.

## Delivering docs to wherever you are (`deliverCheck`)

You may be following a session from the Claude phone app, where a file path, a `file://` link or a browser window opened on the PC shows nothing. The only thing that reaches you there is a file the session sends with its SendUserFile tool. The always-loaded instructions say to send every doc you are meant to read, every time, without guessing whether you are remote. These two checks catch the times it forgets. Neither blocks the session for good; each nudges once and then lets go.

- **Before a question** (`deliverCheck.beforeAsk`): whatever the session writes just before a question reaches you only as a one-line generated summary (on the terminal and on the phone), so the question itself has to carry its context. A question is turned back once, saying what to fix, when it names a doc that was not sent during this turn (or since your last answer), when it depends on a doc but has no `Doc:` line naming it, or when something other than the doc's send happened between the send and the question.
- **At the end of a turn** (`deliverCheck.atStop`): if the last message points at a local doc that was never sent, the turn is held open once with the same instruction.

A "doc" here is an existing file ending in .md, .html, .svg, .png, .jpg, .gif or .pdf. A file the session only edited (not one you should read) may trigger a nudge; the session can ignore it and finish (or ask the same question again unchanged). Every nudge is logged to `~/.local/state/claude-deliver-check/denies.log`, so how often they fire can be measured.

## Turning a rule off

Each rule above is an individually toggleable option under `programs.claude-code.hooks.<category>.<rule>` in your Home Manager configuration. To disable one rule, set it false, for example:

```nix
programs.claude-code.hooks.gitSafety.blockCommitOnMain = false;
```

To disable a whole category at once, set its master switch false (for example `programs.claude-code.hooks.gitSafety.enable = false`). After changing the config, run a `home-manager switch` to apply it.

Use a permanent toggle when a rule simply does not match how you work (a repository where committing on `main` is correct, an account that does not use the numbered-plan workflow). Use the launch-time `CLAUDE_HOOKS_BYPASS=1` when the rule is right in general but you need a one-off exception for a single session.

## A note for shared images

These guardrails ship with the Claude Code module, so any team member or downstream config that uses the module inherits them. The plan-integrity rules in particular assume our numbered-plan, sign-off workflow; a consumer who does not use that workflow will want to disable `planIntegrity` (or its sub-rules) in their own configuration, otherwise every attempt to mark a plan task complete will be blocked unless they launch with the sign-off variable set.
