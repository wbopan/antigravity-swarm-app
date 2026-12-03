"""The settings every machine shares: Antigravity's and Claude Code's rules, instructions, settings, hooks, MCP
configuration, skills and plugins. There is one copy, at swarmd; each runner keeps its machine's files equal to it.

A file changed on this machine (by the app, by hand, by a plugin install) is sent to swarmd, which tells the other
machines to fetch it. When both sides changed since the last look, swarmd's copy wins. What a fetch replaces or
removes is first copied to ~/.local/share/agentix/shared-backup. A path inside a file that names this machine's home
folder is stored as {{HOME}}, so the same file works on a Mac and on Linux.
"""

import base64
import hashlib
import json
import os
import shutil
import threading
import time
import urllib.parse
import urllib.request

HOME = os.path.expanduser("~")
STATE = os.path.join(HOME, ".local", "share", "agentix")
def swarmd_url():
    """HTTP base URL of swarmd, from AGENTIX_SWARMD / AGENTIX_SWARMD_HTTP or ~/.config/agentix/swarmd."""
    raw = (os.environ.get("AGENTIX_SWARMD_HTTP") or os.environ.get("AGENTIX_SWARMD") or "").strip()
    if not raw:
        try:
            with open(os.path.join(HOME, ".config", "agentix", "swarmd")) as f:
                raw = f.read().strip()
        except OSError:
            raw = ""
    if raw.startswith("wss://"):
        raw = "https://" + raw[6:]
    elif raw.startswith("ws://"):
        raw = "http://" + raw[5:]
    return raw.rstrip("/")


SWARMD = swarmd_url()
TOKEN = b"{{HOME}}"
LIMIT = 1_000_000  # bytes of one file; swarmd keeps a file in one row
# Folders end with a slash. Everything is relative to the home folder.
ROOTS = (
    ".gemini/AGENTS.md", ".gemini/antigravity-cli/settings.json", ".gemini/bin/",
    ".gemini/config/config.json", ".gemini/config/hooks.json", ".gemini/config/mcp_config.json", ".gemini/config/skills.json",
    ".gemini/config/rules/", ".gemini/config/skills/", ".gemini/config/agents/", ".gemini/config/plugins/",
    ".claude/CLAUDE.md", ".claude/settings.json", ".claude/keybindings.json", ".claude/hooks/", ".claude/skills/", ".claude/agents/",
    ".claude/commands/",
)
# Claude Code fetches `synced` from the account.
SKIP = (".claude/skills/synced/", "/node_modules/", "/__pycache__/",
        "/.git/", "/.trash/", ".DS_Store")
NUDGE = threading.Event()  # swarmd said another machine changed something


def log(*args):
    print(time.strftime("%H:%M:%S"), "shared:", *args, flush=True)


def swarmd(path, body=None, method=None, timeout=60, retries=0):
    """One call to swarmd's /sync/<path> about this machine, with the key and the machine name install.sh wrote. Every
    module of the runner that talks to swarmd over HTTP goes through here."""
    with open(os.path.join(HOME, ".config", "agentix", "runner.key")) as f:
        key = f.read().strip()
    with open(os.path.join(HOME, ".config", "agentix", "machine")) as f:
        machine = f.read().strip()
    base = SWARMD or swarmd_url()
    if not base:
        raise FileNotFoundError("swarmd URL is not configured (set AGENTIX_SWARMD or ~/.config/agentix/swarmd)")
    url = "%s/sync/%s%smachine=%s" % (base, path, "&" if "?" in path else "?", urllib.parse.quote(machine))
    data = json.dumps(body, ensure_ascii=False).encode() if body is not None else None
    for attempt in range(retries + 1):
        try:
            req = urllib.request.Request(url, data, method=method, headers={
                "Authorization": "Bearer " + key, "Content-Type": "application/json", "User-Agent": "agentix-runner"})
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return json.load(r)
        except Exception as e:
            if attempt == retries:
                raise
            log("retrying after", e)
            time.sleep(3 * (attempt + 1))


def call(body=None):
    return swarmd("shared", body)


def files():
    """Every shared file on this machine: path relative to home -> (modified, size)."""
    found = {}

    def add(path):
        full = os.path.join(HOME, path)
        if any(part in "/" + path for part in SKIP) or os.path.islink(full) or not os.path.isfile(full):
            return
        st = os.stat(full)
        if st.st_size <= LIMIT:
            found[path] = (st.st_mtime, st.st_size)
    for root in ROOTS:
        if not root.endswith("/"):
            add(root)
            continue
        for folder, folders, names in os.walk(os.path.join(HOME, root)):
            folders[:] = [f for f in folders if not os.path.islink(os.path.join(folder, f))]
            for name in names:
                add(os.path.relpath(os.path.join(folder, name), HOME))
    return found


def read(path):
    """A file as swarmd keeps it: (bytes with this home folder written as {{HOME}}, whether it is executable)."""
    full = os.path.join(HOME, path)
    with open(full, "rb") as f:
        data = f.read()
    try:
        data.decode("utf-8")
        data = data.replace(HOME.encode(), TOKEN)
    except UnicodeDecodeError:
        pass
    return data, os.access(full, os.X_OK)


def backup(path):
    full = os.path.join(HOME, path)
    if os.path.isfile(full):
        kept = os.path.join(STATE, "shared-backup", path)
        os.makedirs(os.path.dirname(kept), exist_ok=True)
        shutil.copy2(full, kept)


def write(path, data, executable):
    full = os.path.join(HOME, path)
    backup(path)
    try:
        data.decode("utf-8")
        data = data.replace(TOKEN, HOME.encode())
    except UnicodeDecodeError:
        pass
    os.makedirs(os.path.dirname(full), exist_ok=True)
    with open(full + ".agentix-tmp", "wb") as f:
        f.write(data)
    os.chmod(full + ".agentix-tmp", 0o755 if executable else 0o644)
    os.replace(full + ".agentix-tmp", full)


class Shared:
    def __init__(self):
        self.path = os.path.join(STATE, "shared.json")
        self.state = {}  # path -> {hash, mtime, size}: each file as it was when this machine and swarmd last agreed
        try:
            with open(self.path) as f:
                self.state = json.load(f)
        except (OSError, ValueError):
            pass

    def save(self):
        os.makedirs(STATE, exist_ok=True)
        with open(self.path + ".tmp", "w") as f:
            json.dump(self.state, f)
        os.replace(self.path + ".tmp", self.path)

    def here(self):
        """path -> hash of every shared file on this machine; a file untouched since the last look is not read again."""
        hashes = {}
        for path, (mtime, size) in files().items():
            old = self.state.get(path)
            if old and old["mtime"] == mtime and old["size"] == size:
                hashes[path] = old["hash"]
            else:
                hashes[path] = hashlib.sha256(read(path)[0]).hexdigest()
        return hashes

    def changed(self):
        here = self.here()
        return here.keys() != self.state.keys() or any(here[path] != self.state[path]["hash"] for path in here)

    def agree(self, path, digest):
        st = os.stat(os.path.join(HOME, path))
        self.state[path] = {"hash": digest, "mtime": st.st_mtime, "size": st.st_size}

    def sync(self):
        remote = call()["files"]
        if not remote:
            self.state = {}  # swarmd has nothing (the first machine, or its store was emptied): this machine's files go up
        here = self.here()
        put, gone, fetch, drop = [], [], [], []
        for path in set(here) | set(remote) | set(self.state):
            base, mine, theirs = (self.state.get(path) or {}).get("hash"), here.get(path), remote.get(path)
            if mine == theirs:
                if mine:
                    self.agree(path, mine)
                else:
                    self.state.pop(path, None)
            elif theirs != base:  # swarmd's copy changed since the last look: it wins
                (fetch if theirs else drop).append(path)
            else:
                (put if mine else gone).append(path)
        for i in range(0, len(fetch), 40):
            for path, file in call({"get": fetch[i:i + 40]})["files"].items():
                write(path, base64.b64decode(file["body"]), file["exec"])
                self.agree(path, file["hash"])
        for path in drop:
            backup(path)
            try:
                os.remove(os.path.join(HOME, path))
            except OSError:
                pass
            self.state.pop(path, None)
        batch, size = {}, 0
        for path in put + [None]:
            if path is None or size > 1_500_000:
                if batch or (path is None and gone):
                    call({"put": batch, "gone": gone if path is None else []})
                    for sent, file in batch.items():
                        self.agree(sent, file["hash"])
                batch, size = {}, 0
            if path is not None:
                data, executable = read(path)
                batch[path] = {"hash": hashlib.sha256(data).hexdigest(), "body": base64.b64encode(data).decode(), "exec": executable}
                size += len(data)
        for path in gone:
            self.state.pop(path, None)
        self.save()
        if put or gone or fetch or drop:
            log("sent", len(put), "removed there", len(gone), "fetched", len(fetch), "removed here", len(drop))

    def run(self):
        looked = 0
        while True:
            try:
                if NUDGE.is_set() or time.monotonic() - looked > 600 or self.changed():
                    NUDGE.clear()
                    self.sync()
                    looked = time.monotonic()
            except Exception as e:
                log("failed:", e)
                looked = time.monotonic() - 540  # again in a minute
            NUDGE.wait(15)


def start():
    if (SWARMD or swarmd_url()) and os.path.exists(os.path.join(HOME, ".config", "agentix", "runner.key")) and os.path.exists(os.path.join(HOME, ".config", "agentix", "machine")):
        threading.Thread(target=Shared().run, daemon=True).start()
