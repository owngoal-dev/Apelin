import ApelinDiagnosticsCore
import Foundation

/// Seam over IcliKit (iOS only); tests inject fakes overriding only the calls they exercise.
protocol IcliSurface: Sendable {
    func openSyslogStream(
        filter: IcliSyslogFilter,
        seconds: Double,
        handler: @escaping @Sendable (LogEntry) -> Bool,
        onEnd: @escaping @Sendable (String) -> Void,
    ) throws -> any IcliSyslogStream
    func crashLogs(bundleID: String?) throws -> [String: Any]
    func readCrashLog(_ path: String, maxBytes: Int) throws -> [String: Any]
    func takeScreenshot() throws -> [String: Any]
    func uiElements(maxElements: Int, visibleOnly: Bool, clickableOnly: Bool) throws -> [String: Any]
    func tap(x: Double, y: Double) throws -> [String: Any]
    func tapElement(text: String?, identifier: String?, role: String?, match: String, index: Int) throws -> [String: Any]
    func waitForElement(
        text: String?,
        identifier: String?,
        role: String?,
        match: String,
        index: Int,
        appear: Bool,
        timeout: Double,
        interval: Double,
    ) throws -> [String: Any]
    func swipe(x1: Double, y1: Double, x2: Double, y2: Double, seconds: Double) throws -> [String: Any]
    func typeText(_ text: String, delayMS: Double) throws -> [String: Any]
    func pressButton(_ name: String) throws -> [String: Any]
    func frontmostApp() -> [String: Any]
    func lockState() -> [String: Any]
    func screenInfo() -> [String: Any]
    func runningApps() throws -> [String: Any]
    func processes() throws -> [String: Any]
    func installedApps() throws -> [String: Any]
    func respring() throws -> [String: Any]
}

extension IcliSurface {
    private func unavailable() -> DiagnosticsError {
        .unavailable("Device diagnostics are not available on this platform.")
    }

    func openSyslogStream(
        filter _: IcliSyslogFilter,
        seconds _: Double,
        handler _: @escaping @Sendable (LogEntry) -> Bool,
        onEnd _: @escaping @Sendable (String) -> Void,
    ) throws -> any IcliSyslogStream {
        throw unavailable()
    }

    func crashLogs(bundleID _: String?) throws -> [String: Any] {
        throw unavailable()
    }

    func readCrashLog(_: String, maxBytes _: Int) throws -> [String: Any] {
        throw unavailable()
    }

    func takeScreenshot() throws -> [String: Any] {
        throw unavailable()
    }

    func uiElements(maxElements _: Int, visibleOnly _: Bool, clickableOnly _: Bool) throws -> [String: Any] {
        throw unavailable()
    }

    func tap(x _: Double, y _: Double) throws -> [String: Any] {
        throw unavailable()
    }

    func tapElement(text _: String?, identifier _: String?, role _: String?, match _: String, index _: Int) throws -> [String: Any] {
        throw unavailable()
    }

    func waitForElement(
        text _: String?,
        identifier _: String?,
        role _: String?,
        match _: String,
        index _: Int,
        appear _: Bool,
        timeout _: Double,
        interval _: Double,
    ) throws -> [String: Any] {
        throw unavailable()
    }

    func swipe(x1 _: Double, y1 _: Double, x2 _: Double, y2 _: Double, seconds _: Double) throws -> [String: Any] {
        throw unavailable()
    }

    func typeText(_: String, delayMS _: Double) throws -> [String: Any] {
        throw unavailable()
    }

    func pressButton(_: String) throws -> [String: Any] {
        throw unavailable()
    }

    func frontmostApp() -> [String: Any] {
        [:]
    }

    func lockState() -> [String: Any] {
        [:]
    }

    func screenInfo() -> [String: Any] {
        [:]
    }

    func runningApps() throws -> [String: Any] {
        throw unavailable()
    }

    func processes() throws -> [String: Any] {
        throw unavailable()
    }

    func installedApps() throws -> [String: Any] {
        throw unavailable()
    }

    func respring() throws -> [String: Any] {
        throw unavailable()
    }
}

struct UnavailableIcli: IcliSurface {}

struct IcliSyslogFilter: Sendable, Hashable {
    var process: String?
    var subsystem: String?
    var messageContains: String?
    var level = "all"
}

protocol IcliSyslogStream: AnyObject, Sendable {
    func cancel()
}
