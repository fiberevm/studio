---
name: cloud
description: Cloud sandboxes for Studio sessions (the user's own E2B, Daytona or Boat account, through their Studio account). Use when the user asks to send, move or hand off this session to the cloud or a sandbox, to open or list their sandboxes, or to run something in one.
---

A cloud sandbox is a machine with Claude Code running in it, in the user's own provider account. It keeps working when the Mac sleeps. They are managed at https://app.getstudio.dev and with the `studio-cloud` command.

**Sending this session to the cloud**
The user types `/cloud` (optionally `/cloud <sandbox name>`). It syncs this repository into a sandbox, uncommitted and untracked files included, moves this conversation there, and resumes it with Claude running in the sandbox. You can't run `/cloud` yourself: if they ask you to do it, tell them to type it.

**Working with sandboxes** (Bash)
- `studio-cloud ls`: their sandboxes and what state each is in.
- `studio-cloud exec NAME -- COMMAND…`: run a command in one; output and exit code come back.
- `studio-cloud attach NAME`: a terminal on the sandbox's Claude. It needs a real terminal, so open one for the user with the `new_terminal` tool (`command: "studio-cloud attach NAME"`) instead of running it yourself.
- `studio-cloud new [--provider e2b|daytona|boat] [--name N]`, `studio-cloud stop NAME`, `studio-cloud start NAME`.
- `studio-cloud rm NAME` deletes a sandbox and everything on it. Only when the user asks.

**If something is missing**
- "Not signed in": the user runs `studio-cloud login` (it opens their browser).
- Claude in the sandbox asks to sign in: the user runs `studio-cloud claude-link` once in a terminal (open one with `new_terminal`); after that every sandbox starts signed in as them.
- No provider connected, or the network to join: that is set up at https://app.getstudio.dev (Settings).
