# Coding agents

Windwake can be the hands of a coding agent on your Mac. It speaks the [Model Context Protocol](https://modelcontextprotocol.io) over standard input and output, so any program that can start an MCP server can use it.

## Turn it on

1. Settings → Permissions → **Let coding agents use this Mac**. It is off by default.
2. Run the command for your program once. The page has it ready to copy, with the right path:

```sh
claude mcp add --scope user windwake -- "/Applications/Windwake.app/Contents/MacOS/Openfall" --mcp
codex mcp add windwake -- "/Applications/Windwake.app/Contents/MacOS/Openfall" --mcp
```

## What it can do

| Tool | |
| --- | --- |
| `look` | Shows the app as text. Every control has a number. The first one says in `goal` what it is for, and you read that. |
| `act` | Does up to eight steps on that `screen` and shows the one after them: `open`, `url`, `search`, `click`, `type`, `press`, `scroll`, `find`, `wait`. Names can stand in for numbers of things that only appear later. |
| `done` | Ends the work, so that Windwake is free again. |

An `act` for a screen that is no longer there is refused and answered with the one that is. A call that waits for you comes back after 50 seconds and says what it waits for; `look` goes on waiting.

## What it cannot do

- Nothing happens before you let the program in. That holds for the running program, not for its name, and ends when it does.
- You are asked once for each app and once for the browser, for as long as the program runs.
- Paying, sending, deleting, installing and the like always ask. What you allowed Windwake for good does not count for other programs, and neither does what the program says its goal is.
- Terminals, password managers, password fields, System Settings and Windwake itself are off limits.
- It cannot save requests, watch windows, draw on your screen or start tasks in the background.
- You go first: while you talk to Windwake no program can begin, `Esc` ends what one is doing, and touching the mouse makes it wait.

## How it works

`Openfall --mcp` is a small program without a window (about 15 ms to start, 3.5 MB). It passes calls on to the app through a socket in `~/Library/Application Support/app.openfall.desktop/` that only your own user account can open; nothing listens on the network. The app checks that its own program is at the other end, and which program started that one. From there each step takes the way of any other task: the same reader, the same `AgentPolicy`, the same questions.

`Openfall --door-check` (debug builds) runs all of this with a made-up agent and a made-up app.
