// Copied from Irisin (MIT, OwnGoal Studio):
// Packages/AptRepository/Tests/AptRepositoryTests/DebianVersionTests.swift.

import ApelinDebian
import Foundation
import Testing

struct DebianVersionTests {
    @Test func `validity and canonical form`() {
        for v in ["1", "1.0", "1.0-1", "1:1.0", "1:1.0-1", "0:0", "1.0~beta1", "1.0+dfsg-1", "2.30-1ubuntu1", "1.2.3~rc1-0+deb10u1", "1.0-1-1", "0.0.0.1", "1:2:3-4", "abc", "a-1", "~", "1.0.0~", "99999999999999", " 1.0\n"] {
            #expect(DebianVersion.isValid(v), "\(v)")
        }
        for v in ["", " ", "1 0", "1:", ":1", "a:1", "-1:1", "1-", "1.0-", "1.0-a-", "1:-1", "1 :0", "1.0-1:2"] {
            #expect(!DebianVersion.isValid(v), "\(v.debugDescription)")
        }
        #expect(DebianVersion.canonical("0:1.0") == "1.0" && DebianVersion.canonical("+2:1.0-1") == "2:1.0-1")
    }

    @Test func `ordering rules and total order`() {
        let lessPairs = [
            ("1.0", "1:0.1"), ("1:9.9", "2:0.1"), ("1:1.0-1", "2:1.0-1"),
            ("1.9", "1.10"), ("1.09", "1.10"), ("1.0", "1.0.0"), ("1", "1.0"), ("2", "10"), ("1.1", "1.1.1"), ("0.9.9", "1"),
            ("99999999999999999999", "100000000000000000000"),
            ("1.0~", "1.0"), ("1.0~~", "1.0~"), ("1.0~beta", "1.0"), ("1.0~beta1", "1.0~beta2"), ("1.0~rc1", "1.0~rc1+1"),
            ("1.0~~a", "1.0~a"), ("1.0~a", "1.0"), ("1.0-1~bpo1", "1.0-1"),
            ("1.0a", "1.0+"), ("1.0a", "1.0."), ("1.0", "1.0a"), ("1.0a", "1.0b"), ("1.0Z", "1.0a"), ("1.0+", "1.0."),
            ("1:1.0.", "1:1.0:"), ("0~2022", "0~bzr2014"),
            ("1.0-1", "1.0-2"), ("1.0-1", "1.0-1.1"), ("1.0", "1.0-1"), ("1.0-9", "1.0-10"), ("1.0-1-1", "1.0-1-2"),
            ("1.0-1-1", "1.0-2-0"), ("1.0-1~", "1.0-1"),
            ("1.2.3", "1.2.3a"), ("1.2.3a", "1.2.4"), ("1.2a3", "1.2a10"), ("1.2a10", "1.2b1"),
            ("2.0+git20200101", "2.0+git20200102"), ("2.0+git", "2.0+git1"), ("1.0+dfsg", "1.0+dfsg1"), ("1.0-1+deb9u1", "1.0-1+deb10u1"),
        ]
        for (a, b) in lessPairs {
            #expect(DebianVersion.compare(a, b) < 0 && DebianVersion.compare(b, a) > 0, "\(a) < \(b)")
        }
        for (a, b) in [("0:1.0", "1.0"), ("1.09", "1.9"), ("1.0", "1.00"), ("1.0-0", "1.0-00"), ("", "1"), ("1 0", "1")] {
            #expect(DebianVersion.compare(a, b) == 0 && DebianVersion.compare(b, a) == 0, "\(a) == \(b)")
        }
        let ascending = [
            "0.9~", "0.9", "1~~", "1~", "1~a", "1", "1a", "1+", "1.0~beta1", "1.0~beta2", "1.0~rc1", "1.0",
            "1.0-1~bpo1", "1.0-1", "1.0-1+deb9u1", "1.0-1+deb10u1", "1.0-2", "1.0.1", "1.1", "1.9", "1.10", "2", "10", "1:0", "1:1.0", "2:0",
        ]
        for i in ascending.indices {
            for j in ascending.indices {
                let cmp = DebianVersion.compare(ascending[i], ascending[j])
                #expect((i < j && cmp < 0) || (i > j && cmp > 0) || (i == j && cmp == 0))
            }
        }
    }

    /// Compares every recorded `dpkg --compare-versions` verdict in `Fixtures/dpkg-pairs.txt`.
    @Test func `agrees with dpkg on recorded pairs`() throws {
        let url = try #require(Bundle.module.url(forResource: "dpkg-pairs", withExtension: "txt", subdirectory: "Fixtures"))
        var compared = 0
        var disagreements: [String] = []
        for line in try String(contentsOf: url, encoding: .utf8).split(separator: "\n") where !line.hasPrefix("#") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            let (a, b, verdict) = (fields[0], fields[1], fields[2])
            let valid = DebianVersion.isValid(a) && DebianVersion.isValid(b)
            if verdict == "invalid" || !valid {
                if (verdict == "invalid") == valid {
                    disagreements.append("validity \(a.debugDescription) / \(b.debugDescription): dpkg \(verdict)")
                }
                continue
            }
            compared += 1
            let result = DebianVersion.compare(a, b)
            let actual = result < 0 ? "lt" : (result > 0 ? "gt" : "eq")
            if actual != verdict {
                disagreements.append("\(a.debugDescription) vs \(b.debugDescription): dpkg \(verdict), we \(actual)")
            }
        }
        #expect(compared > 2000)
        #expect(disagreements.isEmpty, "\(disagreements.prefix(20).joined(separator: "\n"))")
    }
}
