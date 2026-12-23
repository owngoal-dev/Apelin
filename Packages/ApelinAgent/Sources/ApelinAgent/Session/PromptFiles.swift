import struct ApelinProtocol.AgentVideoPart
import Foundation
import KWWKAI

/// A file sent with a user message.
struct PromptFile: Sendable {
    var name, mimeType: String
    var data: Data
    var video: AgentVideoPart?

    var isImage: Bool {
        mimeType.hasPrefix("image/")
    }
}

/// Chooses which images a message shows the model, and says in words which frames of a video they are (issue #121).
struct PromptImages {
    /// kwwk keeps this many images per request and drops the oldest beyond it, which would cut the start off a video.
    /// Mirrors `ProviderImageBudget`, which is not public: a provider missing here only gets fewer frames.
    static func limit(for model: Model) -> Int {
        if let limit = model.compat?.maxImagesPerRequest {
            return max(0, limit)
        }
        let roomy: Set = ["anthropic", "amazon-bedrock", "openai", "openai-codex", "chatgpt-codex", "google", "google-vertex", "openrouter"]
        return roomy.contains(model.behaviorProvider) ? 90 : 5
    }

    private(set) var images: [ImageContent] = []
    private(set) var note: String?

    init(_ files: [PromptFile], limit: Int) {
        var groups: [(video: AgentVideoPart, frames: [Int], hasFile: Bool)] = []
        for (index, file) in files.enumerated() {
            guard let part = file.video else { continue }
            let group = groups.firstIndex { $0.video.id == part.id } ?? groups.count
            if group == groups.count {
                groups.append((part, [], false))
            }
            if part.time == nil {
                groups[group].hasFile = true
            } else if file.isImage {
                groups[group].frames.append(index)
            }
        }
        let pictures = files.count(where: { $0.isImage && $0.video == nil })
        let share = groups.isEmpty ? 0 : max(0, limit - pictures) / groups.count
        var held: Set<Int> = []
        var lines: [String] = []
        for group in groups {
            let shown = AgentVideoPart.evenly(group.frames, keeping: share)
            let kept = group.frames.filter { !shown.contains($0) }
            held.formUnion(kept)
            func moments(_ frames: [Int]) -> String {
                frames.map { Self.seconds(files[$0].video?.time ?? 0) }.joined(separator: ", ")
            }
            var line = "\(group.video.name) is a video" + (group.video.duration.map { " of \(Self.seconds($0))" } ?? "") + "."
            if !shown.isEmpty {
                line += " Its frames at \(moments(shown)) are attached here as images, in that order."
            }
            if !kept.isEmpty {
                line += " \(shown.isEmpty ? "Its" : "Its other") frames, at \(moments(kept)), are only in the workspace; file_read shows them."
            }
            if !group.hasFile {
                line += " The video file itself was too large to attach."
            }
            lines.append(line)
        }
        note = lines.isEmpty ? nil : lines.joined(separator: "\n")
        images = files.enumerated().filter { $0.element.isImage && !held.contains($0.offset) }
            .map { ImageContent(data: $0.element.data.base64EncodedString(), mimeType: $0.element.mimeType) }
    }

    private static func seconds(_ value: Double) -> String {
        String(format: "%.1f s", locale: Locale(identifier: "en_US_POSIX"), value.isFinite ? value : 0)
    }
}
