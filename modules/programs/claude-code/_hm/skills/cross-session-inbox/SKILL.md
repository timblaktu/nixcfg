---
name: cross-session-inbox
description: Read, process, send and reply to cross-session inbox messages (the drop-a-file bus between Claude sessions on this host). Use when an `INBOX:` line appears, when the owner says "read your inbox" / "check inbox", or before messaging or notifying another session.
---

# Cross-Session Inbox Bus

A drop-a-file channel so any Claude session on this host can message any other, with no clipboard paste and no copying paths between sessions. Hooks scan this worktree's inbox at session start, at every prompt, and at every turn end: an `INBOX: N unread ...` line appears when mail is waiting, and a message that arrives mid-session blocks the next turn end ONCE so it gets processed before you stop. When you see an INBOX line, process the mail (procedure below) or say in your reply that you are leaving it for later; the hook will not block again for the same message.

## Layout

Per recipient worktree, under the globally gitignored `.session-state/` (never touches git):

```
.session-state/inbox/
  from-<sender-handle>/          # ONE dir per external sender session
    <UTCstamp>-<slug>.md         # UNREAD message   (UTCstamp = date -u +%Y%m%dT%H%M%SZ, sorts oldest-first)
    archive/<UTCstamp>-<slug>.md # READ / processed
```

`<sender-handle>` = the sender worktree's short handle (e.g. `vte-cli`, `nixcfg-work`).

## Message format

A header block, then `---`, then the body:

```
From: <sender-handle>
To: <recipient-handle>
Date: <UTC ISO>
Re: <thread slug or ->
Action: <one line - exactly what you need the recipient to do / reply with>
---
<body>
```

## "read your inbox" = the standing procedure

1. For each `from-*/` dir, list its `*.md` (skip `archive/`) and read them **oldest-first**.
2. **Act** on each message.
3. `mv -f` it into that dir's `archive/`.
4. **Reply** (if `Action:` asks) by writing a new message into the **sender's** inbox at `<sender-worktree>/.session-state/inbox/from-<you>/<UTCstamp>-<slug>.md`.
5. Summarize to the owner: what you processed, what you sent, and which sessions to ping next. A running recipient notices a dropped file at its next turn end or prompt; an IDLE session waiting for input does not, so a SendMessage ping or the owner is still needed to wake it.

**To initiate:** write into the recipient's `inbox/from-<you>/`, then tell the owner in chat.

**Find the recipient's worktree; never guess it.** A handle is not a path: `~/src/<handle>` may be a stale clone while the live worktree sits elsewhere (e.g. `~/src/paas/<handle>`), and mail dropped there is never seen. Take the path from the recipient's live claude process: `for p in $(pgrep -x .claude-wrapped); do readlink /proc/$p/cwd; done`, matched by basename to the handle; for a reply, use the sender worktree the message's own path or `From:` context gives. Confirm the target is a git worktree (`git -C <path> rev-parse --show-toplevel`) before writing. No live match, or more than one candidate: ask the owner, do not pick.

## Two channels: file first, then direct message

- An inbox FILE is durable (survives restarts and `/clear`, reaches a session that is not running) but passive (read only when the recipient's hooks run).
- A DIRECT message (`SendMessage` to a name from `ListAgents`, delivered over a local socket) arrives at once and wakes an idle session, but needs the recipient running and is not a durable record.

Use both when the recipient is running, ALWAYS in this order: write the file FIRST, then `SendMessage`. The file is the record and the direct message only the wake-up, so a send that fails (the recipient exited between `ListAgents` and the send) is fine and is not retried: the recipient reads the file at its next start. Never send the direct message before the file exists.

## Notify affected sessions immediately

The moment an action of yours affects another session (push to a branch it uses, open/merge an MR it depends on, a pipeline/job result it waits on, a decision that reverses something it holds, finishing work it asked about), send it an ack right away: inbox file, then `SendMessage` if it is running. Never batch acks to the end of the turn or the session. Keep a **NOTIFY MAP** (session -> events it needs to hear about) in the plan banner or `.session-state/CONTINUE.md` ("## Open threads") so a fresh session after `/clear` knows who depends on its work.
