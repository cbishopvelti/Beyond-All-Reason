"""The game's side of the server: a TCP listener for the mcp_bridge widget, and the updates it sends.

The protocol is described in modules/mcp_bridge/README.md.
"""

from __future__ import annotations

import asyncio
import json
import logging
from typing import Any

logger = logging.getLogger(__name__)

PROTOCOL = 1
HOST = "127.0.0.1"
DEFAULT_PORT = 51235
MAX_LINE = 1024 * 1024

HELLO_TIMEOUT = 10.0
REQUEST_TIMEOUT = 30.0
BIND_RETRY_DELAY = 2.0
# An LLM that stops listening must not grow this without end. The oldest go first, counted in `dropped_events`.
MAX_WAITING_EVENTS = 1000


class GameError(Exception):
    """A failure the LLM should read."""


def encode(message: dict[str, Any]) -> bytes:
    line = json.dumps(message, ensure_ascii=False, separators=(",", ":")).encode() + b"\n"
    if len(line) > MAX_LINE:
        raise GameError("The request is too large. Split it into smaller ones.")
    return line


class Updates:
    """Holds the updates nobody has read yet, merged into one."""

    def __init__(self) -> None:
        self._waiting: dict[str, Any] | None = None
        self._arrived = asyncio.Event()

    def add(self, message: dict[str, Any]) -> None:
        events = list(message.get("events") or [])
        dropped = message.get("dropped_events") or 0
        reason = message.get("reason", "schedule")
        if self._waiting is not None:
            events = self._waiting["events"] + events
            dropped += self._waiting["dropped_events"]
            if self._waiting["reason"] == "event":
                reason = "event"
        excess = max(0, len(events) - MAX_WAITING_EVENTS)
        self._waiting = {
            "reason": reason,
            "summary": message.get("summary"),
            "events": events[excess:],
            "dropped_events": dropped + excess,
        }
        self._arrived.set()

    def clear(self) -> None:
        self._waiting = None
        self._arrived.clear()

    async def wait(self) -> None:
        """Return once there is an update to take."""
        await self._arrived.wait()

    def take(self) -> dict[str, Any] | None:
        update = self._waiting
        self.clear()
        return update


class Game:
    """Accepts one game at a time and sends it requests."""

    def __init__(self, port: int = DEFAULT_PORT) -> None:
        self.port = port
        self.updates = Updates()
        self.listening = asyncio.Event()
        self._bind_error: str | None = None
        self._writer: asyncio.StreamWriter | None = None
        self._requests: dict[int, asyncio.Future[Any]] = {}
        self._last_id = 0

    @property
    def connected(self) -> bool:
        return self._writer is not None

    async def listen(self) -> None:
        """Serve until cancelled. Keeps trying while another process holds the port."""
        while True:
            try:
                server = await asyncio.start_server(self._serve, HOST, self.port, limit=MAX_LINE)
                break
            except OSError as error:
                if self._bind_error is None:
                    logger.warning("Cannot listen on port %s, retrying: %s", self.port, error)
                self._bind_error = str(error)
                await asyncio.sleep(BIND_RETRY_DELAY)
        self._bind_error = None
        self.port = server.sockets[0].getsockname()[1]
        self.listening.set()
        logger.info("Waiting for the game on %s:%s", HOST, self.port)
        try:
            await asyncio.Event().wait()
        finally:
            server.close()
            if self._writer is not None:
                self._writer.close()

    async def request(self, method: str, params: dict[str, Any]) -> Any:
        if self._writer is None:
            raise GameError(self._why_not_connected())
        self._last_id += 1
        request_id = self._last_id
        line = encode({"type": "request", "id": request_id, "method": method, "params": params})
        answer = asyncio.get_running_loop().create_future()
        self._requests[request_id] = answer
        try:
            self._writer.write(line)
            async with asyncio.timeout(REQUEST_TIMEOUT):
                return await answer
        except TimeoutError:
            raise GameError(
                f"The game did not answer within {REQUEST_TIMEOUT:g} seconds. "
                "It may be loading or frozen, and may still carry out the request."
            ) from None
        finally:
            del self._requests[request_id]

    def _why_not_connected(self) -> str:
        if self._bind_error is not None:
            return (
                f"This server cannot listen on port {self.port} ({self._bind_error}). Another copy of it may be "
                "running: stop that one, or set BAR_MCP_PORT here and MCPBridgePort in the game to another port."
            )
        return (
            "No game is connected. The player has to start a game with no other human players in it, "
            "and turn on the MCP Bridge widget in the widget list (F11)."
        )

    async def _serve(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> None:
        try:
            if await self._greet(reader, writer):
                try:
                    await self._read(reader)
                finally:
                    self._disconnect()
        except (ConnectionError, ValueError) as error:
            # ValueError is a line over the limit, after which the stream cannot be followed.
            logger.warning("Closing the connection: %s", error)
        finally:
            writer.close()

    async def _greet(self, reader: asyncio.StreamReader, writer: asyncio.StreamWriter) -> bool:
        try:
            async with asyncio.timeout(HELLO_TIMEOUT):
                hello = parse(await reader.readline())
        except TimeoutError:
            return False
        if hello is None or hello.get("type") != "hello":
            logger.warning("Closing a connection that did not start with a hello")
            return False

        reason = None
        if hello.get("protocol") != PROTOCOL:
            reason = f"this server speaks protocol {PROTOCOL}, not {hello.get('protocol')}"
        elif self.connected:
            reason = "a game is already connected"
        if reason is not None:
            logger.warning("Rejecting a game: %s", reason)
            writer.write(encode({"type": "rejected", "reason": reason}))
            await writer.drain()
            return False

        self._writer = writer
        self.updates.clear()
        writer.write(encode({"type": "welcome", "protocol": PROTOCOL}))
        logger.info("Game connected: %s on %s", hello.get("game"), hello.get("map"))
        return True

    async def _read(self, reader: asyncio.StreamReader) -> None:
        while line := await reader.readline():
            message = parse(line)
            if message is None:
                logger.warning("Ignoring a line that is not a JSON object")
            elif message.get("type") == "update":
                self.updates.add(message)
            elif message.get("type") == "response":
                self._answer(message)
            else:
                logger.warning("Ignoring a message of type %r", message.get("type"))

    def _answer(self, message: dict[str, Any]) -> None:
        answer = self._requests.get(message.get("id"))
        if answer is None or answer.done():
            logger.warning("Ignoring an answer to request %r, which is not waiting", message.get("id"))
        elif message.get("ok"):
            answer.set_result(message.get("result"))
        else:
            answer.set_exception(GameError(str(message.get("error") or "The game gave no reason.")))

    def _disconnect(self) -> None:
        self._writer = None
        for answer in self._requests.values():
            if not answer.done():
                answer.set_exception(GameError("The game disconnected before it answered."))
        logger.info("Game disconnected")


def parse_float(text: str) -> float | int:
    """The game's numbers are float32: 0.35 arrives as 0.34999999403954."""
    number = round(float(text), 2)
    return int(number) if number.is_integer() else number


def parse(line: bytes) -> dict[str, Any] | None:
    try:
        message = json.loads(line.decode(errors="replace"), parse_float=parse_float)
    except (ValueError, RecursionError):
        return None
    return message if isinstance(message, dict) else None
