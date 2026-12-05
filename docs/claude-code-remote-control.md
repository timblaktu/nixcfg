# Claude Code Remote Control

Remote Control lets you drive a Claude Code session running on this machine from the Claude phone
app or from claude.ai/code in a browser, with no inbound network path: the local `claude` process
makes only outbound HTTPS calls to the Anthropic API, and your filesystem and execution stay local.

This config enables it for the personal **max** and **pro** accounts (subscription-login auth).
The **work** account uses a Bedrock proxy and is not Remote-Control-eligible.

## What the config sets up

- **Version**: `claude-code` is pinned to a build new enough for Remote Control plus its telemetry and
  `--settings` passthrough behaviour (see `overlays/default.nix`).
- **Per-account toggle** `programs.claude-code.accounts.<acct>.remoteControl.enable`. When true it
  writes, into that account's user-level `settings.json`, the documented keys: `remoteControlAtStartup`
  (auto-connect every interactive session), `agentPushNotifEnabled` ("push when Claude decides"), and
  `inputNeededNotifEnabled` ("push when actions required"). Setting these declaratively is required
  because the account `settings.json` is regenerated on every switch - a `/config` change alone would
  be overwritten.
- **No blocker env var**: `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC` (which hard-disables Remote
  Control) is not exported for max/pro, in either the wrapper shell env or `settings.json`.
  `DISABLE_TELEMETRY` is kept; `remoteControlAtStartup` makes sessions auto-connect despite it.
- **Wrapper server mode**: the account wrappers (`claudemax`/`claudepro`) detect a `remote-control`
  (or `rc`) first argument and pass `--settings` *after* the subcommand, because a global flag placed
  before `remote-control` stops the server from starting.
- **Launcher** `claude-rc`: keeps the local process alive in a detachable tmux session.

## Using it

- Auto-connect: just start a session normally (`claudemax`, `claudepro`); it connects at startup.
  It appears in the Claude app / claude.ai/code under **Code** with a green dot.
- One reachable interactive session you can also drive locally: `claudemax --rc [name]`.
- Server that can host many sessions and start new ones from the phone: `claudemax remote-control`.
- Keep it alive past closing the terminal: `claude-rc max [name] [dir]` (server mode) or
  `claude-rc --interactive max [name] [dir]`. Re-run the same command to re-attach.
- Push notifications: sign the phone app into the same account, then the toggles above (already on)
  deliver "Claude decided" and "needs your input" pushes.

## Operational caveats on WSL2

- **After a `home-manager switch`, restart any running Remote Control server.** The server keeps
  running from its original Nix store path; once garbage collection removes that path you get
  "The program file this Remote Control started from is gone". Re-run `claude remote-control` (or
  `claude-rc ...`) in the same directory - it brings its sessions back for about four hours
  (`claude remote-control --continue` resumes the last one).
- **Keep the machine awake.** The session goes offline if Windows sleeps or if WSL shuts down for
  being idle. On the Windows side (apply these yourself; the Nix config does not touch Windows):
  set the power plan to not sleep while plugged in, and add to `%UserProfile%\.wslconfig`:
  ```
  [wsl2]
  vmIdleTimeout = -1
  ```
  so the WSL VM is not torn down while idle.

## Verify after switching

- `claude --version` - the pinned version.
- `claude doctor` - reports each Remote Control eligibility check (auth, env vars, version, plan).
- `claude remote-control --help` - confirms server-mode flags are available.

## Troubleshooting (error text - fix)

- **"Workspace not trusted"** - `claude remote-control` asks `Trust <dir>? [y/N]` the first time in
  each directory and fails if stdin/stdout is not a TTY. Run it interactively once per project to
  trust it, then the launcher/tmux path works.
- **"...not carried over to the sessions Remote Control starts"** (server refuses to start) - a global
  flag was passed before `remote-control`. The wrapper already moves `--settings` after the subcommand;
  if you invoke `claude` directly, do the same, and drop any other pre-subcommand flags.
- **"The program file this Remote Control started from is gone"** - the store path was GC'd after a
  switch; restart the server (see caveats above).
- **"couldn't verify your organization's policy ..."** on auto-connect - transient network/policy
  check; the session leaves Remote Control off. Re-run `/remote-control` once connectivity is back.
- **"No mobile registered"** in `/config` - open the Claude app on the phone so it refreshes its push
  token; the warning clears on the next connect.
- If RC is unavailable despite all this, run `claude doctor` - it names the failing requirement (most
  often an env var like `CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC`, non-subscription auth, or version).
