#if os(iOS) && canImport(IcliKit)
    import ApelinDiagnosticsCore
    import Foundation
    import IcliKit
    import IcliLaunch
    import IcliSystem

    struct IcliKitSurface: IcliSurface {
        private static let elementWaitTimedOut = "element wait timed out"

        func openSyslogStream(
            filter: IcliSyslogFilter,
            seconds: Double,
            handler: @escaping @Sendable (LogEntry) -> Bool,
            onEnd: @escaping @Sendable (String) -> Void,
        ) throws -> any IcliSyslogStream {
            try mapped {
                let icliFilter = SyslogFilter(
                    process: filter.process,
                    subsystem: filter.subsystem,
                    messageContains: filter.messageContains,
                    level: filter.level,
                )
                let stream = try SyslogStream(
                    filter: icliFilter,
                    seconds: seconds,
                    handler: { entry in
                        handler(LogEntry(
                            date: entry.date,
                            process: entry.process,
                            pid: entry.pid,
                            subsystem: entry.subsystem,
                            category: entry.category,
                            level: LogLevel(icliName: entry.level),
                            message: entry.message,
                        ))
                    },
                    onEnd: { onEnd($0.rawValue) },
                )
                return OpenStream(stream)
            }
        }

        private final class OpenStream: IcliSyslogStream, @unchecked Sendable {
            private let stream: SyslogStream
            init(_ stream: SyslogStream) {
                self.stream = stream
            }

            @objc dynamic func cancel() {
                stream.cancel()
            }
        }

        func crashLogs(bundleID: String?) throws -> [String: Any] {
            try mapped { try IcliKit.crashLogs(bundleID: bundleID) }
        }

        func readCrashLog(_ path: String, maxBytes: Int) throws -> [String: Any] {
            try mapped { try IcliKit.readCrashLog(path, maxBytes: maxBytes) }
        }

        func takeScreenshot() throws -> [String: Any] {
            try mapped { try IcliKit.takeScreenshot(path: nil, base64: true, nativeResolution: false) }
        }

        func uiElements(maxElements: Int, visibleOnly: Bool, clickableOnly: Bool) throws -> [String: Any] {
            try mapped { try IcliKit.uiElements(maxElements: maxElements, visibleOnly: visibleOnly, clickableOnly: clickableOnly) }
        }

        func tap(x: Double, y: Double) throws -> [String: Any] {
            try mapped { try IcliKit.tap(x: x, y: y) }
        }

        func tapElement(text: String?, identifier: String?, role: String?, match: String, index: Int) throws -> [String: Any] {
            try mapped {
                try IcliKit.tapElement(ElementSelector(text: text, identifier: identifier, role: role, match: match, index: index))
            }
        }

        func waitForElement(
            text: String?,
            identifier: String?,
            role: String?,
            match: String,
            index: Int,
            appear: Bool,
            timeout: Double,
            interval: Double,
        ) throws -> [String: Any] {
            try mapped {
                let selector = try ElementSelector(text: text, identifier: identifier, role: role, match: match, index: index)
                do {
                    return try IcliKit.waitForElement(selector, appear: appear, timeout: timeout, interval: interval)
                } catch let IcliError.failed(message) where message == Self.elementWaitTimedOut {
                    return ["found": !appear]
                }
            }
        }

        func swipe(x1: Double, y1: Double, x2: Double, y2: Double, seconds: Double) throws -> [String: Any] {
            try mapped { try IcliKit.swipe(x1: x1, y1: y1, x2: x2, y2: y2, seconds: seconds) }
        }

        func typeText(_ text: String, delayMS: Double) throws -> [String: Any] {
            try mapped { try IcliKit.typeText(text, delayMS: delayMS) }
        }

        func pressButton(_ name: String) throws -> [String: Any] {
            try mapped { try IcliKit.pressButton(name) }
        }

        func frontmostApp() -> [String: Any] {
            IcliLaunch.frontmostApp()
        }

        func lockState() -> [String: Any] {
            IcliLaunch.lockState()
        }

        func screenInfo() -> [String: Any] {
            IcliKit.screenInfo()
        }

        func runningApps() throws -> [String: Any] {
            try mapped { try IcliKit.runningApps() }
        }

        func processes() throws -> [String: Any] {
            try mapped { try IcliSystem.listProcesses(filter: nil) }
        }

        func installedApps() throws -> [String: Any] {
            try mapped { try IcliSystem.listApps() }
        }

        func respring() throws -> [String: Any] {
            try mapped { try IcliKit.respring() }
        }

        private func mapped<T>(_ body: () throws -> T) throws -> T {
            do {
                return try body()
            } catch let error as IcliError {
                switch error {
                case .locked: throw DiagnosticsError.locked(screenOff: Diagnostics.decodeLock(lockState()).screenOff)
                case let .unavailable(message): throw DiagnosticsError.unavailable(message)
                default: throw DiagnosticsError.failed(error.message)
                }
            }
        }
    }
#endif
