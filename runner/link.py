#!/usr/bin/env python3
"""The runner's link to swarmd, the cloud side of Agentix (optional Cloudflare Worker).

runner.py starts it as a thread when this machine has a key (~/.config/agentix/runner.key) and a name
(~/.config/agentix/machine, written by install.sh). It dials out (wss://<your-swarmd>/exec/<machine>) and does
what swarmd says, through the runner's own /v1 API on localhost:

- `send` gives an agent's conversation its next input (creating the conversation on the first turn) and
  reports what the transcript gains as steps, until the conversation rests; `cancel` stops it.
- `swarm` is a group led by a conversation here, which the runner shows as that conversation's swarm.
- `http` is one of the app's /v1 requests, answered as it streams.

Every ten minutes it copies what changed in this machine's conversations to swarmd (uplink.py).
Python standard library only.
"""

import asyncio
import base64
import contextlib
import http.client
import json
import os
import queue
import re
import ssl
import struct
import sys
import threading
import time
import traceback
from urllib.parse import quote, urlsplit

import shared

HOME = os.path.expanduser("~")
def _ws_url(raw):
    raw = (raw or "").strip().rstrip("/")
    if raw.startswith("https://"):
        return "wss://" + raw[8:]
    if raw.startswith("http://"):
        return "ws://" + raw[7:]
    return raw


SWARMD = _ws_url(shared.swarmd_url())
UPLINK = os.path.join(os.path.dirname(os.path.abspath(__file__)), "uplink.py")
LOCAL = ("127.0.0.1", int(os.environ.get("RUNNER_PORT") or 41120))  # the runner's own /v1 API
RUNNER_TOKEN = os.environ.get("RUNNER_TOKEN") or ""
# What an engine offers until its first conversation on this machine reports the real list.
FALLBACK = {
    "antigravity": {"models": ["gemini-3.8-flash-low", "gemini-3.8-pro-high"], "default": "gemini-3.8-pro-high"},
    "claude-code": {"models": ["default", "opus", "sonnet", "haiku"], "default": "default"},
}
STEP_LIMIT = 200_000  # characters of one step sent to swarmd
BATCH = 0.5  # seconds of an event stream sent to swarmd as one message
# An event stream's keepalives and its opening padding: events of comment (": ...") and retry lines only. Data lines
# are JSON on one line, so a blank line never appears inside one.
KEEPALIVE = re.compile(rb"(?m)^(?:(?::|retry:)[^\n]*\n)+\n")


def log(*parts):
    print(time.strftime("%H:%M:%S"), *parts, flush=True)


# The connection: a small WebSocket client -------------------------------------------------------


class Socket:
    def __init__(self, reader, writer):
        self.reader, self.writer = reader, writer

    @classmethod
    async def connect(cls, url, key):
        u = urlsplit(url)
        secure = u.scheme == "wss"
        port = u.port or (443 if secure else 80)
        reader, writer = await asyncio.wait_for(
            asyncio.open_connection(u.hostname, port, ssl=ssl.create_default_context() if secure else None, limit=1 << 26), 20)
        nonce = base64.b64encode(os.urandom(16)).decode()
        writer.write(("GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: %s\r\n"
                      "Sec-WebSocket-Version: 13\r\nAuthorization: Bearer %s\r\nUser-Agent: agentix-runner\r\n\r\n"
                      % (u.path, u.netloc, nonce, key)).encode())
        head = await asyncio.wait_for(reader.readuntil(b"\r\n\r\n"), 20)
        if b" 101 " not in head.split(b"\r\n", 1)[0]:
            writer.close()
            raise ConnectionError("swarmd refused: %s" % head.split(b"\r\n", 1)[0].decode(errors="replace"))
        return cls(reader, writer)

    def _frame(self, opcode, payload):
        n = len(payload)
        head = bytes([0x80 | opcode]) + (bytes([0x80 | n]) if n < 126 else bytes([0x80 | 126]) + struct.pack(">H", n)
                                         if n < 65536 else bytes([0x80 | 127]) + struct.pack(">Q", n))
        mask = os.urandom(4)
        body = (int.from_bytes(payload, "big") ^ int.from_bytes((mask * (n // 4 + 1))[:n], "big")).to_bytes(n, "big") if n else b""
        self.writer.write(head + mask + body)

    async def send(self, text):
        self._frame(1, text.encode())
        await self.writer.drain()

    async def receive(self):
        """The next text message."""
        parts = []
        while True:
            b0, b1 = await self.reader.readexactly(2)
            n = b1 & 0x7F
            if n == 126:
                n = struct.unpack(">H", await self.reader.readexactly(2))[0]
            elif n == 127:
                n = struct.unpack(">Q", await self.reader.readexactly(8))[0]
            payload = await self.reader.readexactly(n)
            opcode = b0 & 0x0F
            if opcode == 8:
                raise ConnectionError("swarmd closed the connection")
            if opcode == 9:
                self._frame(10, payload)
            elif opcode in (0, 1, 2):
                parts.append(payload)
                if b0 & 0x80:
                    return b"".join(parts).decode()

    def close(self):
        with contextlib.suppress(Exception):
            self.writer.close()


class Unreached(OSError):
    """The runner's API did not take the connection: nothing was sent."""


REACH = 30  # seconds to keep trying to connect, which also covers a runner restart (about 12 s)


def ask(method, path, body=None):
    """One call to the runner's own API.

    A connection that is not taken (reset, refused, or on macOS EINVAL from setsockopt on a socket already reset)
    is tried again for REACH seconds: nothing was sent, so any request can be. A GET is also tried again when the
    connection drops after it was sent; a POST then raises, since it may have been carried out."""
    deadline = time.monotonic() + REACH
    while True:
        conn = http.client.HTTPConnection(*LOCAL, timeout=300)
        try:
            conn.connect()
        except OSError as e:
            conn.close()
            if time.monotonic() > deadline:
                raise Unreached(*e.args) from e
            time.sleep(0.5)
            continue
        try:
            hdrs = {"Content-Type": "application/json"}
            if RUNNER_TOKEN:
                hdrs["Authorization"] = "Bearer " + RUNNER_TOKEN
            conn.request(method, path, body=json.dumps(body) if body is not None else None, headers=hdrs)
            response = conn.getresponse()
            data = json.loads(response.read() or b"{}")
            break
        except (ConnectionError, http.client.RemoteDisconnected):
            if method != "GET" or time.monotonic() > deadline:
                raise
            time.sleep(0.5)
        finally:
            conn.close()
    if response.status >= 400:
        raise RuntimeError(data.get("error") or "HTTP %d" % response.status)
    return data


def step_text(item):
    """A transcript item as the text of a step."""
    if item["kind"] != "tool":
        return item.get("text") or ""
    tool = item.get("tool") or {}
    return "\n".join(str(tool[k]) for k in ("name", "summary", "detail") if tool.get(k))


class Turn:
    def __init__(self, session_id):
        self.session_id = session_id
        self.cancelled = False


class Link:
    def __init__(self, machine):
        self.machine = machine
        self.socket = None
        self.backlog = []  # messages for swarmd written while it was unreachable
        self.turns = {}  # agent -> Turn
        self.own = {}  # conversation -> Turn, for the turns the user started from the app
        self.requests = {}  # tunnelled request id -> {head, chunks: [bytes], left}
        self.aborted = set()
        self.carrying = set()  # tunnelled requests being answered

    def out(self, message):
        self.backlog.append(json.dumps(message, ensure_ascii=False))
        self.wake.set()

    def engines(self):
        """The engines this machine has and their models: the runner's lists, or FALLBACK until it has them."""
        meta = ask("GET", "/v1/meta")
        found = {}
        for name, models, default, binary in (("antigravity", "models", "model", "agy"), ("claude-code", "claudeModels", "claudeModel", "claude")):
            listed = [m["id"] for m in meta.get(models) or []]
            if listed:
                found[name] = {"models": listed, "default": meta.get(default) or listed[0]}
            elif os.path.exists(os.path.join(HOME, ".local", "bin", binary)):
                found[name] = FALLBACK[name]
        return found

    def hello(self):
        self.offered = self.engines()
        return {"type": "hello", "home": "~", "engines": self.offered, "busy": sorted(self.turns), "own": sorted(self.own)}

    async def mirror(self):
        """Every ten minutes, copy what changed in this machine's conversations to swarmd."""
        while True:
            await asyncio.sleep(600)
            if self.socket:
                python = "/usr/bin/python3" if os.path.exists("/usr/bin/python3") else sys.executable
                proc = await asyncio.create_subprocess_exec("nice", "-n", "15", python, UPLINK, self.machine,
                                                            stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.STDOUT)
                out, _ = await proc.communicate()
                log("uplink:", (out.decode(errors="replace").strip().splitlines() or ["no output"])[-1])

    async def run(self):
        self.wake = asyncio.Event()
        with open(os.path.join(HOME, ".config", "agentix", "runner.key")) as f:
            key = f.read().strip()
        asyncio.create_task(self.mirror())
        threading.Thread(target=self.watch, args=(asyncio.get_running_loop(),), daemon=True).start()
        while True:
            try:
                self.socket = await Socket.connect("%s/exec/%s" % (SWARMD, self.machine), key)
                await self.socket.send(json.dumps(self.hello()))
                log("connected to", SWARMD)
                tasks = [asyncio.create_task(self._receive()), asyncio.create_task(self._send())]
                done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
                for task in tasks:
                    task.cancel()
                log("connection to swarmd lost:", repr(next(iter(done)).exception()))
            except Exception as e:
                # repr: a timeout's str() is empty, which hid why the link was down (2026-12-01).
                log("swarmd unreachable:", repr(e))
            if self.socket:
                self.socket.close()
            self.socket = None
            # swarmd has given up on every request this connection carried.
            self.aborted |= self.carrying
            self.backlog = [text for text in self.backlog if not text.startswith('{"type": "http_')]
            await asyncio.sleep(3)

    async def _send(self):
        socket = self.socket
        pinged = time.monotonic()
        while True:
            while self.backlog:
                await socket.send(self.backlog[0])
                self.backlog.pop(0)
            # swarmd answers every ping, which is what tells _receive the connection is alive; so one goes out
            # every 20 seconds however busy the stream to swarmd is.
            if time.monotonic() - pinged >= 20:
                await socket.send("ping")
                engines = await asyncio.to_thread(self.engines)
                if engines != self.offered:
                    self.offered = engines
                    await socket.send(json.dumps({"type": "engines", "engines": engines}))
                pinged = time.monotonic()
            self.wake.clear()
            with contextlib.suppress(asyncio.TimeoutError):
                await asyncio.wait_for(self.wake.wait(), 20 - (time.monotonic() - pinged))

    async def _receive(self):
        while True:
            text = await asyncio.wait_for(self.socket.receive(), 60)  # a pong at least every 20 seconds
            if text == "pong":
                continue
            m = json.loads(text)
            if m["type"] == "http":
                self.requests[m["id"]] = {"head": m, "chunks": [], "left": m.get("chunks") or 0}
            elif m["type"] == "http_data" and m["id"] in self.requests:
                self.requests[m["id"]]["chunks"].append(base64.b64decode(m["data"]))
                self.requests[m["id"]]["left"] -= 1
            elif m["type"] == "http_abort":
                self.aborted.add(m["id"])
            elif m["type"] == "shared":
                shared.NUDGE.set()
            elif m["type"] == "swarm":
                threading.Thread(target=self.show, args=(m,), daemon=True).start()
            elif m["type"] == "names":
                threading.Thread(target=self.show, args=(m, "/v1/board/names"), daemon=True).start()
            elif m["type"] == "progress":
                threading.Thread(target=self.show, args=(m, "/v1/progress"), daemon=True).start()
            elif m["type"] == "organize":
                # Only what swarmd names changes: a rename must not unarchive, an archive must not drop the name.
                body = {k: m[k] for k in ("archived", "title", "pinned", "section", "shape", "face", "color") if k in m}
                threading.Thread(target=ask, args=("POST", "/v1/sessions/%s/organize" % m["session"], body), daemon=True).start()
            elif m["type"] == "whose":
                threading.Thread(target=self.whose, args=(m, asyncio.get_running_loop()), daemon=True).start()
            elif m["type"] == "send":
                self.turns[m["agent"]] = turn = Turn(m.get("session_id"))
                threading.Thread(target=self.turn, args=(m, turn, asyncio.get_running_loop()), daemon=True).start()
            elif m["type"] == "cancel" and (m["agent"] in self.turns or m.get("session_id") in self.own):
                turn = self.turns.get(m["agent"]) or self.own[m["session_id"]]
                turn.cancelled = True
                if turn.session_id:
                    threading.Thread(target=ask, args=("POST", "/v1/sessions/%s/cancel" % turn.session_id, {}), daemon=True).start()
            request = self.requests.get(m.get("id")) if m["type"] in ("http", "http_data") else None
            if request and request["left"] <= 0:
                del self.requests[m["id"]]
                threading.Thread(target=self.carry, args=(request["head"], b"".join(request["chunks"]), asyncio.get_running_loop()),
                                 daemon=True).start()

    def carry(self, m, body, loop):
        """One of the app's requests, made to the runner; the answer goes back as it arrives (events are a stream)."""
        out = lambda message: loop.call_soon_threadsafe(self.out, dict(message, id=m["id"]))  # noqa: E731
        self.carrying.add(m["id"])
        try:
            conn = http.client.HTTPConnection(*LOCAL, timeout=900)
            headers = {"Content-Type": m.get("content_type") or "application/json"} if body else {}
            conn.request(m["method"], m["path"], body=body or None, headers=headers)
            response = conn.getresponse()
            keep = ("content-type", "cache-control", "content-disposition", "etag", "last-modified")
            out({"type": "http_head", "status": response.status, "headers": {k: v for k, v in response.getheaders() if k.lower() in keep}})
            if (response.getheader("content-type") or "").startswith("text/event-stream"):
                self.pour(m["id"], response, out)
            while m["id"] not in self.aborted:
                chunk = response.read1(256 * 1024)
                if not chunk:
                    break
                if m["id"] in self.aborted:
                    break
                out({"type": "http_body", "data": base64.b64encode(chunk).decode()})
            conn.close()
            # A request swarmd gave up on (the connection it came on is gone) gets nothing more: its number may by
            # now be another request's.
            if m["id"] not in self.aborted:
                out({"type": "http_end"})
        except Exception as e:
            if m["id"] not in self.aborted:
                out({"type": "http_end", "error": "runner: %s" % (e or type(e).__name__)})
        self.carrying.discard(m["id"])
        self.aborted.discard(m["id"])

    def pour(self, rid, response, out):
        """An event stream, sent on in batches: every message wakes swarmd's Hub object, which bills by the time it is
        awake, so what arrives within BATCH seconds goes as one message, and the stream's keepalives not at all (the
        Worker that holds the app's stream sends its own). Returns when the stream ends or is aborted."""
        chunks, stop = queue.Queue(), threading.Event()

        def read():
            # Ends with the stream, or on the first read after an abort (the runner's keepalives come every 15 s).
            try:
                while not stop.is_set():
                    chunk = response.read1(256 * 1024)
                    chunks.put(chunk)
                    if not chunk:
                        return
                response.close()
            except Exception:
                chunks.put(b"")
        threading.Thread(target=read, daemon=True).start()
        ended = False
        while not ended:
            if rid in self.aborted:
                stop.set()
                return
            try:
                batch = [chunks.get(timeout=5)]
            except queue.Empty:
                continue
            deadline = time.monotonic() + BATCH
            while batch[-1] and time.monotonic() < deadline:
                try:
                    batch.append(chunks.get(timeout=deadline - time.monotonic()))
                except queue.Empty:
                    break
            ended = not batch[-1]
            data = KEEPALIVE.sub(b"", b"".join(batch))
            if data:
                out({"type": "http_body", "data": base64.b64encode(data).decode()})

    def whose(self, m, loop):
        """swarmd asks whose call reached the agentix plugin; a conversation here answers with what the board needs."""
        answer = {}
        try:
            q = "&".join("%s=%s" % (k, quote(str(m[k]))) for k in ("conversation_id", "tool_use_id") if m.get(k))
            answer = ask("GET", "/v1/board/whose?" + q)
            # A conversation this link is making for an agent, before swarmd has heard its id.
            sid = answer.get("session_id")
            answer["agent"] = answer.get("agent") or next((name for name, t in self.turns.items() if sid and t.session_id == sid), None)
            # A transcript the runner has not scanned yet counts only when it is one this link is running for an agent.
            if not answer.get("cwd") and not answer["agent"]:
                answer = {}
        except Exception as e:
            log("whose failed", e)
        loop.call_soon_threadsafe(self.out, {"type": "whose_answer", "id": m["id"], **{k: v for k, v in answer.items() if v}})

    def show(self, m, path="/v1/board"):
        for attempt in range(6):  # the runner may still be starting
            try:
                return ask("POST", path, m)
            except Exception as e:
                error = e
                time.sleep(5)
        log("the group was not taken:", m.get("session"), error)

    def follow(self, sid, seen, out, users=False):
        """Report what a conversation's transcript gains until it rests: how it ended. With `users`, the user's messages
        too: in a turn he started from the app they reach the transcript only here, not through swarmd."""
        kinds = ("agent", "tool", "error") + (("user",) if users else ())
        stop, error = "end_turn", None
        started, rested, said = time.monotonic(), 0, None
        while rested < 3:
            time.sleep(1)
            page = ask("GET", "/v1/sessions/%s?slim=1&limit=40&include_swarm=0" % sid)["session"]
            for item in page["items"]:
                text = step_text(item)
                # An item can show under a second id while agy writes it down: the text just reported is not new.
                if item["id"] not in seen and (item["kind"], text) == said:
                    seen[item["id"]] = text
                if item["kind"] in kinds and text and (rested or not item.get("live")) and seen.get(item["id"]) != text:
                    tool = (item.get("tool") or {}).get("name") if item["kind"] == "tool" else None
                    role = "user" if item["kind"] == "user" else "tool" if tool else "assistant"
                    out({"type": "step", "role": role, "tool": tool, "text": text[:STEP_LIMIT],
                         "key": "h-%s" % item["id"]})
                    said = (item["kind"], text)
                    if item["kind"] == "error":
                        stop, error = "error", text
                seen[item["id"]] = text
            # A turn is over when the conversation has rested for three looks in a row (it takes a moment to start).
            # Text still streaming in changes its id when it is written down, so it is reported only once at rest.
            rested = rested + 1 if not page.get("working") and time.monotonic() - started > 5 else 0
        return stop, error

    def watch(self, loop):
        """Turns the user starts from the app in a board agent's conversation: swarmd is told of them like its own, so
        the agent shows as working, its steps are kept, and board posts wait for the turn's end."""
        titles = {}
        while not loop.is_closed():
            time.sleep(2)
            try:
                board = ask("GET", "/v1/board")
            except Exception:
                continue
            working = board["working"]
            for sid, title in board.get("titles", {}).items():
                if titles.get(sid) != title:
                    titles[sid] = title
                    loop.call_soon_threadsafe(self.out, {"type": "title", "session_id": sid, "title": title})
            ours = {turn.session_id for turn in list(self.turns.values())}
            for sid in working:
                if sid not in ours and sid not in self.own:
                    self.own[sid] = Turn(sid)
                    threading.Thread(target=self.own_turn, args=(sid, loop), daemon=True).start()

    def own_turn(self, sid, loop):
        out = lambda message: loop.call_soon_threadsafe(self.out, dict(message, session_id=sid))  # noqa: E731
        try:
            out({"type": "own_turn"})
            items = ask("GET", "/v1/sessions/%s?slim=1&limit=40&include_swarm=0" % sid)["session"]["items"]
            # The turn began with the user's last message, unless the agent has answered since: then the runner already shows
            # the conversation as working while the user's message is not in the transcript yet, and it comes in follow.
            said = max((i for i, item in enumerate(items) if item["kind"] == "user"), default=-1)
            replied = max((i for i, item in enumerate(items) if item["kind"] in ("agent", "error")), default=-1)
            start = said if said > replied else len(items)
            self.follow(sid, {item["id"]: step_text(item) for item in items[:start]}, out, users=True)
        except Exception:
            log("own turn failed", sid, traceback.format_exc())

        def end():
            del self.own[sid]
            self.out({"type": "own_end", "session_id": sid})
        loop.call_soon_threadsafe(end)

    def turn(self, m, turn, loop):
        """One turn of an agent: hand its conversation the input, then report what the transcript gains until it rests."""
        out = lambda message: loop.call_soon_threadsafe(self.out, dict(message, agent=m["agent"]))  # noqa: E731
        stop, error, given = "end_turn", None, False  # given: the input reached the conversation, or may have
        try:
            sid, seen = m.get("session_id"), {}
            if sid:
                page = ask("GET", "/v1/sessions/%s?slim=1&limit=40&include_swarm=0" % sid)["session"]
                seen = {i["id"]: step_text(i) for i in page["items"]}
                if page.get("model") != m["model"]:
                    ask("POST", "/v1/sessions/%s/model" % sid, {"model": m["model"]})
                given = True
                ask("POST", "/v1/sessions/%s/messages" % sid, {"text": m["text"], "agent": m["agent"], "by": m.get("by")})
            else:
                cwd = os.path.realpath(os.path.expanduser(m["cwd"]))
                os.makedirs(cwd, exist_ok=True)
                given = True
                made = ask("POST", "/v1/sessions", {"text": m["text"], "cwd": cwd, "model": m["model"], "agent": m["agent"],
                                                       "engine": "claude" if m["engine"] == "claude-code" else None, "by": m.get("by")})
                sid = turn.session_id = made["session"]["id"]
                out({"type": "session", "session_id": sid})
            stop, error = self.follow(sid, seen, out)
            if turn.cancelled:
                stop, error = "cancelled", None
        except Exception as e:
            stop, error = "error", str(e) or type(e).__name__
            # A POST that never connected sent nothing; swarmd gives the input again.
            given = given and not isinstance(e, Unreached)
            log("turn failed", m["agent"], traceback.format_exc())
        log("turn", m["turn"], "of", m["agent"], stop, error or "", "" if given or stop != "error" else "(not given)")

        def end():
            if self.turns.get(m["agent"]) is turn:
                del self.turns[m["agent"]]
            self.out({"type": "turn_end", "agent": m["agent"], "turn": m["turn"], "stop": stop, "error": error,
                      "undelivered": stop == "error" and not given})
        loop.call_soon_threadsafe(end)


def start():
    """Runs the link in its own thread, when swarmd URL, key, and machine name are configured."""
    url = SWARMD or _ws_url(shared.swarmd_url())
    if not url:
        return log("no swarmd URL configured (AGENTIX_SWARMD or ~/.config/agentix/swarmd): running in direct mode")
    try:
        with open(os.path.join(HOME, ".config", "agentix", "machine")) as f:
            machine = f.read().strip()
        if not machine or not os.path.exists(os.path.join(HOME, ".config", "agentix", "runner.key")):
            raise FileNotFoundError
    except OSError:
        return log("no key or machine name in ~/.config/agentix: running in direct mode")
    threading.Thread(target=lambda: asyncio.run(Link(machine).run()), daemon=True).start()
