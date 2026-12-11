import ApelinCore
import Dog
import UIKit

/// App journal (`~/Documents/wiki.qaq.apelin/Journal/Dog_*.log`), keeping the 100 newest launches.
enum AppJournal {
    static let directory = DataFolder.app.root.appendingPathComponent("Journal", isDirectory: true)
    static let agentDirectory = directory.appendingPathComponent("Agent", isDirectory: true)

    static let redaction = LogRedaction(
        home: DataFolder.app.root.deletingLastPathComponent().deletingLastPathComponent().path,
        installRoot: RoothideRoot.containing(Bundle.main.bundlePath),
        names: PrivateShapes.currentHostName().map { [$0] } ?? [],
    )

    @MainActor
    static func start() {
        let folder = DataFolder.app
        do {
            try folder.makeLevels(to: directory)
            try Dog.shared.initialization(writableDir: folder.root)
            Dog.shared.maximumLogCount = 100
        } catch {
            NSLog("Apelin: the journal could not be opened: %@", String(describing: error))
            return
        }
        let info = Bundle.main.infoDictionary
        let version = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
        Dog.shared.join("App", """
        Apelin \(version) launched
        System: \(UIDevice.current.systemName) \(UIDevice.current.systemVersion)
        Location:
            [*] \(redaction.redacted(Bundle.main.bundleURL.path))
            [*] \(redaction.redacted(folder.root.path))
        Environment: uid \(getuid()) gid \(getgid())
        """, level: .info)
    }

    static func note(_ recovery: ContainerDataFolder.Recovery) {
        let sections = [
            ("Moved", recovery.moved), ("Newer than mobile's, which was kept aside", recovery.replaced),
            ("Older than mobile's, kept aside", recovery.kept), ("Left in the container", recovery.left),
        ].compactMap { title, paths -> String? in
            guard !paths.isEmpty else { return nil }
            let shown = paths.prefix(200).map { "\n    [*] " + redaction.redacted($0) }.joined()
            let more = paths.count > 200 ? "\n    … and \(paths.count - 200) more" : ""
            return "\n\(title) (\(paths.count)):" + shown + more
        }.joined()
        let aside = recovery.setAside.map { "renamed \($0)" } ?? "not renamed, so the next launch tries again"
        let clean = recovery.left.isEmpty && recovery.memoriesLeft == 0 && recovery.setAside != nil
        Dog.shared.join("App", "Moved the data folder an earlier version kept in the app's data container; that folder was \(aside)\(sections)\nMemories: \(recovery.memories) added, \(recovery.memoriesLeft) left in the container", level: clean ? .info : .warning)
    }
}
