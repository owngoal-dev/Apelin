import ApelinCore
import ApelinProtocol
import Foundation

enum CompletedBuilds {
    private struct BuildResult: Decodable { let succeeded: Bool }

    static func count(in events: [TaskEvent]) -> Int {
        events.filter(isCompletedBuild).count
    }

    static func isCompletedBuild(_ event: TaskEvent) -> Bool {
        guard event.kind == "toolResult",
              let payload = event.payload,
              payload["tool"]?.stringValue == AgentToolName.projectBuild.rawValue,
              payload["isError"]?.boolValue != true,
              let output = payload["output"]?.stringValue,
              let result = try? JSONDecoder().decode(BuildResult.self, from: Data(output.utf8))
        else { return false }
        return result.succeeded
    }
}
