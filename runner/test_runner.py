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


class _SwarmdHTTPTestBase(unittest.TestCase):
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
            "AUTHORED": runner.AUTHORED,
            "_authored": runner._authored,
            "UPLOADS": runner.UPLOADS,
            "MODELS_CACHE": runner.MODELS_CACHE,
            "ORGANIZE": runner.ORGANIZE,
            "GROUPS": runner.GROUPS,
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
        runner.AUTHORED, runner._authored = os.path.join(self.state_dir, "authored.json"), None
        runner.UPLOADS = self.uploads_dir
        runner.MODELS_CACHE = os.path.join(self.state_dir, "models.json")
        runner.ORGANIZE = os.path.join(self.state_dir, "organize.json")
        runner.GROUPS = os.path.join(self.state_dir, "groups")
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

    def test_image_meta_reads_size_and_orientation(self):
        png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR" + struct.pack(">II", 640, 480) + b"\x08\x02\x00\x00\x00"
        meta = runner.image_meta(png)
        self.assertEqual((meta["w"], meta["h"]), (640, 480))
        self.assertEqual(len(meta["key"]), 24)
        exif = b"Exif\0\0II*\0" + struct.pack("<IH", 8, 1) + struct.pack("<HHIHH", 0x0112, 3, 1, 6, 0) + b"\0" * 4
        jpeg = (b"\xff\xd8\xff\xe1" + struct.pack(">H", len(exif) + 2) + exif +
                b"\xff\xc0" + struct.pack(">HBHHB", 11, 8, 300, 400, 3) + b"\0" * 3 + b"\xff\xd9")
        self.assertEqual(runner.image_size(jpeg), (300, 400))
        self.assertIsNone(runner.image_size(b"not an image"))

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
        status, _, data = self.request("GET", "/v1/file?path=" + quote(path))
        self.assertEqual(status, 200)
        body = json.loads(data)
        self.assertTrue(body["binary"])
        self.assertEqual(body["text"], "")
        self.assertEqual(body["size"], 8)
        png = os.path.join(self.tmp.name, "draft.png")
        with open(png, "wb") as f:
            f.write(b"\x89PNG\r\n\x1a\n\x00\x00")
        body = json.loads(self.request("GET", "/v1/file?path=" + quote(png))[2])
        self.assertEqual(body["mime"], "image/png")
        status, headers, data = self.request("GET", "/v1/fs" + quote(png))
        self.assertEqual(headers.get("Content-Type"), "image/png")
        self.assertTrue(data.startswith(b"\x89PNG"))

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


class BoardAgentShapesTest(unittest.TestCase):
    WAKE = ("# New board posts for you, lead. Answer on the board with the post tool; your final message goes to the user, not to the board.\n"
            "channel: /lead\nhead: 18\nposts:\n  - seq: 17\n    channel: /lead\n    from: parser\n    ts: 2026-11-29 14:48\n"
            '    text: "@lead 12+30 = 42 (re #16)"\n  - seq: 18\n    channel: /lead/x\n    from: tester\n    ts: 2026-11-29 14:49\n'
            "    text: |-\n      @lead two lines\n\n      second: here\nmore: false")

    def test_woken_input_becomes_messages_from_the_senders(self):
        items = runner.board_input({"id": "s4", "kind": "user", "text": self.WAKE, "ts": 5, "ord": 16})
        self.assertEqual([(i["id"], i["kind"], i["sender"], i["seq"], i["text"]) for i in items],
                         [("s4", "inbox", "parser", 17, "@lead 12+30 = 42 (re #16)"),
                          ("s4p1", "inbox", "tester", 18, "@lead two lines\n\nsecond: here")])
        first = runner.board_input({"id": "s0", "kind": "user", "text": "do it\n\n<agentix-instructions>\nYou are lead\n</agentix-instructions>"})
        self.assertEqual(first, [{"id": "s0", "kind": "user", "text": "do it"}])
        hooked = runner.board_input({"id": "s0", "kind": "user", "text": "do it\n\n<mcp-instructions>\n## agentix\nYou are lead\n</mcp-instructions>"})
        self.assertEqual(hooked, [{"id": "s0", "kind": "user", "text": "do it"}])
        # swarmd names every post of a wake by its channel (ref: channel#n).
        woken = ("# New board posts for you, lead. Answer on the board with the post tool; your final message goes to the user, not to the board.\n"
                 "posts:\n  - ref: work#1384\n    from: worker-a\n    ts: 2026-11-30 09:26\n"
                 '    title: "Finish batch 603"\n    text: |-\n      @lead 清零\n\n      细节\n'
                 "  - ref: docs#3\n    from: docs-watch\n    ts: 2026-11-30 09:27\n    text: \"@lead ok\"\nmore: false")
        items = runner.board_input({"id": "s9", "kind": "user", "text": woken, "ts": 5, "ord": 16})
        self.assertEqual([(i["kind"], i["sender"], i["seq"], i.get("title"), i["text"]) for i in items],
                         [("inbox", "worker-a", 1384, "Finish batch 603", "@lead 清零\n\n细节"),
                          ("inbox", "docs-watch", 3, None, "@lead ok")])
        plain = {"id": "s1", "kind": "user", "text": "hello"}
        self.assertIs(runner.board_input(plain)[0], plain)

    MD_WAKE = ("New posts for you on the board, lead. Answer on the board with the post tool; your final message goes to the user, not to the board.\n\n"
               "## work#1384 Finish batch 603\nFrom worker-a to lead, 2026-11-30 09:26\n\n"
               "清零\n\n## 细节\n- a: b\n\n"
               "## docs#3\nFrom docs-watch, 2026-11-30 09:27\n\n@lead ok\n\n"
               "More posts came than fit here: read their channels for the rest.")

    def test_markdown_wake_becomes_messages_from_the_senders(self):
        items = runner.board_input({"id": "s9", "kind": "user", "text": self.MD_WAKE, "ts": 5, "ord": 16})
        self.assertEqual([(i["id"], i["sender"], i["seq"], i.get("title"), i["text"]) for i in items],
                         [("s9", "worker-a", 1384, "Finish batch 603", "清零\n\n## 细节\n- a: b"),
                          ("s9p1", "docs-watch", 3, None, "@lead ok")])
        read = ("# login-timeout\n\nAll 2 posts.\n\n## #1 排查\nFrom lead to parser, 2026-11-30 16:06\n\nFind it.\n\n"
                "## #2 根因\nFrom parser to lead, 2026-11-30 16:08\n\nPool is 4.\n\nMore posts follow: read again with since=2.")
        shown = runner.claude_tool("mcp__agentix__read", {}, 3, read)
        self.assertEqual([(p["seq"], p["agent"], p["title"], p["text"]) for p in shown["posts"]],
                         [(1, "lead", "排查", "Find it."), (2, "parser", "根因", "Pool is 4.")])
        spawned = runner.claude_tool("mcp__agentix__spawn", {"id": "parser", "brief": "b"}, 3,
                                     "The id parser was taken, so its id is parser-2. Started parser-2 on mac:~/w with claude-code/opus. Its brief is x#1. It is working on it now.")
        self.assertEqual(spawned["member"], "parser-2")

    def test_wake_posts_say_what_started_the_turn(self):
        text = ("New posts for you on the board, lead. Answer on the board with the post tool; your final message goes to the user, not to the board.\n\n"
                "## #6 检查 build 353\nFrom lead to lead, 2026-12-02 09:00\n\nlook at the review\n\n"
                "## jobs#9 tester 的回合失败\nFrom agentix to lead, 2026-12-02 09:31\n\ntester's turn failed and what it was given was not resent: timeout\n\n"
                "## jobs#10 done\nFrom tester to lead, tester, 2026-12-02 09:32\n\nok\n\n"
                "## app-bugs#3 App bug：输入框\nFrom agentix to lead, 2026-12-02 09:40\n\n输入框下沉\n\n"
                "## jobs#11 note\nFrom agentix to lead, 2026-12-02 09:41\n\nsomething else")
        items = runner.board_input({"id": "s2", "kind": "user", "text": text, "ts": 5, "ord": 8})
        self.assertEqual([(i["sender"], i.get("channel"), i.get("source"), i.get("about")) for i in items],
                         [("lead", None, "wake", None), ("agentix", "jobs", None, None), ("tester", "jobs", None, None),
                          ("agentix", "app-bugs", None, None), ("agentix", "jobs", None, None)])
        brief = runner.board_input({"id": "s0", "kind": "user", "text": text, "by": "brief"})
        self.assertEqual([i.get("brief") for i in brief], [True, None, None, None, None])

    def test_board_tools_are_drawn_as_the_swarm_tools(self):
        spawn = runner.claude_tool("mcp__agentix__spawn", {"name": "parser", "brief": "parse it"}, 3, "name: parser-2\nstate: idle")
        self.assertEqual((spawn["name"], spawn["member"], spawn["post"], spawn["done"]), ("swarm", "parser-2", "parse it", "Start @parser-2"))
        post = runner.claude_tool("mcp__agentix__post", {"text": "@lead done"}, 3, "seq: 9")
        self.assertEqual((post["name"], post["post"], post["done"]), ("post_message", "@lead done", "Post to @lead done"))
        # A post's title and a spawned agent's brief title are the one line the app shows.
        titled = runner.claude_tool("mcp__agentix__post", {"title": "解析完成", "text": "@lead done, see a.txt"}, 3, "seq: 10")
        self.assertEqual((titled["title"], titled["done"]), ("解析完成", "Post to @lead 解析完成"))
        spawned = runner.claude_tool("mcp__agentix__spawn", {"id": "lexer", "brief_title": "切分词法", "brief": "lex it"}, 3, "id: lexer\nstate: idle")
        self.assertEqual((spawned["member"], spawned["title"], spawned["post"]), ("lexer", "切分词法", "lex it"))
        read = runner.claude_tool("mcp__agentix__read", {}, 3, self.WAKE.split("\n", 1)[1])
        self.assertEqual((read["name"], [(p["seq"], p["agent"]) for p in read["posts"]]), ("read_board", [(17, "parser"), (18, "tester")]))
        self.assertEqual(runner.board_call("mcp_agentix_80ae67c1_wait", {"since": 17})[1:], ("swarm_wait", {"since": 17}))
        self.assertEqual(runner.board_call("call_mcp_tool", {"ServerName": "agentix_4a8bc82f", "ToolName": "agents", "Arguments": "{}"})[1], "swarm")
        self.assertIsNone(runner.board_call("mcp__things__things_overview", {}))
        progress = runner.claude_tool("mcp__agentix__progress", {"groups": [{"title": "ship it", "steps": []}]}, 3, "groups:")
        self.assertEqual((progress["name"], progress["done"]), ("swarm", "Update progress ship it"))
        seen = runner.claude_tool("mcp__agentix__read_conversation", {"agent": "parser"}, 3, "")
        self.assertEqual(seen["done"], "Read conversation @parser")
        # The board as a claude.ai connector is the same board.
        step = runner.claude_tool("mcp__claude_ai_agentix__progress_step", {"step": "ime", "status": "working"}, 3, "ok")
        self.assertEqual((step["name"], step["done"]), ("swarm", "Update progress"))

    def test_a_call_claude_code_refused_says_why(self):
        wrong = runner.claude_tool("mcp__claude_ai_hosts__progress_step", {"step": "ime"}, 7,
                                   "<tool_use_error>Error: No such tool available: mcp__claude_ai_hosts__progress_step</tool_use_error>")
        self.assertEqual((wrong["status"], wrong["detail"]), ("failed", "no such tool"))

    def test_a_claude_tool_call_is_found_in_its_transcript(self):
        with tempfile.TemporaryDirectory() as d, mock.patch.object(runner, "CLAUDE_PROJECTS", d):
            os.makedirs(os.path.join(d, "-x"))
            with open(os.path.join(d, "-x", "11111111-2222-3333-4444-555555555555.jsonl"), "w") as f:
                f.write('{"type":"assistant","message":{"content":[{"type":"tool_use","id":"toolu_abc"}]}}\n')
            self.assertEqual(runner.claude_session_of("toolu_abc"), "11111111-2222-3333-4444-555555555555")
            self.assertIsNone(runner.claude_session_of("toolu_other"))
            # A conversation the scan has not taken in yet is still named by its transcript.
            store = runner.Store.__new__(runner.Store)
            store.sessions, store.board = {}, {}
            self.assertEqual(store.whose(tool_use_id="toolu_abc"),
                             {"session_id": "11111111-2222-3333-4444-555555555555", "engine": "claude-code", "agent": None})
            self.assertEqual(store.whose(tool_use_id="toolu_other"), {})

    def test_a_board_call_shows_the_arguments_the_agent_gave(self):
        self.assertEqual(runner.board_args("mcp_agentix_b9e40f5a_agents", {"channel": "/", "toolSummary": "x"}), ("agents", {"channel": "/"}))
        self.assertEqual(runner.board_args("call_mcp_tool", {"ServerName": "agentix_1", "ToolName": "agents", "Arguments": '{"channel": "/"}'}),
                         ("agents", {"channel": "/"}))
        seen = runner.claude_tool("mcp__agentix__agents", {"channel": "/"}, 3, "agents: {}")
        self.assertEqual((seen["name"], json.loads(seen["args"])), ("swarm", {"channel": "/"}))

    def test_an_at_name_of_a_group_member_links_to_its_conversation(self):
        with mock.patch.object(runner.STORE, "board_names", {"parser": "c-1"}):
            text = runner.board_links("@parser is done, @nobody is not; see [parser](conversation://parser), a@parser, `@parser`")
        self.assertEqual(text, "[parser](conversation://c-1) is done, @nobody is not; see [parser](conversation://c-1), a@parser, `@parser`")

    def test_any_agent_named_with_an_at_links_under_its_display_name(self):
        with mock.patch.object(runner.STORE, "board_names", {}), mock.patch.object(runner.STORE, "board_labels", {}), \
                mock.patch.object(runner.STORE, "board", {}), mock.patch.object(runner, "_atomic_write_json"):
            runner.STORE.board_directory({"agents": {"kenil": {"session": "c-9", "label": "Infra"}, "rukut": {"session": "c-3"}}})
            text = runner.board_links("ask @kenil and @rukut")
        self.assertEqual(text, "ask [Infra](conversation://c-9) and [rukut](conversation://c-3)")

    def test_a_notification_names_agents_by_their_names(self):
        with mock.patch.object(runner.STORE, "board_names", {"kenil": "c-9"}), mock.patch.object(runner.STORE, "board_labels", {"kenil": "Infra"}):
            self.assertEqual(runner.clean_notification_text("ask @kenil, also `@kenil`, not `@types/node` or `ask @kenil`"), "ask Infra, also Infra, not @types/node or ask @kenil")

    def test_an_agent_written_as_code_stays_literal(self):
        with mock.patch.object(runner.STORE, "board_names", {"lead": "c-7"}), mock.patch.object(runner.STORE, "board_labels", {}):
            text = runner.board_links("回帖 @lead，`@lead` 和 `ask @lead` 不动\n```\n@lead\n```")
        self.assertEqual(text, "回帖 [lead](conversation://c-7)，`@lead` 和 `ask @lead` 不动\n```\n@lead\n```")


class SidebarListTest(_SwarmdHTTPTestBase):
    def test_a_board_group_from_the_hub_shows_as_the_leads_swarm(self):
        t0 = int(time.time())
        lead, worker = "board-lead-1", "board-worker-1"
        for sid in (lead, worker):
            self._create_cli_session(sid, [(0, 14, 3, _make_user_step(sid, ts=t0 - 30))]).read_db()
        group = {"session": lead, "title": "Ship", "model": "m",
                 "members": [{"name": "parser", "display_name": "Parser", "brief_title": "解析输入", "session": worker, "model": "m"}],
                 "posts": [{"seq": 4, "agent": "coordinator", "title": "解析输入", "text": "@parser parse it", "time": "2026-11-29T06:00:00.000Z"}]}
        self.assertEqual(self.request("POST", "/v1/board", body=group)[0], 200)
        runner.STORE.scan()
        detail = runner.STORE.swarm_detail(lead)
        self.assertEqual([(m["name"], m["conversation"], m["display_name"], m["brief_title"]) for m in detail["members"]],
                         [("parser", worker, "Parser", "解析输入")])
        self.assertEqual(runner.STORE.sessions[worker].title, "Parser")  # its board name, as the app's Member.label
        self.assertEqual(detail["board"][0]["title"], "解析输入")
        self.assertEqual((detail["board"][0]["text"], detail["plan"]), ("@parser parse it", None))
        self.assertNotIn(worker, [x["id"] for x in json.loads(self.request("GET", "/v1/sessions")[2])["sessions"]])
        progress = {"updated": t0, "groups": [{"title": "Ship", "steps": [{"id": "1", "title": "Parse", "status": "working", "involved": ["parser"],
                                                                        "count": {"current": 3, "total": 10, "unit": "files"}, "updated": t0}]}]}
        self.assertEqual(self.request("POST", "/v1/progress", body={"session": lead, "progress": progress})[0], 200)
        self.assertEqual(runner.STORE.swarm_detail(lead)["progress"], progress)
        self.assertEqual(json.loads(self.request("GET", "/v1/sessions/%s" % lead)[2])["session"]["progress"], progress)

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
        # Pinning again (an agent's update) keeps its place in pin order.
        self.assertEqual(self.request("POST", f"/v1/sessions/{c}/organize", body={"pinned": 1795000009.0})[0], 200)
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

    def test_archive_clears_pin_and_blocks_pinning(self):
        t0 = int(time.time())
        coord, worker, top, pbtxt_top = "ap-coord-1", "ap-worker-1", "ap-top-1", "ap-pbtxt-1"
        for sid in (coord, worker, top, pbtxt_top):
            self._create_cli_session(sid, [(0, 14, 3, _make_user_step(sid, ts=t0 - 30))]).read_db()
        swarm_dir = os.path.join(self.cli_dir, "brain", coord, ".system_generated", "swarm")
        os.makedirs(swarm_dir, exist_ok=True)
        with open(os.path.join(swarm_dir, "members.json"), "w") as f:
            json.dump({"title": "S", "members": {"w": {"conversation_id": worker, "phase": "RUNNING"}}}, f)
        # Simulate an agy annotation that has both archived: true and pinned: true on disk.
        ann_dir = os.path.join(self.cli_dir, "annotations")
        os.makedirs(ann_dir, exist_ok=True)
        with open(os.path.join(ann_dir, f"{pbtxt_top}.pbtxt"), "w") as f:
            f.write("archived: true\npinned: true\n")
        runner.STORE.catalog()
        runner.STORE.scan()

        # Legacy agy archived+pinned is cleaned on scan and stays unpinned after unarchive.
        listing = json.loads(self.request("GET", "/v1/sessions")[2])
        pb_row = next(x for x in listing["archived"] if x["id"] == pbtxt_top)
        self.assertFalse(pb_row["pinned"])
        self.assertEqual(self.request("POST", f"/v1/sessions/{pbtxt_top}/organize", body={"archived": False})[0], 200)
        listing = json.loads(self.request("GET", "/v1/sessions")[2])
        pb_row = next(x for x in listing["sessions"] if x["id"] == pbtxt_top)
        self.assertFalse(pb_row["pinned"])

        # Archiving a pinned top-level chat unpins it; pinning while archived is ignored; unarchiving does not re-pin.
        self.assertEqual(self.request("POST", f"/v1/sessions/{top}/organize", body={"pinned": 1795000001.0})[0], 200)
        self.assertEqual(self.request("POST", f"/v1/sessions/{top}/organize", body={"archived": True})[0], 200)
        listing = json.loads(self.request("GET", "/v1/sessions")[2])
        self.assertFalse(next(x for x in listing["archived"] if x["id"] == top)["pinned"])
        self.assertNotIn("pinned", runner.STORE.org["sessions"].get(top, {}))
        self.assertEqual(self.request("POST", f"/v1/sessions/{top}/organize", body={"pinned": 1795000009.0})[0], 200)
        self.assertNotIn("pinned", runner.STORE.org["sessions"].get(top, {}))
        self.assertEqual(self.request("POST", f"/v1/sessions/{top}/organize", body={"archived": False})[0], 200)
        listing = json.loads(self.request("GET", "/v1/sessions")[2])
        self.assertFalse(next(x for x in listing["sessions"] if x["id"] == top)["pinned"])

        # Archiving a pinned worker clears its pin and removes it from pinned_workers; unarchiving does not re-pin.
        self.assertEqual(self.request("POST", f"/v1/sessions/{worker}/organize", body={"pinned": 1795000002.0})[0], 200)
        listing = json.loads(self.request("GET", "/v1/sessions")[2])
        self.assertEqual([w["id"] for w in next(x for x in listing["sessions"] if x["id"] == coord)["pinned_workers"]], [worker])
        self.assertEqual(self.request("POST", f"/v1/sessions/{worker}/organize", body={"archived": True})[0], 200)
        listing = json.loads(self.request("GET", "/v1/sessions")[2])
        self.assertEqual(next(x for x in listing["sessions"] if x["id"] == coord)["pinned_workers"], [])
        self.assertEqual(self.request("POST", f"/v1/sessions/{worker}/organize", body={"pinned": 1795000009.0})[0], 200)
        self.assertNotIn("pinned", runner.STORE.org["sessions"].get(worker, {}))
        self.assertEqual(self.request("POST", f"/v1/sessions/{worker}/organize", body={"archived": False})[0], 200)
        listing = json.loads(self.request("GET", "/v1/sessions")[2])
        self.assertEqual(next(x for x in listing["sessions"] if x["id"] == coord)["pinned_workers"], [])

    def test_archive_while_busy_defers_until_turn_ends(self):
        t0 = int(time.time())
        sid = "defer-top-1"
        s = self._create_cli_session(sid, [(0, 14, 3, _make_user_step("hi", ts=t0 - 120)),
                                           (1, 15, 3, _make_planner_step(answer="done", ts=t0 - 110))])
        s.read_db()
        runner.STORE.scan()
        self.assertEqual(self.request("POST", f"/v1/sessions/{sid}/organize", body={"pinned": 1795000001.0})[0], 200)
        # Simulate an active turn: archiving defers without unpinning or cancelling.
        s.turn = True
        code, _, raw = self.request("POST", f"/v1/sessions/{sid}/organize", body={"archived": True, "pinned": False})
        self.assertEqual(code, 200)
        self.assertTrue(json.loads(raw).get("archive_pending"))
        self.assertFalse(s.archived)
        self.assertIn(sid, runner.STORE.archive_pending)
        self.assertTrue(runner.STORE.org["sessions"][sid].get("pinned"))
        # Flush while still busy keeps it active.
        runner.STORE.flush_pending_archives()
        self.assertFalse(s.archived)
        # Explicit unarchive cancels pending archive.
        self.assertEqual(self.request("POST", f"/v1/sessions/{sid}/organize", body={"archived": False})[0], 200)
        self.assertNotIn(sid, runner.STORE.archive_pending)
        # Sending a new message while pending archive also cancels it.
        self.assertEqual(self.request("POST", f"/v1/sessions/{sid}/organize", body={"archived": True, "pinned": False})[0], 200)
        self.assertIn(sid, runner.STORE.archive_pending)
        self.assertEqual(self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "wait, one more"})[0], 202)
        self.assertNotIn(sid, runner.STORE.archive_pending)
        s.pending.clear()
        s.queue.clear()
        # Re-request archive while busy; once turn ends, flush archives and unpins it.
        s.turn = True
        self.assertEqual(self.request("POST", f"/v1/sessions/{sid}/organize", body={"archived": True, "pinned": False})[0], 200)
        s.turn = False
        runner.STORE.flush_pending_archives()
        self.assertTrue(s.archived)
        self.assertNotIn("pinned", runner.STORE.org["sessions"].get(sid, {}))
        self.assertNotIn(sid, runner.STORE.archive_pending)


class SubagentMemberTest(_SwarmdHTTPTestBase):
    def test_subagents_are_named_by_role_not_type(self):
        """agy's invoke_subagent children all have agent_name `self` or `research`; the map and the
        senders of their reports use the role the parent gave each one, and equal roles stay apart."""
        t0 = int(time.time())
        lead, kids = "sub-lead", ["sub-a", "sub-b", "sub-c"]
        for sid in [lead] + kids:
            self._create_cli_session(sid, [(0, 14, 3, _make_user_step(sid, ts=t0 - 30))]).read_db()
        roles = {"sub-a": "Backend Perf Engineer", "sub-b": "WebView Perf Engineer", "sub-c": "WebView Perf Engineer"}
        con = sqlite3.connect(os.path.join(self.cli_dir, "conversation_summaries.db"))
        con.execute("create table conversation_summaries (conversation_id text primary key, title text, workspace_uris text,"
                    " agent_name text, parent_conversation_id text, step_count integer, app_data_dir text, raw_summary blob)")
        for sid in kids:
            raw = _pb_bytes(17, _pb_bytes(8, _pb_bytes(1, "self") + _pb_bytes(2, roles[sid])))
            con.execute("insert into conversation_summaries values (?, '', '[]', 'self', ?, 1, '', ?)", (sid, lead, raw))
        con.commit()
        con.close()
        runner.STORE.catalog()
        for sid in kids:
            runner.STORE.get(sid).turn = True
        members = runner.STORE.swarm_detail(lead)["members"]
        names = sorted(m["name"] for m in members)
        self.assertEqual(names, ["Backend Perf Engineer", "WebView Perf Engineer", "WebView Perf Engineer 2"])
        self.assertEqual({(m["kind"], m["parent"]) for m in members}, {("subagent", "coordinator")})
        self.assertEqual(runner.STORE.get("sub-a").title, "Backend Perf Engineer")
        sub = runner.STORE.get("sub-a")
        self.assertTrue(sub.summary()["subagent"])
        self.assertFalse(sub.state()["can_send"])
        self.assertFalse(runner.STORE.get(lead).summary()["subagent"])

    def test_a_finished_subagent_leaves_the_members(self):
        """A subagent belongs to its parent's tool call: once that call is over it is no member at all."""
        t0 = int(time.time())
        lead, kid = "fin-lead", "fin-kid"
        self._create_cli_session(lead, [(0, 14, 3, _make_user_step(lead, ts=t0 - 3600))]).read_db()
        self._create_cli_session(kid, [(0, 14, 3, _make_user_step(kid, ts=t0 - 3600)),
                                       (1, 15, 3, _make_planner_step(answer="done", ts=t0 - 3500))]).read_db()
        con = sqlite3.connect(os.path.join(self.cli_dir, "conversation_summaries.db"))
        con.execute("create table conversation_summaries (conversation_id text primary key, title text, workspace_uris text,"
                    " agent_name text, parent_conversation_id text, step_count integer, app_data_dir text, raw_summary blob)")
        con.execute("insert into conversation_summaries values (?, 'Checker', '[]', 'self', ?, 1, '', NULL)", (kid, lead))
        con.commit()
        con.close()
        runner.STORE.catalog()
        self.assertEqual(runner.STORE.swarm_detail(lead)["members"], [])
        self.assertEqual(runner.STORE.swarm_counts(lead), (0, 0))
        self.assertEqual(runner.STORE.pinned_workers(lead), [])


class PendingWakeTest(_SwarmdHTTPTestBase):
    def test_a_wake_sent_from_here_shows_as_messages_from_the_senders(self):
        s = self._create_cli_session("lead-1", [(0, 14, 3, _make_user_step(text="start"))])
        s.pending.append({"id": "live7", "ord": 2050000007, "kind": "user", "text": BoardAgentShapesTest.WAKE,
                          "ts": runner.now(), "live": True, "base": s.user_steps})
        s.turn = True
        got = [(i["id"], i["kind"], i.get("sender")) for i in s.items() if i["id"].startswith("live7")]
        self.assertEqual(got, [("live7", "inbox", "parser"), ("live7p1", "inbox", "tester")])


class DefaultModelTest(_SwarmdHTTPTestBase):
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

    def test_missing_folder_is_refused_before_agy(self):
        calls = []
        runner.ACP.call = lambda method, params, timeout=None: calls.append(method) or {}
        with self.assertRaises(ValueError):
            runner.STORE.new_session("hi", "/nonexistent-folder-for-test")
        self.assertEqual(calls, [])

    def test_explicit_model_wins(self):
        s, set_to = self._new("m-high")
        self.assertEqual(set_to, [])
        self.assertEqual(s.model, "m-high")


class ClaudeBypassTest(_SwarmdHTTPTestBase):
    def test_new_claude_session_starts_in_bypass(self):
        calls = []

        class Pool:
            def call(self, method, params, timeout=None):
                calls.append((method, params))
                return {"sessionId": "cc-new"} if method == "session/new" else {}

        orig = runner.CLAUDE.get
        runner.CLAUDE.get = lambda: Pool()
        try:
            runner.STORE.new_claude_session("", runner.HOME, agent="probe")
        finally:
            runner.CLAUDE.get = orig
        new = [p for m, p in calls if m == "session/new"]
        self.assertEqual(new[0]["configOptions"], [{"configId": "mode", "value": "bypassPermissions"}])


class SwarmdMediaTest(_SwarmdHTTPTestBase):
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
                    "key": it["media"][0]["key"],
                    "w": 4,
                    "h": 4,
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

        # Prompt has the sent-at line, 2 ACP image blocks + 1 text block for non-image file
        prompt = s.sent[item["id"]]
        self.assertTrue(prompt[0]["text"].startswith("<sent-at>"))
        prompt = prompt[1:]
        self.assertEqual(len(prompt), 3)
        self.assertEqual(prompt[0]["type"], "image")
        self.assertEqual(prompt[1]["type"], "image")
        self.assertEqual(prompt[2]["type"], "text")
        self.assertIn("附件 notes.txt 已保存在", prompt[2]["text"])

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

    def test_queued_message_drains_when_agy_turn_answers_with_open_prompt(self):
        # When an agy conversation has an armed schedule or background task, session/prompt stays open
        # after the agent finishes answering. A queued message must still be dispatched once the turn
        # becomes answered, without cancelling the schedule, and even if an earlier overlapping prompt
        # already returned while inflight stayed > 0.
        sid = "cli-queue-answered-1"
        s = self._create_cli_session(sid, [])
        s.loaded = True

        started = threading.Event()
        release = threading.Event()
        prompts_seen = []

        def hanging_call(method, params, timeout=600, ready=True):
            if method == "session/prompt":
                prompts_seen.append(params["prompt"])
                if len(prompts_seen) == 1:
                    started.set()
                    release.wait(timeout=5)
                return {"stopReason": "end_turn"}
            return {}

        runner.ACP.call = hanging_call

        # 1. Start turn 1 (session/prompt stays open, mimicking an armed schedule).
        c1, _, _ = self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "first"})
        self.assertEqual(c1, 202)
        self.assertTrue(started.wait(timeout=3))

        # 2. Queue a message with invert=True while turn 1 is busy.
        c2, _, r2 = self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "queued follow-up", "invert": True})
        self.assertEqual(c2, 202)
        live_q = json.loads(r2)["item"]
        self.assertTrue(live_q.get("queued"))

        # Turn 1 is still busy (just wrote reply < ANSWERED_AFTER ago): must NOT drain yet.
        s.user_steps = 1
        s.last_step = (15, 3, None)
        s.updated = time.time()
        runner.STORE.drain_idle_queues()
        self.assertEqual(len(prompts_seen), 1)
        self.assertEqual(len(s.queue), 1)

        # Turn 1 has stood answered for >= ANSWERED_AFTER -> drain_idle_queues dispatches without cancel.
        s.updated = time.time() - runner.ANSWERED_AFTER - 2
        self.assertTrue(s.answered)
        self.assertFalse(s.busy)
        runner.STORE.drain_idle_queues()
        # Immediately after dequeueing, the message is unqueued in s.pending so s.answered flips False.
        self.assertFalse(s.answered)
        self.assertTrue(s.busy)
        self.assertEqual(len(s.queue), 0)

        for _ in range(60):
            if len(prompts_seen) >= 2:
                break
            time.sleep(0.05)
        self.assertEqual(len(prompts_seen), 2)
        self.assertIn("queued follow-up", prompts_seen[1][0]["text"])
        self.assertNotIn("session/cancel", [m for m, _ in self.acp_notifies])
        release.set()

    def test_send_to_answered_open_prompt_does_not_queue_or_cancel(self):
        # An agy conversation whose previous session/prompt never returned (schedule) is already idle
        # once s.answered is True: even invert=True (or queue setting) sends right away without cancel.
        sid = "cli-answered-direct-1"
        s = self._create_cli_session(sid, [])
        s.loaded = True
        s.turn = True
        s.inflight = 1
        s.last_step = (15, 3, None)
        s.updated = time.time() - runner.ANSWERED_AFTER - 5
        self.assertTrue(s.answered)
        self.assertFalse(s.busy)

        code, _, raw = self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "new message", "invert": True})
        self.assertEqual(code, 202)
        item = json.loads(raw)["item"]
        self.assertFalse(item.get("queued"))
        self.assertNotIn("session/cancel", [m for m, _ in self.acp_notifies])
        deadline = time.time() + 3
        while time.time() < deadline and not any(m == "session/prompt" for m, _ in self.acp_calls):
            time.sleep(0.05)
        self.assertTrue(any(m == "session/prompt" for m, _ in self.acp_calls))

    def test_two_explicitly_queued_messages_dispatch_one_by_one_and_meta_reports_steering(self):
        # /v1/meta reports the current steering setting so the app predicts queue vs steer accurately.
        code, _, raw = self.request("GET", "/v1/meta")
        self.assertEqual(code, 200)
        self.assertTrue(json.loads(raw)["steering"])

        sid = "cli-queue-fifo-1"
        s = self._create_cli_session(sid, [])
        s.loaded = True
        started = threading.Event()
        release = threading.Event()
        prompts = []

        def controlled(method, params, timeout=600, ready=True):
            if method == "session/prompt":
                prompts.append(params["prompt"][0]["text"])
                if len(prompts) == 1:
                    started.set()
                    release.wait(timeout=5)
                return {"stopReason": "end_turn"}
            return {}

        runner.ACP.call = controlled
        self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "first"})
        self.assertTrue(started.wait(timeout=3))
        self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "q1", "invert": True})
        self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "q2", "invert": True})
        release.set()
        for _ in range(80):
            if len(prompts) >= 3 and not s.turn:
                break
            time.sleep(0.05)
        self.assertEqual(len(prompts), 3)
        self.assertIn("q1", prompts[1])
        self.assertNotIn("q2", prompts[1])
        self.assertIn("q2", prompts[2])

    def test_consecutive_steers_on_busy_session_never_mark_queued(self):
        # Sending a second normal (steer) message while a turn is busy (e.g. Claude Code or non-native
        # steer) cancels the running turn and holds the message briefly in s.queue until cancel returns,
        # but must NOT mark it queued=True (otherwise the UI flashes it in the Queued tray then back
        # into a blue bubble). Explicitly queueing (invert=True) still marks queued=True.
        sid = "cli-steer-no-queue-1"
        s = self._create_cli_session(sid, [])
        s.loaded = True
        started = threading.Event()
        release = threading.Event()
        prompts = []

        def controlled(method, params, timeout=600, ready=True):
            if method == "session/prompt":
                prompts.append(params["prompt"][0]["text"])
                if len(prompts) == 1:
                    started.set()
                    release.wait(timeout=5)
                    return {"stopReason": "cancelled"}
                return {"stopReason": "end_turn"}
            return {}

        runner.ACP.call = controlled
        c1, _, _ = self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "first"})
        self.assertEqual(c1, 202)
        self.assertTrue(started.wait(timeout=3))

        # Second normal steer message while turn 1 is still active: must NOT be marked queued.
        c2, _, r2 = self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "second steer"})
        self.assertEqual(c2, 202)
        live2 = json.loads(r2)["item"]
        self.assertFalse(live2.get("queued"))
        self.assertIn("session/cancel", [m for m, _ in self.acp_notifies])

        # Even if turn 1's user step lands in .db before cancel finishes, live2 stays visible in pending.
        _write_db(s.db_path, [(0, 14, 3, _make_user_step(text="first"))])
        s.db_stamp = None
        _, _, raw = self.request("GET", f"/v1/sessions/{sid}")
        items = json.loads(raw)["session"]["items"]
        live2_item = next((i for i in items if i["id"] == live2["id"]), None)
        self.assertIsNotNone(live2_item)
        self.assertFalse(live2_item.get("queued"))

        # Third message with invert=True (explicit queue) DOES mark queued=True.
        c3, _, r3 = self.request("POST", f"/v1/sessions/{sid}/messages", body={"text": "third queued", "invert": True})
        self.assertEqual(c3, 202)
        self.assertTrue(json.loads(r3)["item"].get("queued"))

        release.set()
        for _ in range(80):
            if len(prompts) >= 3 and not s.turn:
                break
            time.sleep(0.05)
        self.assertEqual(len(prompts), 3)
        self.assertIn("second steer", prompts[1])
        self.assertIn("third queued", prompts[2])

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

    def test_user_messages_reach_the_agent_with_the_time_sent(self):
        import time

        s = self._create_cli_session("cli-sent-at-1", [])
        sends = [({"text": "@parser 看一下"}, True), ({"text": "/swarm 修 bug"}, False),
                 ({"text": "board says hi", "by": "board"}, False)]
        for body, stamped in sends:
            self.acp_calls.clear()
            code, _, raw = self.request("POST", f"/v1/sessions/{s.id}/messages", body=body)
            self.assertEqual(code, 202)
            self.assertEqual(json.loads(raw)["item"]["text"], body["text"])  # the bubble has no time
            for _ in range(100):
                if any(m == "session/prompt" for m, _ in self.acp_calls):
                    break
                time.sleep(0.02)
            prompt = next(p for m, p in self.acp_calls if m == "session/prompt")["prompt"]
            text = prompt[0]["text"]
            self.assertTrue(text.startswith(body["text"]))
            self.assertEqual("<sent-at>" in text, stamped, text)
            if stamped:
                self.assertRegex(text, r"\n\n<sent-at>\d{4}-\d\d-\d\d \d\d:\d\d \(Asia/Shanghai\)</sent-at>$")
                self.assertEqual(runner.strip_hidden_blocks(text), body["text"])
            for _ in range(100):
                if not s.turn:
                    break
                time.sleep(0.02)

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
        c2, _, r2 = self.request("POST", f"/v1/sessions/{sid_fail}/messages", body={"text": "queued second", "invert": True})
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
    def test_subagent_report_is_signed_by_its_role(self):
        meta = _pb_bytes(1, _pb_varint(1, 1795916858))
        note = _pb_bytes(2, _pb_bytes(1, "Message from Infra DeepSeek Fixer (self)") + _pb_bytes(10, _pb_bytes(1, "Fixed.")))
        step = _pb_varint(1, 101) + _pb_varint(4, 3) + _pb_bytes(5, meta) + _pb_bytes(114, note)
        items = runner.step_items(3, 101, 3, step)
        self.assertEqual([(i["kind"], i["sender"], i["text"]) for i in items], [("inbox", "Infra DeepSeek Fixer", "Fixed.")])

    def test_agy_schedule_timer_and_cron_are_wakes_while_task_stays_note(self):
        def mk101(title, body, ts=1795916858):
            meta = _pb_bytes(1, _pb_varint(1, ts))
            note = _pb_bytes(2, _pb_bytes(1, title) + _pb_bytes(10, _pb_bytes(1, body)))
            return _pb_varint(1, 101) + _pb_varint(4, 3) + _pb_bytes(5, meta) + _pb_bytes(114, note)

        timer = runner.step_items(4, 101, 3, mk101("1h 30m timer: Timer has expired", "> 08:42 续巡"))
        self.assertEqual([(i["kind"], i.get("source")) for i in timer], [("wake", "timer")])

        cron = runner.step_items(5, 101, 3, mk101("cron (every 15 minutes): Cron trigger #1", "> 巡检"))
        self.assertEqual([(i["kind"], i.get("source")) for i in cron], [("wake", "timer")])

        # A background command mentioning "Cron" in its summary must NOT be misread as a cron timer.
        task = runner.step_items(6, 101, 3, mk101("Check Cron status finished", 'Task id "abc/task-6" finished with result:\n0'))
        self.assertEqual([(i["kind"], i.get("source"), i["text"]) for i in task], [("note", None, "Check Cron status finished")])


class IdleTaskWakeTest(_SwarmdHTTPTestBase):
    def test_agy_background_task_waking_idle_turn_becomes_task_wake(self):
        def mk101(title, body, ts):
            meta = _pb_bytes(1, _pb_varint(1, ts))
            note = _pb_bytes(2, _pb_bytes(1, title) + _pb_bytes(10, _pb_bytes(1, body)))
            return _pb_varint(1, 101) + _pb_varint(4, 3) + _pb_bytes(5, meta) + _pb_bytes(114, note)

        t0 = 1796200000
        # Mid-turn task completion (after a tool step) stays a note; post-reply task completion
        # (after an agent reply) wakes a new turn and becomes kind="wake", source="task".
        s = self._create_cli_session("agy-task-wake", [
            (0, 14, 3, _make_user_step(text="run checks", ts=t0)),
            (1, 132, 3, _make_tool_step(summary="first", ts=t0 + 1)),
            (2, 101, 3, mk101("First check finished", 'Task id "x/task-1" finished with result:\n0', ts=t0 + 2)),
            (3, 15, 3, _make_planner_step(answer="Waiting for the long check.", ts=t0 + 3)),
            (4, 101, 3, mk101("Long check finished", 'Task id "x/task-2" finished with result:\n0', ts=t0 + 600)),
            (5, 15, 3, _make_planner_step(answer="Long check passed.", ts=t0 + 605)),
        ])
        s.apply_db(s.load_db())
        by_id = {it["id"]: it for it in s.db_items}
        self.assertEqual(by_id["s2"]["kind"], "note")
        self.assertEqual((by_id["s4"]["kind"], by_id["s4"].get("source")), ("wake", "task"))



class BoardChangeTest(unittest.TestCase):
    def test_a_full_window_that_slides_is_an_append(self):
        self.assertEqual(runner.board_change(["a", "b", "c"], ["b", "c", "d"]), ("append", 2))
        self.assertEqual(runner.board_change(["a", "b", "c"], ["c", "d", "e"]), ("append", 1))
        self.assertEqual(runner.board_change(["a", "b"], ["a", "b", "c"]), ("append", 2))

    def test_nothing_new_and_real_changes(self):
        self.assertEqual(runner.board_change(["a", "b"], ["a", "b"]), (None, 0))
        self.assertEqual(runner.board_change(["a", "b", "c"], ["b", "c"]), (None, 0))
        self.assertEqual(runner.board_change(["a", "b", "c"], ["b", "x", "d"]), ("reset", 0))
        self.assertEqual(runner.board_change(["a", "b"], ["x", "y"]), ("reset", 0))
        self.assertEqual(runner.board_change(["a"], []), (None, 0))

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
        with tempfile.TemporaryDirectory() as d, mock.patch.object(runner, "APP_PREFS_FILE", os.path.join(d, "p.json")):
            self.assertEqual(runner.app_prefs(), {})
            self.assertEqual(runner.write_app_prefs({"hideThinking": 0, "bogus": True}), {"hideThinking": False})
            runner.write_app_prefs({"showEvents": True})
            self.assertEqual(runner.app_prefs(), {"hideThinking": False, "showEvents": True})


class ControlTest(_SwarmdHTTPTestBase):
    """GET/POST /v1/control: every setting the app offers, for the board's settings tool."""

    def test_list_and_change_each_kind(self):
        runner.STORE.models = [{"id": "m1", "name": "Model One"}, {"id": "m2", "name": "Model Two"}]
        prefs = os.path.join(self.state_dir, "app-prefs.json")
        with mock.patch.object(runner, "APP_PREFS_FILE", prefs), \
                mock.patch.object(runner, "plugins", lambda: [{"name": "example-tasks", "enabled": True}]), \
                mock.patch.object(runner, "agy_version", lambda: ""), \
                mock.patch.object(runner, "set_plugin") as set_plugin:
            status, _, raw = self.request("GET", "/v1/control")
            self.assertEqual(status, 200)
            body = json.loads(raw)
            rows = {r["key"]: r for r in body["settings"]}
            self.assertEqual(rows["defaultModel"]["options"], ["m1", "m2"])
            self.assertEqual(rows["appearance"]["value"], "system")
            self.assertIs(rows["hideThinking"]["value"], True)
            self.assertEqual(rows["sections"]["value"], [])
            self.assertIs(rows["plugin:example-tasks"]["value"], True)

            def change(key, value):
                status, _, raw = self.request("POST", "/v1/control", body={"key": key, "value": value})
                return status, json.loads(raw)

            self.assertEqual(change("defaultModel", "m2")[1]["value"], "m2")
            self.assertEqual(runner.STORE.default_model, "m2")
            self.assertEqual(change("defaultModel", "nope")[0], 400)
            self.assertEqual(change("agentMode", "plan")[1]["value"], "plan")
            seq = runner.EVENTS.seq
            self.assertEqual(change("appearance", "dark")[1]["value"], "dark")
            self.assertIn("list", [e["type"] for e in runner.EVENTS.since(seq, 0.05)])
            self.assertEqual(change("textScale", 1.16)[1]["value"], 1.16)
            self.assertEqual(change("textScale", 3)[0], 400)
            self.assertIs(change("hideThinking", False)[1]["value"], False)
            self.assertEqual(runner.app_prefs(), {"appearance": "dark", "textScale": 1.16, "hideThinking": False})
            # Apps before build 316 decode `prefs` as [String: Bool]: only switches go there, everything in appPrefs.
            listed = json.loads(self.request("GET", "/v1/sessions")[2])
            self.assertEqual(listed["prefs"], {"hideThinking": False})
            self.assertEqual(listed["appPrefs"], {"appearance": "dark", "textScale": 1.16, "hideThinking": False})
            self.assertEqual(change("sections", ["Work", "Life"])[1]["value"], ["Work", "Life"])
            self.assertEqual(change("plugin:example-tasks", False)[0], 200)
            set_plugin.assert_called_once_with("example-tasks", False)
            self.assertEqual(change("instructions", "Be brief.")[1]["value"], "Be brief.")
            self.assertEqual(change("rule:style", "No semicolons.")[1], {"key": "rule:style.md", "group": "Instructions",
                                                                       "label": "Antigravity rule (always_on)", "value": "No semicolons."})
            self.assertEqual(change("rule:style", "")[1]["value"], None)
            self.assertEqual(change("bogus", 1)[0], 404)


class VoiceRecordingBlockTest(unittest.TestCase):
    def test_transcript_hides_the_audio_note(self):
        sent = "修一下 parser\n\n<voice-recording>\n原始录音：\n/x/voice/a.wav\n</voice-recording>"
        self.assertEqual(runner.strip_hidden_blocks(sent), "修一下 parser")
        items = runner.step_items(0, 14, 3, _make_user_step(sent), sid="abc-123")
        self.assertEqual(items[0]["text"], "修一下 parser")
        self.assertEqual(runner.strip_hidden_blocks("plain text"), "plain text")

    def test_sent_at_line(self):
        # 2026-12-01 12:14 UTC is 20:14 in Shanghai
        self.assertEqual(runner.sent_at_block(1796127240), "<sent-at>2026-12-01 20:14 (Asia/Shanghai)</sent-at>")
        both = "hi\n\n<voice-recording>\n/x.wav\n</voice-recording>\n\n" + runner.sent_at_block(0)
        self.assertEqual(runner.strip_hidden_blocks(both), "hi")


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

    def test_time_leaves_out_idle_waits_and_runless_notices(self):
        def at(sec):
            return "2026-11-22T%02d:%02d:%06.3fZ" % (sec // 3600, sec % 3600 // 60, sec % 60)

        def step(kind, start, end, run="a", tool=None, **md):
            meta = {"createdAt": at(start), "completedAt": at(end), "executionId": run, **md}
            if tool:
                meta.update(source="CORTEX_STEP_SOURCE_MODEL", startedAt=at(start), toolCall={"name": tool})
            return {"type": "CORTEX_STEP_TYPE_" + kind, "metadata": meta, "plannerResponse": {}}

        def model(start, end, run="a"):
            return step("PLANNER_RESPONSE", start, end, run, viewableAt=at(start + 2), finishedGeneratingAt=at(end))

        steps = [
            model(0, 10),                                       # 2 s first token, 8 s writing
            step("RUN_COMMAND", 10, 20, tool="run_command"),     # 10 s tool
            model(22, 30),                                      # 2 s pause, then 2 + 6
            step("GENERIC", 30, 30 + 5 * 3600, tool="swarm_wait"),  # five hours on the board: no work
            model(5 * 3600 + 1, 5 * 3600 + 11),                 # 2 + 8
            step("ERROR_MESSAGE", 5 * 3600 + 71, 5 * 3600 + 71),  # a failed call and its backoff: 60 s retry
            model(5 * 3600 + 72, 5 * 3600 + 82),                # 1 s pause, 2 + 8
            model(9 * 3600, 9 * 3600 + 10),                     # four idle hours inside the run, then 2 + 8
            step("ERROR_MESSAGE", 1000, 1000, run=""),          # agy notices with no run span days
            step("ERROR_MESSAGE", 3 * 86400, 3 * 86400, run=""),
            model(20 * 3600, 20 * 3600 + 10, run="b"),          # a second run: 2 + 8
        ]
        t = runner.time_parts(steps)
        got = {g["key"]: g["seconds"] for g in t["groups"]}
        self.assertEqual(got, {"first_token": 12.0, "output": 46.0, "tools": 10.0, "retries": 60.0, "other": 3.0})
        self.assertEqual((t["total"], t["runs"]), (131.0, 2))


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


class LoadOutsideLockTest(unittest.TestCase):
    def test_a_plan_read_before_another_read_is_dropped(self):
        # The pump parses a file without the store lock (load_db) and takes it under the lock (apply_db).
        # A request that read the file in between already holds that state: the older plan must not win.
        tmp = tempfile.TemporaryDirectory()
        saved = runner.DIRS
        runner.DIRS = {"cli": tmp.name, "app": tmp.name}
        try:
            path = os.path.join(tmp.name, "conversations", "abc.db")
            _write_db(path, [(0, 14, 3, _make_user_step("hi"))])
            s = runner.Session("abc", "cli")
            plan = s.load_db()
            self.assertEqual(s.db_items, [])  # loading changes nothing yet
            stale = s.load_db()
            self.assertTrue(s.apply_db(plan))
            self.assertTrue(s.dirty)
            self.assertEqual([i["text"] for i in s.db_items], ["hi"])
            self.assertFalse(s.apply_db(stale))
            self.assertIsNone(s.load_db())  # nothing new on disk
            _write_db(path, [(1, 15, 3, _make_planner_step(answer="hello"))])
            st = os.stat(path)
            os.utime(path, (st.st_atime, st.st_mtime + 5))
            plan = s.load_db()
            self.assertTrue(s.read_db())  # a request read it first
            self.assertFalse(s.apply_db(plan))
            self.assertEqual([i["text"] for i in s.db_items], ["hi", "hello"])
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
        once = lambda ts, secs: {"ts": ts, "tool": {"name": "schedule", "args": '{\n "DurationSeconds": %d,\n "Prompt": "22:15 巡检' % secs}}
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

    def test_armed_schedules_since_agy_started(self):
        t = runner.now()
        sched = lambda ts, args, status="running": {"kind": "tool", "ts": ts, "tool": {"name": "schedule", "status": status, "args": args}}
        cron = '{\n "CronExpression": "*/15 * * * *",\n "IsDaemon": true,\n "Prompt": "巡检"'
        items = [
            sched(t - 7200, '{\n "CronExpression": "0 * * * *"'),  # before this agy started: already gone
            sched(t - 1800, cron),
            {"kind": "agent", "ts": t - 1700, "text": "ok"},
            sched(t - 1200, '{\n "DurationSeconds": "3600",\n "Prompt": "check"'),  # 40 minutes left
            sched(t - 1200, '{\n "DurationSeconds": 600,\n "Prompt": "fired"'),  # fired already
            sched(t - 600, '{\n "CronExpression": "0 9 * * *"', status="done"),  # ended
            sched(t - 60, cron),  # the same cron again
        ]
        armed = runner.armed_schedules(items, t - 3600, t)
        self.assertEqual([a for a, _ in armed], ['{\n "DurationSeconds": "3600",\n "Prompt": "check"', cron])
        self.assertAlmostEqual(armed[0][1], 2400, delta=1)
        self.assertIsNone(armed[1][1])
        self.assertEqual(runner.armed_schedules(items, t, t), [])
        # agy marks them done as it shuts down
        gone = [dict(it, tool=dict(it["tool"], status="done")) if it.get("tool") else it for it in items]
        self.assertEqual(runner.armed_schedules(gone, t - 3600, t), [])
        self.assertEqual(len(runner.armed_schedules(gone, t - 3600, t, ended=True)), 3)  # with the ended cron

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


class AskQuestionTest(_SwarmdHTTPTestBase):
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


class BackendStabilityAndPerfTest(_SwarmdHTTPTestBase):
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
        follower._line("W1121 13:47:22.2 1 repo.go:426] failed to scan /Users/developer/work/.worktrees/wt1")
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
        s_coord.cwd = "/tmp/work/demo"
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
        self.assertEqual(sess_wait["cwd"], "/tmp/work/demo")

        code, _, raw = self.request("GET", f"/v1/sessions/{w_run}?slim=1&limit=80&include_swarm=0")
        self.assertEqual(code, 200)
        self.assertEqual(json.loads(raw)["session"]["model"], "gemini-4-neon-high")

        code, _, raw = self.request("GET", f"/v1/sessions/{w_stop}?slim=1&limit=80&include_swarm=0")
        self.assertEqual(code, 200)
        sess_stop = json.loads(raw)["session"]
        self.assertEqual(sess_stop["model"], "gemini-3.8-flash-low")
        self.assertEqual(sess_stop["cwd"], "/tmp/work/demo")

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
        self.assertEqual(info_doc["cwd"], "/tmp/work/demo")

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


class SwarmdReplaySuppressionTest(_SwarmdHTTPTestBase):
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
        opts = ["(Recommended) " + "务实长程训练环境" * 30, "标杆级多阶段" * 30, "分层双轨" * 30]
        args = {"questions": [{"is_multi_select": False, "options": opts, "question": "合格标准定在哪一档？"}]}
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
        self.assertEqual(tool["act"], ["Update steps", "Update steps"])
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
            for plugin, cfg in (("agentix", {"mcpServers": {"agentix": {"url": "https://a/mcp/k"}}}),
                                ("local", {"mcpServers": {"x": {"command": "x"}}})):
                os.makedirs(os.path.join(plugins, plugin))
                with open(os.path.join(plugins, plugin, "mcp_config.json"), "w") as f:
                    json.dump(cfg, f)
            os.makedirs(os.path.join(plugins, "empty"))
            with mock.patch.object(runner, "PLUGINS_DIR", plugins):
                self.assertEqual(runner.plugin_mcp_servers(),
                                 [{"type": "http", "name": "agentix", "url": "https://a/mcp/k", "headers": []}])


class BugReportTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.saved = (runner.TELEMETRY, runner.REPORTS)
        runner.TELEMETRY = runner.Telemetry(os.path.join(self.tmp.name, "telemetry.db"))
        runner.REPORTS = os.path.join(self.tmp.name, "reports")

    def tearDown(self):
        runner.TELEMETRY, runner.REPORTS = self.saved
        self.tmp.cleanup()

    def test_report_saves_files_and_one_timeline(self):
        t = time.time()
        runner.log("before the report")
        runner.TELEMETRY.record("acp_slow", ms=3200.0, method="session/load")
        body = {
            "t": t, "device": "iphone", "build": 350, "note": "composer jumped", "id": "r1",
            "screenshot": base64.b64encode(b"\xff\xd8jpeg").decode(),
            "context": {"chat": "abc"},
            "app": [{"t": t - 2, "kind": "keyboard", "phase": "will_show"}],
            "web": [{"name": "chat", "trace": {"events": [{"t": t - 1, "kind": "dock", "rect": [0, 700, 390, 90]}]}}],
            "hub": {"events": [{"t": t - 3, "kind": "v1", "path": "/v1/sessions"}]},
        }
        out = runner.save_report(body)
        self.assertEqual(out["id"], "r1")
        with open(os.path.join(out["path"], "screenshot.jpg"), "rb") as f:
            self.assertEqual(f.read(), b"\xff\xd8jpeg")
        with open(os.path.join(out["path"], "report.json")) as f:
            saved = json.load(f)
        self.assertNotIn("screenshot", saved)
        self.assertTrue(any(e["kind"] == "log" and "before the report" in e["text"] for e in saved["runner"]["recent"]))
        with open(os.path.join(out["path"], "timeline.txt")) as f:
            timeline = f.read()
        self.assertIn("composer jumped", timeline)
        order = [k for k in ("v1", "keyboard", "dock", "REPORT") if k]
        positions = [timeline.index(" %s " % k) for k in order]
        self.assertEqual(positions, sorted(positions))
        self.assertIn("acp_slow", timeline)
        self.assertIn("web:chat", timeline)
