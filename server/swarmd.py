#!/usr/bin/env python3
"""swarmd: the Swarm app's backend, running on the Mac where Antigravity CLI (`agy`) is signed in.

It owns one `agy acp` process (Antigravity CLI over the Agent Client Protocol), keeps every
conversation it has opened, follows the swarm boards Antigravity writes to disk, and serves
all of it over HTTP for the app (127.0.0.1:41120 unless SWARMD_HOST / SWARMD_PORT say otherwise;
with SWARMD_TOKEN set, every request must carry `Authorization: Bearer <token>`):

    GET  /v1/health
    GET  /v1/meta                           models and folders for a new conversation
    GET  /v1/sessions                       conversations (workers and archived left out), sections
    POST /v1/sessions   {text, cwd?, model?, swarm?, attachments?}   new conversation
    GET  /v1/sessions/<id>                  one conversation: transcript, swarm members, board
                                            (?slim=1&limit=80&before=<id>&include_swarm=0|1)
    GET  /v1/swarms/<id>                    one swarm's members and full board
    GET  /v1/sessions/<id>/items/<item>     one transcript item with its whole output
    GET  /v1/sessions/<id>/media/<step>/<idx>  image/media from a conversation step (?thumb=1)
    GET  /v1/sessions/<id>/uploads/<file>   uploaded attachment for a pending message
    GET  /v1/sessions/<id>/info             times, counts, tokens and what fills the context window
    POST /v1/sessions/<id>/messages {text, attachments?, invert?}   send (to a worker: only it receives it)
    POST /v1/sessions/<id>/cancel           stop the running turn
    POST /v1/sessions/<id>/model {model}    switch the model
    POST /v1/sessions/<id>/organize {pinned?, section?, archived?, title?}
    POST /v1/sections {sections} or {rename, to}   the user's own sections, in order
    POST /v1/requests/<id> {option}         answer a question the agent asked
    GET  /v1/events?since=<seq>&v=2         server-sent events: items, state, list, swarm(_members|_board), reset
    GET  /v1/usage                          remaining model quota per group (5-hour and weekly)
    GET  /v1/settings                       agy version and the settings.json keys the app can change
    POST /v1/settings {key: value, ...}     write those keys to agy's settings.json
    POST /v1/plugins/<name> {enabled}       enable or disable an agy plugin
    POST /v1/telemetry {device, build, events}   the app's timings and failures
    GET  /v1/telemetry?kind=&src=&session=&since=&until=&limit=   stored events, newest first
    GET  /v1/telemetry/summary?hours=24     count, p50, p95 and max per source and kind

Transcripts are read from Antigravity's own conversation files, so conversations made in the
Antigravity app show too (read only: only the CLI's can be driven from here). Text streams in
over ACP while a turn runs and is replaced by the file's copy once the step is written.

Standard library only, Python 3.9+ (it runs on the system python3).
"""

import base64
import binascii
import calendar
import json
import mimetypes
import os
import re
import sqlite3
import subprocess
import threading
import time
import traceback
import urllib.error
import urllib.request
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs, quote, unquote, urlparse

PORT = int(os.environ.get("SWARMD_PORT") or 41120)
HOST = os.environ.get("SWARMD_HOST") or "127.0.0.1"
TOKEN = os.environ.get("SWARMD_TOKEN") or ""
HOME = os.path.expanduser("~")
DIRS = {"cli": os.path.join(HOME, ".gemini", "antigravity-cli"), "app": os.path.join(HOME, ".gemini", "antigravity")}
STATE = os.path.join(HOME, ".local", "share", "swarmd")
MODELS_CACHE = os.path.join(STATE, "models.json")
ORGANIZE = os.path.join(STATE, "organize.json")
UPLOADS = os.path.join(STATE, "uploads")
FOLDERS = [os.path.join(HOME, "Projects"), os.path.join(HOME, "src"), os.path.join(HOME, "Repos")]
AGY = [os.environ.get("SWARMD_AGY") or os.path.join(HOME, ".local", "bin", "agy"), "acp", "--dangerously-skip-permissions"]
ENV = dict(os.environ, PATH="/opt/homebrew/bin:%s/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" % HOME)
EVENT_KEEP = 20000
MAX_BODY_BYTES = 25 * 1024 * 1024


def now():
    return time.time()


def log(*args):
    print(time.strftime("%H:%M:%S"), *args, flush=True)


# --- Events ---------------------------------------------------------------------------------


class Events:
    """A numbered log of changes that clients follow over SSE."""

    def __init__(self):
        self.cond = threading.Condition()
        self.items = []  # (seq, dict, versions or None)
        self.seq = 0
        self.boot = uuid.uuid4().hex[:8]  # a new boot means the client must reload

    def emit(self, kind, versions=None, **data):
        with self.cond:
            self.seq += 1
            data["type"] = kind
            data["seq"] = self.seq
            self.items.append((self.seq, data, versions))
            if len(self.items) > EVENT_KEEP:
                del self.items[: len(self.items) - EVENT_KEEP]
            self.cond.notify_all()

    def since_v(self, seq, timeout, version=1):
        bucket = 2 if version >= 2 else 1
        deadline = time.monotonic() + timeout
        with self.cond:
            while True:
                if self.items and seq < self.items[0][0] - 1:
                    return None, self.seq  # fell off the log: reload
                matched = [d for s, d, vs in self.items if s > seq and (vs is None or bucket in vs)]
                if matched:
                    return matched, self.seq
                rem = deadline - time.monotonic()
                if rem <= 0:
                    return [], self.seq
                self.cond.wait(rem)

    def since(self, seq, timeout, version=1):
        batch, _ = self.since_v(seq, timeout, version=version)
        return batch


EVENTS = Events()


# --- Telemetry ------------------------------------------------------------------------------


class Telemetry:
    """Timings and failures from swarmd, agy and the app, in one SQLite table kept 15 days.

    Query it on the Mac: sqlite3 ~/.local/share/swarmd/telemetry.db "select ..." or over HTTP:
    GET /v1/telemetry?kind=&src=&session=&since=&limit= and GET /v1/telemetry/summary?hours=24.
    """

    KEEP_DAYS = 15

    def __init__(self, path):
        self.path = path
        self.lock = threading.Lock()
        self.db = None
        self.last_prune = 0.0

    def _open(self):
        if self.db is None:
            os.makedirs(os.path.dirname(self.path), exist_ok=True)
            self.db = sqlite3.connect(self.path, check_same_thread=False, isolation_level=None)
            self.db.execute("pragma journal_mode=wal")
            self.db.execute("create table if not exists events (id integer primary key, t real not null,"
                            " src text not null, kind text not null, session text, ms real, data text)")
            self.db.execute("create index if not exists events_t on events(t)")
            self.db.execute("create index if not exists events_kind on events(kind, t)")
        return self.db

    def add(self, rows):
        """rows: (t, src, kind, session, ms, data dict)."""
        if not rows:
            return
        try:
            with self.lock:
                db = self._open()
                db.execute("begin")
                db.executemany("insert into events (t, src, kind, session, ms, data) values (?, ?, ?, ?, ?, ?)",
                               [(t, src, kind, session, ms, json.dumps(data, ensure_ascii=False) if data else None)
                                for t, src, kind, session, ms, data in rows])
                db.execute("commit")
                if now() - self.last_prune > 3600:
                    self.last_prune = now()
                    db.execute("delete from events where t < ?", (now() - self.KEEP_DAYS * 86400,))
        except sqlite3.Error as e:
            log("telemetry write failed", e)

    def record(self, kind, session=None, ms=None, src="swarmd", **data):
        self.add([(now(), src, kind, session, None if ms is None else round(ms, 1), data)])

    def from_client(self, body):
        """A batch the app sends: {device, build, events: [{t, kind, session?, ms?, src?, ...}]}."""
        device = str(body.get("device") or "app")[:20]
        build = body.get("build")
        rows = []
        for e in (body.get("events") or [])[:2000]:
            if not isinstance(e, dict) or not e.get("kind"):
                continue
            e = dict(e)
            t = e.pop("t", None)
            kind = str(e.pop("kind"))[:40]
            session = e.pop("session", None)
            ms = e.pop("ms", None)
            src = "%s/%s" % (device, str(e.pop("src", "app"))[:10])
            if build:
                e["build"] = build
            try:
                t = float(t)
            except (TypeError, ValueError):
                t = now()
            try:
                ms = None if ms is None else round(float(ms), 1)
            except (TypeError, ValueError):
                ms = None
            rows.append((t, src, kind, session if isinstance(session, str) else None, ms, e))
        self.add(rows)
        return len(rows)

    def query(self, q):
        def one(name, default=None):
            return (q.get(name) or [default])[0]
        where, args = ["t >= ?"], [float(one("since") or now() - 86400)]
        if one("until"):
            where.append("t < ?")
            args.append(float(one("until")))
        for col in ("kind", "session"):
            if one(col):
                where.append("%s = ?" % col)
                args.append(one(col))
        if one("src"):
            where.append("src like ?")
            args.append(one("src") + "%")
        limit = min(int(one("limit") or 500), 5000)
        with self.lock:
            rows = self._open().execute("select t, src, kind, session, ms, data from events where %s order by t desc limit ?"
                                        % " and ".join(where), args + [limit]).fetchall()
        return [dict({"t": t, "src": src, "kind": kind, "session": session, "ms": ms}, **json.loads(data or "{}"))
                for t, src, kind, session, ms, data in rows]

    def summary(self, hours):
        """Per kind and source: count, and the median, p95 and max of ms where there is one."""
        with self.lock:
            rows = self._open().execute("select src, kind, ms from events where t >= ?",
                                        (now() - hours * 3600,)).fetchall()
        groups = {}
        for src, kind, ms in rows:
            g = groups.setdefault((src.split("/")[0] if "/" in src else src, kind), [0, []])
            g[0] += 1
            if ms is not None:
                g[1].append(ms)
        out = []
        for (src, kind), (n, values) in sorted(groups.items()):
            row = {"src": src, "kind": kind, "count": n}
            if values:
                values.sort()
                row.update(p50=values[len(values) // 2], p95=values[min(len(values) - 1, int(len(values) * 0.95))],
                           max=values[-1])
            out.append(row)
        return {"hours": hours, "kinds": out}


TELEMETRY = Telemetry(os.path.join(STATE, "telemetry.db"))


class AgyLog:
    """Follow agy's own log (log/acp-server-*.log) and keep its warnings, errors, retries and
    cancels in telemetry. The same message repeated within a minute is counted, not stored again."""

    PATTERN = re.compile(r"^([IWEF])\d{4} (\d\d:\d\d:\d\d)\.\d+\s+\d+ ([\w.]+:\d+)\] (.*)")
    KEEP_INFO = re.compile(r"retrying|Cancel requested|FAILED|stream reading error|Stream goroutine exited|"
                           r"context deadline exceeded|timed out|TIMEOUT|disconnect|unavailable|RESOURCE_EXHAUSTED|"
                           r"quota|429|503|500", re.I)
    SKIP = re.compile(r"Monitor \w+ FINISHED: triggered=false, reason=\"(?!Failed)")

    def __init__(self):
        self.seen = {}  # key -> (first time, count)

    def start(self):
        threading.Thread(target=self._run, daemon=True).start()

    def _newest(self):
        folder = os.path.join(DIRS["cli"], "log")
        try:
            names = [n for n in os.listdir(folder) if n.startswith("acp-server-") and n.endswith(".log")]
        except OSError:
            return None
        return os.path.join(folder, max(names)) if names else None

    def _run(self):
        path, f = None, None
        while True:
            try:
                newest = self._newest()
                if newest and newest != path:
                    if f:
                        f.close()
                    path, f = newest, open(newest, "r", errors="replace")
                    f.seek(0, os.SEEK_END)  # only what happens from now on
                if f:
                    for line in f.readlines():
                        self._line(line.rstrip("\n"))
                self._flush_repeats()
            except Exception:
                log("agy log follow failed", traceback.format_exc())
                path, f = None, None
            time.sleep(2)

    def _line(self, line):
        m = self.PATTERN.match(line)
        if not m:
            return
        level, _, where, msg = m.groups()
        if level == "I" and not self.KEEP_INFO.search(msg):
            return
        if self.SKIP.search(msg):
            return
        sid = re.search(r"[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}", msg)
        key = (level, where, re.sub(r"[0-9a-f]{8}-[0-9a-f-]{27}|\d+(\.\d+)?", "#", msg)[:200])
        first = self.seen.get(key)
        if first and now() - first[0] < 60:
            first[1] += 1
            return
        self.seen[key] = [now(), 0]
        TELEMETRY.record("agy_log", session=sid.group(0) if sid else None, src="agy", level=level, where=where,
                         msg=msg[:1000])

    def _flush_repeats(self):
        for key, (t, n) in list(self.seen.items()):
            if now() - t >= 60:
                if n:
                    TELEMETRY.record("agy_log_repeat", src="agy", level=key[0], where=key[1], msg=key[2], count=n)
                del self.seen[key]


AGY_LOG = AgyLog()


# --- ACP client -----------------------------------------------------------------------------


class AcpError(Exception):
    pass


class Acp:
    """One `agy acp` process, restarted when it dies."""

    def __init__(self, on_notify, on_request):
        self.on_notify = on_notify
        self.on_request = on_request
        self.lock = threading.Lock()
        self.pending = {}  # id -> [event, result]
        self.next_id = 0
        self.proc = None
        self.ready = threading.Event()
        self.generation = 0
        self.caps = {}

    def start(self):
        threading.Thread(target=self._run, daemon=True).start()

    def _run(self):
        while True:
            try:
                started = now()
                self._spawn()
                self.proc.wait()
                log("agy acp exited", self.proc.returncode)
                TELEMETRY.record("agy_exit", code=self.proc.returncode, uptime=round(now() - started),
                                 generation=self.generation)
            except Exception:
                log("agy acp failed", traceback.format_exc())
                TELEMETRY.record("agy_exit", error=traceback.format_exc()[-500:])
            self.ready.clear()
            with self.lock:
                for slot in self.pending.values():
                    slot[1] = {"error": {"message": "agy restarted"}}
                    slot[0].set()
                self.pending.clear()
            time.sleep(3)

    def _spawn(self):
        t0 = now()
        self.proc = subprocess.Popen(AGY, cwd=HOME, env=ENV, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                     stderr=subprocess.DEVNULL, bufsize=0)
        self.generation += 1
        threading.Thread(target=self._read, args=(self.proc,), daemon=True).start()
        init = self.call("initialize", {"protocolVersion": 1, "clientCapabilities": {
            "fs": {"readTextFile": False, "writeTextFile": False}, "terminal": False}}, ready=False) or {}
        self.caps = (init.get("agentCapabilities") or {}).get("promptCapabilities") or {}
        self.call("authenticate", {"methodId": "oauth-personal"}, ready=False)
        time.sleep(6)  # creating a conversation in the first seconds races agy's own startup
        log("agy acp ready, generation", self.generation)
        TELEMETRY.record("agy_ready", ms=(now() - t0) * 1000, generation=self.generation)
        self.ready.set()
        STORE.on_acp_ready()

    def _read(self, proc):
        for line in proc.stdout:
            try:
                msg = json.loads(line)
            except ValueError:
                continue
            try:
                if "method" in msg and "id" in msg:
                    threading.Thread(target=self._answer, args=(msg,), daemon=True).start()
                elif "method" in msg:
                    self.on_notify(msg["method"], msg.get("params") or {})
                elif "id" in msg:
                    with self.lock:
                        slot = self.pending.pop(msg["id"], None)
                    if slot:
                        slot[1] = msg
                        slot[0].set()
            except Exception:
                log("acp message failed", traceback.format_exc())

    def _answer(self, msg):
        try:
            result = self.on_request(msg["method"], msg.get("params") or {})
            self._send({"jsonrpc": "2.0", "id": msg["id"], "result": result})
        except Exception as e:
            self._send({"jsonrpc": "2.0", "id": msg["id"], "error": {"code": -32603, "message": str(e)}})

    def _send(self, obj):
        data = (json.dumps(obj, ensure_ascii=False) + "\n").encode()
        with self.lock:
            self.proc.stdin.write(data)
            self.proc.stdin.flush()

    def notify(self, method, params):
        self.ready.wait(120)
        self._send({"jsonrpc": "2.0", "method": method, "params": params})

    def call(self, method, params, timeout=600, ready=True):
        if ready and not self.ready.wait(120):
            raise AcpError("agy is not ready")
        slot = [threading.Event(), None]
        with self.lock:
            self.next_id += 1
            rid = self.next_id
            self.pending[rid] = slot
        t0 = now()
        self._send({"jsonrpc": "2.0", "id": rid, "method": method, "params": params})
        sid = params.get("sessionId")
        if not slot[0].wait(timeout):
            with self.lock:
                self.pending.pop(rid, None)
            TELEMETRY.record("acp_error", session=sid, ms=(now() - t0) * 1000, method=method, error="timed out")
            raise AcpError("%s timed out" % method)
        msg = slot[1]
        ms = (now() - t0) * 1000
        if "error" in msg:
            error = msg["error"].get("message") or json.dumps(msg["error"])
            TELEMETRY.record("acp_error", session=sid, ms=ms, method=method, error=error[:500])
            raise AcpError(error)
        if ms > 3000 and method != "session/prompt":  # a prompt's time is in the prompt event
            TELEMETRY.record("acp_slow", session=sid, ms=ms, method=method)
        return msg.get("result")


# --- Antigravity's conversation files --------------------------------------------------------
#
# Every conversation is a SQLite file, <data dir>/conversations/<id>.db, whose `steps` table
# holds one protobuf message per step. The schema is not published; the field numbers below
# were read off real conversations (agy 1.5, Antigravity 2.33) and are the same in both apps.


def pb(data):
    """Decode one protobuf message into [(field, value)]; value is an int or bytes."""
    out, i, n = [], 0, len(data)
    while i < n:
        key = shift = 0
        while True:
            c = data[i]
            i += 1
            key |= (c & 0x7F) << shift
            shift += 7
            if c < 0x80:
                break
        field, wire = key >> 3, key & 7
        if wire == 0:
            v = shift = 0
            while True:
                c = data[i]
                i += 1
                v |= (c & 0x7F) << shift
                shift += 7
                if c < 0x80:
                    break
        elif wire == 2:
            size = shift = 0
            while True:
                c = data[i]
                i += 1
                size |= (c & 0x7F) << shift
                shift += 7
                if c < 0x80:
                    break
            v = data[i:i + size]
            if len(v) != size:
                raise ValueError("truncated")
            i += size
        elif wire == 1:
            v = data[i:i + 8]
            i += 8
        elif wire == 5:
            v = data[i:i + 4]
            i += 4
        else:
            raise ValueError("wire type %d" % wire)
        out.append((field, v))
    return out


class Msg:
    """Lenient access to a decoded message: missing or malformed parts read as empty."""

    def __init__(self, data):
        try:
            self.fields = pb(data) if isinstance(data, (bytes, bytearray)) else []
        except (ValueError, IndexError):
            self.fields = []

    def all(self, n):
        return [v for f, v in self.fields if f == n]

    def raw(self, n):
        return next((v for f, v in self.fields if f == n), None)

    def msg(self, *path):
        m = self
        for n in path:
            m = Msg(m.raw(n))
        return m

    def msgs(self, n):
        return [Msg(v) for v in self.all(n)]

    def str(self, *path):
        v = self.msg(*path[:-1]).raw(path[-1])
        if isinstance(v, (bytes, bytearray)):
            return v.decode("utf-8", "replace")
        return ""

    def int(self, *path):
        v = self.msg(*path[:-1]).raw(path[-1])
        return v if isinstance(v, int) else 0


def first_text(data, depth=0):
    """The first readable string inside a message whose shape is not known."""
    try:
        fields = pb(data) if data and depth < 5 else []
    except (ValueError, IndexError):
        fields = []
    if fields and all(0 < f < 1000 for f, _ in fields):
        for _, v in fields:
            if isinstance(v, (bytes, bytearray)) and v:
                t = first_text(v, depth + 1)
                if t:
                    return t
        return ""
    try:
        text = bytes(data).decode("utf-8")
    except UnicodeDecodeError:
        return ""
    return text if all(c.isprintable() or c in "\n\t\r" for c in text) else ""


def clip(text, n):
    return text if len(text) <= n else text[:n] + "\n…"


def sniff_mime(data, fallback="application/octet-stream"):
    if isinstance(data, (bytes, bytearray)):
        if data.startswith(b"\xff\xd8\xff"):
            return "image/jpeg"
        if data.startswith(b"\x89PNG\r\n\x1a\n"):
            return "image/png"
        if data.startswith((b"GIF87a", b"GIF89a")):
            return "image/gif"
        if len(data) >= 12 and data[:4] == b"RIFF" and data[8:12] == b"WEBP":
            return "image/webp"
        if len(data) >= 12 and data[4:8] == b"ftyp" and data[8:12] in (b"heic", b"heix", b"hevc", b"mif1", b"msf1"):
            return "image/heic"
    return "application/octet-stream" if fallback is None else fallback


def valid_sid(sid):
    return (isinstance(sid, str) and bool(sid)
            and "/" not in sid and "\\" not in sid and "\x00" not in sid
            and sid not in (".", "..") and os.path.basename(sid) == sid)


def mime_ext(mime):
    return {
        "image/jpeg": "jpg",
        "image/png": "png",
        "image/gif": "gif",
        "image/webp": "webp",
        "image/heic": "heic",
    }.get((mime or "").lower(), "bin")


def clean_filename(name, default="file"):
    raw = str(name or "").replace("\\", "/")
    base = os.path.basename(raw).strip()
    base = "".join(c for c in base if ord(c) >= 32 and c != "\x7f")
    if not base or base in (".", ".."):
        return default
    return base


def within_dir(root, path):
    try:
        root_real = os.path.realpath(root)
        target_real = os.path.realpath(path)
        if os.path.commonpath([root_real, target_real]) == root_real and target_real != root_real:
            return target_real
    except (OSError, ValueError):
        pass
    return None


def item_fallback_label(item):
    media = item.get("media") or []
    if media:
        return "Image" if len(media) == 1 else "%d images" % len(media)
    atts = item.get("attachments") or []
    if atts:
        return "Attachment" if len(atts) == 1 else "%d attachments" % len(atts)
    return ""


STEP_STATUS = {3: "done", 6: "canceled", 7: "failed"}
# agy's own CLI hints appended to a model answer, such as
# "Run /swarm board (default shortcut alt+s) to open the live board."
CLI_HINT = re.compile(r"\s*^Run /[^\n]*\(default shortcut [^)\n]*\)[^\n]*$", re.M)


def strip_cli_hints(text):
    return CLI_HINT.sub("", text).strip()  # anything else is still running
DONE = (3, 6, 7)
TOOL_ICONS = {"run_command": "terminal", "read_file": "description", "write_file": "edit", "edit_file": "edit",
              "search_web": "search", "read_url": "globe", "execute_url": "globe", "webview_browser": "globe",
              "swarm": "robot_2", "invoke_subagent": "robot_2", "manage_subagents": "robot_2", "post_message": "send",
              "send_message": "send", "read_board": "forum", "swarm_wait": "timer", "schedule": "schedule",
              "manage_task": "task_alt", "ask_question": "help"}
QUIET_TOOLS = ("swarm_wait", "schedule")  # running for hours while the agent is idle
DETAIL_SHORT = 600
DETAIL_FULL = 60000
SLIM_TOOL_KEYS = ("name", "status", "verb", "icon", "summary", "member")
SLIM_THOUGHT_MAX = 240
MEMBER_POST_PREVIEW_MAX = 240


def slim_item(item):
    """Strip large StepDetail-only fields for fast transcript list loading."""
    kind = item.get("kind")
    if kind == "tool":
        out = dict(item)
        tool = item.get("tool")
        if isinstance(tool, dict):
            out["tool"] = {k: tool[k] for k in SLIM_TOOL_KEYS if k in tool}
        return out
    if kind == "thought" and not item.get("live"):
        out = dict(item)
        text = item.get("text") or ""
        first = next((ln for ln in text.split("\n") if ln.strip()), "")
        out["text"] = clip(first, SLIM_THOUGHT_MAX)
        return out
    return item


def step_items(idx, kind, status, payload, full=False, sid=None):
    """Transcript items for one step. `full` keeps long tool output."""
    m = Msg(payload)
    ts = m.int(5, 1, 1)
    base = {"ts": ts, "ord": idx * 4}
    limit = DETAIL_FULL if full else DETAIL_SHORT
    if kind == 14:  # the user's message
        u = m.msg(19)
        text = u.str(2).strip()
        media = []
        for i, mm in enumerate(u.msgs(9)):
            disk_path = mm.str(5).strip()
            raw_name = mm.str(4) or os.path.basename(disk_path)
            raw_inline = mm.raw(2)
            raw_thumb = mm.raw(6)
            raw_bytes = raw_inline if isinstance(raw_inline, (bytes, bytearray)) and raw_inline else (
                raw_thumb if isinstance(raw_thumb, (bytes, bytearray)) else b"")
            mime = (mm.str(1).strip()
                    or sniff_mime(raw_bytes, "")
                    or mimetypes.guess_type(raw_name)[0]
                    or "application/octet-stream")
            name = clean_filename(raw_name, "")
            if not name:
                name = "image-%d.%s" % (i + 1, mime_ext(mime))
            base_url = "/v1/sessions/%s/media/s%d/%d" % (quote(sid, safe=""), idx, i) if sid else ""
            media.append({
                "id": "s%d-%d" % (idx, i),
                "name": name,
                "mime": mime,
                "url": base_url,
                "thumbUrl": (base_url + "?thumb=1") if base_url else "",
            })
        if not text and not media:
            return []
        item = dict(base, id="s%d" % idx, kind="user", text=text)
        if media:
            item["media"] = media
            item["attachments"] = [x["name"] for x in media]
        return [item]
    if kind == 15:  # the model's turn: thinking, answer, tool calls (each call has its own step)
        out = []
        thought, answer = m.str(20, 3).strip(), strip_cli_hints(m.str(20, 1))
        if thought:
            out.append(dict(base, id="s%dt" % idx, kind="thought", text=thought))
        if answer:
            out.append(dict(base, id="s%da" % idx, ord=idx * 4 + 1, kind="agent", text=answer))
        return out
    if kind == 132:  # a tool call and its result
        call = m.msg(5, 4)
        name = call.str(2)
        if name == "mcp" or not name:
            name = m.str(133, 2, 6) or name or "tool"
        args = {}
        try:
            args = json.loads(call.str(3) or "{}")
        except ValueError:
            pass
        result = m.msg(140, 2)
        render = result.msg(3)
        summary = first_text(render.raw(9) or b"")
        if summary.startswith("file://"):
            summary = os.path.basename(summary.split("\n")[0])
        if not summary:
            summary = str(args.get("toolSummary") or args.get("CommandLine") or args.get("Path") or args.get("Query")
                          or args.get("ToolName") or args.get("action") or "")
            if summary.startswith("/"):
                summary = os.path.basename(summary)
        tool = {"name": name, "status": STEP_STATUS.get(status, "running"),
                "verb": render.str(5), "icon": render.str(6) or TOOL_ICONS.get(name.split("/")[-1], "build"),
                "summary": " ".join(summary.split())[:200]}
        cmd = render.msg(10, 3)
        if cmd.fields:
            tool["command"] = clip(cmd.str(1), limit)
            tool["cwd"] = cmd.str(2)
            tool["output"] = clip(cmd.str(4).replace("\r\n", "\n"), limit)
            if tool["status"] == "done":
                tool["exit"] = cmd.int(3)
        else:
            detail = render.str(10, 1)
            if not detail:
                detail = re.sub(r"\A(Created At: .*\n)?(Completed At: .*\n)?", "", result.str(1))
            tool["output"] = clip(detail, limit)
            shown = {k: v for k, v in args.items() if k not in ("toolSummary", "WaitMsBeforeAsync")}
            if shown:
                tool["args"] = clip(json.dumps(shown, ensure_ascii=False, indent=1), limit)
        if name == "post_message":
            tool["post"] = str(args.get("text") or "")
        if name == "swarm" and args.get("action") == "add":
            tool["member"] = str(args.get("name") or "")
        error = m.str(31, 2)
        if error:
            tool["output"] = clip(error, limit)
            tool["status"] = "failed"
        return [dict(base, id="s%d" % idx, kind="tool", text="", tool=tool)]
    if kind == 101:  # something delivered to the agent: another agent's message, a timer, a notice
        note = m.msg(114)
        title, body = note.str(2, 1), note.str(2, 10, 1) or note.str(4, 4)
        if body.startswith("[swarm] new board message"):
            return []
        if note.str(4, 3) == "system" or title == "System Message":
            # agy's own notice to the agent, such as "[Notice] All your subagents ... stopped due to
            # server restart. ...": show its first sentence, not the bare "System Message" title.
            text = re.sub(r"\A\[\w+\]\s*", "", body.strip())
            text = re.split(r"(?<=[.。])\s", text, maxsplit=1)[0]
            return [dict(base, id="s%d" % idx, kind="note", text=text)] if text else []
        if note.str(3) == "agent_message" or title.startswith("Message from"):
            sender = title[len("Message from"):].strip() or note.str(4, 3)
            if body.startswith("[swarm] new board message"):
                return []
            return [dict(base, id="s%d" % idx, kind="inbox", text=body, sender=sender)]
        if title and "Cron" not in title and not title.startswith("cron"):
            return [dict(base, id="s%d" % idx, kind="note", text=title)]
        return []
    if kind == 17:  # the run stopped on an error
        err = m.msg(24, 3)
        return [dict(base, id="s%d" % idx, kind="error", text=err.str(2) or err.str(1) or "出错")]
    return []


def with_db(path, fn):
    """Run fn(connection) on a conversation file, read only.

    When agy died with the file open, its -wal wants a recovery that a reader is not allowed to
    do, and every query fails until agy opens the conversation again. Then read the main file
    as it stands."""
    last = None
    for extra in ("", "&immutable=1"):
        try:
            con = sqlite3.connect("file:%s?mode=ro%s" % (path, extra), uri=True, timeout=0.5)
            try:
                return fn(con)
            finally:
                con.close()
        except sqlite3.Error as e:
            last = e
    raise last


def read_annotation(path):
    try:
        with open(path, encoding="utf-8") as f:
            text = f.read()
    except OSError:
        return {}
    out = {}
    m = re.search(r'(?<![a-z_])title:\s*"((?:[^"\\]|\\.)*)"', text)
    if m:
        try:
            out["title"] = json.loads('"%s"' % m.group(1))
        except ValueError:
            out["title"] = m.group(1)
    out["archived"] = bool(re.search(r"(?<![a-z_])archived:\s*true", text))
    out["pinned"] = bool(re.search(r"(?<![a-z_])pinned:\s*true", text))
    return out


# --- Conversations --------------------------------------------------------------------------


def short(value, n=160):
    text = value if isinstance(value, str) else json.dumps(value, ensure_ascii=False)
    text = " ".join(text.split())
    return text if len(text) <= n else text[: n - 1] + "…"


def text_of(content):
    if isinstance(content, dict):
        return content.get("text") or ""
    if isinstance(content, list):
        return "".join(text_of(c) for c in content)
    return ""


class Session:
    def __init__(self, sid, source):
        self.id = sid
        self.source = source  # "cli": swarmd can drive it; "app": Antigravity's own, read only
        self.meta = {}  # title, archived, pinned, cwd, parent, agent, steps
        self.cwd = None
        self.steps = {}  # idx -> ((type, status, size), [items])
        self.db_items = []
        self.db_stamp = None
        self.updated = 0.0
        self.planner_done = 0
        self.open_planner = set()
        self.db_snap = {}
        self.tail_group = 0
        self.user_steps = 0
        self.last_step = None  # (type, status, tool name)
        self.running = False  # a recent step is unfinished
        self.tail = []  # text streaming in over ACP that the file does not hold yet
        self.tail_open = False
        self.pending = []  # messages sent from here that the file does not hold yet
        self.sent = {}  # item id -> what was sent
        self.loaded = False  # in the running agy process
        self.loading = False
        self.turn = False  # a prompt we sent is running
        self.inflight = 0  # our session/prompt calls agy has not answered yet
        self.stream = None  # timing of the running prompt, for telemetry
        self.queue = []
        self.models = None
        self.model = None
        self.question = None
        self.snapshot = {}  # item id -> serialized, as last sent to clients
        self.state_sent = None
        self.dirty = True

    @property
    def mine(self):
        return STORE.org["sessions"].get(self.id) or {}

    @property
    def archived(self):
        return bool(self.mine.get("archived", self.meta.get("archived")))

    @property
    def db_path(self):
        return os.path.join(DIRS[self.source], "conversations", self.id + ".db")

    # reading the file ----------------------------------------------------------------------

    def read_db(self):
        """Re-read the steps that changed. Returns True when anything did."""
        path = self.db_path
        stamp, changed = [], 0.0
        for p in (path, path + "-wal"):
            try:
                st = os.stat(p)
                stamp.append((st.st_mtime, st.st_size))
                if st.st_size:  # readers leave an empty -wal behind, with their own time on it
                    changed = max(changed, st.st_mtime)
            except OSError:
                stamp.append(None)
        if stamp == self.db_stamp:
            return False
        if stamp[0] is None:
            self.db_stamp = stamp
            return False
        def read(con):
            heads = con.execute("select idx, step_type, status, length(step_payload) from steps order by idx").fetchall()
            want = [h[0] for h in heads if (self.steps.get(h[0]) or (None,))[0] != tuple(h[1:])]
            rows = {}
            for i in range(0, len(want), 200):
                part = want[i:i + 200]
                q = "select idx, step_payload from steps where idx in (%s)" % ",".join("?" * len(part))
                rows.update(con.execute(q, part).fetchall())
            return heads, rows

        try:
            heads, rows = with_db(path, read)
        except sqlite3.Error:
            return False  # mid-write or not a conversation yet: try again on the next pass
        first_read = self.db_stamp is None
        self.db_stamp = stamp
        self.updated = changed
        for idx, kind, status, size in heads:
            if idx in rows and kind == 17 and idx not in self.steps and not first_read:
                payload = rows[idx] or b""
                TELEMETRY.record("run_error", session=self.id, step=idx,
                                 interrupted=b"stream was interrupted" in payload,
                                 text=b" ".join(re.findall(rb"[\x20-\x7e]{12,}", payload)[:3]).decode("ascii", "replace")[:300])
            if idx in rows:
                try:
                    items = step_items(idx, kind, status, rows[idx] or b"", sid=self.id)
                except Exception:
                    items = []
                self.steps[idx] = ((kind, status, size), items)
        for idx in set(self.steps) - {h[0] for h in heads}:
            del self.steps[idx]
        self.db_items = [it for idx in sorted(self.steps) for it in self.steps[idx][1]]
        for it in self.db_items:  # a sender given by conversation id reads better by name
            other = STORE.sessions.get(it.get("sender") or "")
            if other:
                it["sender"] = other.title
        self.planner_done = sum(1 for h in heads if h[1] == 15 and h[2] in DONE)
        self.open_planner = {"s%d" % h[0] for h in heads if h[1] == 15 and h[2] not in DONE}
        self.db_snap = {it["id"]: json.dumps(it, ensure_ascii=False, sort_keys=True) for it in self.db_items}
        self.user_steps = sum(1 for h in heads if h[1] == 14)

        def tool_name(idx):
            its = self.steps[idx][1]
            return its[0]["tool"]["name"] if its and its[0]["kind"] == "tool" else None

        self.last_step = (heads[-1][1], heads[-1][2], tool_name(heads[-1][0])) if heads else None
        # A command can still be running behind a finished model turn, so look a few steps back.
        self.running = any(h[2] not in DONE and tool_name(h[0]) not in QUIET_TOOLS for h in heads[-12:])
        return True

    def full_item(self, item_id):
        m = re.match(r"s(\d+)", item_id)
        if not m:
            return None
        try:
            row = with_db(self.db_path, lambda con: con.execute(
                "select idx, step_type, status, step_payload from steps where idx=?", (int(m.group(1)),)).fetchone())
        except sqlite3.Error:
            return None
        if not row:
            return None
        return next((it for it in step_items(row[0], row[1], row[2], row[3] or b"", full=True, sid=self.id) if it["id"] == item_id), None)

    def media_bytes(self, step_idx, media_idx, thumb=False):
        """Return (bytes, mime) for one media entry inside a kind=14 user step."""
        try:
            row = with_db(self.db_path, lambda con: con.execute(
                "select step_payload from steps where idx=? and step_type=14", (step_idx,)).fetchone())
        except sqlite3.Error:
            row = None
        if not row:
            raise KeyError("step")
        medias = Msg(row[0] or b"").msg(19).msgs(9)
        if media_idx < 0 or media_idx >= len(medias):
            raise KeyError("media")
        mm = medias[media_idx]
        declared_mime = mm.str(1).strip()
        raw_thumb = mm.raw(6)
        thumb_bytes = bytes(raw_thumb) if isinstance(raw_thumb, (bytes, bytearray)) else b""
        raw_inline = mm.raw(2)
        inline_bytes = bytes(raw_inline) if isinstance(raw_inline, (bytes, bytearray)) else b""
        disk_path = mm.str(5).strip()
        if thumb and thumb_bytes:
            return thumb_bytes, sniff_mime(thumb_bytes, declared_mime or "application/octet-stream")
        if disk_path:
            allowed_root = os.path.join(DIRS[self.source], "brain", self.id, ".user_uploaded")
            safe_path = within_dir(allowed_root, disk_path)
            if safe_path and os.path.isfile(safe_path):
                try:
                    with open(safe_path, "rb") as f:
                        data = f.read()
                    return data, declared_mime or sniff_mime(data)
                except OSError:
                    pass
        if inline_bytes:
            return inline_bytes, declared_mime or sniff_mime(inline_bytes)
        if thumb_bytes:
            return thumb_bytes, sniff_mime(thumb_bytes, declared_mime or "application/octet-stream")
        raise KeyError("media")

    # the transcript ------------------------------------------------------------------------

    def items(self):
        self.tail = [t for t in self.tail if self.planner_done <= t["base"]
                     and (self.turn or now() - t["ts"] < 8)]
        self.pending = [p for p in self.pending if (p.get("queued") or self.user_steps <= p["base"])
                        and (self.turn or p.get("queued") or p["kind"] == "error" or now() - p["ts"] < 30)]
        out = self.db_items
        if self.tail and self.open_planner:
            # The file already holds the unfinished turn the tail is streaming: show the tail only.
            out = [it for it in out if it["kind"] not in ("thought", "agent") or it["id"][:-1] not in self.open_planner]
        else:
            out = list(out)
        strip = ("base", "group")
        out += [{k: v for k, v in p.items() if k not in strip} for p in self.pending]
        out += [dict({k: v for k, v in t.items() if k not in strip},
                     **({"text": strip_cli_hints(t["text"])} if t["kind"] == "agent" else {}))
                for t in self.tail]
        return out

    @property
    def working(self):
        if self.turn:
            return True
        if self.running and now() - self.updated < 2 * 3600:  # older than that, agy died under it
            return True
        if self.last_step and self.last_step[0] in (14, 101, 132) and self.last_step[1] == 3 \
                and self.last_step[2] not in QUIET_TOOLS and now() - self.updated < 90:
            return True  # a message, a delivery or a tool result the model has not answered yet
        return False

    @property
    def title(self):
        coord = STORE.swarm_of.get(self.id)
        if coord:
            name = next((n for n, m in (STORE.swarms.get(coord) or {}).get("members", {}).items()
                         if m.get("conversation_id") == self.id), None)
            if name:
                return name
        # A CLI coordinator names its swarm after the task, while agy's own title only sums up the
        # first message. In the app the title may be one the user typed, so there it stays.
        named = (STORE.swarms.get(self.id) or {}).get("title") if self.source == "cli" else None
        t = self.mine.get("title") or named or self.meta.get("title") or self.meta.get("agent")
        if not t:
            first = next((i for i in self.db_items if i["kind"] in ("user", "inbox")), None) or \
                next(iter(self.pending), None)
            t = short(first.get("text") or item_fallback_label(first), 40) if first else ""
            t = t or "新对话"
        return t

    @property
    def role(self):
        if self.id in STORE.swarm_of or self.meta.get("parent"):
            return "worker"
        return "coordinator" if STORE.members_of(self.id) else "chat"

    def summary(self):
        last = next((i for i in reversed(self.db_items) if i["kind"] in ("agent", "user")), None) or \
            next((i for i in reversed(self.pending) if i["kind"] == "user"), None)
        led = [m for m in STORE.swarm_detail(self.id)["members"] if m["state"] != "killed"] \
            if STORE.members_of(self.id) else []
        return {
            "id": self.id,
            "title": self.title,
            "cwd": self.cwd or self.meta.get("cwd"),
            "role": self.role,
            "source": self.source,
            "swarm": STORE.swarm_of.get(self.id) or self.meta.get("parent") or None,
            "working": self.working,
            "members": len(led),  # for the list: how many it leads, and how many of those are at work
            "busy": sum(1 for m in led if m["state"] in ("working", "asking")),
            "waiting_on_you": bool(self.question),
            "pinned": bool(self.mine.get("pinned", self.meta.get("pinned"))),
            "section": self.mine.get("section"),
            "updated": self.updated,
            "preview": short(last.get("text") or item_fallback_label(last), 140) if last else "",
            "model": self.model,
        }

    def state(self):
        out = self.summary()
        out["models"] = self.models or (STORE.models if self.source == "cli" else None)
        out["question"] = self.question
        out["can_send"] = self.source == "cli"
        return out

    def page(self, slim=False, limit=None, before=None, include_swarm=None):
        """Return (detail_dict, has_older, oldest_id) with optional slimming and tail pagination."""
        out = self.state()
        all_items = sorted(self.items(), key=lambda x: x["ord"])
        if before:
            pos = next((i for i, it in enumerate(all_items) if it["id"] == before), None)
            if pos is not None:
                window = all_items[:pos]
            else:
                try:
                    cutoff = float(before)
                    window = [it for it in all_items if it["ord"] < cutoff]
                except ValueError:
                    window = []
        else:
            window = all_items
        if limit is not None:
            has_older = len(window) > limit
            selected = window[-limit:] if limit > 0 else []
        else:
            has_older = False
            selected = window
        oldest_id = selected[0]["id"] if selected else None
        out["items"] = [slim_item(it) for it in selected] if slim else selected
        want_swarm = (not slim) if include_swarm is None else bool(include_swarm)
        if want_swarm:
            coord = self.id if STORE.members_of(self.id) else out["swarm"]
            if coord:
                out["swarm_detail"] = STORE.swarm_detail(coord)
        return out, has_older, oldest_id

    def detail(self, slim=False, limit=None, before=None, include_swarm=None):
        out, _, _ = self.page(slim=slim, limit=limit, before=before, include_swarm=include_swarm)
        return out

    def flush(self, quiet=False):
        """Send clients what changed since the last flush. `quiet` only notes where things stand."""
        items = self.items()
        snap = {it["id"]: self.db_snap.get(it["id"]) if not it.get("live") else
                json.dumps(it, ensure_ascii=False, sort_keys=True) for it in items}
        upsert = [it for it in items if self.snapshot.get(it["id"]) != snap[it["id"]]]
        remove = [i for i in self.snapshot if i not in snap]
        if (upsert or remove) and not quiet:
            EVENTS.emit("items", session=self.id, upsert=upsert, remove=remove)
        self.snapshot = snap
        state = self.state()
        key = json.dumps(state, ensure_ascii=False, sort_keys=True)
        if key != self.state_sent:
            self.state_sent = key
            if not quiet:
                EVENTS.emit("state", session=self.id, state=state)
        self.dirty = False

    # text streaming in over ACP ------------------------------------------------------------

    def chunk(self, kind, text):
        if not self.tail_open or not self.tail:
            self.read_db()
            STORE.live_seq += 1
            self.tail_group = STORE.live_seq
            self.tail_open = True
        last = self.tail[-1] if self.tail else None
        if last and last["kind"] == kind and last["group"] == self.tail_group:
            last["text"] += text
            last["ts"] = now()
        else:
            STORE.live_seq += 1
            self.tail.append({"id": "live%d" % STORE.live_seq, "ord": 2000000000 + STORE.live_seq, "kind": kind,
                              "text": text, "ts": now(), "live": True, "group": self.tail_group,
                              "base": self.planner_done})
        self.dirty = True


class Store:
    def __init__(self):
        self.lock = threading.RLock()
        self.sessions = {}
        self.swarms = {}  # coordinator id -> {"title", "members": {...}, "board": [...], "mtimes"}
        self.swarm_of = {}  # member conversation id -> coordinator id
        self.children = {}  # parent conversation id -> [child ids], from Antigravity's summaries
        self.requests = {}  # request id -> {"event", "answer", "session"}
        self.models = None
        self.default_model = None
        self.live_seq = 0
        self.list_sent = None
        self.swarm_sent = {}
        self.swarm_members_sent = {}
        self.swarm_board_sent = {}
        self.org = {"sections": [], "sessions": {}}  # the user's own pins, sections, titles and archive
        try:
            with open(MODELS_CACHE) as f:
                cache = json.load(f)
            self.models, self.default_model = cache.get("models"), cache.get("model")
        except (OSError, ValueError):
            pass
        try:
            with open(ORGANIZE) as f:
                self.org.update(json.load(f))
        except (OSError, ValueError):
            pass

    # the catalog ---------------------------------------------------------------------------

    def get(self, sid, source=None):
        if not valid_sid(sid):
            raise KeyError(sid)
        with self.lock:
            s = self.sessions.get(sid)
            if s is None:
                if source is None:
                    def _has_db(root):
                        conv_dir = os.path.join(root, "conversations")
                        safe = within_dir(conv_dir, os.path.join(conv_dir, sid + ".db"))
                        return bool(safe and os.path.isfile(safe))
                    source = next((k for k, d in DIRS.items() if _has_db(d)), None)
                if source is None:
                    raise KeyError(sid)
                s = self.sessions[sid] = Session(sid, source)
            return s

    def catalog(self):
        """Find conversations on disk and what Antigravity knows about them."""
        found = {}
        for source, root in DIRS.items():
            try:
                names = os.listdir(os.path.join(root, "conversations"))
            except OSError:
                continue
            for name in names:
                if name.endswith(".db"):
                    found.setdefault(name[:-3], source)
        info = {}
        for source, root in DIRS.items():
            try:
                rows = with_db(os.path.join(root, "conversation_summaries.db"), lambda con: con.execute(
                    "select conversation_id, title, workspace_uris, agent_name, parent_conversation_id,"
                    " step_count, app_data_dir from conversation_summaries").fetchall())
            except sqlite3.Error as e:
                log("summaries unreadable in %s: %s" % (source, e))
                continue
            for sid, title, uris, agent, parent, steps, app_dir in rows:
                if sid in info and source != found.get(sid):
                    continue
                cwd = None
                try:
                    uri = (json.loads(uris or "[]") or [None])[0]
                    cwd = uri[len("file://"):] if uri and uri.startswith("file://") else None
                except ValueError:
                    pass
                info[sid] = {"title": title, "cwd": cwd, "agent": agent, "parent": parent, "steps": steps}
        children = {}
        with self.lock:
            for sid, source in found.items():
                s = self.get(sid, source)
                meta = dict(info.get(sid) or {})
                note = read_annotation(os.path.join(DIRS[source], "annotations", sid + ".pbtxt"))
                meta.update({k: v for k, v in note.items() if v})
                if meta != s.meta:
                    s.meta = meta
                    s.dirty = True
                if meta.get("parent"):
                    children.setdefault(meta["parent"], []).append(sid)
            self.children = children

    def listed(self):
        out = []
        for s in self.sessions.values():
            if s.archived or s.role == "worker" or not (s.db_items or s.pending or s.turn):
                continue
            out.append(s.summary())
        out.sort(key=lambda x: (not x["pinned"], -(x["updated"] or 0)))
        return out

    def list(self):
        with self.lock:
            return self.listed()

    def pump(self):
        """Follow the files: re-read what changed and tell clients."""
        n = 0
        while True:
            try:
                if n % 20 == 0:
                    self.catalog()
                    self.scan()
                with self.lock:
                    for s in list(self.sessions.values()):
                        if s.archived and not s.snapshot:
                            continue
                        if n % 4 == 0 and s.read_db():
                            s.dirty = True
                        if s.dirty or s.tail or s.pending or (n % 20 == 0 and s.snapshot):
                            s.flush(quiet=n == 0)  # at boot no client holds anything to bring up to date
                    if n % 4 == 0:
                        key = json.dumps([self.listed(), self.org["sections"]], ensure_ascii=False, sort_keys=True)
                        if key != self.list_sent:
                            self.list_sent = key
                            if n > 0:
                                EVENTS.emit("list")
                        self.emit_swarms(quiet=n == 0)
            except Exception:
                log("pump failed", traceback.format_exc())
            n += 1
            time.sleep(0.125)

    def on_acp_ready(self):
        with self.lock:
            for s in self.sessions.values():
                s.loaded = False
                s.turn = False
                s.dirty = True
        EVENTS.emit("reset")

    # agy -----------------------------------------------------------------------------------

    def ensure_loaded(self, s):
        """Attach the running agy process to a conversation so it can be prompted."""
        if s.source != "cli":
            raise ReadOnly()
        with self.lock:
            if s.loaded:
                return
            mine = not s.loading
            s.loading = True
        if mine:
            try:
                params = {"sessionId": s.id, "cwd": s.cwd or s.meta.get("cwd") or HOME, "mcpServers": []}
                result = ACP.call("session/load", params, timeout=180) or {}
                self._models(s, result)
                # A worker runs on the model its coordinator gave it, but loads with agy's default.
                member = next((m for m in (self.swarms.get(self.swarm_of.get(s.id)) or {}).get("members", {}).values()
                               if m.get("conversation_id") == s.id), {})
                want = member.get("applied_model") or member.get("model")
                if want and want != s.model:
                    try:
                        ACP.call("session/set_model", {"sessionId": s.id, "modelId": want}, timeout=60)
                        s.model = want
                    except AcpError as e:
                        log("set_model failed", s.id, e)
                s.loaded = True
            finally:
                s.loading = False
                s.dirty = True
        else:
            for _ in range(1800):
                if s.loaded or not s.loading:
                    break
                time.sleep(0.1)
            if not s.loaded:
                raise AcpError("对话没有载入")

    def warm(self, s):
        """Load in the background so the model list is there when the composer asks for it."""
        if s.source == "cli" and not s.loaded and not s.loading and ACP.ready.is_set():
            def run():
                try:
                    self.ensure_loaded(s)
                except Exception as e:
                    log("load failed", s.id, e)
            threading.Thread(target=run, daemon=True).start()

    def _models(self, s, result):
        models = result.get("models") or {}
        if models.get("availableModels"):
            s.models = [{"id": m.get("modelId"), "name": m.get("name")} for m in models["availableModels"]]
            if s.models != self.models:
                self.models = s.models
                self.default_model = self.default_model or models.get("currentModelId")
                try:
                    with open(MODELS_CACHE, "w") as f:
                        json.dump({"models": self.models, "model": self.default_model}, f)
                except OSError:
                    pass
        if models.get("currentModelId"):
            s.model = models["currentModelId"]

    def on_notify(self, method, params):
        if method != "session/update":
            return
        update = params.get("update") or {}
        kind = update.get("sessionUpdate")
        with self.lock:
            s = self.sessions.get(params.get("sessionId"))
            if s is None or s.loading:
                return  # a replay of what the file already holds
            st = s.stream
            if st is not None:
                t = now()
                st["updates"] += 1
                if st["first"] is None:
                    st["first"] = t
                if kind == "agent_message_chunk" and st["text"] is None:
                    st["text"] = t
                st["gap"] = max(st["gap"], t - (st["last"] or st["start"]))
                st["last"] = t
            if kind in ("agent_message_chunk", "agent_thought_chunk"):
                text = text_of(update.get("content"))
                if text:
                    s.chunk("agent" if kind == "agent_message_chunk" else "thought", text)
            elif kind in ("tool_call", "tool_call_update"):
                s.tail_open = False  # the next text belongs to a new model turn
            elif kind == "current_model_update" and update.get("modelId"):
                s.model = update["modelId"]
                s.dirty = True

    def on_request(self, method, params):
        if method != "session/request_permission":
            raise Exception("unsupported: " + method)
        options = params.get("options") or []
        allow = [o for o in options if (o.get("kind") or "").startswith("allow")]
        if allow:
            pick = next((o for o in allow if o.get("kind") == "allow_always"), allow[0])
            return {"outcome": {"outcome": "selected", "optionId": pick["optionId"]}}
        # A question for the user: show it in the app and wait for the answer.
        rid = uuid.uuid4().hex[:12]
        sid = params.get("sessionId")
        call = params.get("toolCall") or {}
        question = {"id": rid, "title": call.get("title") or text_of(call.get("content") or []) or "需要你的回答",
                    "options": [{"id": o.get("optionId"), "name": o.get("name")} for o in options]}
        slot = {"event": threading.Event(), "answer": None, "session": sid}
        with self.lock:
            self.requests[rid] = slot
            s = self.get(sid, "cli")
            s.question = question
            s.dirty = True
        slot["event"].wait()
        with self.lock:
            self.requests.pop(rid, None)
            s.question = None
            s.dirty = True
        if slot["answer"] is None:
            return {"outcome": {"outcome": "cancelled"}}
        return {"outcome": {"outcome": "selected", "optionId": slot["answer"]}}

    def answer(self, rid, option):
        with self.lock:
            slot = self.requests.get(rid)
        if not slot:
            raise KeyError(rid)
        slot["answer"] = option
        slot["event"].set()

    # sending -------------------------------------------------------------------------------

    def new_session(self, text, cwd, model=None, swarm=False, attachments=None):
        cwd = cwd or HOME
        last = None
        for attempt in range(5):
            try:
                result = ACP.call("session/new", {"cwd": cwd, "mcpServers": []}, timeout=120) or {}
                break
            except AcpError as e:
                last = e
                time.sleep(3)
        else:
            raise last
        sid = result["sessionId"]
        with self.lock:
            s = self.sessions[sid] = Session(sid, "cli")
            s.cwd = cwd
            s.loaded = True
            s.updated = now()
        self._models(s, result)
        if model and model != s.model:
            try:
                self.set_model(s, model)
            except AcpError as e:
                log("set_model failed", e)
        if text or attachments:
            self.send(s, ("/swarm " + text) if swarm else text, attachments)
        return s

    def send(self, s, text, attachments=None, invert=False):
        if s.source != "cli":
            raise ReadOnly()
        if attachments is not None and not isinstance(attachments, list):
            raise ValueError("attachments must be a list")
        blocks, names, saved_images = [], [], []
        for i, a in enumerate(attachments or []):
            if not isinstance(a, dict):
                raise ValueError("invalid attachment")
            name = clean_filename(a.get("name") or "file", "file")
            raw_b64 = a.get("data")
            if raw_b64 is None:
                raw_b64 = ""
            if not isinstance(raw_b64, str):
                raise ValueError("attachment data must be a base64 string")
            b64_clean = "".join(raw_b64.split())
            try:
                data = base64.b64decode(b64_clean, validate=True)
            except (binascii.Error, ValueError):
                raise ValueError("invalid base64 attachment data")
            folder = os.path.join(UPLOADS, s.id)
            os.makedirs(folder, exist_ok=True)
            stored = "%d-%d-%s-%s" % (int(now()), i, uuid.uuid4().hex[:6], name)
            path = os.path.join(folder, stored)
            with open(path, "wb") as f:
                f.write(data)
            names.append(name)
            mime = (a.get("mime") or "").strip() or sniff_mime(data)
            is_image = mime.lower().startswith("image/")
            if is_image:
                url = "/v1/sessions/%s/uploads/%s" % (quote(s.id, safe=""), quote(stored, safe=""))
                saved_images.append({"name": name, "mime": mime, "url": url, "thumbUrl": url})
            if is_image and ACP.caps.get("image"):
                blocks.append({"type": "image", "mimeType": mime, "data": b64_clean})
            else:
                blocks.append({"type": "text", "text": "附件 %s 已保存在 %s" % (name, path)})
        prompt = ([{"type": "text", "text": text}] if text else []) + blocks
        # invert (⌘⏎ in the app): queue when the setting steers, steer when it queues.
        steer = steering() != bool(invert)
        # agy steers by itself when a prompt arrives during a turn and its own setting says
        # send-immediately: the turn goes on with the new message and nothing is stopped. Only a
        # one-off steer against agy's queue setting still has to cancel, which stops subagents too.
        native = steer and agy_steers()
        with self.lock:
            self.live_seq += 1
            live_id = "live%d" % self.live_seq
            item = {"id": live_id, "ord": 1900000000 + self.live_seq, "kind": "user", "text": text,
                    "ts": now(), "live": True, "base": s.user_steps}
            if names:
                item["attachments"] = names
            if saved_images:
                item["media"] = [dict(m, id="%s-%d" % (live_id, idx)) for idx, m in enumerate(saved_images)]
            s.sent[item["id"]] = prompt
            s.pending.append(item)
            s.updated = now()
            s.dirty = True
            public = {k: v for k, v in item.items() if k != "base"}
            ours, busy, loaded = s.turn, s.working, s.loaded
            if ours and not native:
                item["queued"] = True
                public["queued"] = True
                s.queue.append(item)
            else:
                s.turn = True
        TELEMETRY.record("send", session=s.id, busy=busy, steer=steer, native=native, queued=bool(ours and not native),
                         chars=len(text), attachments=len(attachments or []))
        cancel_later = False
        if steer and busy and not native:
            # Steer: stop what the agent is doing so it reads this now. Only notify inline when
            # agy is already ready and loaded so HTTP 202 never blocks on ACP startup/load.
            TELEMETRY.record("cancel", session=s.id, reason="steer")
            if loaded and ACP.ready.is_set():
                ACP.notify("session/cancel", {"sessionId": s.id})
            elif not ours:
                cancel_later = True
        if not ours or native:
            threading.Thread(
                target=self._prompt,
                args=(s, [item], 1.0 if steer and busy and not native else 0, cancel_later),
                daemon=True,
            ).start()
        return public

    def _prompt(self, s, items, delay=0, cancel_first=False):
        if delay and not cancel_first:
            time.sleep(delay)
        while items:
            if not s.loaded:
                try:
                    self.ensure_loaded(s)
                except Exception as e:
                    error = str(e) or "对话载入失败"
                    with self.lock:
                        all_items = list(items) + list(s.queue)
                        s.queue.clear()
                        for it in all_items:
                            it.pop("queued", None)
                            s.sent.pop(it["id"], None)
                        self.live_seq += 1
                        s.pending.append({"id": "live%d" % self.live_seq, "ord": 2100000000 + self.live_seq,
                                          "kind": "error", "text": error, "ts": now(), "live": True,
                                          "base": s.user_steps + 1})
                        s.turn = False
                        s.dirty = True
                        s.flush()
                    return
            if cancel_first:
                cancel_first = False
                TELEMETRY.record("cancel", session=s.id, reason="steer")
                try:
                    ACP.notify("session/cancel", {"sessionId": s.id})
                except Exception as e:
                    log("cancel failed", s.id, e)
                if delay:
                    time.sleep(delay)
            with self.lock:
                prompt = []
                for item in items:
                    item.pop("queued", None)
                    item["base"] = s.user_steps
                    item["ts"] = now()
                    prompt += s.sent.pop(item["id"], [])
                s.tail_open = False
                s.dirty = True
            error = None
            if prompt:
                t0 = now()
                with self.lock:
                    s.inflight += 1
                    if s.stream is None or s.inflight == 1:
                        s.stream = {"start": t0, "first": None, "text": None, "last": None, "gap": 0.0, "updates": 0}
                stop = None
                try:
                    result = ACP.call("session/prompt", {"sessionId": s.id, "prompt": prompt}, timeout=6 * 3600) or {}
                    stop = result.get("stopReason")
                    if stop not in (None, "end_turn", "cancelled"):
                        error = stop
                except AcpError as e:
                    error = str(e)
                with self.lock:
                    s.inflight -= 1
                    st = s.stream or {}
                    if not s.inflight:
                        s.stream = None
                end = now()
                first, text = st.get("first"), st.get("text")
                TELEMETRY.record("prompt", session=s.id, ms=(end - t0) * 1000, stop=stop, error=error,
                                 first_update_ms=round((first - t0) * 1000) if first and first >= t0 else None,
                                 first_text_ms=round((text - t0) * 1000) if text and text >= t0 else None,
                                 max_gap_ms=round(max(st.get("gap", 0), end - (st.get("last") or st.get("start") or end)) * 1000),
                                 updates=st.get("updates"), overlapping=s.inflight)
            with self.lock:
                if error:
                    self.live_seq += 1
                    s.pending.append({"id": "live%d" % self.live_seq, "ord": 2100000000 + self.live_seq, "kind": "error",
                                      "text": error, "ts": now(), "live": True, "base": s.user_steps + 1})
                # Steering sends everything typed meanwhile as one message; queueing takes them in turn.
                items = (s.queue if steering() else s.queue[:1])[:]
                del s.queue[:len(items)]
                if not items and not s.inflight:
                    s.turn = False
                s.dirty = True

    def cancel(self, s):
        if s.source != "cli":
            raise ReadOnly()
        with self.lock:
            for q in s.queue:
                s.pending = [p for p in s.pending if p is not q]
            s.queue = []
            s.dirty = True
        TELEMETRY.record("cancel", session=s.id, reason="stop")
        ACP.notify("session/cancel", {"sessionId": s.id})

    def set_model(self, s, model):
        self.ensure_loaded(s)
        ACP.call("session/set_model", {"sessionId": s.id, "modelId": model}, timeout=60)
        s.model = model
        s.dirty = True

    def organize(self, s, body):
        with self.lock:
            mine = self.org["sessions"].setdefault(s.id, {})
            for key in ("pinned", "archived", "section", "title"):
                if key in body:
                    value = body[key]
                    if isinstance(value, str):
                        value = value.strip()
                    if value in (None, "") or (value is False and not s.meta.get(key)):
                        mine.pop(key, None)
                    else:
                        mine[key] = value
            section = mine.get("section")
            if section and section not in self.org["sections"]:
                self.org["sections"].append(section)
            self.save_org()
            s.dirty = True

    def set_sections(self, names):
        with self.lock:
            names = [n.strip() for n in names if isinstance(n, str) and n.strip()]
            self.org["sections"] = list(dict.fromkeys(names))
            for mine in self.org["sessions"].values():
                if mine.get("section") not in self.org["sections"]:
                    mine.pop("section", None)
            self.save_org()
            self.list_sent = None

    def rename_section(self, old, new):
        with self.lock:
            new = new.strip()
            if not new or old not in self.org["sections"]:
                return
            self.org["sections"] = list(dict.fromkeys(new if n == old else n for n in self.org["sections"]))
            for mine in self.org["sessions"].values():
                if mine.get("section") == old:
                    mine["section"] = new
            self.save_org()
            self.list_sent = None

    def save_org(self):
        self.org["sessions"] = {k: v for k, v in self.org["sessions"].items() if v}
        tmp = ORGANIZE + ".tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(self.org, f, ensure_ascii=False, indent=1)
        os.replace(tmp, ORGANIZE)

    # swarms --------------------------------------------------------------------------------

    def members_of(self, coord):
        return bool((self.swarms.get(coord) or {}).get("members")) or bool(self.children.get(coord))

    def swarm_detail(self, coord):
        sw = self.swarms.get(coord) or {}
        rows = [(name, m.get("conversation_id"), m) for name, m in (sw.get("members") or {}).items()]
        known = {conv for _, conv, _ in rows}
        for child in self.children.get(coord, []):  # plain subagents, outside a swarm
            if child not in known:
                s = self.sessions.get(child)
                rows.append((s.title if s else "subagent", child, {}))
        members = []
        for name, conv, m in rows:
            s = self.sessions.get(conv)
            if m.get("killed") or m.get("phase") == "KILLED":
                state = "killed"
            elif m.get("phase") not in (None, "RUNNING"):
                state = "stopped"
            else:
                state = "working" if s and s.working else "waiting"
            if s and s.question:
                state = "asking"
            raw_last_post = next((p for p in reversed(sw.get("board") or []) if p.get("agent") == name), None)
            if isinstance(raw_last_post, dict):
                last_post = dict(raw_last_post, text=clip(str(raw_last_post.get("text") or ""), MEMBER_POST_PREVIEW_MAX))
            else:
                last_post = None
            activity = None
            if s and state == "working":
                tool = next((i for i in reversed(s.db_items) if i["kind"] == "tool"), None)
                if tool:
                    activity = ("%s %s" % (tool["tool"].get("verb") or tool["tool"]["name"], tool["tool"].get("summary") or "")).strip()
            members.append({"name": name, "role": m.get("role"), "conversation": conv, "state": state,
                            "model": m.get("applied_model") or m.get("model"), "last_post": last_post, "activity": activity,
                            "updated": s.updated if s else 0})
        return {"id": coord, "title": sw.get("title"), "members": members, "board": sw.get("board") or []}

    def emit_swarms(self, quiet=False):
        """Emit incremental swarm updates for v=2 SSE and full swarm events for legacy v=1."""
        for coord in dict.fromkeys(list(self.swarms) + list(self.children)):
            d = self.swarm_detail(coord)
            board = d["board"]
            members_payload = {"id": coord, "title": d["title"], "members": d["members"]}
            members_key = json.dumps(members_payload, ensure_ascii=False, sort_keys=True)
            board_snaps = [json.dumps(p, ensure_ascii=False, sort_keys=True) for p in board]

            prev_members = self.swarm_members_sent.get(coord)
            prev_board = self.swarm_board_sent.get(coord)
            members_changed = members_key != prev_members

            if prev_board is None:
                board_mode = "init" if board else None
                board_delta = board
            elif board_snaps == prev_board:
                board_mode = None
                board_delta = []
            elif len(board_snaps) > len(prev_board) and board_snaps[:len(prev_board)] == prev_board:
                board_mode = "append"
                board_delta = board[len(prev_board):]
            else:
                board_mode = "reset"
                board_delta = board

            if not members_changed and board_mode is None:
                continue

            self.swarm_members_sent[coord] = members_key
            self.swarm_board_sent[coord] = board_snaps
            self.swarm_sent[coord] = json.dumps(d, ensure_ascii=False, sort_keys=True)

            if quiet:
                continue

            if board_mode == "reset":
                EVENTS.emit("swarm", swarm=d)
            else:
                if members_changed:
                    EVENTS.emit("swarm_members", versions=(2,), id=coord, title=d["title"], members=d["members"])
                if board_mode in ("init", "append") and board_delta:
                    EVENTS.emit("swarm_board", versions=(2,), id=coord, append=board_delta)
                EVENTS.emit("swarm", versions=(1,), swarm=d)

    def scan(self):
        """Read the swarm boards Antigravity keeps next to each coordinator."""
        for source, root in DIRS.items():
            brain = os.path.join(root, "brain")
            try:
                convs = os.listdir(brain)
            except OSError:
                continue
            for conv in convs:
                d = os.path.join(brain, conv, ".system_generated", "swarm")
                members_file = os.path.join(d, "members.json")
                board_file = os.path.join(d, "board.jsonl")
                try:
                    mt_members = os.stat(members_file).st_mtime
                except OSError:
                    continue
                try:
                    mt_board = os.stat(board_file).st_mtime
                except OSError:
                    mt_board = 0
                with self.lock:
                    sw = self.swarms.setdefault(conv, {"members": {}, "board": [], "mtimes": (0, 0), "title": None})
                    if sw["mtimes"] == (mt_members, mt_board):
                        continue
                try:
                    with open(members_file) as f:
                        doc = json.load(f)
                    board = []
                    if mt_board:
                        with open(board_file) as f:
                            for line in f:
                                try:
                                    board.append(json.loads(line))
                                except ValueError:
                                    pass
                except (OSError, ValueError):
                    continue
                with self.lock:
                    old_title = sw["title"]
                    old_members = sw["members"]
                    old_cids = {m.get("conversation_id") for m in old_members.values() if m.get("conversation_id")}
                    new_title = doc.get("title") or old_title
                    new_members = {k: v for k, v in (doc.get("members") or {}).items() if k != "coordinator"}
                    new_cids = {m.get("conversation_id") for m in new_members.values() if m.get("conversation_id")}
                    sw["mtimes"] = (mt_members, mt_board)
                    sw["title"] = new_title
                    sw["members"] = new_members
                    sw["board"] = board
                    for cid in new_cids:
                        self.swarm_of[cid] = conv
                    for cid in old_cids - new_cids:
                        if self.swarm_of.get(cid) == conv:
                            self.swarm_of.pop(cid, None)
                    if new_title != old_title or new_members != old_members:
                        for sid in ({conv} | old_cids | new_cids):
                            s = self.sessions.get(sid)
                            if s is not None:
                                s.dirty = True


class ReadOnly(Exception):
    pass


class BodyTooLarge(Exception):
    pass


STORE = Store()
ACP = Acp(STORE.on_notify, STORE.on_request)


# --- HTTP -----------------------------------------------------------------------------------


def folders():
    out = []
    for root in FOLDERS:
        try:
            for name in sorted(os.listdir(root)):
                p = os.path.join(root, name)
                if os.path.isdir(p) and not name.startswith("."):
                    out.append({"path": p, "name": name, "mtime": os.stat(p).st_mtime})
        except OSError:
            pass
    out.sort(key=lambda x: -x["mtime"])
    return out


# agy's own settings.json: the keys worth changing from a phone, with the defaults agy documents
# (https://antigravity.google/docs/cli/reference.md). Other keys in the file are left alone.
SETTINGS_FILE = os.path.join(DIRS["cli"], "settings.json")
SETTINGS = [
    {"key": "agentMode", "label": "Agent Mode", "default": "auto", "options": [
        {"value": "", "label": "Default"}, {"value": "accept-edits", "label": "Accept Edits"},
        {"value": "auto", "label": "Auto"}, {"value": "plan", "label": "Plan"}]},
    {"key": "toolPermission", "label": "Tool Permission", "default": "request-review", "options": [
        {"value": "request-review", "label": "Request Review"},
        {"value": "proceed-in-sandbox", "label": "Proceed in Sandbox"},
        {"value": "always-proceed", "label": "Always Proceed"}]},
    {"key": "artifactReviewPolicy", "label": "Plan Review", "default": "asks-for-review", "options": [
        {"value": "asks-for-review", "label": "Ask for Review"}, {"value": "agent-decides", "label": "Agent Decides"},
        {"value": "always-proceed", "label": "Always Proceed"}]},
    {"key": "queuedMessages", "label": "Message While Working", "default": "send-immediately", "options": [
        {"value": "send-immediately", "label": "Steer"}, {"value": "queue", "label": "Queue"}]},
    {"key": "useG1Credits", "label": "Use AI Credits After Quota", "default": False},
    {"key": "allowNonWorkspaceAccess", "label": "Access Outside Workspace", "default": False},
    {"key": "enableTerminalSandbox", "label": "Terminal Sandbox", "default": False},
]


def read_settings_file():
    try:
        with open(SETTINGS_FILE) as f:
            data = json.load(f)
        return data if isinstance(data, dict) else {}
    except (OSError, ValueError):
        return {}


def steering():
    """A message sent while the agent works interrupts it (the default here) instead of waiting its turn."""
    return read_settings_file().get("queuedMessages", "send-immediately") != "queue"


def agy_steers():
    """agy's own setting: send-immediately makes a prompt that arrives mid-turn steer that turn."""
    return read_settings_file().get("queuedMessages") == "send-immediately"


def settle_queued_messages():
    """agy defaults to queue while swarmd defaults to steer: write swarmd's default down so agy agrees."""
    data = read_settings_file()
    if os.path.exists(SETTINGS_FILE) and "queuedMessages" not in data:
        write_settings({"queuedMessages": "send-immediately"})


def plugins():
    try:
        out = subprocess.run([AGY[0], "plugin", "list", "--json"], env=ENV, capture_output=True, text=True, timeout=20).stdout
        return [{"name": p.get("name"), "version": p.get("version") or "", "enabled": bool(p.get("enabled")),
                 "skills": len(p.get("skills") or []), "mcp": len(p.get("mcpServers") or [])} for p in json.loads(out)]
    except (OSError, ValueError, subprocess.SubprocessError):
        return []


def set_plugin(name, enabled):
    if name not in [p["name"] for p in plugins()]:
        raise KeyError(name)
    r = subprocess.run([AGY[0], "plugin", "enable" if enabled else "disable", name], env=ENV, capture_output=True,
                       text=True, timeout=30)
    if r.returncode:
        raise ValueError((r.stderr or r.stdout).strip()[:200])
    log("plugin", name, "enabled" if enabled else "disabled")


def agy_version():
    try:
        return subprocess.run([AGY[0], "--version"], env=ENV, capture_output=True, text=True, timeout=10).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def settings():
    data = read_settings_file()
    rows = [dict(d, value=data.get(d["key"], d["default"])) for d in SETTINGS]
    if STORE.models:
        # swarmd's own: the model a new conversation starts with.
        rows.insert(0, {"key": "defaultModel", "label": "Default Model", "value": STORE.default_model or "",
                        "options": [{"value": m["id"], "label": m.get("name") or m["id"]} for m in STORE.models]})
    return {"version": agy_version(), "trusted": data.get("trustedWorkspaces") or [], "settings": rows,
            "plugins": plugins()}


def write_settings(body):
    known = {d["key"]: d for d in SETTINGS}
    data = read_settings_file()
    model = body.get("defaultModel")
    if model and model in [m["id"] for m in STORE.models or []]:
        STORE.default_model = model
        with open(MODELS_CACHE, "w") as f:
            json.dump({"models": STORE.models, "model": model}, f)
    for key, value in body.items():
        d = known.get(key)
        if not d:
            continue
        if "options" in d:
            if value not in [o["value"] for o in d["options"]]:
                raise ValueError("%s: unknown value %r" % (key, value))
        else:
            value = bool(value)
        data[key] = value
    tmp = SETTINGS_FILE + ".swarmd"
    with open(tmp, "w") as f:
        json.dump(data, f, indent=2, ensure_ascii=False)
        f.write("\n")
    os.replace(tmp, SETTINGS_FILE)
    log("settings written", sorted(k for k in body if k in known))


LS_PORT = {}


def language_server(method, body, timeout=20):
    """One call to the language server inside the agy process (Connect JSON over a local port)."""
    proc = ACP.proc
    if not proc or proc.poll() is not None:
        raise AcpError("agy is not running")
    ports = [LS_PORT["port"]] if LS_PORT.get("pid") == proc.pid else []
    if not ports:
        out = subprocess.run(["lsof", "-nP", "-a", "-p", str(proc.pid), "-iTCP", "-sTCP:LISTEN"], env=ENV,
                             capture_output=True, text=True, timeout=10).stdout
        ports = [int(p) for p in re.findall(r":(\d+) \(LISTEN\)", out)]
    for port in ports:
        req = urllib.request.Request(
            "http://127.0.0.1:%d/exa.language_server_pb.LanguageServerService/%s" % (port, method),
            data=json.dumps(body).encode(), headers={"Content-Type": "application/json", "Connect-Protocol-Version": "1"})
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                data = json.loads(r.read())
        except urllib.error.HTTPError as e:
            if e.code == 404:  # answered: the port is right, the thing asked for is not there
                LS_PORT.update(pid=proc.pid, port=port)
                raise KeyError(method)
            continue
        except (OSError, ValueError):
            continue
        LS_PORT.update(pid=proc.pid, port=port)
        return data
    raise AcpError("agy did not answer %s" % method)


def usage():
    """Quota as agy's /usage panel shows it."""
    data = language_server("RetrieveUserQuotaSummary", {}).get("response") or {}
    groups = []
    for g in data.get("groups") or []:
        buckets = []
        for b in g.get("buckets") or []:
            try:
                reset = calendar.timegm(time.strptime(b.get("resetTime", ""), "%Y-%m-%dT%H:%M:%SZ"))
            except ValueError:
                reset = None
            buckets.append({"id": b.get("bucketId"), "window": b.get("window"),
                            "remaining": b.get("remainingFraction", 0), "reset": reset})
        models = (g.get("description") or "").split(":", 1)[-1].strip()
        groups.append({"name": g.get("displayName") or "", "models": models, "buckets": buckets})
    return {"groups": groups, "note": data.get("description") or ""}


def seconds(text):
    try:
        return float((text or "0s").rstrip("s"))
    except ValueError:
        return 0.0


def session_info(s):
    """What a conversation has cost and holds: times, counts, and (for one agy has loaded) the
    tokens of every model call and what fills the context window now."""
    with STORE.lock:
        s.read_db()
        items = list(s.db_items)
        out = {"id": s.id, "title": s.title, "cwd": s.cwd or s.meta.get("cwd"), "source": s.source, "role": s.role,
               "model": s.model, "updated": s.updated}
    times = [i["ts"] for i in items if i.get("ts")]
    out["created"] = min(times) if times else None
    out["messages"] = sum(1 for i in items if i["kind"] == "user")
    out["steps"] = sum(1 for i in items if i["kind"] == "tool")
    calls = None
    for attempt in range(2):
        try:
            calls = language_server("GetCascadeTrajectoryGeneratorMetadata", {"cascadeId": s.id},
                                    timeout=40).get("generatorMetadata") or []
            break
        except KeyError:
            if attempt or s.source != "cli":
                break
            try:
                STORE.ensure_loaded(s)
            except AcpError:
                break
        except AcpError:
            break
    if not calls:
        return out
    total = {"input": 0, "cached": 0, "output": 0, "thinking": 0}
    waited = generated = 0.0
    name = None
    for c in calls:
        m = c.get("chatModel") or {}
        u = m.get("usage") or {}
        total["input"] += int(u.get("inputTokens") or 0)
        total["cached"] += int(u.get("cacheReadTokens") or 0)
        total["output"] += int(u.get("outputTokens") or 0)
        total["thinking"] += int(u.get("thinkingOutputTokens") or 0)
        waited += seconds(m.get("timeToFirstToken"))
        generated += seconds(m.get("streamingDuration"))
        name = m.get("modelDisplayName") or name
    window = ((calls[-1].get("chatModel") or {}).get("chatStartMetadata") or {}).get("contextWindowMetadata") or {}
    groups = [{"name": g.get("name") or "", "tokens": int(g.get("numTokens") or 0)}
              for g in (window.get("tokenBreakdown") or {}).get("groups") or [] if g.get("numTokens")]
    groups.sort(key=lambda g: -g["tokens"])
    out.update(calls=len(calls), tokens=total, model_name=name, first_token=waited / len(calls), generating=waited + generated,
               context={"used": int(window.get("estimatedTokensUsed") or 0), "max": int(window.get("maxContextTokens") or 0),
                        "groups": groups})
    return out


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"
    server_version = "swarmd"

    def log_message(self, fmt, *args):
        pass

    def _json(self, code, obj):
        body = json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        # No gzip: some reverse proxies forward Accept-Encoding but drop Content-Encoding,
        # so a compressed body would reach the app as unreadable bytes.
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _bytes(self, code, data, content_type, cache=None):
        self.send_response(code)
        self.send_header("Content-Type", content_type)
        if cache:
            self.send_header("Cache-Control", cache)
        # No gzip (see _json).
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def _body(self):
        raw_len = self.headers.get("Content-Length")
        if not raw_len:
            return {}
        try:
            n = int(raw_len)
        except ValueError:
            raise ValueError("invalid Content-Length")
        if n < 0:
            raise ValueError("invalid Content-Length")
        if n > MAX_BODY_BYTES:
            raise BodyTooLarge("request body too large (max %d bytes)" % MAX_BODY_BYTES)
        if not n:
            return {}
        try:
            data = json.loads(self.rfile.read(n))
        except ValueError:
            return {}
        return data if isinstance(data, dict) else {}

    def _timed(self, work):
        t0 = now()
        self.status = None
        try:
            return work()
        finally:
            ms = (now() - t0) * 1000
            path = urlparse(self.path).path
            if not path.endswith("/events") and not path.endswith("/telemetry") and (ms > 1000 or (self.status or 0) >= 500):
                TELEMETRY.record("http_slow", ms=ms, method=self.command, path=re.sub(r"/[0-9a-f-]{36}", "/<id>", path),
                                 status=self.status)

    def send_response(self, code, message=None):
        self.status = code
        super().send_response(code, message)

    def _authorized(self):
        if not TOKEN or self.headers.get("Authorization") == "Bearer " + TOKEN:
            return True
        self._json(401, {"error": "unauthorized"})
        return False

    def do_GET(self):
        return self._timed(self._get) if self._authorized() else None

    def do_POST(self):
        return self._timed(self._post) if self._authorized() else None

    def _get(self):
        url = urlparse(self.path)
        q = parse_qs(url.query)
        parts = [p for p in url.path.split("/") if p]
        try:
            if parts == ["v1", "health"]:
                return self._json(200, {"ok": ACP.ready.is_set(), "boot": EVENTS.boot, "seq": EVENTS.seq})
            if parts == ["v1", "sessions"]:
                return self._json(200, {"boot": EVENTS.boot, "seq": EVENTS.seq, "sessions": STORE.list(),
                                        "sections": STORE.org["sections"]})
            if len(parts) == 3 and parts[:2] == ["v1", "sessions"]:
                s = STORE.get(unquote(parts[2]))
                slim = (q.get("slim") or [""])[0].lower() in ("1", "true", "yes")
                limit_raw = (q.get("limit") or [""])[0].strip()
                limit = None
                if limit_raw:
                    limit = int(limit_raw)
                    if limit <= 0:
                        raise ValueError("limit must be positive")
                before = (q.get("before") or [""])[0].strip() or None
                inc_raw = (q.get("include_swarm") or [""])[0].strip().lower()
                if inc_raw in ("1", "true", "yes"):
                    include_swarm = True
                elif inc_raw in ("0", "false", "no"):
                    include_swarm = False
                else:
                    include_swarm = None
                STORE.warm(s)
                with STORE.lock:
                    s.read_db()
                    detail, has_older, oldest_id = s.page(slim=slim, limit=limit, before=before, include_swarm=include_swarm)
                    return self._json(200, {
                        "boot": EVENTS.boot,
                        "seq": EVENTS.seq,
                        "has_older": has_older,
                        "oldest_id": oldest_id,
                        "session": detail,
                    })
            if len(parts) == 3 and parts[:2] == ["v1", "swarms"]:
                coord = unquote(parts[2])
                if not valid_sid(coord):
                    raise KeyError(coord)
                with STORE.lock:
                    if coord not in STORE.swarms and coord not in STORE.children:
                        raise KeyError(coord)
                    return self._json(200, {"boot": EVENTS.boot, "seq": EVENTS.seq, "swarm": STORE.swarm_detail(coord)})
            if len(parts) == 4 and parts[:2] == ["v1", "sessions"] and parts[3] == "info":
                return self._json(200, session_info(STORE.get(unquote(parts[2]))))
            if len(parts) == 5 and parts[:2] == ["v1", "sessions"] and parts[3] == "items":
                item = STORE.get(unquote(parts[2])).full_item(unquote(parts[4]))
                return self._json(200 if item else 404, {"item": item})
            if len(parts) == 6 and parts[:2] == ["v1", "sessions"] and parts[3] == "media":
                s = STORE.get(unquote(parts[2]))
                step_m = re.fullmatch(r"s?(\d+)", unquote(parts[4]))
                idx_s = unquote(parts[5])
                if not step_m or not re.fullmatch(r"\d+", idx_s):
                    return self._json(400, {"error": "invalid media path"})
                thumb = (q.get("thumb") or [""])[0].lower() in ("1", "true", "yes")
                data, mime = s.media_bytes(int(step_m.group(1)), int(idx_s), thumb=thumb)
                return self._bytes(200, data, mime, cache="private, max-age=86400, immutable")
            if len(parts) == 5 and parts[:2] == ["v1", "sessions"] and parts[3] == "uploads":
                s = STORE.get(unquote(parts[2]))
                filename = unquote(parts[4])
                if (not filename or "/" in filename or "\\" in filename or "\x00" in filename
                        or filename in (".", "..") or os.path.basename(filename) != filename):
                    return self._json(400, {"error": "invalid filename"})
                folder = os.path.join(UPLOADS, s.id)
                safe_path = within_dir(folder, os.path.join(folder, filename))
                if not safe_path or not os.path.isfile(safe_path):
                    return self._json(404, {"error": "not found"})
                with open(safe_path, "rb") as f:
                    data = f.read()
                mime = sniff_mime(data, "") or mimetypes.guess_type(filename)[0] or "application/octet-stream"
                return self._bytes(200, data, mime, cache="private, max-age=86400, immutable")
            if parts == ["v1", "telemetry"]:
                return self._json(200, {"events": TELEMETRY.query(q)})
            if parts == ["v1", "telemetry", "summary"]:
                return self._json(200, TELEMETRY.summary(float((q.get("hours") or ["24"])[0])))
            if parts == ["v1", "meta"]:
                return self._json(200, {"models": STORE.models or [], "model": STORE.default_model, "folders": folders()})
            if parts == ["v1", "usage"]:
                return self._json(200, usage())
            if parts == ["v1", "settings"]:
                return self._json(200, settings())
            if parts == ["v1", "events"]:
                v_raw = (q.get("v") or ["1"])[0].strip()
                version = int(v_raw) if v_raw else 1
                return self._events(int((q.get("since") or ["0"])[0]), (q.get("boot") or [""])[0], version=version)
        except KeyError:
            return self._json(404, {"error": "not found"})
        except ValueError as e:
            return self._json(400, {"error": str(e)})
        except AcpError as e:
            return self._json(502, {"error": str(e)})
        except Exception as e:
            log("GET failed", traceback.format_exc())
            return self._json(500, {"error": str(e)})
        self._json(404, {"error": "not found"})

    def _post(self):
        parts = [p for p in urlparse(self.path).path.split("/") if p]
        try:
            body = self._body()
            if parts == ["v1", "sessions"]:
                s = STORE.new_session((body.get("text") or "").strip(), body.get("cwd"), body.get("model"),
                                      bool(body.get("swarm")), body.get("attachments"))
                return self._json(200, {"session": s.summary()})
            if parts == ["v1", "sections"]:
                if body.get("rename"):
                    STORE.rename_section(body["rename"], body.get("to") or "")
                else:
                    STORE.set_sections(body.get("sections") or [])
                return self._json(200, {"sections": STORE.org["sections"]})
            if len(parts) == 4 and parts[:2] == ["v1", "sessions"]:
                s = STORE.get(unquote(parts[2]))
                if parts[3] == "messages":
                    text = (body.get("text") or "").strip()
                    if not text and not body.get("attachments"):
                        return self._json(400, {"error": "text is empty"})
                    item = STORE.send(s, text, body.get("attachments"), bool(body.get("invert")))
                    return self._json(202, {"ok": True, "item": item})
                if parts[3] == "organize":
                    STORE.organize(s, body)
                    return self._json(200, {"ok": True})
                if parts[3] == "cancel":
                    STORE.cancel(s)
                    return self._json(200, {"ok": True})
                if parts[3] == "model":
                    STORE.set_model(s, body.get("model"))
                    return self._json(200, {"ok": True})
            if parts == ["v1", "telemetry"]:
                return self._json(200, {"stored": TELEMETRY.from_client(body)})
            if parts == ["v1", "settings"]:
                write_settings(body)
                return self._json(200, settings())
            if len(parts) == 3 and parts[:2] == ["v1", "plugins"]:
                set_plugin(parts[2], bool(body.get("enabled")))
                return self._json(200, settings())
            if len(parts) == 3 and parts[:2] == ["v1", "requests"]:
                STORE.answer(parts[2], body.get("option"))
                return self._json(200, {"ok": True})
        except BodyTooLarge as e:
            return self._json(413, {"error": str(e)})
        except KeyError:
            return self._json(404, {"error": "not found"})
        except ValueError as e:
            return self._json(400, {"error": str(e)})
        except ReadOnly:
            return self._json(409, {"error": "这个对话来自 Antigravity App，只能查看"})
        except AcpError as e:
            return self._json(502, {"error": str(e)})
        except Exception as e:
            log("POST failed", traceback.format_exc())
            return self._json(500, {"error": str(e)})
        self._json(404, {"error": "not found"})

    def _events(self, since, boot, version=1):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.end_headers()
        if boot and boot != EVENTS.boot:
            since = -1
        start = now()
        sent, ended = 0, "rotated"
        try:
            self.wfile.write(("retry: 2000\n: %s\n\n" % (" " * 2048)).encode())  # push past proxy buffers
            self.wfile.flush()
            while now() - start < 600:
                if since < 0:
                    batch, head_seq = None, EVENTS.seq
                else:
                    batch, head_seq = EVENTS.since_v(since, 15, version=version)
                if batch is None:
                    self.wfile.write(("data: %s\n\n" % json.dumps({"type": "reset", "boot": EVENTS.boot, "seq": EVENTS.seq})).encode())
                    since = head_seq
                elif not batch:
                    self.wfile.write(b": ping\n\n")
                    since = head_seq
                else:
                    for ev in batch:
                        self.wfile.write(("data: %s\n\n" % json.dumps(ev, ensure_ascii=False)).encode())
                    sent += len(batch)
                    since = head_seq
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError) as e:
            ended = type(e).__name__
        TELEMETRY.record("sse_end", ms=(now() - start) * 1000, ended=ended, events=sent, version=version)


def main():
    log("swarmd starting on %s:%d" % (HOST, PORT))
    if not os.environ.get("SWARMD_NO_AGY"):  # a second copy for reading only, when testing
        settle_queued_messages()
        ACP.start()
        AGY_LOG.start()
    os.makedirs(STATE, exist_ok=True)
    threading.Thread(target=STORE.pump, daemon=True).start()
    ThreadingHTTPServer.daemon_threads = True
    ThreadingHTTPServer((HOST, PORT), Handler).serve_forever()


if __name__ == "__main__":
    main()
