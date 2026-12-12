import ApelinCore
import ApelinDiagnosticsCore
@testable import ApelinDiagnosticsWorker
import ApelinProtocol
import Foundation
import XCTest

private final class LockScreenIcli: IcliSurface, @unchecked Sendable {
    let lock = NSLock()
    var locked = false, screenOff = false, uiUnlocks = true
    var presses: [String] = [], events: [String] = []
    var swipes = 0

    func swipe(x1 _: Double, y1 _: Double, x2 _: Double, y2 _: Double, seconds _: Double) throws -> [String: Any] {
        lock.withLock {
            swipes += 1; if uiUnlocks, !screenOff {
                locked = false
            }
        }
        return [:]
    }

    func typeText(_: String, delayMS _: Double) throws -> [String: Any] {
        XCTFail("nothing types while unlocking"); return [:]
    }

    func pressButton(_ name: String) throws -> [String: Any] {
        lock.withLock {
            presses.append(name); events.append(name)
            switch name {
            case "power": locked = true; screenOff = true
            case "wake": screenOff = false
            case "home" where !screenOff && uiUnlocks: locked = false
            default: break
            }
            return ["button": name, "locked": locked, "screen_off": screenOff]
        }
    }

    func frontmostApp() -> [String: Any] {
        lock.withLock { events.append("front") }
        return ["bundle_id": "wiki.qaq.apelin", "verified": false, "source": "springboard_query"]
    }

    func lockState() -> [String: Any] {
        lock.withLock { ["locked": locked, "screen_off": screenOff] }
    }

    func screenInfo() -> [String: Any] {
        ["width": 430, "height": 932]
    }
}

private final class FakeKeybag: PasscodeKeybag, @unchecked Sendable {
    let lock = NSLock()
    let screen: LockScreenIcli
    var devicePasscode: String? = "1472"
    var failedAttempts: Int? = 0
    var ledger: [String] = []
    var backoff = 0
    var outdated = false, keybagLocks = true, keybagLocked = false
    var forcedAnswer: UnlockAnswer?
    var duringAttempt: (() -> Void)?
    var attempts: [String] = []
    var forgets = 0, statusReads = 0

    init(screen: LockScreenIcli) {
        self.screen = screen
    }

    private var lockStateValue: Int {
        guard devicePasscode != nil else { return 3 }
        if keybagLocks, screen.lockState()["locked"] as? Bool == true, !keybagLocked {
            keybagLocked = true
        }
        return keybagLocked ? 2 : 0
    }

    func status() throws -> KeybagStatus {
        try lock.withLock {
            statusReads += 1
            if outdated {
                throw KeybagFailure.outdated
            }
            return KeybagStatus(lockState: lockStateValue, failedAttempts: failedAttempts, backoffSeconds: backoff, ledgerFailures: ledger.count)
        }
    }

    func unlock(passcode: String) -> UnlockAnswer {
        lock.withLock {
            attempts.append(passcode)
            duringAttempt?()
            if let forcedAnswer {
                return forcedAnswer
            }
            if lockStateValue != 2 {
                return UnlockAnswer(outcome: .unlocked(attempted: false), detail: "already unlocked")
            }
            if ledger.contains(passcode) {
                return UnlockAnswer(outcome: .rejectedBefore, detail: "rejected before")
            }
            if max(ledger.count, failedAttempts ?? 0) >= DevicePasscode.maximumFailures || backoff > 0 {
                return UnlockAnswer(outcome: .refused, detail: "limit reached")
            }
            if passcode == devicePasscode {
                (keybagLocked, failedAttempts, ledger) = (false, 0, [])
                return UnlockAnswer(outcome: .unlocked(attempted: true), detail: "The keybag is unlocked.")
            }
            failedAttempts = (failedAttempts ?? 0) + 1
            ledger.append(passcode)
            return UnlockAnswer(outcome: .rejected, detail: "The keybag rejected the passcode.")
        }
    }

    func forgetRejected() throws {
        lock.withLock { forgets += 1; ledger = [] }
    }

    func personUnlocks() {
        lock.withLock { keybagLocked = false; failedAttempts = 0 }
        screen.lock.withLock { screen.locked = false; screen.screenOff = false }
    }
}

private final class MemoryPasscodeStore: DevicePasscodeStore, @unchecked Sendable {
    let lock = NSLock()
    var saved: SavedPasscode?
    var failWrites = false
    var failAfterMarking = false
    var writes: [SavedPasscode.Stage] = []

    func read() throws -> SavedPasscode? {
        lock.withLock { saved }
    }

    func remove() throws {
        lock.withLock { saved = nil }
    }

    func write(_ saved: SavedPasscode) throws {
        try lock.withLock {
            if failWrites {
                throw ApelinError(.unavailable, "the keychain is locked")
            }
            writes.append(saved.stage)
            self.saved = saved
            if failAfterMarking, saved.stage == .attempting {
                failWrites = true
            }
        }
    }
}

final class DeviceUnlockTests: XCTestCase {
    private var screen: LockScreenIcli!
    private var keybag: FakeKeybag!
    private var store: MemoryPasscodeStore!
    private var unlocker: DeviceUnlock!

    override func setUp() {
        screen = LockScreenIcli()
        keybag = FakeKeybag(screen: screen)
        store = MemoryPasscodeStore()
        var diagnostics = Diagnostics(icli: screen)
        diagnostics.settleTimeout = 0.05; diagnostics.settleInterval = 0.01
        unlocker = DeviceUnlock(diagnostics: diagnostics, keybag: keybag, store: store)
        unlocker.lockWait = 0.15; unlocker.pollInterval = 0.01; unlocker.settle = 0.05
    }

    private func lockDevice() {
        screen.lock.withLock { screen.locked = true; screen.screenOff = true }
        _ = try? keybag.status()
    }

    private func expectError(_ reason: ApelinError.Reason, _ code: ApelinError.Code, file: StaticString = #filePath, line: UInt = #line, _ body: () throws -> Void) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            let e = error as? ApelinError
            XCTAssertEqual(e?.code, code, file: file, line: line)
            XCTAssertEqual(e?.reason, reason, "\(String(describing: e))", file: file, line: line)
        }
    }

    func testSaveAndTestSuccessRejectionLedgerResetAndState() throws {
        XCTAssertEqual(try unlocker.state(), DevicePasscodeState(saved: false, device: .passcode))
        let ok = try unlocker.saveAndTest("1472")
        XCTAssertTrue((ok.outcome, ok.state.saved, screen.presses.first, screen.locked) == (.saved, true, "power", false))
        XCTAssertEqual(store.saved, SavedPasscode(passcode: "1472", stage: .verified))

        // Wrong passcode costs 1 attempt, preserves prior saved passcode, and refuses re-test while locked.
        let wrong = try unlocker.saveAndTest("9999")
        XCTAssertTrue((wrong.outcome, wrong.failedAttempts, store.saved?.passcode, screen.locked) == (.rejected, 1, "1472", true))
        XCTAssertEqual(try unlocker.saveAndTest("1472").outcome, .failed)

        // Person unlocks -> clears device counter -> next test clears icli ledger and succeeds.
        keybag.personUnlocks()
        XCTAssertEqual(try unlocker.saveAndTest("1472").outcome, .saved)
        XCTAssertEqual(keybag.forgets, 1)

        try unlocker.remove()
        XCTAssertEqual(try unlocker.state().saved, false)
        keybag.outdated = true
        XCTAssertEqual(try unlocker.state().device, .icliOutdated)
    }

    func testSaveAndTestRefusalAndFailureMatrix() throws {
        // Invalid passcodes never touch keybag or screen.
        for bad in ["", "14\n72", "1472\r", "14\u{0}72", String(repeating: "1", count: 129)] {
            XCTAssertThrowsError(try unlocker.saveAndTest(bad)) { XCTAssertEqual(($0 as? ApelinError)?.code, .badRequest) }
        }
        XCTAssertTrue((keybag.statusReads, screen.presses.isEmpty) == (0, true))

        // Pre-lock refusals (failure on record, unreadable count, backoff, no passcode, outdated).
        let preCases: [((FakeKeybag) -> Void, DevicePasscodeTestOutcome)] = [
            ({ $0.failedAttempts = 1 }, .refused),
            ({ $0.failedAttempts = nil }, .refused),
            ({ $0.backoff = 60 }, .refused),
            ({ $0.devicePasscode = nil }, .noPasscode),
            ({ $0.outdated = true }, .icliOutdated),
        ]
        for (configure, expected) in preCases {
            setUp(); configure(keybag)
            XCTAssertEqual(try unlocker.saveAndTest("1472").outcome, expected)
            XCTAssertTrue(keybag.attempts.isEmpty && screen.presses.isEmpty && store.saved == nil)
        }

        // Post-lock edge outcomes (didNotLock, already unlocked, unknown, store write failure).
        setUp(); keybag.keybagLocks = false
        XCTAssertTrue(try (unlocker.saveAndTest("1472").outcome, store.saved == nil, screen.screenOff) == (.didNotLock, true, false))

        setUp(); keybag.forcedAnswer = UnlockAnswer(outcome: .unlocked(attempted: false), detail: "already unlocked")
        XCTAssertTrue(try (unlocker.saveAndTest("1472").outcome, store.saved == nil) == (.didNotLock, true))

        setUp(); keybag.forcedAnswer = UnlockAnswer(outcome: .unknown, detail: "timeout")
        XCTAssertTrue(try (unlocker.saveAndTest("1472").outcome, store.saved == nil) == (.failed, true))

        setUp(); store.failWrites = true
        XCTAssertTrue(try (unlocker.saveAndTest("1472").outcome, store.saved == nil) == (.failed, true))
    }

    func testUnlockSecurityInvariantsAndPaths() throws {
        // Unlocked/dark/no-passcode paths.
        XCTAssertEqual(try unlocker.unlockReporting().path, .nothing)
        screen.screenOff = true
        XCTAssertEqual(try unlocker.unlockReporting().path, .wake)
        keybag.devicePasscode = nil; lockDevice()
        XCTAssertEqual(try unlocker.unlockReporting(), DeviceUnlock.UnlockAnswer(state: LockState(locked: false, screenOff: false), path: .lockScreen))
        XCTAssertTrue(keybag.attempts.isEmpty)

        // Saved passcode unlocks -> settles foreground -> Home, with [.attempting, .verified] stage writes.
        setUp(); _ = try unlocker.saveAndTest("1472")
        screen.presses = []; keybag.attempts = []; lockDevice()
        XCTAssertEqual(try unlocker.unlockReporting(), DeviceUnlock.UnlockAnswer(state: LockState(locked: false, screenOff: false), path: .passcode))
        XCTAssertEqual(Array(screen.events.suffix(2)), ["front", "home"])
        XCTAssertEqual(Array(store.writes.suffix(2)), [.attempting, .verified])

        // Persistent Lock Screen tries Home then 1 swipe, never types, keeps verified passcode.
        lockDevice(); screen.uiUnlocks = false
        XCTAssertTrue(try (unlocker.unlock(), screen.swipes, store.saved?.stage) == (LockState(locked: true, screenOff: false), 1, .verified))

        // Rejection and unknown drop the passcode so repeated presses make at most 1 attempt total.
        setUp(); _ = try unlocker.saveAndTest("1472"); keybag.devicePasscode = "2580"; keybag.attempts = []; lockDevice()
        expectError(.devicePasscodeRejected, .denied) { _ = try unlocker.unlock() }
        expectError(.devicePasscodeNotSaved, .conflict) { _ = try unlocker.unlock() }
        XCTAssertTrue((keybag.attempts, keybag.failedAttempts, store.saved == nil) == (["1472"], 1, true))

        setUp(); _ = try unlocker.saveAndTest("1472"); keybag.attempts = []; lockDevice()
        keybag.forcedAnswer = UnlockAnswer(outcome: .unknown, detail: "timeout")
        expectError(.devicePasscodeRejected, .denied) { _ = try unlocker.unlock() }
        keybag.forcedAnswer = nil
        expectError(.devicePasscodeNotSaved, .conflict) { _ = try unlocker.unlock() }
        XCTAssertEqual(keybag.attempts.count, 1)

        // Crash mid-attempt (left in `.attempting`) drops passcode with zero attempts.
        setUp(); try store.write(SavedPasscode(passcode: "1472", stage: .attempting)); lockDevice()
        expectError(.devicePasscodeNotSaved, .conflict) { _ = try unlocker.unlock() }
        XCTAssertTrue(keybag.attempts.isEmpty && store.saved == nil)

        // Unwritable mark aborts before attempt; failed clear leaves `.attempting` so next unlock refuses.
        setUp(); _ = try unlocker.saveAndTest("1472"); keybag.attempts = []; lockDevice()
        store.failWrites = true
        XCTAssertThrowsError(try unlocker.unlock())
        XCTAssertTrue(keybag.attempts.isEmpty)
        store.failWrites = false; store.failAfterMarking = true
        _ = try unlocker.unlock()
        XCTAssertEqual(store.saved?.stage, .attempting)
        store.failWrites = false; store.failAfterMarking = false; lockDevice(); keybag.attempts = []
        expectError(.devicePasscodeNotSaved, .conflict) { _ = try unlocker.unlock() }
        XCTAssertTrue(keybag.attempts.isEmpty)

        // Existing device failure, ledger failure, or icli refusal keeps saved passcode and never clears ledger.
        setUp(); _ = try unlocker.saveAndTest("1472"); keybag.attempts = []; lockDevice()
        keybag.failedAttempts = 1
        expectError(.devicePasscodeRefused, .conflict) { _ = try unlocker.unlock() }
        keybag.failedAttempts = 0; keybag.ledger = ["0000"]
        expectError(.devicePasscodeRefused, .conflict) { _ = try unlocker.unlock() }
        keybag.ledger = []; keybag.forcedAnswer = UnlockAnswer(outcome: .refused, detail: "backoff")
        expectError(.devicePasscodeRefused, .conflict) { _ = try unlocker.unlock() }
        XCTAssertTrue((keybag.forgets, store.saved?.stage) == (0, .verified))

        // Another worker dropping the passcode mid-attempt wins over clearMark.
        for outcome in [UnlockAnswer.Outcome.unlocked(attempted: false), .refused] {
            setUp(); try store.write(SavedPasscode(passcode: "1472", stage: .verified)); lockDevice()
            let currentStore = try XCTUnwrap(store)
            keybag.duringAttempt = { try? currentStore.remove() }
            keybag.forcedAnswer = UnlockAnswer(outcome: outcome, detail: "")
            _ = try? unlocker.unlock()
            XCTAssertNil(store.saved)
        }

        // Concurrent unlock race attempts at most once.
        setUp(); _ = try unlocker.saveAndTest("1472"); keybag.devicePasscode = "2580"; keybag.attempts = []; lockDevice()
        let shared = try XCTUnwrap(unlocker)
        DispatchQueue.concurrentPerform(iterations: 8) { _ in _ = try? shared.unlock() }
        XCTAssertEqual(keybag.attempts, ["1472"])
    }

    func testUnlockActionThroughWorkerService() async throws {
        keybag.devicePasscode = nil; lockDevice()
        var diagnostics = Diagnostics(icli: screen); diagnostics.settleTimeout = 0.05; diagnostics.settleInterval = 0.01
        var service = DiagnosticsService(diagnostics: diagnostics, host: ApelinService(transport: NoHost()), home: "/nonexistent", installRoot: "/")
        service.deviceUnlock = unlocker
        let left = try await service.uiAction(.init(action: .press(button: "unlock"), refusedBundleIDs: ["wiki.qaq.apelin"]))
        XCTAssertEqual(left, ApelinProtocol.UIActionResponse(locked: false, screenOff: false, unlockedBy: .lockScreen))
        do { _ = try await service.uiAction(.init(targetID: "com.apple.Preferences", action: .press(button: "unlock"))); XCTFail("expected badRequest") } catch let error as ApelinError { XCTAssertEqual(error.code, .badRequest) }
        do { _ = try await service.uiAction(.init(action: .press(button: "bogus"))); XCTFail("expected badRequest") } catch let error as ApelinError { XCTAssertTrue(error.message.contains("unlock")) }
    }
}

final class IcliPasscodeCommandTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("icli-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func command(_ body: String, timeout: TimeInterval = 10) throws -> IcliPasscodeCommand {
        let script = folder.appendingPathComponent("icli")
        try "#!/bin/sh\ndir=$(dirname \"$0\")\nprintf '%s\\n' \"$@\" > \"$dir/argv\"\nIFS= read -r line\nprintf '%s' \"$line\" > \"$dir/input\"\n\(body)\n"
            .write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        return IcliPasscodeCommand(executable: script.path, environment: ["PATH=/usr/bin:/bin"], timeout: timeout, owner: getuid())
    }

    private func read(_ name: String) throws -> String {
        try String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
    }

    func testStdinOnlyStatusesTimeoutStatusForgetAndExecutableSecurity() throws {
        let icli = try command(#"echo '{"result":"unlocked","attempted":true,"hint":"ok"}'; exit 0"#)
        XCTAssertEqual(icli.unlock(passcode: "14 72").outcome, .unlocked(attempted: true))
        XCTAssertEqual(try read("input"), "14 72")
        XCTAssertEqual(try read("argv"), "device\npasscode\nunlock\n--passcode-stdin\n--max-failures\n1\n")

        let cases: [(String, UnlockAnswer.Outcome)] = [
            (#"echo '{"result":"unlocked","attempted":false}'; exit 0"#, .unlocked(attempted: false)),
            (#"echo '{"result":"rejected","attempted":true}'; exit 3"#, .rejected),
            (#"echo '{"result":"rejected_cached","attempted":false}'; exit 4"#, .rejectedBefore),
            (#"echo '{"result":"refused","attempted":false}'; exit 5"#, .refused),
            (#"echo '{"result":"system_error","attempted":true}'; exit 6"#, .unknown),
            (#"echo '{"error":"failed"}'; exit 1"#, .unknown),
            (#"echo '{"result":"unlocked","attempted":true}'; exit 3"#, .unknown),
            (#"echo '{"result":"refused","attempted":true}'; exit 5"#, .unknown),
            (#"echo 'not json'; exit 0"#, .unknown),
            (#"kill -9 $$"#, .unknown),
            ("exit 64", .refused),
        ]
        for (body, expected) in cases {
            XCTAssertEqual(try command(body).unlock(passcode: "1472").outcome, expected, body)
        }

        let start = Date()
        XCTAssertEqual(try command("sleep 20", timeout: 0.5).unlock(passcode: "1472").outcome, .unknown)
        XCTAssertLessThan(Date().timeIntervalSince(start), 10)

        let status = try command(#"echo '{"lock_state":2,"failed_attempts":0,"backoff_seconds":0,"ledger_failures":1,"recovery_countdown":0}'"#).status()
        XCTAssertEqual(status, KeybagStatus(lockState: 2, failedAttempts: 0, ledgerFailures: 1))
        XCTAssertTrue(try (read("argv"), read("input")) == ("device\npasscode\nstatus\n", ""))
        XCTAssertThrowsError(try command("exit 64").status()) { XCTAssertEqual($0 as? KeybagFailure, .outdated) }
        XCTAssertThrowsError(try command("echo '{}'").status())
        let boolCount = try command(#"echo '{"lock_state":2,"failed_attempts":true}'"#).status()
        XCTAssertNil(boolCount.failedAttempts)
        XCTAssertNotNil(boolCount.refusal)

        try command("echo '{}'").forgetRejected()
        XCTAssertEqual(try read("argv"), "device\npasscode\nforget\n--force\n")
        XCTAssertThrowsError(try command("exit 1").forgetRejected())

        // Group-writable, symlink, and missing executable are refused without running.
        let unsafe = try command("echo '{}'")
        try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: unsafe.executable)
        XCTAssertEqual(unsafe.unlock(passcode: "1472").outcome, .refused)
        let link = folder.appendingPathComponent("link")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: unsafe.executable)
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: unsafe.executable)
        XCTAssertEqual(IcliPasscodeCommand(executable: link.path, environment: [], timeout: 5, owner: getuid()).unlock(passcode: "1472").outcome, .refused)
        XCTAssertThrowsError(try IcliPasscodeCommand(executable: folder.appendingPathComponent("none").path, environment: [], timeout: 5, owner: getuid()).status())
    }
}

final class KeychainDevicePasscodeStoreTests: XCTestCase {
    private static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static func stripLineComments(_ source: String) -> String {
        source
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> Substring in
                if let comment = line.range(of: "//") {
                    return line[..<comment.lowerBound]
                }
                return line
            }
            .joined(separator: "\n")
    }

    private static func matches(_ pattern: String, in text: String) throws -> Bool {
        let regex = try NSRegularExpression(pattern: pattern)
        return regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    func testDevicePasscodeStoreQueryAttributesAreNonSynchronizableAndDeviceOnly() throws {
        XCTAssertEqual(KeychainDevicePasscodeStore.service, "wiki.qaq.apelin.device-passcode")
        XCTAssertEqual(KeychainDevicePasscodeStore.accessGroup, "wiki.qaq.apelin.device-passcode")
        XCTAssertEqual(KeychainDevicePasscodeStore.account, "device")

        let sourcesRoot = Self.packageRoot.appendingPathComponent("Sources", isDirectory: true)
        let storeFile = sourcesRoot.appendingPathComponent("ApelinDiagnosticsWorker/DevicePasscode/DevicePasscodeStore.swift")
        let storeCode = try Self.stripLineComments(String(contentsOf: storeFile, encoding: .utf8))

        XCTAssertTrue(try Self.matches(#"kSecClass\s+as\s+String\s*:\s*kSecClassGenericPassword\b"#, in: storeCode))
        XCTAssertTrue(try Self.matches(#"kSecAttrService\s+as\s+String\s*:\s*service\b"#, in: storeCode))
        XCTAssertTrue(try Self.matches(#"kSecAttrAccessGroup\s+as\s+String\s*:\s*accessGroup\b"#, in: storeCode))
        XCTAssertTrue(try Self.matches(#"kSecAttrAccount\s+as\s+String\s*:\s*account\b"#, in: storeCode))
        XCTAssertTrue(
            try Self.matches(#"kSecAttrSynchronizable\s+as\s+String\s*:\s*(?:kCFBooleanFalse(?:\s+as\s+Any)?|false)\b"#, in: storeCode),
            "KeychainDevicePasscodeStore must explicitly set kSecAttrSynchronizable to false",
        )
        XCTAssertFalse(try Self.matches(#"kSecAttrSynchronizable\s+as\s+String\s*:\s*(?:kCFBooleanTrue|true|kSecAttrSynchronizableAny)\b"#, in: storeCode))
        XCTAssertFalse(storeCode.contains("kSecAttrSynchronizableAny"))
        XCTAssertTrue(
            try Self.matches(#"kSecAttrAccessible\s+as\s+String\s*:\s*kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly\b"#, in: storeCode),
            "KeychainDevicePasscodeStore must use AfterFirstUnlockThisDeviceOnly",
        )
        XCTAssertTrue(try Self.matches(#"kSecUseDataProtectionKeychain\s+as\s+String\s*:\s*(?:true|kCFBooleanTrue(?:\s+as\s+Any)?)\b"#, in: storeCode))

        for api in ["SecItemCopyMatching", "SecItemUpdate", "SecItemAdd", "SecItemDelete"] {
            XCTAssertTrue(storeCode.contains(api), "expected \(api) in DevicePasscodeStore.swift")
        }

        // Every Swift source in ApelinDiagnostics that touches SecItem APIs must explicitly disable iCloud sync.
        let enumerator = try XCTUnwrap(FileManager.default.enumerator(at: sourcesRoot, includingPropertiesForKeys: nil))
        var keychainFiles = 0
        for case let file as URL in enumerator where file.pathExtension == "swift" {
            let code = try Self.stripLineComments(String(contentsOf: file, encoding: .utf8))
            guard code.contains("SecItem") else { continue }
            keychainFiles += 1
            XCTAssertTrue(
                try Self.matches(#"kSecAttrSynchronizable\s+as\s+String\s*:\s*(?:kCFBooleanFalse(?:\s+as\s+Any)?|false)\b"#, in: code),
                "\(file.lastPathComponent) calls SecItem without kSecAttrSynchronizable = false",
            )
            XCTAssertFalse(code.contains("kSecAttrSynchronizableAny"), "\(file.lastPathComponent) must not use kSecAttrSynchronizableAny")
        }
        XCTAssertEqual(keychainFiles, 1)
    }
}
