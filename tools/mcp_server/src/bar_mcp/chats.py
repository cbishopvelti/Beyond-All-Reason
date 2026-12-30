"""One server for many chats, as Claude Desktop runs it: every chat joins as a player of its own.

Nothing in a tool call tells which chat it came from, so each chat gets a name to pass along.
"""

from __future__ import annotations

import asyncio
import hashlib
import time
from dataclasses import dataclass, field
from typing import Annotated, Any

from mcp import types
from pydantic import Field

from bar_mcp.game import Game, GameError
from bar_mcp.server import INSTRUCTIONS, WAIT_INSTRUCTIONS, BridgeServer
from bar_mcp.tools import (
    MAX_WAIT_SECONDS,
    METHODS,
    WAIT_FOR_UPDATE,
    Params,
    WaitForUpdate,
    describe,
)

# A chat does not say when it is over. Its player would take a team in every later match.
IDLE_SECONDS = 30 * 60.0
JOIN_SECONDS = 3.0
# Short, because Claude Desktop may hold back the calls of other chats meanwhile.
WAIT_SECONDS = 15.0

CHAT_INSTRUCTIONS = (
    """\
Every chat is a player of its own, and never more than one. Call join once in this chat, before any other tool, and pass \
the `player` it returns to all of them. Then call wait_for_update until you have a team: the user sees you in the lobby \
and picks you there, and you only hear of it while you wait.

"""
    + INSTRUCTIONS.format(updates=WAIT_INSTRUCTIONS)
)
PLAYER = {"type": "string", "description": "Who you are: the `player` that join returned in this chat"}


class Join(Params):
    """Enter the game as a player of your own. Call this once in every chat, before the other tools.

    Returns your `player`, which every other tool needs. Use only the one from this chat; others belong to other chats.
    A chat is one player at most. After joining, call wait_for_update until you have a team.
    """

    name: Annotated[
        str,
        Field(min_length=1, max_length=40, description="What the user sees in the game. A name they gave you, or your own"),
    ]
    help_user: Annotated[
        bool,
        Field(description="True to command the user's own team together with them, if they ask for that. Else you get another team"),
    ] = False
    replaces: Annotated[
        str | None,
        Field(description="The `player` that you already are in this chat, if you joined before. It leaves the game"),
    ] = None


class Leave(Params):
    """Leave the game when the user is done with you. Your team stands idle until another player takes it."""


class WaitBriefly(WaitForUpdate):
    __doc__ = WaitForUpdate.__doc__

    timeout_seconds: Annotated[float, Field(gt=0, description=f"Default 15, at most {MAX_WAIT_SECONDS}")] = WAIT_SECONDS


@dataclass
class ChatPlayer:
    game: Game
    connection: asyncio.Task[None]
    last_call: float = field(default_factory=time.monotonic)
    calls_running: int = 0


class ChatServer(BridgeServer):
    """The tools work while `play` runs."""

    def __init__(self, port: int) -> None:
        super().__init__(Game(port), instructions=CHAT_INSTRUCTIONS)
        self._port = port
        self._tools = METHODS | {WAIT_FOR_UPDATE: WaitBriefly, "leave": Leave}
        self._players: dict[str, ChatPlayer] = {}

    async def play(self) -> None:
        """Send off the players of chats that have gone silent, and all of them once cancelled."""
        try:
            while True:
                await asyncio.sleep(min(IDLE_SECONDS, 60))
                silent_since = time.monotonic() - IDLE_SECONDS
                for name, player in list(self._players.items()):
                    if not player.calls_running and player.last_call <= silent_since:
                        await self._remove(name)
        finally:
            for name in list(self._players):
                await self._remove(name)

    async def _list_tools(self, ctx: Any, params: types.PaginatedRequestParams | None) -> types.ListToolsResult:
        tools = [describe("join", Join)]
        for name, model in self._tools.items():
            tool = describe(name, model)
            schema = tool.input_schema
            schema["properties"] = {"player": PLAYER} | schema.get("properties", {})
            schema["required"] = ["player", *schema.get("required", [])]
            tools.append(tool)
        return types.ListToolsResult(tools=tools)

    async def _call_tool(self, ctx: Any, params: types.CallToolRequestParams) -> types.CallToolResult:
        arguments = dict(params.arguments or {})
        if params.name == "join":
            return await self._respond(self.game, self._join(arguments))
        name = arguments.pop("player", None)
        player = self._players.get(name) if isinstance(name, str) else None
        if player is None:
            return await self._respond(self.game, self._refuse(name))
        player.calls_running += 1
        try:
            if params.name == "leave":
                return await self._respond(self.game, self._leave(name))
            return await self._respond(player.game, self._run_tool(player.game, params.name, arguments))
        finally:
            player.calls_running -= 1
            player.last_call = time.monotonic()

    async def _join(self, arguments: dict[str, Any]) -> dict[str, Any]:
        wanted = Join.model_validate(arguments)
        if wanted.replaces in self._players:
            await self._remove(wanted.replaces)
        name, number = wanted.name, 1
        while name in self._players:
            number += 1
            name = f"{wanted.name} {number}"
        # Made from the name, so that a team picked in the lobby is still this chat's after Claude Desktop restarts.
        key = hashlib.sha256(name.encode()).hexdigest()[:16]
        game = Game(self._port, client_key=key, own_team=wanted.help_user)
        self._players[name] = ChatPlayer(game, asyncio.create_task(game.play(name)))
        try:
            async with asyncio.timeout(JOIN_SECONDS):
                await game.inbox.wait()
        except TimeoutError:
            return {"player": name, "problem": game.problem}
        return {"player": name} | (game.inbox.take_seat() or {})

    async def _leave(self, name: str) -> dict[str, Any]:
        await self._remove(name)
        return {"left": True}

    async def _refuse(self, name: Any) -> None:
        if name is None:
            raise GameError("Pass your `player`. If you have none in this chat, call join first.")
        raise GameError(f"There is no player {name!r} any more. Call join again, with the same name.")

    async def _remove(self, name: str) -> None:
        connection = self._players.pop(name).connection
        connection.cancel()
        await asyncio.gather(connection, return_exceptions=True)
