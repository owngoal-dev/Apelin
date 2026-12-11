import ApelinCore
import Foundation
import XCTest

final class LogRedactionTests: XCTestCase {
    private let defaultRedaction = LogRedaction(home: "/var/mobile", installRoot: "/var/jb")

    func testCredentialsAddressesPathsTruncationAndOneLine() {
        let redaction = LogRedaction(
            home: "/private/var/containers/Bundle/Application/.jbroot-1A2B3C4D5E6F/var/mobile",
            installRoot: "/private/var/containers/Bundle/Application/.jbroot-1A2B3C4D5E6F",
        )
        let keys = [
            "ghp_" + String(repeating: "a1", count: 18), "github_pat_" + String(repeating: "B2", count: 20),
            "gho_" + String(repeating: "c3", count: 18), "sk-ant-api03-" + String(repeating: "d4", count: 20),
            "oc_sk_" + String(repeating: "e5", count: 10), "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.c2lnbmF0dXJl",
            "sk-proj-" + String(repeating: "f6", count: 16),
        ]
        let text = """
        Authorization: Bearer abcdefghijklmnopqrstuvwxyz0123
        x-api-key: \(keys[3])
        {"token":"plain-secret-value","access_token":"also-secret"}
        GITHUB_TOKEN=\(keys[0]) and \(keys[1]), \(keys[2]), \(keys[4]), \(keys[5]) (\(keys[6]))
        https://user:hunter22@example.com/repo.git
        author someone@example.com wrote icon@2x.png
        /private/var/containers/Bundle/Application/.jbroot-1A2B3C4D5E6F/var/mobile/Documents/wiki.qaq.apelin
        /private/var/containers/Bundle/Application/.jbroot-1A2B3C4D5E6F/usr/bin/clang
        /var/mobile/Library and /var/root/.ssh and /var/containers/Bundle/.jbroot-FFFF0000/x
        /Users/someone/Documents/build.log, max_tokens: 4000 tokens≈12,000
        -----BEGIN OPENSSH PRIVATE KEY-----
        b3BlbnNzaC1rZXktdjEAAAAA
        -----END OPENSSH PRIVATE KEY-----
        """
        let redacted = redaction.redacted(text)
        for secret in keys + ["abcdefghijklmnopqrstuvwxyz0123", "plain-secret-value", "also-secret", "hunter22", "someone", "b3BlbnNz"] {
            XCTAssertFalse(redacted.contains(secret), "\(secret) survived")
        }
        XCTAssertFalse(redacted.contains(".jbroot-1A2B") || redacted.contains("FFFF0000"))
        for expected in ["~/Documents/wiki.qaq.apelin", "<install root>/usr/bin/clang", "~/Library and <root home>/.ssh",
                         "<email> wrote icon@2x.png", "/Users/<user>/Documents/build.log", "max_tokens: 4000 tokens≈12,000", "<private key>"]
        {
            XCTAssertTrue(redacted.contains(expected), "missing \(expected)")
        }
        XCTAssertEqual(defaultRedaction.redacted("/var/jb/usr/bin"), "/var/jb/usr/bin")

        let named = LogRedaction(home: nil, installRoot: nil, names: ["Adas-iPhone", "iPhone"])
        XCTAssertEqual(named.redacted("ping Adas-iPhone from an iPhone"), "ping <device name> from an iPhone")
        XCTAssertEqual(named.redacted("Adas-iPhones"), "Adas-iPhones")

        // Truncation & grouping
        let long = String(repeating: "é", count: 3000)
        let cut = LogRedaction.truncated(long, limit: 1025)
        XCTAssertTrue(cut.hasSuffix("… [truncated from 6,000 bytes]") && cut.hasPrefix(String(repeating: "é", count: 512) + "…"))
        XCTAssertEqual(LogRedaction.truncated("short", limit: 1024), "short")
        XCTAssertEqual(LogRedaction(home: nil, installRoot: nil).text(long, limit: 10).utf8.count, 10 + "… [truncated from 6,000 bytes]".utf8.count)
        let key = "ghp_" + String(repeating: "a1", count: 18)
        let kept = LogRedaction(home: nil, installRoot: nil).text(key + " " + String(repeating: "x", count: 1_000_000), limit: 1024)
        XCTAssertTrue(kept.hasPrefix("<redacted> xxx") && kept.hasSuffix("… [truncated from 1,000,041 bytes]"))
        XCTAssertEqual(LogRedaction(home: nil, installRoot: nil).text(key + "!", limit: 20), "<redacted>!")
        XCTAssertEqual(LogRedaction.grouped(1_234_567), "1,234,567"); XCTAssertEqual(LogRedaction.grouped(999), "999"); XCTAssertEqual(LogRedaction.grouped(-1000), "-1,000")

        // LogText.oneLine
        let forged = "boom\n[Session]\n* |critical| 2026-01-01_00-00-00| Closed session=x\r\nend\r"
        let line = LogText.oneLine(forged)
        XCTAssertFalse(line.contains(where: \.isNewline))
        XCTAssertEqual(line, #"boom\n[Session]\n* |critical| 2026-01-01_00-00-00| Closed session=x\nend\n"#)
        XCTAssertEqual(LogText.oneLine("a\u{2028}b\u{85}c"), #"a\nb\nc"#)
        XCTAssertEqual(LogText.oneLine("plain"), "plain")

        for name in ["authToken", "apiToken", "sessionToken", "secretKey", "privateKey", "apiSecret", "AWS_SECRET_ACCESS_KEY", "DB_PASS", "MYSQL_PASSWORD", "x-api-key", "Set-Cookie", "Authorization", "access", "refresh", "APIKey"] {
            XCTAssertTrue(LogRedaction.isSecretName(name), name)
        }
        for name in ["max_tokens", "passed", "author", "tokenizer", "keyboard", "monkey", "path", "accessibility", "secretary"] {
            XCTAssertFalse(LogRedaction.isSecretName(name), name)
        }
        for host in ["localhost", "192.168.1.5", "10.0.0.1", "127.0.0.1", "adas-mac.local", "router.home.arpa", "fd12:3456::1", "proxy"] {
            XCTAssertTrue(PrivateShapes.isLocalHost(host), host)
        }
        for host in ["api.githubcopilot.com", "api.anthropic.com", "8.8.8.8", "openrouter.ai"] {
            XCTAssertFalse(PrivateShapes.isLocalHost(host), host)
        }
    }

    func testAdversarialLinearTimeAndAttackPayloads() {
        continueAfterFailure = false
        for unit in ["0123456789abcdef", "a.b-c_d+e%", "eyJhbGciOi", "ab.ab.ab.ab.", "key=ab key=ab ", "x:", "A1B2C3D4E5F6G7H8", "fd12:"] {
            let input = String(repeating: unit, count: (256 * 1024) / unit.utf8.count)
            var start = Date()
            _ = defaultRedaction.text(input, limit: 1024)
            XCTAssertLessThan(Date().timeIntervalSince(start), 0.1, unit)
            start = Date()
            _ = defaultRedaction.redacted(input)
            XCTAssertLessThan(Date().timeIntervalSince(start), 2, unit)
        }

        for text in [#"{"apiKey": "q9w8e7r6t5y4u3i2", "password": "hunter2hunter2"}"#,
                     #"{\"apiKey\":\"q9w8e7r6t5y4u3i2\",\"password\":\"hunter2hunter2\"}"#,
                     #"password = "correct horse battery staple""#, #"PASSWORD='hunter2hunter2'"#]
        {
            let kept = defaultRedaction.redacted(text)
            for s in ["q9w8e7r6t5y4u3i2", "hunter2hunter2", "horse battery"] {
                XCTAssertFalse(kept.contains(s), s)
            }
        }

        let output = """
        {"authToken": "a1b2c3d4e5f6", "apiToken": "tok123456789", "sessionToken": "sess98765432"}
        {"secretKey": "sk123456789", "privateKey": "pk123456789", "apiSecret": "as123456789"}
        AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY
        DB_PASS=dbpass5551234 MYSQL_PASSWORD=mysql5551234 GITLAB_TOKEN=gltok5551234
        mysql --password hunter3hunter3 --user root
        curl -u admin:curlpass5551234 https://example.com
        Cookie: session=cookie5551234; theme=dark
        Set-Cookie: id=setcookie5551234; Path=/
        Authorization: token 0123456789abcdef0123456789abcdef01234567
        xai-\(String(repeating: "x1", count: 20)) glpat-\(String(repeating: "g2", count: 12))
        hf_\(String(repeating: "h3", count: 15)) gsk_\(String(repeating: "q4", count: 15))
        sk_live_\(String(repeating: "s5", count: 12)) rk_live_\(String(repeating: "r6", count: 12))
        UDID 00008030-00112233445566AA and \(String(repeating: "a1b2c3d4e5", count: 4))
        serial AB12CD34EF56, MAC 02:00:00:00:00:01
        ssh to 192.168.1.20, 10.0.0.5:2222 and fe80::1c2b:3a4d:5e6f:7a8b%en0
        Adas-iPhone.local and router.home.arpa, /home/someone/x
        /private/preboot/6F8C2E1A9B3D4C5E6F708192A3B4C5D6/jb-AbCd1234/procursus
        """
        let kept = defaultRedaction.redacted(output)
        for leaked in ["a1b2c3d4e5f6", "tok123456789", "sess98765432", "sk123456789", "pk123456789", "as123456789",
                       "wJalrXUtnFEMI", "dbpass5551234", "mysql5551234", "gltok5551234", "hunter3hunter3", "curlpass5551234",
                       "cookie5551234", "setcookie5551234", "0123456789abcdef0123", "x1x1x1", "g2g2g2", "h3h3h3", "q4q4q4", "s5s5s5", "r6r6r6",
                       "00008030-00112233445566AA", "a1b2c3d4e5a1b2c3d4e5", "AB12CD34EF56", "02:00:00:00:00:01", "192.168.1.20",
                       "10.0.0.5", "fe80::1c2b", "Adas-iPhone", "router.home.arpa", "someone", "6F8C2E1A9B3D4C5E", "AbCd1234"]
        {
            XCTAssertFalse(kept.contains(leaked), "\(leaked) survived")
        }
        XCTAssertTrue(kept.contains("--user root"))
        XCTAssertTrue(defaultRedaction.redacted("max_tokens: 4000, passed: 1234, author: Lakr").contains("max_tokens: 4000, passed: 1234"))
        XCTAssertEqual(defaultRedaction.redacted("clang listened on 127.0.0.1, CLT 15.3"), "clang listened on 127.0.0.1, CLT 15.3")
    }
}
