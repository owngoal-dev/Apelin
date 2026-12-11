import ApelinDiagnosticsCore
import Foundation

struct Diagnostics: LiveLogSource, ProcessListSource {
    let icli: any IcliSurface
    var settleTimeout: TimeInterval = 3
    var settleInterval: TimeInterval = 0.25
    var elementTimeout: TimeInterval = 3
    var elementInterval: TimeInterval = 0.3

    // MARK: Logs

    static let refusalProbeSeconds: TimeInterval = 1

    static func icliFilter(_ filter: LogFilter) -> IcliSyslogFilter {
        IcliSyslogFilter(
            process: filter.process,
            subsystem: filter.subsystem,
            messageContains: filter.messageContains,
            level: filter.minimumLevel.rawValue,
        )
    }

    func listen(_ filter: LogFilter, until deadline: Date, deliver: @escaping @Sendable (LogEntry) -> Bool) throws -> LiveLogListener {
        try filter.validateMatchFields()
        let seconds = max(0.1, deadline.timeIntervalSinceNow)
        let listener = LiveLogListener(deadline: deadline, deliver: deliver)
        let heard = Heard()
        let stream = try icli.openSyslogStream(
            filter: Self.icliFilter(filter),
            seconds: seconds,
            handler: { entry in
                guard filter.matches(entry) else { return true }
                heard.matched()
                return listener.offer(entry)
            },
            onEnd: { reason in
                if reason == "interrupted" {
                    heard.interrupted()
                    listener.markDropped()
                }
                listener.finish()
            },
        )
        listener.onEnd { stream.cancel() }
        listener.settle(until: Date().addingTimeInterval(min(Self.refusalProbeSeconds, seconds)))
        if heard.refused {
            throw DiagnosticsError.unavailable("The unified log ended the live stream at once: this process may not read it.")
        }
        return listener
    }

    private final class Heard: @unchecked Sendable {
        private let lock = NSLock()
        @objc private dynamic var anything = false
        @objc private dynamic var cut = false
        @objc dynamic func matched() {
            lock.withLock { anything = true }
        }

        @objc dynamic func interrupted() {
            lock.withLock { cut = true }
        }

        @objc dynamic var refused: Bool {
            lock.withLock { cut && !anything }
        }
    }

    // MARK: Crash reports

    static let crashDirectories = [
        "/var/mobile/Library/Logs/CrashReporter",
        "/var/mobile/Library/Logs/DiagnosticReports",
        "/var/mobile/Library/Logs/CrashReporter/Retired",
    ]
    static let crashReportExtensions = [".ips", ".crash"]
    static let maximumCrashFileBytes = 16 * 1024 * 1024
    static let crashTextRange = 1 ... 4 * 1024 * 1024

    func listCrashReports(_ request: CrashReportListRequest) throws -> [CrashReportReference] {
        guard CrashReportListRequest.limitRange.contains(request.limit) else {
            throw DiagnosticsError.invalidParameter("limit must be \(CrashReportListRequest.limitRange.lowerBound)–\(CrashReportListRequest.limitRange.upperBound)")
        }
        for value in [request.bundleIdentifier, request.processName].compactMap(\.self) {
            guard !value.isEmpty, value.utf8.count <= CrashReportListRequest.maximumNameBytes, !value.contains("/"), !value.contains("\0") else {
                throw DiagnosticsError.invalidParameter("names must be 1–\(CrashReportListRequest.maximumNameBytes) bytes with no slash or NUL")
            }
        }
        let paths = try icli.crashLogs(bundleID: request.bundleIdentifier)["crashes"] as? [String] ?? []
        return paths
            .filter { path in request.processName.map { (path as NSString).lastPathComponent.localizedCaseInsensitiveContains($0) } ?? true }
            .prefix(request.limit)
            .map(CrashReportReference.init(path:))
    }

    func readCrashReport(path: String, maxBytes: Int = 1024 * 1024) throws -> CrashReportText {
        guard Self.crashTextRange.contains(maxBytes) else {
            throw DiagnosticsError.invalidParameter("maxBytes must be \(Self.crashTextRange.lowerBound) B–\(Self.crashTextRange.upperBound >> 20) MB")
        }
        guard let canonical = Self.allowedCrashPath(path) else {
            throw DiagnosticsError.invalidParameter("The path is not a crash report in a crash report directory.")
        }
        return try Self.decodeCrashText(icli.readCrashLog(canonical, maxBytes: maxBytes))
    }

    static func allowedCrashPath(_ path: String) -> String? {
        guard !path.contains("\0"), let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        let canonical = String(cString: resolved)
        guard crashReportExtensions.contains(where: canonical.hasSuffix) else { return nil }
        let parent = (canonical as NSString).deletingLastPathComponent
        for directory in crashDirectories {
            guard let root = realpath(directory, nil) else { continue }
            defer { free(root) }
            if String(cString: root) == parent {
                return canonical
            }
        }
        return nil
    }

    static func decodeCrashText(_ raw: [String: Any]) -> CrashReportText {
        let content = raw["content"] as? String ?? ""
        return CrashReportText(
            path: raw["path"] as? String ?? "",
            text: content,
            size: (raw["size"] as? NSNumber)?.intValue ?? content.utf8.count,
            truncated: raw["truncated"] as? Bool ?? false,
        )
    }

    // MARK: Screen and UI

    func screenshot() throws -> Screenshot {
        let raw = try icli.takeScreenshot()
        guard let encoded = raw["data"] as? String,
              encoded.utf8.count <= (Screenshot.maximumBytes / 3 + 1) * 4,
              let jpeg = Data(base64Encoded: encoded),
              jpeg.count <= Screenshot.maximumBytes
        else {
            throw DiagnosticsError.failed("The screenshot is missing or larger than the attachment size limit.")
        }
        return Screenshot(jpeg: jpeg, width: (raw["width"] as? NSNumber)?.intValue ?? 0, height: (raw["height"] as? NSNumber)?.intValue ?? 0)
    }

    func uiTree(_ request: UITreeRequest = UITreeRequest(), settled: ForegroundApp? = nil) throws -> UITree {
        guard UITreeRequest.maxElementsRange.contains(request.maxElements) else {
            throw DiagnosticsError.invalidParameter("maxElements must be \(UITreeRequest.maxElementsRange.lowerBound)–\(UITreeRequest.maxElementsRange.upperBound)")
        }
        try requireUnlocked()
        try requireSettledForeground(settled)
        return try Self.decodeTree(icli.uiElements(maxElements: request.maxElements, visibleOnly: request.visibleOnly, clickableOnly: request.clickableOnly))
    }

    static func decodeTree(_ raw: [String: Any]) -> UITree {
        let rows = raw["elements"] as? [[String: Any]] ?? []
        return UITree(
            pid: Int32(clamping: (raw["pid"] as? NSNumber)?.intValue ?? 0),
            elements: rows.map { row in
                func num(_ value: Any?) -> Double {
                    (value as? NSNumber)?.doubleValue ?? 0
                }
                let frame = row["frame"] as? [String: Any] ?? [:]
                let value: String = switch row["value"] {
                case let text as String: text
                case let number as NSNumber: number.stringValue
                default: ""
                }
                return UIElement(
                    label: row["label"] as? String ?? "",
                    identifier: row["identifier"] as? String ?? "",
                    value: value,
                    role: row["role"] as? String ?? "",
                    enabled: row["enabled"] as? Bool ?? false,
                    clickable: row["clickable"] as? Bool ?? false,
                    visible: row["visible"] as? Bool ?? false,
                    frame: UIRect(x: num(frame["x"]), y: num(frame["y"]), width: num(frame["width"]), height: num(frame["height"])),
                    tapPoint: UIPoint(x: num(row["x"]), y: num(row["y"])),
                )
            },
            truncated: raw["truncated"] as? Bool ?? false,
        )
    }

    @discardableResult
    func perform(_ action: DeviceUIAction, settled: ForegroundApp? = nil) throws -> UIActionOutcome? {
        try action.validate()
        if action == .press(.wake) {
            return try UIActionOutcome(lock: wake())
        }
        try requireUnlocked()
        switch action {
        case let .tap(point):
            _ = try icli.tap(x: point.x, y: point.y)
        case let .tapElement(selector):
            try requireSettledForeground(settled)
            let wait = try icli.waitForElement(
                text: selector.text,
                identifier: selector.identifier,
                role: selector.role,
                match: selector.match.rawValue,
                index: selector.index,
                appear: true,
                timeout: elementTimeout,
                interval: elementInterval,
            )
            guard wait["found"] as? Bool == true else {
                throw DiagnosticsError.failed("element \"\(selector.identifier ?? selector.text ?? "")\" did not appear within \(Int(elementTimeout)) s; read the UI tree again")
            }
            _ = try icli.tapElement(text: selector.text, identifier: selector.identifier, role: selector.role, match: selector.match.rawValue, index: selector.index)
        case let .swipe(from, to, seconds):
            _ = try icli.swipe(x1: from.x, y1: from.y, x2: to.x, y2: to.y, seconds: seconds)
        case let .type(text, delay):
            return try typeReadingBack(text, delayMilliseconds: delay).map { UIActionOutcome(typed: $0) }
        case let .press(button):
            _ = try icli.pressButton(button.icliName)
        }
        return nil
    }

    private func typeReadingBack(_ text: String, delayMilliseconds: Double) throws -> TypedText? {
        func visibleTree() throws -> UITree {
            try Self.decodeTree(icli.uiElements(maxElements: UITreeRequest.maxElementsRange.upperBound, visibleOnly: true, clickableOnly: false))
        }
        let before = try? visibleTree()
        _ = try icli.typeText(text, delayMS: delayMilliseconds)
        guard let before else { return nil }
        let deadline = Date().addingTimeInterval(settleTimeout)
        var previous: [String]?
        while true {
            guard let after = try? visibleTree(), after.pid == before.pid else { return nil }
            let values = after.elements.map(\.value)
            let typed = TypedText(typed: text, before: before.elements.map(\.value), after: values)
            if typed.matches || values == previous || Date() >= deadline {
                return typed
            }
            previous = values
            Thread.sleep(forTimeInterval: settleInterval)
        }
    }

    // MARK: Lock screen

    func lockState() -> LockState {
        Self.decodeLock(icli.lockState())
    }

    @discardableResult
    func wake() throws -> LockState {
        try Self.decodeLock(icli.pressButton(HardwareButton.wake.icliName))
    }

    func pressLock() throws {
        _ = try icli.pressButton(HardwareButton.lock.icliName)
    }

    func pressHome() throws {
        _ = try icli.pressButton(HardwareButton.home.icliName)
    }

    /// Dismisses a lit Lock Screen whose keybag is already unlocked via Home then swipe-up fallback (Face ID).
    @discardableResult
    func passLockScreen(settle: TimeInterval = 1.5, interval: TimeInterval = 0.25) throws -> LockState {
        func waitForUnlock() -> LockState {
            let deadline = Date().addingTimeInterval(settle)
            while true {
                let state = lockState()
                if !state.locked || Date() >= deadline {
                    return state
                }
                Thread.sleep(forTimeInterval: interval)
            }
        }
        var state = lockState()
        guard state.locked else { return state }
        try pressHome()
        state = waitForUnlock()
        guard state.locked, !state.screenOff else { return state }
        let screen = icli.screenInfo()
        let width = (screen["width"] as? NSNumber)?.doubleValue ?? 0
        let height = (screen["height"] as? NSNumber)?.doubleValue ?? 0
        guard width > 0, height > 0 else { return state }
        _ = try icli.swipe(x1: width / 2, y1: height - 2, x2: width / 2, y2: height * 0.4, seconds: 0.25)
        return waitForUnlock()
    }

    private func requireUnlocked() throws {
        let lock = lockState()
        guard lock.allowsInput else { throw DiagnosticsError.locked(screenOff: lock.screenOff) }
    }

    static func decodeLock(_ raw: [String: Any]) -> LockState {
        LockState(locked: raw["locked"] as? Bool ?? false, screenOff: raw["screen_off"] as? Bool ?? false)
    }

    // MARK: Apps, processes, respring

    func foregroundApp() -> ForegroundApp {
        Self.decodeForeground(icli.frontmostApp())
    }

    /// Waits for two consecutive identical verified foreground reads (matching `expecting` if given).
    func settledForegroundApp(expecting bundleIdentifier: String? = nil) -> ForegroundApp {
        let deadline = Date().addingTimeInterval(settleTimeout)
        var previous: ForegroundApp?
        while true {
            let front = foregroundApp()
            if front.verified, front == previous, bundleIdentifier.map({ $0 == front.bundleIdentifier }) ?? true {
                return front
            }
            previous = front.verified ? front : nil
            if Date() >= deadline {
                return front
            }
            Thread.sleep(forTimeInterval: settleInterval)
        }
    }

    private func requireSettledForeground(_ settled: ForegroundApp?) throws {
        guard (settled ?? settledForegroundApp()).verified else {
            throw DiagnosticsError.unavailable("the foreground app did not settle within \(Int(settleTimeout)) s (an app switch, a system alert or several apps on screen); try again")
        }
    }

    static func decodeForeground(_ raw: [String: Any]) -> ForegroundApp {
        ForegroundApp(
            bundleIdentifier: raw["bundle_id"] as? String ?? "",
            verified: raw["verified"] as? Bool ?? false,
            source: raw["source"] as? String ?? "unavailable",
        )
    }

    func runningApps() throws -> [ProcessRow] {
        try (icli.runningApps()["apps"] as? [[String: Any]] ?? []).map { row in
            ProcessRow(
                pid: Int32(clamping: (row["pid"] as? NSNumber)?.intValue ?? 0),
                name: row["name"] as? String ?? "",
                executable: row["executable"] as? String ?? "",
                bundleIdentifier: row["bundle_id"] as? String ?? "",
            )
        }
    }

    func processes() throws -> [ProcessRow] {
        try (icli.processes()["processes"] as? [[String: Any]] ?? []).compactMap { row in
            guard let pid = (row["pid"] as? NSNumber)?.int32Value, pid > 0 else { return nil }
            return ProcessRow(
                pid: pid,
                name: row["name"] as? String ?? "",
                executable: row["executable"] as? String ?? "",
                bundleIdentifier: "",
            )
        }
    }

    func installedAppExecutable(bundleIdentifier: String) throws -> String? {
        let apps = try icli.installedApps()["apps"] as? [[String: Any]] ?? []
        guard let app = apps.first(where: { $0["bundle_id"] as? String == bundleIdentifier }),
              let bundle = app["bundle_path"] as? String, !bundle.isEmpty
        else { return nil }
        let info = NSDictionary(contentsOfFile: (bundle as NSString).appendingPathComponent("Info.plist"))
        guard let executable = info?["CFBundleExecutable"] as? String, !executable.isEmpty, !executable.contains("/") else { return nil }
        return executable
    }

    func respring() throws -> RespringResult {
        let raw = try icli.respring()
        return RespringResult(
            method: raw["method"] as? String ?? "",
            previousPID: Int32(clamping: (raw["previous_pid"] as? NSNumber)?.intValue ?? 0),
            pid: Int32(clamping: (raw["pid"] as? NSNumber)?.intValue ?? 0),
        )
    }
}

#if os(iOS) && canImport(IcliKit)
    extension Diagnostics {
        init() {
            self.init(icli: IcliKitSurface())
        }
    }
#endif
