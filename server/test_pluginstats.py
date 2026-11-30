import json
import os
import sqlite3
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

import pluginstats as P
import runner


def step(tool, server, text, status=3, start=None, end=None, error=""):
    """A step_type 132 payload as agy writes it for call_mcp_tool."""
    import time
    start = start or int(time.time()) - 60
    end = end or start + 2
    def f(n, v):
        if isinstance(v, int):
            out, key = b"", n << 3
        else:
            key = (n << 3) | 2
        def var(x):
            b = b""
            while True:
                c = x & 0x7F
                x >>= 7
                if x:
                    b += bytes([c | 0x80])
                else:
                    return b + bytes([c])
        if isinstance(v, int):
            return var(key) + var(v)
        return var(key) + var(len(v)) + v
    call = f(2, b"call_mcp_tool") + f(3, json.dumps({"ServerName": server, "ToolName": tool,
                                                      "Arguments": {"q": 1}}).encode())
    five = f(4, call) + f(6, f(1, start)) + f(8, f(1, end))
    p = f(5, five) + f(140, f(2, f(1, ("Created At: x\nCompleted At: y\n" + text).encode())))
    if error:
        p += f(31, f(2, error.encode()))
    return p


class Mcp(BaseHTTPRequestHandler):
    log_message = lambda *a: None
    answer = "1 nodes"

    def do_POST(self):
        req = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if "id" not in req:
            self.send_response(202)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        res = {"initialize": {"protocolVersion": "2025-06-18"},
               "tools/list": {"tools": [{"name": "hosts_list", "description": "List hosts"}]},
               "tools/call": {"content": [{"type": "text", "text": Mcp.answer}]}}[req["method"]]
        body = ("event: message\ndata: %s\n\n" % json.dumps({"jsonrpc": "2.0", "id": req["id"], "result": res})).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Mcp-Session-Id", "s1")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class PluginStatsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp()
        P.PLUGINS_DIR = os.path.join(self.tmp, "plugins")
        P.HOOKS_FILE = os.path.join(self.tmp, "hooks.json")
        self.srv = ThreadingHTTPServer(("127.0.0.1", 0), Mcp)
        threading.Thread(target=self.srv.serve_forever, daemon=True).start()
        root = os.path.join(P.PLUGINS_DIR, "example-hosts")
        os.makedirs(os.path.join(root, "skills", "hosts", "scripts"))
        json.dump({"displayName": "Hosts", "version": "1.0.0"}, open(os.path.join(root, "plugin.json"), "w"))
        json.dump({"mcpServers": {"hosts": {"url": "http://127.0.0.1:%d/mcp" % self.srv.server_port}}},
                  open(os.path.join(root, "mcp_config.json"), "w"))
        open(os.path.join(root, "skills", "hosts", "SKILL.md"), "w").write("---\nname: hosts\ndescription: Nodes\n---\n")
        cli = os.path.join(root, "skills", "hosts", "scripts", "hosts")
        open(cli, "w").write("#!/bin/sh\n")
        os.chmod(cli, 0o755)
        json.dump({"example-hosts": {"SessionStart": []}}, open(P.HOOKS_FILE, "w"))
        conv = os.path.join(self.tmp, "cli", "conversations")
        os.makedirs(conv)
        db = sqlite3.connect(os.path.join(conv, "c1.db"))
        db.execute("CREATE TABLE steps (idx INTEGER, step_type INTEGER, status INTEGER, step_payload BLOB)")
        db.executemany("INSERT INTO steps VALUES (?,?,?,?)", [
            (1, 132, 3, step("hosts_list", "example-hosts_hosts", "16 nodes 机器")),
            (2, 132, 7, step("host_exec", "example-hosts_hosts", "", status=7, error="timeout")),
            (3, 132, 2, step("host_exec", "example-hosts_hosts", "")),  # still running
        ])
        db.commit()
        db.close()
        self.stats = P.PluginStats(os.path.join(self.tmp, "state", "plugins.db"), [os.path.join(self.tmp, "cli")],
                                   runner.with_db, runner.Msg)

        # A check that also judges what the tool returned.
        P.CANARIES["example-hosts"] = ("hosts_list", {}, P._matches(r"\b[1-9]\d* nodes\b", "no nodes"), P.CHECK_EVERY)

    def tearDown(self):
        P.CANARIES.pop("example-hosts", None)
        self.srv.shutdown()

    def test_inventory(self):
        p = P.inventory()[0]
        self.assertEqual((p["name"], p["server"], p["clis"], p["hooks"]), ("example-hosts", "hosts", ["hosts"], ["SessionStart"]))
        self.assertEqual(p["skills"], [{"name": "hosts", "description": "Nodes"}])

    def test_check_judges_the_result(self):
        Mcp.answer = "16 nodes, 14 GPUs"
        c = self.stats.check("example-hosts")
        self.assertTrue(c["ok"], c)
        Mcp.answer = "0 nodes"
        self.assertEqual(self.stats.check("example-hosts")["error"], "no nodes")
        Mcp.answer = "Error: hub unreachable"
        self.assertFalse(self.stats.check("example-hosts")["ok"])
        d = self.stats.detail("example-hosts")
        self.assertEqual([c["ok"] for c in d["checks"]], [True, False, False])

    def test_scan_and_stats(self):
        self.stats.scan()
        calls = self.stats.calls("example-hosts")
        self.assertEqual([(c["tool"], c["ok"]) for c in calls], [("host_exec", False), ("hosts_list", True)])
        self.assertEqual(calls[1]["secs"], 2)
        self.assertEqual(calls[1]["text"], "16 nodes 机器")
        self.assertEqual(calls[0]["error"], "timeout")
        Mcp.answer = "16 nodes"
        self.stats.check("example-hosts")
        d = self.stats.detail("example-hosts")
        by = {t["name"]: t for t in d["tools"]}
        self.assertEqual((by["hosts_list"]["calls"], by["host_exec"]["fails"]), (1, 1))
        self.assertFalse(by["host_exec"]["offered"])
        # The running step is read once it finishes.
        db = sqlite3.connect(os.path.join(self.tmp, "cli", "conversations", "c1.db"))
        db.execute("UPDATE steps SET status = 3, step_payload = ? WHERE idx = 3",
                   (step("host_exec", "example-hosts_hosts", "ok"),))
        db.commit()
        db.close()
        os.utime(os.path.join(self.tmp, "cli", "conversations", "c1.db"), (2e9, 2e9))
        self.stats.scan()
        self.assertEqual(len(self.stats.calls("example-hosts")), 3)

    def test_tokens(self):
        self.assertEqual(P.tokens_of("机器学习"), 4)
        self.assertEqual(P.tokens_of("abcdefgh"), 2)


if __name__ == "__main__":
    unittest.main()
