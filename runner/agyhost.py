#!/usr/bin/env python3
"""Keeps one `agy acp` process running for the runner, outside the runner, so restarting the runner does not
end running turns.

    agyhost.py <folder> <socket> [command ...]

Starts `agy acp` (or the given ACP agent command, such as claude-agent-acp) in <folder> and relays its stdio (newline-delimited JSON-RPC) to whoever is
connected to the Unix socket <socket>: one client at a time, a new connection replaces the old.
The runner starts it detached (its own session), connects, and reconnects after a restart. The host
lives exactly as long as agy: it exits when agy does, and SIGTERM stops agy.

What makes a reconnect seamless:
- Every connection first gets one line, {"agyhost": {...}}: agy's and its own pid, folder, binary, the
  `initialize` result (so a new client skips the handshake), and every conversation agy has
  created or loaded with its last load result and model (so the client need not load it again).
- Client request ids are renumbered, so a new client's ids never meet an old client's answers;
  an answer for a client that is gone is dropped.
- agy's own requests (a permission prompt, ask_question) that no client answered yet are sent
  again to each new connection.
- Notifications while nobody is connected are dropped: The runner reads the transcripts from agy's
  files anyway.
"""

import json
import os
import signal
import socket
import subprocess
import sys
import threading
import time

HOME = os.path.expanduser("~")
AGY = [os.path.expanduser(os.environ.get("RUNNER_AGY") or os.path.join(HOME, ".local", "bin", "agy")), "acp",
       "--dangerously-skip-permissions"]
ENV = dict(os.environ, PATH="/opt/homebrew/bin:%s/.local/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin" % HOME)


def binary():
    try:
        st = os.stat(AGY[0])
        return [st.st_mtime, st.st_size]
    except OSError:
        return None


class Host:
    def __init__(self, cwd, path, cmd=None):
        self.cwd = cwd
        self.path = path
        self.cmd = cmd or AGY
        self.lock = threading.Lock()  # guards everything below and writes to the client
        self.agy_lock = threading.Lock()  # writes to agy
        self.client = None
        self.gen = 0  # connection generation
        self.next_id = 0
        self.calls = {}  # host id -> (gen, client id, method, params)
        self.asks = {}  # agy request id -> raw line, until a client answers it
        self.init = None
        self.sessions = {}  # conversation id -> last session/new or session/load result
        self.proc = None
        self.started = time.time()
        self.binary = binary() if self.cmd is AGY else None

    # agy -> client ------------------------------------------------------------------------

    def run(self):
        try:
            os.unlink(self.path)
        except OSError:
            pass
        srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        srv.bind(self.path)
        os.chmod(self.path, 0o600)
        srv.listen(4)
        self.proc = subprocess.Popen(self.cmd, cwd=self.cwd, env=ENV, stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, bufsize=0)
        threading.Thread(target=self._accept, args=(srv,), daemon=True).start()
        for line in self.proc.stdout:
            self._from_agy(line)
        code = self.proc.wait()
        try:
            os.unlink(self.path)
        except OSError:
            pass
        with self.lock:
            if self.client:
                self._drop(self.client)
        return code

    def _from_agy(self, line):
        try:
            msg = json.loads(line)
        except ValueError:
            return
        with self.lock:
            if "method" in msg and "id" in msg:
                self.asks[msg["id"]] = line
                self._to_client(line)
            elif "method" in msg:
                self._to_client(line)
            elif "id" in msg:
                call = self.calls.pop(msg["id"], None)
                if call is None:
                    return
                gen, cid, method, params = call
                if "result" in msg:
                    self._track(method, params, msg.get("result"))
                if gen == self.gen:
                    msg["id"] = cid
                    self._to_client((json.dumps(msg, ensure_ascii=False) + "\n").encode())

    def _track(self, method, params, result):
        result = result or {}
        if method == "initialize":
            self.init = result
        elif method == "session/new" and result.get("sessionId"):
            self.sessions[result["sessionId"]] = result
        elif method in ("session/load", "session/resume") and params.get("sessionId"):
            self.sessions[params["sessionId"]] = result
        elif method == "session/set_model" and params.get("sessionId") in self.sessions:
            r = self.sessions[params["sessionId"]]
            models = dict(r.get("models") or {}, currentModelId=params.get("modelId"))
            self.sessions[params["sessionId"]] = dict(r, models=models)

    def _to_client(self, data):
        if self.client is None:
            return
        try:
            self.client.sendall(data)
        except OSError:
            self._drop(self.client)

    def _drop(self, conn):
        if self.client is conn:
            self.client = None
        try:
            conn.shutdown(socket.SHUT_RDWR)  # the reader's makefile keeps the fd open past close()
        except OSError:
            pass
        try:
            conn.close()
        except OSError:
            pass

    # client -> agy ------------------------------------------------------------------------

    def _accept(self, srv):
        while True:
            conn, _ = srv.accept()
            with self.lock:
                if self.client is not None:
                    self._drop(self.client)
                self.client = conn
                self.gen += 1
                gen = self.gen
                hello = {"agyhost": {"pid": self.proc.pid, "host": os.getpid(), "cwd": self.cwd, "binary": self.binary,
                                     "started": self.started, "init": self.init, "sessions": self.sessions}}
                self._to_client((json.dumps(hello, ensure_ascii=False) + "\n").encode())
                for line in list(self.asks.values()):
                    self._to_client(line)
            threading.Thread(target=self._from_client, args=(conn, gen), daemon=True).start()

    def _from_client(self, conn, gen):
        f = conn.makefile("rb")
        try:
            for line in f:
                try:
                    msg = json.loads(line)
                except ValueError:
                    continue
                with self.lock:
                    if gen != self.gen:
                        break
                    if "method" in msg and "id" in msg:
                        self.next_id += 1
                        self.calls[self.next_id] = (gen, msg["id"], msg["method"], msg.get("params") or {})
                        msg["id"] = self.next_id
                        line = (json.dumps(msg, ensure_ascii=False) + "\n").encode()
                    elif "id" in msg:
                        self.asks.pop(msg["id"], None)
                self._to_agy(line)
        except OSError:
            pass
        with self.lock:
            if self.client is conn:
                self._drop(conn)

    def _to_agy(self, data):
        with self.agy_lock:
            try:
                self.proc.stdin.write(data)
                self.proc.stdin.flush()
            except (OSError, ValueError):
                pass


def main():
    cwd, path = sys.argv[1], sys.argv[2]
    host = Host(cwd, path, sys.argv[3:] or None)
    signal.signal(signal.SIGTERM, lambda *_: host.proc and host.proc.terminate())
    signal.signal(signal.SIGHUP, signal.SIG_IGN)
    sys.exit(host.run())


if __name__ == "__main__":
    main()
