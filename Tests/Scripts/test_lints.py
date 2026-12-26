#!/usr/bin/env python3
"""Positive and negative unit tests for Apelin's mechanical lints and packaging gates."""
from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import plistlib
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
SCRIPTS = ROOT / "Scripts"


def _load_module(name: str, path: Path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


check_plists = _load_module("_apelin_check_plists", SCRIPTS / "check-plists.py")
check_sources = _load_module("_apelin_check_sources", SCRIPTS / "check-sources.py")
check_strings = _load_module("_apelin_check_strings", SCRIPTS / "check-strings.py")
check_rpath = _load_module("_apelin_check_rpath", SCRIPTS / "check-rpath-dependencies.py")
check_templates = _load_module("_apelin_check_templates", ROOT / "Extensions/Development/check-templates.py")


def _write(path: Path, text: str) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")
    return path


def _write_plist(path: Path, obj: dict) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(plistlib.dumps(obj, fmt=plistlib.FMT_XML))
    return path


def _call_captured(fn, *args):
    out, err = io.StringIO(), io.StringIO()
    with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
        rc = fn(*args)
    return rc, out.getvalue(), err.getvalue()


def _run_sources(root: Path, *only: str) -> subprocess.CompletedProcess:
    cmd = [sys.executable, "-I", "-B", str(SCRIPTS / "check-sources.py"), "--root", str(root)]
    for name in only:
        cmd += ["--only", name]
    return subprocess.run(cmd, capture_output=True, text=True)


class EntitlementsIsolationTests(unittest.TestCase):
    def test_repo_entitlements_pass(self):
        plists = [
            ROOT / "Packaging/Apelin.entitlements",
            ROOT / "Packaging/Apelind.entitlements",
            ROOT / "Packaging/ApelinWidgets.entitlements",
            *sorted((ROOT / "Packaging/Workers").glob("*.entitlements")),
            *sorted((ROOT / "Extensions").rglob("*.entitlements")),
            *sorted((ROOT / "Extensions/AgentTools").rglob("entitlements.plist")),
        ]
        res = subprocess.run(
            [sys.executable, "-I", "-B", str(SCRIPTS / "check-plists.py"), "entitlements", *map(str, plists)],
            capture_output=True, text=True,
        )
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_keychain_group_allowlist_and_isolation(self):
        with tempfile.TemporaryDirectory(prefix="apelin-lint-ent-") as td:
            d = Path(td)
            good = [
                _write_plist(d / "Apelin.entitlements", {"platform-application": True}),
                _write_plist(d / "Apelind.entitlements", {"platform-application": True}),
                _write_plist(d / "ApelinWidgets.entitlements", {}),
                _write_plist(d / "apelin-build.entitlements", {"platform-application": True}),
                _write_plist(d / "apelin-log-reader.entitlements", {"platform-application": True}),
                _write_plist(d / "apelin-agent.entitlements", {"keychain-access-groups": ["wiki.qaq.apelin.agent"]}),
                _write_plist(d / "apelin-environment.entitlements", {"keychain-access-groups": ["wiki.qaq.apelin.git"]}),
                _write_plist(d / "apelin-diagnostics-entitlements.plist", {"keychain-access-groups": ["wiki.qaq.apelin.device-passcode"]}),
            ]
            rc, _, err = _call_captured(check_plists.cmd_entitlements, [str(p) for p in good])
            self.assertEqual(rc, 0, err)

            bad_cases = [
                ("Apelin.entitlements", {"keychain-access-groups": ["wiki.qaq.apelin.agent"]}),
                ("Apelind.entitlements", {"keychain-access-groups": ["wiki.qaq.apelin.device-passcode"]}),
                ("apelin-build.entitlements", {"keychain-access-groups": ["wiki.qaq.apelin.git"]}),
                ("apelin-agent.entitlements", {"keychain-access-groups": ["wiki.qaq.apelin.git"]}),
                ("apelin-agent.entitlements", {"keychain-access-groups": ["wiki.qaq.apelin.agent", "wiki.qaq.apelin.git"]}),
                ("apelin-environment.entitlements", {}),
                ("apelin-diagnostics.entitlements", {"keychain-access-groups": ["wiki.qaq.apelin.agent"]}),
            ]
            for idx, (fname, data) in enumerate(bad_cases):
                sub = d / f"bad-{idx}" / fname
                _write_plist(sub, data)
                rc, _, err = _call_captured(check_plists.cmd_entitlements, [str(sub)])
                self.assertEqual(rc, 65, f"expected failure for {fname}: {data}")
                self.assertIn("keychain-access-groups", err)

    def test_forbidden_entitlements_rejected(self):
        with tempfile.TemporaryDirectory(prefix="apelin-lint-forbid-") as td:
            d = Path(td)
            p1 = _write_plist(d / "apelin-diagnostics.entitlements", {
                "keychain-access-groups": ["wiki.qaq.apelin.device-passcode"],
                "com.apple.system-task-ports.read": True,
            })
            p2 = _write_plist(d / "apelin-diagnostics-2.entitlements", {
                "com.apple.keystore.device": True,
            })
            p3 = _write_plist(d / "Apelin.entitlements", {"com.apple.system-task-ports.read": True})
            for p, key in ((p1, "com.apple.system-task-ports.read"), (p2, "com.apple.keystore.device"), (p3, "com.apple.system-task-ports.read")):
                rc, _, err = _call_captured(check_plists.cmd_entitlements, [str(p)])
                self.assertEqual(rc, 65, f"expected forbidden entitlement fail: {p}")
                self.assertIn(key, err)


class ProjectAndPackagingIsolationTests(unittest.TestCase):
    def test_project_pbxproj_forbids_dog_in_workers(self):
        res = subprocess.run(
            [sys.executable, "-I", "-B", str(SCRIPTS / "check-system-only.py"), "--project-only", str(ROOT / "Apelin.xcodeproj")],
            capture_output=True, text=True,
        )
        self.assertEqual(res.returncode, 0, res.stderr)

        with tempfile.TemporaryDirectory(prefix="apelin-lint-pbx-") as td:
            proj = Path(td) / "Fake.xcodeproj"
            clean_pbx = """
\t\tA1 /* Apelind */ = {
\t\t\tisa = PBXNativeTarget;
\t\t\tpackageProductDependencies = (
\t\t\t\tB1 /* ApelinCore */,
\t\t\t);
\t\t};
\t\tA2 /* WorkerLogReader */ = {
\t\t\tisa = PBXNativeTarget;
\t\t\tpackageProductDependencies = (
\t\t\t\tB2 /* ApelinLogReaderWorker */,
\t\t\t);
\t\t};
\t\tA3 /* WorkerBuild */ = {
\t\t\tisa = PBXNativeTarget;
\t\t\tpackageProductDependencies = (
\t\t\t\tB3 /* ApelinBuild */,
\t\t\t);
\t\t};
"""
            _write(proj / "project.pbxproj", clean_pbx)
            ok = subprocess.run(
                [sys.executable, "-I", "-B", str(SCRIPTS / "check-system-only.py"), "--project-only", str(proj)],
                capture_output=True, text=True,
            )
            self.assertEqual(ok.returncode, 0, ok.stderr)

            bad_pbx = clean_pbx.replace("/* ApelinBuild */,", "/* ApelinBuild */,\n\t\t\t\tB4 /* Dog */,")
            _write(proj / "project.pbxproj", bad_pbx)
            bad = subprocess.run(
                [sys.executable, "-I", "-B", str(SCRIPTS / "check-system-only.py"), "--project-only", str(proj)],
                capture_output=True, text=True,
            )
            self.assertNotEqual(bad.returncode, 0)
            self.assertIn("Dog", bad.stderr)

    def test_activitykit_must_be_weak_linked(self):
        strong = check_rpath.check_image_deps(
            "Applications/Apelin.app/Apelin",
            [("/System/Library/Frameworks/ActivityKit.framework/ActivityKit", False)],
            [],
            "/tmp/fake/Applications/Apelin.app/Apelin",
            "/tmp/fake",
            "",
        )
        self.assertEqual(len(strong), 1)
        self.assertIn("LC_LOAD_WEAK_DYLIB", strong[0])

        weak = check_rpath.check_image_deps(
            "Applications/Apelin.app/Apelin",
            [("/System/Library/Frameworks/ActivityKit.framework/ActivityKit", True)],
            [],
            "/tmp/fake/Applications/Apelin.app/Apelin",
            "/tmp/fake",
            "",
        )
        self.assertEqual(weak, [])

    def test_deb_check_no_sdk(self):
        def run_gate(contents: str) -> subprocess.CompletedProcess:
            return subprocess.run(
                ["bash", "-euo", "pipefail", "-c", f'source "{SCRIPTS}/lib-deb.sh"; deb_check_no_sdk "$1" "test-deb"', "--", contents],
                capture_output=True, text=True,
            )

        clean = "drwxr-xr-x root/root 0 2026-01-01 00:00 ./Applications/Apelin.app/Apelin\n"
        self.assertEqual(run_gate(clean).returncode, 0)

        bad_sdk = clean + "drwxr-xr-x root/root 0 2026-01-01 00:00 ./Applications/Apelin.app/iPhoneOS27.1.sdk/\n"
        res1 = run_gate(bad_sdk)
        self.assertEqual(res1.returncode, 65)
        self.assertIn("Apple SDK", res1.stderr)

        bad_settings = clean + "-rw-r--r-- root/root 10 2026-01-01 00:00 ./usr/share/apelin/SDKSettings.json\n"
        res2 = run_gate(bad_settings)
        self.assertEqual(res2.returncode, 65)
        self.assertIn("SDKSettings.json", res2.stderr)


class DiagnosticsSafetyTests(unittest.TestCase):
    def test_kernel_panic_apis_and_unlock_device(self):
        with tempfile.TemporaryDirectory(prefix="apelin-lint-diag-") as td:
            root = Path(td)
            _write(root / "Packages/ApelinDiagnostics/Sources/Diag/Safe.swift", """
// PROC_PIDREGIONPATHINFO, TASK_DYLD_INFO, task_for_pid, and unlockDevice( are documented as forbidden.
let msg = "PROC_PIDREGIONPATHINFO TASK_DYLD_INFO task_for_pid unlockDevice("
""")
            self.assertEqual(_run_sources(root, "diagnostics-safety").returncode, 0)

            for snippet in (
                "let k = PROC_PIDREGIONPATHINFO",
                "let k = TASK_DYLD_INFO",
                "task_for_pid(mach_task_self_, pid, &task)",
                "try unlockDevice(passcode)",
            ):
                _write(root / "Packages/ApelinDiagnostics/Sources/Diag/Bad.swift", snippet + "\n")
                res = _run_sources(root, "diagnostics-safety")
                self.assertEqual(res.returncode, 65, f"expected fail for: {snippet}")


class CodesignAndPackagingCouplingTests(unittest.TestCase):
    def test_ldid_and_codedirectory_magic(self):
        with tempfile.TemporaryDirectory(prefix="apelin-lint-cs-") as td:
            root = Path(td)
            _write(root / "Packages/ApelinFormats/Sources/ApelinCodeSign/Signer.swift", """
let magic: UInt32 = 0xFADE_0C02
let name = "CSMAGIC_CODEDIRECTORY"
// matches ldid output
""")
            self.assertEqual(_run_sources(root, "codesign-packaging").returncode, 0)

            for snippet in (
                'let tool = "ldid"',
                'let tool = "/usr/bin/ldid"',
                "let magic: UInt32 = 0xfade0c02",
                "let magic: UInt32 = 0xFADE_0C02",
                "let magic = CSMAGIC_CODEDIRECTORY",
            ):
                _write(root / "Packages/ApelinKit/Sources/ApelinBuild/Bad.swift", snippet + "\n")
                res = _run_sources(root, "codesign-packaging")
                self.assertEqual(res.returncode, 65, f"expected fail for: {snippet}")

    def test_no_apt_or_dpkg_in_shipped_swift(self):
        with tempfile.TemporaryDirectory(prefix="apelin-lint-apt-") as td:
            root = Path(td)
            _write(root / "Apelind/Good.swift", """
// Never call apt, apt-get, or dpkg directly.
let db = "/var/lib/dpkg"
let packager = "dpkg-deb"
""")
            self.assertEqual(_run_sources(root, "codesign-packaging").returncode, 0)

            for snippet in (
                'run(["apt", "install", "foo"])',
                'run(["apt-get", "update"])',
                'run(["/usr/bin/dpkg", "-i", deb])',
                'let script = "dpkg -i foo.deb"',
                'let script = "apt-get install -y foo"',
            ):
                _write(root / "Apelind/Bad.swift", snippet + "\n")
                res = _run_sources(root, "codesign-packaging")
                self.assertEqual(res.returncode, 65, f"expected fail for: {snippet}")


class BootstrapDataAndKeychainIsolationTests(unittest.TestCase):
    def test_bootstrap_paths_and_libroothide(self):
        with tempfile.TemporaryDirectory(prefix="apelin-lint-boot-") as td:
            root = Path(td)
            _write(root / "Shared/RoothideRoot.swift", 'let p = ".jbroot-"\n')
            _write(root / "Packages/ApelinToolchain/Sources/TC/Good.swift", "// /var/jb and .jbroot in comment only\nlet x = 1\n")
            self.assertEqual(_run_sources(root, "bootstrap-isolation").returncode, 0)

            for rel, snippet in (
                ("Packages/ApelinToolchain/Sources/TC/Bad.swift", 'let root = "/var/jb"\n'),
                ("Apelin/Bad.swift", 'let link = ".jbroot"\n'),
                ("Apelind/Bad.swift", 'dlopen("/usr/lib/libroothide.dylib", RTLD_NOW)\n'),
            ):
                f = _write(root / rel, snippet)
                res = _run_sources(root, "bootstrap-isolation")
                self.assertEqual(res.returncode, 65, f"expected fail for {rel}: {snippet}")
                f.unlink()

    def test_nshomedirectory_and_kwwk_isolation(self):
        with tempfile.TemporaryDirectory(prefix="apelin-lint-home-") as td:
            root = Path(td)
            _write(root / "Apelin/Service/ApelinService.swift", "let h = NSHomeDirectory()\n")
            _write(root / "Apelin/Good.swift", "// never read ~/.kwwk or .kwwk/skills\nlet ok = true\n")
            self.assertEqual(_run_sources(root, "bootstrap-isolation").returncode, 0)

            bad_home = _write(root / "Apelin/BadHome.swift", "let h = NSHomeDirectory()\n")
            self.assertEqual(_run_sources(root, "bootstrap-isolation").returncode, 65)
            bad_home.unlink()

            for snippet in ('let p = "~/.kwwk/auth.json"\n', 'let p = home + "/.kwwk/device"\n'):
                f = _write(root / "Packages/ApelinAgent/Sources/ApelinAgent/BadKwwk.swift", snippet)
                self.assertEqual(_run_sources(root, "bootstrap-isolation").returncode, 65, snippet)
                f.unlink()


class AppAndUISafetyTests(unittest.TestCase):
    def test_app_ui_rules(self):
        with tempfile.TemporaryDirectory(prefix="apelin-lint-ui-") as td:
            root = Path(td)
            _write(root / "Apelin/main.swift", """
try SceneRestorationReset.removeSavedState(in: lib, bundleIdentifier: id)
UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, NSStringFromClass(AppDelegate.self))
""")
            _write(root / "Apelin/Application/AppJournal.swift", "try Dog.shared.initialization(writableDir: root)\n")
            _write(root / "Apelin/Interface/Components/Presentation/UIViewController+Alert.swift", "let a = UIAlertController(title: t, message: m, preferredStyle: .alert)\n")
            _write(root / "Apelin/Interface/Components/Lists/TableController.swift", "class TableController: UITableViewController {}\n")
            _write(root / "Apelin/Interface/Components/SignInBrowser.swift", "final class SignInBrowser: NSObject {}\n")
            _write(root / "Apelin/Interface/Good.swift", """
final class ProviderLoginController: UIViewController {
    func announce() {
        UIAccessibility.post(notification: .announcement, argument: "Done")
        _ = UIImage(contentsOfFile: "/tmp/icon.png")
    }
}
""")
            _write(root / "Apelin/Interface/GoodCell.swift", """
func field(_ input: UIView, in cell: UITableViewCell) {
    input.snp.makeConstraints { $0.edges.equalTo(cell.contentView.layoutMarginsGuide) }
    cell.contentView.heightAnchor.constraint(greaterThanOrEqualToConstant: 52).isActive = true
}
""")
            _write(root / "Apelin/Interface/GoodScroll.swift", "let contentView = UIView()\ncontentView.snp.makeConstraints { $0.edges.equalToSuperview() }\n")
            self.assertEqual(_run_sources(root, "app-ui-safety").returncode, 0)

            bad_cases = [
                ("Apelin/Application/AppDelegate.swift", "@main\nclass AppDelegate: UIResponder {}\n"),
                ("Apelin/Application/BadDog.swift", "try Dog.shared.initialization()\n"),
                ("Apelin/Interface/BadAlert.swift", "let a = AlertViewController(title: \"Hi\")\n"),
                ("Apelin/Interface/BadTable.swift", "final class BadTable: UITableViewController {}\n"),
                ("Apelin/Interface/BadA11y.swift", "UIAccessibility.post(notification: .layoutChanged, argument: nil)\n"),
                ("Apelin/Interface/BadSignIn.swift", "final class AccountSignInViewController: UIViewController {}\n"),
                ("Apelin/Interface/BadSignInSub.swift", "final class OAuthSignInController: LoginPageController {}\n"),
                ("Apelin/Interface/BadImg.swift", 'let i = UIImage(named: "Icon", in: bundle, compatibleWith: nil)\n'),
                ("Apelin/Interface/BadDot.swift", 'let text = "Ready \u00b7 Now"\n'),
                ("Apelin/Interface/BadCell.swift", "cell.contentView.snp.makeConstraints { $0.height.greaterThanOrEqualTo(52) }\n"),
                ("Apelin/Interface/BadOwnCell.swift", "final class C: UITableViewCell { func f() { contentView.snp.remakeConstraints { _ in } } }\n"),
            ]
            for rel, code in bad_cases:
                f = _write(root / rel, code)
                res = _run_sources(root, "app-ui-safety")
                self.assertEqual(res.returncode, 65, f"expected fail for {rel}: {code!r}")
                f.unlink()

            _write(root / "Apelin/main.swift", "UIApplicationMain(CommandLine.argc, CommandLine.unsafeArgv, nil, nil)\n")
            self.assertEqual(_run_sources(root, "app-ui-safety").returncode, 65)


class PersistedReadTests(unittest.TestCase):
    def test_silent_loss_of_saved_entries_is_rejected(self):
        guarded = """
func load() -> [Entry] {
    guard let data = try? Data(contentsOf: file),
          let saved = try? JSONDecoder().decode([Saved].self, from: data)
    else { return [] }
    return saved.compactMap(\\.entry)
}
"""
        silent = """
struct Saved: Decodable {
    let entry: Entry?
    init(from decoder: Decoder) { entry = try? Entry(from: decoder) }
}
"""
        preserved = """
func load() -> [Entry] {
    guard let data = try? Data(contentsOf: file) else { return [] }
    do { list = try JSONDecoder().decode(PreservedList<Entry>.self, from: data) } catch { UnreadableFile.setAside(file) }
    return list.items
}
init(from decoder: Decoder) throws { self = try .raw(decoder.singleValueContainer().decode(JSONValue.self)) }
"""
        explained = guarded.replace("    guard let data", "    // persisted-read: never written back\n    guard let data")
        for text, expected in ((guarded, 65), (silent, 65), (preserved, 0), (explained, 0)):
            with tempfile.TemporaryDirectory(prefix="apelin-lint-persisted-") as td:
                _write(Path(td) / "Apelin/Store.swift", text)
                self.assertEqual(_run_sources(Path(td), "persisted-reads").returncode, expected, text)


class SleepCancellationTests(unittest.TestCase):
    def test_sleep_cancellation_discipline(self):
        with tempfile.TemporaryDirectory(prefix="apelin-lint-sleep-") as td:
            root = Path(td)
            _write(root / "Apelin/Good.swift", """
func good() {
    Task {
        try? await Task.sleep(for: .seconds(1))
        guard !Task.isCancelled else { return }
        finish()
    }
    Task {
        while !Task.isCancelled {
            do { try await work() }
            catch { try? await Task.sleep(for: .seconds(2)) }
        }
    }
    Task {
        do { try await Task.sleep(for: .seconds(3)) } catch { return }
        timeout()
    }
    Task.detached {
        // sleep-cancellation: intentional exit drain delay
        try? await Task.sleep(nanoseconds: 500_000_000)
        exitProcess()
    }
}
""")
            self.assertEqual(_run_sources(root, "sleep-cancellation").returncode, 0)

            for snippet in (
                "Task {\n    try? await Task.sleep(for: .seconds(5))\n    reader.cancel()\n}\n",
                "while !Task.isCancelled {\n    try? await Task.sleep(for: .seconds(1))\n    fireSideEffect()\n}\n",
                "while true {\n    try? await Task.sleep(for: .seconds(1))\n}\n",
            ):
                f = _write(root / "Apelind/BadWatchdog.swift", snippet)
                res = _run_sources(root, "sleep-cancellation")
                self.assertEqual(res.returncode, 65, f"expected fail for:\n{snippet}")
                f.unlink()


class StringsMiddleDotTests(unittest.TestCase):
    def _make_catalog(self, key: str, value: str) -> dict:
        return {
            "sourceLanguage": "en",
            "version": "1.0",
            "strings": {
                key: {
                    "extractionState": "manual",
                    "localizations": {
                        lang: {"stringUnit": {"state": "translated", "value": value}}
                        for lang in check_strings.LANGUAGES
                    },
                }
            },
        }

    def test_middle_dot_rejected_in_xcstrings_and_infoplist(self):
        with tempfile.TemporaryDirectory(prefix="apelin-lint-str-") as td:
            d = Path(td)
            cat = _write(d / "Localizable.xcstrings", json.dumps(self._make_catalog("Hello, world", "Hello, world")))
            for lang in ("en", *check_strings.LANGUAGES):
                _write(d / f"{lang}.lproj/InfoPlist.strings", '"CFBundleDisplayName" = "Apelin";\n')
            rc, _, err = _call_captured(check_strings.cmd_check, [str(d)])
            self.assertEqual(rc, 0, err)

            _write(cat, json.dumps(self._make_catalog("A \u00b7 B", "A, B")))
            rc, _, err = _call_captured(check_strings.cmd_check, [str(d)])
            self.assertEqual(rc, 65)
            self.assertIn("U+00B7", err)

            _write(cat, json.dumps(self._make_catalog("A, B", "A \u00b7 B")))
            rc, _, err = _call_captured(check_strings.cmd_check, [str(d)])
            self.assertEqual(rc, 65)
            self.assertIn("U+00B7", err)

            _write(cat, json.dumps(self._make_catalog("A, B", "A, B")))
            _write(d / "en.lproj/InfoPlist.strings", '"CFBundleDisplayName" = "Apelin \u00b7 IDE";\n')
            rc, _, err = _call_captured(check_strings.cmd_check, [str(d)])
            self.assertEqual(rc, 65)
            self.assertIn("U+00B7", err)


class DependencyAndBuildConfigTests(unittest.TestCase):
    def test_swift_nio_version_guard(self):
        self.assertEqual(_run_sources(ROOT, "swift-nio").returncode, 0)
        with tempfile.TemporaryDirectory(prefix="apelin-lint-nio-") as td:
            root = Path(td)
            resolved = root / "Packages/ApelinAgent/Package.resolved"
            _write(root / "Packages/ApelinAgent/Package.swift", "// swift-tools-version: 5.9\n")

            def pin(ver):
                state = {"revision": "a" * 40}
                if ver is not None:
                    state["version"] = ver
                return json.dumps({"version": 2, "pins": [{"identity": "swift-nio", "location": "https://github.com/apple/swift-nio.git", "state": state}]})

            _write(resolved, pin("2.103.0"))
            self.assertEqual(_run_sources(root, "swift-nio").returncode, 0)

            for bad_ver in ("2.104.0", "2.105.1", None):
                _write(resolved, pin(bad_ver))
                res = _run_sources(root, "swift-nio")
                self.assertEqual(res.returncode, 65, f"expected swift-nio {bad_ver!r} to fail")

    def test_makefile_derived_data_guard(self):
        bad = subprocess.run(
            ["make", "-C", str(ROOT), "print-version", "DERIVED_DATA=/tmp/apelin-bad"],
            capture_output=True, text=True,
        )
        self.assertNotEqual(bad.returncode, 0)
        self.assertIn("/private/tmp", bad.stderr)

        good = subprocess.run(
            ["make", "-C", str(ROOT), "print-version", "DERIVED_DATA=/private/tmp/apelin-ok"],
            capture_output=True, text=True,
        )
        self.assertEqual(good.returncode, 0, good.stderr)

    def test_toolchain_forbids_committed_pkg(self):
        with tempfile.TemporaryDirectory(prefix="apelin-lint-pkg-") as td:
            root = Path(td)
            _write(root / "Packages/ApelinToolchain/Sources/Tool.swift", "let x = 1\n")
            self.assertEqual(_run_sources(root, "toolchain-pkg").returncode, 0)

            _write(root / "Packages/ApelinToolchain/Fixtures/CLTools.pkg", "xar")
            self.assertEqual(_run_sources(root, "toolchain-pkg").returncode, 65)


class RunestoneGrammarAndQueryTests(unittest.TestCase):
    def _seed_runestone(self, root: Path, lang_ver: int = 14, query_body: str = '((identifier) @keyword (#eq? @keyword "if"))'):
        _write(
            root / "Packages/Runestone/Sources/TreeSitter/include/tree_sitter/api.h",
            "#define TREE_SITTER_LANGUAGE_VERSION 14\n#define TREE_SITTER_MIN_COMPATIBLE_LANGUAGE_VERSION 13\n",
        )
        _write(root / "Packages/Runestone/Sources/TreeSitter/src/parser.c", "/* runtime parser */\n")
        _write(root / "Packages/Runestone/Sources/TreeSitterDemo/src/parser.c", f"#define LANGUAGE_VERSION {lang_ver}\n")
        _write(
            root / "Packages/Runestone/Sources/RunestoneLanguageSupport/Queries/DemoQueries.swift",
            f'extension RunestoneQueries {{ static let demo = """\n{query_body}\n""" }}\n',
        )

    def test_abi_bounds_and_query_predicates(self):
        self.assertEqual(_run_sources(ROOT, "runestone").returncode, 0)
        with tempfile.TemporaryDirectory(prefix="apelin-lint-rs-") as td:
            root = Path(td)
            self._seed_runestone(root, 14, '((identifier) @keyword (#eq? @keyword "if") (#match? @keyword "^if$") (#set! injection.language "bash"))')
            self.assertEqual(_run_sources(root, "runestone").returncode, 0)

            for bad_ver in (12, 15):
                self._seed_runestone(root, bad_ver)
                self.assertEqual(_run_sources(root, "runestone").returncode, 65, f"expected ABI {bad_ver} to fail")

            for bad_query in (
                '((identifier) @keyword (#any-of? @keyword "a" "b"))',
                '((identifier) @field (#has-ancestor? @field struct_specifier))',
                '((identifier) @fn (#is-not? local))',
                "; inherits: c\n(identifier) @variable",
            ):
                self._seed_runestone(root, 14, bad_query)
                self.assertEqual(_run_sources(root, "runestone").returncode, 65, f"expected query to fail: {bad_query}")


class VendoredLicenseAndTemplateSPDXTests(unittest.TestCase):
    def test_vendored_license_parity(self):
        self.assertEqual(_run_sources(ROOT, "vendored-licenses").returncode, 0)
        with tempfile.TemporaryDirectory(prefix="apelin-lint-lic-") as td:
            root = Path(td)
            mit = "MIT License\nCopyright Test\n"
            _write(root / "Licenses/Demo/LICENSE", mit)
            _write(root / "Apelind/Vendor/Demo/LICENSE", mit)
            _write(root / "Packages/ApelinFormats/Sources/ApelinCodeSign/LICENSE", mit)
            _write(root / "Packages/ApelinDiagnostics/Sources/ApelinCrash/LICENSE", mit)
            self.assertEqual(_run_sources(root, "vendored-licenses").returncode, 0)

            _write(root / "Packages/ApelinFormats/Sources/ApelinCodeSign/LICENSE", "Different text\n")
            self.assertEqual(_run_sources(root, "vendored-licenses").returncode, 65)

            (root / "Packages/ApelinFormats/Sources/ApelinCodeSign/LICENSE").unlink()
            self.assertEqual(_run_sources(root, "vendored-licenses").returncode, 65)

    def test_spdx_mit_header_in_templates(self):
        for ext in sorted((ROOT / "Extensions/Development").iterdir()):
            if ext.is_dir() and (ext / "manifest.json").is_file():
                self.assertEqual(check_templates.check_spdx_headers(ext), [], f"unexpected SPDX errors in {ext.name}")

        with tempfile.TemporaryDirectory(prefix="apelin-lint-spdx-") as td:
            ext = Path(td) / "ext"
            _write(ext / "templates/t/Sources/main.swift", "// SPDX-License-Identifier: MIT\nimport Foundation\n")
            _write(ext / "support/stub/lib.tbd", "# SPDX-License-Identifier: MIT\n--- !tapi-tbd\n")
            self.assertEqual(check_templates.check_spdx_headers(ext), [])

            _write(ext / "templates/t/Sources/bad.m", "// No license\n#import <Foundation/Foundation.h>\n")
            errs = check_templates.check_spdx_headers(ext)
            self.assertEqual(len(errs), 1)
            self.assertIn("SPDX-License-Identifier: MIT", errs[0])


class ReleaseNotesGateTests(unittest.TestCase):
    def test_release_notes_validation_and_workflow_gate(self):
        self.assertEqual(_run_sources(ROOT, "release-notes").returncode, 0)
        with tempfile.TemporaryDirectory(prefix="apelin-lint-rel-") as td:
            root = Path(td)
            good_note = (
                "Apelin 1.0.0 fixes an issue.\n\n"
                "- Resolved a startup crash.\n\n"
                "Choose iphoneos-arm64e for RootHide or iphoneos-arm64 for rootless, and verify against SHA256SUMS.\n"
            )
            good_wf = (
                "name: Release\n"
                "jobs:\n"
                "  publish:\n"
                "    steps:\n"
                "      - run: |\n"
                '          notes_src="Documents/Releases/$version.md"\n'
                '          if [ ! -f "$notes_src" ]; then exit 1; fi\n'
            )
            _write(root / "Documents/Releases/1.0.0.md", good_note)
            _write(root / ".github/workflows/release.yml", good_wf)
            self.assertEqual(_run_sources(root, "release-notes").returncode, 0)

            for bad_note in (
                good_note.replace("SHA256SUMS", "checksums"),
                good_note.replace("iphoneos-arm64e", "roothide"),
                good_note + "\nhttps://github.com/owngoal-dev/Apelin/compare/v0.9.0...v1.0.0\n",
                good_note + "\nCommit: " + "a1b2c3d4" * 5 + "\n",
                good_note + "\nToken: ghp_" + "A1b2C3d4E5" * 3 + "\n",
                good_note + "\nPath: /Users/someone/dev/Apelin\n",
                good_note + "\nContact: leak@example.com\n",
            ):
                _write(root / "Documents/Releases/1.0.0.md", bad_note)
                self.assertEqual(_run_sources(root, "release-notes").returncode, 65, f"expected fail for note:\n{bad_note}")

            _write(root / "Documents/Releases/1.0.0.md", good_note)
            _write(root / ".github/workflows/release.yml", good_wf + "cat > notes <<NOTES\nfallback\nNOTES\n")
            self.assertEqual(_run_sources(root, "release-notes").returncode, 65)


if __name__ == "__main__":
    unittest.main()
