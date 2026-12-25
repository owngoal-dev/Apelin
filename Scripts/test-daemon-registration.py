#!/usr/bin/env python3
"""Exercise how Packaging/DEBIAN/postinst replaces the daemon, against a mock of `icli svc`."""
import json, os, shlex, subprocess, tempfile, unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LABEL = "wiki.qaq.apelind"
LIFECYCLE = f"label={LABEL}" + (ROOT / "Packaging/DEBIAN/postinst").read_text().split(f"label={LABEL}", 1)[1]
# `domains` holds where the job is loaded; `old` whether that is still the
# instance from before. Like icli, `remove` clears one domain a call, and
# `bootout` fails while any domain has the job.
MOCK = r"""#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
p = Path(os.environ["MOCK_STATE"]); s = json.loads(p.read_text()); args = sys.argv[1:]
s["calls"].append(args); verb, target, code = args[1], args[-1], 0
if verb == "remove":
    if target == s["label"] and s["domains"] and s["mode"] != "stuck": s["domains"].pop(0)
elif not Path(target).is_file():
    print("message: path not found: " + target); code = 1
elif verb == "bootout":
    s["bootouts"] += 1
    if s["domains"] or (s["mode"] == "slow-exit" and s["bootouts"] < 3):
        print("message: 1 service(s) did not reach the requested state"); code = 1
elif verb == "load":
    s["loads"] += 1
    if s["mode"] == "refused": print("message: launchd rejected 1 path(s): 147"); code = 1
    else: s["domains"], s["old"] = ["system"], False
p.write_text(json.dumps(s)); sys.exit(code)
"""


class DaemonRegistrationTests(unittest.TestCase):
    def run_lifecycle(self, mode="normal", domains=()):
        with tempfile.TemporaryDirectory(prefix="apelin-icli-test-") as tmp:
            base = Path(tmp)
            state, exe, daemons = base / "state.json", base / "icli", base / "Library/LaunchDaemons"
            daemons.mkdir(parents=True); (daemons / f"{LABEL}.plist").write_text("<plist/>")
            state.write_text(json.dumps({"mode": mode, "label": LABEL, "domains": list(domains), "old": bool(domains),
                                         "bootouts": 0, "loads": 0, "calls": []}))
            exe.write_text(MOCK); exe.chmod(0o755)
            lookup = "return 1" if mode == "no-tool" else "printf '%s\\n' " + shlex.quote(str(exe))
            script = f"find_tool() {{ {lookup}; }}\nsleep() {{ :; }}\n" + LIFECYCLE.replace("@PREFIX@", str(base))
            res = subprocess.run(["/bin/sh", "-c", script], cwd="/", env={**os.environ, "MOCK_STATE": str(state)},
                                 capture_output=True, text=True)
            return res, json.loads(state.read_text())

    def assert_loaded(self, res, st):
        self.assertEqual(res.returncode, 0, res.stderr); self.assertEqual(res.stderr, "")
        self.assertEqual(st["domains"], ["system"]); self.assertFalse(st["old"])

    def assert_fails(self, res, reason):
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("could not be registered", res.stderr); self.assertIn(reason, res.stderr)

    def test_first_install_loads_once(self):
        res, st = self.run_lifecycle()
        self.assert_loaded(res, st); self.assertEqual(st["loads"], 1)

    def test_an_old_job_is_replaced_in_whichever_domains_it_is(self):
        for domains in (["system"], ["user"], ["user", "system"]):
            with self.subTest(domains=domains):
                res, st = self.run_lifecycle(domains=domains)
                self.assert_loaded(res, st); self.assertEqual(st["loads"], 1)

    def test_an_old_process_that_is_slow_to_exit_is_waited_for(self):
        res, st = self.run_lifecycle("slow-exit", ["system"])
        self.assert_loaded(res, st); self.assertEqual((st["bootouts"], st["loads"]), (3, 1))

    def test_an_old_job_never_counts_as_the_new_install(self):
        res, st = self.run_lifecycle("stuck", ["system"])
        self.assert_fails(res, "did not reach the requested state"); self.assertEqual(st["loads"], 0)

    def test_a_refused_load_fails_with_the_reason(self):
        res, st = self.run_lifecycle("refused")
        self.assert_fails(res, "147"); self.assertEqual(st["loads"], 3)

    def test_a_missing_icli_fails_configuration(self):
        res, st = self.run_lifecycle("no-tool")
        self.assert_fails(res, "icli is not installed"); self.assertEqual(st["calls"], [])

    def test_the_plist_is_named_relative_to_its_directory(self):
        # icli does not see the paths roothide shows the script's shell.
        _, st = self.run_lifecycle()
        self.assertFalse([call for call in st["calls"] if any(arg.startswith("/") for arg in call)])


if __name__ == "__main__":
    unittest.main()
