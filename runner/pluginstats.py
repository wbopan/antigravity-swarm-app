"""Plugins page: what each installed agy plugin holds, whether it actually works, and how its tools
are used.

- Inventory: ~/.gemini/config/plugins/<name>/ (plugin.json, mcp_config.json, skills/<skill>/SKILL.md,
  skills/<skill>/scripts/<cli>) plus the plugin's entry in ~/.gemini/config/hooks.json.
- Check: a real call of one side-effect-free tool over MCP (initialize, tools/list, tools/call) whose
  result is inspected, every 30 minutes (paid tools less often). A server that answers but returns an
  error, nothing, or stale data fails the check.
- Calls: every MCP tool call agents made, read from the conversation files (step 132,
  call_mcp_tool), with its latency, outcome, the returned text and an estimate of its tokens.

Everything lives in STATE/plugins.db. Standard library only, Python 3.9.
"""

import datetime
import glob
import json
import os
import re
import sqlite3
import threading
import time
import urllib.error
import urllib.request

HOME = os.path.expanduser("~")
PLUGINS_DIR = os.path.join(HOME, ".gemini", "config", "plugins")
HOOKS_FILE = os.path.join(HOME, ".gemini", "config", "hooks.json")
CHECK_EVERY = 30 * 60
SCAN_EVERY = 60
SCAN_DAYS = 30
KEEP_DAYS = 90
PREVIEW_MAX = 6000
ARGS_MAX = 1500
UA = "agentix-runner/1"


def _newest_date_within(days):
    def check(text):
        dates = re.findall(r"\b(20\d\d-\d\d-\d\d)\b", text)
        if not dates:
            return "no dates in the result"
        newest = max(dates)
        age = (datetime.date.today() - datetime.date.fromisoformat(newest)).days
        return None if age <= days else "newest day is %s" % newest
    return check


def _contains(word):
    return lambda text: None if word.lower() in text.lower() else "result has no %r" % word


def _matches(pattern, problem):
    return lambda text: None if re.search(pattern, text) else problem


# plugin name -> (tool, arguments, extra check or None, seconds between checks): a side-effect-free tool to call
# as a plugin's check, and what its result must show. A plugin without an entry is checked by listing its tools.
CANARIES = {}

ERROR_TEXT = re.compile(r"\A\s*(error|exception|traceback|failed|internal server error)\b", re.I)


def tokens_of(text):
    """Rough token count: a CJK character is about one token, other text about four characters."""
    cjk = len(re.findall(r"[　-鿿가-힯＀-￯]", text))
    return cjk + (len(text) - cjk + 3) // 4


# ---- inventory ---------------------------------------------------------------

def _read_json(path, default=None):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def _skill_description(path):
    try:
        with open(path, encoding="utf-8") as f:
            head = f.read(4000)
    except OSError:
        return ""
    m = re.search(r"^description:\s*(.+)$", head, re.M)
    return m.group(1).strip().strip('"') if m else ""


def mcp_of(name):
    """(server, url) of a plugin's MCP server, or (None, None)."""
    servers = (_read_json(os.path.join(PLUGINS_DIR, name, "mcp_config.json"), {}) or {}).get("mcpServers") or {}
    for server, conf in servers.items():
        if isinstance(conf, dict) and conf.get("url"):
            return server, conf["url"]
    return None, None


def inventory(enabled=None):
    """Every installed plugin: [{name, display, version, description, enabled, server, skills, clis, hooks}]."""
    enabled = enabled or {}
    hooks = _read_json(HOOKS_FILE, {}) or {}
    out = []
    for d in sorted(glob.glob(os.path.join(PLUGINS_DIR, "*", "plugin.json"))):
        root = os.path.dirname(d)
        name = os.path.basename(root)
        meta = _read_json(d, {}) or {}
        skills, clis = [], []
        for sk in sorted(glob.glob(os.path.join(root, "skills", "*", "SKILL.md"))):
            sdir = os.path.dirname(sk)
            skills.append({"name": os.path.basename(sdir), "description": _skill_description(sk)})
            for s in sorted(glob.glob(os.path.join(sdir, "scripts", "*"))):
                base = os.path.basename(s)
                if os.path.isfile(s) and os.access(s, os.X_OK) and "." not in base and base not in clis:
                    clis.append(base)
        server, url = mcp_of(name)
        if not server:  # a local (stdio) server: listed, not checked
            server = next(iter((_read_json(os.path.join(root, "mcp_config.json"), {}) or {}).get("mcpServers") or {}), None)
        out.append({
            "name": name,
            "display": meta.get("displayName") or name,
            "version": meta.get("version") or "",
            "description": meta.get("description") or "",
            "enabled": enabled.get(name, True),
            "server": server,
            "checkable": bool(url),
            "skills": skills,
            "clis": clis,
            "hooks": sorted((hooks.get(name) or {}).keys()),
            "icon": os.path.isfile(os.path.join(root, "icon.png")),
        })
    return out


def icon_path(name):
    p = os.path.join(PLUGINS_DIR, os.path.basename(name), "icon.png")
    return p if os.path.isfile(p) else None


# ---- MCP client --------------------------------------------------------------

class McpError(Exception):
    pass


class Mcp:
    """A minimal streamable-HTTP MCP client: JSON or SSE answers, keeps Mcp-Session-Id."""

    def __init__(self, url, timeout=45):
        self.url, self.timeout, self.session, self.seq = url, timeout, None, 0

    def _post(self, payload):
        headers = {"Content-Type": "application/json", "Accept": "application/json, text/event-stream",
                   "User-Agent": UA, "MCP-Protocol-Version": "2025-06-18"}
        if self.session:
            headers["Mcp-Session-Id"] = self.session
        req = urllib.request.Request(self.url, json.dumps(payload).encode(), headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=self.timeout) as r:
                self.session = r.headers.get("Mcp-Session-Id") or self.session
                body = r.read().decode("utf-8", "replace")
                ctype = r.headers.get("Content-Type") or ""
        except urllib.error.HTTPError as e:
            body = e.read(2000).decode("utf-8", "replace").strip()
            try:
                doc = json.loads(body)
                body = doc.get("title") or (doc.get("error") or {}).get("message") or body
            except (ValueError, AttributeError):
                pass
            raise McpError("HTTP %d %s" % (e.code, str(body)[:200]))
        except (urllib.error.URLError, OSError) as e:
            raise McpError(str(getattr(e, "reason", e)))
        if "id" not in payload:
            return None
        msgs = []
        if "text/event-stream" in ctype:
            for block in body.split("\n\n"):
                data = "\n".join(l[5:].lstrip() for l in block.splitlines() if l.startswith("data:"))
                if data:
                    try:
                        msgs.append(json.loads(data))
                    except ValueError:
                        pass
        elif body.strip():
            try:
                doc = json.loads(body)
            except ValueError:
                raise McpError("unreadable answer: %s" % body[:200])
            msgs = doc if isinstance(doc, list) else [doc]
        for m in msgs:
            if isinstance(m, dict) and m.get("id") == payload["id"]:
                if m.get("error"):
                    raise McpError(str(m["error"].get("message") or m["error"]))
                return m.get("result") or {}
        raise McpError("no answer to %s" % payload.get("method"))

    def call(self, method, params=None):
        self.seq += 1
        return self._post({"jsonrpc": "2.0", "id": self.seq, "method": method, "params": params or {}})

    def notify(self, method):
        self._post({"jsonrpc": "2.0", "method": method})

    def open(self):
        self.call("initialize", {"protocolVersion": "2025-06-18", "capabilities": {},
                                 "clientInfo": {"name": "agentix-runner", "version": "1"}})
        self.notify("notifications/initialized")


def result_text(result):
    return "\n".join(c.get("text") or "" for c in result.get("content") or [] if c.get("type") == "text").strip()


def probe(name):
    """Call the plugin's canary tool and judge the result: {ok, secs, tool, text, error, tools}."""
    canary = CANARIES.get(name)
    server, url = mcp_of(name)
    if not url:
        return None
    t0 = time.time()
    out = {"ts": t0, "tool": canary[0] if canary else "tools/list", "ok": False, "error": "", "text": "", "tools": None}
    try:
        c = Mcp(url)
        c.open()
        listed = c.call("tools/list")
        out["tools"] = [{"name": t.get("name"), "description": (t.get("description") or "").strip()}
                        for t in listed.get("tools") or []]
        if canary:
            tool, args, check, _ = canary
            if tool not in [t["name"] for t in out["tools"]]:
                raise McpError("%s is not offered" % tool)
            res = c.call("tools/call", {"name": tool, "arguments": args})
            text = result_text(res)
            out["text"] = text[:PREVIEW_MAX]
            if res.get("isError"):
                raise McpError(text[:300] or "the tool returned an error")
            if not text:
                raise McpError("empty result")
            if ERROR_TEXT.match(text):
                raise McpError(text[:300])
            problem = check(text) if check else None
            if problem:
                raise McpError(problem)
        elif not out["tools"]:
            raise McpError("no tools")
        out["ok"] = True
    except McpError as e:
        out["error"] = str(e)[:500]
    except Exception as e:  # a broken server must not stop the checker
        out["error"] = "%s: %s" % (type(e).__name__, e)
    out["secs"] = round(time.time() - t0, 2)
    return out


# ---- the store ---------------------------------------------------------------

SCHEMA = """
CREATE TABLE IF NOT EXISTS calls (conv TEXT, idx INTEGER, ts REAL, plugin TEXT, tool TEXT, secs REAL,
  ok INTEGER, tokens INTEGER, args TEXT, preview TEXT, error TEXT, PRIMARY KEY (conv, idx));
CREATE INDEX IF NOT EXISTS calls_plugin ON calls (plugin, ts);
CREATE TABLE IF NOT EXISTS scanned (path TEXT PRIMARY KEY, mtime REAL, next_idx INTEGER);
CREATE TABLE IF NOT EXISTS checks (plugin TEXT, ts REAL, ok INTEGER, secs REAL, tool TEXT, text TEXT, error TEXT);
CREATE INDEX IF NOT EXISTS checks_plugin ON checks (plugin, ts);
CREATE TABLE IF NOT EXISTS toolsets (plugin TEXT PRIMARY KEY, ts REAL, tools TEXT);
"""


def _pct(values, p):
    if not values:
        return None
    s = sorted(values)
    return round(s[min(len(s) - 1, int(round(p * (len(s) - 1))))], 2)


class PluginStats:
    def __init__(self, path, conv_dirs, with_db, msg, enabled=None):
        """conv_dirs: agy data dirs whose conversations/*.db are scanned; with_db/msg: the runner's
        read-only db helper and protobuf reader; enabled: () -> {plugin: bool}."""
        self.path, self.conv_dirs, self.with_db, self.Msg = path, conv_dirs, with_db, msg
        self.enabled = enabled or (lambda: {})
        self.lock = threading.Lock()
        self.checking = set()
        self.ready = False

    def _db(self):
        if not self.ready:
            os.makedirs(os.path.dirname(self.path), exist_ok=True)
            with sqlite3.connect(self.path, timeout=10) as db:
                db.executescript(SCHEMA)
            self.ready = True
        db = sqlite3.connect(self.path, timeout=10)
        db.row_factory = sqlite3.Row
        return db

    # -- the call log --

    def _call_row(self, conv, idx, status, payload):
        m = self.Msg(payload)
        call = m.msg(5, 4)
        if call.str(2) != "call_mcp_tool":
            return None
        try:
            a = json.loads(call.str(3) or "{}")
        except ValueError:
            return None
        server = str(a.get("ServerName") or "")
        plugin = server.split("_")[0] if "_" in server else server
        t0, t1 = m.msg(5, 6), m.msg(5, 8)
        start = t0.int(1) + t0.int(2) / 1e9
        end = t1.int(1) + t1.int(2) / 1e9
        text = re.sub(r"\A(Created At: .*\n)?(Completed At: .*\n)?", "", m.msg(140, 2).str(1))
        error = m.str(31, 2)
        size_text = text
        saved = re.search(r"saved to: file://(\S+)", text)
        if saved:
            try:
                with open(saved.group(1), encoding="utf-8", errors="replace") as f:
                    size_text = f.read(4 * 1024 * 1024)
                text = size_text
            except OSError:
                pass
        ok = status == 3 and not error and not ERROR_TEXT.match(text)
        if not ok and not error:
            error = text[:300] if text else ("canceled" if status == 6 else "failed")
        args = a.get("Arguments")
        if isinstance(args, str):
            try:
                args = json.loads(args)
            except ValueError:
                pass
        return (conv, idx, start or end, plugin, str(a.get("ToolName") or ""),
                round(end - start, 2) if start and end >= start else None, int(ok), tokens_of(size_text),
                json.dumps(args, ensure_ascii=False)[:ARGS_MAX] if args else "", text[:PREVIEW_MAX], error[:500])

    def scan(self):
        """Read new MCP tool calls from conversations changed in the last SCAN_DAYS days."""
        cutoff = time.time() - SCAN_DAYS * 86400
        with self._db() as db:
            seen = {r["path"]: (r["mtime"], r["next_idx"]) for r in db.execute("SELECT * FROM scanned")}
        for d in self.conv_dirs:
            for path in glob.glob(os.path.join(d, "conversations", "*.db")):
                try:
                    mtime = os.path.getmtime(path)
                except OSError:
                    continue
                if mtime < cutoff or seen.get(path, (None,))[0] == mtime:
                    continue
                start = seen.get(path, (0, 0))[1]
                try:
                    rows = self.with_db(path, lambda con: con.execute(
                        "SELECT idx, status, step_payload FROM steps WHERE step_type = 132 AND idx >= ? ORDER BY idx",
                        (start,)).fetchall())
                except sqlite3.Error:
                    continue
                conv = os.path.splitext(os.path.basename(path))[0]
                out, next_idx = [], None
                for idx, status, payload in rows:
                    if status not in (3, 6, 7):
                        next_idx = idx if next_idx is None else next_idx
                        continue
                    r = self._call_row(conv, idx, status, payload)
                    if r:
                        out.append(r)
                if next_idx is None:
                    next_idx = (rows[-1][0] + 1) if rows else start
                with self._db() as db:
                    db.executemany("INSERT OR REPLACE INTO calls VALUES (?,?,?,?,?,?,?,?,?,?,?)", out)
                    db.execute("INSERT OR REPLACE INTO scanned VALUES (?,?,?)", (path, mtime, next_idx))

    # -- checks --

    def check(self, name):
        with self.lock:
            if name in self.checking:
                return None
            self.checking.add(name)
        try:
            r = probe(name)
        finally:
            with self.lock:
                self.checking.discard(name)
        if r is None:
            return None
        with self._db() as db:
            db.execute("INSERT INTO checks VALUES (?,?,?,?,?,?,?)",
                       (name, r["ts"], int(r["ok"]), r["secs"], r["tool"], r["text"], r["error"]))
            if r["tools"]:
                db.execute("INSERT OR REPLACE INTO toolsets VALUES (?,?,?)", (name, r["ts"], json.dumps(r["tools"])))
        return self.last_check(name)

    def due(self):
        now = time.time()
        with self._db() as db:
            last = {r[0]: r[1] for r in db.execute("SELECT plugin, MAX(ts) FROM checks GROUP BY plugin")}
        names = [p["name"] for p in inventory(self.enabled()) if mcp_of(p["name"])[1] and p["enabled"]]
        return [n for n in names if now - last.get(n, 0) >= (CANARIES.get(n) or (0, 0, 0, CHECK_EVERY))[3]]

    def last_check(self, name):
        with self._db() as db:
            r = db.execute("SELECT * FROM checks WHERE plugin = ? ORDER BY ts DESC LIMIT 1", (name,)).fetchone()
        return self._check_json(r) if r else None

    @staticmethod
    def _check_json(r):
        return {"ts": r["ts"], "ok": bool(r["ok"]), "secs": r["secs"], "tool": r["tool"], "text": r["text"],
                "error": r["error"]}

    def run(self):
        """The background loop: scan calls every minute, run due checks, prune old rows daily."""
        time.sleep(20)
        last_prune = 0
        while True:
            try:
                self.scan()
                for name in self.due():
                    self.check(name)
                if time.time() - last_prune > 86400:
                    cut = time.time() - KEEP_DAYS * 86400
                    with self._db() as db:
                        db.execute("DELETE FROM calls WHERE ts < ?", (cut,))
                        db.execute("DELETE FROM checks WHERE ts < ?", (cut,))
                    last_prune = time.time()
            except Exception as e:
                print("pluginstats:", type(e).__name__, e, flush=True)
            time.sleep(SCAN_EVERY)

    def start(self):
        threading.Thread(target=self.run, daemon=True).start()

    # -- what the app reads --

    def overview(self):
        since = time.time() - 7 * 86400
        day = time.time() - 86400
        with self._db() as db:
            usage = {r["plugin"]: r for r in db.execute(
                "SELECT plugin, COUNT(*) n, SUM(1 - ok) fails FROM calls WHERE ts >= ? GROUP BY plugin", (since,))}
            counts = {r["plugin"]: len(json.loads(r["tools"] or "[]")) for r in db.execute("SELECT plugin, tools FROM toolsets")}
            strips = {}
            for r in db.execute("SELECT plugin, ts, ok FROM checks WHERE ts >= ? ORDER BY ts", (day,)):
                strips.setdefault(r["plugin"], []).append(bool(r["ok"]))
        out = []
        for p in inventory(self.enabled()):
            u = usage.get(p["name"])
            p.update(check=self.last_check(p["name"]) if p["server"] else None, recent=strips.get(p["name"], []),
                     calls=u["n"] if u else 0, fails=u["fails"] if u else 0, tools_count=counts.get(p["name"], 0))
            out.append(p)
        return out

    def detail(self, name, days=7):
        p = next((x for x in inventory(self.enabled()) if x["name"] == name), None)
        if p is None:
            raise KeyError(name)
        since = time.time() - days * 86400
        with self._db() as db:
            ts = db.execute("SELECT tools FROM toolsets WHERE plugin = ?", (name,)).fetchone()
            listed = json.loads(ts["tools"]) if ts else []
            rows = db.execute("SELECT tool, ts, secs, ok, tokens FROM calls WHERE plugin = ? AND ts >= ?",
                              (name, since)).fetchall()
            checks = db.execute("SELECT * FROM checks WHERE plugin = ? AND ts >= ? ORDER BY ts",
                                (name, time.time() - 86400)).fetchall()
            last_calls = {r[0]: r[1] for r in db.execute(
                "SELECT tool, MAX(ts) FROM calls WHERE plugin = ? GROUP BY tool", (name,))}
        by = {}
        for r in rows:
            by.setdefault(r["tool"], []).append(r)
        tools = []
        names = [t["name"] for t in listed] + sorted(set(by) - {t["name"] for t in listed})
        desc = {t["name"]: t["description"] for t in listed}
        for t in names:
            rs = by.get(t, [])
            secs = [r["secs"] for r in rs if r["secs"] is not None]
            toks = [r["tokens"] for r in rs if r["ok"]]
            tools.append({
                "name": t, "description": (desc.get(t) or "").split("\n")[0][:300],
                "calls": len(rs), "fails": sum(1 for r in rs if not r["ok"]),
                "p50": _pct(secs, 0.5), "p95": _pct(secs, 0.95),
                "tokens": int(sum(toks) / len(toks)) if toks else None, "max_tokens": max(toks) if toks else None,
                "last": last_calls.get(t), "offered": t in desc,
            })
        tools.sort(key=lambda x: (-x["calls"], x["name"]))
        p.update(check=self.last_check(name) if p["server"] else None, days=days, tools=tools,
                 checks=[self._check_json(r) for r in checks], calls=len(rows),
                 fails=sum(1 for r in rows if not r["ok"]))
        return p

    def calls(self, name, tool=None, limit=50, failed=False):
        q = "SELECT * FROM calls WHERE plugin = ?"
        a = [name]
        if tool:
            q += " AND tool = ?"
            a.append(tool)
        if failed:
            q += " AND ok = 0"
        q += " ORDER BY ts DESC LIMIT ?"
        a.append(max(1, min(int(limit), 200)))
        with self._db() as db:
            return [{"conv": r["conv"], "ts": r["ts"], "tool": r["tool"], "secs": r["secs"], "ok": bool(r["ok"]),
                     "tokens": r["tokens"], "args": r["args"], "text": r["preview"], "error": r["error"]}
                    for r in db.execute(q, a)]
