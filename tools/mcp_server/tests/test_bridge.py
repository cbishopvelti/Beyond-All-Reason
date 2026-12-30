"""The server in this process, between an MCP client and a fake game."""

import asyncio
import json
import re
from contextlib import asynccontextmanager
from pathlib import Path

import pytest
from fake_game import HELLO, FakeGame, update
from mcp.client import Client

from bar_mcp import game as game_module
from bar_mcp.game import Game, Updates
from bar_mcp.server import BridgeServer
from bar_mcp.tools import METHODS


@asynccontextmanager
async def bridge(outbox=None, **options):
    """A listening server and an MCP client of it. Channel notifications go to `outbox`."""
    game = Game(port=0)
    server = BridgeServer(game, **options)
    background = [asyncio.create_task(game.listen())]
    if outbox is not None:
        background.append(asyncio.create_task(server.push_updates(outbox)))
    await asyncio.wait_for(game.listening.wait(), 5)
    try:
        async with Client(server) as client:
            yield game, client
    finally:
        for task in background:
            task.cancel()
        await asyncio.gather(*background, return_exceptions=True)


async def call(client, tool, **arguments):
    """The tool's result, or its error text."""
    result = await asyncio.wait_for(client.call_tool(tool, arguments), 10)
    text = result.content[0].text
    return text if result.is_error else json.loads(text)


async def until(condition):
    async with asyncio.timeout(5):
        while not condition():
            await asyncio.sleep(0.01)


def test_there_is_a_tool_for_each_method_in_the_readme():
    readme = (Path(__file__).parents[3] / "modules/mcp_bridge/README.md").read_text(encoding="utf-8")
    methods = readme[readme.index("## Methods") : readme.index("An order is")]
    assert set(re.findall(r"^\| `(\w+)`", methods, re.MULTILINE)) == set(METHODS)


@pytest.mark.parametrize("channel", [False, True])
def test_wait_for_update_is_only_offered_without_the_channel(channel):
    async def scenario():
        async with bridge(channel=channel) as (_, client):
            names = {tool.name for tool in (await client.list_tools()).tools}
            assert names == set(METHODS) | (set() if channel else {"wait_for_update"})
            experimental = client.server_capabilities.experimental
            assert experimental == ({"claude/channel": {}} if channel else None)

    asyncio.run(scenario())


def test_a_tool_call_reaches_the_game_and_its_result_comes_back():
    async def scenario():
        async with bridge() as (game, client):
            widget = await FakeGame.join(game.port)
            result, request = await asyncio.gather(
                call(client, "list_units", scope="enemy", x=10, z=20.5, radius=300),
                widget.answer(ok=True, result={"units": [], "total": 0}),
            )
            assert result == {"units": [], "total": 0}
            assert request["method"] == "list_units"
            assert request["params"] == {"scope": "enemy", "x": 10, "z": 20.5, "radius": 300}

    asyncio.run(scenario())


def test_orders_leave_out_what_was_not_given():
    async def scenario():
        async with bridge() as (game, client):
            widget = await FakeGame.join(game.port)
            order = {"unit_ids": [1, 2], "command": "build", "name": "armmex", "x": 5, "z": 6}
            _, request = await asyncio.gather(
                call(client, "give_orders", orders=[order]), widget.answer(ok=True, result={"results": []})
            )
            assert request["params"] == {"orders": [order]}

    asyncio.run(scenario())


def test_float32_noise_is_rounded_away():
    async def scenario():
        async with bridge() as (game, client):
            widget = await FakeGame.join(game.port)
            asked = asyncio.create_task(call(client, "get_summary"))
            request = await widget.receive()
            await widget.send_line(
                b'{"type":"response","id":%d,"ok":true,"result":{"health":0.34999999403954,"time":12.0}}' % request["id"]
            )
            assert await asked == {"health": 0.35, "time": 12}

    asyncio.run(scenario())


def test_the_llm_reads_the_games_error():
    async def scenario():
        async with bridge() as (game, client):
            widget = await FakeGame.join(game.port)
            result, _ = await asyncio.gather(
                call(client, "get_unit", unit_id=9), widget.answer(ok=False, error="Unit 9 is not visible")
            )
            assert result == "Unit 9 is not visible"

    asyncio.run(scenario())


def test_mistakes_are_caught_before_the_game():
    async def scenario():
        async with bridge() as (_, client):
            assert "orders.0.command" in await call(client, "give_orders", orders=[{"unit_ids": [1], "command": "fly"}])
            assert "units: Extra inputs" in await call(client, "get_summary", units=1)
            assert "no tool named" in await call(client, "win")

    asyncio.run(scenario())


def test_calls_without_a_game_say_so():
    async def scenario():
        async with bridge() as (game, client):
            assert "No game is connected" in await call(client, "get_summary")
            widget = await FakeGame.join(game.port)
            asked = asyncio.create_task(call(client, "get_summary"))
            await widget.receive()
            await widget.leave()
            assert "disconnected" in await asked

    asyncio.run(scenario())


def test_a_silent_game_times_out(monkeypatch):
    monkeypatch.setattr(game_module, "REQUEST_TIMEOUT", 0.05)

    async def scenario():
        async with bridge() as (game, client):
            widget = await FakeGame.join(game.port)
            assert "did not answer" in await call(client, "get_summary")
            late = await widget.receive()
            await widget.send({"type": "response", "id": late["id"], "ok": True, "result": "late"})
            result, _ = await asyncio.gather(call(client, "get_map"), widget.answer(ok=True, result="map"))
            assert result == "map"

    asyncio.run(scenario())


def test_only_one_game_at_a_time():
    async def scenario():
        async with bridge() as (game, _):
            first = await FakeGame.join(game.port)
            second = await FakeGame.dial(game.port)
            await second.send(HELLO)
            assert await second.receive() == {"type": "rejected", "reason": "a game is already connected"}
            assert await second.receive() is None
            await first.leave()
            await until(lambda: not game.connected)
            await FakeGame.join(game.port)

    asyncio.run(scenario())


def test_another_protocol_is_rejected():
    async def scenario():
        async with bridge() as (game, _):
            widget = await FakeGame.dial(game.port)
            await widget.send(HELLO | {"protocol": 2})
            assert (await widget.receive())["type"] == "rejected"
            assert await widget.receive() is None

    asyncio.run(scenario())


@pytest.mark.parametrize("line", [b"POST / HTTP/1.1", b"[]", b"\xff", b'{"type":"update"}'])
def test_a_connection_without_a_hello_is_closed(line):
    async def scenario():
        async with bridge() as (game, _):
            widget = await FakeGame.dial(game.port)
            await widget.send_line(line)
            assert await widget.receive() is None
            assert not game.connected

    asyncio.run(scenario())


def test_bad_lines_from_the_game():
    async def scenario():
        async with bridge() as (game, client):
            widget = await FakeGame.join(game.port)
            await widget.send_line(b"not json")
            await widget.send({"type": "new_thing"})
            await widget.send(update(time=3))
            assert (await call(client, "wait_for_update"))["summary"] == {"time": 3}
            widget.writer.write(b"x" * (2**20 + 100_000))
            await until(lambda: not game.connected)

    asyncio.run(scenario())


def test_a_taken_port_is_reported_and_taken_over(monkeypatch):
    monkeypatch.setattr(game_module, "BIND_RETRY_DELAY", 0.05)

    async def scenario():
        async with bridge() as (first, _):
            second = Game(first.port)
            listener = asyncio.create_task(second.listen())
            await asyncio.sleep(0.02)
            with pytest.raises(game_module.GameError, match="cannot listen on port"):
                await second.request("get_summary", {})
        await asyncio.wait_for(second.listening.wait(), 5)
        listener.cancel()

    asyncio.run(scenario())


def test_wait_for_update_blocks_until_one_comes():
    async def scenario():
        async with bridge() as (game, client):
            widget = await FakeGame.join(game.port)
            waiting = asyncio.create_task(call(client, "wait_for_update"))
            await asyncio.sleep(0.1)
            assert not waiting.done()
            await widget.send(update("under_attack", reason="event", time=7))
            assert await waiting == {
                "reason": "event",
                "summary": {"time": 7},
                "events": [{"event": "under_attack"}],
                "dropped_events": 0,
            }

    asyncio.run(scenario())


def test_wait_for_update_times_out():
    async def scenario():
        async with bridge() as (_, client):
            result = await call(client, "wait_for_update", timeout_seconds=0.05)
            assert result == {"timed_out": True, "game_connected": False}

    asyncio.run(scenario())


def test_updates_merge_while_the_llm_is_busy():
    async def scenario():
        async with bridge() as (game, client):
            widget = await FakeGame.join(game.port)
            await widget.send(update("unit_idle", reason="event", time=1, dropped=2))
            await widget.send(update("unit_finished", "game_over", time=2, dropped=1))
            # The answer comes after the updates, so they have been read once it is here.
            await asyncio.gather(call(client, "get_map"), widget.answer(ok=True, result={}))
            assert await call(client, "wait_for_update") == {
                "reason": "event",
                "summary": {"time": 2},
                "events": [{"event": "unit_idle"}, {"event": "unit_finished"}, {"event": "game_over"}],
                "dropped_events": 3,
            }
            assert (await call(client, "wait_for_update", timeout_seconds=0.05))["timed_out"]

    asyncio.run(scenario())


def test_the_oldest_waiting_events_go_first(monkeypatch):
    monkeypatch.setattr(game_module, "MAX_WAITING_EVENTS", 3)
    updates = Updates()
    updates.add(update("a", "b", dropped=1))
    updates.add(update("c", "d", "e"))
    taken = updates.take()
    assert [event["event"] for event in taken["events"]] == ["c", "d", "e"]
    assert taken["dropped_events"] == 3


def test_a_new_game_starts_without_the_last_ones_updates():
    async def scenario():
        async with bridge() as (game, client):
            widget = await FakeGame.join(game.port)
            await widget.send(update("game_over", reason="event"))
            await widget.leave()
            await until(lambda: not game.connected)
            await FakeGame.join(game.port)
            assert (await call(client, "wait_for_update", timeout_seconds=0.05))["timed_out"]

    asyncio.run(scenario())


class Outbox:
    """Stands in for the stream to the client."""

    def __init__(self):
        self.sent = asyncio.Queue()

    async def send(self, item):
        await self.sent.put(item.message.params)


def test_the_channel_waits_for_claude_to_go_quiet():
    async def scenario():
        outbox = Outbox()
        async with bridge(outbox, channel=True, quiet_seconds=0.3) as (game, client):
            widget = await FakeGame.join(game.port)
            await client.list_tools()
            await widget.send(update("game_start", reason="event", time=1))
            first = await asyncio.wait_for(outbox.sent.get(), 5)
            assert first["meta"] == {"reason": "event"}
            assert json.loads(first["content"]) == {
                "summary": {"time": 1},
                "events": [{"event": "game_start"}],
                "dropped_events": 0,
            }

            asked = asyncio.create_task(call(client, "get_summary"))
            request = await widget.receive()
            await widget.send(update("unit_idle", reason="event", time=2))
            await widget.send(update("under_attack", time=3))
            await asyncio.sleep(0.6)
            assert outbox.sent.empty(), "a call is still running"
            await widget.send({"type": "response", "id": request["id"], "ok": True, "result": {}})
            await asked
            assert outbox.sent.empty(), "the call only just ended"
            second = await asyncio.wait_for(outbox.sent.get(), 5)
            events = json.loads(second["content"])["events"]
            assert [event["event"] for event in events] == ["unit_idle", "under_attack"]

    asyncio.run(scenario())
