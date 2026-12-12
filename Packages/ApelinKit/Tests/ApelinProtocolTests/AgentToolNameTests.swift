import ApelinProtocol
import XCTest

final class AgentToolNameTests: XCTestCase {
    private static let projectLocalPrefixes = ["file_", "shell_", "git_"]

    func testEveryToolUsesApelinNamespaceOrProjectLocalPrefix() {
        var matchedLocalPrefixes: Set<String> = []
        for tool in AgentToolName.allCases {
            let name = tool.rawValue
            let segments = name.split(separator: "_", omittingEmptySubsequences: false)
            XCTAssertFalse(segments.contains(where: \.isEmpty), "\(name) has an empty segment")
            if name.hasPrefix("apelin_") {
                XCTAssertGreaterThanOrEqual(
                    segments.count,
                    3,
                    "\(name) must follow apelin_<scope>_<verb>",
                )
            } else if let prefix = Self.projectLocalPrefixes.first(where: { name.hasPrefix($0) }) {
                matchedLocalPrefixes.insert(prefix)
                XCTAssertGreaterThanOrEqual(
                    segments.count,
                    2,
                    "\(name) must follow <domain>_<verb>",
                )
            } else {
                XCTFail("\(name) must start with apelin_ or a project-local prefix (\(Self.projectLocalPrefixes.joined(separator: ", ")))")
            }
        }
        XCTAssertEqual(matchedLocalPrefixes, Set(Self.projectLocalPrefixes))
    }
}
