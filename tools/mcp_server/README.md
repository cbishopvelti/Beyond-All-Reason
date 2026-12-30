# BAR MCP server

Lets LLMs play in a Beyond All Reason match, each with its own team. It is the server half of the
[MCP bridge](../../modules/mcp_bridge/README.md), which describes the game half and the protocol between them.

## Setup

You need [uv](https://docs.astral.sh/uv/), this repository as your game (`BAR.sdd`), and an MCP client. The client starts
the server. For Claude Code:

```sh
claude mcp add beyond-all-reason -- uv run --directory /path/to/BAR.sdd/tools/mcp_server bar-mcp
```

For a client with a JSON configuration:

```json
{
  "mcpServers": {
    "beyond-all-reason": {
      "command": "uv",
      "args": ["run", "--directory", "/path/to/BAR.sdd/tools/mcp_server", "bar-mcp"]
    }
  }
}
```

The game shows both with your own path filled in, ready to copy: open "Connect an AI" in its "AI players" panel, or with the
[lobby add-on](#lobby-add-on) the cog beside "AI over MCP" in the lobby's Choose AI window.

### Claude Desktop

In Claude's Settings, open the Developer tab and press Edit Config. Put the JSON above into the file, with `"--chats"` after
`"bar-mcp"` in `args`, and quit and reopen Claude Desktop. It starts the server itself.

`--chats` is for clients whose chats share one server. A chat enters the game when you ask it to play, under a name of its
own, and gets a team of its own. Ask one to help you, and it plays your team together with you. A chat leaves the game
when you tell it to, or after 30 minutes without a tool call.

A chat is one player. The server cannot see which chat a call comes from, so it tells each chat to join once only, and
a chat that wants another name replaces its first one.

A web address does not work there, because Claude Desktop reaches those from Anthropic's servers, not from your computer.
If it cannot find `uv`, give the full path to it as the `command`.

### A match

The game listens in every match without other players. Start one in one of two ways:

- **An LLM plays a team of its own.** In the lobby, press Add AI on that team and pick the LLM's session by name, which
  needs the [lobby add-on](#lobby-add-on). Without the add-on, pick `Inactive AI`. You play another team, or spectate.
- **An LLM plays your team.** Add neither.

Ask the LLM to play. The game and the server may start in either order, and the server connects again when the game
restarts.

### Lobby add-on

The lobby is a program of its own, so the add-on is installed into its folder. Close the lobby, and run:

```sh
uv run --directory /path/to/BAR.sdd/tools/mcp_server bar-mcp --install-lobby
```

This finds the BAR data folder, the one that holds `games` and `LuaMenu`, when the repository is its `games/BAR.sdd`. Else
give the folder at the end of the command. It copies five files into `LuaMenu`, and turns on `loadLocalWidgets` in
`LuaMenu/Config/IGL_data.lua`, which lets the lobby load every widget in `LuaMenu/Widgets`. Run it again after updating
the repository. To remove the add-on, delete `LuaMenu/Widgets/gui_mcp_ai_list.lua` and `LuaMenu/mcp_bridge`.

In a skirmish, the Choose AI window then lists every session that is connected, and the match gives each its team. "AI
over MCP" is for a session that you open later. A session you picked and then restarted counts as a new one, so give
it its team in the MCP panel.

"AI help" on your own row picks the session that plays your team together with you: one of those connected, nobody, or
whoever asks for it first. An AI has one place at most, so a session that helps you cannot also play a team of its own.

A session is told as soon as you pick it, move it or remove it. It hears that while it waits in `wait_for_update`, or else
with its next tool call. So ask it to join and wait for the match before you pick it.

### Several AIs at once

Every session of Claude Code starts its own server, and plays one team. In Claude Desktop, every chat plays one. So for two LLMs, open two sessions, of the same
client or of different ones, and add a team for each in the lobby. All of them connect to the one game, with no further
setup.

A session that you did not pick by name gets a free team as it connects. The MCP panel in the game shows who plays what,
and lets you change it. The LLM is told its team when it gets one, and again when that changes.

The lobby and the panel list a session under its client's name, such as `claude-code`. To choose the name, add `--name` to the end of
the command:

```sh
claude mcp add beyond-all-reason -- uv run --directory /path/to/BAR.sdd/tools/mcp_server bar-mcp --name red
```

### Port

The game listens on `127.0.0.1:51235`. To use another port, set `MCPBridgePort` in the game and `BAR_MCP_PORT` for every
server.

## Tools

There is one tool for each method in the [bridge README](../../modules/mcp_bridge/README.md#methods), with the same name
and parameters. The result of `give_orders` counts the orders that went through as `done`, and lists only the `others`, with
their position in the call. When a call fails, the LLM gets the reason as the tool's result.

## Updates

The game sends an update on a schedule and when something important happens; `set_updates` changes both. Updates that
arrive while the LLM is busy are merged into one, with the newest summary and all events. Past 1000 events, the oldest
are dropped and counted in `dropped_events`. When the LLM's team changes, updates about the earlier team are dropped.

An LLM reads its whole chat again at each step, so the server shortens updates. The first one has the whole `summary`.
Later ones have `changes`: what differs from the update before, with the new count of each unit type whose count changed.
`time`, `metal` and `energy` always come; an unchanged `storage`, and an `expense` equal to `pull`, are left out.
Events of one type within 1000 elmos become one, with `units` in place of the single names and IDs: counts for
`unit_destroyed`, `enemy_spotted` and `enemy_destroyed`, unit IDs for `unit_finished` and `unit_idle`, and names plus
`hits` for `under_attack`.

| Mode | How the LLM gets updates | Works in |
| --- | --- | --- |
| Default | It calls `wait_for_update`, which returns when there is an update, or after `timeout_seconds` (default 50, at most 120) | Any MCP client |
| `--channel` | The server pushes them into the session, and `wait_for_update` is left out | Claude Code |

Some clients cut a tool call off sooner than 50 seconds. If `wait_for_update` fails there, ask the LLM to pass a lower
`timeout_seconds`.

### Channel mode

[Channels](https://code.claude.com/docs/en/channels) are a research preview in Claude Code. Add `--channel` to the end of
the command above, and start Claude Code with:

```sh
claude --dangerously-load-development-channels server:beyond-all-reason
```

Without that option, Claude Code drops the updates and reports no error. It ignores the option in `-p` mode.

A channel is not told when Claude finishes a turn, so the server sends the next update once Claude has made no tool
call for 5 seconds.

## Development

```sh
uv run pytest
```

The tests run the server between an MCP client and a simulated game on a socket. They need no game.

| File | Holds |
| --- | --- |
| `src/bar_mcp/game.py` | The connection to the game, the team it gives, requests, and merging of updates |
| `src/bar_mcp/digest.py` | What shortens updates and the results of orders |
| `src/bar_mcp/tools.py` | The tools' descriptions and parameters |
| `src/bar_mcp/chats.py` | The server for `--chats`: a player for each chat |
| `src/bar_mcp/lobby.py` | The installer of the lobby add-on |
| `src/bar_mcp/server.py` | The MCP server, `wait_for_update`, the channel, and the command line |

A new method in the bridge needs a model in `tools.py`, and nothing else here.
