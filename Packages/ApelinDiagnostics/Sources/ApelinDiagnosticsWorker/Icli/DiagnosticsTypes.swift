import ApelinDiagnosticsCore
import Foundation

struct CrashReportReference: Hashable, Sendable {
    var path: String
    var name: String {
        (path as NSString).lastPathComponent
    }
}

struct CrashReportListRequest: Hashable, Sendable {
    var bundleIdentifier: String?
    var processName: String?
    var limit = 50
    static let limitRange = 1 ... 500
    static let maximumNameBytes = 256
}

struct CrashReportText: Hashable, Sendable {
    var path: String
    var text: String
    var size: Int
    var truncated: Bool
}

struct Screenshot: Hashable, Sendable {
    var jpeg: Data
    var width: Int
    var height: Int
    static let maximumBytes = 2 * 1024 * 1024
}

struct UIRect: Encodable, Hashable, Sendable { var x, y, width, height: Double }
struct UIPoint: Encodable, Hashable, Sendable { var x, y: Double }

struct UIElement: Encodable, Hashable, Sendable {
    var label, identifier, value, role: String
    var enabled, clickable, visible: Bool
    var frame: UIRect
    var tapPoint: UIPoint
}

struct UITree: Encodable, Hashable, Sendable {
    var pid: Int32
    var elements: [UIElement]
    var truncated: Bool
}

struct UITreeRequest: Hashable, Sendable {
    var maxElements = 250
    var visibleOnly = true
    var clickableOnly = false
    static let maxElementsRange = 1 ... 2000
}

struct UIElementSelector: Hashable, Sendable {
    enum Match: String, Sendable { case contains, exact }
    var text: String?
    var identifier: String?
    var role: String?
    var match: Match = .contains
    var index = 0
    static let indexRange = 0 ... 100
    static let maximumFieldBytes = 256
}

enum HardwareButton: String, Hashable, Sendable, CaseIterable {
    case wake, home, lock
    var icliName: String {
        self == .lock ? "power" : rawValue
    }
}

enum DeviceUIAction: Hashable, Sendable {
    case tap(UIPoint)
    case tapElement(UIElementSelector)
    case swipe(from: UIPoint, to: UIPoint, seconds: Double)
    case type(text: String, delayMilliseconds: Double)
    case press(HardwareButton)

    static let maximumTextBytes = 4 * 1024
    static let swipeSecondsRange: ClosedRange<Double> = 0.05 ... 5
    static let typeDelayRange: ClosedRange<Double> = 0 ... 500
    /// icli's inter-character pause; 0 ms drops characters in some text fields.
    static let defaultTypeDelayMilliseconds: Double = 30
    static let coordinateRange: ClosedRange<Double> = 0 ... 10000

    func validate() throws {
        func check(_ point: UIPoint) throws {
            guard point.x.isFinite, point.y.isFinite, Self.coordinateRange.contains(point.x), Self.coordinateRange.contains(point.y) else {
                throw DiagnosticsError.invalidParameter(String(format: "coordinates must be %g–%g points", Self.coordinateRange.lowerBound, Self.coordinateRange.upperBound))
            }
        }
        switch self {
        case let .tap(point):
            try check(point)
        case let .tapElement(selector):
            guard selector.text?.isEmpty == false || selector.identifier?.isEmpty == false else {
                throw DiagnosticsError.invalidParameter("a selector needs text or an identifier")
            }
            guard UIElementSelector.indexRange.contains(selector.index) else {
                throw DiagnosticsError.invalidParameter("index must be \(UIElementSelector.indexRange.lowerBound)–\(UIElementSelector.indexRange.upperBound)")
            }
            for value in [selector.text, selector.identifier, selector.role].compactMap(\.self) {
                guard value.utf8.count <= UIElementSelector.maximumFieldBytes, !value.contains("\0") else {
                    throw DiagnosticsError.invalidParameter("selector fields must be at most \(UIElementSelector.maximumFieldBytes) bytes with no NUL")
                }
            }
        case let .swipe(from, to, seconds):
            try check(from)
            try check(to)
            guard seconds.isFinite, Self.swipeSecondsRange.contains(seconds) else {
                throw DiagnosticsError.invalidParameter(String(format: "swipe must take %g–%g seconds", Self.swipeSecondsRange.lowerBound, Self.swipeSecondsRange.upperBound))
            }
        case let .type(text, delay):
            guard !text.isEmpty, text.utf8.count <= Self.maximumTextBytes, !text.contains("\0") else {
                throw DiagnosticsError.invalidParameter("text must be 1–\(Self.maximumTextBytes) bytes with no NUL")
            }
            guard delay.isFinite, Self.typeDelayRange.contains(delay) else {
                throw DiagnosticsError.invalidParameter(String(format: "delay must be %g–%g ms", Self.typeDelayRange.lowerBound, Self.typeDelayRange.upperBound))
            }
        case .press:
            break
        }
    }
}

struct LockState: Hashable, Sendable {
    var locked: Bool
    var screenOff: Bool
    var allowsInput: Bool {
        !locked && !screenOff
    }
}

struct UIActionOutcome: Hashable, Sendable {
    var lock: LockState?
    var typed: TypedText?
}

struct TypedText: Hashable, Sendable {
    var matches: Bool
    var fieldValues: [String]
    static let maximumValues = 8
    static let maximumValueCharacters = 2000

    init(matches: Bool, fieldValues: [String]) {
        self.matches = matches
        self.fieldValues = fieldValues
    }

    /// Multiset diff of non-empty values so elements that merely moved in the tree are not treated as changed.
    init(typed text: String, before: [String], after: [String]) {
        var held: [String: Int] = [:]
        for value in before where !value.isEmpty {
            held[value, default: 0] += 1
        }
        var changed: [String] = []
        for value in after where !value.isEmpty {
            if let count = held[value], count > 0 {
                held[value] = count - 1
            } else {
                changed.append(value)
            }
        }
        self.init(
            matches: changed.contains { $0.contains(text) },
            fieldValues: changed.prefix(Self.maximumValues).map { String($0.prefix(Self.maximumValueCharacters)) },
        )
    }
}

struct ForegroundApp: Hashable, Sendable {
    var bundleIdentifier: String
    var verified: Bool
    var source: String
}

struct ProcessRow: Hashable, Sendable {
    var pid: Int32
    var name: String
    var executable: String
    var bundleIdentifier: String
    static let kernelNameBytes = 16 // MAXCOMLEN

    func runs(_ executableName: String) -> Bool {
        if !executable.isEmpty {
            return (executable as NSString).lastPathComponent.caseInsensitiveCompare(executableName) == .orderedSame
        }
        guard !name.isEmpty else { return false }
        if name.caseInsensitiveCompare(executableName) == .orderedSame {
            return true
        }
        guard executableName.utf8.count > Self.kernelNameBytes, name.utf8.count == Self.kernelNameBytes else { return false }
        return String(decoding: executableName.utf8.prefix(Self.kernelNameBytes), as: UTF8.self).caseInsensitiveCompare(name) == .orderedSame
    }
}

protocol ProcessListSource: Sendable {
    func processes() throws -> [ProcessRow]
}

struct RespringResult: Hashable, Sendable {
    var method: String
    var previousPID: Int32
    var pid: Int32
}
