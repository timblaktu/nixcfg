# Edge window tools on WSL: `edge-focus` and `edge-repair`

Two small commands from `modules/programs/shell-utils/shell-utils.nix` that drive the Windows Microsoft Edge browser from a WSL shell. Both are thin bash wrappers that run a PowerShell worker through `powershell.exe` (the worker's nix-store path is passed as a `\\wsl.localhost\<distro>\...` UNC path, built by hand because `wslpath` is not on every WSL shell's PATH).

| Command | Worker | What it does |
|---|---|---|
| `edge-focus <file-or-title> [url]` | `files/bin/Focus-EdgeTab.ps1` | Finds an Edge tab across all Edge windows (UI Automation), selects it and brings its window to the front; opens the file or URL first when no tab matches. `--new` opens a dedicated window, `--list` lists windows and tabs (marks non-painting windows `FLAT`), `--quiet` (or `EDGE_FOCUS_QUIET=1`) never forces focus. |
| `edge-repair [--fix]` | `files/bin/Repair-EdgeWindow.ps1` | Reports every Edge top-level window and flags "stuck" ones (see below). With `--fix` it repairs them. Exit 0 = healthy or repaired, 1 = stuck and not fixed, 2 = still stuck after the repair. |

| `edge-repair --auto` | same | Repair silently; prints only `REPAIRED` lines. |

**Every Edge launcher repairs first, automatically.** These are plain Nix-built commands on the user's PATH; people, scripts and AI agents (whose hooks call the same commands) all get the same behaviour:

| Launcher | Used for | Repair hook |
|---|---|---|
| `edge-focus` | local files (and the Claude Code hook that opens sent files) | runs `Repair-EdgeWindow.ps1 -Fix -Quiet` before the tab lookup |
| `xdg-open` (`~/.local/bin`, `wsl-home.nix`) | web URLs, other files | `edge-repair --auto` before `Start-Process` |
| `pane-backlink` (tmux-pane-links) | jump to a dashboard row | `edge-repair --auto` before `Jump-EdgeTab.ps1` |

So a stuck window is fixed silently on the next open, by whatever opened it.

## The "Edge is open but invisible" failure

### Symptom

- Alt-Tab shows the Edge window, but selecting it shows nothing. Win+Up / Win+Down do nothing.
- `edge-focus` prints `FOCUSED ... fgMatch=True`, yet nothing appears on screen.
- Edge tabs pile up: every `edge-focus` call opens a NEW tab for a file that is already open.

### What the window looks like (measured 2026-12-22, Edge 159, Windows 11)

| Property | Value | Meaning |
|---|---|---|
| Window rect | (-32000,-32000), 199x34 physical pixels; (-25600,-25600) 159x27 to a DPI-unaware caller at 125% | the parking spot and caption size Windows uses for MINIMIZED windows |
| Style | `WS_MAXIMIZE` set, `WS_MINIMIZE` clear, visible | Windows thinks it is a normal maximized window |
| Placement | `showCmd=3` (maximized), `flags=WPF_RESTORETOMAXIMIZED`, restore rect on-screen | where it should be is fine |
| `MonitorFromWindow` | NULL | on no monitor |
| UI Automation | `WindowVisualState=Maximized`, 0 tab items | no tab strip is drawn at 199x34 |
| Responsive / cloaked | not hung, not on another virtual desktop | Edge itself is healthy |

Because Windows, UI Automation and Edge all agree the window is "maximized", nothing that only activates it (Alt-Tab, `SetForegroundWindow`, `SW_SHOW`, Win+Up) moves it. And because UI Automation sees 0 tabs, `edge-focus` found no matching tab and opened a duplicate every time: the tab pile-up is a symptom, not the cause.

### Trigger (most likely; not reproduced)

The laptop was docked to external monitors (Dell, 100% scale) with Edge maximized, then minimized; it slept and woke undocked (built-in display only, 125% scale). When Windows moved windows off the removed monitors, Chromium restored its "maximized" flag but left the window at the minimized parking spot. Seven synthetic triggers on a probe window (`WM_DISPLAYCHANGE`, `WM_SETTINGCHANGE` work area, `WM_DPICHANGED` 120/96, `SetWindowPos` to the parking spot, `SWP_FRAMECHANGED`, and others) did not reproduce it, so a real monitor-topology plus DPI change is the remaining suspect. Tab count, Edge memory and a pending Edge update were ruled out.

### The repair

`Repair-EdgeWindow.ps1` flags a window as stuck when it is visible, not minimized, not cloaked, and either sits beyond -20000,-20000 (covers -32000 physical and its DPI-scaled forms) or is on no monitor. `-Fix` then calls `SetWindowPlacement` with `showCmd=SW_SHOWNORMAL` and the restore rect clamped into the primary monitor's work area (moved onto it when the old restore rect is on no monitor), which forces a real re-layout, and then `SW_MAXIMIZE` when the window was maximized before. Tabs and Edge state are not touched.

By hand (no tool): select Edge with Alt-Tab, then Alt+Space and choose Restore or Maximize.

Verified 2026-12-22 on the live stuck window: before `rect=(-25600,-25600) 159x27 onMonitor=False`, after `rect=(-7,-7) 1550x974 onMonitor=True` (maximized on the 1920x1200 display at 125%); the next `edge-focus` found the existing tab (`fgMatch=True`) instead of opening a duplicate.

## How `edge-focus` picks a tab and brings it forward

- **A file path matches the whole tab title.** Edge titles a local file tab with its file name, then ` - Memory usage - N MB`, ` - Discarded` or ` - Part of tab group ...` (images: `x.png (800x600)`). The file name must be the whole title or be followed by ` - ` or ` (`, so `design.md` never picks `incremental-saver-design.md`. A plain title argument (`edge-focus <title> [url]`) still matches as a substring.
- **Same-named files are told apart by URL.** UI Automation shows only the address bar of the tab a window is displaying (as `wsl.localhost/<distro>/<path>`, scheme hidden). So each same-named tab is selected in its own window (no focus change) and its address bar compared with the file's URL; on a miss the window's previous tab is selected again. The result line ends `url=verified` (or `url=unverified` if the address bar could not be read).
- **Focus, default (someone ran `edge-focus`):** show the window, AttachThreadInput + SetForegroundWindow; if Windows refuses, one synthetic Alt key tap (the standard foreground-lock unlock) and a retry; if still refused, the taskbar button flashes (`flashed`).
- **Focus, quiet (the SendUserFile open-local hook):** the tab is selected (or opened) and the Edge taskbar button flashes (`quiet=flashed`); it never asks for the foreground, because Windows granted even a plain SetForegroundWindow in tests and that still interrupted typing. A minimized window stays minimized. (Opening a brand-new tab is done by Edge itself, which may still come forward on a cold open.)
- **Never minimize/restore.** Earlier versions minimized and restored the window when Windows refused focus. That was the prime suspect for the "blank window" below, and it flickered windows while the owner worked.

## The "blank, flat-colour window" failure

Seen 2026-12-31: an Edge window (35 tabs, 800x600 at 40,40) showed one flat dark colour, title bar included, while UI Automation still listed its tabs, `IsHungAppWindow` was false and `edge-repair` called it healthy. A 1 px resize did not bring painting back. Many earlier opens into that window had ended `fgMatch=False`, i.e. the minimize/restore fallback had run on it.

`edge-focus` now captures each candidate window off-screen (`PrintWindow`, ~30-75 ms) and samples a grid of points plus the title bar. All one colour means the window is not painting: it is skipped as a target, reported as `FLAT hwnd=... (skipped ...)`, and a file that has to be opened goes to a **new** window (`--new-window`), because a plain open lands in Edge's last active window, which may be the flat one. The cure for the flat window itself is to close it and reopen its tabs; the cause inside Edge is not known.
