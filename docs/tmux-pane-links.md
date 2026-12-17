# tmux-pane-links: two-way links between an Edge page and tmux panes (WSL)

Move between a web page in Microsoft Edge (for example a dashboard that lists your work sessions) and the tmux pane of each session in Windows Terminal, in both directions:

- **Page to pane:** click a `tmuxpane:` link on the page. Windows Terminal comes to the front, showing that tmux pane.
- **Pane to page:** press `prefix` + `g` in a tmux pane. Edge comes to the front on the page, scrolled to the row for that pane's working directory.

Module: [`modules/programs/tmux-pane-links/tmux-pane-links.nix`](../modules/programs/tmux-pane-links/tmux-pane-links.nix). It is part of `home-wsl`, so every WSL host gets it. It is a no-op on non-WSL hosts.

## How it works

```
PAGE -> PANE   (click <a href="tmuxpane:project-a">)
├─ Edge                    ──► asks once "Open Windows Based Script Host?" (tick "Always allow")
├─ HKCU\Software\Classes\tmuxpane
│                          ──► per-user URL scheme: wscript.exe //B launch.vbs "%1"
├─ launch.vbs              ──► hidden launcher (no console flash); WAITS for PowerShell
├─ Open-TmuxPane.ps1       ──► strict regex check, then wsl.exe -d <distro> --exec tmuxpane-go project-a
├─ tmuxpane-go (WSL)       ──► looks the pane up NOW by name (see "Pane names" below), picks the
│                              client attached to that session (else the most recent), switch-client
└─ FocusW32.ps1            ──► brings the WindowsTerminal window to the front

PANE -> PAGE   (prefix + g)
├─ tmux binding            ──► run-shell -b pane-backlink "#{pane_current_path}"
├─ pane-backlink (WSL)     ──► reads every index in ~/.config/tmux-pane-links/backlink.d/,
│                              takes the longest directory prefix of the pane's cwd -> page + anchor
├─ Jump-EdgeTab.ps1        ──► finds the page's tab by title (UI Automation), foregrounds Edge,
│                              sets the address bar to <url>?r=<now>#<anchor>, presses Enter
└─ Edge                    ──► reloads the page (picks up new renders) and scrolls to #<anchor>
```

Each jump takes about 2 seconds. Most of it is PowerShell starting cold (about 1 s). A compiled helper DLL is cached in `%LOCALAPPDATA%\tmuxpane\` so later clicks skip the C# compile.

## Pane names

A link names a pane by its **handle**: the directory name of the worktree the session works in (for example `project-a` for `~/src/project-a`). The pane is looked up when you click, not when the page is rendered. So a link keeps working after you restart a pane, move a session to another window, or restart the tmux server.

The naming convention is enforced in one place. Every interactive Claude Code session started through the account wrappers (`claudemax`, `claudepro`, ...) inside tmux stamps its pane with the tmux pane option `@handle` = its worktree's directory name. If another pane already holds that handle, the wrapper prints a warning. One session per worktree is the norm. Check the names with `tmux list-panes -a -F '#{pane_id} #{@handle}'`.

`tmuxpane-go <handle>` looks for, in order:

1. a pane whose `@handle` equals the handle
2. else a pane whose current directory is that worktree or inside it (covers plain shells, and sessions started before the wrapper stamped names)

If several panes match, the one in the most recently active window wins. If none match but the worktree exists (`~/src/<handle>`, or `$TMUXPANE_SRC_ROOT/<handle>`), the click opens a new tmux window there, named after the handle and stamped with it, so every link does something visible and the next click finds that window by name. Only when the worktree does not exist either does the click fail, and the log says `no pane named <handle> and no worktree at ...`.

## Contract for a page that wants these links

A page generator (for example a dashboard's render script) does two things:

1. **Emit pane links** as `tmuxpane:<handle>`, where `<handle>` is the worktree directory name of the row (`^[A-Za-z0-9._-]{1,64}$`). The page does not need to know anything about tmux. The legacy form `tmuxpane:<session>/w<window-id>/p<pane-id>` (tmux ids without their `@` and `%` sigils) is still accepted, but it breaks whenever the pane is recreated.
2. **Write its own back-link index** `${XDG_CONFIG_HOME:-~/.config}/tmux-pane-links/backlink.d/<instance>.json`, where `<instance>` is a name unique to that page (for example the dashboard's program name). Each page owns one file, so several pages never overwrite each other:

   ```json
   {"title": "My Dashboard", "url": "file://///wsl.localhost/nixos/home/me/dash/index.html",
    "anchors": {"/home/me/src/project-a": "row-project-a", "/home/me/src/project-b": "row-project-b"}}
   ```

   `title` is a substring of the page's tab title. Give each target element `id="<anchor>"`. A `:target` CSS rule highlights it. Write the file atomically (write a temp file in the same directory, then rename it), because `pane-backlink` may read it at any moment.

   `pane-backlink` reads every `backlink.d/*.json` plus the legacy single file `backlink.json`. The index with the longest directory that contains the pane's cwd wins. On a tie, the most recently written index wins. If no index matches, the most recently written page is focused without an anchor.

## Setup on a new WSL host

1. Rebuild home-manager. Activation runs `tmux-pane-links-register`, which writes the `HKCU\Software\Classes\tmuxpane` key and copies `Open-TmuxPane.ps1`, `FocusW32.ps1`, `launch.vbs` and `config.ps1` to `%LOCALAPPDATA%\tmuxpane\`. No admin rights are needed.
2. Reload the tmux config (`tmux source-file <your tmux.conf>`, or restart the tmux server) to get the `prefix` + `g` binding.
3. Click a `tmuxpane:` link once and tick **Always allow ... to open links of this type**. Edge offers this checkbox for `file://wsl.localhost` pages too.

To remove the Windows half: `tmux-pane-links-register --unregister`. To turn the module off for a host: `programs.tmuxPaneLinks.enable = false;`. To change the key: `programs.tmuxPaneLinks.backlinkKey = "G";`.

## Troubleshooting

| Symptom | Look at |
|---|---|
| Click does nothing | `%LOCALAPPDATA%\tmuxpane\log\launch.log` (did Edge start the launcher? `ps1 rc=`) |
| Launcher ran, no switch | `%LOCALAPPDATA%\tmuxpane\log\tmuxpane.log` (`REJECT`, `rc=3` no pane with that name and no worktree to open one in, `ERROR ...`); check `tmux list-panes -a -F '#{pane_id} #{@handle} #{pane_current_path}'` |
| `prefix` + `g` does nothing | `$XDG_RUNTIME_DIR/pane-backlink.log` |
| Prompt every click | The "Always allow" box was not ticked (per Edge profile) |

Hard-won details, kept in the code comments too:

- **Edge starts protocol handlers with a minimal PATH.** Every Windows executable is called by absolute path (`%SystemRoot%\System32\...`). A bare `powershell.exe` fails only when Edge launches it, so a `Start-Process` test can pass while real clicks fail. Test with `$env:PATH='C:\Windows'; Start-Process 'tmuxpane:...'`.
- **Edge kills the handler's children when the handler exits.** `launch.vbs` waits for PowerShell (`Run cmd, 0, True`).
- **`wsl.exe --exec` gets a minimal environment.** `tmuxpane-go` pins PATH and `TMUX_TMPDIR`.
- **tmux silently falls back to the current pane for an unknown target.** `tmuxpane-go` only switches to a pane it found by name, and for a legacy id link it compares `display-message` output to the requested ids exactly.
- **tmux ids are not names.** `@14` and `%32` are handed out fresh whenever a window or pane is created, so links name panes by handle and are resolved at click time.
- **Edge hides the `file://` scheme in the address bar.** `Jump-EdgeTab.ps1` rebuilds it (`wsl.localhost/...` becomes `file://///wsl.localhost/...`, `C:/...` becomes `file:///C:/...`).
- **Chromium throttles repeated external-protocol launches from one page.** A second fast click may be ignored. Each click takes about 2 s.

## Limitations

- Windows Terminal is brought to the front as a whole window. If the tmux client sits in a non-active Windows Terminal tab, that tab is not selected.
- If several tmux clients are attached, the one on the target session (most recently active) is switched. Otherwise the most recently active client is switched.
- If two pages index the same directory, `prefix` + `g` goes to the one written most recently.
