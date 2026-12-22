import ApelinCore
import ApelinProtocol
import PDFKit
import PhotosUI
import ScrubberKit
import UIKit
import UniformTypeIdentifiers

enum ComposerImportAction {
    case camera, photos, files, web, paste
    case text(String), image(UIImage), drop([NSItemProvider])
}

final class ComposerAttachmentImport: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate,
    PHPickerViewControllerDelegate, UIDocumentPickerDelegate
{
    @objc dynamic weak var presenter: UIViewController?
    let receive: (ComposerAttachment) -> Void

    init(presenter: UIViewController, receive: @escaping (ComposerAttachment) -> Void) {
        self.presenter = presenter
        self.receive = receive
    }

    func perform(_ action: ComposerImportAction) {
        switch action {
        case .camera: camera()
        case .photos: photos()
        case .files: files()
        case .web: web()
        case .paste: paste()
        case let .text(content): importText(content)
        case let .image(image): importImage(image)
        case let .drop(providers): drop(providers)
        }
    }

    @objc dynamic func camera() {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            presenter?.presentNotice(title: "Camera Unavailable", message: String(localized: "This device does not have an available camera."))
            return
        }
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.mediaTypes = [UTType.image.identifier]
        picker.delegate = self
        presenter?.present(picker, animated: true)
    }

    @objc dynamic func photos() {
        var configuration = PHPickerConfiguration()
        configuration.selectionLimit = 4
        configuration.filter = .any(of: [.images, .videos])
        configuration.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: configuration)
        picker.delegate = self
        presenter?.present(picker, animated: true)
    }

    @objc dynamic func files() {
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.data, .image, .movie, .text, .pdf, .audio])
        picker.allowsMultipleSelection = true
        picker.delegate = self
        presenter?.present(picker, animated: true)
    }

    @objc dynamic func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
        picker.dismiss(animated: true)
        if let image = info[.originalImage] as? UIImage {
            importImage(image)
        }
    }

    @objc dynamic func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
        picker.dismiss(animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        let providers = results.map(\.itemProvider)
        importVideos(providers.filter(Self.isVideo).map(VideoSource.provider))
        for provider in providers where !Self.isVideo(provider) {
            provider.loadObject(ofClass: UIImage.self) { [self] reading, _ in
                guard let image = reading as? UIImage else { return }
                Task { @MainActor in importImage(image) }
            }
        }
    }

    @objc dynamic func documentPicker(_: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        importVideos(urls.filter(Self.isVideo).map(VideoSource.file))
        Task { @MainActor [self] in
            for url in urls where !Self.isVideo(url) {
                await deliver(Task.detached(priority: .userInitiated) {
                    Result { try Self.readAttachment(at: url, name: url.lastPathComponent, securityScoped: true) }
                }.value)
            }
        }
    }

    @objc dynamic func drop(_ providers: [NSItemProvider]) {
        importVideos(providers.filter(Self.isVideo).map(VideoSource.provider))
        for provider in providers where !Self.isVideo(provider) {
            provider.loadFileRepresentation(forTypeIdentifier: UTType.item.identifier) { [self] url, error in
                let result = Result { () throws -> ComposerAttachment in
                    guard let url else { throw error ?? ApelinError(.badRequest, String(localized: "The dropped item could not be read.")) }
                    return try Self.readAttachment(at: url, name: url.lastPathComponent)
                }
                Task { @MainActor in deliver(result, reencodeImages: true) }
            }
        }
    }

    private func deliver(_ result: Result<ComposerAttachment, any Error>, reencodeImages: Bool = false) {
        do {
            let attachment = try result.get()
            if reencodeImages, attachment.isImage, let image = UIImage(data: attachment.data) {
                importImage(image)
            } else {
                receive(attachment)
            }
        } catch {
            presenter?.presentNotice(title: "Unable to Import File", message: error.readableMessage)
        }
    }

    nonisolated static func readAttachment(at url: URL, name: String, securityScoped: Bool = false) throws -> ComposerAttachment {
        let scoped = securityScoped && url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        guard let path = CanonicalPath.resolve(url.path) else {
            throw ApelinError(.badRequest, String(localized: "The selected file could not be read."))
        }
        let source = URL(fileURLWithPath: path)
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true, let size = values.fileSize, size <= ComposerBehavior.maxAttachmentBytes else {
            throw ApelinError(.badRequest, String(localized: "Choose a regular file smaller than 32 MB."))
        }
        let data = try Data(contentsOf: source)
        guard data.count <= ComposerBehavior.maxAttachmentBytes else {
            throw ApelinError(.badRequest, String(localized: "Choose a file smaller than 32 MB."))
        }
        let image = UIImage(data: data) != nil
        let text = source.pathExtension.lowercased() == "pdf" ? PDFDocument(data: data)?.string : String(data: data, encoding: .utf8)
        return ComposerAttachment(name: name, data: data, text: image ? nil : text, isImage: image)
    }

    @objc dynamic func importImage(_ image: UIImage) {
        guard let data = image.jpegData(compressionQuality: 0.85), data.count <= ComposerBehavior.maxAttachmentBytes else {
            presenter?.presentNotice(title: "Unable to Import Image", message: String(localized: "Choose an image smaller than 32 MB."))
            return
        }
        receive(ComposerAttachment(name: String(localized: "Image") + ".jpeg", data: data, text: nil, isImage: true))
    }

    @objc dynamic func importText(_ text: String, name: String = String(localized: "Pasted Text")) {
        guard !text.isEmpty else { return }
        receive(ComposerAttachment(name: name + ".txt", data: Data(text.utf8), text: text))
    }

    @objc dynamic func paste() {
        if let image = UIPasteboard.general.image {
            importImage(image)
        } else if case let videos = UIPasteboard.general.itemProviders.filter(Self.isVideo), !videos.isEmpty {
            drop(videos)
        } else if let text = UIPasteboard.general.string {
            importText(text)
        }
    }

    @objc dynamic func web(typed: String = "") {
        let alert = UIAlertController(title: String(localized: "Capture Web Content"), message: String(localized: "Enter the webpage address to attach its text."), preferredStyle: .alert)
        alert.addTextField {
            $0.text = typed
            $0.placeholder = "example.com"
            $0.keyboardType = .URL
            $0.autocapitalizationType = .none
            $0.autocorrectionType = .no
            $0.accessibilityLabel = String(localized: "Web Address")
        }
        alert.addAction(UIAlertAction(title: String(localized: "Cancel"), style: .cancel))
        alert.addAction(UIAlertAction(title: String(localized: "Capture"), style: .default) { [self, weak alert] _ in
            let value = alert?.textFields?.first?.text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard let url = WebAddress.url(from: value) else {
                presenter?.presentNotice(title: "Invalid Web Address", message: String(localized: "Enter a web address, such as example.com.")) { [weak self] in
                    guard !value.isEmpty else { return }
                    self?.web(typed: value)
                }
                return
            }
            Task { @MainActor [weak self] in
                guard let self, let presenter else { return }
                do {
                    let document: Scrubber.Document? = try await ProgressCard.run(title: String(localized: "Fetching Content"), message: url.absoluteString, cancellable: false, from: presenter) { _ in
                        await withCheckedContinuation { continuation in Scrubber.document(for: url) { continuation.resume(returning: $0) } }
                    }
                    guard let document, !document.textDocument.isEmpty else {
                        throw ApelinError(.unavailable, String(localized: "The webpage did not return readable content."))
                    }
                    importText(document.textDocument, name: document.title)
                } catch {
                    presenter.presentNotice(title: "Unable to Capture Webpage", message: error.readableMessage)
                }
            }
        })
        presenter?.present(alert, animated: true)
    }
}
