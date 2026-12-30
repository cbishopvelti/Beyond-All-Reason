"""The bridge's methods as MCP tools: one model per method, holding its parameters.

The parameters are described in modules/mcp_bridge/README.md. The widget applies the defaults and checks the values
against the game; the models give the LLM a schema and catch mistakes that need no game to find.
"""

from __future__ import annotations

import inspect
from typing import Annotated, Literal

from mcp.types import Tool, ToolAnnotations
from pydantic import BaseModel, ConfigDict, Field

# Claude Desktop cut a longer call off, and the update was lost with it.
MAX_WAIT_SECONDS = 120

EventName = Literal[
    "game_start",
    "game_over",
    "unit_finished",
    "unit_destroyed",
    "unit_idle",
    "factory_blocked",
    "under_attack",
    "enemy_spotted",
    "enemy_destroyed",
    "resource_low",
    "resource_full",
]

X = Annotated[float, Field(description="Elmos from the west edge")]
Z = Annotated[float, Field(description="Elmos from the north edge")]
Radius = Annotated[float, Field(gt=0, description="Elmos")]
UnitName = Annotated[str, Field(description="Internal unit name, such as armcom")]
Facing = Annotated[int, Field(ge=0, le=3, description="0 south, 1 east, 2 north, 3 west. Default 0")]


class Params(BaseModel):
    """The docstring of a subclass is the description of its tool."""

    model_config = ConfigDict(extra="forbid")


class GetSummary(Params):
    """The state of your team: resources, unit counts by name, idle builders and factories, visible enemies.

    `metal` and `energy` have `income`, `expense` and `pull` per second; `pull` over `income` with little in
    `current` means construction is stalling.
    """


class GetGuide(Params):
    """How this match is won, and a short strategy guide for your faction and this map. Read it once, at the start."""


class GetMap(Params):
    """The map: size in elmos, terrain, wind, your start position, and where metal spots and geothermal vents are.

    Metal spots limit your economy. One without `occupied_by` looks free.
    """


class ListTeams(Params):
    """The teams in the game, and which are allies and enemies."""


class ListUnits(Params):
    """Units you can see, optionally by owner, kind, name or area.

    `x`, `z` and `radius` go together. `health` and `build_progress` run from 0 to 1. An enemy known only from radar
    has `radar: true` and no `name`. Enemy buildings that you saw earlier and cannot see now are listed too, with
    `last_seen` in game seconds, and `max_range` in elmos when armed: they may be gone. To attack one, give its `x` and `z`.
    """

    scope: Annotated[Literal["own", "ally", "enemy"] | None, Field(description="Default own")] = None
    kind: Literal["builder", "factory", "combat", "building", "economy"] | None = None
    name: UnitName | None = None
    x: X | None = None
    z: Z | None = None
    radius: Radius | None = None
    limit: Annotated[int | None, Field(ge=1, le=500, description="Default 100")] = None


class GetUnit(Params):
    """One unit in detail: health, its queue of orders, what it can build, and its states."""

    unit_id: int


class GetUnitType(Params):
    """What a type of unit costs and can do. Look a unit up before you build many of it."""

    name: UnitName


class ListBuildOptions(Params):
    """What a builder or factory of yours can build, with costs. The names are what `build` and `produce` take."""

    unit_id: int


class FindBuildPosition(Params):
    """The nearest legal place for a building. Call it before a `build` order, and use the position it returns.

    It avoids buildings already queued, so give each `build` order before you look for the next place.
    Metal extractors go to the nearest free metal spot.
    """

    name: UnitName
    x: X
    z: Z
    radius: Annotated[float | None, Field(gt=0, le=2000, description="Elmos to search. Default 600")] = None
    facing: Facing | None = None


class ListFeatures(Params):
    """Wrecks, rocks and trees in an area, with the metal and energy that reclaiming them gives."""

    x: X
    z: Z
    radius: Radius
    limit: Annotated[int | None, Field(ge=1, description="Default 50")] = None


class Order(Params):
    unit_ids: Annotated[list[int], Field(min_length=1, description="Your own units that carry out the order")]
    command: Literal[
        "move",
        "fight",
        "patrol",
        "attack",
        "guard",
        "load",
        "capture",
        "repair",
        "reclaim",
        "resurrect",
        "unload",
        "build",
        "produce",
        "dgun",
        "stop",
        "wait",
        "self_destruct",
        "fire_state",
        "move_state",
        "repeat",
        "on_off",
        "cloak",
    ]
    queue: Annotated[
        bool | None, Field(description="true adds to the end of the queue; false, the default, replaces the queue")
    ] = None
    x: X | None = None
    z: Z | None = None
    radius: Radius | None = None
    target_id: Annotated[int | None, Field(description="Unit ID")] = None
    feature_id: int | None = None
    name: UnitName | None = None
    facing: Facing | None = None
    count: Annotated[int | None, Field(ge=1, le=100, description="Default 1")] = None
    first: Annotated[bool | None, Field(description="For produce: ahead of the rest of the queue")] = None
    state: (
        Literal["hold_fire", "return_fire", "fire_at_will", "hold_position", "maneuver", "roam"] | None
    ) = None
    enabled: bool | None = None


class GiveOrders(Params):
    """Give orders to your units, up to 100 in a call. Each gets its own result, in the same sequence.

    Fields that each command needs:
    - move, fight, patrol: `x`, `z`. `fight` moves and attacks what it meets on the way.
    - attack, dgun: `target_id`, or `x`, `z`
    - guard, load, capture: `target_id`
    - repair: `target_id`, or `x`, `z`, `radius`
    - reclaim: `target_id`, `feature_id`, or `x`, `z`, `radius`
    - resurrect: `feature_id`, or `x`, `z`, `radius`
    - unload: `x`, `z`, optional `radius` (default 100)
    - build: `name`, `x`, `z`, optional `facing`. For builders.
    - produce: `name`, optional `count`. For factories; added to the end of the queue. `first: true` puts it right
      behind the unit under construction, for something urgent, and makes it once even if the factory repeats.
    - stop: nothing. It drops all orders; a factory clears its queue, and finishes the unit under construction.
    - wait: nothing to pause, `enabled: false` to carry on. The queue is kept.
    - self_destruct: nothing. Given again during the countdown, it cancels.
    - fire_state: `state` of hold_fire, return_fire or fire_at_will
    - move_state: `state` of hold_position, maneuver or roam
    - repeat, on_off, cloak: `enabled`

    wait and the states, from fire_state to cloak, apply at once and leave the queue alone.

    To chain orders for a unit, such as several buildings, set `queue: true` on all but the first. Queueing an order the
    unit already has cancels it. Units that have died are left out, and the result lists them in `skipped`; the others
    carry out the order.
    """

    orders: Annotated[list[Order], Field(min_length=1, max_length=100)]


class SetUpdates(Params):
    """Change when you get an update about the game. Returns the settings now in force."""

    interval_seconds: Annotated[
        float | None, Field(ge=5, le=600, description="Game seconds between scheduled updates. Starts at 30")
    ] = None
    min_gap_seconds: Annotated[
        float | None, Field(ge=1, le=120, description="Least seconds between two updates. Starts at 10")
    ] = None
    wake_on: Annotated[
        list[EventName] | None,
        Field(
            description="Events that send an update at once; the others wait for the next one. Replaces the list, "
            "which starts as game_start, game_over, under_attack, unit_idle, unit_destroyed, factory_blocked"
        ),
    ] = None


class SetGameSpeed(Params):
    """Pause or resume the game, or change its speed. Slow it down when it moves faster than you can answer.

    It works while you are the only LLM with a team, and either play the player's own team or the player only watches.
    Otherwise the speed is the player's to change, so ask them. A paused game sends no updates.
    """

    speed: Annotated[float | None, Field(ge=0.1, le=20, description="1 is normal")] = None
    paused: bool | None = None


class WaitForUpdate(Params):
    """Wait for the next update about the game, and return it.

    Returns at once if something happened since you last called. An update has the `summary` that get_summary gives,
    and all `events` since the previous update, oldest first. It has a `seat` when your team has changed. Call this
    whenever you have nothing left to do, and keep calling it until a game_over event. If it times out, `problem` says
    why you cannot play, if you cannot.

    An under_attack or unit_destroyed event names the `attackers` that you can identify. A factory_blocked event means
    that `blocked_by`, a new unit, cannot leave the factory: move it, or reclaim the building in its way.
    """

    timeout_seconds: Annotated[
        float,
        Field(gt=0, description=f"Return without an update after this many real seconds, at most {MAX_WAIT_SECONDS}"),
    ] = 50


QUERIES: dict[str, type[Params]] = {
    "get_summary": GetSummary,
    "get_guide": GetGuide,
    "get_map": GetMap,
    "list_teams": ListTeams,
    "list_units": ListUnits,
    "get_unit": GetUnit,
    "get_unit_type": GetUnitType,
    "list_build_options": ListBuildOptions,
    "find_build_position": FindBuildPosition,
    "list_features": ListFeatures,
}
ORDERS: dict[str, type[Params]] = {
    "give_orders": GiveOrders,
    "set_updates": SetUpdates,
    "set_game_speed": SetGameSpeed,
}
METHODS = QUERIES | ORDERS
WAIT_FOR_UPDATE = "wait_for_update"


def describe(name: str, params: type[Params]) -> Tool:
    schema = params.model_json_schema()
    # The tool carries the docstring already.
    schema.pop("description", None)
    return Tool(
        name=name,
        description=inspect.getdoc(params),
        input_schema=schema,
        annotations=ToolAnnotations(
            read_only_hint=name not in ORDERS, destructive_hint=name == "give_orders", open_world_hint=False
        ),
    )

