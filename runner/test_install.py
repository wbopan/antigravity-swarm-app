import os
import subprocess
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "install.sh")


class InstallScriptTest(unittest.TestCase):
    def run_install(self, home, *args):
        env = dict(os.environ, HOME=home)
        return subprocess.run(
            ["bash", SCRIPT, *args],
            env=env,
            capture_output=True,
            text=True,
        )

    def test_refuses_mismatched_machine_name_when_already_configured(self):
        with tempfile.TemporaryDirectory() as home:
            cfg = os.path.join(home, ".config", "agentix")
            os.makedirs(cfg)
            machine_file = os.path.join(cfg, "machine")
            with open(machine_file, "w") as f:
                f.write("my-mac\n")

            res = self.run_install(home, "main")
            self.assertNotEqual(res.returncode, 0)
            self.assertIn("my-mac", res.stderr)
            self.assertIn("Refusing to rename", res.stderr)
            with open(machine_file) as f:
                self.assertEqual(f.read().strip(), "my-mac")

    def test_rejects_branch_like_or_invalid_names_on_fresh_install(self):
        for bad in ("main", "master", "HEAD", "feature/fix-branch", "bad name"):
            with tempfile.TemporaryDirectory() as home:
                res = self.run_install(home, bad)
                self.assertNotEqual(res.returncode, 0, bad)
                self.assertIn("invalid machine name", res.stderr)
                self.assertFalse(os.path.exists(os.path.join(home, ".config", "agentix", "machine")))


if __name__ == "__main__":
    unittest.main()
