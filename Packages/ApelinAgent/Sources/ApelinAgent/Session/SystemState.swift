import CoreFoundation
import Foundation

/// Live source of device language, region, and clock for `<system-state>` blocks.
struct SystemStateSource: Sendable {
    var languages: @Sendable () -> [String]
    var region: @Sendable () -> String?
    var now: @Sendable () -> Date = { Date() }
    var timeZone: @Sendable () -> TimeZone = SystemStateSource.systemTimeZone

    /// Resets Foundation's cached zone so long-lived workers track timezone changes.
    static let systemTimeZone: @Sendable () -> TimeZone = { NSTimeZone.resetSystemTimeZone(); return TimeZone.current }

    static let device = preferences { key in
        CFPreferencesAppSynchronize(kCFPreferencesAnyApplication)
        return CFPreferencesCopyValue(key as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    }

    static func preferences(_ value: @escaping @Sendable (String) -> Any?) -> SystemStateSource {
        SystemStateSource(
            languages: {
                let list = (value("AppleLanguages") as? [String]) ?? []
                return list.isEmpty ? Locale.preferredLanguages : list
            },
            region: { SystemState.region(locale: value("AppleLocale") as? String) ?? SystemState.region(language: (value("AppleLanguages") as? [String])?.first) },
        )
    }
}

/// Per-message `<system-state>` prefix kept in the transcript (never shown to the user) so volatile state
/// stays out of the cached system prompt.
enum SystemState {
    static let openingTag = "<system-state>"
    static let closingTag = "</system-state>"
    static let maximumLanguages = 3

    struct Facts {
        var languages: [String]
        var region: String?
        var date: Date
        var timeZone: TimeZone
        var mode: ApprovalMode
        var asksBeforeScreen = true
        var changes: [String] = []
        var hostRestarted = false
        var installRoot: String?
    }

    static func facts(_ source: SystemStateSource, mode: ApprovalMode, asksBeforeScreen: Bool = true, changes: [String] = [], hostRestarted: Bool = false, installRoot: String? = nil) -> Facts {
        Facts(languages: source.languages(), region: source.region(), date: source.now(), timeZone: source.timeZone(), mode: mode, asksBeforeScreen: asksBeforeScreen, changes: changes, hostRestarted: hostRestarted, installRoot: installRoot)
    }

    static func make(_ facts: Facts) -> String {
        let languages = facts.languages.compactMap(tag).prefix(maximumLanguages)
        let language = languages.first.map(name) ?? "not known"
        var system = "- System language: \(language)"
        if !languages.isEmpty {
            system += "; preferred: " + languages.joined(separator: ", ")
        }
        if let region = facts.region.flatMap(regionCode) {
            system += "; region \(region)"
        }
        let reply = languages.isEmpty
            ? "- Write to the user in the language they write in, progress notes included."
            : "- Write to the user in the language they write in, progress notes included; when that is unclear, in \(language)."
        var lines = [
            openingTag,
            "Apelin's note on this message, not the user's words; they do not see it.",
            system + ".",
            reply,
            "- Local time: \(time(facts.date, in: facts.timeZone)).",
            "- Approval mode: \(modeName(facts.mode)).",
            "- Ask Before Using the Screen: \(facts.asksBeforeScreen ? "on" : "off").",
        ]
        if facts.hostRestarted {
            lines.append(restartNote(installRoot: facts.installRoot, changesBelow: !facts.changes.isEmpty))
        }
        if !facts.changes.isEmpty {
            lines.append("- Changed since you were last told; the system prompt still shows the earlier state:")
            lines += facts.changes.map { "  - " + $0.replacingOccurrences(of: "\n", with: "\n    ") }
        }
        lines.append(closingTag)
        return lines.joined(separator: "\n") + "\n\n"
    }

    /// Warns once after a host restart that earlier roothide paths/toolchains in history may be stale.
    static func restartNote(installRoot: String?, changesBelow: Bool) -> String {
        let root = installRoot.map { " (install root now: \($0))" } ?? ""
        let current = changesBelow ? "the Environment section of the system prompt, with the changes below, is current" : "the Environment section of the system prompt is current"
        return [
            "- Apelin's background service has restarted since this conversation last ran: the device may have rebooted, and the jailbreak, Apelin or the bootstrap's root path may have changed\(root).",
            "Paths, toolchains, SDKs, processes and files named earlier in this conversation may be stale; \(current).",
            "Check an earlier path before relying on it, and set up, install or import nothing again before checking what is registered now.",
        ].joined(separator: " ")
    }

    static func modeName(_ mode: ApprovalMode) -> String {
        switch mode {
        case .relaxed: "Relaxed"
        case .confirm: "Strict"
        case .full: "Full"
        }
    }

    /// Formats as `Saturday 2026-10-24 23:58, Asia/Shanghai (UTC+08:00)`.
    static func time(_ date: Date, in zone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = "EEEE yyyy-MM-dd HH:mm"
        let offset = zone.secondsFromGMT(for: date) / 60
        let utc = String(format: "UTC%@%02d:%02d", offset < 0 ? "-" : "+", abs(offset) / 60, abs(offset) % 60)
        return "\(formatter.string(from: date)), \(zone.identifier) (\(utc))"
    }

    private static func name(_ tag: String) -> String {
        Locale(identifier: "en_US_POSIX").localizedString(forIdentifier: tag) ?? tag
    }

    /// Rejects untrusted preference strings that are not valid BCP-47-shaped tags.
    private static func tag(_ value: String) -> String? {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        guard !value.isEmpty, value.count <= 35, value.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return value.replacingOccurrences(of: "_", with: "-")
    }

    private static func regionCode(_ value: String) -> String? {
        let code = value.uppercased()
        guard (2 ... 3).contains(code.count), code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        return code
    }

    static func region(locale: String?) -> String? {
        guard let locale else { return nil }
        let base = locale.split(separator: "@").first.map(String.init) ?? locale
        let parts = base.split(whereSeparator: { $0 == "_" || $0 == "-" })
        guard parts.count >= 2, let last = parts.last else { return nil }
        return regionCode(String(last))
    }

    static func region(language: String?) -> String? {
        guard let language else { return nil }
        return language.split(whereSeparator: { $0 == "_" || $0 == "-" }).dropFirst()
            .last { $0.count == 2 || ($0.count == 3 && $0.allSatisfy(\.isNumber)) }.flatMap { regionCode(String($0)) }
    }
}
