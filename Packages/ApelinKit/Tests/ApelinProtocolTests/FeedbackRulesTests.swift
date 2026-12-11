@testable import ApelinProtocol
import XCTest

final class FeedbackRulesTests: XCTestCase {
    private let title = "The build log stops early"
    private func problem(_ body: String, paths: [String] = [], names: [String] = []) -> String? {
        FeedbackRules.problem(title: title, body: body, paths: paths, names: names)
    }

    func testBoundsAndOrdinaryReports() {
        XCTAssertNil(FeedbackRules.problem(title: "  \(title)  ", body: "It ends before the link step."))
        for badTitle in ["   ", "Two\nlines", "Two\u{2028}lines", String(repeating: "a", count: FeedbackRules.maximumTitleLength + 1)] {
            XCTAssertNotNil(FeedbackRules.problem(title: badTitle, body: "x"), badTitle)
        }
        XCTAssertNil(FeedbackRules.problem(title: String(repeating: "a", count: FeedbackRules.maximumTitleLength), body: "x"))
        for badBody in [" \n\t", String(repeating: "a", count: FeedbackRules.maximumBodyBytes + 1), "a\u{0}b"] {
            XCTAssertNotNil(problem(badBody))
        }
        XCTAssertNil(problem(String(repeating: "a", count: FeedbackRules.maximumBodyBytes)))

        let report = """
        On iOS 17.3.1 (21D61), arm64e, roothide, the build of local.apelin.hello failed.
        Its log is ~/Documents/wiki.qaq.apelin/Builds/p/9F86D081-884C-4D63-A1B2-0123456789AB/build.log;
        the artifact's digest is sha256:\(String(repeating: "ab", count: 32)) and the commit 1a2b3c4d.
        IPHONEOS_DEPLOYMENT_TARGET is 16.0; clang listened on 127.0.0.1. CLT 15.3 from /var/jb/usr/lib.
        Crash image UUID 4C4C44A5-5555-3144-A1B2-C3D4E5F60718, build ID BUILD-42.
        """
        XCTAssertNil(problem(report))
        XCTAssertNil(problem("see /opt/apelin-test/data/x"))
        XCTAssertNotNil(problem("see /opt/apelin-test/data/x", paths: ["/opt/apelin-test"]))
        XCTAssertNotNil(problem("it is Adas-iPhone that fails", names: ["Adas-iPhone"]))
        XCTAssertNil(problem("it is Adas-iPhones that fails", names: ["Adas-iPhone"]))
        XCTAssertNil(problem("on an iPhone 15 Pro", names: ["iPhone"]))
        XCTAssertNil(problem("under /var/jb/usr/lib/apelin", paths: ["/var/jb", "/"]))
    }

    func testPrivateDataRefusedByKindAndExplainedWithoutLeakingSecrets() throws {
        let refused: [(String, String)] = [
            ("token ghp_" + String(repeating: "A1b2", count: 9), "token or key"),
            ("github_pat_11ABCDEFG0123456789_abcdefghijklmnop", "token or key"),
            ("key sk-ant-api03-abcdefghijklmnopqrstuvwxyz", "token or key"),
            ("-----BEGIN OPENSSH PRIVATE KEY-----", "token or key"),
            ("Authorization: Bearer abcdefghijklmnopqrstuvwxyz012345", "token or key"),
            ("key xai-" + String(repeating: "x1", count: 20), "token or key"),
            ("in /var/mobile/Documents/wiki.qaq.apelin/Projects/Secret", "home or install path"),
            ("/private/var/mobile/Library/Logs", "home or install path"),
            ("/var/containers/Bundle/Application/.jbroot-1A2B3C4D/usr/lib", "home or install path"),
            ("on the Mac, /Users/someone/Desktop", "home or install path"),
            ("rootless at /private/preboot/6F8C2E1A9B3D4C5E/jb-AbCd1234", "home or install path"),
            ("ssh to 192.168.1.20", "local network"), ("10.0.0.5:2222", "local network"), ("172.20.3.4", "local network"),
            ("100.101.102.103 over the tailnet", "local network"), ("fe80::1c2b:3a4d:5e6f:7a8b", "local network"),
            ("Adas-iPhone.local.", "local network"), ("the router is router.home.arpa", "local network"),
            ("UDID 00008030-00112233445566AA", "device identifier"),
            ("UDID " + String(repeating: "a1b2c3d4e5", count: 4), "device identifier"),
            ("serial AB12CD34EF56", "device identifier"), ("MAC 02:00:00:00:00:01", "device identifier"),
        ]
        for (text, word) in refused {
            let found = try XCTUnwrap(problem("Steps:\n" + text), text)
            XCTAssertTrue(found.contains(word), "\(text): \(found)")
            XCTAssertFalse(try found.contains(String(XCTUnwrap(text.split(separator: " ").last))), text)
        }
        XCTAssertNotNil(FeedbackRules.problem(title: "Fails at 192.168.0.2", body: "x"))

        let hash = "3ce304f3577122c6b022c07a44df263cedb36532"
        let commit = try XCTUnwrap(FeedbackRules.refusal(title: title, body: "Steps:\n1. Build\n2. CI at \(hash) failed"))
        XCTAssertEqual(commit.reason, problem("Steps:\n1. Build\n2. CI at \(hash) failed"))
        XCTAssertEqual(commit.matches.map(\.kind), [.deviceIdentifier])
        XCTAssertEqual(commit.matches.first?.place, .body(line: 3))
        XCTAssertEqual(commit.matches.first?.shown, hash)
        XCTAssertTrue(commit.explanation.contains("as a commit hash is written") && commit.explanation.contains("on line 3 of the body"))

        let serial = try XCTUnwrap(FeedbackRules.refusal(title: "Fails on IPHONEOS16", body: "x"))
        XCTAssertEqual(serial.matches, [FeedbackRules.Match(kind: .deviceIdentifier, place: .title, shown: "IPHONEOS16", note: "10 to 12 capital letters and digits, as an Apple serial number is written")])

        let token = "ghp_" + String(repeating: "A1b2", count: 9)
        let bearer = "abcdefghijklmnopqrstuvwxyz012345"
        let key = ["-----BEGIN OPENSSH PRIVATE", " KEY-----\nTk9UIEEgS0VZ\n-----END OPENSSH PRIVATE", " KEY-----"].joined()
        let secrets = try XCTUnwrap(FeedbackRules.refusal(title: title, body: "token \(token)\r\nAuthorization: Bearer \(bearer)\r\nfrom 192.168.1.20\n\(key)"))
        XCTAssertEqual(secrets.matches.map(\.kind), [.tokenOrKey, .tokenOrKey, .localNetwork, .tokenOrKey])
        XCTAssertEqual(secrets.matches.map(\.place), [.body(line: 1), .body(line: 2), .body(line: 3), .body(line: 4)])
        XCTAssertTrue(secrets.explanation.contains("`ghp_…`") && secrets.explanation.contains("\(token.count) characters") && secrets.explanation.contains("`Bearer …`") && secrets.explanation.contains("`-----BEGIN OPENSSH PRIVATE KEY-----`"))
        for secret in [String(token.prefix(5)), String(bearer.prefix(4)), "Tk9UIEEg"] {
            XCTAssertFalse(secrets.explanation.contains(secret))
        }

        let edit = try XCTUnwrap(FeedbackRules.editRefusal(title: nil, body: "ok\nsee /Users/AB12CD34EF56/x"))
        XCTAssertEqual(edit.matches.map(\.kind), [.homeOrInstallPath]); XCTAssertEqual(edit.matches.first?.place, .body(line: 2))
        let own = try XCTUnwrap(FeedbackRules.refusal(title: title, body: "it is Adas-iPhone\nunder /OPT/apelin-test/x", paths: ["/opt/apelin-test"], names: ["Adas-iPhone"]))
        XCTAssertEqual(own.matches.map(\.shown), ["Adas-iPhone", "/OPT/apelin-test"])
        XCTAssertTrue(own.reason.contains("home or install path"))
        let many = try XCTUnwrap(FeedbackRules.refusal(title: title, body: (1 ... 10).map { "10.0.0.\($0)" }.joined(separator: "\n")))
        XCTAssertTrue(many.explanation.hasSuffix("`10.0.0.8` (a local network address or name) on line 8 of the body; and 2 more"))
        XCTAssertEqual(FeedbackRules.refusal(title: "  ", body: "x")?.explanation, "the title is empty")
    }

    func testEditsAndFooterSplit() throws {
        let footer = FeedbackRules.footer(appVersion: "0.2.7", appBuild: "18", osVersion: "17.3.1", bootstrap: .roothide)
        XCTAssertEqual(footer, "Sent with Apelin 0.2.7 (18) · iOS 17.3.1 · roothide")
        XCTAssertEqual(FeedbackRules.footer(appVersion: nil, appBuild: "18", osVersion: "26.0", bootstrap: .rootless), "Sent with Apelin (version unknown) · iOS 26.0 · rootless")
        XCTAssertEqual(FeedbackRules.issueBody("Body.\n\n ", footer: "F"), "Body.\n\n---\nF")

        XCTAssertNotNil(FeedbackRules.editProblem(title: nil, body: nil))
        XCTAssertNil(FeedbackRules.editProblem(title: "  Good title ", body: nil))
        XCTAssertNil(FeedbackRules.editProblem(title: nil, body: "Good body."))
        XCTAssertEqual(FeedbackRules.editProblem(title: "  ", body: nil), "the title is empty")
        XCTAssertEqual(FeedbackRules.editProblem(title: nil, body: " \n"), "the body is empty")
        XCTAssertNotNil(FeedbackRules.editProblem(title: "Two\nlines", body: nil))
        XCTAssertTrue(try XCTUnwrap(FeedbackRules.editProblem(title: nil, body: "From 192.168.1.20")).contains("local network"))
        XCTAssertNotNil(FeedbackRules.editProblem(title: "Fails at 192.168.0.2", body: nil))
        XCTAssertNotNil(FeedbackRules.editProblem(title: nil, body: "see /opt/apelin-test/data/x", paths: ["/opt/apelin-test"]))
        XCTAssertNotNil(FeedbackRules.editProblem(title: nil, body: "it is Adas-iPhone that fails", names: ["Adas-iPhone"]))
        XCTAssertTrue(try XCTUnwrap(FeedbackRules.editProblem(title: nil, body: FeedbackRules.issueBody("Body.", footer: footer))).contains("leave it out"))

        let rootlessFooter = FeedbackRules.footer(appVersion: "0.2.7", appBuild: "18", osVersion: "17.3.1", bootstrap: .rootless)
        let split = FeedbackRules.split(issueBody: FeedbackRules.issueBody("It ends before the link step.\n", footer: rootlessFooter))
        XCTAssertEqual(split.text, "It ends before the link step."); XCTAssertEqual(split.footer, rootlessFooter)
        XCTAssertEqual(split.replacingText("Updated.\n\n"), "Updated.\n\n---\n" + rootlessFooter)

        let unknown = FeedbackRules.footer(appVersion: nil, appBuild: nil, osVersion: "26.0", bootstrap: .roothide)
        let fromSite = FeedbackRules.split(issueBody: "Line one\r\nLine two\r\n\r\n---\r\n" + unknown + "\r\n")
        XCTAssertEqual(fromSite.text, "Line one\r\nLine two"); XCTAssertEqual(fromSite.footer, unknown)
        XCTAssertEqual(fromSite.replacingText("New"), "New\r\n\r\n---\r\n" + unknown + "\r\n")

        for body in ["No footer here.", "Quoted:\n\n---\n\(rootlessFooter)\n\nmore", rootlessFooter, "Body\n---\n\(rootlessFooter)", "Body\n\n---\nSent with Apelin 0.2.7 · iOS 17.3.1 · jailbroken"] {
            let s = FeedbackRules.split(issueBody: body)
            XCTAssertNil(s.footer, body); XCTAssertEqual(s.text, body); XCTAssertEqual(s.replacingText("New"), "New")
        }
    }
}
