import ApelinCore
import ApelinProtocol
import ImageIO
import UIKit

struct ProjectSummary: Hashable, Sendable {
    static func load() async throws -> [ProjectSummary] {
        let folder = DataFolder.app
        return try await Task.detached {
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
        }.value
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

    static func image(for project: ProjectSummary) -> UIImage? {
        if let folder = DataFolder.app.project(named: project.name), let own = thumbnail(of: folder.appendingPathComponent(fileName)) {
            return rounded(own)
        }
        return image(for: project.kind)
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
        let (image, side): (UIImage, CGFloat)
        if let folder = DataFolder.app.project(named: project.name), let own = thumbnail(of: folder.appendingPathComponent(fileName)) {
            (image, side) = (rounded(own), 24)
        } else if let fallback = self.image(for: project.kind) {
            (image, side) = (fallback, 28)
        } else {
            return nil
        }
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
