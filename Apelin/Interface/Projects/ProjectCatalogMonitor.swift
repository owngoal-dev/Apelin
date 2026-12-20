import ApelinCore
import Darwin
import Foundation

/// Watches the Projects catalog off the main thread without opening per-project directory write descriptors.
final class ProjectCatalogMonitor: @unchecked Sendable {
    private static let maximumManifestWatches = 64

    private let queue = DispatchQueue(label: "wiki.qaq.apelin.projects.monitor", qos: .utility)
    private var sources: [DispatchSourceFileSystemObject] = []
    private var pending: DispatchWorkItem?
    private let rootPath: String
    private let projectsPath: String

    init(folder: DataFolder = .app) {
        rootPath = folder.root.path
        projectsPath = folder.projects.path
    }

    deinit {
        pending?.cancel()
        let activeSources = sources
        queue.async {
            activeSources.forEach { $0.cancel() }
        }
    }

    func start() {
        queue.async { [weak self] in
            self?.updateWatches()
        }
    }

    private func updateWatches() {
        sources.forEach { $0.cancel() }
        sources = []
        var paths: [(path: String, mask: DispatchSource.FileSystemEvent)] = []
        if let resolvedRoot = CanonicalPath.resolve(rootPath) {
            paths.append((resolvedRoot, [.write, .rename, .delete]))
        }
        if let projects = CanonicalPath.resolve(projectsPath) {
            paths.append((projects, [.write, .rename, .delete]))
            let entries = ((try? FileManager.default.contentsOfDirectory(atPath: projects)) ?? []).sorted()
            var manifestCount = 0
            for name in entries where manifestCount < Self.maximumManifestWatches {
                guard ProjectName.validate(name) == nil,
                      let folder = CanonicalPath.resolve(projects + "/" + name), folder == projects + "/" + name
                else { continue }
                if let manifest = CanonicalPath.resolve(folder + "/apelin-project.json"), manifest == folder + "/apelin-project.json" {
                    paths.append((manifest, [.write, .rename, .delete, .attrib]))
                    manifestCount += 1
                }
            }
        }
        for entry in paths {
            let descriptor = open(entry.path, O_EVTONLY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: descriptor, eventMask: entry.mask, queue: queue)
            source.setEventHandler { [weak self] in self?.changed() }
            source.setCancelHandler { close(descriptor) }
            sources.append(source)
            source.resume()
        }
    }

    private func changed() {
        pending?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.updateWatches()
            Task { [weak self] in
                await ProjectSummary.invalidateCacheAndWait()
                guard self != nil else { return }
                await MainActor.run {
                    NotificationCenter.default.post(name: .apelinProjectsChanged, object: nil)
                }
            }
        }
        pending = work
        queue.asyncAfter(deadline: .now() + 0.25, execute: work)
    }
}
