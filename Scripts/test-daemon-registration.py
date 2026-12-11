#!/usr/bin/env python3
"""Exercise Packaging/DEBIAN/postinst launchctl lifecycle against a deterministic mock."""
import json, os, shlex, subprocess, tempfile, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LIFECYCLE = "label=wiki.qaq.apelind" + (ROOT / "Packaging/DEBIAN/postinst").read_text().split("label=wiki.qaq.apelind", 1)[1]
MOCK = r'''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
p = Path(os.environ["MOCK_STATE"]); s = json.loads(p.read_text()); args = sys.argv[1:]
s["calls"].append(args); code = 0
if args[0] == "bootout":
    if s["mode"] != "old-job-stuck": s["loaded"] = False
elif args[0] == "print": code = 0 if s["loaded"] else 113
elif args[0] == "bootstrap":
    s["attempts"] += 1
    if (s["mode"] == "delayed" and s["attempts"] >= 4) or s["mode"] == "registered-with-error": s["loaded"] = True
    code = 0 if s["mode"] == "false-success" else 37
p.write_text(json.dumps(s)); sys.exit(code)
'''


class DaemonRegistrationTests(unittest.TestCase):
    def run_lifecycle(self, mode):
        with tempfile.TemporaryDirectory(prefix="apelin-launchctl-test-") as tmp:
            base = Path(tmp)
            state, exe = base / "state.json", base / "launchctl"
            state.write_text(json.dumps({"mode": mode, "loaded": True, "attempts": 0, "calls": []}))
            exe.write_text(MOCK); exe.chmod(0o755)
            lookup = "return 1" if mode == "no-tool" else "printf '%s\\n' " + shlex.quote(str(exe))
            script = f"find_tool() {{ {lookup}; }}\nsleep() {{ :; }}\n{LIFECYCLE}"
            res = subprocess.run(["/bin/sh", "-c", script], env={**os.environ, "MOCK_STATE": str(state)}, capture_output=True, text=True)
            return res, json.loads(state.read_text())

    def test_retries_in_progress_until_a_job_is_registered(self):
        res, st = self.run_lifecycle("delayed")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(st["attempts"], 4)
        self.assertIn(["bootout", "system", "@PREFIX@/Library/LaunchDaemons/wiki.qaq.apelind.plist"], st["calls"])

    def test_nonzero_bootstrap_with_a_registered_job_is_accepted(self):
        res, st = self.run_lifecycle("registered-with-error")
        self.assertEqual(res.returncode, 0, res.stderr); self.assertTrue(st["loaded"])

    def test_success_reply_without_registration_fails(self):
        res, st = self.run_lifecycle("false-success")
        self.assertNotEqual(res.returncode, 0); self.assertEqual(st["attempts"], 30); self.assertIn("could not be registered", res.stderr)

    def test_an_old_job_never_counts_as_the_new_install(self):
        res, st = self.run_lifecycle("old-job-stuck")
        self.assertNotEqual(res.returncode, 0); self.assertEqual(st["attempts"], 0); self.assertIn("did not finish unloading", res.stderr)

    def test_a_missing_launchctl_fails_configuration(self):
        res, st = self.run_lifecycle("no-tool")
        self.assertNotEqual(res.returncode, 0); self.assertEqual(st["calls"], []); self.assertIn("launchctl is required", res.stderr)


if __name__ == "__main__":
    unittest.main()
