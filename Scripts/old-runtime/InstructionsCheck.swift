// Loads custom instructions the way the chat's page does, on the oldest runtime (issue #121):
// both the page's present loading and the one it had through 0.4.20.
import Foundation

struct Reading: Sendable {
    var allChats: CustomInstructionsStore.Loaded
    var project: CustomInstructionsStore.Loaded?
    var fileName: String?
    var fileText = ""
}

final class Page: NSObject {
    private struct TupleReading: Sendable {
        var allChats: CustomInstructionsStore.Loaded
        var project: CustomInstructionsStore.Loaded?
        var file: (file: String, text: String)?
    }

    let store: CustomInstructionsStore, projectID: String?, projectRoot: String?

    init(store: CustomInstructionsStore, projectID: String?, projectRoot: String?) {
        self.store = store
        self.projectID = projectID
        self.projectRoot = projectRoot
    }

    func present() async throws -> String {
        let (store, projectID, projectRoot) = (store, projectID, projectRoot)
        let reading = try await Task.detached { () -> Reading in
            var reading = try Reading(allChats: store.load(.allChats))
            if let projectID {
                reading.project = try store.load(.project(projectID))
            }
            if let projectRoot, let found = ProjectInstructionsFile.read(projectRoot: projectRoot) {
                reading.fileName = found.file
                reading.fileText = found.text
            }
            return reading
        }.value
        return [reading.allChats.text, reading.project?.text ?? "-", reading.fileName ?? "-", reading.fileText].joined(separator: "|")
    }

    func former() async throws -> String {
        let (store, projectID, projectRoot) = (store, projectID, projectRoot)
        let read = await Task.detached { () -> Result<TupleReading, Error> in
            Result {
                var reading = try TupleReading(allChats: store.load(.allChats))
                if let projectID {
                    reading.project = try store.load(.project(projectID))
                }
                if let projectRoot {
                    reading.file = ProjectInstructionsFile.read(projectRoot: projectRoot)
                }
                return reading
            }
        }.value
        let reading = try read.get()
        return [reading.allChats.text, reading.project?.text ?? "-", reading.file?.file ?? "-", reading.file?.text ?? ""].joined(separator: "|")
    }
}

setvbuf(stdout, nil, _IONBF, 0)
let done = DispatchSemaphore(value: 0)
var failed = false
Task.detached {
    do {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let folder = root.appendingPathComponent("Projects/Demo", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = CustomInstructionsStore(root: root)
        let long = String(repeating: "请始终使用中文回复，", count: 190)
        for (title, saves) in [("empty", false), ("saved", true)] {
            if saves {
                try store.save(long, for: .allChats, replacing: "")
                try store.save("Keep it small.", for: .project("project-1A2B3C4D"), replacing: "")
                try Data("# Notes".utf8).write(to: folder.appendingPathComponent("AGENTS.md"))
            }
            for (id, path) in [(nil, nil), ("project-1A2B3C4D", CanonicalPath.resolve(folder.path))] as [(String?, String?)] {
                let page = Page(store: store, projectID: id, projectRoot: path)
                let expected = [saves ? long : "", id == nil ? "-" : saves ? "Keep it small." : "", id != nil && saves ? "AGENTS.md" : "-", id != nil && saves ? "# Notes" : ""].joined(separator: "|")
                for (name, load) in [("present", page.present), ("former", page.former)] {
                    let right = try await load() == expected
                    print("\(title), \(id == nil ? "no project" : "project"), \(name) loading: \(right ? "ok" : "wrong")")
                    failed = failed || !right
                }
            }
        }
    } catch {
        print("error: \(error)")
        failed = true
    }
    done.signal()
}

done.wait()
exit(failed ? 1 : 0)
