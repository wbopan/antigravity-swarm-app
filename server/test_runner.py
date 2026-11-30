import base64
import http.client
import json
import os
from urllib.parse import quote
import sqlite3
import struct
import tempfile
import threading
import time
import types
import unittest
from unittest import mock
import urllib.parse
import zlib
from http.server import ThreadingHTTPServer

import runner


def _varint(value):
    out = bytearray()
    v = int(value)
    while True:
        b = v & 0x7F
        v >>= 7
        if v:
            out.append(b | 0x80)
        else:
            out.append(b)
            break
    return bytes(out)


def _pb_varint(field, value):
    return _varint((field << 3) | 0) + _varint(value)


def _pb_bytes(field, data):
    if isinstance(data, str):
        data = data.encode("utf-8")
    return _varint((field << 3) | 2) + _varint(len(data)) + data


def _make_png(rgb=(255, 0, 0)):
    w = h = 4
    raw = b"".join(b"\x00" + bytes(rgb) * w for _ in range(h))

    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data) & 0xFFFFFFFF)

    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0))
        + chunk(b"IDAT", zlib.compress(raw))
        + chunk(b"IEND", b"")
    )


def _make_jpeg_bytes():
    return b"\xff\xd8\xff\xe0\x00\x10JFIF\x00\x01\x01\x00\x00\x01\x00\x01\x00\x00\xff\xd9"


def _make_webp_bytes():
    return b"RIFF\x10\x00\x00\x00WEBPVP8 \x04\x00\x00\x00\x00\x00\x00\x00"


def _make_user_step(text="", medias=None, ts=1795220138):
    # f5.f1.f1 = timestamp
    meta = _pb_bytes(1, _pb_varint(1, ts))
    u_parts = []
    if text:
        u_parts.append(_pb_bytes(2, text))
    for m in medias or []:
        m_parts = []
        if "mime" in m and m["mime"] is not None:
            m_parts.append(_pb_bytes(1, m["mime"]))
        if "inline" in m and m["inline"] is not None:
            m_parts.append(_pb_bytes(2, m["inline"]))
        if "name" in m and m["name"] is not None:
            m_parts.append(_pb_bytes(4, m["name"]))
        if "path" in m and m["path"] is not None:
            m_parts.append(_pb_bytes(5, m["path"]))
        if "thumb" in m and m["thumb"] is not None:
            m_parts.append(_pb_bytes(6, m["thumb"]))
        u_parts.append(_pb_bytes(9, b"".join(m_parts)))
    return _pb_varint(1, 14) + _pb_varint(4, 3) + _pb_bytes(5, meta) + _pb_bytes(19, b"".join(u_parts))


def _make_planner_step(thought="", answer="", ts=1795220140):
    meta = _pb_bytes(1, _pb_varint(1, ts))
    p_parts = []
    if answer:
        p_parts.append(_pb_bytes(1, answer))
    if thought:
        p_parts.append(_pb_bytes(3, thought))
    return _pb_varint(1, 15) + _pb_varint(4, 3) + _pb_bytes(5, meta) + _pb_bytes(20, b"".join(p_parts))


def _make_tool_step(name="run_command", args=None, verb="Ran", icon="terminal", summary="echo hi",
                    command=None, cwd="/tmp", output="ok", exit_code=0, ts=1795220142, times=None):
    call = _pb_bytes(2, name) + _pb_bytes(3, json.dumps(args or {}))
    meta = _pb_bytes(1, _pb_varint(1, ts)) + _pb_bytes(4, call)
    for field, (sec, nanos) in (times or {}).items():
        meta += _pb_bytes(field, _pb_varint(1, sec) + _pb_varint(2, nanos))
    render_parts = [
        _pb_bytes(5, verb),
        _pb_bytes(6, icon),
        _pb_bytes(9, summary),
    ]
    if command is not None:
        cmd = _pb_bytes(1, command) + _pb_bytes(2, cwd) + _pb_varint(3, exit_code) + _pb_bytes(4, output)
        render_parts.append(_pb_bytes(10, _pb_bytes(3, cmd)))
    else:
        render_parts.append(_pb_bytes(10, _pb_bytes(1, output)))
    result = _pb_bytes(1, output) + _pb_bytes(3, b"".join(render_parts))
    return _pb_varint(1, 132) + _pb_varint(4, 3) + _pb_bytes(5, meta) + _pb_bytes(140, _pb_bytes(2, result))


def _write_db(path, steps):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    con = sqlite3.connect(path)
    try:
        con.execute("create table if not exists steps (idx integer primary key, step_type integer, status integer, step_payload blob)")
        con.executemany("insert or replace into steps (idx, step_type, status, step_payload) values (?, ?, ?, ?)", steps)
        con.commit()
    finally:
        con.close()


class _RunnerHTTPTestBase(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name
        self.cli_dir = os.path.join(self.root, "antigravity-cli")
        self.app_dir = os.path.join(self.root, "antigravity")
        self.state_dir = os.path.join(self.root, "runner-state")
        self.uploads_dir = os.path.join(self.state_dir, "uploads")
        os.makedirs(os.path.join(self.cli_dir, "conversations"), exist_ok=True)
        os.makedirs(os.path.join(self.app_dir, "conversations"), exist_ok=True)
        os.makedirs(self.uploads_dir, exist_ok=True)

        self._orig = {
            "DIRS": runner.DIRS,
            "STATE": runner.STATE,
            "UPLOADS": runner.UPLOADS,
            "MODELS_CACHE": runner.MODELS_CACHE,
            "ORGANIZE": runner.ORGANIZE,
            "SETTINGS_FILE": runner.SETTINGS_FILE,
            "INSTRUCTIONS_FILE": runner.INSTRUCTIONS_FILE,
            "RULES_DIR": runner.RULES_DIR,
            "TELEMETRY": runner.TELEMETRY,
            "STORE": runner.STORE,
            "ACP": runner.ACP,
            "EVENTS": runner.EVENTS,
            "now": runner.now,
        }

        runner.DIRS = {"cli": self.cli_dir, "app": self.app_dir}
        runner.STATE = self.state_dir
        runner.UPLOADS = self.uploads_dir
        runner.MODELS_CACHE = os.path.join(self.state_dir, "models.json")
        runner.ORGANIZE = os.path.join(self.state_dir, "organize.json")
        runner.SETTINGS_FILE = os.path.join(self.cli_dir, "settings.json")
        runner.INSTRUCTIONS_FILE = os.path.join(self.state_dir, "gemini", "AGENTS.md")
        runner.RULES_DIR = os.path.join(self.state_dir, "gemini", "config", "rules")
        runner.TELEMETRY = runner.Telemetry(os.path.join(self.state_dir, "telemetry.db"))
        runner.EVENTS = runner.Events()
        runner.STORE = runner.Store()
        self.acp_calls = []
        self.acp_notifies = []
        fake_acp = runner.Acp(runner.STORE.on_notify, runner.STORE.on_request)
        fake_acp.caps = {"image": True, "audio": False, "embeddedContext": True}
        fake_acp.ready.set()

        def fake_call(method, params, timeout=600, ready=True):
            self.acp_calls.append((method, params))
            if method == "session/load":
                return {}
            return {"stopReason": "end_turn"}

        def fake_notify(method, params):
            self.acp_notifies.append((method, params))

        fake_acp.call = fake_call
        fake_acp.notify = fake_notify
        pool = runner.AcpPool(runner.STORE.on_notify, runner.STORE.on_request)
        pool.get = lambda folder: fake_acp
        pool.procs = lambda: [fake_acp]
        self.fake_acp = fake_acp
        runner.ACP = pool

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), runner.Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)
        for k, v in self._orig.items():
            setattr(runner, k, v)
        self.tmp.cleanup()

    def request(self, method, path, body=None, headers=None):
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=10)
        try:
            hdrs = dict(headers or {})
            if body is not None and isinstance(body, (dict, list)):
                body = json.dumps(body).encode("utf-8")
                hdrs.setdefault("Content-Type", "application/json")
            conn.request(method, path, body=body, headers=hdrs)
            resp = conn.getresponse()
            data = resp.read()
            return resp.status, dict(resp.getheaders()), data
        finally:
            conn.close()

    def test_workers_share_their_coordinators_agy_process(self):
        coord = runner.STORE.get("coord-1", "cli")
        coord.cwd = "/repo/a"
        worker = runner.STORE.get("worker-1", "cli")
        worker.meta["parent"] = "coord-1"
        worker.meta["cwd"] = "/home/x/.gemini/antigravity-cli/worktrees/coord-1/swarm-w1-a"
        other = runner.STORE.get("chat-2", "cli")
        other.cwd = "/repo/b"
        self.assertEqual(runner.STORE.acp_folder("worker-1"), "/repo/a")
        self.assertEqual(runner.STORE.acp_folder("chat-2"), "/repo/b")
        self.assertEqual(runner.STORE.acp_folder(None, "/repo/c"), "/repo/c")
        self.assertEqual(runner.STORE.acp_folder("unknown"), runner.HOME)

    def test_local_file_reads_text_by_path(self):
        path = os.path.join(self.tmp.name, "rules dir", "style.md")
        os.makedirs(os.path.dirname(path))
        with open(path, "w") as f:
            f.write("one\ntwo\n")
        status, _, data = self.request("GET", "/v1/file?path=" + quote(path))
        self.assertEqual(status, 200)
        body = json.loads(data)
        self.assertEqual(body["text"], "one\ntwo\n")
        self.assertEqual(body["name"], "style.md")
        self.assertFalse(body["truncated"])
        status, _, data = self.request("GET", "/v1/file?path=" + quote("file://" + quote(path)))
        self.assertEqual(json.loads(data)["text"], "one\ntwo\n")
        status, _, _ = self.request("GET", "/v1/file?path=" + quote(path + ".missing"))
        self.assertEqual(status, 404)
        with open(path, "wb") as f:
            f.write(b"\x00\x01binary")
        status, _, _ = self.request("GET", "/v1/file?path=" + quote(path))
        self.assertEqual(status, 400)

    def test_fs_serves_files_by_path(self):
        site = os.path.join(self.tmp.name, "my site")
        os.makedirs(os.path.join(site, "js"))
        with open(os.path.join(site, "index.html"), "w") as f:
            f.write("<script src='js/app.js'></script>")
        with open(os.path.join(site, "js", "app.js"), "w") as f:
            f.write("fetch('http://localhost:8000/api')")
        base = "/v1/fs" + quote(site)
        status, headers, data = self.request("GET", base + "/index.html")
        self.assertEqual(status, 200)
        self.assertIn("text/html", headers.get("Content-Type"))
        self.assertIn(b"js/app.js", data)
        status, headers, data = self.request("GET", base + "/js/app.js")
        self.assertEqual(status, 200)
        self.assertIn("javascript", headers.get("Content-Type"))
        status, headers, _ = self.request("GET", base)
        self.assertEqual(status, 301)
        self.assertEqual(headers.get("Location"), base + "/")
        status, _, data = self.request("GET", base + "/")
        self.assertEqual(status, 200)
        self.assertIn(b"js/app.js", data)
        status, _, _ = self.request("GET", base + "/missing.html")
        self.assertEqual(status, 404)

    def test_instructions_round_trip(self):
        status, _, data = self.request("GET", "/v1/instructions")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(data)["text"], "")
        status, _, data = self.request("POST", "/v1/instructions", {"text": "Reply in Chinese.\r\nBe brief."})
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(data)["text"], "Reply in Chinese.\nBe brief.")
        with open(runner.INSTRUCTIONS_FILE) as f:
            self.assertEqual(f.read(), "Reply in Chinese.\nBe brief.")
        status, _, _ = self.request("POST", "/v1/instructions", {"text": "x" * (runner.INSTRUCTIONS_MAX + 1)})
        self.assertEqual(status, 400)
        status, _, data = self.request("POST", "/v1/instructions", {"text": "  \n"})
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(data)["text"], "")
        self.assertFalse(os.path.exists(runner.INSTRUCTIONS_FILE))

    def test_rules(self):
        status, _, data = self.request("GET", "/v1/rules")
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(data)["rules"], [])
        os.makedirs(runner.RULES_DIR)
        with open(os.path.join(runner.RULES_DIR, "coordinator.md"), "w") as f:
            f.write("---\ntrigger: always_on\ndescription: swarm\n---\n# Coordinator\nBe brief.\n")
        with open(os.path.join(runner.RULES_DIR, "plain.md"), "w") as f:
            f.write("No frontmatter.\n")
        with open(os.path.join(runner.RULES_DIR, "notes.txt"), "w") as f:
            f.write("ignored")
        listed = json.loads(self.request("GET", "/v1/rules")[2])["rules"]
        self.assertEqual([(r["name"], r["trigger"]) for r in listed], [("coordinator.md", "always_on"), ("plain.md", "")])

        got = json.loads(self.request("GET", "/v1/rules/coordinator.md")[2])
        self.assertEqual(got["body"], "# Coordinator\nBe brief.\n")
        # Editing the body keeps the frontmatter, other keys included.
        status, _, data = self.request("POST", "/v1/rules/coordinator.md", {"body": "Be briefer.\r\n"})
        self.assertEqual(status, 200)
        with open(os.path.join(runner.RULES_DIR, "coordinator.md")) as f:
            self.assertEqual(f.read(), "---\ntrigger: always_on\ndescription: swarm\n---\n\nBe briefer.\n")
        # Turning the trigger off removes only that key; on a file without frontmatter it adds one.
        self.request("POST", "/v1/rules/coordinator.md", {"trigger": ""})
        with open(os.path.join(runner.RULES_DIR, "coordinator.md")) as f:
            self.assertEqual(f.read(), "---\ndescription: swarm\n---\n\nBe briefer.\n")
        got = json.loads(self.request("POST", "/v1/rules/plain.md", {"trigger": "always_on"})[2])
        self.assertEqual((got["trigger"], got["body"]), ("always_on", "No frontmatter.\n"))
        got = json.loads(self.request("POST", "/v1/rules/plain.md", {"trigger": ""})[2])
        with open(os.path.join(runner.RULES_DIR, "plain.md")) as f:
            self.assertEqual(f.read(), "No frontmatter.\n")

        # Create: always on by default, refused when the name is taken; updating a missing file is 404.
        status, _, data = self.request("POST", "/v1/rules/style", {"create": True, "body": "Hi"})
        self.assertEqual(status, 200)
        self.assertEqual(json.loads(data)["name"], "style.md")
        with open(os.path.join(runner.RULES_DIR, "style.md")) as f:
            self.assertEqual(f.read(), "---\ntrigger: always_on\n---\n\nHi")
        self.assertEqual(self.request("POST", "/v1/rules/style.md", {"create": True})[0], 400)
        self.assertEqual(self.request("POST", "/v1/rules/missing.md", {"body": "x"})[0], 404)
        self.assertEqual(self.request("POST", "/v1/rules/..%2Fescape.md", {"create": True})[0], 400)
        self.assertEqual(self.request("POST", "/v1/rules/big.md", {"create": True, "body": "x" * runner.INSTRUCTIONS_MAX})[0], 400)

        # Delete into the runner's own folder.
        status, _, data = self.request("DELETE", "/v1/rules/style.md")
        self.assertEqual(status, 200)
        self.assertEqual([r["name"] for r in json.loads(data)["rules"]], ["coordinator.md", "plain.md"])
        trashed = os.listdir(os.path.join(runner.STATE, "deleted-rules"))
        self.assertEqual(len(trashed), 1)
        self.assertTrue(trashed[0].endswith("-style.md"))
        self.assertEqual(self.request("DELETE", "/v1/rules/voice.md")[0], 404)

    def _create_cli_session(self, sid, steps):
        db_path = os.path.join(self.cli_dir, "conversations", sid + ".db")
        _write_db(db_path, steps)
        return runner.STORE.get(sid, "cli")

    def _create_app_session(self, sid, steps):
        db_path = os.path.join(self.app_dir, "conversations", sid + ".db")
        _write_db(db_path, steps)
        return runner.STORE.get(sid, "app")


class AuthAndReadOnlyTest(_RunnerHTTPTestBase):
    def test_read_only_state_is_a_temporary_copy(self):
        with tempfile.TemporaryDirectory() as live:
            with open(os.path.join(live, "organize.json"), "w") as f:
                f.write('{"sections": ["Mine"]}')
            with mock.patch.object(runner, "DEFAULT_STATE", live), mock.patch.object(runner, "NO_AGY", True), \
                    mock.patch.dict(os.environ, {}, clear=False):
                os.environ.pop("RUNNER_STATE", None)
                snap = runner.state_dir()
                try:
                    self.assertNotEqual(os.path.realpath(snap), os.path.realpath(live))
                    with open(os.path.join(snap, "organize.json")) as f:
                        self.assertEqual(json.load(f), {"sections": ["Mine"]})
                finally:
                    import shutil
                    shutil.rmtree(snap, ignore_errors=True)
                os.environ["RUNNER_STATE"] = "~/elsewhere"
                self.assertEqual(runner.state_dir(), os.path.expanduser("~/elsewhere"))
            with mock.patch.object(runner, "DEFAULT_STATE", live), mock.patch.object(runner, "NO_AGY", False), \
                    mock.patch.dict(os.environ, {}, clear=False):
                os.environ.pop("RUNNER_STATE", None)
                self.assertEqual(runner.state_dir(), live)

    def test_token_as_header_query_or_cookie(self):
        with mock.patch.object(runner, "TOKEN", "s3cret"):
            self.assertEqual(self.request("GET", "/v1/health")[0], 401)
            self.assertEqual(self.request("GET", "/v1/health", headers={"Authorization": "Bearer nope"})[0], 401)
            self.assertEqual(self.request("GET", "/v1/health?token=nope")[0], 401)
            self.assertEqual(self.request("POST", "/v1/sections", body={"sections": ["A"]})[0], 401)
            code, headers, _ = self.request("GET", "/v1/health", headers={"Authorization": "Bearer s3cret"})
            self.assertEqual(code, 200)
            self.assertNotIn("Set-Cookie", headers)
            code, headers, _ = self.request("GET", "/v1/health?token=s3cret")
            self.assertEqual(code, 200)
            cookie = headers["Set-Cookie"]
            self.assertTrue(cookie.startswith("agentix_token=s3cret;"), cookie)
            self.assertIn("HttpOnly", cookie)
            self.assertEqual(self.request("GET", "/v1/health", headers={"Cookie": "a=b; agentix_token=s3cret"})[0], 200)
            self.assertEqual(self.request("GET", "/v1/health", headers={"Cookie": "agentix_token=nope"})[0], 401)
        self.assertEqual(self.request("GET", "/v1/health")[0], 200)  # no token configured: open

    def test_read_only_runner_refuses_what_drives_agents_or_writes_outside_state(self):
        s = self._create_cli_session("ro-1", [(0, 14, 3, _make_user_step(text="start"))])
        s.read_db()
        with mock.patch.object(runner, "NO_AGY", True):
            for method, path, body in (("POST", "/v1/sessions", {"text": "hi"}),
                                       ("POST", "/v1/sessions/ro-1/messages", {"text": "hi"}),
                                       ("POST", "/v1/sessions/ro-1/cancel", {}),
                                       ("POST", "/v1/settings", {"agentMode": "auto"}),
                                       ("POST", "/v1/instructions", {"text": "x"}),
                                       ("POST", "/v1/rules/style", {"body": "x", "create": True}),
                                       ("POST", "/v1/plugins/some", {"enabled": True}),
                                       ("DELETE", "/v1/rules/style", None)):
                self.assertEqual(self.request(method, path, body=body)[0], 409, path)
            self.assertEqual(self.request("POST", "/v1/sections", body={"sections": ["A"]})[0], 200)
            self.assertEqual(self.request("POST", "/v1/sessions/ro-1/read", body={})[0], 200)
            self.assertEqual(self.request("GET", "/v1/sessions")[0], 200)
            pool = runner.AcpPool(runner.STORE.on_notify, runner.STORE.on_request)
            with self.assertRaises(runner.AcpError):
                pool.get("/tmp")
            with self.assertRaises(runner.AcpError):
                runner.ClaudePool().get()


class SidebarListTest(_RunnerHTTPTestBase):
    def test_pinned_chats_keep_pin_order_when_messages_arrive(self):
        t0 = int(time.time())
        a, b, c = "pin-a", "pin-b", "pin-c"
        for i, sid in enumerate((a, b, c)):
            self._create_cli_session(sid, [(0, 14, 3, _make_user_step(sid, ts=t0 - 300 + i))]).read_db()
        runner.STORE.scan()
        self.assertEqual(self.request("POST", f"/v1/sessions/{a}/organize", body={"pinned": 1795000001.0})[0], 200)
        self.assertEqual(self.request("POST", f"/v1/sessions/{b}/organize", body={"pinned": 1795000002.0})[0], 200)

        def order():
            return [x["id"] for x in json.loads(self.request("GET", "/v1/sessions")[2])["sessions"]]

        self.assertEqual(order()[:3], [a, b, c])
        # A newer message in the second pinned chat does not lift it over the first.
        self._create_cli_session(b, [(0, 14, 3, _make_user_step(b, ts=t0 - 300)),
                                     (1, 14, 3, _make_user_step("again", ts=t0))]).read_db()
        runner.STORE.scan()
        self.assertEqual(order()[:3], [a, b, c])
        self.assertEqual(self.request("POST", f"/v1/sessions/{a}/organize", body={"pinned": False})[0], 200)
        self.assertEqual(order()[:1], [b])

        # A pin an older app sent as `true` gets a time once, keeping the place it had, and keeps it after.
        self.assertEqual(self.request("POST", f"/v1/sessions/{c}/organize", body={"pinned": True})[0], 200)
        self.assertEqual(order()[:2], [c, b])
        self.assertEqual(runner.STORE.org["sessions"][c]["pinned"], 1.0)
        self._create_cli_session(a, [(0, 14, 3, _make_user_step(a, ts=t0 - 300)),
                                     (1, 14, 3, _make_user_step("later", ts=t0 + 5))]).read_db()
        runner.STORE.scan()
        self.assertEqual(order()[:3], [c, b, a])

    def test_archived_list_and_worker_rename(self):
        t0 = int(time.time())
        coord, worker, old = "side-coord-1", "side-worker-1", "side-old-1"
        for sid in (coord, worker, old):
            self._create_cli_session(sid, [(0, 14, 3, _make_user_step(sid, ts=t0 - 30))]).read_db()
        swarm_dir = os.path.join(self.cli_dir, "brain", coord, ".system_generated", "swarm")
        os.makedirs(swarm_dir, exist_ok=True)
        with open(os.path.join(swarm_dir, "members.json"), "w") as f:
            json.dump({"title": "S", "members": {"worker-1": {"conversation_id": worker, "phase": "RUNNING"}}}, f)
        runner.STORE.scan()

        self.assertEqual(self.request("POST", f"/v1/sessions/{old}/organize", body={"archived": True})[0], 200)
        code, _, raw = self.request("GET", "/v1/sessions")
        self.assertEqual(code, 200)
        listing = json.loads(raw)
        self.assertNotIn(old, [x["id"] for x in listing["sessions"]])
        self.assertEqual([x["id"] for x in listing["archived"]], [old])

        self.assertEqual(self.request("POST", f"/v1/sessions/{worker}/organize", body={"title": "Planner"})[0], 200)
        member = runner.STORE.swarm_detail(coord)["members"][0]
        self.assertEqual((member["name"], member["title"]), ("worker-1", "Planner"))
        self.assertEqual(runner.STORE.get(worker).title, "Planner")

        # A pinned worker is listed under its coordinator for every device, newest pin last.
        self.assertEqual(self.request("POST", f"/v1/sessions/{worker}/organize", body={"pinned": 1795000000.5})[0], 200)
        listing = json.loads(self.request("GET", "/v1/sessions")[2])
        row = next(x for x in listing["sessions"] if x["id"] == coord)
        self.assertEqual(row["pinned_workers"], [{"id": worker, "name": "Planner", "unread_at": 0.0, "read_at": row["pinned_workers"][0]["read_at"], "asking": False}])
        self.assertEqual(self.request("POST", f"/v1/sessions/{worker}/organize", body={"pinned": False})[0], 200)
        listing = json.loads(self.request("GET", "/v1/sessions")[2])
        self.assertEqual(next(x for x in listing["sessions"] if x["id"] == coord)["pinned_workers"], [])


class DefaultModelTest(_RunnerHTTPTestBase):
    def _new(self, model):
        calls = []

        def call(method, params, timeout=None):
            calls.append((method, params))
            if method == "session/new":
                return {"sessionId": "fresh-%d" % len(calls), "models": {
                    "availableModels": [{"modelId": "m-high", "name": "M (High)"}, {"modelId": "m-medium", "name": "M (Medium)"}],
                    "currentModelId": "m-high"}}
            return {}

        runner.ACP.call = call
        runner.STORE.default_model = "m-medium"
        s = runner.STORE.new_session("", None, model)
        return s, [p["modelId"] for m, p in calls if m == "session/set_model"]

    def test_new_session_without_model_uses_default(self):
        s, set_to = self._new(None)
        self.assertEqual(set_to, ["m-medium"])
        self.assertEqual(s.model, "m-medium")

    def test_explicit_model_wins(self):
        s, set_to = self._new("m-high")
        self.assertEqual(set_to, [])
        self.assertEqual(s.model, "m-high")


class RunnerMediaTest(_RunnerHTTPTestBase):
    def test_cli_media_decode_and_serve_and_fallback(self):
        sid = "cli-sess-1"
        png_disk = _make_png((10, 200, 30))
        png_inline = _make_png((255, 0, 0))
        upload_dir = os.path.join(self.cli_dir, "brain", sid, ".user_uploaded")
        os.makedirs(upload_dir, exist_ok=True)
        disk_file = os.path.join(upload_dir, "uploaded_media_1795220138589.png")
        with open(disk_file, "wb") as f:
            f.write(png_disk)

        payload = _make_user_step(
            text="What colour is the attached image?",
            medias=[{"mime": "image/png", "inline": png_inline, "path": disk_file}],
        )
        self._create_cli_session(sid, [(6, 14, 3, payload)])

        code, _, raw = self.request("GET", f"/v1/sessions/{sid}")
        self.assertEqual(code, 200)
        doc = json.loads(raw)
        items = doc["session"]["items"]
        self.assertEqual(len(items), 1)
        it = items[0]
        self.assertEqual(it["id"], "s6")
        self.assertEqual(it["text"], "What colour is the attached image?")
        self.assertEqual(it["attachments"], ["uploaded_media_1795220138589.png"])
        self.assertEqual(
            it["media"],
            [
                {
                    "id": "s6-0",
                    "name": "uploaded_media_1795220138589.png",
                    "mime": "image/png",
                    "url": f"/v1/sessions/{sid}/media/s6/0",
                    "thumbUrl": f"/v1/sessions/{sid}/media/s6/0?thumb=1",
                }
            ],
        )

        # Prefers disk file f5
        code, hdrs, data = self.request("GET", f"/v1/sessions/{sid}/media/s6/0")
        self.assertEqual(code, 200)
        self.assertEqual(data, png_disk)
        self.assertEqual(hdrs.get("Content-Type"), "image/png")
        self.assertIn("immutable", hdrs.get("Cache-Control", ""))
        self.assertNotIn("Content-Encoding", hdrs)

        # Numeric step without "s" prefix also accepted
        code, _, data = self.request("GET", f"/v1/sessions/{sid}/media/6/0")
        self.assertEqual(code, 200)
        self.assertEqual(data, png_disk)

        # Remove disk file -> falls back to inline f2
        os.remove(disk_file)
        code, hdrs, data = self.request("GET", f"/v1/sessions/{sid}/media/s6/0")
        self.assertEqual(code, 200)
        self.assertEqual(data, png_inline)
        self.assertEqual(hdrs.get("Content-Type"), "image/png")

    def test_app_media_decode_and_thumb_magic_mime(self):
        sid = "app-sess-1"
        png_disk = _make_png((0, 0, 255))
        jpeg_thumb = _make_jpeg_bytes()
        upload_dir = os.path.join(self.app_dir, "brain", sid, ".user_uploaded")
        os.makedirs(upload_dir, exist_ok=True)
        disk_file = os.path.join(upload_dir, "media_1795224199224_ad8dcde0.png")
        with open(disk_file, "wb") as f:
            f.write(png_disk)

        payload = _make_user_step(
            text="check screenshot",
            medias=[
                {
                    "mime": "image/png",
                    "inline": b"",
                    "name": "image.png",
                    "path": disk_file,
                    "thumb": jpeg_thumb,
                }
            ],
        )
        self._create_app_session(sid, [(461, 14, 3, payload)])

        code, _, raw = self.request("GET", f"/v1/sessions/{sid}")
        self.assertEqual(code, 200)
        it = json.loads(raw)["session"]["items"][0]
        self.assertEqual(it["media"][0]["name"], "image.png")
        self.assertEqual(it["media"][0]["mime"], "image/png")
        self.assertEqual(it["attachments"], ["image.png"])

        # Original returns full PNG from f5
        code, hdrs, data = self.request("GET", f"/v1/sessions/{sid}/media/s461/0")
        self.assertEqual(code, 200)
        self.assertEqual(data, png_disk)
        self.assertEqual(hdrs.get("Content-Type"), "image/png")

        # ?thumb=1 returns f6 JPEG with sniffed image/jpeg Content-Type (NOT f1 image/png!)
        code, hdrs, data = self.request("GET", f"/v1/sessions/{sid}/media/s461/0?thumb=1")
        self.assertEqual(code, 200)
        self.assertEqual(data, jpeg_thumb)
        self.assertEqual(hdrs.get("Content-Type"), "image/jpeg")
        self.assertNotIn("Content-Encoding", hdrs)

        # If f5 disappears and f2 is empty, non-thumb falls back to f6 with sniffed image/jpeg
        os.remove(disk_file)
        code, hdrs, data = self.request("GET", f"/v1/sessions/{sid}/media/s461/0")
        self.assertEqual(code, 200)
        self.assertEqual(data, jpeg_thumb)
        self.assertEqual(hdrs.get("Content-Type"), "image/jpeg")

    def test_image_only_message_retained_with_title_and_preview_fallback(self):
        sid_one = "img-only-1"
        sid_two = "img-only-2"
        png = _make_png((255, 128, 0))
        webp = _make_webp_bytes()

        self._create_cli_session(
            sid_one,
            [(0, 14, 3, _make_user_step(text="", medias=[{"mime": "image/png", "inline": png}]))],
        )
        self._create_cli_session(
            sid_two,
            [
                (
                    0,
                    14,
                    3,
                    _make_user_step(
                        text="",
                        medias=[
                            {"mime": "image/png", "inline": png},
                            {"mime": "image/webp", "inline": webp},
                        ],
                    ),
                )
            ],
        )

        code, _, raw = self.request("GET", f"/v1/sessions/{sid_one}")
        self.assertEqual(code, 200)
        s1 = json.loads(raw)["session"]
        self.assertEqual(len(s1["items"]), 1)
        self.assertEqual(s1["items"][0]["text"], "")
        self.assertEqual(s1["items"][0]["media"][0]["name"], "image-1.png")
        self.assertEqual(s1["title"], "Image")
        self.assertEqual(s1["preview"], "Image")

        code, _, raw = self.request("GET", f"/v1/sessions/{sid_two}")
        self.assertEqual(code, 200)
        s2 = json.loads(raw)["session"]
        self.assertEqual(len(s2["items"]), 1)
        self.assertEqual(len(s2["items"][0]["media"]), 2)
        self.assertEqual(s2["items"][0]["media"][1]["name"], "image-2.webp")
        self.assertEqual(s2["title"], "2 images")
        self.assertEqual(s2["preview"], "2 images")

        listed_ids = [x["id"] for x in runner.STORE.list()]
        self.assertIn(sid_one, listed_ids)
        self.assertIn(sid_two, listed_ids)

    def test_send_same_second_duplicate_names_uploads_and_db_handoff(self):
        sid = "cli-live-1"
        s = self._create_cli_session(sid, [])
        s.loaded = True
        s.turn = True  # keep queued so we can inspect pending live<N> before _prompt runs

        png1 = _make_png((255, 0, 0))
        png2 = _make_png((0, 255, 0))
        txt = b"hello attachment"
        runner.now = lambda: 1795229999.12

        body = {
            "text": "",
            "attachments": [
                {"name": "image.png", "mime": "image/png", "data": base64.b64encode(png1).decode()},
                {"name": "image.png", "mime": "image/png", "data": base64.b64encode(png2).decode()},
                {"name": "../notes.txt", "mime": "text/plain", "data": base64.b64encode(txt).decode()},
            ],
        }
        code, _, raw = self.request("POST", f"/v1/sessions/{sid}/messages", body=body)
        self.assertEqual(code, 202)
        item = json.loads(raw)["item"]
        self.assertTrue(item["id"].startswith("live"))
        self.assertEqual(item["attachments"], ["image.png", "image.png", "notes.txt"])
        self.assertEqual(len(item["media"]), 2)
        self.assertEqual(item["media"][0]["id"], f"{item['id']}-0")
        self.assertEqual(item["media"][1]["id"], f"{item['id']}-1")
        self.assertNotEqual(item["media"][0]["url"], item["media"][1]["url"])
        self.assertEqual(item["media"][0]["url"], item["media"][0]["thumbUrl"])

        # Both distinct images served via /uploads/ without overwriting each other
        c1, h1, d1 = self.request("GET", item["media"][0]["url"])
        c2, h2, d2 = self.request("GET", item["media"][1]["url"])
        self.assertEqual((c1, d1, h1.get("Content-Type")), (200, png1, "image/png"))
        self.assertEqual((c2, d2, h2.get("Content-Type")), (200, png2, "image/png"))
        self.assertIn("immutable", h1.get("Cache-Control", ""))
        self.assertNotIn("Content-Encoding", h1)

        # Prompt has 2 ACP image blocks + 1 text block for non-image file
        prompt = s.sent[item["id"]]
        self.assertEqual(len(prompt), 3)
        self.assertEqual(prompt[0]["type"], "image")
        self.assertEqual(prompt[1]["type"], "image")
        self.assertEqual(prompt[2]["type"], "text")
        self.assertIn("Attachment notes.txt is saved at", prompt[2]["text"])

        # Simulate _prompt dispatching the queued item and agy writing step_type=14 into .db
        # -> live item drops and s0 takes over seamlessly
        for q in s.queue:
            q.pop("queued", None)
        s.queue.clear()
        db_payload = _make_user_step(
            text="",
            medias=[
                {"mime": "image/png", "inline": png1, "name": "image.png"},
                {"mime": "image/png", "inline": png2, "name": "image.png"},
            ],
        )
        _write_db(s.db_path, [(0, 14, 3, db_payload)])
        s.db_stamp = None
        s.turn = False
        code, _, raw = self.request("GET", f"/v1/sessions/{sid}")
        self.assertEqual(code, 200)
        items = json.loads(raw)["session"]["items"]
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["id"], "s0")
        self.assertEqual(items[0]["media"][0]["url"], f"/v1/sessions/{sid}/media/s0/0")
        self.assertEqual(items[0]["media"][1]["url"], f"/v1/sessions/{sid}/media/s0/1")

    def test_security_path_traversal_bad_base64_and_body_too_large(self):
        sid = "cli-sec-1"
        s = self._create_cli_session(sid, [])
        s.loaded = True

        secret_file = os.path.join(self.root, "secret.txt")
        with open(secret_file, "wb") as f:
            f.write(b"top-secret")

        # 1) f5 outside brain/<sid>/.user_uploaded (direct path & symlink) must be rejected
        upload_dir = os.path.join(self.cli_dir, "brain", sid, ".user_uploaded")
        os.makedirs(upload_dir, exist_ok=True)
        link_path = os.path.join(upload_dir, "escape.png")
        os.symlink(secret_file, link_path)

        payload_outside = _make_user_step(text="x", medias=[{"mime": "image/png", "path": secret_file}])
        payload_symlink = _make_user_step(text="y", medias=[{"mime": "image/png", "path": link_path}])
        _write_db(s.db_path, [(0, 14, 3, payload_outside), (1, 14, 3, payload_symlink)])

        self.assertEqual(self.request("GET", f"/v1/sessions/{sid}/media/s0/0")[0], 404)
        self.assertEqual(self.request("GET", f"/v1/sessions/{sid}/media/s1/0")[0], 404)
        self.assertEqual(self.request("GET", f"/v1/sessions/{sid}/media/bad/0")[0], 400)
        self.assertEqual(self.request("GET", f"/v1/sessions/{sid}/media/s0/bad")[0], 400)
        self.assertEqual(self.request("GET", f"/v1/sessions/{sid}/media/s0/99")[0], 404)

        # 2) /uploads/ traversal and symlink escape
        sess_uploads = os.path.join(self.uploads_dir, sid)
        os.makedirs(sess_uploads, exist_ok=True)
        up_link = os.path.join(sess_uploads, "escape.txt")
        os.symlink(secret_file, up_link)

        self.assertEqual(self.request("GET", f"/v1/sessions/{sid}/uploads/..")[0], 400)
        self.assertEqual(self.request("GET", f"/v1/sessions/{sid}/uploads/{urllib.parse.quote('../secret.txt', safe='')}")[0], 400)
        self.assertEqual(self.request("GET", f"/v1/sessions/{sid}/uploads/escape.txt")[0], 404)

        # 3) Malformed base64 returns 400, not 500
        code, _, raw = self.request(
            "POST",
            f"/v1/sessions/{sid}/messages",
            body={"text": "hi", "attachments": [{"name": "a.png", "mime": "image/png", "data": "!!!not-base64!!!"}]},
        )
        self.assertEqual(code, 400)
        self.assertIn("base64", json.loads(raw)["error"])

        # 4) Filename ".." sanitized safely
        s.turn = True
        code, _, raw = self.request(
            "POST",
            f"/v1/sessions/{sid}/messages",
            body={"text": "hi", "attachments": [{"name": "..", "mime": "text/plain", "data": base64.b64encode(b"ok").decode()}]},
        )
        self.assertEqual(code, 202)
        self.assertEqual(json.loads(raw)["item"]["attachments"], ["file"])

        # 5) Content-Length > MAX_BODY_BYTES returns 413
        code, _, raw = self.request(
            "POST",
            f"/v1/sessions/{sid}/messages",
            body=b"",
            headers={"Content-Type": "application/json", "Content-Length": str(runner.MAX_BODY_BYTES + 1)},
        )
        self.assertEqual(code, 413)
        self.assertIn("too large", json.loads(raw)["error"])

        # 6) sid path traversal via %2F cannot reach ../conversation_summaries.db
        summaries_db = os.path.join(self.cli_dir, "conversation_summaries.db")
        _write_db(summaries_db, [])
        traversal_sid = urllib.parse.quote("../conversation_summaries", safe="")
        self.assertEqual(self.request("GET", f"/v1/sessions/{traversal_sid}")[0], 404)
        self.assertEqual(
            self.request(
                "POST",
                f"/v1/sessions/{traversal_sid}/messages",
                body={"text": "escape", "attachments": [{"name": "a.txt", "mime": "text/plain", "data": base64.b64encode(b"x").decode()}]},
            )[0],
            404,
        )
        self.assertNotIn("../conversation_summaries", runner.STORE.sessions)
        self.assertFalse(os.path.exists(os.path.join(self.state_dir, "conversation_summaries")))

    def test_sniff_mime_empty_fallback_and_extension_guess_and_uppercase_mime(self):
        # Explicit fallback="" must return "" so mimetypes.guess_type is reachable
        self.assertEqual(runner.sniff_mime(b"hello world", ""), "")
        self.assertEqual(runner.sniff_mime(b"hello world"), "application/octet-stream")

        sid = "cli-mime-1"
        s = self._create_cli_session(
            sid,
            [(0, 14, 3, _make_user_step(text="", medias=[{"path": "/tmp/fake/photo.png"}]))],
        )
        code, _, raw = self.request("GET", f"/v1/sessions/{sid}")
        self.assertEqual(code, 200)
        it = json.loads(raw)["session"]["items"][0]
        self.assertEqual(it["media"][0]["mime"], "image/png")

        # /uploads/<file>.txt should return text/plain via mimetypes.guess_type, not application/octet-stream
        sess_uploads = os.path.join(self.uploads_dir, sid)
        os.makedirs(sess_uploads, exist_ok=True)
        with open(os.path.join(sess_uploads, "123-0-abcdef-notes.txt"), "wb") as f:
            f.write(b"plain text content")
        code, hdrs, data = self.request("GET", f"/v1/sessions/{sid}/uploads/123-0-abcdef-notes.txt")
        self.assertEqual(code, 200)
        self.assertEqual(data, b"plain text content")
        self.assertEqual(hdrs.get("Content-Type"), "text/plain")

        # Uppercase IMAGE/PNG in Store.send treated as image
        s.loaded = True
        s.turn = True
        png = _make_png((12, 34, 56))
        code, _, raw = self.request(
            "POST",
            f"/v1/sessions/{sid}/messages",
            body={"text": "upper", "attachments": [{"name": "UP.PNG", "mime": "IMAGE/PNG", "data": base64.b64encode(png).decode()}]},
        )
        self.assertEqual(code, 202)
        item = json.loads(raw)["item"]
        self.assertEqual(len(item["media"]), 1)
        self.assertEqual(s.sent[item["id"]][-1]["type"], "image")

        # Malformed varint in f2/f6 of f19.f9 must not crash bytes()
        bad_media_msg = _pb_bytes(1, "image/png") + _pb_varint(2, 42) + _pb_varint(6, 99)
        bad_step = _pb_varint(1, 14) + _pb_varint(4, 3) + _pb_bytes(19, _pb_bytes(9, bad_media_msg))
        _write_db(s.db_path, [(1, 14, 3, bad_step)])
        self.assertEqual(self.request("GET", f"/v1/sessions/{sid}/media/s1/0")[0], 404)
        self.assertEqual(self.request("GET", f"/v1/sessions/{sid}/media/s1/0?thumb=1")[0], 404)

    def test_message_to_a_turn_parked_in_swarm_wait_stops_the_wait_and_prompts(self):
        sid = "cli-parked-1"
        s = self._create_cli_session(sid, [])
        s.loaded = True
        s.turn = True
        s.last_step = (132, 1, "swarm_wait")
        # Even a message meant to queue behind the turn (⌘⏎): the turn would never end.
        code, _, raw = self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "are you there?", "invert": True})
        self.assertEqual(code, 202)
        self.assertFalse(json.loads(raw)["item"].get("queued"))
        self.assertIn("session/cancel", [m for m, _ in self.acp_notifies])
        deadline = time.time() + 3
        while time.time() < deadline and not any(m == "session/prompt" for m, _ in self.acp_calls):
            time.sleep(0.05)
        self.assertTrue(any(m == "session/prompt" for m, _ in self.acp_calls))

    def test_queued_live_item_not_dropped_when_earlier_step_lands_and_steer_merges(self):
        sid = "cli-queue-1"
        s = self._create_cli_session(sid, [])
        s.loaded = True
        png1 = _make_png((200, 10, 10))
        png2 = _make_png((10, 10, 200))

        # Block first ACP session/prompt until released so live2 stays queued while live1 lands in .db
        started = threading.Event()
        release = threading.Event()
        prompts_seen = []

        def blocking_call(method, params, timeout=600, ready=True):
            if method == "session/prompt":
                prompts_seen.append(params["prompt"])
                if len(prompts_seen) == 1:
                    started.set()
                    release.wait(timeout=5)
                return {"stopReason": "end_turn"}
            return {}

        runner.ACP.call = blocking_call

        c1, _, r1 = self.request(
            "POST",
            f"/v1/sessions/{sid}/messages",
            body={"text": "first", "attachments": [{"name": "a.png", "mime": "image/png", "data": base64.b64encode(png1).decode()}]},
        )
        self.assertEqual(c1, 202)
        live1 = json.loads(r1)["item"]
        self.assertTrue(started.wait(timeout=3))

        # Send live2 (queued) while live1 has not yet been written to .db (both have base=0)
        c2, _, r2 = self.request(
            "POST",
            f"/v1/sessions/{sid}/messages",
            body={"text": "second", "attachments": [{"name": "b.png", "mime": "image/png", "data": base64.b64encode(png2).decode()}], "invert": True},
        )
        self.assertEqual(c2, 202)
        live2 = json.loads(r2)["item"]
        self.assertTrue(live2.get("queued"))

        # Now live1 lands in .db (user_steps -> 1); live1 should drop, live2 MUST remain visible while queued!
        _write_db(s.db_path, [(0, 14, 3, _make_user_step(text="first", medias=[{"mime": "image/png", "inline": png1, "name": "a.png"}]))])
        s.db_stamp = None
        code, _, raw = self.request("GET", f"/v1/sessions/{sid}")
        self.assertEqual(code, 200)
        items = json.loads(raw)["session"]["items"]
        ids = [i["id"] for i in items]
        self.assertIn("s0", ids)
        self.assertNotIn(live1["id"], ids)
        self.assertIn(live2["id"], ids)
        live2_now = next(i for i in items if i["id"] == live2["id"])
        self.assertEqual(len(live2_now["media"]), 1)

        # Release first prompt -> _prompt dispatches live2 with updated base=1
        release.set()
        for _ in range(50):
            if len(prompts_seen) >= 2 and not s.turn:
                break
            import time
            time.sleep(0.05)
        self.assertEqual(len(prompts_seen), 2)

        # Now live2 lands in .db as s1 (user_steps -> 2) -> live2 drops cleanly and s1 takes over
        _write_db(
            s.db_path,
            [
                (0, 14, 3, _make_user_step(text="first", medias=[{"mime": "image/png", "inline": png1, "name": "a.png"}])),
                (1, 14, 3, _make_user_step(text="second", medias=[{"mime": "image/png", "inline": png2, "name": "b.png"}])),
            ],
        )
        s.db_stamp = None
        code, _, raw = self.request("GET", f"/v1/sessions/{sid}")
        self.assertEqual(code, 200)
        items = json.loads(raw)["session"]["items"]
        self.assertEqual([i["id"] for i in items], ["s0", "s1"])
        self.assertEqual(items[1]["media"][0]["url"], f"/v1/sessions/{sid}/media/s1/0")

    def test_joining_a_swarm_loads_the_conversation_into_the_coordinators_process(self):
        # A chat loaded in its own folder's agy that joins a coordinator in another folder is served by
        # that folder's process from then on, which has never loaded it ("Session not found").
        import time

        own, theirs = tempfile.mkdtemp(), tempfile.mkdtemp()
        coord = self._create_cli_session("cli-coord-1", [])
        coord.cwd = theirs
        s = self._create_cli_session("cli-joins-1", [])
        s.cwd = own
        s.loaded = True
        self.assertTrue(s.loaded)
        s.meta["parent"] = coord.id
        self.assertFalse(s.loaded)

        self.fake_acp.cwd = os.path.realpath(theirs)
        code, _, _ = self.request("POST", f"/v1/sessions/{s.id}/messages", body={"text": "hi"})
        self.assertEqual(code, 202)
        for _ in range(100):
            if any(m == "session/prompt" for m, _ in self.acp_calls):
                break
            time.sleep(0.02)
        self.assertEqual([m for m, _ in self.acp_calls], ["session/load", "session/prompt"])
        self.assertTrue(s.loaded)

    def test_send_returns_202_immediately_on_slow_ensure_loaded_and_handles_load_failure(self):
        import time

        sid = "cli-async-load-1"
        s = self._create_cli_session(sid, [])
        self.assertFalse(s.loaded)

        load_started = threading.Event()
        allow_load = threading.Event()
        prompt_done = threading.Event()
        calls = []

        def slow_call(method, params, timeout=600, ready=True):
            calls.append((method, params))
            if method == "session/load":
                load_started.set()
                allow_load.wait(timeout=5)
                return {"models": {"currentModelId": "default-model", "availableModels": []}}
            if method == "session/prompt":
                prompt_done.set()
                return {"stopReason": "end_turn"}
            return {}

        runner.ACP.call = slow_call

        t0 = time.monotonic()
        code, _, raw = self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "fast send"})
        elapsed_ms = (time.monotonic() - t0) * 1000
        self.assertEqual(code, 202)
        self.assertLess(elapsed_ms, 150.0)
        item = json.loads(raw)["item"]
        self.assertTrue(item["id"].startswith("live"))
        self.assertTrue(load_started.wait(timeout=2))
        self.assertFalse(s.loaded)

        # Release background load -> should load then prompt and clear turn
        allow_load.set()
        self.assertTrue(prompt_done.wait(timeout=3))
        for _ in range(50):
            if not s.turn and s.loaded:
                break
            time.sleep(0.02)
        self.assertTrue(s.loaded)
        self.assertFalse(s.turn)
        self.assertEqual([m for m, _ in calls], ["session/load", "session/prompt"])

        # Failure path: background ensure_loaded failure emits error item, clears turn & queue, does not deadlock
        sid_fail = "cli-async-fail-1"
        s_fail = self._create_cli_session(sid_fail, [])
        fail_started = threading.Event()
        allow_fail = threading.Event()

        def failing_call(method, params, timeout=600, ready=True):
            if method == "session/load":
                fail_started.set()
                allow_fail.wait(timeout=5)
                raise runner.AcpError("load boom")
            return {"stopReason": "end_turn"}

        runner.ACP.call = failing_call
        seq_before = runner.EVENTS.seq

        t0 = time.monotonic()
        c1, _, _ = self.request("POST", f"/v1/sessions/{sid_fail}/messages", body={"text": "first"})
        self.assertEqual(c1, 202)
        self.assertLess((time.monotonic() - t0) * 1000, 150.0)
        self.assertTrue(fail_started.wait(timeout=2))

        # Queue a second message while ensure_loaded is blocked
        c2, _, r2 = self.request("POST", f"/v1/sessions/{sid_fail}/messages", body={"text": "queued second"})
        self.assertEqual(c2, 202)
        self.assertTrue(json.loads(r2)["item"].get("queued"))

        allow_fail.set()
        for _ in range(50):
            if not s_fail.turn:
                break
            time.sleep(0.02)
        self.assertFalse(s_fail.turn)
        self.assertEqual(s_fail.queue, [])
        self.assertEqual(s_fail.sent, {})
        evs = runner.EVENTS.since(seq_before, 0.05, version=2)
        err_items = [
            it
            for ev in evs
            if ev.get("type") == "items" and ev.get("session") == sid_fail
            for it in ev.get("upsert") or []
            if it.get("kind") == "error"
        ]
        self.assertTrue(any("load boom" in it.get("text", "") for it in err_items))

        # Read-only app session still returns 409 immediately
        app_sid = "app-ro-1"
        self._create_app_session(app_sid, [])
        c_ro, _, _ = self.request("POST", f"/v1/sessions/{app_sid}/messages", body={"text": "nope"})
        self.assertEqual(c_ro, 409)

    def test_prompt_has_no_deadline_and_its_error_leaves_with_the_next_message(self):
        import time

        sid = "cli-steer-timeout-1"
        s = self._create_cli_session(sid, [])
        s.loaded = True
        timeouts = []

        def failing_call(method, params, timeout=600, ready=True):
            timeouts.append((method, timeout))
            raise runner.AcpError("agy restarted")

        runner.ACP.call = failing_call
        c, _, _ = self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "steer"})
        self.assertEqual(c, 202)
        for _ in range(100):
            if any(p.get("kind") == "error" for p in s.pending) and not s.turn:
                break
            time.sleep(0.02)
        # A coordinator's turn can stay open longer than any deadline: the prompt waits for agy.
        self.assertIn(("session/prompt", None), timeouts)
        err = next(p for p in s.pending if p.get("kind") == "error")
        self.assertIn(err, s.pending)
        s.user_steps += 1  # the failed prompt's own message lands in the file
        s.items()
        self.assertIn(err, s.pending)
        s.user_steps += 1  # the next message: the old error must not hang under it
        s.items()
        self.assertNotIn(err, s.pending)

    def test_slim_session_pagination_full_item_and_swarms_endpoint(self):
        coord = "coord-slim-1"
        wid = "worker-slim-1"
        long_thought = ("First line of deep reasoning\n" + ("detailed thought body " * 80)).strip()
        long_output = "X" * 500
        long_cmd = "echo " + ("Y" * 500)
        long_post = "Z" * 500

        steps = [
            (0, 14, 3, _make_user_step(text="Please investigate")),
            (1, 15, 3, _make_planner_step(thought=long_thought, answer="Initial answer")),
            (2, 132, 3, _make_tool_step(name="run_command", command=long_cmd, output=long_output, summary="run test")),
            (3, 132, 3, _make_tool_step(name="post_message", args={"text": long_post}, verb="Posted", summary="board", command=None, output="posted")),
            (4, 15, 3, _make_planner_step(thought="", answer="Final summary")),
        ]
        self._create_cli_session(coord, [(0, 14, 3, _make_user_step(text="Start swarm"))])
        self._create_cli_session(wid, steps)

        swarm_dir = os.path.join(self.cli_dir, "brain", coord, ".system_generated", "swarm")
        os.makedirs(swarm_dir, exist_ok=True)
        with open(os.path.join(swarm_dir, "members.json"), "w") as f:
            json.dump({"title": "Perf Swarm", "members": {"worker-a": {"conversation_id": wid, "phase": "RUNNING"}}}, f)
        with open(os.path.join(swarm_dir, "board.jsonl"), "w") as f:
            f.write(json.dumps({"seq": 1, "agent": "worker-a", "text": "B" * 600}) + "\n")
        runner.STORE.scan()

        # 1) Legacy GET (no slim/limit): full items + swarm_detail
        code, _, raw_full = self.request("GET", f"/v1/sessions/{wid}")
        self.assertEqual(code, 200)
        doc_full = json.loads(raw_full)
        self.assertFalse(doc_full["has_older"])
        self.assertIn("swarm_detail", doc_full["session"])
        full_items = doc_full["session"]["items"]
        self.assertEqual([i["id"] for i in full_items], ["s0", "s1t", "s1a", "s2", "s3", "s4a"])
        self.assertEqual(full_items[1]["text"], long_thought)
        self.assertEqual(full_items[3]["tool"]["output"], long_output)
        self.assertEqual(full_items[4]["tool"]["post"], long_post)
        # The map's member card: thoughts and tool calls, the board post left out, long text clipped.
        recent = runner.STORE.swarm_detail(coord)["members"][0]["recent"]
        self.assertEqual([r["kind"] for r in recent], ["thought", "tool"])
        self.assertTrue(recent[0]["text"].startswith("First line of deep reasoning") and len(recent[0]["text"]) < 240)
        self.assertEqual(recent[1]["icon"], "terminal")

        # 2) Slim + limit=2: omits swarm_detail, trims tool & thought, paginates cleanly with before=<oldest_id>
        code, _, raw_p1 = self.request("GET", f"/v1/sessions/{wid}?slim=1&limit=2")
        self.assertEqual(code, 200)
        p1 = json.loads(raw_p1)
        self.assertNotIn("swarm_detail", p1["session"])
        self.assertTrue(p1["has_older"])
        self.assertEqual(p1["oldest_id"], "s3")
        self.assertEqual([i["id"] for i in p1["session"]["items"]], ["s3", "s4a"])
        # s3 tool stripped of output/args, but the board post itself stays: the board card shows it
        s3_tool = p1["session"]["items"][0]["tool"]
        self.assertEqual(s3_tool["name"], "post_message")
        for dropped in ("output", "args", "command", "cwd", "exit"):
            self.assertNotIn(dropped, s3_tool)
        self.assertEqual(s3_tool["post"], long_post)
        # s4a agent kept intact
        self.assertEqual(p1["session"]["items"][1]["text"], "Final summary")

        # Page 2 with before=s3
        code, _, raw_p2 = self.request("GET", f"/v1/sessions/{wid}?slim=1&limit=2&before=s3")
        self.assertEqual(code, 200)
        p2 = json.loads(raw_p2)
        self.assertTrue(p2["has_older"])
        self.assertEqual(p2["oldest_id"], "s1a")
        self.assertEqual([i["id"] for i in p2["session"]["items"]], ["s1a", "s2"])
        self.assertEqual(p2["session"]["items"][0]["text"], "Initial answer")
        self.assertNotIn("output", p2["session"]["items"][1]["tool"])
        self.assertNotIn("command", p2["session"]["items"][1]["tool"])

        # Page 3 with before=s1a
        code, _, raw_p3 = self.request("GET", f"/v1/sessions/{wid}?slim=1&limit=2&before=s1a")
        self.assertEqual(code, 200)
        p3 = json.loads(raw_p3)
        self.assertFalse(p3["has_older"])
        self.assertEqual(p3["oldest_id"], "s0")
        self.assertEqual([i["id"] for i in p3["session"]["items"]], ["s0", "s1t"])
        slim_thought = p3["session"]["items"][1]["text"]
        self.assertTrue(slim_thought.startswith("First line of deep reasoning\n") and len(slim_thought) <= runner.SLIM_THOUGHT_MAX + 1)

        # Concatenating all pages reproduces exact order with zero duplicates or gaps
        combined = [i["id"] for i in (p3["session"]["items"] + p2["session"]["items"] + p1["session"]["items"])]
        self.assertEqual(combined, [i["id"] for i in full_items])

        # Numeric ord cursor also works
        s2_ord = p2["session"]["items"][1]["ord"]
        code, _, raw_ord = self.request("GET", f"/v1/sessions/{wid}?slim=1&limit=2&before={s2_ord}")
        self.assertEqual(code, 200)
        self.assertEqual([i["id"] for i in json.loads(raw_ord)["session"]["items"]], ["s1t", "s1a"])

        # include_swarm=1 overrides slim default
        code, _, raw_inc = self.request("GET", f"/v1/sessions/{wid}?slim=1&limit=2&include_swarm=1")
        self.assertEqual(code, 200)
        self.assertIn("swarm_detail", json.loads(raw_inc)["session"])

        # Full item endpoint still returns complete untruncated tool output and thought
        code, _, raw_tool = self.request("GET", f"/v1/sessions/{wid}/items/s2")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(raw_tool)["item"]["tool"]["output"], long_output)
        self.assertEqual(json.loads(raw_tool)["item"]["tool"]["command"], long_cmd)

        code, _, raw_th = self.request("GET", f"/v1/sessions/{wid}/items/s1t")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(raw_th)["item"]["text"], long_thought)

        # GET /v1/swarms/<coord> serves full board while clipping member.last_post preview
        code, _, raw_sw = self.request("GET", f"/v1/swarms/{coord}")
        self.assertEqual(code, 200)
        sw_doc = json.loads(raw_sw)["swarm"]
        self.assertEqual(sw_doc["id"], coord)
        self.assertEqual(sw_doc["board"][0]["text"], "B" * 600)
        self.assertLessEqual(len(sw_doc["members"][0]["last_post"]["text"]), runner.MEMBER_POST_PREVIEW_MAX + 4)

        self.assertEqual(self.request("GET", "/v1/swarms/nonexistent")[0], 404)
        self.assertEqual(self.request("GET", f"/v1/sessions/{wid}?limit=0")[0], 400)

    def test_hand_picked_icon_and_color(self):
        coord, wid = "coord-icon-1", "worker-icon-1"
        self._create_cli_session(coord, [(0, 14, 3, _make_user_step(text="Start swarm"))])
        self._create_cli_session(wid, [(0, 14, 3, _make_user_step(text="Audit the data"))])
        swarm_dir = os.path.join(self.cli_dir, "brain", coord, ".system_generated", "swarm")
        os.makedirs(swarm_dir, exist_ok=True)
        with open(os.path.join(swarm_dir, "members.json"), "w") as f:
            json.dump({"title": "Icons", "members": {"data-audit": {"conversation_id": wid, "phase": "RUNNING"}}}, f)
        runner.STORE.scan()

        code, _, _ = self.request("POST", f"/v1/sessions/{wid}/organize", {"shape": "hexagone", "face": "fier", "color": "#00A89E"})
        self.assertEqual(code, 200)
        member = runner.STORE.swarm_detail(coord)["members"][0]
        self.assertEqual((member["shape"], member["face"], member["color"]), ("hexagone", "fier", "#00A89E"))
        self.assertEqual(runner.STORE.sessions[wid].summary()["shape"], "hexagone")

        # Back to automatic: an empty value drops the choice, and the app picks again.
        self.request("POST", f"/v1/sessions/{wid}/organize", {"shape": "", "face": None, "color": None})
        member = runner.STORE.swarm_detail(coord)["members"][0]
        self.assertEqual((member["shape"], member["face"], member["color"]), (None, None, None))

    def test_auto_colors_are_kept(self):
        coord = "coord-colors-1"
        self._create_cli_session(coord, [(0, 14, 3, _make_user_step(text="Start swarm"))])
        names = ["alpha", "beta", "gamma", "delta", "eps", "zeta"]
        for n in names:
            self._create_cli_session(f"w-{n}", [(0, 14, 3, _make_user_step(text=n))])
        swarm_dir = os.path.join(self.cli_dir, "brain", coord, ".system_generated", "swarm")
        os.makedirs(swarm_dir, exist_ok=True)
        with open(os.path.join(swarm_dir, "members.json"), "w") as f:
            json.dump({"title": "Colors", "members": {n: {"conversation_id": f"w-{n}", "phase": "RUNNING"} for n in names}}, f)
        runner.STORE.scan()
        first = {m["name"]: m["auto_color"] for m in runner.STORE.swarm_detail(coord)["members"]}
        self.assertEqual(len(set(first.values())), len(names))  # live members never share a color
        self.assertTrue(set(first.values()) <= set(runner.METRO_COLORS))
        # A member stopping, or a new one joining, leaves everyone else's color alone.
        with open(os.path.join(swarm_dir, "members.json"), "w") as f:
            members = {n: {"conversation_id": f"w-{n}", "phase": "RUNNING"} for n in names}
            members["alpha"]["phase"] = "KILLED"
            self._create_cli_session("w-eta", [(0, 14, 3, _make_user_step(text="eta"))])
            members["eta"] = {"conversation_id": "w-eta", "phase": "RUNNING"}
            json.dump({"title": "Colors", "members": members}, f)
        runner.STORE.scan()
        again = {m["name"]: m["auto_color"] for m in runner.STORE.swarm_detail(coord)["members"]}
        self.assertEqual({n: again[n] for n in names}, first)
        self.assertNotIn(again["eta"], {again[n] for n in names if n != "alpha"})
        # Kept on disk, so a restart draws the same colors.
        with open(runner.ORGANIZE) as f:
            saved = json.load(f)["sessions"]
        self.assertEqual({n: saved[f"w-{n}"]["auto_color"] for n in names}, first)

    def test_sse_v3_member_deltas(self):
        coord, w1, w2 = "coord-v3", "worker-v3-a", "worker-v3-b"
        self._create_cli_session(coord, [(0, 14, 3, _make_user_step(text="coord"))])
        s1 = self._create_cli_session(w1, [(0, 14, 3, _make_user_step(text="a"))])
        self._create_cli_session(w2, [(0, 14, 3, _make_user_step(text="b"))])
        swarm_dir = os.path.join(self.cli_dir, "brain", coord, ".system_generated", "swarm")
        os.makedirs(swarm_dir, exist_ok=True)
        with open(os.path.join(swarm_dir, "members.json"), "w") as f:
            json.dump({"title": "V3", "members": {"alpha": {"conversation_id": w1, "phase": "RUNNING"},
                                                  "beta": {"conversation_id": w2, "phase": "RUNNING"}}}, f)
        runner.STORE.scan()
        with runner.STORE.lock:
            runner.STORE.emit_swarms(quiet=True)

        seq0 = runner.EVENTS.seq
        with runner.STORE.lock:
            s1.updated = 13000.0
            runner.STORE.emit_swarms(quiet=False)
        v3 = runner.EVENTS.since(seq0, 0.05, version=3)
        v2 = runner.EVENTS.since(seq0, 0.05, version=2)
        self.assertEqual([e["type"] for e in v3], ["swarm_members_delta"])
        self.assertEqual([m["name"] for m in v3[0]["members"]], ["alpha"])
        self.assertEqual(sorted(v3[0]["names"]), ["alpha", "beta"])
        self.assertEqual([e["type"] for e in v2], ["swarm_members"])
        self.assertEqual(len(v2[0]["members"]), 2)

    def test_sse_v2_incremental_swarm_events_and_selective_dirty(self):
        coord = "coord-sse-1"
        wid = "worker-sse-1"
        other1 = "unrelated-1"
        other2 = "unrelated-2"

        s_coord = self._create_cli_session(coord, [(0, 14, 3, _make_user_step(text="coord"))])
        s_worker = self._create_cli_session(wid, [(0, 14, 3, _make_user_step(text="work"))])
        s_other1 = self._create_cli_session(other1, [(0, 14, 3, _make_user_step(text="o1"))])
        s_other2 = self._create_cli_session(other2, [(0, 14, 3, _make_user_step(text="o2"))])

        swarm_dir = os.path.join(self.cli_dir, "brain", coord, ".system_generated", "swarm")
        os.makedirs(swarm_dir, exist_ok=True)
        members_path = os.path.join(swarm_dir, "members.json")
        board_path = os.path.join(swarm_dir, "board.jsonl")

        with open(members_path, "w") as f:
            json.dump({"title": "Swarm V2", "members": {"alpha": {"conversation_id": wid, "phase": "RUNNING"}}}, f)
        with open(board_path, "w") as f:
            f.write(json.dumps({"seq": 1, "agent": "coordinator", "text": "post 1"}) + "\n")

        runner.STORE.scan()
        with runner.STORE.lock:
            runner.STORE.emit_swarms(quiet=True)
            for s in (s_coord, s_worker, s_other1, s_other2):
                s.dirty = False

        # 0) Without any active v=1 subscriber, emit_swarms() emits ONLY v=2 events (zero v=1 swarm JSON retained)
        seq_nov1 = runner.EVENTS.seq
        with runner.STORE.lock:
            s_worker.updated = 12000.0
            runner.STORE.emit_swarms(quiet=False)
        v2_only = runner.EVENTS.since(seq_nov1, 0.05, version=2)
        self.assertEqual([e["type"] for e in v2_only], ["swarm_members"])
        self.assertFalse(any(vs == (1,) for _, _, vs in runner.EVENTS.items))
        # A stale v=1 client behind the skipped seq gets reset (None) so it reloads cleanly.
        self.assertIsNone(runner.EVENTS.since(seq_nov1, 0.01, version=1))

        # 1) With an active v=1 subscriber: member change -> v2 receives ONLY swarm_members, v1 receives full swarm
        with runner.EVENTS.subscribe(1):
            seq0 = runner.EVENTS.seq
            with runner.STORE.lock:
                s_worker.updated = 12345.0
                runner.STORE.emit_swarms(quiet=False)

            v2_evs = runner.EVENTS.since(seq0, 0.05, version=2)
            v1_evs = runner.EVENTS.since(seq0, 0.05, version=1)
            self.assertEqual([e["type"] for e in v2_evs], ["swarm_members"])
            self.assertEqual(v2_evs[0]["id"], coord)
            self.assertNotIn("board", v2_evs[0])
            self.assertEqual(len(v2_evs[0]["members"]), 1)
            self.assertEqual([e["type"] for e in v1_evs], ["swarm"])
            self.assertEqual(len(v1_evs[0]["swarm"]["board"]), 1)

            # 2) No change -> neither v1 nor v2 receives duplicate events
            seq1 = runner.EVENTS.seq
            with runner.STORE.lock:
                runner.STORE.emit_swarms(quiet=False)
            self.assertEqual(runner.EVENTS.since(seq1, 0.01, version=2), [])
            self.assertEqual(runner.EVENTS.since(seq1, 0.01, version=1), [])

            # 3) Board append only -> scan() does NOT dirty unrelated sessions (or any session); v2 gets swarm_board append
            with open(board_path, "a") as f:
                f.write(json.dumps({"seq": 2, "agent": "alpha", "text": "post 2"}) + "\n")
            os.utime(board_path, (2000000001, 2000000001))
            runner.STORE.scan()
            self.assertFalse(s_other1.dirty)
            self.assertFalse(s_other2.dirty)
            self.assertFalse(s_coord.dirty)
            self.assertFalse(s_worker.dirty)

            seq2 = runner.EVENTS.seq
            with runner.STORE.lock:
                runner.STORE.emit_swarms(quiet=False)
            v2_evs = runner.EVENTS.since(seq2, 0.05, version=2)
            v1_evs = runner.EVENTS.since(seq2, 0.05, version=1)
            self.assertEqual([e["type"] for e in v2_evs], ["swarm_members", "swarm_board"])
            self.assertEqual(v2_evs[1]["id"], coord)
            self.assertEqual(len(v2_evs[1]["append"]), 1)
            self.assertEqual(v2_evs[1]["append"][0]["seq"], 2)
            self.assertEqual([e["type"] for e in v1_evs], ["swarm"])
            self.assertEqual(len(v1_evs[0]["swarm"]["board"]), 2)

            # 4) members.json change -> scan() dirties ONLY coord and its workers, NOT unrelated sessions
            with open(members_path, "w") as f:
                json.dump(
                    {
                        "title": "Swarm V2",
                        "members": {
                            "alpha": {"conversation_id": wid, "phase": "KILLED", "killed": True},
                        },
                    },
                    f,
                )
            os.utime(members_path, (2000000002, 2000000002))
            runner.STORE.scan()
            self.assertTrue(s_coord.dirty)
            self.assertTrue(s_worker.dirty)
            self.assertFalse(s_other1.dirty)
            self.assertFalse(s_other2.dirty)

            # 5) Board truncation/reset -> both v1 and v2 fall back to full swarm event
            with open(board_path, "w") as f:
                f.write(json.dumps({"seq": 1, "agent": "coordinator", "text": "fresh board"}) + "\n")
            os.utime(board_path, (2000000003, 2000000003))
            runner.STORE.scan()
            seq3 = runner.EVENTS.seq
            with runner.STORE.lock:
                runner.STORE.emit_swarms(quiet=False)
            v2_reset = runner.EVENTS.since(seq3, 0.05, version=2)
            v1_reset = runner.EVENTS.since(seq3, 0.05, version=1)
            self.assertEqual([e["type"] for e in v2_reset], ["swarm"])
            self.assertEqual([e["type"] for e in v1_reset], ["swarm"])
            self.assertEqual(v2_reset[0]["swarm"]["board"][0]["text"], "fresh board")

            # 6) Real HTTP SSE wire test for ?v=2 vs legacy ?v=1
            conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
            try:
                conn.request("GET", f"/v1/events?since={seq2}&boot={runner.EVENTS.boot}&v=2")
                resp = conn.getresponse()
                self.assertEqual(resp.status, 200)
                received = []
                while len(received) < 3:
                    line = resp.readline().decode("utf-8", "replace")
                    if line.startswith("data:"):
                        received.append(json.loads(line[5:].strip()))
                self.assertEqual([e["type"] for e in received], ["swarm_members", "swarm_board", "swarm"])
            finally:
                conn.close()


class CliHintTest(unittest.TestCase):
    def test_strips_agy_hint(self):
        hint = "Run /swarm board (default shortcut alt+s) to open the live board."
        self.assertEqual(runner.strip_cli_hints("Done.\n\n" + hint), "Done.")
        self.assertEqual(runner.strip_cli_hints(hint), "")
        keep = "Run /x (default shortcut a) inline is kept mid-line: no"
        self.assertEqual(runner.strip_cli_hints("say " + keep), "say " + keep)



class InboxSenderTest(unittest.TestCase):
    def test_subagent_report_is_signed_by_its_member_name(self):
        meta = _pb_bytes(1, _pb_varint(1, 1795916858))
        note = _pb_bytes(2, _pb_bytes(1, "Message from Parser Fixer (self)") + _pb_bytes(10, _pb_bytes(1, "Fixed.")))
        step = _pb_varint(1, 101) + _pb_varint(4, 3) + _pb_bytes(5, meta) + _pb_bytes(114, note)
        items = runner.step_items(3, 101, 3, step)
        self.assertEqual([(i["kind"], i["sender"], i["text"]) for i in items], [("inbox", "self", "Fixed.")])


if __name__ == "__main__":
    unittest.main()


class BoardPostsTest(unittest.TestCase):
    def test_read_board_result_becomes_posts(self):
        out = ("**#102 @rubric-v2**: progress, not stuck: `prompts.py` landed.\n\n"
               "**#103 @coordinator**: @rubric-v2 also count the edit/run cycles.\n\n"
               "**#104 @train-eval**: @coordinator [done] 512 cards assigned, job `psxz`.")
        items = runner.step_items(0, 132, 3, _make_tool_step(
            name="read_board", args={"since": 101}, verb="Read", icon="forum",
            summary="3 messages from board (#102–#104)", command=None, output=out))
        posts = items[0]["tool"]["posts"]
        self.assertEqual([p["seq"] for p in posts], [102, 103, 104])
        self.assertEqual([p["agent"] for p in posts], ["rubric-v2", "coordinator", "train-eval"])
        self.assertEqual([p["done"] for p in posts], [False, False, True])
        self.assertTrue(posts[0]["text"].startswith("progress, not stuck"))

    def test_plain_result_has_no_posts_and_spawn_carries_its_brief(self):
        items = runner.step_items(0, 132, 3, _make_tool_step(
            name="read_board", args={"since": 9}, verb="Read", icon="forum",
            summary="no new messages", command=None, output="No messages since #9."))
        self.assertNotIn("posts", items[0]["tool"])
        items = runner.step_items(1, 132, 3, _make_tool_step(
            name="swarm", args={"action": "add", "name": "parser", "brief": "You own src/parser.rs."},
            verb="Spawned", icon="robot_2", summary="worker @parser", command=None, output="{}"))
        self.assertEqual(items[0]["tool"]["member"], "parser")
        self.assertEqual(items[0]["tool"]["post"], "You own src/parser.rs.")


class ToolDurationTest(unittest.TestCase):
    def test_finished_step_carries_seconds_from_start_to_end(self):
        items = runner.step_items(0, 132, 3, _make_tool_step(
            command="sleep 2", times={6: (1795220142, 300000000), 8: (1795220144, 800000000)}))
        self.assertEqual(items[0]["tool"]["secs"], 2.5)

    def test_step_without_times_has_no_seconds(self):
        items = runner.step_items(0, 132, 3, _make_tool_step(command="true"))
        self.assertNotIn("secs", items[0]["tool"])


class CoordinatorPromptTest(unittest.TestCase):
    def test_old_first_messages_hide_the_prompt(self):
        sent = "/swarm fix the parser\n\n%s\n# Coordinator Mode\n%s" % (runner.COORDINATOR_OPEN, runner.COORDINATOR_CLOSE)
        self.assertEqual(runner.strip_coordinator_prompt(sent), "/swarm fix the parser")
        items = runner.step_items(0, 14, 3, _make_user_step(sent), sid="abc-123")
        self.assertEqual(items[0]["text"], "/swarm fix the parser")
        self.assertEqual(runner.strip_coordinator_prompt("plain <b> text"), "plain <b> text")


class AppPrefsTest(unittest.TestCase):
    def test_prefs_round_trip_and_ignore_unknown_keys(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.object(runner, "APP_PREFS_FILE", os.path.join(d, "p.json")), \
                mock.patch.object(runner, "APP_PREFS", ("alpha", "beta")):
            self.assertEqual(runner.app_prefs(), {})
            self.assertEqual(runner.write_app_prefs({"alpha": 1, "bogus": True}), {"alpha": True})
            runner.write_app_prefs({"beta": False})
            self.assertEqual(runner.app_prefs(), {"alpha": True, "beta": False})


class VoiceRecordingBlockTest(unittest.TestCase):
    def test_transcript_hides_the_audio_note(self):
        sent = "fix the parser\n\n<voice-recording>\nRecording:\n/x/voice/a.wav\n</voice-recording>"
        self.assertEqual(runner.strip_voice_recording(sent), "fix the parser")
        items = runner.step_items(0, 14, 3, _make_user_step(sent), sid="abc-123")
        self.assertEqual(items[0]["text"], "fix the parser")
        self.assertEqual(runner.strip_voice_recording("plain text"), "plain text")


class SessionInfoPartsTest(unittest.TestCase):
    """Context and time breakdowns built from agy's metadata (shapes taken from a real conversation)."""

    def test_context_splits_messages_and_thinking(self):
        calls = [
            {"stepIndices": [1], "chatModel": {"usage": {"thinkingOutputTokens": "300"}}},
            {"stepIndices": [3], "chatModel": {"usage": {}, "chatStartMetadata": {"contextWindowMetadata": {
                "estimatedTokensUsed": 2200, "maxContextTokens": 512000, "tokenBreakdown": {"groups": [
                    {"name": "System Prompt", "type": "TOKEN_TYPE_SYSTEM_PROMPT", "numTokens": 400},
                    {"name": "Tools", "type": "TOKEN_TYPE_TOOLS", "numTokens": 300},
                    {"name": "Mcp Tools", "type": "TOKEN_TYPE_MCP_TOOLS", "numTokens": 100},
                    {"name": "Subagents", "type": "TOKEN_TYPE_SUBAGENTS", "numTokens": 50},
                    {"name": "Chat Messages", "type": "TOKEN_TYPE_CHAT_MESSAGES", "numTokens": 1350, "children": [
                        {"name": "0: USER_INPUT", "numTokens": 100},
                        {"name": "1: PLANNER_RESPONSE", "numTokens": 500},
                        {"name": "2: GENERIC", "numTokens": 700},
                        {"name": "3: SYSTEM_MESSAGE", "numTokens": 50},
                    ]},
                ]}}}}},
        ]
        c = runner.context_parts(calls)
        self.assertEqual((c["used"], c["max"]), (2200, 512000))
        got = {g["key"]: g["tokens"] for g in c["groups"]}
        self.assertEqual(got, {"system": 400, "tools": 400, "user": 100, "thinking": 300, "replies": 200,
                               "results": 700, "notices": 50, "other": 50})
        self.assertEqual([g["key"] for g in c["groups"]][:2], ["system", "tools"])

    def test_time_splits_model_and_tools(self):
        def step(kind, created, run="a", **md):
            meta = {"createdAt": "2026-11-22T02:46:%06.3fZ" % created, "executionId": run, **md}
            return {"type": "CORTEX_STEP_TYPE_" + kind, "metadata": meta, "plannerResponse": {}}

        model = step("PLANNER_RESPONSE", 0, viewableAt="2026-11-22T02:46:05Z",
                     finishedGeneratingAt="2026-11-22T02:46:20Z", completedAt="2026-11-22T02:46:20Z")
        model["plannerResponse"]["thinkingDuration"] = "12s"
        tools = [step("RUN_COMMAND", 10, source="CORTEX_STEP_SOURCE_MODEL", startedAt="2026-11-22T02:46:20Z",
                      completedAt="2026-11-22T02:46:30Z"),
                 step("VIEW_FILE", 11, source="CORTEX_STEP_SOURCE_MODEL", startedAt="2026-11-22T02:46:25Z",
                      completedAt="2026-11-22T02:46:32Z")]
        late = step("SYSTEM_MESSAGE", 34, completedAt="2026-11-22T02:46:35Z")
        t = runner.time_parts([model] + tools + [late])
        got = {g["key"]: g["seconds"] for g in t["groups"]}
        self.assertEqual(got, {"first_token": 5.0, "thinking": 7.0, "output": 8.0, "tools": 12.0, "other": 3.0})
        self.assertEqual((t["total"], t["runs"]), (35.0, 1))


class TelemetryTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.saved = runner.TELEMETRY
        runner.TELEMETRY = runner.Telemetry(os.path.join(self.tmp.name, "telemetry.db"))

    def tearDown(self):
        runner.TELEMETRY = self.saved
        self.tmp.cleanup()

    def test_client_batch_query_and_summary(self):
        t = runner.TELEMETRY
        n = t.from_client({"device": "iphone", "build": 17, "events": [
            {"t": runner.now(), "kind": "open", "session": "abc", "ms": 120, "cached": False},
            {"t": runner.now(), "kind": "open", "session": "abc", "ms": 480},
            {"kind": "input_lag", "src": "web", "ms": 210, "screen": "chat"},
            {"nokind": True},
        ]})
        self.assertEqual(n, 3)
        t.record("prompt", session="abc", ms=5000, stop="end_turn")
        rows = t.query({"kind": ["open"]})
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows[0]["src"], "iphone/app")
        self.assertEqual(rows[0]["build"], 17)
        self.assertEqual(t.query({"src": ["iphone/web"]})[0]["screen"], "chat")
        kinds = {(k["src"], k["kind"]): k for k in t.summary(1)["kinds"]}
        self.assertEqual(kinds[("iphone", "open")]["count"], 2)
        self.assertEqual(kinds[("iphone", "open")]["max"], 480)
        self.assertEqual(kinds[("runner", "prompt")]["p50"], 5000)

    def test_agy_log_keeps_failures_and_folds_repeats(self):
        follower = runner.AgyLog()
        lines = [
            "I1121 13:47:22.235494  230344 runner.go:956] Monitor sir FINISHED: triggered=false, reason=\"fine\", duration=1s",
            "I1121 13:47:22.238405  230265 llm_monitor.go:689] LLM_MONITOR_LLM_CALL_TIMEOUT",
            "I1121 13:47:23.1  1 run.go:317] Run: attempt 1 failed (stream reading error: context canceled by user), retrying in 4s",
            "I1121 13:47:24.1  1 run.go:317] Run: attempt 2 failed (stream reading error: context canceled by user), retrying in 4s",
            "W1121 13:34:48.675451  216240 session_handlers.go:539] Timeout waiting for history stream for session "
            "c9bc6376-8059-4360-9bc3-8ddc603632d7",
            "I1121 13:47:25.1  1 server.go:10] ordinary line",
        ]
        for line in lines:
            follower._line(line)
        rows = runner.TELEMETRY.query({"kind": ["agy_log"]})
        self.assertEqual(len(rows), 3)
        self.assertEqual(rows[0]["session"] if rows[0]["level"] == "W" else
                         next(r for r in rows if r["level"] == "W")["session"], "c9bc6376-8059-4360-9bc3-8ddc603632d7")
        for key in follower.seen:
            follower.seen[key][0] -= 120
        follower._flush_repeats()
        repeat = runner.TELEMETRY.query({"kind": ["agy_log_repeat"]})
        self.assertEqual([r["count"] for r in repeat], [1])


class AgyUpdateIdleTest(unittest.TestCase):
    def test_idle_only_when_nothing_works_queues_or_changed_recently(self):
        from types import SimpleNamespace as NS
        store = object.__new__(runner.Store)
        old = runner.now() - 3600
        store.sessions = {"a": NS(working=False, pending=[], updated=old)}
        self.assertTrue(store.idle_for(600))
        store.sessions["b"] = NS(working=False, pending=[], updated=runner.now() - 60)
        self.assertFalse(store.idle_for(600))
        store.sessions["b"] = NS(working=True, pending=[], updated=old)
        self.assertFalse(store.idle_for(600))
        store.sessions["b"] = NS(working=False, pending=[{"text": "hi"}], updated=old)
        self.assertFalse(store.idle_for(600))


class StreamTailTest(unittest.TestCase):
    def test_tail_goes_once_a_reply_lands_after_agy_clears_old_steps(self):
        # agy marks a long conversation's old prefix CLEARED (status 5). The streamed tail used to wait
        # for the count of finished replies to pass the count it saw when it started; clearing made the
        # count drop, so an old thought stayed at the bottom of every later turn.
        tmp = tempfile.TemporaryDirectory()
        saved = runner.DIRS
        runner.DIRS = {"cli": tmp.name, "app": tmp.name}
        try:
            path = os.path.join(tmp.name, "conversations", "abc.db")
            old = [(i * 2, 14, 3, _make_user_step("q%d" % i)) for i in range(5)] + \
                  [(i * 2 + 1, 15, 3, _make_planner_step(answer="a%d" % i)) for i in range(5)]
            _write_db(path, old + [(10, 14, 3, _make_user_step("new question"))])
            s = runner.Session("abc", "cli")
            s.read_db()
            s.turn = True
            s.chunk("thought", "Observing that late-night work undermines productivity.")
            self.assertEqual([t["kind"] for t in s.items() if t.get("live")], ["thought"])
            con = sqlite3.connect(path)
            con.execute("update steps set status = 5 where idx < 8")
            con.commit()
            con.close()
            _write_db(path, [(11, 15, 3, _make_planner_step(thought="Thinking", answer="Here you go."))])
            st = os.stat(path)
            os.utime(path, (st.st_atime, st.st_mtime + 5))
            self.assertTrue(s.read_db())
            items = s.items()
            self.assertEqual([t for t in items if t.get("live")], [])
            self.assertIn("s11a", [t["id"] for t in items])
            self.assertIn("s1a", [t["id"] for t in items])  # cleared replies are still finished replies
        finally:
            runner.DIRS = saved
            tmp.cleanup()


class RunErrorTest(unittest.TestCase):
    def test_new_error_step_is_recorded_and_read(self):
        tmp = tempfile.TemporaryDirectory()
        saved = (runner.TELEMETRY, runner.DIRS)
        runner.TELEMETRY = runner.Telemetry(os.path.join(tmp.name, "t.db"))
        runner.DIRS = {"cli": tmp.name, "app": tmp.name}
        try:
            path = os.path.join(tmp.name, "conversations", "abc.db")
            _write_db(path, [(0, 14, 3, _make_user_step("hi"))])
            s = runner.Session("abc", "cli")
            self.assertTrue(s.read_db())
            error = _pb_varint(1, 17) + _pb_varint(4, 3) + _pb_bytes(9, "The stream was interrupted. Please continue.")
            _write_db(path, [(1, 17, 3, error)])
            st = os.stat(path)
            os.utime(path, (st.st_atime, st.st_mtime + 5))
            self.assertTrue(s.read_db())
            self.assertIn(1, s.steps)
            rows = runner.TELEMETRY.query({"kind": ["run_error"]})
            self.assertEqual(len(rows), 1)
            self.assertTrue(rows[0]["interrupted"])
        finally:
            runner.TELEMETRY, runner.DIRS = saved
            tmp.cleanup()

    def test_reply_that_ends_a_coordinator_turn_stops_speaking(self):
        # A coordinator's prompt stays open while its swarm runs, and its reply is followed by no tool
        # call: once the text stops coming the avatar stops speaking and the turn counts as answered.
        s = runner.Session("abc", "cli")
        s.read_db = lambda: False
        s.turn = True
        s.last_step = (15, 3, None)
        s.updated = runner.now() - 60
        s.chunk("agent", "Done, here is the summary.")
        self.assertEqual(s.pose, "speaking")
        self.assertTrue(s.busy)
        s.tail[-1]["ts"] -= runner.STREAM_QUIET + 1
        self.assertTrue(s.tail_open)
        self.assertFalse(s.busy)
        self.assertEqual(s.pose, "idle")

    def test_stop_before_first_token_ends_working_at_once(self):
        # Stopped before the first token: your message is still the last step, and it no longer
        # counts as waiting for an answer.
        s = runner.Session("abc", "cli")
        s.read_db = lambda: False
        s.last_send = runner.now() - 5
        s.last_step = (14, 3, None)
        s.updated = runner.now() - 2
        self.assertTrue(s.busy)
        s.stopped_at = runner.now()
        self.assertFalse(s.busy)
        s.last_step = (101, 3, None)  # the context agy writes after the message
        self.assertFalse(s.busy)
        s.last_send = runner.now() + 1  # a new message after the stop works again
        self.assertTrue(s.busy)

    def test_armed_schedule_parks_the_avatar(self):
        t = runner.now()
        once = lambda ts, secs: {"ts": ts, "tool": {"name": "schedule", "args": '{\n "DurationSeconds": %d,\n "Prompt": "22:15 check' % secs}}
        self.assertAlmostEqual(runner.alarm_due(once(t - 60, 1200)), t + 1140)
        self.assertEqual(runner.alarm_due(once(t - 3600, 60)), 0)  # long overdue: will not fire
        self.assertEqual(runner.alarm_due({"ts": t, "tool": {"args": '{\n "CronExpression": "0 * * * *"'}}), float("inf"))
        self.assertEqual(runner.alarm_due({"ts": t, "tool": {}}), 0)
        s = runner.Session("abc", "cli")
        s.last_step = (15, 3, None)
        s.updated = t - 60
        self.assertEqual(s.pose, "idle")
        s.alarm_due = t + 600
        self.assertEqual(s.pose, "parked")
        self.assertFalse(s.busy)

    def test_error_the_model_retried_past_is_hidden(self):
        tmp = tempfile.TemporaryDirectory()
        saved = runner.DIRS
        runner.DIRS = {"cli": tmp.name, "app": tmp.name}
        try:
            path = os.path.join(tmp.name, "conversations", "abc.db")
            error = _pb_bytes(24, _pb_bytes(3, _pb_bytes(2, "API error (attempt 1): request failed: EOF")))
            _write_db(path, [(0, 14, 3, _make_user_step("hi")), (1, 17, 3, error)])
            s = runner.Session("abc", "cli")
            self.assertTrue(s.read_db())
            self.assertEqual([it["kind"] for it in s.db_items if it["kind"] == "error"], ["error"])
            _write_db(path, [(2, 15, 3, b"")])
            st = os.stat(path)
            os.utime(path, (st.st_atime, st.st_mtime + 5))
            self.assertTrue(s.read_db())
            self.assertEqual([it for it in s.db_items if it["kind"] == "error"], [])
        finally:
            runner.DIRS = saved
            tmp.cleanup()


# requestedSchema exactly as agy 1.5.13 sent it for a two-question ask_question call.
ASK_SCHEMA = {"type": "object", "properties": {
    "q1": {"type": "string", "title": "Which color do you prefer?",
           "oneOf": [{"const": "1", "title": "(Recommended) red"}, {"const": "2", "title": "blue"}]},
    "q1_other": {"type": "string", "title": "Other", "description": "Optional free-form answer to: Which color do you prefer?"},
    "q2": {"type": "array", "title": "Which fruits do you like?",
           "items": {"anyOf": [{"const": "1", "title": "apple"}, {"const": "2", "title": "pear"}, {"const": "3", "title": "plum"}]}},
    "q2_other": {"type": "string", "title": "Other", "description": "Optional free-form answer to: Which fruits do you like?"},
}}


class AskQuestionTest(_RunnerHTTPTestBase):
    def _ask(self, sid):
        out = {}
        t = threading.Thread(target=lambda: out.update(r=runner.STORE.on_request("elicitation/create", {
            "sessionId": sid, "toolCallId": "call_1", "mode": "form",
            "message": "The agent has 2 questions.", "requestedSchema": ASK_SCHEMA})), daemon=True)
        t.start()
        s = runner.STORE.get(sid, "cli")
        for _ in range(100):
            if s.question:
                break
            time.sleep(0.01)
        return t, out, s

    def test_form_questions(self):
        qs = runner.form_questions(ASK_SCHEMA)
        self.assertEqual([q["key"] for q in qs], ["q1", "q2"])
        self.assertEqual(qs[0]["options"][0], {"id": "1", "name": "red", "recommended": True})
        self.assertFalse(qs[0]["multi"])
        self.assertTrue(qs[1]["multi"])
        self.assertEqual(qs[1]["other"], "q2_other")
        self.assertEqual([o["name"] for o in qs[1]["options"]], ["apple", "pear", "plum"])

    def test_answer_through_http(self):
        sid = "cli-ask"
        self._create_cli_session(sid, [(1, 14, 3, _make_user_step(text="hi"))])
        t, out, s = self._ask(sid)
        code, _, body = self.request("GET", f"/v1/sessions/{sid}")
        q = json.loads(body)["session"]["question"]
        self.assertEqual(len(q["questions"]), 2)
        self.assertTrue(json.loads(body)["session"]["waiting_on_you"])
        code, _, _ = self.request("POST", f"/v1/requests/{q['id']}", body={
            "answers": {"q1": "2", "q1_other": "", "q2": ["1", "3"], "q2_other": "kiwi", "junk": "x"}})
        self.assertEqual(code, 200)
        t.join(2)
        self.assertEqual(out["r"], {"action": "accept", "content": {"q1": "2", "q2": ["1", "3"], "q2_other": "kiwi"}})
        self.assertIsNone(s.question)

    def test_typed_message_answers_instead_of_steering(self):
        sid = "cli-ask-typed"
        self._create_cli_session(sid, [(1, 14, 3, _make_user_step(text="hi"))])
        t, out, s = self._ask(sid)
        code, _, body = self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "just ask me in text"})
        self.assertEqual(code, 202)
        self.assertIsNone(json.loads(body)["item"])
        t.join(2)
        self.assertEqual(out["r"], {"action": "accept", "content": {"q1_other": "just ask me in text"}})
        self.assertFalse(any(m == "session/cancel" for m, _ in self.acp_notifies))
        self.assertFalse(any(m == "session/prompt" for m, _ in self.acp_calls))

    def test_stop_cancels_question(self):
        sid = "cli-ask-stop"
        self._create_cli_session(sid, [(1, 14, 3, _make_user_step(text="hi"))])
        t, out, s = self._ask(sid)
        code, _, _ = self.request("POST", f"/v1/sessions/{sid}/cancel")
        self.assertEqual(code, 200)
        t.join(2)
        self.assertEqual(out["r"], {"action": "cancel"})
        self.assertIsNone(s.question)

    def test_stop_while_agy_starts_drops_the_message(self):
        sid = "cli-stop-starting"
        self._create_cli_session(sid, [(1, 14, 3, _make_user_step(text="hi"))])
        s = runner.STORE.sessions[sid]
        item = {"id": "live-x", "kind": "user", "text": "go", "ts": runner.now(), "live": True}
        s.sent[item["id"]] = [{"type": "text", "text": "go"}]
        s.pending.append(item)
        s.loaded = True
        s.stopped_at = runner.now() + 0.01
        runner.STORE._prompt(s, [item])
        self.assertFalse(any(m == "session/prompt" for m, _ in self.acp_calls))
        self.assertNotIn(item, s.pending)
        self.assertFalse(s.turn)

    def test_decline(self):
        sid = "cli-ask-decline"
        self._create_cli_session(sid, [(1, 14, 3, _make_user_step(text="hi"))])
        t, out, s = self._ask(sid)
        self.request("POST", f"/v1/requests/{s.question['id']}", body={"decline": True})
        t.join(2)
        self.assertEqual(out["r"], {"action": "decline"})


class BackendStabilityAndPerfTest(_RunnerHTTPTestBase):
    def test_get_session_does_not_load_the_conversation(self):
        import time

        sid = "cli-warm-check"
        self._create_cli_session(sid, [(0, 14, 3, _make_user_step(text="hello"))])

        code, _, _ = self.request("GET", f"/v1/sessions/{sid}")
        self.assertEqual(code, 200)
        time.sleep(0.05)
        self.assertEqual([m for m, _ in self.acp_calls], [])

    def test_sse_event_keep_state_models_slim_items_and_live_throttle(self):
        import time

        self.assertEqual(runner.EVENT_KEEP, 4000)

        sid = "cli-sse-perf"
        long_thought = ("First line\n" + ("deep thought " * 60)).strip()
        s = self._create_cli_session(sid, [
            (0, 14, 3, _make_user_step(text="start")),
        ])
        runner.STORE.models = [{"id": "m1", "name": "Model One"}, {"id": "m2", "name": "Model Two"}]
        s.read_db()
        s.flush(quiet=True)

        # 1) State change without model list change -> v2 omits static models
        seq0 = runner.EVENTS.seq
        s.model = "m1"
        s.flush(quiet=False)
        evs_v2 = runner.EVENTS.since(seq0, 0.05, version=2)
        state_evs = [e for e in evs_v2 if e["type"] == "state"]
        self.assertEqual(len(state_evs), 1)
        self.assertNotIn("models", state_evs[0]["state"])
        self.assertEqual(state_evs[0]["state"]["model"], "m1")

        # 2) When models list actually changes -> v2 state DOES include updated models
        seq1 = runner.EVENTS.seq
        s.models = [{"id": "m1", "name": "Model One"}, {"id": "m3", "name": "Model Three"}]
        s.flush(quiet=False)
        evs_v2 = runner.EVENTS.since(seq1, 0.05, version=2)
        state_evs = [e for e in evs_v2 if e["type"] == "state"]
        self.assertEqual(len(state_evs), 1)
        self.assertEqual([m["id"] for m in state_evs[0]["state"]["models"]], ["m1", "m3"])

        # 3) GET /v1/sessions/<id> still returns full models for client compatibility
        code, _, raw = self.request("GET", f"/v1/sessions/{sid}")
        self.assertEqual(code, 200)
        self.assertEqual([m["id"] for m in json.loads(raw)["session"]["models"]], ["m1", "m3"])

        # 4) v2 items SSE applies slim_item() while active v1 receives full item
        _write_db(s.db_path, [
            (0, 14, 3, _make_user_step(text="start")),
            (1, 15, 3, _make_planner_step(thought=long_thought, answer="ok")),
            (2, 132, 3, _make_tool_step(name="run_command", command="echo hi", output="BIG_OUTPUT" * 40, summary="run")),
        ])
        s.db_stamp = None
        with runner.EVENTS.subscribe(1):
            seq2 = runner.EVENTS.seq
            s.read_db()
            s.flush(quiet=False)
            v2_items = [e for e in runner.EVENTS.since(seq2, 0.05, version=2) if e["type"] == "items"]
            v1_items = [e for e in runner.EVENTS.since(seq2, 0.05, version=1) if e["type"] == "items"]
            self.assertEqual(len(v2_items), 1)
            self.assertEqual(len(v1_items), 1)
            v2_by_id = {it["id"]: it for it in v2_items[0]["upsert"]}
            v1_by_id = {it["id"]: it for it in v1_items[0]["upsert"]}
            self.assertNotIn("output", v2_by_id["s2"]["tool"])
            self.assertNotIn("command", v2_by_id["s2"]["tool"])
            self.assertTrue(v2_by_id["s1t"]["text"].startswith("First line\n") and len(v2_by_id["s1t"]["text"]) <= runner.SLIM_THOUGHT_MAX + 1)
            self.assertIn("BIG_OUTPUT", v1_by_id["s2"]["tool"]["output"])
            self.assertEqual(v1_by_id["s1t"]["text"], long_thought)

        # 5) Live streaming chunks: first chunk flushes immediately, rapid chunks within 200ms throttle,
        #    then flush after interval or when turn ends
        s.turn = True
        seq3 = runner.EVENTS.seq
        s.chunk("agent", "Hello")
        s.flush(quiet=False)
        first_evs = [e for e in runner.EVENTS.since(seq3, 0.05, version=2) if e["type"] == "items"]
        self.assertEqual(len(first_evs), 1)
        self.assertEqual(first_evs[0]["upsert"][0]["text"], "Hello")

        seq4 = runner.EVENTS.seq
        s.chunk("agent", " world")
        s.flush(quiet=False)
        self.assertEqual([e for e in runner.EVENTS.since(seq4, 0.01, version=2) if e["type"] == "items"], [])
        self.assertTrue(s.dirty)

        # Once LIVE_FLUSH_INTERVAL has passed, flush emits accumulated text
        s.last_live_flush -= runner.LIVE_FLUSH_INTERVAL + 0.05
        s.flush(quiet=False)
        next_evs = [e for e in runner.EVENTS.since(seq4, 0.05, version=2) if e["type"] == "items"]
        self.assertEqual(len(next_evs), 1)
        self.assertEqual(next_evs[0]["upsert"][0]["text"], "Hello world")
        self.assertFalse(s.dirty)

        # When turn finishes, final chunk flushes immediately without waiting for throttle window
        seq5 = runner.EVENTS.seq
        s.chunk("agent", "!")
        s.turn = False
        s.flush(quiet=False)
        end_evs = [e for e in runner.EVENTS.since(seq5, 0.05, version=2) if e["type"] == "items"]
        self.assertEqual(len(end_evs), 1)
        self.assertEqual(end_evs[0]["upsert"][0]["text"], "Hello world!")

    def test_acp_send_errors_and_prompt_deadlock_recovery(self):
        import time

        # 1) ACP._send converts OSError/AttributeError/None proc to AcpError and call() cleans pending
        acp = runner.Acp(lambda m, p: None, lambda m, p: {})
        acp.ready.set()
        with self.assertRaises(runner.AcpError):
            acp.call("session/prompt", {"sessionId": "s1"})
        self.assertEqual(acp.pending, {})

        class BrokenSocket:
            def sendall(self, data):
                raise BrokenPipeError("broken pipe")

        acp.sock = BrokenSocket()
        with self.assertRaises(runner.AcpError):
            acp.call("session/prompt", {"sessionId": "s1"})
        self.assertEqual(acp.pending, {})

        # notify() checks ready.wait return value
        acp_not_ready = runner.Acp(lambda m, p: None, lambda m, p: {})
        orig_wait = acp_not_ready.ready.wait
        acp_not_ready.ready.wait = lambda timeout=None: False
        try:
            with self.assertRaises(runner.AcpError):
                acp_not_ready.notify("session/cancel", {"sessionId": "s1"})
        finally:
            acp_not_ready.ready.wait = orig_wait

        # 2) Store._prompt recovers from unexpected exception without deadlocking inflight/turn/queue
        sid = "cli-deadlock-1"
        s = self._create_cli_session(sid, [])
        s.loaded = True

        first_started = threading.Event()
        release_first = threading.Event()
        calls = []

        def flaky_call(method, params, timeout=600, ready=True):
            calls.append((method, params))
            if len(calls) == 1:
                first_started.set()
                release_first.wait(timeout=3)
                raise BrokenPipeError("agy crashed mid-prompt")
            return {"stopReason": "end_turn"}

        runner.ACP.call = flaky_call
        c1, _, _ = self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "msg1"})
        self.assertEqual(c1, 202)
        self.assertTrue(first_started.wait(timeout=2))

        c2, _, r2 = self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "msg2", "invert": True})
        self.assertEqual(c2, 202)
        self.assertTrue(json.loads(r2)["item"].get("queued"))

        release_first.set()
        for _ in range(80):
            if not s.turn and s.inflight == 0 and len(calls) >= 2:
                break
            time.sleep(0.02)
        self.assertEqual(s.inflight, 0)
        self.assertFalse(s.turn)
        self.assertEqual(s.queue, [])
        self.assertEqual(len(calls), 2)
        self.assertTrue(any(p.get("kind") == "error" and "crashed" in p.get("text", "").lower() for p in s.pending))

        # 3) on_acp_exit wakes stuck requests and clears question; cancel clears s.sent
        slot = {"event": threading.Event(), "answer": "keep", "session": sid}
        runner.STORE.requests["req-1"] = slot
        s.question = {"id": "req-1", "title": "Q", "options": []}
        runner.STORE.on_acp_exit(runner.Acp(None, None, cwd=runner.STORE.acp_folder(sid)))
        self.assertTrue(slot["event"].is_set())
        self.assertIsNone(slot["answer"])
        self.assertIsNone(s.question)
        self.assertEqual(runner.STORE.requests, {})

    def test_with_db_busy_no_immutable_fallback_and_no_step_rollback(self):
        sid = "cli-db-lock"
        s = self._create_cli_session(sid, [
            (0, 14, 3, _make_user_step(text="msg 0")),
            (1, 15, 3, _make_planner_step(answer="ans 1")),
        ])
        self.assertTrue(s.read_db())
        self.assertEqual(sorted(s.steps.keys()), [0, 1])

        # 1) Busy/locked error must NOT fall back to immutable=1
        uris_seen = []

        def locked_connect(database, *args, **kwargs):
            uris_seen.append((database, kwargs.get("timeout")))
            raise sqlite3.OperationalError("database is locked")

        orig_connect = sqlite3.connect
        try:
            sqlite3.connect = locked_connect
            with self.assertRaises(sqlite3.OperationalError):
                runner.with_db(s.db_path, lambda con: None)
        finally:
            sqlite3.connect = orig_connect

        self.assertEqual(len(uris_seen), 1)
        self.assertNotIn("immutable=1", uris_seen[0][0])
        self.assertEqual(uris_seen[0][1], runner.DB_BUSY_TIMEOUT)

        # 2) read_db() preserves existing steps & db_stamp when locked
        _write_db(s.db_path, [
            (0, 14, 3, _make_user_step(text="msg 0")),
            (1, 15, 3, _make_planner_step(answer="ans 1")),
            (2, 14, 3, _make_user_step(text="msg 2")),
        ])
        st = os.stat(s.db_path)
        os.utime(s.db_path, (st.st_atime, st.st_mtime + 5))
        saved_stamp = s.db_stamp
        try:
            sqlite3.connect = locked_connect
            self.assertFalse(s.read_db())
        finally:
            sqlite3.connect = orig_connect
        self.assertEqual(sorted(s.steps.keys()), [0, 1])
        self.assertEqual(s.db_stamp, saved_stamp)

        # Next pass when lock clears reads step 2 cleanly
        self.assertTrue(s.read_db())
        self.assertEqual(sorted(s.steps.keys()), [0, 1, 2])

        # 3) Even if immutable=1 returns fewer steps (stale main file skipping -wal), read_db refuses rollback
        orig_with_db = runner._with_db
        s.db_stamp = None
        try:
            runner._with_db = lambda path, fn: (([(0, 14, 3, 10)], {}), True)
            self.assertFalse(s.read_db())
        finally:
            runner._with_db = orig_with_db
        self.assertEqual(sorted(s.steps.keys()), [0, 1, 2])

    def test_swarm_board_and_include_swarm_default_limit(self):
        coord = "coord-page-1"
        wid = "worker-page-1"
        self._create_cli_session(coord, [(0, 14, 3, _make_user_step(text="Start"))])
        self._create_cli_session(wid, [(0, 14, 3, _make_user_step(text="Work"))])

        swarm_dir = os.path.join(self.cli_dir, "brain", coord, ".system_generated", "swarm")
        os.makedirs(swarm_dir, exist_ok=True)
        with open(os.path.join(swarm_dir, "members.json"), "w") as f:
            json.dump({"title": "Big Board", "members": {"worker-a": {"conversation_id": wid, "phase": "RUNNING"}}}, f)
        with open(os.path.join(swarm_dir, "board.jsonl"), "w") as f:
            for seq in range(1, 66):
                agent = "worker-a" if seq == 5 else "coordinator"
                f.write(json.dumps({"seq": seq, "agent": agent, "text": f"post #{seq}"}) + "\n")
        runner.STORE.scan()

        # 1) Legacy GET /v1/swarms/<coord> (no params) returns full 65 posts
        code, _, raw = self.request("GET", f"/v1/swarms/{coord}")
        self.assertEqual(code, 200)
        doc = json.loads(raw)
        self.assertFalse(doc["board_has_older"])
        self.assertEqual(len(doc["swarm"]["board"]), 65)
        self.assertEqual(doc["swarm"]["board"][0]["seq"], 1)
        self.assertEqual(doc["swarm"]["board"][-1]["seq"], 65)

        # 4) include_swarm=1 defaults to at most 40 latest board posts with board_has_older=True
        code, _, raw_inc = self.request("GET", f"/v1/sessions/{wid}?slim=1&limit=10&include_swarm=1")
        self.assertEqual(code, 200)
        sw = json.loads(raw_inc)["session"]["swarm_detail"]
        self.assertEqual(len(sw["board"]), 40)
        self.assertEqual(sw["board"][0]["seq"], 26)
        self.assertEqual(sw["board"][-1]["seq"], 65)
        self.assertTrue(sw["board_has_older"])

    def test_caching_disk_hygiene_telemetry_and_body_timeout(self):
        import socket
        import time

        # 1) Session.summary() uses swarm_counts() and does NOT call swarm_detail()
        coord = "coord-cache-1"
        wid = "worker-cache-1"
        s_coord = self._create_cli_session(coord, [(0, 14, 3, _make_user_step(text="coord"))])
        s_worker = self._create_cli_session(wid, [(0, 14, 3, _make_user_step(text="work"))])
        s_worker.turn = True
        swarm_dir = os.path.join(self.cli_dir, "brain", coord, ".system_generated", "swarm")
        os.makedirs(swarm_dir, exist_ok=True)
        with open(os.path.join(swarm_dir, "members.json"), "w") as f:
            json.dump({"title": "Cache", "members": {"w1": {"conversation_id": wid, "phase": "RUNNING"}}}, f)
        with open(os.path.join(swarm_dir, "board.jsonl"), "w") as f:
            f.write(json.dumps({"seq": 1, "agent": "w1", "text": "hi"}) + "\n")
        runner.STORE.scan()

        detail_calls = []
        orig_detail = runner.STORE.swarm_detail

        def spy_detail(*args, **kwargs):
            detail_calls.append(args)
            return orig_detail(*args, **kwargs)

        runner.STORE.swarm_detail = spy_detail
        try:
            summ = s_coord.summary()
        finally:
            runner.STORE.swarm_detail = orig_detail
        self.assertEqual(detail_calls, [])
        self.assertEqual((summ["members"], summ["busy"]), (1, 1))

        # 2) board_snaps cached across emit_swarms calls when mt_board unchanged
        with runner.STORE.lock:
            snaps_before = runner.STORE.swarms[coord]["board_snaps"]
            runner.STORE.emit_swarms(quiet=True)
            self.assertIs(runner.STORE.swarms[coord]["board_snaps"], snaps_before)

        # 3) catalog() caches annotations by mtime/size
        ann_dir = os.path.join(self.cli_dir, "annotations")
        os.makedirs(ann_dir, exist_ok=True)
        ann_path = os.path.join(ann_dir, coord + ".pbtxt")
        with open(ann_path, "w") as f:
            f.write('title: "Cached Title"\n')
        ann_reads = []
        orig_read_ann = runner.read_annotation

        def spy_ann(p):
            ann_reads.append(p)
            return orig_read_ann(p)

        runner.read_annotation = spy_ann
        try:
            runner.STORE.catalog()
            runner.STORE.catalog()
            self.assertEqual(len(ann_reads), 1)
            self.assertEqual(s_coord.meta["title"], "Cached Title")
            with open(ann_path, "w") as f:
                f.write('title: "Updated Title"\n')
            st = os.stat(ann_path)
            os.utime(ann_path, (st.st_atime, st.st_mtime + 5))
            runner.STORE.catalog()
            self.assertEqual(len(ann_reads), 2)
            self.assertEqual(s_coord.meta["title"], "Updated Title")
        finally:
            runner.read_annotation = orig_read_ann

        # 4) Telemetry auto_vacuum=INCREMENTAL, buffered batch flush, and transaction rollback recovery
        t = runner.Telemetry(os.path.join(self.state_dir, "perf_telemetry.db"))
        t.record("ev1", ms=10)
        self.assertEqual(len(t.buffer), 1)
        rows = t.query({"kind": ["ev1"]})
        self.assertEqual(len(rows), 1)
        self.assertEqual(len(t.buffer), 0)
        av = t._open().execute("pragma auto_vacuum").fetchone()[0]
        self.assertEqual(av, 2)  # INCREMENTAL
        # Simulate error inside transaction -> must rollback so next write works
        db = t._open()
        db.execute("begin")
        self.assertTrue(db.in_transaction)
        t.add([(runner.now(), "runner", "ev2", None, 20.0, {})], flush=True)
        self.assertFalse(db.in_transaction)
        t.flush()
        self.assertEqual(len(t.query({"kind": ["ev2"]})), 1)

        # 5) cleanup_uploads removes >7d files and empty dirs while preserving fresh files
        old_dir = os.path.join(self.uploads_dir, "old-sess")
        new_dir = os.path.join(self.uploads_dir, "new-sess")
        os.makedirs(old_dir, exist_ok=True)
        os.makedirs(new_dir, exist_ok=True)
        old_file = os.path.join(old_dir, "old.png")
        new_file = os.path.join(new_dir, "new.png")
        with open(old_file, "wb") as f:
            f.write(b"old")
        with open(new_file, "wb") as f:
            f.write(b"new")
        eight_days_ago = time.time() - 8 * 86400
        os.utime(old_file, (eight_days_ago, eight_days_ago))
        removed = runner.cleanup_uploads()
        self.assertEqual(removed, 1)
        self.assertFalse(os.path.exists(old_file))
        self.assertFalse(os.path.exists(old_dir))
        self.assertTrue(os.path.exists(new_file))

        # 6) Atomic write for models.json & settings.json leaves no temp files
        runner.STORE._models(s_coord, {"models": {"availableModels": [{"modelId": "m1", "name": "M1"}], "currentModelId": "m1"}})
        self.assertTrue(os.path.isfile(runner.MODELS_CACHE))
        runner.write_settings({"defaultModel": "m1", "useG1Credits": True})
        with open(runner.SETTINGS_FILE) as f:
            self.assertTrue(json.load(f)["useG1Credits"])
        self.assertFalse(any(n.endswith(".tmp") for n in os.listdir(self.state_dir)))

        # 7) AgyLog skips Stream goroutine exited & .worktrees/ noise
        follower = runner.AgyLog()
        follower._line("I1121 13:47:22.1 1 stream.go:10] Stream goroutine exited normally")
        follower._line("W1121 13:47:22.2 1 repo.go:426] failed to scan /Users/x/work/.worktrees/wt1")
        follower._line("E1121 13:47:22.3 1 real.go:99] real failure")
        logged = runner.TELEMETRY.query({"kind": ["agy_log"]})
        self.assertEqual(len(logged), 1)
        self.assertIn("real failure", logged[0]["msg"])

        # 8) Handler._body() times out with HTTP 408 on stalled client
        orig_timeout = runner.BODY_READ_TIMEOUT
        runner.BODY_READ_TIMEOUT = 0.15
        try:
            sock = socket.create_connection(("127.0.0.1", self.port), timeout=2)
            try:
                sock.sendall(
                    f"POST /v1/sessions/{coord}/messages HTTP/1.0\r\n"
                    f"Content-Length: 100\r\n"
                    f"Content-Type: application/json\r\n\r\n"
                    f"{{\"text\": \"incomplete".encode()
                )
                resp_bytes = b""
                while True:
                    chunk = sock.recv(4096)
                    if not chunk:
                        break
                    resp_bytes += chunk
                self.assertIn(b"408", resp_bytes.splitlines()[0])
            finally:
                sock.close()
        finally:
            runner.BODY_READ_TIMEOUT = orig_timeout

    def test_worker_model_and_cwd_fallbacks_across_states_and_updates(self):
        coord = "coord-wm-1"
        w_run = "worker-wm-run"
        w_wait = "worker-wm-wait"
        w_stop = "worker-wm-stop"
        w_own = "worker-wm-own"

        s_coord = self._create_cli_session(coord, [(0, 14, 3, _make_user_step(text="Start"))])
        s_coord.cwd = "/Users/me/Projects/app"
        self._create_cli_session(w_run, [(0, 14, 3, _make_user_step(text="Run"))])
        self._create_cli_session(w_wait, [(0, 14, 3, _make_user_step(text="Wait"))])
        self._create_cli_session(w_stop, [(0, 14, 3, _make_user_step(text="Stop"))])
        s_own = self._create_cli_session(w_own, [(0, 14, 3, _make_user_step(text="Own"))])
        s_own.cwd = "/tmp/wt-isolated-share"

        runner.STORE.models = [
            {"id": "gemini-4-neon-high", "name": "Gemini 4 Neon (High)"},
            {"id": "gemini-3.8-flash-low", "name": "Gemini 3.8 Flash (Low)"},
        ]

        swarm_dir = os.path.join(self.cli_dir, "brain", coord, ".system_generated", "swarm")
        os.makedirs(swarm_dir, exist_ok=True)
        members_path = os.path.join(swarm_dir, "members.json")
        with open(members_path, "w") as f:
            json.dump({
                "title": "Model Fallback Swarm",
                "members": {
                    "coordinator": {
                        "conversation_id": coord,
                        "role": "coordinator",
                        "phase": "RUNNING",
                        "applied_model": "gemini-4-neon-high",
                    },
                    "monitor": {
                        "conversation_id": w_wait,
                        "role": "worker",
                        "phase": "RUNNING",
                        "applied_model": "gemini-4-neon-high",
                        "model": "gemini-4-neon-high",
                    },
                    "runner": {
                        "conversation_id": w_run,
                        "role": "worker",
                        "phase": "RUNNING",
                        "model": "Gemini 4 Neon (High)",
                    },
                    "stopped-w": {
                        "conversation_id": w_stop,
                        "role": "worker",
                        "phase": "STOPPED",
                        "desired_model": "gemini-3.8-flash-low",
                    },
                    "own-ws": {
                        "conversation_id": w_own,
                        "role": "worker",
                        "phase": "RUNNING",
                        "applied_model": "gemini-4-neon-high",
                    },
                },
            }, f)
        runner.STORE.scan()

        # 1) Unloaded workers (waiting / working / stopped) and coordinator all return canonical model IDs
        code, _, raw = self.request("GET", f"/v1/sessions/{w_wait}?slim=1&limit=80&include_swarm=0")
        self.assertEqual(code, 200)
        sess_wait = json.loads(raw)["session"]
        self.assertEqual(sess_wait["model"], "gemini-4-neon-high")
        self.assertEqual(sess_wait["cwd"], "/Users/me/Projects/app")

        code, _, raw = self.request("GET", f"/v1/sessions/{w_run}?slim=1&limit=80&include_swarm=0")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(raw)["session"]["model"], "gemini-4-neon-high")

        code, _, raw = self.request("GET", f"/v1/sessions/{w_stop}?slim=1&limit=80&include_swarm=0")
        self.assertEqual(code, 200)
        sess_stop = json.loads(raw)["session"]
        self.assertEqual(sess_stop["model"], "gemini-3.8-flash-low")
        self.assertEqual(sess_stop["cwd"], "/Users/me/Projects/app")

        # Worker with its own workspace keeps its own cwd
        code, _, raw = self.request("GET", f"/v1/sessions/{w_own}?slim=1&limit=80&include_swarm=0")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(raw)["session"]["cwd"], "/tmp/wt-isolated-share")

        # Coordinator also gets its model from members.json when unloaded
        code, _, raw = self.request("GET", f"/v1/sessions/{coord}?slim=1&limit=80&include_swarm=0")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(raw)["session"]["model"], "gemini-4-neon-high")

        # 2) Info endpoint also returns effective model & cwd
        code, _, raw = self.request("GET", f"/v1/sessions/{w_wait}/info")
        self.assertEqual(code, 200)
        info_doc = json.loads(raw)
        self.assertEqual(info_doc["model"], "gemini-4-neon-high")
        self.assertEqual(info_doc["cwd"], "/Users/me/Projects/app")

        # 3) Switching worker model via POST /v1/sessions/<id>/model updates both session and swarm_detail
        code, _, _ = self.request("POST", f"/v1/sessions/{w_wait}/model", body={"model": "gemini-3.8-flash-low"})
        self.assertEqual(code, 200)
        code, _, raw = self.request("GET", f"/v1/sessions/{w_wait}?slim=1&limit=80&include_swarm=1")
        self.assertEqual(code, 200)
        doc = json.loads(raw)["session"]
        self.assertEqual(doc["model"], "gemini-3.8-flash-low")
        monitor_m = next(m for m in doc["swarm_detail"]["members"] if m["conversation"] == w_wait)
        self.assertEqual(monitor_m["model"], "gemini-3.8-flash-low")

        # 4) Coordinator switching a worker's model in members.json updates loaded session too
        s_run = runner.STORE.get(w_run)
        s_run.model = "gemini-4-neon-high"
        with open(members_path, "w") as f:
            json.dump({
                "title": "Model Fallback Swarm",
                "members": {
                    "coordinator": {
                        "conversation_id": coord,
                        "role": "coordinator",
                        "phase": "RUNNING",
                        "applied_model": "gemini-4-neon-high",
                    },
                    "runner": {
                        "conversation_id": w_run,
                        "role": "worker",
                        "phase": "RUNNING",
                        "applied_model": "gemini-3.8-flash-low",
                    },
                },
            }, f)
        st = os.stat(members_path)
        os.utime(members_path, (st.st_atime, st.st_mtime + 5))
        runner.STORE.scan()
        self.assertEqual(s_run.effective_model, "gemini-3.8-flash-low")

    def test_model_survives_restart_and_falls_back_to_default(self):
        s = self._create_cli_session("m-keep", [(0, 14, 3, _make_user_step(text="hi"))])
        other = self._create_cli_session("m-new", [(0, 14, 3, _make_user_step(text="hi"))])
        runner.STORE.default_model = "gemini-4-neon-high"
        # Never loaded: the runner's default stands in until the engine reports one.
        self.assertEqual(other.summary()["model"], "gemini-4-neon-high")
        s.model = "gemini-3.8-flash-low"
        # A restart forgets what the engine said; organize.json still has it.
        with open(runner.ORGANIZE) as f:
            runner.STORE.org = json.load(f)
        fresh = runner.Session("m-keep", "cli")
        self.assertIsNone(fresh.model)
        self.assertEqual(fresh.summary()["model"], "gemini-3.8-flash-low")


def _make_board_wakeup_step(text="[swarm] new board message #5", ts=1795220141):
    meta = _pb_bytes(1, _pb_varint(1, ts))
    note = _pb_bytes(2, _pb_bytes(1, "System Message") + _pb_bytes(10, _pb_bytes(1, text)))
    return _pb_varint(1, 101) + _pb_varint(4, 3) + _pb_bytes(5, meta) + _pb_bytes(114, note)


def _make_error_step(message="API request failed: 500", ts=1795220145):
    meta = _pb_bytes(1, _pb_varint(1, ts))
    err = _pb_bytes(3, _pb_bytes(2, message))
    return _pb_varint(1, 17) + _pb_varint(4, 3) + _pb_bytes(5, meta) + _pb_bytes(24, err)


class NotificationAndSortStateMachineTest(_RunnerHTTPTestBase):
    def setUp(self):
        super().setUp()
        self.clock = [1795600000.0]
        runner.now = lambda: self.clock[0]

    def _rewrite_steps(self, sid, steps, mtime=None):
        db_path = os.path.join(self.cli_dir, "conversations", sid + ".db")
        _write_db(db_path, steps)
        t = mtime if mtime is not None else self.clock[0]
        os.utime(db_path, (t, t))
        s = runner.STORE.get(sid, "cli")
        s.db_stamp = None
        s.read_db()
        return s

    def test_concurrent_tools_and_workers_never_reorder_sidebar_sort_at(self):
        t0 = int(self.clock[0])
        s_old = self._create_cli_session("sess-old", [(0, 14, 3, _make_user_step("old", ts=t0 - 200))])
        s_new = self._create_cli_session("sess-new", [(0, 14, 3, _make_user_step("new", ts=t0 - 50))])
        s_worker = self._create_cli_session("sess-w", [(0, 14, 3, _make_user_step("w", ts=t0 - 40))])
        for sid, ts in (("sess-old", t0 - 200), ("sess-new", t0 - 50), ("sess-w", t0 - 40)):
            # On the test clock, not the wall clock (the files would otherwise be newer than t1).
            os.utime(os.path.join(self.cli_dir, "conversations", sid + ".db"), (ts, ts))
        s_old.read_db()
        s_new.read_db()
        s_worker.read_db()

        swarm_dir = os.path.join(self.cli_dir, "brain", "sess-old", ".system_generated", "swarm")
        os.makedirs(swarm_dir, exist_ok=True)
        with open(os.path.join(swarm_dir, "members.json"), "w") as f:
            json.dump({"title": "Old Swarm", "members": {"w1": {"conversation_id": "sess-w", "phase": "RUNNING"}}}, f)
        runner.STORE.scan()
        runner.STORE.process_notifications(boot=True, now_mono=10.0)

        self.assertEqual([x["id"] for x in runner.STORE.list()], ["sess-new", "sess-old"])
        old_sort_at = s_old.summary()["sort_at"]

        # Tool calls, thought, board wakeup on sess-old and replies on worker update db mtime,
        # but must NEVER change sess-old's sort_at or sidebar position!
        self.clock[0] += 100
        t1 = int(self.clock[0])
        self._rewrite_steps(
            "sess-old",
            [
                (1, 101, 3, _make_board_wakeup_step(ts=t1)),
                (2, 132, 3, _make_tool_step(name="run_command", ts=t1)),
                (3, 15, 3, _make_planner_step(thought="Thinking hard", answer="", ts=t1)),
            ],
            mtime=float(t1),
        )
        self._rewrite_steps(
            "sess-w",
            [(1, 15, 3, _make_planner_step(answer="Worker finished sub-task", ts=t1))],
            mtime=float(t1),
        )
        # Organize (rename/avatar) must also NOT change sort_at
        code, _, _ = self.request("POST", "/v1/sessions/sess-old/organize", body={"title": "Renamed", "shape": "nuage"})
        self.assertEqual(code, 200)

        runner.STORE.process_notifications(boot=False, now_mono=20.0)
        runner.STORE.process_notifications(boot=False, now_mono=25.0)
        self.assertEqual(s_old.summary()["sort_at"], old_sort_at)
        self.assertGreater(s_old.summary()["updated"], s_new.summary()["updated"])
        # Order stays stable: sess-new still first!
        self.assertEqual([x["id"] for x in runner.STORE.list()], ["sess-new", "sess-old"])

        # User sending a message to sess-old bumps sort_at WITHOUT unread blue dot or alert push
        self.clock[0] += 10
        code, _, _ = self.request("POST", "/v1/sessions/sess-old/messages", body={"text": "ping"})
        self.assertEqual(code, 202)
        self.assertEqual([x["id"] for x in runner.STORE.list()], ["sess-old", "sess-new"])
        self.assertLessEqual(s_old.summary()["unread_at"], s_old.summary()["read_at"])

    def test_answer_in_a_turn_agy_keeps_open_marks_unread(self):
        t0 = int(self.clock[0])
        sid = "open-turn-1"
        s = self._create_cli_session(sid, [(0, 14, 3, _make_user_step("start", ts=t0 - 100))])
        s.read_db()
        runner.STORE.process_notifications(boot=True, now_mono=100.0)
        self.clock[0] += 5
        s = self._rewrite_steps(sid, [
            (0, 14, 3, _make_user_step("start", ts=t0 - 100)),
            (1, 15, 3, _make_planner_step(answer="Done.", ts=int(self.clock[0]))),
        ])
        s.turn = True  # agy holds the prompt open after the final answer
        self.clock[0] += runner.ANSWERED_AFTER + 1
        self.assertTrue(s.working)
        self.assertFalse(s.busy)
        for mono in (200.0, 205.0, 210.0):
            runner.STORE.process_notifications(boot=False, now_mono=mono)
        self.assertGreater(s.summary()["unread_at"], s.summary()["read_at"])


    def test_worker_dot_after_a_post_not_after_checks_and_reading_it_keeps_coordinator(self):
        t0 = int(self.clock[0])
        coord, worker = "wdot-coord", "wdot-worker"
        s_coord = self._create_cli_session(coord, [(0, 14, 3, _make_user_step("go", ts=t0 - 50))])
        s_worker = self._create_cli_session(worker, [(0, 14, 3, _make_user_step("brief", ts=t0 - 40))])
        for sess in (s_coord, s_worker):
            sess.read_db()
        swarm_dir = os.path.join(self.cli_dir, "brain", coord, ".system_generated", "swarm")
        os.makedirs(swarm_dir, exist_ok=True)
        with open(os.path.join(swarm_dir, "members.json"), "w") as f:
            json.dump({"members": {"w": {"conversation_id": worker, "phase": "RUNNING"}}}, f)
        runner.STORE.scan()
        runner.STORE.process_notifications(boot=True, now_mono=10.0)

        def unread(sid):
            x = runner.STORE.sessions[sid].summary()
            return x["unread_at"] > x["read_at"]

        # A round of checks that ends back in a wait: nothing to read, no dot.
        self.clock[0] += 5
        ts = int(self.clock[0])
        steps = [(0, 14, 3, _make_user_step("brief", ts=t0 - 40)),
                 (1, 132, 3, _make_tool_step("run_command", ts=ts)),
                 (2, 132, 3, _make_tool_step("swarm_wait", ts=ts))]
        self._rewrite_steps(worker, steps)
        runner.STORE.process_notifications(boot=False, now_mono=20.0)
        self.assertFalse(unread(worker))

        # A board post, then back to waiting: the worker's row is unread, with no push or badge.
        self.clock[0] += 5
        ts = int(self.clock[0])
        steps += [(3, 132, 3, _make_tool_step("post_message", args={"content": "@coordinator [done] ok"}, ts=ts)),
                  (4, 132, 3, _make_tool_step("swarm_wait", ts=ts))]
        self._rewrite_steps(worker, steps)
        runner.STORE.process_notifications(boot=False, now_mono=30.0)
        self.assertTrue(unread(worker))
        self.assertEqual(runner.STORE._unread_count_locked(), 0)
        runner.STORE.org["sessions"].setdefault(worker, {})["pinned"] = 1.0
        pins = runner.STORE.sessions[coord].summary()["pinned_workers"]
        self.assertEqual([(p["id"], p["unread_at"] > p["read_at"], p["asking"]) for p in pins], [(worker, True, False)])

        # The coordinator answers too; reading the worker leaves the coordinator's dot alone.
        self.clock[0] += 5
        self._rewrite_steps(coord, [(0, 14, 3, _make_user_step("go", ts=t0 - 50)),
                                    (1, 15, 3, _make_planner_step(answer="Done.", ts=int(self.clock[0])))])
        runner.STORE.process_notifications(boot=False, now_mono=40.0)
        runner.STORE.process_notifications(boot=False, now_mono=43.0)
        self.assertTrue(unread(coord))
        code, _, _ = self.request("POST", f"/v1/sessions/{worker}/read", body={"device_id": "mac-1"})
        self.assertEqual(code, 200)
        self.assertFalse(unread(worker))
        self.assertTrue(unread(coord))

class RunnerReplaySuppressionTest(_RunnerHTTPTestBase):
    def test_async_session_load_history_replay_is_suppressed_and_tail_capped(self):
        sid = "replay-storm-session"
        steps = [
            (0, 14, 3, _make_user_step("Earlier question 1", ts=1795220100)),
            (1, 15, 3, _make_planner_step(thought="Thinking 1", answer="Earlier answer 1", ts=1795220105)),
            (2, 14, 3, _make_user_step("Earlier question 2", ts=1795220110)),
            (3, 15, 3, _make_planner_step(thought="Thinking 2", answer="Earlier answer 2", ts=1795220115)),
        ]
        s = self._create_cli_session(sid, steps)
        s.read_db()
        self.assertGreaterEqual(len(s.db_items), 4)

        # Simulate agy acp's async session/load: session/load returns immediately and then
        # blasts historical session/update notifications right as session/prompt starts.
        runner.STORE.ensure_loaded(s)
        self.assertTrue(s.loaded)
        self.assertGreater(s.replay_until, time.monotonic())

        runner.STORE.on_notify("session/update", {
            "sessionId": sid,
            "update": {"sessionUpdate": "available_commands_update", "availableCommands": []},
        })
        runner.STORE.on_notify("session/update", {
            "sessionId": sid,
            "update": {"sessionUpdate": "session_info_update", "title": "Historical Title"},
        })
        runner.STORE.on_notify("session/update", {
            "sessionId": sid,
            "update": {"sessionUpdate": "user_message_chunk", "content": {"type": "text", "text": "Earlier question 1"}},
        })
        for i in range(12):
            runner.STORE.on_notify("session/update", {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": f"Old thought {i}"}},
            })
            runner.STORE.on_notify("session/update", {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"Old answer {i}"}},
            })
            runner.STORE.on_notify("session/update", {
                "sessionId": sid,
                "update": {"sessionUpdate": "tool_call", "toolCallId": f"old-tc-{i}", "title": f"Old tool {i}", "status": "completed"},
            })

        # None of the async historical replay chunks should pollute s.tail.
        self.assertEqual(s.tail, [])

        # Once the replay window settles, genuine live turn chunks flow into s.tail normally,
        # and s.tail stays bounded (<= 4 items).
        s.replay_until = time.monotonic() - 0.1
        for i in range(6):
            runner.STORE.on_notify("session/update", {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": f"Live thought {i}"}},
            })
            runner.STORE.on_notify("session/update", {
                "sessionId": sid,
                "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": f"Live reply {i}"}},
            })

        self.assertGreater(len(s.tail), 0)
        self.assertLessEqual(len(s.tail), 4)
        self.assertEqual(s.tail[-1]["text"], "Live reply 5")

    def test_new_session_and_live_turn_metadata_never_suppress_or_wipe_live_tail(self):
        # Brand-new session (loaded via session/new, never session/load -> loaded_at == 0)
        sid_new = "new-session-live"
        with runner.STORE.lock:
            s_new = runner.Session(sid_new, "cli")
            s_new.loaded = True
            runner.STORE.sessions[sid_new] = s_new

        runner.STORE.on_notify("session/update", {
            "sessionId": sid_new,
            "update": {"sessionUpdate": "available_commands_update", "availableCommands": []},
        })
        runner.STORE.on_notify("session/update", {
            "sessionId": sid_new,
            "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Hello "}},
        })
        # Mid-turn auto-title session_info_update must not wipe live tail or suppress subsequent chunks
        runner.STORE.on_notify("session/update", {
            "sessionId": sid_new,
            "update": {"sessionUpdate": "session_info_update", "title": "Generated Title"},
        })
        runner.STORE.on_notify("session/update", {
            "sessionId": sid_new,
            "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "world!"}},
        })
        self.assertEqual(len(s_new.tail), 1)
        self.assertEqual(s_new.tail[0]["text"], "Hello world!")
        self.assertEqual(s_new.replay_until, 0.0)

        # Already-loaded session whose initial grace window expired: mid-turn session_info_update must not wipe live tail
        sid_loaded = "loaded-session-live"
        steps = [
            (0, 14, 3, _make_user_step("Initial Q", ts=1795220200)),
            (1, 15, 3, _make_planner_step(thought="Initial T", answer="Initial A", ts=1795220205)),
        ]
        s_loaded = self._create_cli_session(sid_loaded, steps)
        s_loaded.read_db()
        runner.STORE.ensure_loaded(s_loaded)
        # Unconfirmed initial grace window does not slide forever on chunks
        orig_until = s_loaded.replay_until
        runner.STORE.on_notify("session/update", {
            "sessionId": sid_loaded,
            "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Grace chunk"}},
        })
        self.assertEqual(s_loaded.replay_until, orig_until)

        # Once expired, live reply streams and survives mid-turn session_info_update
        s_loaded.replay_until = time.monotonic() - 0.1
        runner.STORE.on_notify("session/update", {
            "sessionId": sid_loaded,
            "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "Live "}},
        })
        runner.STORE.on_notify("session/update", {
            "sessionId": sid_loaded,
            "update": {"sessionUpdate": "session_info_update", "title": "Updated Title"},
        })
        runner.STORE.on_notify("session/update", {
            "sessionId": sid_loaded,
            "update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": "answer"}},
        })
        self.assertEqual(len(s_loaded.tail), 1)
        self.assertEqual(s_loaded.tail[0]["text"], "Live answer")




class AskedQuestionSlimTest(unittest.TestCase):
    def test_saved_thought_keeps_one_paragraph_per_section_in_slim_items(self):
        headed = {"id": "s3t", "kind": "thought", "text": "**Reading**\n\nThe user wants a plan.**Drafting**\n\nFirst I'll list.\n\n**Checking**\n\nDone."}
        self.assertEqual(runner.slim_item(headed)["text"], "**Reading**\n\n**Drafting**\n\n**Checking**")
        plain = {"id": "s4t", "kind": "thought", "text": "Looking at the files.\nThen more.\n\nSecond idea here.\n\n" + "x" * 700}
        self.assertEqual(runner.slim_item(plain)["text"].split("\n\n")[:2], ["Looking at the files.\nThen more.", "Second idea here."])
        self.assertEqual(len(runner.slim_item(plain)["text"].split("\n\n")[2]), runner.SLIM_THOUGHT_MAX + 1)

    def test_answered_question_keeps_questions_and_answers_in_slim_items(self):
        opts = ["(Recommended) " + "a practical long-horizon option " * 30, "an ambitious multi-stage option " * 30,
                "a layered two-track option " * 30]
        args = {"questions": [{"is_multi_select": False, "options": opts, "question": "Which bar should we set?"}]}
        output = "A1: " + opts[0]
        items = runner.step_items(0, 132, 3, _make_tool_step(
            name="ask_question", args=args, verb="", icon="", summary="", command=None, output=output))
        tool = runner.slim_item(items[0])["tool"]
        self.assertEqual(json.loads(tool["args"])["questions"][0]["options"], opts)
        self.assertEqual(tool["output"], output)
        other = runner.step_items(0, 132, 3, _make_tool_step(
            name="view_file", args={"Path": "/x"}, verb="", icon="", summary="", command=None, output="hi"))
        self.assertNotIn("output", runner.slim_item(other[0])["tool"])


class ChecklistTest(unittest.TestCase):
    def test_update_steps_carries_the_whole_list_into_slim_items(self):
        steps = [{"title": "Build  kit", "status": "done"}, {"title": "Smoke test", "status": "in_progress"},
                 {"title": "Launch", "status": "weird"}, {"title": "", "status": "pending"}] + \
                [{"title": "Step %d with a long enough title to blow past the args clip" % i, "status": "pending"} for i in range(10)]
        items = runner.step_items(0, 132, 3, _make_tool_step(
            name="update_steps", args={"steps": steps}, verb="", icon="", summary="", command=None, output="OK"))
        tool = runner.slim_item(items[0])["tool"]
        self.assertEqual(len(tool["steps"]), 13)
        self.assertEqual(tool["steps"][:3], [{"title": "Build kit", "status": "done"},
                                             {"title": "Smoke test", "status": "in_progress"},
                                             {"title": "Launch", "status": "pending"}])
        self.assertEqual(tool["act"], ["Updating steps", "Updated steps"])
        self.assertTrue(tool["detail"].startswith("1 of 14 done"))


class AgyOfflineStartTest(unittest.TestCase):
    def test_reads_the_process_log(self):
        with tempfile.TemporaryDirectory() as d:
            def write(pid, *lines):
                with open(os.path.join(d, "acp-server-20261127_150313-%d.log" % pid), "w") as f:
                    f.write("\n".join(lines) + "\n")
            write(1, 'E1127 errorreport.go:282] Failed to poll ListExperiments: error getting token source: '
                     'You are not logged into Antigravity.',
                  'I1127 http_helpers.go:787] URL: https://x.googleapis.com/v1internal:loadCodeAssist Trace: 0x1')
            write(2, 'W1127 cache.go:169] Cache(loadCodeAssistResponse): Singleflight refresh failed: '
                     'Post "https://x.googleapis.com/v1internal:loadCodeAssist": EOF')
            write(3, 'E1127 errorreport.go:282] Failed to poll ListExperiments: Post "https://x/v1internal:listExperiments": EOF')
            self.assertFalse(runner.agy_started_offline(1, d))
            self.assertTrue(runner.agy_started_offline(2, d))
            self.assertTrue(runner.agy_started_offline(3, d))
            self.assertFalse(runner.agy_started_offline(4, d))


class ComposerMenusTest(unittest.TestCase):
    def test_prompt_blocks_turn_existing_mentions_into_links_in_place(self):
        with tempfile.TemporaryDirectory() as d:
            path = os.path.join(d, "my notes.txt")
            open(path, "w").close()
            blocks = runner.prompt_blocks("look at @[%s] and @[/nope/missing] please" % path)
            self.assertEqual(blocks[0], {"type": "text", "text": "look at "})
            self.assertEqual(blocks[1]["type"], "resource_link")
            self.assertEqual(blocks[1]["uri"], "file://" + quote(path))
            self.assertEqual(blocks[1]["name"], "my notes.txt")
            self.assertEqual(blocks[2], {"type": "text", "text": " and @[/nope/missing] please"})
        self.assertEqual(runner.prompt_blocks("plain"), [{"type": "text", "text": "plain"}])
        self.assertEqual(runner.prompt_blocks(""), [])

    def test_remember_commands_dedupes_and_keeps_order(self):
        old = runner.COMMANDS_CACHE
        with tempfile.TemporaryDirectory() as d:
            runner.COMMANDS_CACHE = os.path.join(d, "commands.json")
            try:
                out = runner.remember_commands(runner.clean_commands([
                    {"name": "goal", "description": "Run until done."},
                    {"name": "gws", "description": "first"},
                    {"name": "/gws", "description": "second"},
                    {"name": ""},
                ]))
                self.assertEqual([c["name"] for c in out], ["goal", "gws"])
                self.assertEqual(out[1]["description"], "first")
                with open(runner.COMMANDS_CACHE) as f:
                    self.assertEqual(json.load(f), out)
            finally:
                runner.COMMANDS_CACHE = old

    def test_mention_index_and_ranking(self):
        with tempfile.TemporaryDirectory() as d:
            os.makedirs(os.path.join(d, "src", "app"))
            os.makedirs(os.path.join(d, "node_modules", "x"))
            for f in ("README.md", "src/app/main.py", "src/app/readme_extra.txt", "node_modules/x/readme.md"):
                open(os.path.join(d, f), "w").close()
            root = os.path.realpath(d)
            entries = runner.mention_index(root)
            rels = [r for r, _ in entries]
            self.assertIn(("src", True), entries)
            self.assertIn("src/app/main.py", rels)
            self.assertNotIn("node_modules/x/readme.md", rels)
            res = runner.mention_candidates(folder=d, query="readme")
            self.assertEqual(res["items"][0]["path"], "README.md")
            self.assertEqual(res["items"][0]["abs"], os.path.join(root, "README.md"))
            self.assertEqual(runner.mention_candidates(folder=d, query="mpy")["items"][0]["path"], "src/app/main.py")
            self.assertEqual(runner.mention_candidates(folder=d, query="")["items"][0],
                             {"kind": "folder", "path": "src", "abs": os.path.join(root, "src")})

    def test_agy_commands_prefers_the_conversations_own_list(self):
        class P:
            def __init__(self, cwd, commands, per):
                self.cwd, self.commands, self.session_commands = cwd, commands, per

        class Pool:
            def __init__(self, procs):
                self._p = procs

            def procs(self):
                return self._p

        class Store:
            def acp_folder(self, sid, cwd=None):
                return "/w"

        full = [{"name": "swarm"}, {"name": "goal"}]
        narrow = [{"name": "goal"}]
        old = runner.ACP, runner.STORE
        runner.ACP, runner.STORE = Pool([P(runner.AcpPool.key("/w"), full, {"coord": narrow})]), Store()
        try:
            self.assertEqual(runner.agy_commands("coord"), narrow)
            self.assertEqual(runner.agy_commands("other"), full)
            self.assertEqual(runner.agy_commands(folder="/w"), full)
        finally:
            runner.ACP, runner.STORE = old


class NativeWorkerMcpTest(unittest.TestCase):
    def test_native_worker_gets_plugin_mcp_servers(self):
        with tempfile.TemporaryDirectory() as d:
            for name, body in (("worker", b'\n\x06Native swarm worker "inbox".'), ("top", b"default-cli-project")):
                con = sqlite3.connect(os.path.join(d, name + ".db"))
                con.execute("create table trajectory_metadata_blob (id text, data blob)")
                con.execute("insert into trajectory_metadata_blob values ('main', ?)", (body,))
                con.commit()
                con.close()
            self.assertTrue(runner.native_worker(os.path.join(d, "worker.db")))
            self.assertFalse(runner.native_worker(os.path.join(d, "top.db")))
            self.assertFalse(runner.native_worker(os.path.join(d, "missing.db")))
            self.assertFalse(runner.native_worker(None))
            plugins = os.path.join(d, "plugins")
            for plugin, cfg in (("example", {"mcpServers": {"notes": {"url": "https://a/mcp/k"}}}),
                                ("local", {"mcpServers": {"x": {"command": "x"}}})):
                os.makedirs(os.path.join(plugins, plugin))
                with open(os.path.join(plugins, plugin, "mcp_config.json"), "w") as f:
                    json.dump(cfg, f)
            os.makedirs(os.path.join(plugins, "empty"))
            with mock.patch.object(runner, "PLUGINS_DIR", plugins):
                self.assertEqual(runner.plugin_mcp_servers(),
                                 [{"type": "http", "name": "notes", "url": "https://a/mcp/k", "headers": []}])
