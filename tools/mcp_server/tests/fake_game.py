"""Plays the widget's part of the protocol."""

import asyncio
import json
import socket

HELLO = {"type": "hello", "protocol": 1, "game": "Beyond All Reason", "map": "Test", "team_id": 0, "player": "Me"}


def free_port():
    with socket.socket() as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def update(*events, reason="schedule", time=0, dropped=0):
    return {
        "type": "update",
        "reason": reason,
        "summary": {"time": time},
        "events": [{"event": event} for event in events],
        "dropped_events": dropped,
    }


class FakeGame:
    def __init__(self, reader, writer):
        self.reader = reader
        self.writer = writer

    @classmethod
    async def dial(cls, port):
        """Retries until the server listens, as the widget does."""
        for _ in range(200):
            try:
                return cls(*await asyncio.open_connection("127.0.0.1", port, limit=2**21))
            except OSError:
                await asyncio.sleep(0.05)
        raise TimeoutError("the server never listened")

    @classmethod
    async def join(cls, port):
        game = await cls.dial(port)
        await game.send(HELLO)
        assert await game.receive() == {"type": "welcome", "protocol": 1}
        return game

    async def send(self, message):
        await self.send_line(json.dumps(message).encode())

    async def send_line(self, line):
        self.writer.write(line + b"\n")
        await self.writer.drain()

    async def receive(self):
        """The next message, or None once the server has closed the connection."""
        line = await asyncio.wait_for(self.reader.readline(), 5)
        return json.loads(line) if line else None

    async def answer(self, **answer):
        """Answer the next request, and return it."""
        request = await self.receive()
        await self.send({"type": "response", "id": request["id"], **answer})
        return request

    async def leave(self):
        self.writer.close()
        await self.writer.wait_closed()
