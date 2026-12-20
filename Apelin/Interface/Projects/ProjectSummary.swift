import ApelinCore
import ApelinProtocol
import ImageIO
import UIKit

private actor ProjectSummaryCache {
    static let shared = ProjectSummaryCache()

    private var cached: [ProjectSummary]?
    private var inFlight: Task<[ProjectSummary], Error>?
    private var generation: UInt64 = 0

    func invalidate() {
        generation &+= 1
        cached = nil
        inFlight = nil
    }

    func load(forceRefresh: Bool) async throws -> [ProjectSummary] {
        if !forceRefresh, let cached {
            return cached
        }
        if !forceRefresh, let inFlight {
            return try await inFlight.value
        }
        if forceRefresh {
            generation &+= 1
            inFlight = nil
        }
        let startGeneration = generation
        let task = Task.detached(priority: .userInitiated) {
            try ProjectSummary.scanDisk()
        }
        inFlight = task
        do {
            let projects = try await task.value
            if generation == startGeneration {
                cached = projects
            }
            if inFlight == task {
                inFlight = nil
            }
            return projects
        } catch {
            if inFlight == task {
                inFlight = nil
            }
            throw error
        }
    }
}

struct ProjectSummary: Hashable, Sendable {
    static func invalidateCache() {
        Task { await ProjectSummaryCache.shared.invalidate() }
    }

    static func invalidateCacheAndWait() async {
        await ProjectSummaryCache.shared.invalidate()
    }

    static func load(forceRefresh: Bool = false) async throws -> [ProjectSummary] {
        try await ProjectSummaryCache.shared.load(forceRefresh: forceRefresh)
    }

    fileprivate static func scanDisk() throws -> [ProjectSummary] {
        let folder = DataFolder.app
        try folder.makeLevels(to: folder.projects)
        guard let projectsPath = CanonicalPath.resolve(folder.projects.path) else { throw CocoaError(.fileReadNoSuchFile) }
        return try FileManager.default.contentsOfDirectory(atPath: folder.projects.path).sorted().compactMap { name in
            guard let url = folder.project(named: name), let root = CanonicalPath.resolve(url.path), root == projectsPath + "/" + name,
                  let manifest = CanonicalPath.resolve(root + "/apelin-project.json"), manifest == root + "/apelin-project.json",
                  let data = try? Data(contentsOf: URL(fileURLWithPath: manifest)),
                  let document = try? JSONCoding.decode(JSONValue.self, from: data),
                  document["projectID"]?.stringValue != nil
            else { return nil }
            let kind: DevelopmentExtensionKind = switch document["kind"]?.stringValue {
            case "app": .app
            case "tweak": .tweak
            case "cli": .commandLineTool
            case "preferences": .preferenceBundle
            default: .workspace
            }
            return ProjectSummary(
                name: name, kind: kind, displayName: document["displayName"]?.stringValue,
                projectID: document["projectID"]?.stringValue, automaticallyNamed: document["autoName"]?.boolValue == true,
                buildMethod: ProjectBuildMethod(manifest: document),
                created: (try? FileManager.default.attributesOfItem(atPath: root))?[.creationDate] as? Date,
            )
        }
    }

    let name: String
    let kind: DevelopmentExtensionKind
    var displayName, projectID: String?
    var automaticallyNamed = false
    var buildMethod = ProjectBuildMethod.missingDescription
    var created: Date?

    var displayTitle: String {
        displayName.flatMap { ProjectDisplayName.isValid($0) ? $0 : nil } ?? name
    }

    var kindName: String {
        kind.displayName
    }
}

extension DevelopmentExtensionKind {
    static let displayOrder: [DevelopmentExtensionKind] = [.workspace, .app, .tweak, .commandLineTool, .preferenceBundle]

    var displayName: String {
        switch self {
        case .workspace: String(localized: "Workspace")
        case .app: String(localized: "App")
        case .tweak: String(localized: "Tweak")
        case .commandLineTool: String(localized: "Command-Line Tool")
        case .preferenceBundle: String(localized: "Preference Bundle")
        }
    }
}

enum ProjectIcon {
    static let fileName = "apelin-icon.png"

    private final class CachedEntry {
        let mtime: TimeInterval
        let size: Int64
        let image: UIImage

        init(mtime: TimeInterval, size: Int64, image: UIImage) {
            self.mtime = mtime
            self.size = size
            self.image = image
        }
    }

    private static let rowCache: NSCache<NSString, CachedEntry> = {
        let cache = NSCache<NSString, CachedEntry>()
        cache.countLimit = 128
        return cache
    }()

    private static let menuCache: NSCache<NSString, CachedEntry> = {
        let cache = NSCache<NSString, CachedEntry>()
        cache.countLimit = 64
        return cache
    }()

    static func image(for project: ProjectSummary) -> UIImage? {
        if let folder = DataFolder.app.project(named: project.name) {
            let iconURL = folder.appendingPathComponent(fileName)
            if let stamp = fileStamp(at: iconURL.path) {
                let key = project.name as NSString
                if let cached = rowCache.object(forKey: key), cached.mtime == stamp.mtime, cached.size == stamp.size {
                    return cached.image
                }
                if let own = thumbnail(of: iconURL) {
                    let rendered = rounded(own)
                    rowCache.setObject(CachedEntry(mtime: stamp.mtime, size: stamp.size, image: rendered), forKey: key)
                    return rendered
                }
            }
        }
        return image(for: project.kind)
    }

    private static func fileStamp(at path: String) -> (mtime: TimeInterval, size: Int64)? {
        var info = stat()
        guard lstat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let mtime = Double(info.st_mtimespec.tv_sec) + Double(info.st_mtimespec.tv_nsec) / 1_000_000_000
        return (mtime, Int64(info.st_size))
    }

    private static func thumbnail(of url: URL) -> UIImage? {
        let scale: CGFloat = 3
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 36 * scale,
              ] as CFDictionary)
        else { return nil }
        return UIImage(cgImage: image, scale: scale, orientation: .up)
    }

    static func image(for kind: DevelopmentExtensionKind) -> UIImage? {
        let name = switch kind {
        case .workspace, .commandLineTool: "ProjectIconTool"
        case .app: "ProjectIconApp"
        case .tweak: "ProjectIconTweak"
        case .preferenceBundle: "ProjectIconPreferences"
        }
        return UIImage(named: name)
    }

    static func menuImage(for project: ProjectSummary) -> UIImage? {
        let key = "\(project.name):\(project.kind.rawValue)" as NSString
        if let folder = DataFolder.app.project(named: project.name) {
            let iconURL = folder.appendingPathComponent(fileName)
            if let stamp = fileStamp(at: iconURL.path) {
                if let cached = menuCache.object(forKey: key), cached.mtime == stamp.mtime, cached.size == stamp.size {
                    return cached.image
                }
                if let own = thumbnail(of: iconURL) {
                    let rendered = renderMenuImage(rounded(own), side: 24)
                    menuCache.setObject(CachedEntry(mtime: stamp.mtime, size: stamp.size, image: rendered), forKey: key)
                    return rendered
                }
            }
        }
        let kindKey = "kind:\(project.kind.rawValue)" as NSString
        if let cached = menuCache.object(forKey: kindKey) {
            return cached.image
        }
        guard let fallback = image(for: project.kind) else { return nil }
        let rendered = renderMenuImage(fallback, side: 28)
        menuCache.setObject(CachedEntry(mtime: 0, size: 0, image: rendered), forKey: kindKey)
        return rendered
    }

    private static func renderMenuImage(_ image: UIImage, side: CGFloat) -> UIImage {
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        return UIGraphicsImageRenderer(bounds: bounds).image { _ in image.draw(in: bounds) }.withRenderingMode(.alwaysOriginal)
    }

    private static func rounded(_ image: UIImage) -> UIImage {
        let side = min(image.size.width, image.size.height)
        let bounds = CGRect(x: 0, y: 0, width: side, height: side)
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        return UIGraphicsImageRenderer(bounds: bounds, format: format).image { _ in
            UIBezierPath(roundedRect: bounds, cornerRadius: side * 0.2237).addClip()
            image.draw(in: bounds)
        }
    }
}
