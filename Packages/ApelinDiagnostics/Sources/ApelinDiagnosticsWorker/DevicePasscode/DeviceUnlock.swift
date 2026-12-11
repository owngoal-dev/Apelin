import ApelinCore
import ApelinProtocol
import Foundation

/// Serialized device-passcode testing and unlocking with a strict max-1-failure invariant:
/// nothing is attempted unless the keybag reads 0 failed attempts, no backoff, and no block;
/// saved passcodes are marked `attempting` before each unlock and dropped unless proven unlocked or untried.
struct DeviceUnlock: Sendable {
    struct UnlockAnswer: Sendable, Equatable {
        var state: LockState
        var path: DeviceUnlockPath
    }

    let diagnostics: Diagnostics
    let keybag: any PasscodeKeybag
    let store: any DevicePasscodeStore
    let serial: PthreadLock
    var lockWait: TimeInterval = 15
    var pollInterval: TimeInterval = 0.5
    var settle: TimeInterval = 1.5

    init(diagnostics: Diagnostics, keybag: any PasscodeKeybag, store: any DevicePasscodeStore, serial: PthreadLock = PthreadLock()) {
        self.diagnostics = diagnostics
        self.keybag = keybag
        self.store = store
        self.serial = serial
    }

    func state() throws -> DevicePasscodeState {
        try serial.withLock {
            try DevicePasscodeState(saved: usablePasscode() != nil, device: device())
        }
    }

    func remove() throws {
        try serial.withLock { try store.remove() }
    }

    func saveAndTest(_ passcode: String) throws -> DevicePasscodeSaveResponse {
        if let problem = DevicePasscode.problem(passcode) {
            throw ApelinError(.badRequest, "The passcode cannot be tested: \(problem).")
        }
        return try serial.withLock {
            let outcome = test(passcode)
            let failures = outcome.outcome == .rejected ? (try? keybag.status())?.failedAttempts : nil
            return try DevicePasscodeSaveResponse(
                outcome: outcome.outcome,
                failedAttempts: failures,
                detail: outcome.detail,
                state: DevicePasscodeState(saved: usablePasscode() != nil, device: device()),
            )
        }
    }

    private func test(_ passcode: String) -> (outcome: DevicePasscodeTestOutcome, detail: String) {
        let before: KeybagStatus
        do {
            before = try keybag.status()
        } catch let failure as KeybagFailure {
            return failure == .outdated ? (.icliOutdated, failure.detail) : (.failed, failure.detail)
        } catch {
            return (.failed, "\(error)")
        }
        if before.hasNoPasscode {
            return (.noPasscode, "the device has no passcode")
        }
        guard before.lockState == 0 else {
            return (.failed, "the device's keybag is locked; the test starts from an unlocked device")
        }
        if let refusal = before.refusal {
            return (.refused, refusal)
        }
        // User just entered this passcode on an unlocked device with 0 device failures; safe to clear stale icli ledger.
        if before.ledgerFailures > 0 {
            do { try keybag.forgetRejected() } catch { return (.failed, "\(error)") }
        }
        do {
            try diagnostics.pressLock()
        } catch {
            return (.failed, "the device could not be locked: \(error)")
        }
        guard let locked = waitForKeybagLock() else {
            _ = try? diagnostics.wake()
            _ = try? diagnostics.passLockScreen(settle: settle)
            return (.didNotLock, "the device's keybag did not lock within \(Int(lockWait)) s of the side button")
        }
        if let refusal = locked.refusal {
            _ = try? diagnostics.wake()
            return (.refused, refusal)
        }

        let answer = keybag.unlock(passcode: passcode)
        switch answer.outcome {
        case .unlocked(attempted: true):
            do {
                try store.write(SavedPasscode(passcode: passcode, stage: .verified))
            } catch {
                _ = try? diagnostics.passLockScreen(settle: settle)
                return (.failed, "the passcode unlocked the device, but it could not be saved: \(error)")
            }
            _ = try? diagnostics.wake()
            _ = try? diagnostics.passLockScreen(settle: settle)
            return (.saved, answer.detail)
        case .unlocked(attempted: false):
            _ = try? diagnostics.wake()
            _ = try? diagnostics.passLockScreen(settle: settle)
            return (.didNotLock, "the device unlocked before the passcode was tried: \(answer.detail)")
        case .refused:
            _ = try? diagnostics.wake()
            return (.refused, answer.detail)
        case .rejected, .rejectedBefore:
            _ = try? diagnostics.wake()
            return (.rejected, answer.detail)
        case .unknown:
            _ = try? diagnostics.wake()
            return (.failed, answer.detail)
        }
    }

    private func waitForKeybagLock() -> KeybagStatus? {
        let deadline = Date().addingTimeInterval(lockWait)
        repeat {
            Thread.sleep(forTimeInterval: pollInterval)
            if let status = try? keybag.status(), !status.keybagUnlocked {
                return status
            }
        } while Date() < deadline
        return nil
    }

    func unlock() throws -> LockState {
        try unlockReporting().state
    }

    func unlockReporting() throws -> UnlockAnswer {
        try serial.withLock {
            let lock = diagnostics.lockState()
            guard lock.locked else {
                return lock.screenOff
                    ? try UnlockAnswer(state: diagnostics.wake(), path: .wake)
                    : UnlockAnswer(state: lock, path: .nothing)
            }
            let status: KeybagStatus
            do {
                status = try keybag.status()
            } catch let failure as KeybagFailure {
                throw ApelinError(.unavailable, "The device could not be unlocked: \(failure.detail).")
            }
            let path: DeviceUnlockPath = status.keybagUnlocked ? .lockScreen : .passcode
            if !status.keybagUnlocked {
                try unlockKeybag(status)
            }
            try diagnostics.wake()
            let left = try diagnostics.passLockScreen(settle: settle)
            guard !left.locked else { return UnlockAnswer(state: left, path: path) }
            // Dismissing the Lock Screen is an app switch; a Home press during it is dropped on iOS 27.
            _ = diagnostics.settledForegroundApp()
            try diagnostics.pressHome()
            return UnlockAnswer(state: diagnostics.lockState(), path: path)
        }
    }

    private func unlockKeybag(_ status: KeybagStatus) throws {
        guard let saved = try usablePasscode() else {
            throw ApelinError(.conflict, "The device is locked, and no tested passcode is saved in Apelin's Settings, so nothing was tried. Ask the user to unlock the device.", reason: .devicePasscodeNotSaved)
        }
        if let refusal = status.refusal {
            throw ApelinError(.conflict, "Nothing was tried: \(refusal). Ask the user to unlock the device.", reason: .devicePasscodeRefused)
        }
        if status.ledgerFailures > 0 {
            throw ApelinError(.conflict, "Nothing was tried: icli has a rejected passcode on record. Ask the user to unlock the device, and to save and test the passcode again in Apelin's Settings, which clears that record.", reason: .devicePasscodeRefused)
        }
        try store.write(SavedPasscode(passcode: saved.passcode, stage: .attempting))
        let answer = keybag.unlock(passcode: saved.passcode)
        switch answer.outcome {
        case .unlocked:
            clearMark(saved)
        case .refused:
            clearMark(saved)
            throw ApelinError(.conflict, "Nothing was tried: \(Self.clause(answer.detail)). Ask the user to unlock the device.", reason: .devicePasscodeRefused)
        case .rejected, .rejectedBefore, .unknown:
            try? store.remove()
            throw ApelinError(.denied, "The saved passcode did not unlock the device (\(Self.clause(answer.detail))), so Apelin removed it and will not try it again. Ask the user to unlock the device, and to save and test the passcode again in Settings if it changed.", reason: .devicePasscodeRejected)
        }
    }

    /// Clears our own `attempting` mark only if another worker has not already removed/replaced it.
    private func clearMark(_ saved: SavedPasscode) {
        guard (try? store.read()) == SavedPasscode(passcode: saved.passcode, stage: .attempting) else { return }
        try? store.write(SavedPasscode(passcode: saved.passcode, stage: .verified))
    }

    private static func clause(_ detail: String) -> String {
        let trimmed = detail.trimmingCharacters(in: .whitespacesAndNewlines)
        let clause = trimmed.hasSuffix(".") ? String(trimmed.dropLast()) : trimmed
        return clause.isEmpty ? "icli gave no reason" : clause
    }

    private func usablePasscode() throws -> SavedPasscode? {
        guard let saved = try store.read() else { return nil }
        guard saved.stage == .verified else { try? store.remove(); return nil }
        return saved
    }

    private func device() -> DevicePasscodeDevice {
        do {
            return try keybag.status().hasNoPasscode ? .noPasscode : .passcode
        } catch KeybagFailure.outdated {
            return .icliOutdated
        } catch {
            return .unknown
        }
    }
}
