---
name: cloud
description: Cloud sandboxes for Studio sessions (the user's own E2B, Daytona or Boat account, through their Studio account). Use when the user asks to send, move or hand off this session to the cloud or a sandbox (⌘I), to open or list their sandboxes, or to run something in one.
---

A cloud sandbox is a machine with Claude Code running in it, in the user's own provider account. It keeps working when the Mac sleeps. They are listed, opened, stopped and deleted at https://app.getstudio.dev.

**Sending this session to the cloud**
The user presses ⌘I (Session → Send Session to the Cloud). Studio syncs this repository into a sandbox, uncommitted and untracked files included, moves this conversation there, and the tab becomes a terminal on Claude in the sandbox. You can't do that for them: if they ask you to send the session to the cloud, tell them to press ⌘I.

**Working with sandboxes**
There is no command for sandboxes: the dashboard (https://app.getstudio.dev) lists them, has a terminal on each, and stops or deletes them. Open it for the user with `open_url` when they ask about their sandboxes.

**When it fails**
- "Not signed in": the user signs in under Settings → Account in Studio (it opens their browser).
- No sandbox provider: they connect one (E2B, Daytona or Boat) in the dashboard under Settings → Providers.
- Claude in the sandbox asks to sign in: they link their Claude account once in the dashboard under Settings → Claude; after that every sandbox starts signed in.
