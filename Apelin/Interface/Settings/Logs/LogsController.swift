import Dog
import UIKit

final class LogsController: FormTableController {
    private var loader: Task<Void, Never>?
    @objc private dynamic static var directory: URL {
        Dog.shared.currentLogFileDirLocation ?? AppJournal.directory
    }

    static func title(of file: JournalFile) -> String {
        (file.started ?? file.modified)?.formatted(date: .numeric, time: .shortened) ?? file.name
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Logs")
        navigationItem.backButtonDisplayMode = .minimal
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadLogs()
    }

    @objc private dynamic func reloadLogs() {
        loader?.cancel()
        formDataSource.beginLoad()
        let (directory, conversationsDirectory, current) = (Self.directory, AppJournal.agentDirectory, Dog.shared.currentLogFileLocation?.lastPathComponent)
        loader = Task { [weak self] in
            let (launches, conversations) = await Task.detached { (JournalFiles.list(in: directory), JournalFiles.conversations(in: conversationsDirectory)) }.value
            guard let self, !Task.isCancelled else { return }
            var sections: [FormSection] = []
            if let running = launches.first(where: { $0.name == current }) {
                sections.append(FormSection("current", header: String(localized: "This Launch"), rows: [makeRow(running, isCurrent: true)]))
            }
            let chats = conversations.map { file in self.makeRow(file, isCurrent: false, conversation: file.sessionID.flatMap { ChatRuntime.active?.title(ofSession: $0) }) }
            if !chats.isEmpty {
                sections.append(FormSection("chats", header: String(localized: "Chats"), footer: String(localized: "Apelin keeps the logs of its last 100 chats."), rows: chats))
            }
            let earlier = launches.filter { $0.name != current }.map { self.makeRow($0, isCurrent: false) }
            if !earlier.isEmpty {
                sections.append(FormSection("earlier", header: String(localized: "Earlier Launches"), footer: String(localized: "Apelin keeps the logs of its last 100 launches."), rows: earlier))
            }
            apply(sections)
            tableView.backgroundView = sections.isEmpty ? EmptyStateView(
                symbolName: "doc.text", title: String(localized: "No Logs"), text: String(localized: "Logs appear here when Apelin starts."),
            ) : nil
        }
    }

    private func makeRow(_ file: JournalFile, isCurrent: Bool, conversation: String? = nil) -> FormRow {
        let pageTitle = conversation ?? Self.title(of: file)
        let swipe: (() -> UISwipeActionsConfiguration?)? = isCurrent ? nil : { [weak self] in
            UISwipeActionsConfiguration.destructive(String(localized: "Delete")) { complete in
                Task { [weak self] in
                    do {
                        try await Task.detached {
                            try FileManager.default.removeItem(at: file.url)
                            if let previous = file.previous {
                                try FileManager.default.removeItem(at: previous)
                            }
                        }.value
                        complete(true)
                    } catch {
                        complete(false)
                        self?.presentNotice(title: "Unable to Delete Log", message: error.readableMessage)
                    }
                    self?.reloadLogs()
                }
            }
        }
        return .value(
            file.url.path, title: pageTitle, detail: conversation == nil ? nil : Self.title(of: file),
            textLines: 1, accessory: .disclosureIndicator, swipe: swipe,
            onSelect: { [weak self] in self?.navigationController?.pushViewController(LogViewerController(file: file, isCurrent: isCurrent, title: pageTitle), animated: true) },
        )
    }
}
