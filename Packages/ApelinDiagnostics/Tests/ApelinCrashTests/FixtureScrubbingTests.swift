import Foundation
import XCTest

final class FixtureScrubbingTests: XCTestCase {
    private static let testsRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static let usersPrefix = Data("/Users/".utf8)
    private static let zeroHex = try! NSRegularExpression(pattern: "^0+$")
    private static let zeroUUID = try! NSRegularExpression(pattern: "^0{8}-0{4}-0{4}-0{4}-0{12}$")
    private static let scrubbedIncidentUUID = try! NSRegularExpression(
        pattern: "^(?:00000000|AAAAAAAA)-0000-0000-0000-00000000[0-9]{4}$",
    )

    private struct FieldCheck {
        let name: String
        let regex: NSRegularExpression
        let allowed: NSRegularExpression

        init(_ name: String, pattern: String, allowed: NSRegularExpression) throws {
            self.name = name
            regex = try NSRegularExpression(pattern: pattern)
            self.allowed = allowed
        }
    }

    private static func matches(_ regex: NSRegularExpression, whole text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    func testAllDiagnosticsFixturesAreScrubbed() throws {
        let checks: [FieldCheck] = try [
            FieldCheck("preboot", pattern: #"(?:/private)?/preboot/([^/\s"']+)"#, allowed: Self.zeroHex),
            FieldCheck("jbroot", pattern: #"\.jbroot-([^/\s"']+)"#, allowed: Self.zeroHex),
            FieldCheck("crashReporterKey", pattern: #""crashReporterKey"\s*:\s*"([^"]*)""#, allowed: Self.zeroHex),
            FieldCheck("CrashReporter Key", pattern: #"CrashReporter Key:\s*([0-9A-Fa-f-]+)"#, allowed: Self.zeroHex),
            FieldCheck("deviceIdentifierForVendor", pattern: #""deviceIdentifierForVendor"\s*:\s*"([^"]*)""#, allowed: Self.zeroUUID),
            FieldCheck("bootSessionUUID", pattern: #""bootSessionUUID"\s*:\s*"([^"]*)""#, allowed: Self.zeroUUID),
            FieldCheck("Boot session UUID", pattern: #"Boot session UUID:\s*([0-9A-Fa-f-]+)"#, allowed: Self.zeroUUID),
            FieldCheck("logWritingSignature", pattern: #""logWritingSignature"\s*:\s*"([^"]*)""#, allowed: Self.zeroHex),
            FieldCheck("incident_id", pattern: #""(?:incident_id|incident)"\s*:\s*"([^"]*)""#, allowed: Self.scrubbedIncidentUUID),
            FieldCheck("Incident Identifier", pattern: #"Incident Identifier:\s*([0-9A-Fa-f-]+)"#, allowed: Self.scrubbedIncidentUUID),
            FieldCheck("user_guid", pattern: #""user_guid"\s*:\s*"([^"]*)""#, allowed: Self.zeroUUID),
            FieldCheck("deviceId", pattern: #""deviceId"\s*:\s*"([^"]*)""#, allowed: Self.zeroHex),
            FieldCheck("configUuid", pattern: #""configUuid"\s*:\s*"([^"]*)""#, allowed: Self.zeroUUID),
        ]

        let enumerator = try XCTUnwrap(
            FileManager.default.enumerator(
                at: Self.testsRoot,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles],
            ),
        )

        var checkedFiles = 0
        var fixtureSuites: Set<String> = []
        var matchCounts: [String: Int] = [:]

        for case let file as URL in enumerator {
            guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
            let relative = file.path.replacingOccurrences(of: Self.testsRoot.path + "/", with: "")
            let components = relative.split(separator: "/").map(String.init)
            guard components.contains("Fixtures"), let suite = components.first else { continue }

            checkedFiles += 1
            fixtureSuites.insert(suite)

            let raw = try Data(contentsOf: file)
            XCTAssertNil(raw.range(of: Self.usersPrefix), "\(relative) contains a /Users/ path")

            guard let text = String(data: raw, encoding: .utf8) else { continue }
            let fullRange = NSRange(text.startIndex..., in: text)

            for check in checks {
                for match in check.regex.matches(in: text, range: fullRange) {
                    guard let valueRange = Range(match.range(at: 1), in: text) else { continue }
                    let value = String(text[valueRange])
                    matchCounts[check.name, default: 0] += 1
                    XCTAssertTrue(
                        Self.matches(check.allowed, whole: value),
                        "\(relative) has unscrubbed \(check.name): \(value)",
                    )
                }
            }
        }

        XCTAssertGreaterThanOrEqual(checkedFiles, 15)
        XCTAssertEqual(fixtureSuites, ["ApelinCrashTests", "ApelinDiagnosticsWorkerTests"])
        for required in ["preboot", "jbroot", "crashReporterKey", "deviceIdentifierForVendor", "bootSessionUUID", "logWritingSignature", "incident_id"] {
            XCTAssertGreaterThan(matchCounts[required, default: 0], 0, "expected at least one fixture carrying \(required)")
        }
    }
}
