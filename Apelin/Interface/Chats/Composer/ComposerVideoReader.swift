import ApelinProtocol
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Turns a video file into an attachment: frames for the model, and the video itself when it fits.
enum ComposerVideoReader {
    enum Stage: Sendable { case frames(Double), compressing(Double) }

    private static let frameQuality = 0.7
    private static let progressInterval: UInt64 = 200_000_000
    private static let presets = [
        AVAssetExportPreset1280x720, AVAssetExportPreset960x540, AVAssetExportPreset640x480,
        AVAssetExportPresetMediumQuality, AVAssetExportPresetLowQuality,
    ]

    /// `file` is the caller's own copy in a folder of its own; an export is written beside it. The attachment has no `data`
    /// when even an export was too large, and there is none for a file that holds no picture.
    static func read(_ file: URL, limit: Int, onStage: @escaping @Sendable (Stage) async -> Void) async throws -> ComposerAttachment? {
        let asset = AVURLAsset(url: file)
        let hasPicture = await (try? asset.loadTracks(withMediaType: .video))?.isEmpty == false
        let duration = await hasPicture ? (try? asset.load(.duration)).flatMap { $0.isNumeric && $0.seconds > 0 ? $0.seconds : nil } : nil
        let frames = hasPicture ? try await frames(of: asset, duration: duration, onStage: onStage) : []
        try Task.checkCancellation()

        let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? .max
        let name = file.lastPathComponent
        guard !frames.isEmpty else {
            guard size <= limit else {
                throw ApelinError(.badRequest, String(localized: "No picture could be read from this video, and it is too large to attach as a file. Choose another video, or a file smaller than 32 MB."))
            }
            return nil
        }
        let video = ComposerVideo(duration: duration, frames: frames)
        if size <= limit {
            return try ComposerAttachment(name: name, data: Data(contentsOf: file), video: video)
        }
        guard let smaller = try await export(asset, beside: file, limit: limit, onStage: onStage) else {
            return ComposerAttachment(name: name, data: Data(), video: video)
        }
        return try ComposerAttachment(name: smaller.lastPathComponent, data: Data(contentsOf: smaller), video: video)
    }

    private static func frames(of asset: AVAsset, duration: Double?, onStage: @Sendable (Stage) async -> Void) async throws -> [ComposerVideo.Frame] {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: VideoFramePlan.longestSide, height: VideoFramePlan.longestSide)
        let times = VideoFramePlan.times(duration: duration)
        let tolerance = VideoFramePlan.tolerance(duration: duration, count: times.count).map { CMTime(seconds: $0, preferredTimescale: 600) } ?? .positiveInfinity
        (generator.requestedTimeToleranceBefore, generator.requestedTimeToleranceAfter) = (tolerance, tolerance)
        var frames: [ComposerVideo.Frame] = []
        for (index, time) in times.enumerated() {
            try Task.checkCancellation()
            await onStage(.frames(Double(index) / Double(times.count)))
            if let frame = await frame(at: time, from: generator) {
                frames.append(frame)
            }
        }
        if frames.isEmpty {
            // A sparse or damaged video may have no picture near those moments; take whichever one it has.
            (generator.requestedTimeToleranceBefore, generator.requestedTimeToleranceAfter) = (.positiveInfinity, .positiveInfinity)
            frames = await [frame(at: 0, from: generator)].compactMap(\.self)
        }
        return frames
    }

    private static func frame(at time: Double, from generator: AVAssetImageGenerator) async -> ComposerVideo.Frame? {
        guard let shot = try? await generator.image(at: CMTime(seconds: time, preferredTimescale: 600)) else { return nil }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, shot.image, [kCGImageDestinationLossyCompressionQuality: frameQuality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return .init(time: shot.actualTime.isNumeric ? max(0, shot.actualTime.seconds) : time, data: data as Data)
    }

    /// Exports at the best quality that fits `limit`; nil when none does.
    private static func export(_ asset: AVAsset, beside file: URL, limit: Int, onStage: @escaping @Sendable (Stage) async -> Void) async throws -> URL? {
        let folder = file.deletingLastPathComponent().appendingPathComponent("export", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var output = folder.appendingPathComponent(file.deletingPathExtension().lastPathComponent).appendingPathExtension("mp4")
        for preset in presets {
            try Task.checkCancellation()
            guard await AVAssetExportSession.compatibility(ofExportPreset: preset, with: asset, outputFileType: .mp4),
                  let session = AVAssetExportSession(asset: asset, presetName: preset) else { continue }
            session.outputFileType = .mp4
            guard await VideoFramePlan.isWorthExporting(estimatedBytes: estimatedBytes(session), limit: limit) else { continue }
            try? FileManager.default.removeItem(at: output)
            session.outputURL = output
            session.shouldOptimizeForNetworkUse = true
            let watcher = Task {
                while !Task.isCancelled {
                    await onStage(.compressing(Double(session.progress)))
                    try? await Task.sleep(nanoseconds: progressInterval)
                }
            }
            await ExportRun(session: session).finish()
            watcher.cancel()
            try Task.checkCancellation()
            // A URL keeps the size it read for an earlier preset.
            output.removeAllCachedResourceValues()
            if session.status == .completed, let size = try? output.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit {
                return output
            }
        }
        return nil
    }

    /// Starting a session that was already cancelled raises an exception, so the two take turns.
    private final class ExportRun: @unchecked Sendable {
        private let session: AVAssetExportSession
        private let lock = NSLock()
        private var isStarted = false
        private var isCancelled = false

        init(session: AVAssetExportSession) {
            self.session = session
        }

        func finish() async {
            await withTaskCancellationHandler {
                await withCheckedContinuation { finished in
                    let starts = lock.withLock {
                        guard !isCancelled else { return false }
                        isStarted = true
                        session.exportAsynchronously { finished.resume() }
                        return true
                    }
                    if !starts {
                        finished.resume()
                    }
                }
            } onCancel: {
                lock.withLock {
                    isCancelled = true
                    if isStarted {
                        session.cancelExport()
                    }
                }
            }
        }
    }

    private static func estimatedBytes(_ session: AVAssetExportSession) async -> Int64 {
        await withCheckedContinuation { estimated in
            session.estimateOutputFileLength { bytes, _ in estimated.resume(returning: bytes) }
        }
    }
}
