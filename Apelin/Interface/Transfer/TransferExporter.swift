import ApelinCore
import ApelinProtocol
import UIKit

@MainActor
enum TransferExporter {
    static var createdBy: String {
        "Apelin \(Bundle.main.apelinVersion)"
    }

    static func confirmAndExport(kind: TransferKind, id: String, name: String, from presenter: UIViewController, anchor: UIBarButtonItem) {
        let start = { [weak presenter, weak anchor] in
            if let presenter, let anchor {
                export(kind: kind, id: id, name: name, from: presenter, anchor: anchor)
            }
        }
        switch kind {
        case .toolchain:
            presenter.presentConfirmation(title: "Export the Toolchain?", message: "This file contains Apple’s Command Line Tools adapted for your own devices. Apelin does not upload it.", confirmTitle: "Export", onConfirm: start)
        case .sdk:
            presenter.presentConfirmation(title: "Export the SDK?", message: "This file contains Apple’s iPhoneOS SDK for your own devices. Apelin does not upload it.", confirmTitle: "Export", onConfirm: start)
        case .project:
            presenter.presentConfirmation(title: "Export the Project?", message: "Includes project files and Git history, if available. Files ignored by Git are excluded.", confirmTitle: "Export", onConfirm: start)
        }
    }

    private static func export(kind: TransferKind, id: String, name: String, from presenter: UIViewController, anchor: UIBarButtonItem) {
        let title = switch kind {
        case .toolchain: String(localized: "Exporting Toolchain…")
        case .sdk: String(localized: "Exporting SDK…")
        case .project: String(localized: "Exporting Project…")
        }
        Task { [weak presenter] in
            guard let presenter else { return }
            do {
                let result: TransferExport = try await TaskRunner.runEnvironmentTask(
                    title: title, message: name, work: .transferExport, cancellable: true, from: presenter,
                    start: { try await ApelinService.app.transferExport(kind: kind, id: id, createdBy: createdBy) },
                    status: status(of:),
                    onEvent: { event, export in
                        if event.kind == "result", let value = event.payload?["export"] {
                            export = try? value.decode(TransferExport.self)
                        }
                    },
                    finish: { progress, export in
                        guard progress.state == .succeeded, let export else { throw ApelinError(.internal, progress.outcomeMessage) }
                        return export
                    },
                )
                let url = URL(fileURLWithPath: result.path)
                let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                sheet.popoverPresentationController?.barButtonItem = anchor
                sheet.completionWithItemsHandler = {
                    _, completed, _, _ in if completed {
                        removeExport(at: url)
                    }
                }
                presenter.present(sheet, animated: true)
            } catch is CancellationError {} catch { presenter.presentNotice(title: "Unable to Export", message: error.readableMessage) }
        }
    }

    private static func status(of progress: EnvironmentTaskProgress) -> ProgressCard.Status {
        let stage = progress.stage.map(EnvironmentTaskProgress.activeTitle(of:)) ?? ""
        if progress.stage == "collecting" {
            return ProgressCard.Status(subtitle: stage, count: String(localized: "\(progress.completed) items checked"))
        }
        guard progress.countsBytes else { return ProgressCard.Status(subtitle: stage, fraction: progress.fraction) }
        let done = ByteCountFormatter.string(fromByteCount: progress.completed, countStyle: .file)
        let count = progress.total.map { String(localized: "\(done) of \(ByteCountFormatter.string(fromByteCount: $0, countStyle: .file))") } ?? done
        return ProgressCard.Status(subtitle: stage, fraction: progress.fraction, count: count)
    }

    private static func removeExport(at file: URL) {
        let folder = file.deletingLastPathComponent()
        let exports = DataFolder.app.root.appendingPathComponent("Exports", isDirectory: true)
        guard let resolvedFolder = CanonicalPath.resolve(folder.path),
              let resolvedExports = CanonicalPath.resolve(exports.path),
              CanonicalPath.isCanonical(resolvedFolder, inside: resolvedExports),
              CanonicalPath.components(resolvedFolder).count == CanonicalPath.components(resolvedExports).count + 1
        else { return }
        try? FileManager.default.removeItem(atPath: resolvedFolder)
    }
}
