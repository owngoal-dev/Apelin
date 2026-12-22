import ApelinCore
import ApelinProtocol
import UIKit
import UniformTypeIdentifiers

/// A picked, dropped or pasted video that has not been read yet.
@MainActor
enum VideoSource {
    case provider(NSItemProvider), file(URL)

    /// Copies the video into `folder`: a provider's file is gone once its handler returns, and a picked one may need its security scope.
    func copy(into folder: URL) async throws -> URL {
        switch self {
        case let .file(url):
            return try await Task.detached(priority: .userInitiated) {
                let scoped = url.startAccessingSecurityScopedResource()
                defer {
                    if scoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                return try Self.ownCopy(of: url, in: folder)
            }.value
        case let .provider(provider):
            let loading = Loading()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { copied in
                    loading.progress = provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { url, error in
                        copied.resume(with: Result {
                            guard let url else { throw error ?? ApelinError(.badRequest, String(localized: "The selected file could not be read.")) }
                            return try Self.ownCopy(of: url, in: folder)
                        })
                    }
                }
            } onCancel: { loading.cancel() }
        }
    }

    private nonisolated static func ownCopy(of url: URL, in folder: URL) throws -> URL {
        guard let path = CanonicalPath.resolve(url.path) else {
            throw ApelinError(.badRequest, String(localized: "The selected file could not be read."))
        }
        let own = folder.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        let copy = own.appendingPathComponent(url.lastPathComponent)
        try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: copy)
        return copy
    }

    private final class Loading: @unchecked Sendable {
        private let lock = NSLock()
        private var isCancelled = false
        private var current: Progress?

        var progress: Progress? {
            get { lock.withLock { current } }
            set {
                let cancelled = lock.withLock { current = newValue; return isCancelled }
                if cancelled {
                    newValue?.cancel()
                }
            }
        }

        func cancel() {
            lock.withLock { isCancelled = true; return current }?.cancel()
        }
    }
}

extension ComposerAttachmentImport {
    /// An item that is also an image, such as a Live Photo, stays an image.
    nonisolated static func isVideo(_ provider: NSItemProvider) -> Bool {
        provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) && !provider.canLoadObject(ofClass: UIImage.self)
    }

    nonisolated static func isVideo(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .movie) == true
    }

    func importVideos(_ sources: [VideoSource]) {
        guard !sources.isEmpty else { return }
        Task { @MainActor [self] in
            await pickerDidClose()
            guard let presenter else { return }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            var notices: [VideoNotice] = []
            do {
                try await ProgressCard.run(
                    title: String(localized: "Preparing Video"), message: String(localized: "Loading the video…"), cancellable: true, from: presenter,
                ) { [self] update in
                    for (index, source) in sources.enumerated() {
                        let count = sources.count > 1 ? String(localized: "\((index + 1).formatted()) of \(sources.count.formatted())") : nil
                        update(.init(subtitle: String(localized: "Loading the video…"), count: count))
                        do {
                            let file = try await source.copy(into: folder)
                            let video = try await ComposerVideoReader.read(file, limit: ComposerBehavior.maxAttachmentBytes) { stage in
                                await update(Self.status(stage, count: count))
                            }
                            // The system also takes a TypeScript file for a video, by its `ts` extension.
                            let attachment = if let video {
                                video
                            } else {
                                try await Task.detached(priority: .userInitiated) { try Self.readAttachment(at: file, name: file.lastPathComponent) }.value
                            }
                            try Task.checkCancellation()
                            receive(attachment)
                            if video == nil, attachment.text == nil {
                                notices.append(.fileOnly(attachment.name))
                            } else if attachment.video != nil, attachment.data.isEmpty {
                                notices.append(.framesOnly(attachment.name))
                            }
                        } catch {
                            // A loader stopped by Cancel reports its own error.
                            try Task.checkCancellation()
                            notices.append(.failed(error.readableMessage))
                        }
                    }
                }
            } catch is CancellationError {
                return
            } catch {
                notices.append(.failed(error.readableMessage))
            }
            present(notices[...])
        }
    }

    private static func status(_ stage: ComposerVideoReader.Stage, count: String?) -> ProgressCard.Status {
        switch stage {
        case let .frames(fraction): .init(subtitle: String(localized: "Taking frames for your agent…"), fraction: fraction, count: count)
        case let .compressing(fraction): .init(subtitle: String(localized: "Compressing to fit 32 MB…"), fraction: fraction, count: count)
        }
    }

    private enum VideoNotice { case framesOnly(String), fileOnly(String), failed(String) }

    private func present(_ notices: ArraySlice<VideoNotice>) {
        guard let notice = notices.first else { return }
        let next: () -> Void = { [weak self] in self?.present(notices.dropFirst()) }
        switch notice {
        case let .framesOnly(name):
            presenter?.presentNotice(title: "Only Frames Attached", message: "“\(name)” is too large to send, so your agent gets pictures from it instead of the video.", onDismiss: next)
        case let .fileOnly(name):
            presenter?.presentNotice(title: "Attached Without Frames", message: "No picture could be read from “\(name)”, so your agent gets only the file.", onDismiss: next)
        case let .failed(message):
            presenter?.presentNotice(title: "Unable to Import Video", message: message, onDismiss: next)
        }
    }

    /// A progress card cannot be presented until the picker has left the screen.
    private func pickerDidClose() async {
        for _ in 0 ..< 40 where presenter?.presentedViewController != nil {
            do { try await Task.sleep(nanoseconds: 50_000_000) } catch { return }
        }
    }
}
