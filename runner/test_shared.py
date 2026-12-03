import base64
import os
import sys
import tempfile
import unittest

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import shared  # noqa: E402


class FakeSwarmd:
    def __init__(self):
        self.files = {}

    def call(self, body=None):
        if body is None:
            return {"files": {path: f["hash"] for path, f in self.files.items()}}
        if "get" in body:
            return {"files": {path: self.files[path] for path in body["get"]}}
        self.files.update(body["put"])
        for path in body["gone"]:
            del self.files[path]
        return {"ok": True}


class SharedTest(unittest.TestCase):
    def machine(self, name):
        home = os.path.join(self.dir.name, name)
        os.makedirs(home)
        return home

    def at(self, home):
        shared.HOME, shared.STATE = home, os.path.join(home, ".local", "share", "agentix")
        return shared.Shared()

    def put(self, home, path, text):
        full = os.path.join(home, path)
        os.makedirs(os.path.dirname(full), exist_ok=True)
        with open(full, "w") as f:
            f.write(text)

    def get(self, home, path):
        with open(os.path.join(home, path)) as f:
            return f.read()

    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.swarmd = FakeSwarmd()
        shared.call = self.swarmd.call

    def test_two_machines_end_up_with_one_copy(self):
        mac, gce = self.machine("mac"), self.machine("gce")
        self.put(mac, ".gemini/config/rules/style.md", "be brief")
        self.put(mac, ".gemini/config/skills.json", '{"path": "%s/.gemini/config/plugins/x/skills"}' % mac)
        self.put(mac, ".claude/skills/synced/x/SKILL.md", "x")  # each machine's own, from the account
        self.put(gce, ".gemini/config/rules/style.md", "be long")
        self.put(gce, ".claude/CLAUDE.md", "only here")
        self.at(mac).sync()
        self.assertEqual(sorted(self.swarmd.files), [".gemini/config/rules/style.md", ".gemini/config/skills.json"])
        self.at(gce).sync()
        # swarmd's copy wins on a machine that never agreed with it; its home folder is this machine's.
        self.assertEqual(self.get(gce, ".gemini/config/rules/style.md"), "be brief")
        self.assertEqual(self.get(gce, ".gemini/config/skills.json"), '{"path": "%s/.gemini/config/plugins/x/skills"}' % gce)
        self.assertEqual(self.get(gce, ".local/share/agentix/shared-backup/.gemini/config/rules/style.md"), "be long")
        self.at(mac).sync()
        self.assertEqual(self.get(mac, ".claude/CLAUDE.md"), "only here")
        # A change and a removal on one machine reach the other.
        self.put(gce, ".gemini/config/rules/style.md", "be exact")
        os.remove(os.path.join(gce, ".claude/CLAUDE.md"))
        self.assertTrue(self.at(gce).changed())
        self.at(gce).sync()
        self.assertFalse(self.at(gce).changed())
        self.at(mac).sync()
        self.assertEqual(self.get(mac, ".gemini/config/rules/style.md"), "be exact")
        self.assertFalse(os.path.exists(os.path.join(mac, ".claude/CLAUDE.md")))
        # swarmd's store emptied: nothing is removed anywhere, the files go up again.
        self.swarmd.files = {}
        self.at(mac).sync()
        self.assertEqual(self.get(mac, ".gemini/config/rules/style.md"), "be exact")
        self.assertEqual(base64.b64decode(self.swarmd.files[".gemini/config/rules/style.md"]["body"]), b"be exact")


if __name__ == "__main__":
    unittest.main()
