import asyncio
import base64
import hashlib
import json
import os
import socket
import struct
import sys
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import link  # noqa: E402

class FakeSwarmd:
    """swarmd's side of the link's WebSocket: collects what the runner says, sends what a test tells it to."""

    def __init__(self):
        self.received = asyncio.Queue()
        self.writer = None

    async def serve(self, reader, writer):
        head = (await reader.readuntil(b"\r\n\r\n")).decode()
        key = next(line.split(": ", 1)[1] for line in head.split("\r\n") if line.lower().startswith("sec-websocket-key"))
        accept = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
        writer.write(("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: %s\r\n\r\n" % accept).encode())
        self.writer = writer
        try:
            while True:
                b0, b1 = await reader.readexactly(2)
                n = b1 & 0x7F
                if n == 126:
                    n = struct.unpack(">H", await reader.readexactly(2))[0]
                elif n == 127:
                    n = struct.unpack(">Q", await reader.readexactly(8))[0]
                mask = await reader.readexactly(4)
                data = bytes(b ^ mask[i % 4] for i, b in enumerate(await reader.readexactly(n)))
                if data == b"ping":
                    self.send_text("pong")
                elif b0 & 0x0F == 1:
                    await self.received.put(json.loads(data))
        except (asyncio.IncompleteReadError, ConnectionError):
            pass

    def send_text(self, text):
        data = text.encode()
        n = len(data)
        head = bytes([0x81]) + (bytes([n]) if n < 126 else bytes([126]) + struct.pack(">H", n) if n < 65536 else bytes([127]) + struct.pack(">Q", n))
        self.writer.write(head + data)

    def send(self, message):
        self.send_text(json.dumps(message))

    async def until(self, kind, timeout=10):
        seen = []
        while True:
            message = await asyncio.wait_for(self.received.get(), timeout)
            seen.append(message)
            if message["type"] == kind:
                return message, seen


class Local(BaseHTTPRequestHandler):
    """The runner's own /v1 API."""
    def log_message(self, *args):
        pass

    looks = 0
    own = False  # a turn started from the app is running in h1
    late = False  # h1 already had a turn, and his new message reaches the transcript only after the first look

    def do_GET(self):
        if self.path.startswith("/v1/events"):
            self.send_response(200)
            self.send_header("Content-Type", "text/event-stream")
            self.end_headers()
            for part in (b"retry: 2000\n: " + b" " * 64 + b"\n\n", b'data: {"n": 1}\n\n', b": ping\n\n", b'data: {"n": 2}\n\n'):
                self.wfile.write(part)
                self.wfile.flush()
                time.sleep(0.05)
            return
        if self.path == "/v1/board":
            self.send_response(200)
            self.end_headers()
            return self.wfile.write(json.dumps({"working": ["h1"] if Local.own and Local.looks < 3 else []}).encode())
        if self.path == "/v1/meta":
            self.send_response(200)
            self.end_headers()
            return self.wfile.write(json.dumps({"models": [], "claudeModels": [{"id": "default"}, {"id": "haiku"}], "claudeModel": "default"}).encode())
        if self.path.startswith("/v1/sessions/h1"):
            # A conversation: at work for two looks, then resting with a tool step and an answer.
            Local.looks += 1
            items = [{"id": "s1", "kind": "user", "text": "hi"}, {"id": "s2", "kind": "tool", "tool": {"name": "run", "summary": "ls"}},
                     {"id": "s3", "kind": "agent", "text": "done"}]
            if Local.late:
                items = [{"id": "s0", "kind": "agent", "text": "draft ready"}] + items[:0 if Local.looks == 1 else Local.looks + 1]
            else:
                items = items[:Local.looks + 1]
            body = {"title": "T", "model": "m", "working": Local.looks < 3, "items": items}
            self.send_response(200)
            self.end_headers()
            return self.wfile.write(json.dumps({"session": body}).encode())
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream" if self.path.startswith("/v1/events") else "application/json")
        self.end_headers()
        self.wfile.write(b"data: one\n\n" if self.path.startswith("/v1/events") else json.dumps({"path": self.path}).encode())

    def do_POST(self):
        body = self.rfile.read(int(self.headers["Content-Length"]))
        if self.path == "/v1/sessions":
            Local.made = json.loads(body)
            self.send_response(200)
            self.end_headers()
            return self.wfile.write(b'{"session": {"id": "h1"}}')
        self.send_response(201)
        self.send_header("Content-Type", "application/json")
        self.end_headers()
        self.wfile.write(json.dumps({"got": len(body), "type": self.headers["Content-Type"]}).encode())


class AskTest(unittest.TestCase):
    def test_a_connection_the_runner_does_not_take_yet_is_tried_again(self):
        # A listen queue that is full answers a connect with a reset on macOS; a runner restarting refuses it.
        probe = socket.socket()
        probe.bind(("127.0.0.1", 0))
        port = probe.getsockname()[1]
        probe.close()
        server = []

        def later():
            time.sleep(1.2)
            server.append(ThreadingHTTPServer(("127.0.0.1", port), Local))
            server[0].serve_forever()
        threading.Thread(target=later, daemon=True).start()
        self.addCleanup(setattr, link, "LOCAL", link.LOCAL)
        link.LOCAL = ("127.0.0.1", port)
        self.assertEqual(link.ask("GET", "/v1/meta")["claudeModel"], "default")
        server[0].shutdown()
        server[0].server_close()


class LinkTest(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.dir = tempfile.TemporaryDirectory()
        home = self.dir.name
        os.makedirs(os.path.join(home, ".config", "agentix"))
        with open(os.path.join(home, ".config", "agentix", "runner.key"), "w") as f:
            f.write("k\n")
        self.local = ThreadingHTTPServer(("127.0.0.1", 0), Local)
        threading.Thread(target=self.local.serve_forever, daemon=True).start()
        self.hub = FakeSwarmd()
        self.server = await asyncio.start_server(self.hub.serve, "127.0.0.1", 0)
        link.HOME = home
        link.SWARMD = "ws://127.0.0.1:%d" % self.server.sockets[0].getsockname()[1]
        link.LOCAL = ("127.0.0.1", self.local.server_address[1])
        self.task = asyncio.create_task(link.Link("box").run())
        self.hello, _ = await self.hub.until("hello")

    async def asyncTearDown(self):
        self.task.cancel()
        self.server.close()
        self.local.shutdown()
        self.local.server_close()
        self.dir.cleanup()

    def start(self, turn, text, session_id=None, model="default"):
        self.hub.send({"type": "send", "agent": "a", "turn": turn, "engine": "claude-code", "cwd": self.dir.name, "model": model,
                       "session_id": session_id, "text": text})

    async def test_hello_says_what_this_machine_offers(self):
        self.assertEqual(self.hello["engines"], {"claude-code": {"models": ["default", "haiku"], "default": "default"}})
        self.assertEqual(self.hello["busy"], [])

    async def test_a_turn_is_the_runners_conversation_reported_as_steps(self):
        Local.looks = 0
        self.start(1, "hi")
        end, seen = await self.hub.until("turn_end", 20)
        self.assertEqual((end["stop"], Local.made["agent"], Local.made["engine"]), ("end_turn", "a", "claude"))
        self.assertEqual(next(m for m in seen if m["type"] == "session")["session_id"], "h1")
        steps = {m["key"]: (m["role"], m.get("tool"), m["text"]) for m in seen if m["type"] == "step"}
        self.assertEqual(steps, {"h-s2": ("tool", "run", "run\nls"), "h-s3": ("assistant", None, "done")})

    async def test_a_turn_whose_input_never_reached_the_runner_says_so(self):
        dead = socket.socket()
        dead.bind(("127.0.0.1", 0))
        port = dead.getsockname()[1]
        dead.close()  # nothing listens there: every connect is refused
        self.addCleanup(setattr, link, "LOCAL", link.LOCAL)
        self.addCleanup(setattr, link, "REACH", link.REACH)
        link.LOCAL, link.REACH = ("127.0.0.1", port), 1
        self.start(1, "hi")
        end, _ = await self.hub.until("turn_end", 20)
        self.assertEqual((end["stop"], end["undelivered"]), ("error", True))

    async def test_a_turn_started_from_the_app_is_reported_too(self):
        Local.looks, Local.own = 0, True
        self.addCleanup(setattr, Local, "own", False)
        end, seen = await self.hub.until("own_end", 20)
        self.assertEqual([m["type"] for m in seen][0], "own_turn")
        self.assertTrue(all(m["session_id"] == "h1" and "agent" not in m for m in seen))
        steps = {m["key"]: (m["role"], m["text"]) for m in seen if m["type"] == "step"}
        self.assertEqual(steps, {"h-s1": ("user", "hi"), "h-s2": ("tool", "run\nls"), "h-s3": ("assistant", "done")})

    async def test_his_message_is_kept_when_it_reaches_the_transcript_after_the_turn_starts(self):
        Local.looks, Local.own, Local.late = 0, True, True
        self.addCleanup(setattr, Local, "own", False)
        self.addCleanup(setattr, Local, "late", False)
        _, seen = await self.hub.until("own_end", 20)
        steps = [(m["key"], m["role"]) for m in seen if m["type"] == "step"]
        self.assertEqual(steps, [("h-s1", "user"), ("h-s2", "tool"), ("h-s3", "assistant")])

    async def test_app_requests_are_carried_to_the_runner(self):
        self.hub.send({"type": "http", "id": 7, "method": "GET", "path": "/v1/sessions?x=1", "chunks": 0})
        head, _ = await self.hub.until("http_head")
        body, _ = await self.hub.until("http_body")
        await self.hub.until("http_end")
        self.assertEqual((head["id"], head["status"], head["headers"]["Content-Type"]), (7, 200, "application/json"))
        self.assertEqual(json.loads(base64.b64decode(body["data"])), {"path": "/v1/sessions?x=1"})
        self.hub.send({"type": "http", "id": 8, "method": "POST", "path": "/v1/asr/audio", "content_type": "application/octet-stream", "chunks": 2})
        self.hub.send({"type": "http_data", "id": 8, "data": base64.b64encode(b"ab").decode()})
        self.hub.send({"type": "http_data", "id": 8, "data": base64.b64encode(b"cde").decode()})
        head, _ = await self.hub.until("http_head")
        body, _ = await self.hub.until("http_body")
        self.assertEqual(head["status"], 201)
        self.assertEqual(json.loads(base64.b64decode(body["data"])), {"got": 5, "type": "application/octet-stream"})


    async def test_an_event_stream_goes_in_batches_without_its_keepalives(self):
        self.hub.send({"type": "http", "id": 9, "method": "GET", "path": "/v1/events?v=3", "chunks": 0})
        _, seen = await self.hub.until("http_end")
        bodies = [base64.b64decode(m["data"]) for m in seen if m["type"] == "http_body"]
        self.assertEqual(bodies, [b'data: {"n": 1}\n\ndata: {"n": 2}\n\n'])


if __name__ == "__main__":
    unittest.main()
