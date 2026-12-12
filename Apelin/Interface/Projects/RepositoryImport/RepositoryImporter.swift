import ApelinCore
import ApelinProtocol
import UIKit

struct RepositoryImportFailure: Error {
    var message: String
    var reason: String?
    var leftProject: String?
}

@MainActor
enum RepositoryImporter {
    static let workspaceTemplate = "wiki.qaq.apelin.workspace/empty"
    static let discardWait: Duration = .seconds(15)

    static func run(
        _ request: RepositoryImportPlan.Request,
        name: String,
        update: @escaping @MainActor (ProgressCard.Status) -> Void,
    ) async throws -> ProjectSummary {
        let service = ApelinService.app
        // Run each host request in an uncancelled task so any created project is always known for cleanup.
        let created = try await Task {
            try await service.projectCreate(ProjectCreateRequest(templateID: workspaceTemplate, name: name, automaticallyName: false))
        }.value
        var clone: TaskHandle?
        var projectID = created.projectID
        do {
            try Task.checkCancellation()
            let handle = try await Task {
                try await service.gitCloneInto(GitCloneIntoRequest(projectID: created.projectID, url: request.address, branch: request.branch))
            }.value
            clone = handle
            projectID = try await follow(handle, update: update) ?? created.projectID
        } catch {
            // Uncancelled task so cancellation of the import never cuts off workspace cleanup.
            let removed = await Task { [clone] in await discard(created, clone: clone) }.value
            if error is CancellationError, removed {
                throw error
            }
            var failure = error as? RepositoryImportFailure ?? RepositoryImportFailure(
                message: error is CancellationError ? String(localized: "The task was cancelled.") : error.readableMessage,
                reason: (error as? ApelinError)?.reason?.rawValue,
            )
            failure.leftProject = removed ? nil : created.name
            throw failure
        }
        return ProjectSummary(name: created.name, kind: .workspace, displayName: created.name, projectID: projectID)
    }

    private static func follow(_ handle: TaskHandle, update: @escaping @MainActor (ProgressCard.Status) -> Void) async throws -> String? {
        var progress = EnvironmentTaskProgress(work: .repositoryImport)
        var reason: String?
        var projectID: String?
        for try await event in ApelinService.app.events(of: handle) {
            progress.apply(event)
            if event.kind == TaskEvent.stateKind {
                reason = event.payload?["reason"]?.stringValue
                projectID = event.payload?["result"]?["projectID"]?.stringValue ?? projectID
            } else if event.kind == "result" {
                projectID = event.payload?["projectID"]?.stringValue ?? projectID
            }
            update(ProgressCard.Status(subtitle: progress.stage.map(EnvironmentTaskProgress.activeTitle(of:)) ?? "", fraction: progress.fraction))
        }
        try Task.checkCancellation()
        guard progress.state == .succeeded else {
            throw RepositoryImportFailure(message: EnvironmentTaskProgress.readableDetail(progress.outcomeMessage), reason: reason)
        }
        return projectID
    }

    private static func discard(_ created: ProjectCreateResponse, clone: TaskHandle?) async -> Bool {
        let service = ApelinService.app
        if let clone {
            try? await service.environmentCancel(taskID: clone.taskID)
            let ended = await withTaskGroup(of: Bool.self) { group in
                group.addTask {
                    do { for try await _ in service.events(of: clone) {} } catch {}
                    return true
                }
                // sleep-cancellation: TaskGroup timeout racer; group.cancelAll() only runs after a winner is picked
                group.addTask { try? await Task.sleep(for: discardWait); return false }
                let first = await group.next() ?? false
                group.cancelAll()
                return first
            }
            guard ended else { return false }
        }
        return await (try? service.projectDelete(ProjectDeleteRequest(projectID: created.projectID, projectName: created.name))) != nil
    }
}
