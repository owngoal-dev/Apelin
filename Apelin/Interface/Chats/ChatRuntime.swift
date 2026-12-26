import ApelinCore
import ApelinProtocol
import Darwin
import Foundation
import UniformTypeIdentifiers

/// Owns chat history, drafts and live sessions independently of the selected page.
@MainActor
final class ChatRuntime {
    /// Window runtime used by Settings ▸ Logs to resolve session titles.
    weak static var active: ChatRuntime?

    @objc dynamic var onChange: (() -> Void)?
    @objc dynamic var onError: ((Error) -> Void)?
    @objc dynamic var onSaveFailure: ((Error) -> Void)?
    @objc dynamic var onSaveRecovered: (() -> Void)?
    @objc dynamic var onDraftRestored: ((UUID) -> Void)?
    var onUnsentReturned: ((UUID, DroppedMessages.Returned) -> Void)?
    @objc dynamic var onBuildsCompleted: ((Int) -> Void)?
    @objc private(set) dynamic var isLoaded = false
    @objc private(set) dynamic var isReconciled = false
    private(set) var records: [UUID: ChatRecord] = [:]

    private let store = ChatStore(folder: .app)
    @objc private dynamic var revision = 0
    private var deferredIDs: Set<UUID> = []
    private var dirtyDraftIDs: Set<UUID> = []
    private var indexEntries: [UUID: ChatIndexEntry] = [:]
    private var hydrating: [UUID: Task<Bool, Never>] = [:]
    private var previewCache: [UUID: (eventCount: Int, text: String)] = [:]
    private var widgetCache: [UUID: (eventCount: Int, failed: Bool, waitingTool: String?)] = [:]
    private var readers: [UUID: Task<Void, Never>] = [:]
    private var opening: [UUID: Task<AgentOpenResponse, Error>] = [:]
    private var attachmentCache: [String: ComposerAttachment] = [:]
    private var transcripts = ChatTranscriptCache()
    private var saves: [UUID: SaveSlot] = [:]
    private var savesDrained: [() -> Void] = []
    private static let saveInterval: Duration = .seconds(3)
    private var compactions: [UUID: CheckedContinuation<AgentCompactionResult, Error>] = [:]
    private var pendingSends: [PendingSend] = []
    private var permissionObserver: NSObjectProtocol?
    private var policySyncTask: Task<Void, Never>?
    private var policySyncDirty = false

    init() {
        permissionObserver = NotificationCenter.default.addObserver(forName: .agentPermissionsChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.syncPolicyToLiveSessions()
            }
        }
    }

    deinit {
        if let permissionObserver {
            NotificationCenter.default.removeObserver(permissionObserver)
        }
    }

    private struct SaveSlot {
        var isUnsaved = false, isSaving = false
        var pendingUrgent: Bool?
        var savedAt: ContinuousClock.Instant?
        var deferred: Task<Void, Never>?
    }

    var summaries: [ChatSummary] {
        records.values.map(\.summary)
    }

    @objc dynamic var viewedChat: UUID? {
        didSet {
            guard let viewedChat, viewedChat != oldValue, records[viewedChat]?.summary.markRead() == true else { return }
            changed(viewedChat)
        }
    }

    func isDeferred(_ id: UUID) -> Bool {
        deferredIDs.contains(id)
    }

    @discardableResult
    func ensureLoaded(_ id: UUID) async -> Bool {
        guard deferredIDs.contains(id) else { return true }
        if let existing = hydrating[id] {
            return await existing.value
        }
        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            defer { hydrating[id] = nil }
            guard deferredIDs.contains(id) else { return true }
            guard records[id] != nil else {
                deferredIDs.remove(id)
                indexEntries.removeValue(forKey: id)
                dirtyDraftIDs.remove(id)
                return true
            }
            guard var loaded = try? await store.loadRecord(id) else {
                return false
            }
            guard let current = records[id] else {
                deferredIDs.remove(id)
                indexEntries.removeValue(forKey: id)
                dirtyDraftIDs.remove(id)
                return true
            }
            let unsent = loaded.sending != nil
            loaded.reclaimUnsent()
            // Preserve summary edits (pin/rename/markRead/isWorking) made while deferred.
            loaded.summary = current.summary
            if let pending = current.sending, !pending.isEmpty {
                let existingIDs = Set((loaded.sending ?? []).map(\.id))
                loaded.sending = (loaded.sending ?? []) + pending.filter { !existingIDs.contains($0.id) }
            }
            if dirtyDraftIDs.remove(id) != nil {
                loaded.draft = current.draft
            } else if loaded.draft.text.isEmpty, loaded.draft.attachments.isEmpty,
                      !current.draft.text.isEmpty || !current.draft.attachments.isEmpty
            {
                loaded.draft = current.draft
            }
            records[id] = loaded
            deferredIDs.remove(id)
            indexEntries.removeValue(forKey: id)
            previewCache.removeValue(forKey: id)
            widgetCache.removeValue(forKey: id)
            transcripts.remove(id)
            if unsent {
                persist(id, urgent: true)
            }
            onChange?()
            return true
        }
        hydrating[id] = task
        return await task.value
    }

    func searchPreview(for id: UUID) -> String {
        if deferredIDs.contains(id) {
            return indexEntries[id]?.previewText ?? ""
        }
        guard let record = records[id] else { return "" }
        if let cached = previewCache[id], cached.eventCount == record.events.count {
            return cached.text
        }
        let text = ChatIndexEntry.previewText(of: record)
        previewCache[id] = (record.events.count, text)
        return text
    }

    func widgetState(for id: UUID) -> (hasActivity: Bool, failed: Bool, waitingTool: String?) {
        if deferredIDs.contains(id), let entry = indexEntries[id] {
            return (entry.hasEvents || entry.hasSending, entry.widgetFailed, entry.widgetWaitingTool)
        }
        guard let record = records[id] else { return (false, false, nil) }
        let hasActivity = !record.events.isEmpty || record.sending != nil
        guard hasActivity else { return (false, false, nil) }
        if let cached = widgetCache[id], cached.eventCount == record.events.count {
            return (true, cached.failed, cached.waitingTool)
        }
        let computed = ChatIndexEntry.widgetSummary(of: record.events)
        widgetCache[id] = (record.events.count, computed.failed, computed.waitingTool)
        return (true, computed.failed, computed.waitingTool)
    }

    func syncPolicyToLiveSessions() async {
        policySyncDirty = true
        if let existing = policySyncTask {
            await existing.value
            return
        }
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            defer { policySyncTask = nil }
            while policySyncDirty {
                policySyncDirty = false
                let mode = AgentPermissions.mode
                let asksBeforeScreen = AgentPermissions.asksBeforeScreen
                let activeSessions: [String] = records.values.compactMap { record in
                    guard let sessionID = record.sessionID, self.readers[record.summary.id] != nil else { return nil }
                    return sessionID
                }
                guard !activeSessions.isEmpty else { continue }
                await withTaskGroup(of: Void.self) { group in
                    for sessionID in activeSessions {
                        group.addTask {
                            try? await ApelinService.app.agentUpdatePolicy(
                                sessionID: sessionID,
                                approvalMode: mode,
                                asksBeforeScreen: asksBeforeScreen,
                            )
                        }
                    }
                }
            }
        }
        policySyncTask = task
        await task.value
    }

    func load(keeping selected: UUID?) async {
        do {
            let loaded = try await store.loadForLaunch(selected: selected)
            loaded.unreadable.forEach(ConversationJournal.unreadable)
            deferredIDs = loaded.deferredIDs
            indexEntries = loaded.indexEntries
            for var record in loaded.records {
                let id = record.summary.id
                if !deferredIDs.contains(id) {
                    let unsent = record.sending != nil
                    record.reclaimUnsent()
                    records[id] = record
                    if unsent {
                        persist(id, urgent: true)
                    }
                } else {
                    records[id] = record
                }
            }
        } catch { onError?(error) }
        for record in records.values where record.summary.id != selected && isUntouchedForCleanup(record) {
            try? await removeRecord(record.summary.id)
            // Remove empty temporary folder left by Open in iGhostVT/Fila; rmdir skips non-empty ones.
            if record.summary.projectName == nil {
                rmdir(DataFolder.app.temporaryFolder(of: record.summary.id).path)
            }
        }
        let currentSummaries = summaries
        let gone = await Task.detached(priority: .utility) { DeletedProjects.gone(from: currentSummaries, in: .app) }.value
        await forget(gone)
        isLoaded = true
        onChange?()

        let live = await (try? ApelinService.app.agentList().sessions) ?? []
        for record in Array(records.values) {
            let id = record.summary.id
            if let session = live.first(where: { $0.sessionID == record.sessionID }) {
                guard await ensureLoaded(id), records[id] != nil else { continue }
                if let provider = session.provider {
                    records[id]?.summary.modelProvider = provider
                }
                if let model = session.model, !model.isEmpty {
                    records[id]?.summary.modelName = model
                }
                records[id]?.reopen(as: session.task)
                follow(id, task: session.task)
            } else if record.summary.isWorking {
                records[id]?.summary.isWorking = false
                changed(id)
            }
        }
        isReconciled = true
        onChange?()
        live.forEach { adopt(ChatAdoption.record(session: $0, records: Array(records.values))) }
    }

    private func adopt(_ record: ChatRecord?) {
        guard let record, let task = record.task else { return }
        records[record.summary.id] = record
        changed(record.summary.id)
        follow(record.summary.id, task: task)
    }

    func adoptLinked(_ record: ChatRecord) -> ChatSummary? {
        guard !records.values.contains(where: { $0.sessionID == record.sessionID }) else { return nil }
        adopt(record)
        return records[record.summary.id]?.summary
    }

    func newChat(project: String?, preferring current: UUID?) -> ChatSummary {
        let untouched = records.values.filter { $0.summary.projectName == project && isUntouched($0) }
        let reused = untouched.first { $0.summary.id == current } ?? untouched.max { $0.summary.lastInteraction < $1.summary.lastInteraction }
        let summary = reused?.summary ?? ChatSummary.untitled(lastInteraction: Date(), projectName: project)
        records[summary.id] = records[summary.id] ?? ChatRecord(summary: summary)
        records[summary.id]?.summary.lastInteraction = Date()
        changed(summary.id)
        return records[summary.id]?.summary ?? summary
    }

    private func isUntouchedForCleanup(_ record: ChatRecord) -> Bool {
        if deferredIDs.contains(record.summary.id), let entry = indexEntries[record.summary.id] {
            return entry.isUntouched && opening[record.summary.id] == nil
        }
        return isUntouched(record)
    }

    private func isUntouched(_ record: ChatRecord) -> Bool {
        guard !deferredIDs.contains(record.summary.id) else {
            return indexEntries[record.summary.id]?.isUntouched == true && opening[record.summary.id] == nil
        }
        return record.events.isEmpty && record.sessionID == nil && record.task == nil && opening[record.summary.id] == nil
            && record.sending == nil && record.draft.text.isEmpty && record.draft.attachments.isEmpty
            && !record.summary.isPinned && record.summary.isNamedByReader != true
    }

    func saveDraft(_ draft: ComposerDraft, for id: UUID) {
        records[id]?.draft = draft
        if deferredIDs.contains(id) {
            dirtyDraftIDs.insert(id)
        }
        persist(id)
    }

    @objc dynamic func togglePin(_ id: UUID) {
        records[id]?.summary.isPinned.toggle()
        changed(id)
    }

    @objc dynamic func rename(_ id: UUID, to name: String) {
        guard records[id]?.summary.rename(to: name) == true else { return }
        changed(id)
    }

    func modelSelection(for id: UUID) -> ComposerModelSelection? {
        guard let summary = records[id]?.summary,
              let provider = summary.modelProvider,
              let model = summary.modelName, !model.isEmpty
        else { return ComposerModelSelection.current }
        return ComposerModelSelection.selection(provider: provider, model: model, in: AccountCatalogCache.shared.cachedAccounts)
    }

    func setModelSelection(_ selection: ComposerModelSelection, for id: UUID) {
        guard records[id] != nil else { return }
        guard records[id]?.summary.modelProvider != selection.provider || records[id]?.summary.modelName != selection.model else { return }
        records[id]?.summary.modelProvider = selection.provider
        records[id]?.summary.modelName = selection.model
        changed(id)
    }

    func delete(_ id: UUID) async throws {
        let session = records[id]?.sessionID
        try await closeSession(id)
        let isTemporary = records[id]?.summary.projectName == nil && records[id] != nil
        try await removeRecord(id)
        onChange?()
        ConversationNotices.shared.withdraw(session: session)
        guard isTemporary else { return }
        let folder = DataFolder.app
        try? await Task.detached { try folder.removeTemporaryFolder(of: id) }.value
    }

    func deleteProject(_ name: String) async throws {
        let ids = records.values.filter { $0.summary.projectName == name }.map(\.summary.id)
        for id in ids {
            ConversationNotices.shared.withdraw(session: records[id]?.sessionID)
            try await closeSession(id)
        }
        let folder = DataFolder.app
        try await Task.detached { try folder.removeProject(named: name) }.value
        defer { onChange?() }
        for id in ids {
            try await removeRecord(id)
        }
    }

    @discardableResult
    func forgetDeletedProjects() async -> Set<String> {
        guard isLoaded else { return [] }
        let currentSummaries = summaries
        let gone = await Task.detached(priority: .utility) { DeletedProjects.gone(from: currentSummaries, in: .app) }.value
        guard !gone.conversations.isEmpty else { return [] }
        await forget(gone)
        onChange?()
        return gone.projects
    }

    private func forget(_ gone: DeletedProjects.Gone) async {
        for id in gone.conversations {
            let session = records[id]?.sessionID
            ConversationNotices.shared.withdraw(session: session)
            if let session {
                Task { try? await ApelinService.app.agentClose(sessionID: session) }
            }
            try? await removeRecord(id)
        }
    }

    private func closeSession(_ id: UUID) async throws {
        let existing = records[id]?.sessionID
        guard let sessionID = await (try? opening[id]?.value)?.sessionID ?? existing else { return }
        do { try await ApelinService.app.agentClose(sessionID: sessionID) }
        catch let error as ApelinError where error.code == .notFound {}
    }

    private func removeRecord(_ id: UUID) async throws {
        try await store.remove(id)
        if let session = records[id]?.sessionID {
            let journals = AppJournal.agentDirectory
            Task.detached { JournalFiles.removeConversation(session, in: journals) }
        }
        readers.removeValue(forKey: id)?.cancel()
        hydrating.removeValue(forKey: id)?.cancel()
        deferredIDs.remove(id)
        dirtyDraftIDs.remove(id)
        indexEntries.removeValue(forKey: id)
        previewCache.removeValue(forKey: id)
        widgetCache.removeValue(forKey: id)
        clearSaveSlot(id)
        records.removeValue(forKey: id)
        transcripts.remove(id)
    }

    func transcript(_ id: UUID) -> ChatTranscript {
        guard let record = records[id] else { return ChatTranscript() }
        return transcripts.transcript(of: record, now: Date(), isFollowed: { readers[$0] != nil }, conversationTitle: { title(ofSession: $0) }) { [self] in
            attachment($0, in: id)
        }
    }

    @objc dynamic func title(ofSession sessionID: String) -> String? {
        records.values.first { $0.sessionID == sessionID }?.summary.displayTitle
    }

    private func attachment(_ item: AgentAttachment, in id: UUID) -> ComposerAttachment? {
        guard let path = attachmentPath(item, in: id) else { return nil }
        if let cached = attachmentCache[path] {
            return cached
        }
        let url = URL(fileURLWithPath: path)
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= ComposerBehavior.maxAttachmentBytes, let data = try? Data(contentsOf: url) else { return nil }
        let isText = item.mimeType.hasPrefix("text/") || UTType(mimeType: item.mimeType)?.conforms(to: .text) == true
        let file = ComposerAttachment(name: item.name, data: data, text: isText ? String(decoding: data.prefix(8192), as: UTF8.self) : nil, isImage: item.mimeType.hasPrefix("image/"))
        attachmentCache[path] = file
        return file
    }

    private func attachmentPath(_ item: AgentAttachment, in id: UUID) -> String? {
        let root = records[id]?.summary.projectName.flatMap(DataFolder.app.project(named:)) ?? DataFolder.app.temporaryFolder(of: id)
        guard let rootPath = CanonicalPath.resolve(root.path),
              let path = CanonicalPath.resolve(root.appendingPathComponent(item.path).path),
              CanonicalPath.isCanonical(path, inside: rootPath) else { return nil }
        return path
    }

    func submit(_ draft: ComposerDraft, to id: UUID) -> Task<Void, Error> {
        guard records[id] != nil else { return Task {} }
        records[id]?.submit(draft)
        records[id]?.summary.isWorking = true
        let pending = PendingSend(chat: id, draft: draft.id)
        pendingSends.append(pending)
        changed(id)
        Task {
            do {
                try await send(draft, to: id, as: pending)
                pending.end(.success(()))
            } catch {
                if !pending.isWithdrawn {
                    takeBack(draft, from: id)
                }
                pending.end(.failure(error))
            }
            pendingSends.removeAll { $0 === pending }
        }
        return Task { try await pending.value() }
    }

    private func takeBack(_ draft: ComposerDraft, from id: UUID) {
        guard let restored = records[id]?.takeBack(draft) else { return }
        let stillWorks = works(id)
        records[id]?.summary.isWorking = stillWorks
        changed(id)
        if restored {
            onDraftRestored?(id)
        }
    }

    @objc private dynamic func works(_ id: UUID) -> Bool {
        guard let record = records[id] else { return false }
        return record.isSending || (readers[id] != nil && transcript(id).isActive)
    }

    @objc dynamic func runsTurn(_ id: UUID) -> Bool {
        records[id]?.summary.isWorking == true && transcript(id).isActive
    }

    private func send(_ draft: ComposerDraft, to id: UUID, as pending: PendingSend) async throws {
        guard await ensureLoaded(id) else {
            throw ApelinError(.unavailable, String(localized: "Unable to Load Chats"))
        }
        guard records[id] != nil else { return }
        let opened = try await open(id)
        guard records[id] != nil else { return }
        guard !pending.isWithdrawn else { throw CancellationError() }
        var descriptors: [OwnedDescriptor] = []
        var inputs: [AgentInputAttachment] = []
        let staging = DataFolder.app.root.appendingPathComponent("Chats/Uploads/" + UUID().uuidString)
        if !draft.attachments.isEmpty {
            try DataFolder.app.makeLevels(to: staging)
        }
        defer { try? FileManager.default.removeItem(at: staging) }
        guard draft.attachments.count <= AgentPromptRequest.maximumAttachments,
              draft.attachments.allSatisfy({ $0.data.count <= ComposerBehavior.maxAttachmentBytes })
        else {
            throw ApelinError(.badRequest, String(localized: "Send up to 8 files, each no larger than 32 MB."))
        }
        for part in ComposerAttachment.wireParts(of: draft.attachments) {
            let file = part.file
            let url = staging.appendingPathComponent(file.id.uuidString)
            try file.data.write(to: url, options: .atomic)
            let fd = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            let mime = file.isImage
                ? (file.data.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg")
                : (UTType(filenameExtension: (file.name as NSString).pathExtension)?.preferredMIMEType ?? "application/octet-stream")
            inputs.append(AgentInputAttachment(descriptor: DescriptorSlot(index: descriptors.count), name: file.name, mimeType: mime, video: part.video))
            descriptors.append(OwnedDescriptor(adopting: fd))
        }
        let s = modelSelection(for: id)
        if let s {
            records[id]?.summary.modelProvider = s.provider
            records[id]?.summary.modelName = s.model
        }
        _ = try await ApelinService.app.send(AgentPromptRequest(
            sessionID: opened.sessionID, text: draft.text, messageID: draft.id, attachments: inputs,
            provider: s?.provider, model: s?.model, reasoningEffort: s?.effort, serviceTier: s?.tier,
            modelLimits: s?.limits, approvalMode: AgentPermissions.mode, asksBeforeScreen: AgentPermissions.asksBeforeScreen,
        ), descriptors: descriptors)
        guard !pending.isWithdrawn else {
            try? await ApelinService.app.agentAbort(sessionID: opened.sessionID)
            throw CancellationError()
        }
        records[id]?.summary.nameAfterFirstMessage(text: draft.text, attachmentName: draft.attachments.first?.name)
        changed(id)
    }

    func approve(_ messageID: UUID, in id: UUID, decision: ApprovalDecision, ownerVerified: Bool? = nil, alwaysAllowScreen: Bool = false) async throws {
        guard let sessionID = records[id]?.sessionID, let approvalID = transcript(id).approvalIDs[messageID] else { return }
        if alwaysAllowScreen, decision == .approve {
            AgentPermissions.asksBeforeScreen = false
            await syncPolicyToLiveSessions()
        }
        try await ApelinService.app.agentApprove(sessionID: sessionID, approvalID: approvalID, decision: decision, ownerVerified: ownerVerified)
    }

    func stop(_ id: UUID) async throws {
        for pending in pendingSends where pending.chat == id && !pending.isWithdrawn {
            if let draft = records[id]?.sending?.first(where: { $0.id == pending.draft }) {
                takeBack(draft, from: id)
            }
            pending.withdraw()
        }
        guard let sessionID = records[id]?.sessionID else { return }
        do { try await ApelinService.app.agentAbort(sessionID: sessionID) }
        catch let error as ApelinError where error.code == .notFound {
            let stillWorks = works(id)
            records[id]?.summary.isWorking = stillWorks
            changed(id)
        }
    }

    @objc dynamic func canCompact(_ id: UUID) -> Bool {
        guard let record = records[id] else { return false }
        return record.sessionID != nil && !record.summary.isWorking && !record.isSending
            && opening[id] == nil && compactions[id] == nil
    }

    func compact(_ id: UUID) async throws -> AgentCompactionResult {
        let opened = try await open(id)
        let seen = records[id]?.events.count ?? 0
        try await ApelinService.app.agentCompact(sessionID: opened.sessionID)
        if let event = records[id]?.events.dropFirst(seen).last(where: { $0.kind == "compactionFinished" }) {
            return Self.compactionResult(event)
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else { continuation.resume(throwing: CancellationError()); return }
                compactions[id] = continuation
            }
        } onCancel: {
            Task { @MainActor in
                self.compactions.removeValue(forKey: id)?.resume(with: .failure(CancellationError()))
                try? await ApelinService.app.agentAbort(sessionID: opened.sessionID)
            }
        }
    }

    private static func compactionResult(_ event: TaskEvent) -> AgentCompactionResult {
        (try? event.payload?.decode(AgentCompactionResult.self)) ?? AgentCompactionResult(outcome: .failed)
    }

    private func open(_ id: UUID) async throws -> AgentOpenResponse {
        guard await ensureLoaded(id) else {
            throw ApelinError(.unavailable, String(localized: "Unable to Load Chats"))
        }
        if let pending = opening[id] {
            return try await pending.value
        }
        guard let record = records[id] else { throw CancellationError() }
        if let sessionID = record.sessionID, let task = record.task, readers[id] != nil {
            return AgentOpenResponse(sessionID: sessionID, task: task)
        }
        let s = modelSelection(for: id)
        let request = AgentOpenRequest(
            projectName: record.summary.projectName, temporaryID: record.summary.projectName == nil ? id.uuidString : nil,
            sessionID: record.sessionID, provider: s?.provider, model: s?.model, approvalMode: AgentPermissions.mode,
            asksBeforeScreen: AgentPermissions.asksBeforeScreen, reasoningEffort: s?.effort, serviceTier: s?.tier, modelLimits: s?.limits,
        )
        if request.temporaryID != nil {
            try DataFolder.app.makeLevels(to: DataFolder.app.temporaryFolder(of: id))
        }
        let pending = Task { try await ApelinService.app.agentOpen(request) }
        opening[id] = pending
        defer { opening[id] = nil }
        let result = try await pending.value
        guard records[id] != nil else {
            try? await ApelinService.app.agentClose(sessionID: result.sessionID)
            throw CancellationError()
        }
        records[id]?.sessionID = result.sessionID
        if let s {
            records[id]?.summary.modelProvider = s.provider
            records[id]?.summary.modelName = s.model
        }
        records[id]?.reopen(as: result.task)
        changed(id)
        follow(id, task: result.task)
        return result
    }

    private func follow(_ id: UUID, task: TaskHandle) {
        guard readers[id] == nil else { return }
        readers[id] = Task { [weak self] in
            defer {
                self?.readers[id] = nil
                self?.compactions.removeValue(forKey: id)?.resume(with: .failure(ApelinError(.notFound, String(localized: "This chat is no longer running."))))
            }
            while !Task.isCancelled {
                guard let self, records[id]?.task == task, let cursor = records[id]?.cursor else { return }
                do {
                    let batch = try await ApelinService.app.attach(task, afterSeq: cursor)
                    guard !Task.isCancelled, records[id]?.task == task else { return }
                    let fresh = records[id]?.take(batch.events) ?? []
                    records[id]?.summary.noteReplies(in: fresh, isViewed: id == viewedChat)
                    ConversationJournal.note(fresh, session: records[id]?.sessionID)
                    let echoed = settleSending(in: id, against: fresh)
                    let builds = CompletedBuilds.count(in: fresh)
                    if builds > 0 {
                        onBuildsCompleted?(builds)
                    }
                    if let parent = records[id] {
                        for event in fresh where event.kind == AgentConversations.openedEventKind {
                            adopt(ChatAdoption.record(opened: event.payload, parent: parent, records: Array(records.values)))
                        }
                    }
                    let dropped = fresh.filter { $0.kind == "queueDropped" }
                        // persisted-read: one event's field, nothing written back from it
                        .flatMap { (try? $0.payload?["ids"]?.decode([UUID].self)) ?? [] }
                    if !dropped.isEmpty, let events = records[id]?.events, let draft = records[id]?.draft,
                       let returned = DroppedMessages.returning(Set(dropped), from: events, to: draft, attachment: { self.attachment($0, in: id) })
                    {
                        records[id]?.draft = returned.draft
                        onDraftRestored?(id)
                        onUnsentReturned?(id, returned)
                    }
                    if let title = batch.events.last(where: { $0.kind == "title" })?.payload?["text"]?.stringValue {
                        records[id]?.summary.suggestTitle(title)
                    }
                    if let modelEvent = fresh.last(where: { $0.kind == "model" })?.payload {
                        if let provider = modelEvent["provider"]?.stringValue.flatMap(AgentProvider.init(rawValue:)) {
                            records[id]?.summary.modelProvider = provider
                        }
                        if let model = modelEvent["model"]?.stringValue, !model.isEmpty {
                            records[id]?.summary.modelName = model
                        }
                    }
                    if let proposed = batch.events.last(where: { $0.kind == "projectNameSuggested" })?.payload?["name"]?.stringValue,
                       let project = records[id]?.summary.projectName, let name = ProjectDisplayName.candidate(proposed)
                    {
                        Task {
                            if await (try? ApelinService.app.projectRename(.init(projectID: project, displayName: name, onlyIfAutomatic: true)))?.changed == true {
                                NotificationCenter.default.post(name: .apelinProjectsChanged, object: nil)
                            }
                        }
                    }
                    if let finished = fresh.last(where: { $0.kind == "compactionFinished" }) {
                        compactions.removeValue(forKey: id)?.resume(with: .success(Self.compactionResult(finished)))
                    }
                    let wasWorking = records[id]?.summary.isWorking
                    let runsTurn = transcript(id).isActive
                    let isWorking = runsTurn || records[id]?.isSending == true
                    records[id]?.summary.isWorking = isWorking
                    let turnMoved = isWorking != wasWorking || echoed
                    if !batch.events.isEmpty || turnMoved {
                        changed(id, urgent: turnMoved || batch.finished)
                    }
                    if batch.finished {
                        if let end = records[id]?.missedEnd(of: batch, isWorking: runsTurn) {
                            var event = batch.events.last { $0.seq == end }
                            if event == nil {
                                event = await (try? ApelinService.app.attach(task, afterSeq: EventSeq(end.rawValue - 1), waitMilliseconds: 0).events.first)
                            }
                            if records[id]?.task == task {
                                records[id]?.takeMissedEnd(event, at: end)
                                if records[id]?.isSending == true {
                                    records[id]?.summary.isWorking = true
                                }
                                changed(id)
                            }
                        }
                        return
                    }
                } catch let error as ApelinError where error.code == .notFound {
                    let isSending = records[id]?.isSending == true
                    records[id]?.summary.isWorking = isSending
                    changed(id)
                    return
                } catch is CancellationError { return }
                catch { try? await Task.sleep(for: .seconds(2)) }
            }
        }
    }

    @discardableResult
    private func settleSending(in id: UUID, against events: [TaskEvent]) -> Bool {
        guard let draftID = records[id]?.draft.id, let echoed = records[id]?.takeEchoed(by: events) else { return false }
        for (draft, event) in echoed {
            // persisted-read: one event's field, nothing written back from it
            let saved = (try? event.payload?["attachments"]?.decode([AgentAttachment].self)) ?? []
            let sent = ComposerAttachment.wireParts(of: draft.attachments)
            guard saved.count == sent.count else { continue }
            zip(saved, sent).forEach {
                if let path = attachmentPath($0, in: id) {
                    attachmentCache[path] = $1.file
                }
            }
        }
        if records[id]?.draft.id != draftID {
            onDraftRestored?(id)
        }
        return !echoed.isEmpty
    }

    @objc private dynamic func changed(_ id: UUID, urgent: Bool = true) {
        persist(id, urgent: urgent)
        onChange?()
    }

    @objc private dynamic func clearSaveSlot(_ id: UUID) {
        saves[id]?.deferred?.cancel()
        saves[id] = saves[id]?.isSaving == true ? SaveSlot(isSaving: true) : nil
    }

    @objc private dynamic func persist(_ id: UUID, urgent: Bool = false) {
        guard records[id] != nil else { clearSaveSlot(id); return }
        if saves[id]?.isSaving == true {
            saves[id, default: SaveSlot()].pendingUrgent = (saves[id]?.pendingUrgent == true) || urgent
            return
        }
        let due = saves[id]?.savedAt.map { $0 + Self.saveInterval } ?? .now
        if urgent || due <= .now {
            saves[id]?.deferred?.cancel()
            saves[id]?.deferred = nil
            write(id)
        } else if saves[id]?.deferred == nil {
            saves[id, default: SaveSlot()].deferred = Task { [weak self] in
                try? await Task.sleep(until: due)
                guard !Task.isCancelled, let self else { return }
                saves[id]?.deferred = nil
                write(id)
            }
        }
    }

    @objc dynamic func saveNow(drained: @escaping () -> Void) {
        saves.compactMap { ($0.value.deferred != nil || $0.value.pendingUrgent != nil) ? $0.key : nil }
            .forEach { persist($0, urgent: true) }
        savesDrained.append(drained)
        drainSaves()
    }

    @objc private dynamic func drainSaves() {
        guard !saves.values.contains(where: \.isSaving) else { return }
        let callbacks = savesDrained
        savesDrained = []
        callbacks.forEach { $0() }
    }

    @objc private dynamic func write(_ id: UUID) {
        guard records[id] != nil else { clearSaveSlot(id); return }
        saves[id, default: SaveSlot()].isSaving = true
        revision += 1
        let revision = revision
        Task { [store, weak self] in
            guard let self else { return }
            if deferredIDs.contains(id) {
                guard await ensureLoaded(id) else {
                    saves[id, default: SaveSlot()].isUnsaved = true
                    saves[id]?.pendingUrgent = nil
                    saves[id]?.isSaving = false
                    drainSaves()
                    return
                }
            }
            guard let record = records[id] else {
                saves[id]?.isSaving = false
                clearSaveSlot(id)
                drainSaves()
                return
            }
            var failure: Error?
            do { try await store.save(record, revision: revision) }
            catch { failure = error }
            if let failure {
                saves[id, default: SaveSlot()].isUnsaved = true
                onSaveFailure?(failure)
            } else if saves[id]?.isUnsaved == true {
                saves[id]?.isUnsaved = false
                onSaveRecovered?()
                retryUnsaved()
            }
            saves[id]?.isSaving = false
            saves[id]?.savedAt = .now
            if let urgent = saves[id]?.pendingUrgent {
                saves[id]?.pendingUrgent = nil
                persist(id, urgent: urgent)
            } else if records[id] == nil {
                saves.removeValue(forKey: id)
            }
            drainSaves()
        }
    }

    @objc dynamic func retryUnsaved() {
        saves.compactMap { $0.value.isUnsaved ? $0.key : nil }.forEach { persist($0, urgent: true) }
    }
}

@MainActor
private final class PendingSend {
    let chat: UUID
    let draft: UUID
    @objc private(set) dynamic var isWithdrawn = false
    private var outcome: Result<Void, Error>?
    private var waiter: CheckedContinuation<Void, Error>?

    init(chat: UUID, draft: UUID) {
        (self.chat, self.draft) = (chat, draft)
    }

    func end(_ outcome: Result<Void, Error>) {
        guard self.outcome == nil else { return }
        self.outcome = outcome
        waiter?.resume(with: outcome)
        waiter = nil
    }

    @objc dynamic func withdraw() {
        isWithdrawn = true
        end(.failure(CancellationError()))
    }

    func value() async throws {
        guard let outcome else { return try await withCheckedThrowingContinuation { waiter = $0 } }
        return try outcome.get()
    }
}

private extension DataFolder {
    func temporaryFolder(of id: UUID) -> URL {
        root.appendingPathComponent("Temporary/" + id.uuidString)
    }

    /// Removes a temporary conversation's real directory under `Temporary/` without following symlinks.
    func removeTemporaryFolder(of id: UUID) throws {
        let folder = temporaryFolder(of: id)
        var metadata = stat()
        if lstat(folder.path, &metadata) != 0 {
            guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return
        }
        guard metadata.st_mode & S_IFMT == S_IFDIR,
              let rootPath = CanonicalPath.resolve(root.path),
              CanonicalPath.resolve(folder.path) == rootPath + "/Temporary/" + id.uuidString
        else { throw CocoaError(.fileWriteInvalidFileName) }
        try FileManager.default.removeItem(at: folder)
    }
}
