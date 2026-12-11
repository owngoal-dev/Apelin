import ApelinProtocol
import SPIndicator
import UIKit

/// Settings ▸ Agent ▸ Device Passcode: saved in apelin-diagnostics' keychain only after a lock/unlock test passes.
final class DevicePasscodeController: FormTableController {
    private enum Status: Equatable {
        case checking, testing, saved, notSaved, notNeeded, unavailable

        var title: String {
            switch self {
            case .checking: String(localized: "Checking…")
            case .testing: String(localized: "Testing…")
            case .saved: String(localized: "Saved")
            case .notSaved: String(localized: "Not Saved")
            case .notNeeded: String(localized: "Not Needed")
            case .unavailable: String(localized: "Unavailable")
            }
        }
    }

    private enum LoadState { case loading, loaded(DevicePasscodeState), failed(Error) }

    private var loadState: LoadState = .loading
    @objc private dynamic var isTesting = false
    private var loader: Task<Void, Never>?
    @objc private dynamic var activation: NSObjectProtocol?
    private var pendingActive: (() -> Void)?

    private lazy var passcodeField = UITextField.formField(
        placeholder: String(localized: "Enter device passcode"), accessibilityLabel: String(localized: "Device Passcode"),
        secure: true, returnKey: .go,
        onChange: { [weak self] in self?.updateRows() }, onReturn: { [weak self] in self?.confirmTest() },
    )
    @objc private dynamic lazy var fieldCell = UITableViewCell.formField(passcodeField)

    deinit {
        loader?.cancel()
        activation.map(NotificationCenter.default.removeObserver)
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Device Passcode")
        tableView.keyboardDismissMode = .interactive
        tableView.rowHeight = UITableView.automaticDimension
        tableView.estimatedRowHeight = 52
        updateRows()
        activation = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.becameActive() }
        }
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        refreshState()
    }

    @objc private dynamic func becameActive() {
        let action = pendingActive
        pendingActive = nil
        action?()
        if viewIfLoaded?.window != nil, !isTesting {
            refreshState()
        }
    }

    @objc private dynamic func refreshState() {
        loader?.cancel()
        formDataSource.beginLoad()
        loader = Task { [weak self] in
            do {
                let answer = try await ApelinService.app.devicePasscodeState()
                guard !Task.isCancelled, let self else { return }
                loadState = .loaded(answer)
            } catch {
                guard !Task.isCancelled, let self else { return }
                loadState = .failed(error)
            }
            self?.updateRows()
        }
    }

    private var status: Status {
        if isTesting {
            return .testing
        }
        switch loadState {
        case .loading: return .checking
        case .failed: return .unavailable
        case let .loaded(state):
            if state.saved {
                return .saved
            }
            return switch state.device {
            case .noPasscode: .notNeeded
            case .icliOutdated: .unavailable
            case .passcode, .unknown: .notSaved
            }
        }
    }

    @objc private dynamic var canTest: Bool {
        !isTesting && DevicePasscode.problem(passcodeField.text ?? "") == nil
    }

    @objc private dynamic func updateRows() {
        passcodeField.isEnabled = !isTesting
        let current = status
        let statusFooter: String? = switch current {
        case .notNeeded: String(localized: "This device has no passcode, so the agent can unlock it without one.")
        case .unavailable:
            if case let .loaded(state) = loadState, state.device == .icliOutdated {
                String(localized: "Unlocking with a passcode requires icli 0.11.0 or later. Update icli using your preferred package manager.")
            } else if case let .failed(error) = loadState {
                error.readableMessage
            } else {
                nil
            }
        default:
            String(localized: "With a saved passcode, the agent can wake the screen, unlock this device and go to the Home Screen during testing. The passcode stays in this device’s keychain, and the agent never sees it.")
        }
        var sections = [FormSection("status", footer: statusFooter, rows: [.value("status", title: String(localized: "Status"), detail: current.title)])]
        switch current {
        case .saved:
            sections.append(FormSection(
                "saved", footer: String(localized: "If you change this device’s passcode, remove the saved passcode here and save the new one."),
                rows: [.action("remove", title: String(localized: "Remove Passcode"), destructive: true, enabled: !isTesting) { [weak self] in self?.confirmRemoval() }],
            ))
        case .notSaved, .testing:
            sections.append(FormSection(
                "entry", footer: String(localized: "To test the passcode before saving, Apelin locks the screen and tries this passcode only once to unlock it. A wrong passcode counts as one failed passcode attempt on this device."),
                rows: [
                    .view("field", cell: fieldCell) { [weak self] in self?.passcodeField.becomeFirstResponder() },
                    .action("test", title: String(localized: "Test and Save"), enabled: canTest) { [weak self] in self?.confirmTest() },
                ],
            ))
        case .checking, .notNeeded, .unavailable: break
        }
        apply(sections)
    }

    @objc private dynamic func confirmTest() {
        guard canTest else { return }
        let passcode = passcodeField.text ?? ""
        view.endEditing(true)
        presentConfirmation(
            title: "Test Device Passcode?",
            message: "Apelin will lock the screen and unlock it with this passcode. Don’t use the device until it unlocks. A wrong passcode counts as one failed attempt.",
            confirmTitle: "Lock and Test",
        ) { [weak self] in self?.startTest(passcode) }
    }

    @objc private dynamic func startTest(_ passcode: String) {
        passcodeField.text = ""
        isTesting = true
        updateRows()
        Task { [weak self] in
            let answer: Result<DevicePasscodeSaveResponse, Error>
            do { answer = try await .success(ApelinService.app.devicePasscodeSave(DevicePasscodeSaveRequest(passcode: passcode))) } catch { answer = .failure(error) }
            guard let self else { return }
            let finish: () -> Void = { [weak self] in self?.finishTest(answer) }
            if UIApplication.shared.applicationState == .active {
                finish()
            } else {
                pendingActive = finish
            }
        }
    }

    private func finishTest(_ answer: Result<DevicePasscodeSaveResponse, Error>) {
        isTesting = false
        switch answer {
        case let .success(response):
            loadState = .loaded(response.state)
            updateRows()
            report(response.outcome)
        case let .failure(error):
            updateRows()
            Task { [weak self] in await self?.reportLost(error) }
        }
    }

    private func report(_ outcome: DevicePasscodeTestOutcome) {
        switch outcome {
        case .saved: SPIndicator.present(title: String(localized: "Passcode Saved"), preset: .done, haptic: .success)
        case .noPasscode: presentNotice(title: "No Passcode Needed", message: "This device has no passcode, so the agent can unlock it without one.")
        case .rejected: presentNotice(title: "Passcode Not Saved", message: "This passcode didn’t unlock the device and counted as one failed attempt. Check the passcode and try again.")
        case .refused: presentNotice(title: "Passcode Not Tested", message: "This device has a failed passcode attempt on record, so Apelin didn’t try the passcode. Unlock the device with its passcode, then try again.")
        case .didNotLock: presentNotice(title: "Passcode Not Tested", message: "After locking, the device didn’t ask for its passcode in time, so Apelin didn’t try it. Make sure Require Passcode is set to Immediately, then try again.")
        case .icliOutdated: presentNotice(title: "Update icli", message: "Unlocking with a passcode requires icli 0.11.0 or later. Update icli using your preferred package manager.")
        case .failed: presentNotice(title: "Passcode Not Saved", message: "The unlock test didn’t finish, so the passcode wasn’t saved. Try again.")
        }
    }

    private func reportLost(_ error: Error) async {
        if let refusal = error as? ApelinError, refusal.code == .badRequest {
            presentNotice(title: "Passcode Not Saved", message: refusal.message)
            return
        }
        do {
            let answer = try await ApelinService.app.devicePasscodeState()
            loadState = .loaded(answer)
            updateRows()
            report(answer.saved ? .saved : .failed)
        } catch {
            loadState = .failed(error)
            updateRows()
            report(.failed)
        }
    }

    @objc private dynamic func confirmRemoval() {
        presentConfirmation(
            title: "Remove Device Passcode?", message: "The agent will no longer be able to unlock this device.",
            confirmTitle: "Remove", destructive: true,
        ) { [weak self] in
            Task { [weak self] in
                do {
                    try await ApelinService.app.devicePasscodeRemove()
                    SPIndicator.present(title: String(localized: "Removed"), preset: .done, haptic: .success)
                } catch { self?.presentNotice(title: "Unable to Remove Passcode", message: error.readableMessage) }
                self?.refreshState()
            }
        }
    }
}
