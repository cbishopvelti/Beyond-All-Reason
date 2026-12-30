# BAR MCP server

Lets an LLM play your team in a Beyond All Reason game. It is the server half of the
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

Then start a game against AIs, turn on the MCP Bridge widget in the widget list (F11), and ask the LLM to play. The game and the server may start
in either order, and each reconnects when the other restarts.

The server listens on `127.0.0.1:51235`. To use another port, set `BAR_MCP_PORT` for the server and `MCPBridgePort` in
the game. One server and one game hold a port at a time: a second server says so in its tool results, and takes over when
the first stops.

## Tools

There is one tool for each method in the [bridge README](../../modules/mcp_bridge/README.md#methods), with the same name
and parameters. When a call fails, the LLM gets the reason as the tool's result.

## Updates

The game sends an update on a schedule and when something important happens; `set_updates` changes both. Updates that
arrive while the LLM is busy are merged into one, with the newest summary and all events. Past 1000 events, the oldest
are dropped and counted in `dropped_events`.

| Mode | How the LLM gets updates | Works in |
| --- | --- | --- |
| Default | It calls `wait_for_update`, which returns when there is an update, or after `timeout_seconds` (default 50) | Any MCP client |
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

The tests start the server as a client would, and play the game's part over a socket. They need no game.

| File | Holds |
| --- | --- |
| `src/bar_mcp/game.py` | The listener for the game, requests to it, and merging of updates |
| `src/bar_mcp/tools.py` | The tools' descriptions and parameters |
| `src/bar_mcp/server.py` | The MCP server, `wait_for_update`, the channel, and the command line |

A new method in the bridge needs a model in `tools.py`, and nothing else here.
