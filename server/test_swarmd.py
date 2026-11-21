import base64
import http.client
import json
import os
import sqlite3
import struct
import tempfile
import threading
import unittest
import urllib.parse
import zlib
from http.server import ThreadingHTTPServer

import swarmd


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
                    command=None, cwd="/tmp", output="ok", exit_code=0, ts=1795220142):
    call = _pb_bytes(2, name) + _pb_bytes(3, json.dumps(args or {}))
    meta = _pb_bytes(1, _pb_varint(1, ts)) + _pb_bytes(4, call)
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


class SwarmdMediaTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = self.tmp.name
        self.cli_dir = os.path.join(self.root, "antigravity-cli")
        self.app_dir = os.path.join(self.root, "antigravity")
        self.state_dir = os.path.join(self.root, "swarmd-state")
        self.uploads_dir = os.path.join(self.state_dir, "uploads")
        os.makedirs(os.path.join(self.cli_dir, "conversations"), exist_ok=True)
        os.makedirs(os.path.join(self.app_dir, "conversations"), exist_ok=True)
        os.makedirs(self.uploads_dir, exist_ok=True)

        self._orig = {
            "DIRS": swarmd.DIRS,
            "STATE": swarmd.STATE,
            "UPLOADS": swarmd.UPLOADS,
            "MODELS_CACHE": swarmd.MODELS_CACHE,
            "ORGANIZE": swarmd.ORGANIZE,
            "STORE": swarmd.STORE,
            "ACP": swarmd.ACP,
            "EVENTS": swarmd.EVENTS,
            "now": swarmd.now,
        }

        swarmd.DIRS = {"cli": self.cli_dir, "app": self.app_dir}
        swarmd.STATE = self.state_dir
        swarmd.UPLOADS = self.uploads_dir
        swarmd.MODELS_CACHE = os.path.join(self.state_dir, "models.json")
        swarmd.ORGANIZE = os.path.join(self.state_dir, "organize.json")
        swarmd.EVENTS = swarmd.Events()
        swarmd.STORE = swarmd.Store()

        self.acp_calls = []
        self.acp_notifies = []
        fake_acp = swarmd.Acp(swarmd.STORE.on_notify, swarmd.STORE.on_request)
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
        swarmd.ACP = fake_acp

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), swarmd.Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def tearDown(self):
        self.server.shutdown()
        self.server.server_close()
        self.thread.join(timeout=2)
        for k, v in self._orig.items():
            setattr(swarmd, k, v)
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

    def _create_cli_session(self, sid, steps):
        db_path = os.path.join(self.cli_dir, "conversations", sid + ".db")
        _write_db(db_path, steps)
        return swarmd.STORE.get(sid, "cli")

    def _create_app_session(self, sid, steps):
        db_path = os.path.join(self.app_dir, "conversations", sid + ".db")
        _write_db(db_path, steps)
        return swarmd.STORE.get(sid, "app")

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

        listed_ids = [x["id"] for x in swarmd.STORE.list()]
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
        swarmd.now = lambda: 1795229999.12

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
            headers={"Content-Type": "application/json", "Content-Length": str(swarmd.MAX_BODY_BYTES + 1)},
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
        self.assertNotIn("../conversation_summaries", swarmd.STORE.sessions)
        self.assertFalse(os.path.exists(os.path.join(self.state_dir, "conversation_summaries")))

    def test_sniff_mime_empty_fallback_and_extension_guess_and_uppercase_mime(self):
        # Explicit fallback="" must return "" so mimetypes.guess_type is reachable
        self.assertEqual(swarmd.sniff_mime(b"hello world", ""), "")
        self.assertEqual(swarmd.sniff_mime(b"hello world"), "application/octet-stream")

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

        swarmd.ACP.call = blocking_call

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

        swarmd.ACP.call = slow_call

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
                raise swarmd.AcpError("load boom")
            return {"stopReason": "end_turn"}

        swarmd.ACP.call = failing_call
        seq_before = swarmd.EVENTS.seq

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
        evs = swarmd.EVENTS.since(seq_before, 0.05, version=2)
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
        swarmd.STORE.scan()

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

        # 2) Slim + limit=2: omits swarm_detail, trims tool & thought, paginates cleanly with before=<oldest_id>
        code, _, raw_p1 = self.request("GET", f"/v1/sessions/{wid}?slim=1&limit=2")
        self.assertEqual(code, 200)
        p1 = json.loads(raw_p1)
        self.assertNotIn("swarm_detail", p1["session"])
        self.assertTrue(p1["has_older"])
        self.assertEqual(p1["oldest_id"], "s3")
        self.assertEqual([i["id"] for i in p1["session"]["items"]], ["s3", "s4a"])
        # s3 tool stripped of output/args/post
        s3_tool = p1["session"]["items"][0]["tool"]
        self.assertEqual(s3_tool["name"], "post_message")
        for dropped in ("output", "args", "command", "cwd", "exit", "post"):
            self.assertNotIn(dropped, s3_tool)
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
        self.assertEqual(p3["session"]["items"][1]["text"], "First line of deep reasoning")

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
        self.assertLessEqual(len(sw_doc["members"][0]["last_post"]["text"]), swarmd.MEMBER_POST_PREVIEW_MAX + 4)

        self.assertEqual(self.request("GET", "/v1/swarms/nonexistent")[0], 404)
        self.assertEqual(self.request("GET", f"/v1/sessions/{wid}?limit=0")[0], 400)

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

        swarmd.STORE.scan()
        with swarmd.STORE.lock:
            swarmd.STORE.emit_swarms(quiet=True)
            for s in (s_coord, s_worker, s_other1, s_other2):
                s.dirty = False

        # 1) Member activity/updated change only -> v2 receives ONLY swarm_members (no board), v1 receives full swarm
        seq0 = swarmd.EVENTS.seq
        with swarmd.STORE.lock:
            s_worker.updated = 12345.0
            swarmd.STORE.emit_swarms(quiet=False)

        v2_evs = swarmd.EVENTS.since(seq0, 0.05, version=2)
        v1_evs = swarmd.EVENTS.since(seq0, 0.05, version=1)
        self.assertEqual([e["type"] for e in v2_evs], ["swarm_members"])
        self.assertEqual(v2_evs[0]["id"], coord)
        self.assertNotIn("board", v2_evs[0])
        self.assertEqual(len(v2_evs[0]["members"]), 1)
        self.assertEqual([e["type"] for e in v1_evs], ["swarm"])
        self.assertEqual(len(v1_evs[0]["swarm"]["board"]), 1)

        # 2) No change -> neither v1 nor v2 receives duplicate events
        seq1 = swarmd.EVENTS.seq
        with swarmd.STORE.lock:
            swarmd.STORE.emit_swarms(quiet=False)
        self.assertEqual(swarmd.EVENTS.since(seq1, 0.01, version=2), [])
        self.assertEqual(swarmd.EVENTS.since(seq1, 0.01, version=1), [])

        # 3) Board append only -> scan() does NOT dirty unrelated sessions (or any session); v2 gets swarm_board append
        with open(board_path, "a") as f:
            f.write(json.dumps({"seq": 2, "agent": "alpha", "text": "post 2"}) + "\n")
        os.utime(board_path, (2000000001, 2000000001))
        swarmd.STORE.scan()
        self.assertFalse(s_other1.dirty)
        self.assertFalse(s_other2.dirty)
        self.assertFalse(s_coord.dirty)
        self.assertFalse(s_worker.dirty)

        seq2 = swarmd.EVENTS.seq
        with swarmd.STORE.lock:
            swarmd.STORE.emit_swarms(quiet=False)
        v2_evs = swarmd.EVENTS.since(seq2, 0.05, version=2)
        v1_evs = swarmd.EVENTS.since(seq2, 0.05, version=1)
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
        swarmd.STORE.scan()
        self.assertTrue(s_coord.dirty)
        self.assertTrue(s_worker.dirty)
        self.assertFalse(s_other1.dirty)
        self.assertFalse(s_other2.dirty)

        # 5) Board truncation/reset -> both v1 and v2 fall back to full swarm event
        with open(board_path, "w") as f:
            f.write(json.dumps({"seq": 1, "agent": "coordinator", "text": "fresh board"}) + "\n")
        os.utime(board_path, (2000000003, 2000000003))
        swarmd.STORE.scan()
        seq3 = swarmd.EVENTS.seq
        with swarmd.STORE.lock:
            swarmd.STORE.emit_swarms(quiet=False)
        v2_reset = swarmd.EVENTS.since(seq3, 0.05, version=2)
        v1_reset = swarmd.EVENTS.since(seq3, 0.05, version=1)
        self.assertEqual([e["type"] for e in v2_reset], ["swarm"])
        self.assertEqual([e["type"] for e in v1_reset], ["swarm"])
        self.assertEqual(v2_reset[0]["swarm"]["board"][0]["text"], "fresh board")

        # 6) Real HTTP SSE wire test for ?v=2 vs legacy ?v=1
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5)
        try:
            conn.request("GET", f"/v1/events?since={seq2}&boot={swarmd.EVENTS.boot}&v=2")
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
        self.assertEqual(swarmd.strip_cli_hints("Done.\n\n" + hint), "Done.")
        self.assertEqual(swarmd.strip_cli_hints(hint), "")
        keep = "Run /x (default shortcut a) inline is kept mid-line: no"
        self.assertEqual(swarmd.strip_cli_hints("say " + keep), "say " + keep)


if __name__ == "__main__":
    unittest.main()


class TelemetryTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.saved = swarmd.TELEMETRY
        swarmd.TELEMETRY = swarmd.Telemetry(os.path.join(self.tmp.name, "telemetry.db"))

    def tearDown(self):
        swarmd.TELEMETRY = self.saved
        self.tmp.cleanup()

    def test_client_batch_query_and_summary(self):
        t = swarmd.TELEMETRY
        n = t.from_client({"device": "iphone", "build": 17, "events": [
            {"t": swarmd.now(), "kind": "open", "session": "abc", "ms": 120, "cached": False},
            {"t": swarmd.now(), "kind": "open", "session": "abc", "ms": 480},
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
        self.assertEqual(kinds[("swarmd", "prompt")]["p50"], 5000)

    def test_agy_log_keeps_failures_and_folds_repeats(self):
        follower = swarmd.AgyLog()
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
        rows = swarmd.TELEMETRY.query({"kind": ["agy_log"]})
        self.assertEqual(len(rows), 3)
        self.assertEqual(rows[0]["session"] if rows[0]["level"] == "W" else
                         next(r for r in rows if r["level"] == "W")["session"], "c9bc6376-8059-4360-9bc3-8ddc603632d7")
        for key in follower.seen:
            follower.seen[key][0] -= 120
        follower._flush_repeats()
        repeat = swarmd.TELEMETRY.query({"kind": ["agy_log_repeat"]})
        self.assertEqual([r["count"] for r in repeat], [1])


class RunErrorTest(unittest.TestCase):
    def test_new_error_step_is_recorded_and_read(self):
        tmp = tempfile.TemporaryDirectory()
        saved = (swarmd.TELEMETRY, swarmd.DIRS)
        swarmd.TELEMETRY = swarmd.Telemetry(os.path.join(tmp.name, "t.db"))
        swarmd.DIRS = {"cli": tmp.name, "app": tmp.name}
        try:
            path = os.path.join(tmp.name, "conversations", "abc.db")
            _write_db(path, [(0, 14, 3, _make_user_step("hi"))])
            s = swarmd.Session("abc", "cli")
            self.assertTrue(s.read_db())
            error = _pb_varint(1, 17) + _pb_varint(4, 3) + _pb_bytes(9, "The stream was interrupted. Please continue.")
            _write_db(path, [(1, 17, 3, error)])
            st = os.stat(path)
            os.utime(path, (st.st_atime, st.st_mtime + 5))
            self.assertTrue(s.read_db())
            self.assertIn(1, s.steps)
            rows = swarmd.TELEMETRY.query({"kind": ["run_error"]})
            self.assertEqual(len(rows), 1)
            self.assertTrue(rows[0]["interrupted"])
        finally:
            swarmd.TELEMETRY, swarmd.DIRS = saved
            tmp.cleanup()
