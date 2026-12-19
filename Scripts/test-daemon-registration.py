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
    if s["mode"] == "delayed-unload":
        s["unloads"] = s.get("unloads", 0) + 1
        if s["unloads"] >= 8: s["loaded"] = False
    elif s["mode"] != "old-job-stuck": s["loaded"] = False
elif args[0] == "print":
    target = args[1] if len(args) > 1 else ""
    if s["mode"] == "stub-print":
        code = 0
    elif ".probe." in target:
        code = 113
    elif s["mode"] == "eof-print" and not s["loaded"]:
        print("<eof>")
        code = 0
    elif s["loaded"]:
        print(f"{target} = {{\n\tactive count = 0\n}}")
        code = 0
    else:
        code = 113
elif args[0] == "bootstrap":
    s["attempts"] += 1
    if s["mode"] == "stub-print":
        code = 0
    elif (s["mode"] == "delayed" and s["attempts"] >= 4) or s["mode"] in ("registered-with-error", "first-install", "eof-print", "delayed-unload"):
        s["loaded"] = True
        code = 0 if s["mode"] in ("first-install", "eof-print", "delayed-unload") else 37
    else:
        code = 0 if s["mode"] == "false-success" else 37
p.write_text(json.dumps(s)); sys.exit(code)
'''


class DaemonRegistrationTests(unittest.TestCase):
    def run_lifecycle(self, mode, initially_loaded=True):
        with tempfile.TemporaryDirectory(prefix="apelin-launchctl-test-") as tmp:
            base = Path(tmp)
            state, exe = base / "state.json", base / "launchctl"
            state.write_text(json.dumps({"mode": mode, "loaded": initially_loaded, "attempts": 0, "calls": []}))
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

    def test_first_install_skips_bootout_when_service_is_absent(self):
        res, st = self.run_lifecycle("first-install", initially_loaded=False)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertFalse(any(c[0] == "bootout" for c in st["calls"]))
        self.assertEqual(st["attempts"], 1)

    def test_stub_print_exiting_zero_for_absent_service_still_bootstraps(self):
        res, st = self.run_lifecycle("stub-print", initially_loaded=False)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(st["attempts"], 1)

    def test_eof_print_output_does_not_count_as_loaded(self):
        res, st = self.run_lifecycle("eof-print", initially_loaded=False)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertFalse(any(c[0] == "bootout" for c in st["calls"]))
        self.assertEqual(st["attempts"], 1)

    def test_delayed_unload_retries_bootout_and_remove(self):
        res, st = self.run_lifecycle("delayed-unload", initially_loaded=True)
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn(["remove", "wiki.qaq.apelind"], st["calls"])
        self.assertIn(["bootout", "user/foreground/wiki.qaq.apelind"], st["calls"])


if __name__ == "__main__":
    unittest.main()
