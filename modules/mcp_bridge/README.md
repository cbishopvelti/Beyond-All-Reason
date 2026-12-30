# MCP bridge

Lets an MCP client (an LLM, or a person working through one) play the local player's team.

```
MCP client  <-- stdio -->  tools/mcp_server  <-- TCP, 127.0.0.1 -->  mcp_bridge widget (LuaUI)
```

- The widget runs in LuaUI, so the engine limits what it reads to what the local player can see.
- The widget is off by default, and refuses to run for spectators, in replays, and in games with another human player.
- The widget dials the server, because the engine restricts Lua listeners. It retries until a server is there.
- Only a widget shipped with the game gets `socket`; a copy in the user's `LuaUI/Widgets` does not.

| File | Holds |
| --- | --- |
| `widgets/api_mcp_bridge.lua` | Socket, dispatch of requests, engine callins |
| `queries.lua` | Read-only methods |
| `orders.lua` | Methods that act |
| `unit_kinds.lua` | Sorts unit types into kinds, and tells which need orders |
| `build_sites.lua` | Where buildings are queued, so that new ones do not cancel them |
| `updates.lua` | When an update is sent, and the events it carries |
| `connection.lua` | The TCP client |

`queries.lua` and `orders.lua` each return a table of `methodName = function(params) return result, err end`. `params` is
always a table. On failure `result` is `nil` and `err` a sentence the LLM can act on. Neither file touches the socket.

## Protocol, version 1

UTF-8 JSON, one object per line (`\n`), at most 1 MiB per line. The server listens on `127.0.0.1:51235`; the port is
`BAR_MCP_PORT` for the server and the `MCPBridgePort` engine config value for the widget.

### Connecting

The widget speaks first. The server answers `welcome`, or `rejected` and closes, for example when a game is already
connected. A first line that is not a valid `hello` closes the connection.

```json
{"type":"hello","protocol":1,"game":"Beyond All Reason","map":"Supreme Isthmus v2.1","team_id":0,"player":"Name"}
{"type":"welcome","protocol":1}
{"type":"rejected","reason":"a game is already connected"}
```

### Requests, server to widget

```json
{"type":"request","id":7,"method":"get_unit","params":{"unit_id":1234}}
{"type":"response","id":7,"ok":true,"result":{}}
{"type":"response","id":7,"ok":false,"error":"Unit 1234 is not visible or does not exist"}
```

`id` is an integer the server picks. The widget answers in the order it receives.

### Updates, widget to server

```json
{"type":"update","reason":"schedule","summary":{},"events":[],"dropped_events":0}
```

`reason` is `schedule` or `event`. `summary` is the `get_summary` result. `events` holds everything since the previous
update, oldest first, capped at 200; `dropped_events` counts what the cap discarded.

An update is sent when `interval_seconds` of game time have passed, or when an event named in `wake_on` happens and
`min_gap_seconds` have passed since the last update. A paused game sends none, except for `game_over`.

Every event has `event`, `frame`, and `time` (game seconds). Events in
the same area merge until they are sent, and `count` says how many there were.

| `event` | Further fields |
| --- | --- |
| `game_start` | |
| `game_over` | `won` (boolean) |
| `unit_finished` | `unit_id`, `name`, `x`, `z` |
| `unit_destroyed` | `unit_id`, `name`, `x`, `z`, `count`: one of the team's own |
| `unit_idle` | `unit_id`, `name`, `x`, `z`: a builder or factory with an empty queue. Left out if it has orders again |
| `under_attack` | `x`, `z`, `count`, `names`: own units damaged near a point |
| `enemy_spotted` | `unit_id`, `name`, `x`, `z`, `count` |
| `enemy_destroyed` | `unit_id`, `name`, `x`, `z`, `count`: only when the player could see it |
| `resource_low` | `resource`: `metal` or `energy` has run out |
| `resource_full` | `resource`: storage is full and income is wasted |

Defaults: `interval_seconds` 30, `min_gap_seconds` 10, `wake_on` `game_start`, `game_over`, `under_attack`,
`unit_idle`, `unit_destroyed`.

## Methods

Positions are `x` and `z` in elmos, from the north-west corner. `name` is a unit's internal name (`armcom`), and
`title` its display name. An omitted optional value is absent, never `null`. Lists that hit `limit` set `truncated`.
Non-integers are rounded to at most 2 decimals.

A unit has one `kind`: `factory`; `economy`, a building that makes energy or metal; `builder`, commanders and
construction turrets included; `combat`, anything else that is armed or moves; or `building`, the rest. Construction
turrets find their own work, so they are never reported idle.

### Queries

| Method | Params | Result |
| --- | --- | --- |
| `get_summary` | | `frame`, `time`, `paused`, `speed`, `started`, `over`, `team_id`, `faction`, `metal` and `energy` (each `current`, `storage`, `income`, `expense`, `pull`), `own_units` (`{name: count}`), `under_construction` (count), `idle_builders` and `idle_factories` (unit ID lists), `visible_enemies` (`{name: count}`, with radar contacts under `unknown`), `wind` |
| `get_map` | | `name`, `width`, `height`, `min_ground`, `max_ground`, `water` (boolean), `wind_min`, `wind_max`, `tidal`, `start_position` (`x`, `z`), `metal_map` (true where metal is everywhere, and `metal_spots` is empty), `metal_spots` and `geo_spots` (each a list of `x`, `z`, `occupied_by`: `own`, `ally`, `enemy` or absent) |
| `list_teams` | | `teams`: `team_id`, `ally_team_id`, `relation` (`self`, `ally`, `enemy`), `faction`, `is_ai`, `dead`, `name` |
| `list_units` | `scope` (`own`, `ally`, `enemy`; default `own`), `kind` (`builder`, `factory`, `combat`, `building`, `economy`), `name`, `x`, `z`, `radius`, `limit` (default 100, max 500) | `units`: `unit_id`, `name`, `team_id`, `x`, `z`, `health` (0 to 1), `build_progress` when unfinished, `order` (current command, own units only); `total`, `truncated`. An enemy known only from radar has `radar: true` and no `name` |
| `get_unit` | `unit_id` | A `list_units` row plus `title`, `max_health`, `orders` (`command`, target or position), `build_options` (names), `fire_state`, `move_state`, `repeat`, as far as the player may see |
| `get_unit_type` | `name` | `name`, `title`, `description`, `metal_cost`, `energy_cost`, `build_time`, `health`, `speed`, `sight`, `radar`, `build_power`, `build_range`, `metal_make`, `energy_make`, `max_range`, `dps` (without D-guns and paralyzers), `targets_air` (boolean), `kind`, `tech_level`, `footprint` (`x`, `z`), `build_options` |
| `list_build_options` | `unit_id` | `options`: `name`, `title`, `kind`, `metal_cost`, `energy_cost`, `tech_level` |
| `find_build_position` | `name`, `x`, `z`, `radius` (default 600, max 2000), `facing` (0 to 3, default 0) | `x`, `z`, `facing` of the nearest legal position that overlaps no building your builders have queued. Extractors go to the nearest free spot |
| `list_features` | `x`, `z`, `radius`, `limit` (default 50) | `features`: `feature_id`, `name`, `x`, `z`, `metal`, `energy`, `resurrectable` (unit name); `total`, `truncated` |

### Orders

| Method | Params | Result |
| --- | --- | --- |
| `give_orders` | `orders`, a list of up to 100 | `results`, one per order in the same sequence: `ok`, `units` (count) and `error` |
| `set_updates` | `interval_seconds` (5 to 600), `min_gap_seconds` (1 to 120), `wake_on` (event names); each optional | The settings now in force |
| `set_game_speed` | `speed` (0.1 to 20), `paused` (boolean); each optional | `requested`, the params as applied |

An order is `{"unit_ids": [..], "command": "..", "queue": false}` plus the fields its command needs. `queue: true`
appends to the queue; otherwise the order replaces it. As in the game, queueing an order the unit already has cancels
that order. A building that would overlap one queued for the same unit is refused, because it would cancel it. An order naming a unit the team does not own fails whole.

| `command` | Fields |
| --- | --- |
| `move`, `fight`, `patrol` | `x`, `z` |
| `attack` | `target_id`, or `x`, `z` |
| `guard`, `load`, `capture` | `target_id` |
| `repair` | `target_id`, or `x`, `z`, `radius` |
| `reclaim` | `target_id`, `feature_id`, or `x`, `z`, `radius` |
| `resurrect` | `feature_id`, or `x`, `z`, `radius` |
| `unload` | `x`, `z`, `radius` (default 100) |
| `build` | `name`, `x`, `z`, `facing` (default 0) |
| `produce` | `name`, `count` (default 1, max 100): factories, always appended |
| `dgun` | `target_id`, or `x`, `z` |
| `stop`, `wait`, `self_destruct` | |
| `fire_state` | `state`: `hold_fire`, `return_fire`, `fire_at_will` |
| `move_state` | `state`: `hold_position`, `maneuver`, `roam` |
| `repeat`, `on_off`, `cloak` | `enabled` (boolean) |

## Text from the game

Player and map names come from other people. The server passes them on as data and tells the LLM so.
