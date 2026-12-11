import ActivityKit
import ApelinCore
import ApelinProtocol
import Foundation
import os
import WidgetKit

/// Mirrors reconciled conversations to the App Group widget snapshot and a single Live Activity,
/// throttled to at most once per second and skipping writes when nothing visible changed.
@MainActor
final class ChatWidgetPublisher {
    static let shared = ChatWidgetPublisher()

    private weak var runtime: ChatRuntime?
    @objc private dynamic var projectNames: [String: String] = [:]
    @objc private dynamic var isScheduled = false
    @objc private dynamic var lastLook = Date.distantPast
    private var written, shownActivity: ChatWidgetSnapshot?
    private var activityWork: Task<Void, Never>?
    @objc private dynamic static var isClosedForQuit = false
    private let writer = DispatchQueue(label: "wiki.qaq.apelin.widgets.writer", qos: .utility)
    private let log = Logger(subsystem: "wiki.qaq.apelin", category: "widgets")
    private static let interval: TimeInterval = 1

    private init() {
        NotificationCenter.default.addObserver(forName: .apelinProjectsChanged, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { ChatWidgetPublisher.shared.reloadProjectNames() }
        }
    }

    func attach(_ runtime: ChatRuntime) {
        self.runtime = runtime
        reloadProjectNames()
        chatsChanged()
    }

    @objc dynamic func chatsChanged() {
        guard !isScheduled else { return }
        isScheduled = true
        let delay = max(0, Self.interval - Date().timeIntervalSince(lastLook))
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            isScheduled = false
            lastLook = Date()
            publish()
        }
    }

    @objc private dynamic func reloadProjectNames() {
        Task {
            guard let projects = try? await ProjectSummary.load() else { return }
            let names = Dictionary(projects.map { ($0.name, $0.displayTitle) }) { first, _ in first }
            guard names != projectNames else { return }
            projectNames = names
            chatsChanged()
        }
    }

    /// Waits for reconciliation so an empty or stale pre-reconcile list never ends or spawns a Live Activity.
    @objc private dynamic func publish() {
        guard let runtime, runtime.isReconciled else { return }
        let snapshot = ChatWidgetSnapshot(chats: runtime.records.values.compactMap { record in
            guard !record.events.isEmpty || record.sending != nil else { return nil }
            let project = record.summary.projectName.map { projectNames[$0] ?? $0 }
            return (record.widgetChat(projectName: project), record.summary.lastInteraction)
        })
        if snapshot != written {
            written = snapshot
            write(snapshot)
        }
        let activity = snapshot.inProgress
        if activity != shownActivity {
            shownActivity = activity
            if #available(iOS 16.2, *), !Self.isClosedForQuit {
                let previous = activityWork
                activityWork = Task {
                    await previous?.value
                    await Self.apply(activity)
                }
            }
        }
    }

    private func write(_ snapshot: ChatWidgetSnapshot) {
        writer.async { [log] in
            do {
                guard try ChatWidgetStore.write(snapshot) else { return log.error("No App Group container; the widgets show nothing") }
                DispatchQueue.main.async { WidgetCenter.shared.reloadTimelines(ofKind: ChatWidgetStore.widgetKind) }
            } catch {
                log.error("Writing the widget snapshot failed: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    @available(iOS 16.2, *)
    private static func apply(_ state: ChatWidgetSnapshot) async {
        guard !isClosedForQuit else { return }
        let existing = Activity<ChatActivityAttributes>.activities
        guard state.totalCount > 0 else { return await endAll(existing) }
        let content = ActivityContent(state: state, staleDate: nil)
        if let activity = existing.first {
            await activity.update(content)
            return await endAll(existing.dropFirst())
        }
        if ActivityAuthorizationInfo().areActivitiesEnabled {
            _ = try? Activity.request(attributes: ChatActivityAttributes(), content: content)
        }
    }

    @available(iOS 16.2, *)
    private static func endAll(_ activities: some Sequence<Activity<ChatActivityAttributes>>) async {
        for activity in activities {
            await activity.end(nil, dismissalPolicy: .immediate)
        }
    }

    /// Synchronously ends Live Activities on quit (bounded by `timeout`) because `applicationWillTerminate` kills pending async work.
    @objc dynamic static func endActivitiesForQuit(timeout: TimeInterval = 1) {
        isClosedForQuit = true
        guard #available(iOS 16.2, *) else { return }
        let activities = Activity<ChatActivityAttributes>.activities
        guard !activities.isEmpty else { return }
        let done = DispatchSemaphore(value: 0)
        Task.detached {
            await Self.endAll(activities)
            done.signal()
        }
        _ = done.wait(timeout: .now() + timeout)
    }
}

private extension ChatRecord {
    func widgetChat(projectName: String?) -> ChatWidgetSnapshot.Chat {
        var waiting: [(id: String, tool: String)] = []
        var turnOpen = false, failed = false
        for event in events {
            let payload = event.payload
            switch event.kind {
            case "prompt", "steer", "messageStarted":
                (turnOpen, failed) = (true, false)
            case "approvalRequested":
                if let id = payload?["approvalID"]?.stringValue {
                    let tool = payload?["tool"]?.stringValue ?? ""
                    waiting.append((id, AgentToolName.canonical(tool)?.rawValue ?? tool))
                }
            case "approvalResolved":
                let id = payload?["approvalID"]?.stringValue
                waiting.removeAll { $0.id == id }
            case "finished", TaskEvent.stateKind:
                if event.kind == "finished" {
                    failed = payload?["reason"]?.stringValue == "failed"
                } else {
                    guard let state = payload?["state"]?.stringValue.flatMap(TaskState.init(rawValue:)), state.isTerminal else { continue }
                    failed = failed || (turnOpen && (state == .failed || state == .interrupted))
                }
                turnOpen = false
                waiting.removeAll()
            default:
                break
            }
        }
        let status: ChatWidgetSnapshot.Chat.Status = summary.isWorking ? (waiting.isEmpty ? .working : .waiting) : (failed ? .failed : .done)
        return ChatWidgetSnapshot.Chat(id: summary.id.uuidString, title: String(summary.displayTitle.prefix(80)), project: projectName, status: status, approvalTool: status == .waiting ? waiting.last?.tool : nil)
    }
}
