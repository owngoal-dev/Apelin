import ApelinProtocol
import Foundation

/// The frames taken from an attached video. The video file is the attachment's `data`, empty when it was too large to send.
struct ComposerVideo: Codable, Hashable, Sendable {
    struct Frame: Codable, Hashable, Sendable {
        var time: Double
        var data: Data
    }

    var duration: Double?
    var frames: [Frame]
}

/// Which moments of a video become frames, and what they are called.
enum VideoFramePlan {
    static let longestSide = 1280
    static let shortestGap = 0.5
    private static let maximumStemLength = 80

    /// The middle of equal stretches, so no frame is the first or last black one; a clip of unknown length gives its start.
    static func times(duration: Double?) -> [Double] {
        guard let duration, duration.isFinite, duration > 0 else { return [0] }
        let count = max(1, min(AgentVideoPart.maximumFrames, Int(min(duration / shortestGap, 1000))))
        return (0 ..< count).map { duration * (Double($0) + 0.5) / Double(count) }
    }

    /// How far a frame may be from its moment without reaching its neighbour's.
    static func tolerance(duration: Double?, count: Int) -> Double? {
        guard let duration, duration.isFinite, duration > 0, count > 0 else { return nil }
        return duration / Double(count) / 4
    }

    static func timeText(_ seconds: Double) -> String {
        let tenths = Int((min(max(0, seconds.isFinite ? seconds : 0), 1_000_000) * 10).rounded())
        return String(format: "%dm%02d.%ds", locale: Locale(identifier: "en_US_POSIX"), tenths / 600, tenths % 600 / 10, tenths % 10)
    }

    static func frameName(video name: String, time: Double) -> String {
        let stem = (name as NSString).deletingPathExtension
        return "\(stem.prefix(maximumStemLength)) at \(timeText(time)).jpg"
    }

    /// An export worth starting: its estimate fits, or could with the slack an estimate has. Zero means no estimate.
    static func isWorthExporting(estimatedBytes: Int64, limit: Int) -> Bool {
        estimatedBytes <= Int64(limit) + Int64(limit) / 10
    }
}

extension ComposerAttachment {
    /// One file on the wire.
    struct WirePart {
        var file: ComposerAttachment
        var video: AgentVideoPart?
    }

    /// The files these attachments travel as, with frames left out evenly when they would pass the descriptor limit.
    static func wireParts(of attachments: [Self]) -> [WirePart] {
        let videos = attachments.count(where: { $0.video != nil })
        let files = attachments.count(where: { $0.video == nil || !$0.data.isEmpty })
        let room = videos == 0 ? 0 : max(1, (WorkerChannel.maximumDescriptors - files) / videos)
        return attachments.flatMap { $0.wireParts(maximumFrames: min(room, AgentVideoPart.maximumFrames)) }
    }

    /// The first part keeps this attachment's `id`, so the sent row and its echo are the same attachment.
    private func wireParts(maximumFrames: Int) -> [WirePart] {
        guard let video else { return [WirePart(file: self)] }
        let group = UUID().uuidString
        var parts: [WirePart] = []
        if !data.isEmpty {
            parts.append(WirePart(file: Self(id: id, name: name, data: data), video: AgentVideoPart(id: group, name: name, duration: video.duration)))
        }
        for frame in AgentVideoPart.evenly(video.frames, keeping: maximumFrames) {
            parts.append(WirePart(
                file: Self(id: parts.isEmpty ? id : UUID(), name: VideoFramePlan.frameName(video: name, time: frame.time), data: frame.data, isImage: true),
                video: AgentVideoPart(id: group, name: name, duration: video.duration, time: frame.time),
            ))
        }
        return parts
    }

    /// Reads saved files back, putting each video and its frames together again.
    static func merging(_ files: [AgentAttachment], read: (AgentAttachment) -> Self?) -> [Self] {
        var merged: [Self] = []
        var videos: [String: Int] = [:]
        for file in files {
            guard let item = read(file) else { continue }
            guard let part = file.video else { merged.append(item); continue }
            let index = videos[part.id] ?? merged.count
            if index == merged.count {
                videos[part.id] = index
                merged.append(Self(id: item.id, name: part.name, data: Data(), video: ComposerVideo(duration: part.duration, frames: [])))
            }
            if let time = part.time {
                merged[index].video?.frames.append(.init(time: time, data: item.data))
            } else {
                merged[index].data = item.data
            }
        }
        return merged
    }
}
