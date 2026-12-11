import ApelinCore
import ApelinProtocol
import Darwin
import UIKit
import UniformTypeIdentifiers

final class TransferFile {
    let descriptor: OwnedDescriptor
    let fileName: String
    let kind: TransferKind

    init(descriptor: OwnedDescriptor, fileName: String, kind: TransferKind) {
        self.descriptor = descriptor
        self.fileName = fileName
        self.kind = kind
    }

    func duplicate() -> OwnedDescriptor? {
        OwnedDescriptor.duplicating(descriptor.rawValue)
    }
}

@MainActor
enum TransferOpener {
    enum Problem: Error { case unknownKind, unreadable(String) }
    static let environmentChanged = Notification.Name("wiki.qaq.apelin.transferImported")

    static func contentType(_ kind: TransferKind) -> UTType {
        UTType(kind.typeIdentifier) ?? UTType(filenameExtension: kind.fileExtension) ?? .data
    }

    static func open(_ url: URL, in scene: UIWindowScene) {
        guard var top = scene.keyWindow?.rootViewController ?? scene.windows.first?.rootViewController else { return }
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        open(url, from: top)
    }

    static func open(_ url: URL, from presenter: UIViewController, pushingOnto navigation: UINavigationController? = nil) {
        switch file(at: url) {
        case let .success(opened):
            let page = TransferImportController(file: opened)
            if let navigation {
                navigation.pushViewController(page, animated: true)
            } else {
                presenter.presentPageAsFormSheet(page)
            }
        case .failure(.unknownKind):
            presenter.presentNotice(title: "Not an Apelin File", message: "Apelin opens toolchains (.apetc), SDKs (.apesdk) and projects (.apeproj).")
        case let .failure(.unreadable(reason)):
            presenter.presentNotice(title: "Unable to Open", message: reason)
        }
    }

    static func file(at url: URL) -> Result<TransferFile, Problem> {
        let fileName = url.lastPathComponent
        guard let kind = TransferKind(fileName: fileName) else { return .failure(.unknownKind) }
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped {
                url.stopAccessingSecurityScopedResource()
            }
        }
        let descriptor = Darwin.open(url.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else {
            let reason = String(cString: strerror(errno))
            return .failure(.unreadable(String(localized: "Unable to read the file: \(reason)")))
        }
        let owned = OwnedDescriptor(adopting: descriptor)
        var metadata = stat()
        guard fstat(descriptor, &metadata) == 0, metadata.st_mode & S_IFMT == S_IFREG else {
            return .failure(.unreadable(String(localized: "This item is not a file. Choose a toolchain, SDK or project file.")))
        }
        return .success(TransferFile(descriptor: owned, fileName: fileName, kind: kind))
    }
}
