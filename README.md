<div align="center">

<img src="Resources/AppIcon.svg" width="128" height="128" alt="Studio icon">

# Studio

**A native macOS workspace for running many Claude Code sessions at once.**

Tabs, split panes and a command palette, like VS Code, except every pane is a live Claude Code session or terminal.
Studio tells you which session needs you next, so you can keep six agents busy without losing your place.

[![macOS 14+](https://img.shields.io/badge/macOS-14%2B-black?logo=apple)](#install)
[![Swift 6](https://img.shields.io/badge/Swift-6-F05138?logo=swift&logoColor=white)](Package.swift)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue)](LICENSE)
[![Built with SwiftTerm](https://img.shields.io/badge/terminal-SwiftTerm-555)](https://github.com/migueldeicaza/SwiftTerm)

[Website](https://fiberevm.github.io/studio/) · [Features](#features) · [Install](#install) · [Shortcuts](#keyboard-shortcuts) · [Studio Cloud](#studio-cloud) · [Studio Chat](#studio-chat) · [Workers](#workers) · [Studio MCP](#studio-mcp) · [How it works](#how-it-works) · [Contributing](#contributing)

<img src="docs/screenshot.png" alt="Studio: a Claude session in the native view, a web panel showing Boat's docs, and a terminal, in split panes" width="900">

</div>

---

## Why Studio?

Running several Claude Code sessions in parallel is powerful but noisy: terminal windows pile up, you forget which
agent is waiting on a permission prompt, and every check-in means scanning tabs and scrolling back to see what
happened. Studio is built around one idea: **you should only look at a session when it needs you.**

- **One window per project.** Open `~/code/api` and `~/code/web` side by side; each window holds that repo's sessions and worktrees.
- **Know who's waiting.** Tabs show a working indicator, a pulsing red dot when Claude is blocked on you, and an unread dot when it finished while you were elsewhere.
- **Jump, don't scan.** <kbd>⌘J</kbd> takes you to the session that has waited longest; press it again for the next one. It's inbox zero for agents.
- **Jump between sessions, open files.** <kbd>⌘K</kbd> searches this project's open sessions and its files; pick a session and it's focused, ready to type, or a file and it opens in a native editor tab (line numbers, current-line highlight, syntax colors from your theme for Swift, TypeScript/JavaScript, Python, Go, Rust, C/C++, Java/Kotlin, Ruby, PHP, shell, SQL, HTML/XML, CSS, Markdown, JSON, YAML, TOML and diffs; auto-indent, Tab / ⇧Tab to indent selected lines, Ln/Col in the status bar, <kbd>⌘S</kbd> to save, <kbd>⌘F</kbd> to find) that reloads live when an agent changes it.
- **Talk without switching.** <kbd>⇧⌘K</kbd> sends a message to any session, or to several at once, without leaving the pane you're in.

## Features

### Sessions
- **Embedded Claude Code** in real terminals ([SwiftTerm](https://github.com/migueldeicaza/SwiftTerm)): it's the real `claude` CLI, so slash commands, hooks, MCP servers and settings all work unchanged.
- **Codex and Antigravity too.** Set **Settings → Agents → Default agent** to *Codex* or *Antigravity* and new sessions (<kbd>⌘N</kbd>, <kbd>⇧⌘K</kbd>, the `new_session` tool) open OpenAI's [Codex CLI](https://github.com/openai/codex) or Google's Antigravity CLI (`agy`) instead, or pick one per tab from <kbd>⌘P</kbd> → *New Claude / Codex / Antigravity Session*. They get the same treatment as Claude Code: titles, status dots and the sidebar, *needs you* on approval prompts, notifications, ⌘J, ⌘K and snippets, ⌘P history, the native view, model and tokens in the status bar, sessions on workers, and restarts that reattach in tmux or resume the exact conversation (`codex resume <id>`, `agy --conversation <id>`). Studio reads their own records: Codex's rollouts in `~/.codex/sessions`, agy's conversation databases in `~/.gemini/antigravity-cli`. Codex gets the Studio MCP and skill on every session; agy has no per-session MCP option, so **Settings → Agents → Antigravity → Install** adds them once as an agy plugin. In the native view, Codex runs each turn with `codex exec --json` in the sandbox you pick (read only, workspace, full access); agy runs its stream-json mode, and when it needs a permission it can't ask for headless, the view shows **Approve**, which restarts it with just that action allowed for the session. Fork is Claude Code and Codex only (agy can't copy a conversation), and agy terminal tabs show the model but not tokens (agy doesn't record them; its native view does).
- **Agents start each other.** Every session has the Studio tools, so Claude Code can open a Codex or Antigravity (Gemini) session beside it, and either of those can open Claude Code: `new_session` with `agent`, then `read_session` for its status and reply and `send_to_session` to follow up. Ask for it in words: *"have Codex review this diff"*, *"get Gemini's take on the schema"*.
- **Agents at a glance.** **Settings → Agents** shows each CLI Studio can run (Claude Code, Codex, Antigravity): its version and path, or *CLI not found* with the install command, and whether it's logged in. *Log In…* opens a terminal tab running its login.
- **Imports what's already running.** Studio reads Claude Code's own session files, so sessions started in other terminals show up too.
- **A worktree per session.** In a git repo, each new session starts in its own `git worktree` (`.claude/worktrees/<name>` on branch `studio/<name>`), so agents working in parallel never edit the same checkout; it still lists under the project. The tab opens at once and shows the worktree being created; the agent starts as soon as it is ready. Each project picks the branch its worktrees start from in **Settings → Sessions → Start branch**: the repo's default branch (origin's HEAD, else `main`/`master`), the branch currently checked out, or any local branch. When a session ends with nothing changed, its worktree and branch are removed; with commits or edits they stay for you to review. On by default; turn it off in **Settings → Sessions**. **Settings → Worktrees** has the switch for this and lists every worktree in your projects with its size on disk, whether it has changes or new commits and which session is using it, and deletes one or cleans up all the untouched ones.
- **Closing a tab never loses a conversation.** It ends the session; <kbd>⌘P</kbd> resumes it any time, right where it left off.
- **Sessions survive restarts.** Every tab runs in a hidden tmux session that Studio only attaches to. Quit or update Studio and Claude keeps working: in-progress turns, shell commands, dev servers and local chains carry on, and the next launch reattaches every tab, with the same layout and the same processes. Without tmux, or with *Settings → Sessions → Keep sessions running* off, Studio resumes conversations with `claude --resume` instead.
- **Plain terminals** with <kbd>⌃`</kbd>, next to your sessions, just like VS Code. Pressed while a cloud sandbox's tab is in front, it opens a shell in that sandbox instead.
- **One + for everything.** The + in the tab bar and sidebar opens a menu of what a new tab can be: a session for each agent CLI you have installed (default first), a terminal, a web browser, or a session on one of your workers, each with its shortcut.
- **Drag and drop** files or images onto a session to paste their paths.

### Productivity features

Everything here is about one thing: spending your attention only where a session needs it.

| | Feature | What it does for you |
|---|---|---|
| ⏭ | **Next up** <kbd>⌘J</kbd> | Jumps to the session that has waited longest for you. Sessions blocked on a permission prompt or question come first, across every project window. Press it again for the next one; you'll see *All caught up* when the queue is empty. |
| 👀 | **Hover peek** | Rest on a tab for half a second to see the session's status, how long it's been in that state, Claude's last message and your last prompt, without switching to it. |
| 🔴 | **Needs-you badge** | A pulsing red dot means Claude is blocked on you (permission, question). A blue dot means it finished while you were looking elsewhere. A walking pane-grid means it's working. Idle sessions stay quiet. |
| 💬 | **Quick prompt** <kbd>⇧⌘K</kbd> | Type a message and send it to any session without leaving the pane you're in. ↑↓ picks the session; the current one is first. |
| 📣 | **Broadcast** | In <kbd>⇧⌘K</kbd>, press <kbd>⇥</kbd> to tick several sessions and send them all the same message (*"rebase on main"*, *"run the tests"*). |
| 🖋 | **Native view** <kbd>⌘/</kbd> | Swap any session from the agent's terminal UI to Studio's own rendering (`claude -p` streaming JSON): a chat in the system font, in a centered column, colored from your theme. Your messages are bubbles on the right; the answers are plain prose on the left with real markdown (headings, lists, tables, code blocks, inline code in the code color); tool calls are rows with an icon, the tool's name and what it ran on (click one for its output), folded into a work log that collapses to *Worked for 14s · 6 steps* once the answer is in. Images (pasted into prompts, or returned by tools like screenshots) show as thumbnails; click one to see it full size, then <kbd>←</kbd> and <kbd>→</kbd> step through the conversation's images. Approvals sit inline with **Decline / Approve**. The prompt bar is a rounded card floating over the bottom of the conversation, with the permission mode (Supervised, Auto-accept edits, Plan, Full access) and model under the text and Send on the right; Send turns into Stop while the agent works. Select part of an answer and a **Comment** button appears over it (right-click offers Comment… and Copy): what you write is kept with the quote in the prompt bar and goes out with your next message. Same conversation, one process, same permission mode as the terminal; remembered per session. To open sessions this way from the start, set **Settings → Appearance → Default view** to *Native view*: new, resumed and forked sessions then open in it (a session you switched with <kbd>⌘/</kbd> stays as you left it; sessions still running in the background reattach in the terminal UI, and Codex forks open there too). |
| 🍴 | **Fork** <kbd>⌘E</kbd> | Copy the current conversation into a new session in a split beside it, then take it a different direction. The original keeps going untouched. Also in the tab right-click menu (right or below). |
| ✨ | **Start from a prompt** | <kbd>⌘↵</kbd> in <kbd>⇧⌘K</kbd> starts a new session with your message already sent. The top of the <kbd>⇧⌘K</kbd> list also has a row for everything a new tab can be: a session for each agent (your text becomes its first message), a terminal (your text is run as a command) and a web browser (your text is the address). |
| 🔔 | **Notifications that matter** | Only while you're in another app, only when a session is blocked on you or finished 30+ seconds of work, never for the one you're watching. Each shows Claude's last words; clicking it opens the session. |
| 🧮 | **Menu bar count** | The macOS menu bar shows how many sessions are working (sparkles) and how many are waiting for you (raised hand): blocked on a question or permission, or finished with work you haven't seen. Click it for the list and pick one to jump to it. Turn it off in **Settings → Appearance**. |
| 🔍 | **Go to anything** <kbd>⌘P</kbd> | Fuzzy-search every running and past session in every project, plus all commands. Picking a session in another project opens that project's window. |
| 🧷 | **Nothing is ever lost** | Closing a tab ends the session, but the conversation is one <kbd>⌘P</kbd> away and resumes where it left off. Right-click → *Close Tab, Keep Session Running* to leave it working in the background. Emptied panes stay put with a quiet *New Session* action. |
| 💾 | **Restarts don't interrupt anything** | Each tab lives in a hidden tmux session, so quitting Studio leaves Claude, its commands and your dev servers running; relaunching reattaches every tab, with the same layout and the same processes. |
| 🌿 | **Context at a glance** | Each session's status bar shows its git branch, model and tokens in/out, and Studio finds the PR it opened, with CI and review state. |
| 📡 | **Running shells and servers** | Dev servers, watchers and long commands an agent started in the background show up in its status bar, each with what it runs and the port it listens on. Click one to open `localhost:<port>` in a split or the browser, copy its command, or stop it. |
| 🗂 | **File tree** | A file tab shows the project's files on its left, like VS Code's Explorer: folders expand in place, the open file is highlighted, and new files appear on their own. Click a file to open it; right-click a folder for **New File…**; drag the edge to resize; the sidebar button in the status bar hides it. The header above the tree names the checkout it shows (its branch) and switches between the project folder and its worktrees, so you can browse what a session changed in its own worktree. Markdown files get a **Preview** button (rendered like on GitHub, images and tables included, following the file as it changes), and images open in a viewer with zoom, fit and a checkerboard behind transparency. **Files** in the + menu (<kbd>⇧⌘E</kbd>, also in <kbd>⌘P</kbd> and <kbd>⇧⌘K</kbd>) opens a tab with just the tree; the file you pick opens in that tab. |
| 🔑 | **Secrets** ([more ↓](#secrets)) | Agents use API keys, tokens and passwords without ever seeing them. A session asks for one by name and you type it into a Studio panel; commands get it as an environment variable and Studio scrubs it from their output, so it never lands in a conversation or transcript. Each secret can expire. |
| 🌐 | **Web panels** | Open a page in a tab or split, right next to your sessions: a dev server, a PR, docs. Back, forward, reload, an editable address bar, and Open in browser; web tabs come back after a restart. Agents open them with `open_url` and drive them like a person: read the page and its numbered elements, click, type and submit, wait, go back, screenshot, or run JavaScript (`web_*` tools). From ⌘P → *Web: Open URL…*. |
| 🖼 | **Drop to paste** | Drag files or screenshots onto a session to paste their paths into the prompt. |
| ☁️ | **Studio Cloud** ([more ↓](#studio-cloud)) | Press <kbd>⌘I</kbd> in a session and it moves to a cloud sandbox: the repository is synced (uncommitted and untracked files included), the conversation goes with it, and Claude carries on there, in your own E2B, Daytona or Boat account. It keeps working when your Mac sleeps. Open it in a tab, or in the browser from the dashboard. |
| 🤖 | **Agents drive the editor** | Through the Studio MCP, Claude can open splits, start helper sessions, run commands in a terminal next to it, and rearrange your layout. |

### Workspace
- **Split panes** with drag-to-snap: drop a tab on any edge of a pane to split it, or right-click for Split Right / Left / Up / Down. A pane closes by itself when its last tab does (Settings → Sessions turns that off).
- **Command palette** (<kbd>⌘P</kbd> / <kbd>⇧⌘P</kbd>): fuzzy-search running and past sessions in every project, plus every command.
- **Themes** with live preview: Clear Dark, Dark Modern, Dark+, Light+, Monokai, Solarized Dark, One Dark Pro, GitHub Dark, Dracula.
- **Status bar per session:** git branch, model, tokens in/out, and the shells and servers the agent has running (with their ports).
- **PR detection:** finds the PR each session opened (or its branch's PR) through the `gh` CLI, with state, CI checks and review status.

### Built for agents, too
- **Studio MCP:** every session Studio starts can drive the editor itself: open splits, start sessions, run commands in terminals, rearrange the layout, change themes. [See the tools ↓](#studio-mcp)

## Studio Cloud

A session doesn't have to run on your Mac. Studio Cloud moves it to a **sandbox**: a cloud machine with Claude Code running in it, in your own provider account, that you attach to like any other session.

### Why

- **Sessions outlive your laptop.** Close the lid and Claude keeps working. A sandbox stops by itself when it has been idle for a while (an hour unless you change it) and resumes where it was.
- **It is still your session.** ⌘I takes the repository as it is right now, uncommitted and untracked files included, and the conversation so far. Claude resumes mid-thought on the other side.
- **Parallel work doesn't collide.** Each sandbox is its own machine: no fights over port 3000, no shared `node_modules`.
- **Risky work stays contained.** Unknown dependencies and generated scripts run on a disposable machine, not on the one holding your keys.
- **Your account, your bill.** Sandboxes are created with your own provider API key, in your own account.

### How it works

1. Sign in: **Settings → Account → Sign In…** (it opens your browser).
2. In the dashboard, [app.getstudio.dev](https://app.getstudio.dev), connect a provider with its API key under **Settings → Providers**. Optionally set up a network (below) and link your Claude account, so sandboxes start with Claude signed in as you.
3. In a Claude session inside a git repository, press **<kbd>⌘I</kbd>** (Session → Send Session to the Cloud). Studio asks which MCP servers to take along, creates a sandbox (or reuses the one this repository went to last time), syncs the repository, moves the conversation, and the tab becomes a terminal on the sandbox's Claude. The pane shows each step as it happens.

The dashboard's **Conversations** page lists every conversation, each marked **Cloud** or **Local**: the ones saved from your Macs, and the ones you sent to a sandbox with ⌘I (its New sandbox button points you to ⌘I). A cloud one shows its provider, machine size and state, start, stop and delete, and a terminal in the browser next to the conversation, which is kept after the sandbox stops or is deleted. **Usage** shows sandbox-hours per day and provider.

Studio does this itself, talking to Studio's server as your account. A session you sent stays in its project's sidebar as "Cloud · name": click it to open it in a tab again, and ⌘K lists every sandbox in your account. <kbd>⌃`</kbd> in a sandbox's tab opens a shell in the sandbox (a new one each time; `exit` closes the tab). Sandboxes are stopped and deleted in the [dashboard](https://app.getstudio.dev).

### Providers

| Provider | Status | Notes |
|---|---|---|
| [E2B](https://e2b.dev) | ✅ Works | MicroVMs that start in about a second and pause when idle. |
| [Daytona](https://daytona.io) | ⚠️ Needs open network access | Sandboxes have to reach Studio's server. Daytona's lower tiers only allow a list of well-known hosts, and Studio says so when that is why a sandbox can't start. |
| <a href="https://boat.dev"><picture><source media="(prefers-color-scheme: dark)" srcset="docs/providers/boat-dark.svg"><img src="docs/providers/boat-light.svg" alt="Boat" height="20"></picture></a> | 🧪 Not yet tested end to end | Persistent Ubuntu VMs with root. |
| [Modal](https://modal.com) | Planned | You can store a key; sandboxes can't start there yet. |

### Network

A network integration is applied to every sandbox you start, before Claude runs in it. If the network can't be joined, the sandbox doesn't start. The first is **Cloudflare Zero Trust**: the sandbox enrols in your organization as a device (the WARP client, with a service token), so it reaches your private apps and networks. It has not been run against a real organization yet.

Sandboxes used to be a local feature (`sandbox_*` tools driving the `boat` and `aws` CLIs from the app). Those are gone: the cloud does it now.

## Studio Chat

One chat room that everyone using Studio is in, as a tab next to your sessions.

- **It's a tab.** **+ → Global Chat** (<kbd>⌃⌘G</kbd>, or *Chat: Open Global Chat* in the command palette) opens one. Open as many as you like, and split or drag them like any other tab; they come back with your layout. The first time you run Studio, one opens by itself on the right.
- **Channels.** The room has a few channels: `#general`, `#help`, `#showcase` and `#random`. They're along the top of the tab, and each chat tab shows one (its title is the channel's name), so you can keep two side by side.
- **Day by day.** A divider marks where each day starts: *Today*, *Yesterday*, the weekday for the last week, then the date.
- **What's new.** A red dot on a chat tab's icon means someone said something you haven't seen, in any channel; a red dot beside a channel's name says which. A channel counts as seen while a chat tab shows it in the window in front. A line that names you (`ada` or `@ada`) has a mark down its left edge.
- **Notifications.** While Studio isn't the app in front, new lines show as macOS notifications ("bob in #help"); click one to open that channel. Settings → Appearance → Chat notifications: every message, only when you're mentioned, or off. Notifications come only while a chat tab is open, since that's when Studio is connected.
- **Anyone can read, signing in lets you talk.** Without an account you see the room and how many people are online. Sign in with a Studio account (the button in the tab, or Settings → Account) and you talk under your first name, lowercased. Your email is never shown; two people with the same name get different colors.
- **Like a terminal.** One line per message, up to 280 characters, in the theme's monospaced look: `14:02 ada: message`. `*bold*` and `_underline_` are drawn and nothing else is: no links, no images, nothing to click. A message with a link in it isn't sent.
- **Moderated.** Every message is read by a moderator ([TypeSafe AI](https://typesafe.ai)) on Studio's server before anyone sees it. Harassment, sexual content, spam and private information (keys, addresses, phone numbers) are turned away, and you're told why. If a message can't be checked, it isn't sent.
- **Online.** The tab's status bar shows how many people have the chat open: signed-in people, plus connections that aren't signed in.
- **What it sends.** While a chat tab is open, Studio holds a connection to Studio's server, and sends what you type there. Nothing about your sessions, projects or files goes with it. Close the last chat tab and the connection closes.

## Secrets

Coding agents need credentials, and pasting one into a chat puts it in the transcript (and in everything the transcript is sent to) for good. Studio's secrets keep the value out of the conversation entirely:

- **Asking.** The agent calls `secret_request` with a name (`STRIPE_API_KEY`) and a reason. Studio shows you a panel in the session's window; you type the value and pick an expiry (never, 1 hour, 1 day, 7, 30 or 90 days). The agent is told "saved" or "declined", nothing else. You can also add secrets yourself in **Settings → Secrets**.
- **Using.** The agent calls `secret_run` with a command and the names it needs. Studio runs the command with those secrets in its environment (`$STRIPE_API_KEY`) and returns the output with every stored secret scrubbed (`[secret STRIPE_API_KEY]`): the value itself and its base64, hex, URL-encoded and JSON-escaped forms, and each long line of a multi-line value.
- **Capturing.** `secret_capture` runs a command and stores what it prints as a new secret, returning only its length, for tokens a command generates or fetches (`gh auth token`, `openssl rand -hex 32`).
- **Expiry.** An expired secret is deleted, value included. Settings → Secrets lists each secret's name, purpose, expiry, last use and who added it, and deletes or re-times it. Values are never displayed.

Values are kept in your login keychain (a build from source, which isn't signed by a team, keeps them in a `0600` file in Studio's Application Support folder instead). They never pass through the MCP connection, tool arguments, process arguments or Studio's own logs.

**What this does not do:** it is not a sandbox. A command the agent writes runs with the secret and could send it elsewhere, write it to a file, or print it in a form the scrubber doesn't recognise (reversed, split, encrypted). Secrets protect against values ending up in transcripts by accident, which is how they usually leak; give an agent only the secrets you'd let its commands use.

## Workers

Run sessions on your other machines. A **worker** is any Linux (or macOS) box you keep on, typically a beefy desktop or a server on your VPN, running the small `studio-worker` CLI. Once it's paired, Studio can start Claude Code, Codex or Antigravity sessions there and show them in tabs like local ones, and the AIs in your Studio sessions can hand work to sub-agents on it.

- **Sessions live on the worker**, in tmux, so they keep running when your laptop sleeps, Studio quits or the network drops. A worker tab reconnects by itself and says so when the session has really ended.
- **Status like local tabs:** working, idle, *needs you*, titles and last replies (read from Claude Code's own session files on the worker).
- **Delegation:** Studio's MCP gives every session `list_workers`, `worker_start_session`, `worker_session`, `worker_send`, `worker_stop_session` and `worker_list_dirs`, and the Studio skill tells it when to delegate and how to write a self-contained task, follow up and report back. A sub-agent it starts opens in a tab beside it, so you can watch.

### Set up a worker

On the machine, as the user whose `claude` / `codex` / `agy` logins you want to use:

```bash
# 1. install studio-worker (Linux or macOS, amd64 or arm64) into ~/.local/bin
curl -fsSL https://raw.githubusercontent.com/fiberevm/studio/main/install-worker.sh | sh

# 2. it needs tmux and at least one agent CLI, logged in
sudo apt install tmux            # or dnf / pacman / brew
claude auth status               # or: codex login status

# 3. run it in the background (systemd user service) and print the pairing link
studio-worker install-service
sudo loginctl enable-linger $USER   # keep it running while you're logged out
#    …or in the foreground:  studio-worker serve
```

It prints a link like `studio://worker?url=http://100.101.102.103:7420&token=…&name=devbox`. In Studio, open **Settings → Workers**, paste it, and click **Add Worker**. Then start a session from <kbd>⌘P</kbd> → *Worker: New Session on devbox*, or just ask a session to hand something to it.

`studio-worker pair` prints the link again; `studio-worker rotate-token` replaces the token (pair again afterwards). Settings → Workers also sets the folder new sessions start in.

### Networking

The worker listens on port 7420 and Studio talks to it directly, so the Mac must be able to reach it. It's meant for a private network:

- **Tailscale:** put both machines on the same tailnet. `studio-worker` puts the machine's MagicDNS name (or its `100.x` address) in the link automatically. If you use ACLs, allow your Mac to reach the worker on `tcp:7420`.
- **Cloudflare Zero Trust:** run `cloudflared` on the worker's network with a private network route for it, connect the Mac with the WARP client, and pair with the address the Mac reaches it on: `studio-worker pair --host 10.0.0.12`.
- **LAN:** works as is; `--host` picks the address if it guessed the wrong one.

**Security:** every request needs the worker's token (a random 192-bit secret, kept in `~/.config/studio-worker/` on the worker and in a `0600` file in Studio's Application Support on the Mac). Traffic is plain HTTP and WebSocket, so the VPN is what encrypts it: don't expose port 7420 to the internet. Anyone with the token can run commands as that user on the worker, so treat the pairing link like an SSH key.

## Install

**Download:** grab `Studio-arm64.dmg` (Apple silicon, M1 and later) or `Studio-x86_64.dmg` (Intel) from the [latest release](https://github.com/fiberevm/studio/releases/latest), open it and drag Studio into Applications. Each build holds only its own Mac's code, so it's about half the download of a universal app; each updates itself to the next release's build for the same Mac. Releases up to 0.0.14 have one universal `Studio.dmg` (and before 0.0.5 only `Studio.zip`: unzip it and move Studio to Applications). Release builds are signed with a Developer ID and notarized by Apple.

**Updates:** a downloaded Studio keeps itself up to date. About once a day it checks the latest release, downloads a new version in the background, verifies its signature and installs it when you quit. Once it's downloaded, an **Update to x.y.z** pill appears in the title bar: click it to restart into the new version right away (sessions keep running in tmux), see what's new, or put it off. *Studio → Check for Updates…* checks right away, and Settings → About turns automatic updates off. Releases up to 0.0.6 have no updater: download the latest `Studio.dmg` once. A build from source never updates itself. **Settings → Updates** lists every release with its notes, checks for a new one (Studio → Check for Updates… opens a window with the download's progress and Install Now), and installs any earlier version to go back to (signature checked, sessions keep running; automatic updates turn off so it stays there).

**Telemetry (opt-in):** Studio sends no usage data unless you turn telemetry on. The welcome window's last page asks, with the switch off; you can change it any time in Settings → Telemetry. If you turn it on, Studio sends anonymous usage events to PostHog: a random install id, the app and macOS versions, when Studio opens, when a session opens (which agent, and whether it is new, resumed, forked or reopened at launch), and how many tokens Studio's sessions sent and received, summed per agent every 5 minutes (`tokens_processed`). Never prompts, code, output, secrets, file, project or branch names, paths, or IP-based location.

**Saved conversations:** while you are signed in to a Studio account, Studio keeps a copy of the Claude Code and Codex conversations you open in it in your account, so you can read them on your other devices. What is saved is the whole conversation (your prompts, the answers, the commands that ran and their output), sent as it grows, encrypted on Studio's server and kept for your account only, not for a team you are in. It is on from the moment you sign in: **Settings → Account → Save conversations** turns it off, and **Delete Saved Conversations…** removes every copy. Not saved: Antigravity conversations, sessions on workers and in cloud sandboxes, subagents' side conversations, and any single transcript line over 12 MB (a pasted image, say). Signed out, nothing leaves your Mac.

**Build from source** — requirements: **macOS 14+**, **Xcode 16+ / Swift 6 toolchain**, and [Claude Code](https://docs.claude.com/en/docs/claude-code) (or [Codex](https://github.com/openai/codex), or Antigravity's `agy`) installed and logged in. Recommended: [tmux](https://github.com/tmux/tmux) (`brew install tmux`) so sessions survive Studio restarts. Optional: the [`gh` CLI](https://cli.github.com) for PR detection, and the [`boat` CLI](https://boat.dev) for sandboxes.

```bash
git clone https://github.com/fiberevm/studio.git
cd studio
./build-app.sh --open      # builds build/Studio.app (release) and launches it
```

Copy `build/Studio.app` to `/Applications` if you like. It's signed ad hoc for local use.

Launch options:

```bash
open build/Studio.app --args --new ~/code/my-project      # open a project with a new session
open build/Studio.app --args --resume <session-id>        # resume a specific session
```

## Keyboard shortcuts

| Keys | Action |
|---|---|
| <kbd>⌘P</kbd> | Go to session: search running and past sessions in every project (type `>` for commands) |
| <kbd>⇧⌘P</kbd> | Command palette, including Color Theme |
| <kbd>⌘J</kbd> | Next up: the session that has waited longest for you |
| <kbd>⌘K</kbd> | Switch to an open session or open a file in this project |
| <kbd>⌘S</kbd> | Save the open file |
| <kbd>⌘F</kbd> / <kbd>⌥⌘F</kbd> | Find / find and replace in the open file (<kbd>⌘G</kbd> / <kbd>⇧⌘G</kbd> for the next / previous match) |
| <kbd>⇧⌘K</kbd> | Quick prompt: message any session (or several) without switching |
| <kbd>⌘E</kbd> | Fork the current session into a new pane to the right |
| <kbd>⌘/</kbd> | Toggle native view (Studio renders the session) / terminal view |
| <kbd>⌘N</kbd> | New tab with a session (Claude Code, Codex or Antigravity, per Settings) in this project |
| <kbd>⌘T</kbd> | New tab: the same session by default, or what Settings → General → ⌘T opens says (an agent, Terminal, Web Browser, Files or Global Chat) |
| <kbd>⌃⌘1</kbd> / <kbd>⌃⌘2</kbd> / <kbd>⌃⌘3</kbd> | New Claude Code / Codex / Antigravity session, whatever the default |
| <kbd>⌃`</kbd> | New terminal tab (in the sandbox, from a cloud tab) |
| <kbd>⇧⌘B</kbd> | New web browser tab |
| <kbd>⇧⌘E</kbd> | New Files tab (the project's file tree) |
| <kbd>⇧⌘N</kbd> | Open another project window |
| <kbd>⇧⌘[</kbd> / <kbd>⇧⌘]</kbd> | Previous / next tab, like a browser |
| <kbd>⌘1</kbd>…<kbd>⌘9</kbd> | Jump to tab (picking a session anywhere puts the cursor in its input) |
| <kbd>⌘W</kbd> | Close tab and end its session (resume it any time from <kbd>⌘P</kbd>); in an empty pane, close the pane |
| <kbd>⇧⌘W</kbd> | Close window |
| <kbd>⌘,</kbd> | Settings: appearance (themes, text size, sidebar), agents (default CLI; each one's version and login, with *Log In…*), sessions, worktrees, secrets, your account |
| <kbd>⌘B</kbd> | Toggle the session sidebar |
| <kbd>⌃⌘G</kbd> | New Global Chat tab |
| <kbd>⌘+</kbd> / <kbd>⌘−</kbd> / <kbd>⌘0</kbd> | Text size |

## Studio MCP

Every Claude session Studio starts or resumes is launched with an MCP server, `studio-mcp`, that talks to the app.
That lets the agent in any pane drive the editor. For example: *"split a terminal to the right and run the test
watcher"*, or *"lay these out as a 2×2 grid"*.

| Area | Tools |
|---|---|
| Inspect | `get_state`, `list_themes` |
| Workers | `list_workers`, `worker_start_session` (worker, prompt, folder, agent, open, split), `worker_session` (status, last reply, screen), `worker_send`, `worker_stop_session`, `worker_list_dirs` |
| Sessions, terminals & web | `new_session` (prompt, split, folder, agent: claude / codex / agy), `read_session` (status and last reply of another session), `open_url`, `web_read` / `web_click` / `web_type` / `web_wait` / `web_nav` / `web_screenshot` / `web_eval` (drive a web panel), `fork_session`, `set_view` (native / terminal), `new_terminal` (command, split), `run_in_terminal`, `send_to_session`, `open_file` (show the user a file in the editor, optionally at a line) |
| Tabs | `split_tab`, `move_tab`, `focus_tab`, `close_tab`, `reorder_tab` |
| Layout | `set_layout` (single / columns / rows / grid), `resize_pane`, `set_split_sizes`, `equalize_layout`, `merge_pane`, `focus_pane`, `set_sidebar` |
| Secrets | `secret_list`, `secret_request` (name, reason, expires_in: the user types the value), `secret_run` (command, secrets: runs with them in the environment, output scrubbed), `secret_capture` (name, command: stores what a command prints) |
| Appearance & navigation | `set_theme`, `set_font_size`, `open_palette`, `open_project` |

**Always current:** sessions outlive Studio restarts, so when Studio is updated each session's `studio-mcp` swaps in the new build in place and tells Claude its tool list changed. New tools show up in sessions that are already running.

**Skills:** every session Studio starts also loads Studio's own plugin (`--plugin-dir`), with three short skills: `studio:studio` (driving the editor), `studio:cloud` (cloud sandboxes and ⌘I) and `studio:secrets` (credentials by name, never by value). They're in `Resources/StudioPlugin/`.

**Security:** the control server listens on `127.0.0.1` only and requires a random token stored in a `0600` file
(`~/Library/Application Support/Studio/control-<bundle-id>.json`). `run_in_terminal` only works on plain terminal tabs.
Each session gets `STUDIO_TAB`, so the agent knows which tab is its own.

## How it works

```
┌──────────────────────────── Studio.app (SwiftUI + AppKit) ────────────────────────────┐
│  ProjectModel (one per window)  ── tabs, split tree, focus, saved layout               │
│  SessionStore (shared)          ── sessions, live status, transcripts, PRs, attention  │
│  TerminalSession                ── SwiftTerm view running `claude` / your shell         │
│  StudioControl                  ── localhost JSON control server  ◄──┐                 │
└──────────────────────────────────────────────────────────────────────┼─────────────────┘
        reads ▲                                                         │ JSON lines + token
              │                                                         │
  ~/.claude/sessions/<pid>.json   (live status: busy / idle / waiting)  │
  ~/.claude/projects/**/<id>.jsonl (titles, prompts, replies, tokens)   │
                                                                        │
  claude --resume … --mcp-config studio.json  ──►  studio-mcp (stdio MCP server) ──┘
```

- **No API keys, no proxy.** Studio runs the `claude` binary you already use, in a real PTY, with your login shell's environment (read once when Studio starts; restart Studio after changing your shell rc files).
- **Read-only on Claude's data.** Session status and transcripts are read from `~/.claude`; Studio never writes there.
- **State** (open tabs, layouts, theme) lives in the app's `UserDefaults`.

### Project layout

```
Sources/Studio/          the app
  StudioApp.swift          scenes, menus and shortcuts
  ProjectModel.swift       per-window tabs, splits, focus, layout persistence
  SessionStore.swift       shared session state, live status, notifications, next up
  Views.swift              window, tab strip, panes, peek card, status bar
  MenuBarStatus.swift      the menu bar item: sessions working and waiting for you, and its menu
  CommandPalette.swift     ⌘P / ⇧⌘P
  QuickPrompt.swift        ⇧⌘K: message a session, several at once, or start something new
  Onboarding.swift         the welcome window (first launch, Help → Welcome to Studio)
  FileViewer.swift         ⌘K file search and the editor tab (gutter, current line, indent)
  FileTree.swift           the file tree on the left of a file tab (lazy folders, file-type marks, reveal the open file)
  FilePreview.swift        the Markdown preview (a web view, marked) and the image viewer
  Syntax.swift             per-language tokenizer and per-theme syntax colors
  Worktrees.swift          a git worktree per new session, per-project start branch, listing and deleting worktrees
  WorktreeSettings.swift   Settings → Worktrees: every worktree, its size, changes and the sessions in it
  StudioControl.swift      control server behind the MCP tools
  TranscriptScanner.swift  reads titles, prompts and replies from transcripts
  Codex.swift              the same for Codex: reads ~/.codex rollouts (status, titles, tokens), spots approval prompts
  Agy.swift                the same for Antigravity: reads agy's conversation databases (status, approvals) and prompt history
  AgentCheck.swift         Settings → Agents: is each CLI installed and logged in
  Workers.swift            paired workers: pairing, tokens, status polling, their API
  BackgroundTasks.swift    the shells and servers each agent has running (process table, listening ports) and their status-bar chips
  Secrets.swift            secrets: the store (keychain), scrubbing command output, the request panel, Settings → Secrets
  Account.swift            the Studio account: browser sign-in (WorkOS, through studio-server), its tokens, Settings → Account (and the link to the Studio Cloud dashboard)
  ConversationSync.swift   saving conversations to the account: the Settings → Account switch, when anything is sent at all
  ConversationUpload.swift …and the sending: each transcript to studio-server as it grows, in pieces of whole lines
  UpdatesSettings.swift    Settings → Updates: releases and their notes, installing another version
  GlobalChat.swift         the global chat: its connection to studio-server (/v1/chat), *bold* and _underline_, the chat tab
  Telemetry.swift          anonymous usage events (opt-in: welcome window or Settings → Telemetry)
  Updater.swift            in-app updates (Sparkle): background check, the title bar nudge, Check for Updates…, the Settings → About switch
Sources/StudioMCP/       the stdio MCP server bundled next to the app
Sources/StudioAttach/    studio-attach: a worker tab's terminal (WebSocket ⇄ pty, reconnects on its own)
worker/                  studio-worker (Go): the CLI that makes a machine a worker (tmux sessions + HTTP/WebSocket API)
install-worker.sh        installs studio-worker from the latest release
Resources/               app icon (SVG source + generated .icns), the Markdown preview's renderer (Preview/marked.min.js, MIT)
scripts/make-icon.sh     regenerates AppIcon.icns from AppIcon.svg
scripts/make-appcast.sh  writes a release's update feed (appcast.xml), signed with the update key
website/                 the download site, after Apple's product pages: one static page (hero with the screenshot in assets/studio.png, highlight tiles, the agents, features, Workers and Sandboxes, download for Apple silicon or Intel); designed on the Doop canvas "Studio · Landing page" (one self-contained index.html, the app's real theme colours and sizes; #step-N links to a step)
wrangler.jsonc           serves website/ at getstudio.dev (a Cloudflare static-assets Worker): npx wrangler deploy
```

## Roadmap

- [ ] Changes pane: a live git diff of what the session is editing
- [ ] Worktree-per-session with one click
- [ ] Search across every transcript
- [ ] Usage and cost overview per session and project

## Releasing

Push a version tag and GitHub Actions ([`.github/workflows/release.yml`](.github/workflows/release.yml)) builds Studio.app twice, for Apple silicon and for Intel (`ARCH=arm64` / `ARCH=x86_64 ./build-app.sh`: one architecture each, Sparkle thinned to match, binaries stripped with their debug info kept in `Studio.dSYM` beside the app), signs each with your Developer ID (hardened runtime), notarizes and staples it, and publishes `Studio-arm64.dmg` and `Studio-x86_64.dmg` (the drag-to-Applications installer, laid out by `scripts/make-dmg.sh`) and the matching `Studio-<arch>.zip` to a GitHub release, along with `studio-worker` for Linux and macOS (amd64 and arm64):

```bash
git tag v0.2.0 && git push origin v0.2.0
```

It needs repository secrets: `MACOS_CERT_P12` (base64 of a *Developer ID Application* .p12) and `MACOS_CERT_PASSWORD` for signing, and for notarization either an App Store Connect API key (`NOTARY_KEY_P8`, base64 of the .p8, `NOTARY_KEY_ID`, `NOTARY_ISSUER_ID`) or an Apple ID (`NOTARY_APPLE_ID`, `NOTARY_PASSWORD`, an app-specific password, and `NOTARY_TEAM_ID`). Without them it publishes an ad hoc–signed build. Locally, per architecture: `SIGN_IDENTITY="Developer ID Application: …" ARCH=arm64 VERSION=0.2.0 APP=build/release/arm64/Studio.app ./build-app.sh`, then `scripts/notarize.sh build/release/arm64/Studio.app build/release/Studio-arm64.zip`; for the installer, `scripts/make-dmg.sh build/release/arm64/Studio.app build/release/Studio-arm64.dmg` (needs `pipx install dmgbuild`) and `scripts/notarize.sh build/release/Studio-arm64.dmg`.

**Updates reach users on their own.** With the `SPARKLE_PRIVATE_KEY` secret set, the same workflow builds the release with the update feed turned on and publishes `appcast.xml` next to the zips: one item per build, the Apple silicon one marked `sparkle:hardwareRequirements` arm64 so Intel Macs skip it. Installed copies poll `releases/latest/download/appcast.xml` ([Sparkle](https://sparkle-project.org)) and install the new version, so pushing a tag is all it takes. Notes:

- The update key is an EdDSA key pair. The private half lives in the maintainer's login keychain (made with Sparkle's `generate_keys`, in `.build/artifacts/sparkle/Sparkle/bin/` after `swift package resolve`) and in the secret: `generate_keys -x key.txt && gh secret set SPARKLE_PRIVATE_KEY < key.txt && rm key.txt`. The public half is `SPARKLE_PUBLIC_KEY` in the workflow. Installed copies only accept updates signed with that key, so keep a backup of it: with the key lost, users have to download the next version by hand.
- Sparkle compares `CFBundleVersion`, which the workflow sets from its run number: 2×run for Intel and 2×run+1 for Apple silicon. Sparkle can only mark an item as needing arm64 (there's no Intel-only mark), so Apple silicon Macs are offered both builds and must see theirs as the newer one; Intel Macs only see theirs. Every release must come from this workflow (or use higher `BUILD_NUMBER`s, keeping Apple silicon's above Intel's).
- Copies from releases up to 0.0.14 are universal and read the same feed, so each moves to its Mac's own build on its next update.
- Only the release marked *latest* is offered: drafts and pre-releases aren't.
- Without the secret, the release is published as before and that build doesn't update itself.

**Release notes are required:** write `docs/releases/<version>.md` before tagging. The workflow fails without it, and the notes appear on the GitHub release and in Settings → Updates.

## Contributing

Issues and pull requests are welcome. To hack on Studio:

```bash
swift build                 # debug build
./build-app.sh              # release .app bundle in build/
STUDIO_DEBUG_LOG=/tmp/studio.log open build/Studio.app   # trace PR lookups and palette actions
```

Keep the UI flat and quiet (straight lines, no shadows on chrome, VS Code-like density), and keep Claude Code itself
unmodified: Studio should work with whatever version of `claude` is on your PATH.

## License

[MIT](LICENSE)

<sub>Studio is an independent project and is not affiliated with or endorsed by Anthropic. Claude and Claude Code are trademarks of Anthropic.</sub>
