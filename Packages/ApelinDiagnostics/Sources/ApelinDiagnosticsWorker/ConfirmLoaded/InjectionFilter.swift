import Foundation

enum InjectionFilterError: Error, Equatable, Sendable {
    case tooLarge, notAPropertyList, notADictionary
}

struct FilterTarget: Hashable, Sendable {
    var bundleIdentifier: String?
    var executableName: String
    var coreFoundationVersion: Double?
}

struct FilterMatch: Hashable, Sendable {
    enum Verdict: String, Sendable { case matches, doesNotMatch, undetermined }
    var verdict: Verdict
    var notes: [String]
}

struct InjectionFilter: Hashable, Sendable {
    struct VersionRange: Hashable, Sendable {
        var minimum: Double
        var maximum: Double?
    }

    var bundles: [String] = []
    var executables: [String] = []
    var classes: [String] = []
    var modeAny = false
    var coreFoundationVersion: VersionRange?
    var hasFilter = false

    static let maximumBytes = 64 * 1024

    init(data: Data) throws {
        guard data.count <= Self.maximumBytes else { throw InjectionFilterError.tooLarge }
        let root: Any
        do {
            root = try PropertyListSerialization.propertyList(from: data, format: nil)
        } catch {
            throw InjectionFilterError.notAPropertyList
        }
        guard let dictionary = root as? [String: Any] else { throw InjectionFilterError.notADictionary }
        guard let filterValue = dictionary["Filter"] else { return }
        guard let filter = filterValue as? [String: Any] else { throw InjectionFilterError.notADictionary }
        func strings(_ key: String) -> [String] {
            (filter[key] as? [Any])?.compactMap { $0 as? String } ?? []
        }
        func number(_ value: Any) -> Double? {
            if let number = value as? NSNumber {
                return number.doubleValue
            }
            if let text = value as? String {
                return Double(text)
            }
            return nil
        }
        bundles = strings("Bundles")
        executables = strings("Executables")
        classes = strings("Classes")
        modeAny = (filter["Mode"] as? String) == "Any"
        if let range = filter["CoreFoundationVersion"] as? [Any], let minimum = range.first.flatMap(number) {
            coreFoundationVersion = VersionRange(minimum: minimum, maximum: range.count > 1 ? number(range[1]) : nil)
        }
        hasFilter = true
    }

    func evaluate(for target: FilterTarget) -> FilterMatch {
        guard hasFilter else {
            return FilterMatch(verdict: .matches, notes: ["No Filter dictionary: loaded into every injected process."])
        }
        var notes: [String] = []
        var keyResults: [Bool?] = []

        if !bundles.isEmpty {
            if let main = target.bundleIdentifier, bundles.contains(main) {
                notes.append("Bundles: \(main) is loaded.")
                keyResults.append(true)
            } else if target.bundleIdentifier != nil, bundles.allSatisfy(Self.appOnlyIdentifiers.contains) {
                notes.append("Bundles: none of \(bundles.joined(separator: ", ")) is the main bundle.")
                keyResults.append(false)
            } else {
                notes.append("Bundles: \(bundles.joined(separator: ", ")) may be loaded as a framework; not known statically.")
                keyResults.append(nil)
            }
        }
        if !executables.isEmpty {
            let hit = executables.contains(target.executableName)
            notes.append(hit
                ? "Executables: \(target.executableName) is listed."
                : "Executables: \(target.executableName) is not among \(executables.joined(separator: ", ")).")
            keyResults.append(hit)
        }
        if !classes.isEmpty {
            notes.append("Classes: \(classes.joined(separator: ", ")) can only be checked inside the process.")
            keyResults.append(nil)
        }

        var verdict: FilterMatch.Verdict
        if keyResults.isEmpty {
            notes.append(modeAny
                ? "Filter has no Bundles, Executables or Classes and Mode = Any: selects no process."
                : "Filter has no Bundles, Executables or Classes: selects every process.")
            verdict = modeAny ? .doesNotMatch : .matches
        } else if modeAny {
            verdict = keyResults.contains(true) ? .matches : keyResults.contains(nil) ? .undetermined : .doesNotMatch
        } else {
            verdict = keyResults.contains(false) ? .doesNotMatch : keyResults.contains(nil) ? .undetermined : .matches
        }

        if let range = coreFoundationVersion {
            if let version = target.coreFoundationVersion {
                let inside = version >= range.minimum && (range.maximum.map { version < $0 } ?? true)
                notes.append(inside
                    ? "CoreFoundationVersion: \(version) is in range."
                    : "CoreFoundationVersion: \(version) is outside the range.")
                if !inside {
                    verdict = .doesNotMatch
                }
            } else {
                notes.append("CoreFoundationVersion: the device's version is not known.")
                if verdict == .matches {
                    verdict = .undetermined
                }
            }
        }
        return FilterMatch(verdict: verdict, notes: notes)
    }

    /// Well-known main-bundle-only system apps; anything else could be loaded as a framework.
    private static let appOnlyIdentifiers: Set<String> = [
        "com.apple.springboard", "com.apple.Preferences", "com.apple.mobilesafari", "com.apple.MobileSMS",
        "com.apple.mobilephone", "com.apple.mobilemail", "com.apple.camera", "com.apple.mobileslideshow",
        "com.apple.AppStore", "com.apple.Music", "com.apple.mobilenotes", "com.apple.MobileAddressBook",
    ]
}
