import ApelinProtocol
import ListViewKit
import Litext
import SnapKit
import SPIndicator
import UIKit

/// Single conversation detail page reused across chat switches (`use(_:)`).
final class ChatController: UIViewController, ComposerView.Delegate, UIScrollViewDelegate {
    private(set) var chat: ChatSummary?
    var runtime: ChatRuntime!
    @objc dynamic var onDelete: ((UUID) -> Void)?
    var onSelectHistoryChat: ((ChatSummary) -> Void)?

    private let titleView = ChatTitleView()
    private var messageList = ListView<ChatMessage>()
    private let composer = ComposerView()
    private let composerBackground = UIView()
    private let topBlur = ChatTopBlurView()
    private let latestMessageButton = UIButton(type: .system)
    @objc private dynamic weak var tracePage: TraceController?
    private var quietWork: DispatchWorkItem?

    private var messages: [ChatMessage] = []
    @objc private dynamic var turnMessage: UUID?
    @objc private dynamic var followedTurn: UUID?
    private var turnPace = TurnFollowing.Pace()
    private var shownApproval: ChatMessage?
    @objc private dynamic var checkingOwner: UUID?
    @objc private dynamic var stoppableChat: UUID?
    @objc private dynamic var awaitingHydration: UUID?
    @objc private dynamic var isSwitchingChat = false
    @objc private dynamic var typesOnAppear = false
    private var unsent: [UUID: (messages: Int, attachmentsLeftOut: Int)] = [:]
    @objc private dynamic var needsInitialScroll = false
    @objc private dynamic var holdsLatestMessage = false
    private var readingPlace: (row: ChatMessage.ID, fraction: CGFloat)?
    @objc private dynamic var lastLayoutWidth: CGFloat = 0
    private var modelLoader: Task<Void, Never>?
    private var selectionCheck: Task<Void, Never>?
    @objc private dynamic var attachmentImport: ComposerAttachmentImport?
    private lazy var branchPicker = ChatBranchPicker(bar: composer.modelBar, page: self) { [weak self] project in
        self?.runtime.records.values.contains { $0.summary.projectName == project && ($0.summary.isWorking || $0.isSending) } ?? false
    }

    @objc private dynamic var distanceFromLatestMessage: CGFloat {
        max(0, messageList.maximumContentOffset.y - messageList.contentOffset.y)
    }

    private var rowMetrics: (height: CGFloat, scale: CGFloat) {
        ((view.window?.bounds.height ?? view.bounds.height) * 0.3, (view.window ?? view).traitCollection.displayScale)
    }

    init() {
        super.init(nibName: nil, bundle: nil)
        titleView.onTap = { [weak self] in self?.presentConversationHistory() }
        navigationItem.titleView = titleView
        navigationItem.largeTitleDisplayMode = .never
        let more = UIBarButtonItem(image: UIImage(systemName: "ellipsis"), menu: nil)
        more.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self, weak more] completion in
            guard let self, let more, let chat else { completion([]); return }
            ChatActions.menu(
                for: chat, runtime: runtime, from: self, anchor: more,
                onPrepareDistribution: { [weak self] in self?.sendPrompt($0) },
                onDelete: { [weak self] in self?.onDelete?($0) },
                completion: completion,
            )
        }])
        more.accessibilityLabel = String(localized: "More")
        navigationItem.rightBarButtonItem = more
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .pageBackground
        replaceMessageList()
        [topBlur, composerBackground, composer, latestMessageButton].forEach(view.addSubview)

        composerBackground.backgroundColor = .pageBackground
        let separator = UIView()
        separator.backgroundColor = .separator
        composerBackground.addSubview(separator)
        separator.snp.makeConstraints { make in
            make.leading.top.trailing.equalToSuperview()
            make.height.equalTo(1 / max(traitCollection.displayScale, 1))
        }

        composer.delegate = self
        composer.approvalSection.onDecision = { [weak self] request, decision, alwaysAllowScreen in
            guard let self, let chat else { return }
            Task { await self.decide(request, decision, in: chat.id, alwaysAllowScreen: alwaysAllowScreen) }
        }
        composer.modelBar.onEffortChanged = { ComposerModelPreferences.effort = $0 }
        composer.modelBar.onTierChanged = { ComposerModelPreferences.tier = $0 }
        composer.modelBar.button.showsMenuAsPrimaryAction = true
        composer.modelBar.button.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            guard let self else { completion([]); return }
            loadModelMenu(completion: completion)
        }])

        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(updateModelSelection), name: .composerModelSelectionChanged, object: nil)
        center.addObserver(self, selector: #selector(ensureModelSelection), name: .enabledModelsChanged, object: nil)
        center.addObserver(self, selector: #selector(ensureModelSelection), name: ModelLimitsStore.didChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(appDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
        updateModelSelection()

        let safe = view.safeAreaLayoutGuide
        composer.snp.makeConstraints { make in
            if #available(iOS 17.0, *) {
                view.keyboardLayoutGuide.usesBottomSafeArea = false
                make.bottom.lessThanOrEqualTo(view.keyboardLayoutGuide.snp.top).offset(-composer.spacing)
                make.bottom.lessThanOrEqualTo(safe)
                make.bottom.equalTo(safe).priority(.high)
            } else {
                make.bottom.equalTo(view.keyboardLayoutGuide.snp.top)
            }
            make.centerX.equalTo(safe)
            make.width.lessThanOrEqualTo(750)
            make.leading.greaterThanOrEqualTo(safe)
            make.trailing.lessThanOrEqualTo(safe)
            make.width.equalTo(safe).priority(.low)
        }
        composerBackground.snp.makeConstraints { make in
            make.leading.trailing.equalToSuperview()
            make.bottom.equalToSuperview().offset(128) // covers keyboard bounce
            make.top.equalTo(composer.snp.top).offset(-4)
        }

        var config: UIButton.Configuration = .plain()
        if #available(iOS 26, *) {
            config = .glass()
        } else {
            config.background.customView = UIVisualEffectView(effect: UIBlurEffect(style: .systemMaterial))
        }
        config.image = UIImage(systemName: "chevron.down")
        config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 17, weight: .semibold)
        config.baseForegroundColor = .label
        config.cornerStyle = .capsule
        latestMessageButton.configuration = config
        latestMessageButton.accessibilityLabel = String(localized: "Scroll to latest message")
        latestMessageButton.isHidden = true
        latestMessageButton.alpha = 0
        latestMessageButton.addAction(UIAction { [weak self] _ in self?.revealLatestMessage() }, for: .touchUpInside)
        latestMessageButton.snp.makeConstraints { make in
            make.centerX.equalTo(safe)
            make.bottom.equalTo(composerBackground.snp.top).offset(-8)
            make.size.equalTo(44)
        }
    }

    @objc private dynamic func replaceMessageList() {
        let (contentInset, indicatorInset) = (messageList.contentInset, messageList.verticalScrollIndicatorInsets)
        messageList.delegate = nil
        messageList.layer.mask = nil
        messageList.removeFromSuperview()
        messageList = ListView<ChatMessage>()
        let insets = view.safeAreaInsets
        messageList.frame = view.bounds.inset(by: UIEdgeInsets(top: 0, left: insets.left, bottom: 0, right: insets.right))
        messageList.contentInset = contentInset
        messageList.verticalScrollIndicatorInsets = indicatorInset
        messageList.backgroundColor = .clear
        messageList.keyboardDismissMode = .interactive
        messageList.delegate = self
        messageList.rows {
            ListRow(ChatActivityRow.self).when(\.role.isActivity).height { ChatActivityRow.height(for: $0, width: $1.width) }.configure { [weak self] row, message, _ in
                row.show(message)
                row.onToggle = { [weak self] in
                    guard let self, case .thinking = message.role else { return }
                    let page = TraceController(message: message)
                    tracePage = page
                    presentPageAsFormSheet(page)
                }
            }
            ListRow(ChatCompactionRow.self).when { $0.role == .compaction }.height { ChatCompactionRow.height(for: $0, width: $1.width) }.configure { [weak self] row, message, _ in
                row.show(message)
                row.onOpen = { [weak self] in self?.presentPageAsFormSheet(ChatCompactionController(summary: message.text)) }
            }
            ListRow(ChatFailureRow.self).when { $0.failure != nil }.heightDependsOnIndex().height { [weak self] message, context in
                let canRetry = self?.retryableUserMessage(before: message.id) != nil
                return ChatFailureRow.height(for: message, width: context.width, showsRetry: canRetry)
            }.configure { [weak self] row, message, _ in
                row.show(message)
                let wasShowing = row.onRetry != nil
                let canRetry = self?.retryableUserMessage(before: message.id) != nil
                row.onRetry = canRetry ? { [weak self] in self?.retryFailedTurn(at: message.id) } : nil
                if wasShowing != canRetry {
                    self?.messageList.invalidateLayout(forRowWith: message.id)
                }
            }
            ListRow(ChatMessageRow.self).height { [weak self] message, context in
                let (heightLimit, scale) = self?.rowMetrics ?? (0, 0)
                return ChatMessageRow.height(for: message, width: context.width, maximumAttachmentHeight: heightLimit, displayScale: scale)
            }.configure { [weak self] row, message, _ in
                let chatID = self?.chat?.id
                (row.attachmentHeightLimit, row.displayScale) = self?.rowMetrics ?? (0, 0)
                let isStreaming = self?.chat?.isWorking == true
                    && message.id == self?.messages.last(where: { $0.role == .assistant })?.id
                row.show(message, isStreaming: isStreaming)
                row.onAttachmentLayoutChanged = { [weak self] in
                    guard let self, chat?.id == chatID else { return }
                    messageList.reconfigureRow(with: message.id)
                    messageList.invalidateLayout(forRowWith: message.id)
                }
                row.onPreview = { [weak self] in self?.onComposerPreviewAttachment($0) }
                row.onPreviewImages = { [weak self] in self?.previewAttachments($0, selectedID: $1) }
                let messageID = message.id
                row.contextMenuProvider = { [weak self, weak row] pointInRowContentView in
                    guard let self, let row, chat?.id == chatID else { return nil }
                    let pointInListView = messageList.convert(pointInRowContentView, from: row.contentView)
                    guard !hasActivatedEventOnLabel(location: pointInListView) else { return nil }
                    let current = messages.first(where: { $0.id == messageID }) ?? message
                    return messageContextMenu(for: current, in: chatID, row: row)
                }
            }
        }
        view.insertSubview(messageList, at: 0)
        setContentScrollView(messageList, for: .top)
        if #available(iOS 26, *) {
            messageList.topEdgeEffect.isHidden = true
        }
        messageList.snp.makeConstraints { make in
            make.top.bottom.equalToSuperview()
            make.leading.trailing.equalTo(view.safeAreaLayoutGuide)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        sayUnsent()
        guard typesOnAppear else { return }
        typesOnAppear = false
        composer.beginEditing()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        let width = view.bounds.width - view.safeAreaInsets.left - view.safeAreaInsets.right
        guard width != lastLayoutWidth else { return }
        if lastLayoutWidth > 0, !needsInitialScroll {
            if distanceFromLatestMessage <= 2 {
                holdsLatestMessage = true
            } else if !holdsLatestMessage, readingPlace == nil {
                let line = messageList.contentOffset.y + messageList.adjustedContentInset.top
                readingPlace = messageList.indicesForVisibleRows.sorted().lazy.compactMap { [messageList] index -> (ChatMessage.ID, CGFloat)? in
                    let frame = messageList.rectForRow(at: index)
                    guard frame.height > 0, frame.maxY > line else { return nil }
                    return (messageList.content[index].id, min(max((line - frame.minY) / frame.height, 0), 1))
                }.first
            }
        }
        lastLayoutWidth = width
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bottom = max(max(view.bounds.height - composerBackground.frame.minY, 0) - view.safeAreaInsets.bottom, 0)
        if messageList.contentInset.bottom != bottom + 16 {
            let keepsLatest = followedTurn != nil || distanceFromLatestMessage <= 2
            messageList.contentInset.bottom = bottom + 16
            if keepsLatest {
                scrollToLatest()
            }
        }
        if messageList.verticalScrollIndicatorInsets.bottom != bottom {
            messageList.verticalScrollIndicatorInsets.bottom = bottom
        }
        // Wait until `use(_:)` finishes swapping rows before settling initial bottom scroll.
        if needsInitialScroll, !isSwitchingChat, view.window != nil, messageList.bounds.width > 0, messageList.bounds.height > 0 {
            needsInitialScroll = false
            for _ in 0 ... messageList.content.count {
                let prev = (messageList.contentOffset.y, messageList.maximumContentOffset.y)
                messageList.scrollToBottom(animated: false)
                messageList.layoutIfNeeded()
                let curr = (messageList.contentOffset.y, messageList.maximumContentOffset.y)
                if abs(curr.0 - curr.1) <= 0.5 || (abs(curr.0 - prev.0) <= 0.5 && abs(curr.1 - prev.1) <= 0.5) {
                    break
                }
            }
            needsInitialScroll = abs(messageList.contentOffset.y - messageList.maximumContentOffset.y) > 0.5
        }
        if holdsLatestMessage {
            messageList.layoutIfNeeded()
            if distanceFromLatestMessage > 0.5 {
                scrollToLatest()
            }
        } else if let place = readingPlace {
            readingPlace = nil
            if !messageList.isTracking, !messageList.isDecelerating {
                messageList.layoutIfNeeded()
                let frame = messageList.rectForRow(with: place.row)
                let target = min(max(frame.minY + place.fraction * frame.height - messageList.adjustedContentInset.top, messageList.minimumContentOffset.y), messageList.maximumContentOffset.y)
                if frame.height > 0, abs(target - messageList.contentOffset.y) > 0.5 {
                    messageList.contentOffset = CGPoint(x: messageList.contentOffset.x, y: target)
                }
            }
        }
        updateLatestMessageButton()
        topBlur.frame = CGRect(x: 0, y: 0, width: view.bounds.width, height: min(view.bounds.height, view.safeAreaInsets.top + 20))
    }

    func use(_ chat: ChatSummary) {
        loadViewIfNeeded()
        let previous = self.chat
        self.chat = chat
        ConversationNotices.shared.withdraw(session: runtime.records[chat.id]?.sessionID)
        updateModelSelection()
        ensureModelSelection()
        branchPicker.show(chat.projectName, isOpening: true)
        title = chat.displayTitle
        titleView.setTitle(chat.displayTitle, animated: previous != nil && view.window != nil)
        guard previous?.id != chat.id else { return }
        (isSwitchingChat, needsInitialScroll, holdsLatestMessage, readingPlace) = (true, true, false, nil)
        defer { isSwitchingChat = false }
        replaceMessageList()
        if let previous, awaitingHydration != previous.id {
            runtime.saveDraft(composer.draft, for: previous.id)
        }
        let deferred = runtime.isDeferred(chat.id)
        awaitingHydration = deferred ? chat.id : nil
        composer.restore(draft: runtime.records[chat.id]?.draft ?? ComposerDraft())
        if deferred {
            let loadingID = chat.id
            Task { [weak self] in
                let loaded = await self?.runtime.ensureLoaded(loadingID) ?? false
                guard let self, loaded, self.chat?.id == loadingID else { return }
                if awaitingHydration == loadingID {
                    awaitingHydration = nil
                    if let draft = runtime.records[loadingID]?.draft, !draft.text.isEmpty || !draft.attachments.isEmpty {
                        composer.restore(draft: draft)
                    }
                }
                needsInitialScroll = true
                refreshRuntime()
                messageList.scrollToBottom(animated: false)
                updateLatestMessageButton()
                view.setNeedsLayout()
            }
        }
        messages = runtime.transcript(chat.id).messages
        turnMessage = TurnFollowing.turnMessage(in: messages)
        followedTurn = runtime.records[chat.id]?.summary.isWorking == true ? turnMessage : nil
        turnPace = TurnFollowing.Pace()
        showTranscript(messages)
        refreshRuntime()
        messageList.scrollToBottom(animated: false)
        updateLatestMessageButton()
        view.setNeedsLayout()
        sayUnsent()
    }

    @objc private dynamic func appDidBecomeActive() {
        if let chat, view.window != nil {
            ConversationNotices.shared.withdraw(session: runtime.records[chat.id]?.sessionID)
        }
        branchPicker.refresh()
        sayUnsent()
    }

    @objc dynamic func refreshRuntime() {
        guard let chat, let summary = runtime.records[chat.id]?.summary else { return }
        let previousModel = (self.chat?.modelProvider, self.chat?.modelName)
        self.chat = summary
        if previousModel != (summary.modelProvider, summary.modelName) {
            updateModelSelection()
        }
        branchPicker.show(summary.projectName)
        if title != summary.displayTitle {
            title = summary.displayTitle
        }
        titleView.setTitle(summary.displayTitle, animated: view.window != nil)
        let transcript = runtime.transcript(chat.id)
        if messages != transcript.messages {
            let items = transcript.messages
            let revealsCompaction = followedTurn == nil && distanceFromLatestMessage <= 2
                && items.last?.role == .compaction && items.last?.id != messages.last?.id
            messages = items
            let message = TurnFollowing.turnMessage(in: items)
            if message != turnMessage {
                (turnMessage, followedTurn, turnPace) = (message, message, TurnFollowing.Pace())
            }
            if let followedTurn {
                turnPace.observe(tokens: TurnFollowing.replyTokens(in: items, after: followedTurn), at: CACurrentMediaTime())
            }
            showTranscript(items)
            if let followed = followedTurn, !messageList.isTracking, !messageList.isDecelerating {
                let animated = !isSwitchingChat && !needsInitialScroll && !UIAccessibility.isReduceMotionEnabled
                let move = TurnFollowing.move(
                    pace: turnPace, offset: messageList.contentOffset.y, latest: messageList.maximumContentOffset.y,
                    messageTop: messageList.rectForRow(with: followed).minY, topInset: max(messageList.adjustedContentInset.top, topBlur.frame.maxY),
                )
                switch move {
                case .latest: messageList.scrollToBottom(animated: animated)
                case let .stop(offset):
                    followedTurn = nil
                    messageList.setContentOffset(CGPoint(x: messageList.contentOffset.x, y: offset), animated: animated)
                }
            }
            if revealsCompaction {
                revealLatestMessage()
            }
            updateLatestMessageButton()
        }
        quietWork?.cancel()
        quietWork = transcript.quietDeadline.map { deadline in
            let item = DispatchWorkItem { [weak self] in
                self?.quietWork = nil
                self?.refreshRuntime()
            }
            // Margin past deadline so rebuilt rows cross `quietDeadline`.
            DispatchQueue.main.asyncAfter(deadline: .now() + max(0, deadline.timeIntervalSinceNow) + 0.05, execute: item)
            return item
        }
        syncApproval(in: messages)
        let stoppable = summary.isWorking ? chat.id : nil
        guard stoppable != stoppableChat else { return }
        stoppableChat = stoppable
        for index in messageList.indicesForVisibleRows where messageList.content.indices.contains(index) {
            messageList.reconfigureRow(with: messageList.content[index].id)
        }
        composer.modelBar.setOutputCancellation(summary.isWorking ? { [weak self] in
            guard let self else { return }
            Task {
                do { try await self.runtime.stop(chat.id) }
                catch { self.presentNotice(title: "Unable to Stop", message: error.readableMessage) }
            }
        } : nil)
    }

    private func decide(_ request: ChatMessage, _ decision: ApprovalDecision, in chatID: UUID, alwaysAllowScreen: Bool = false) async {
        var ownerVerified: Bool?
        if decision == .approve, request.runsAsRoot {
            guard checkingOwner == nil else { return }
            checkingOwner = request.id
            let confirmed = await DeviceOwnerCheck.confirm(reason: String(localized: "Approve a command that runs as root on this device."))
            checkingOwner = nil
            guard confirmed else {
                presentErrorIndicator(title: String(localized: "Not Approved"), message: String(localized: "The request is still waiting."), haptic: .error, announce: false)
                return
            }
            ownerVerified = true
        }
        let allowScreen = alwaysAllowScreen && request.isScreenControl && !request.runsAsRoot && AgentPermissions.mode != .confirm
        do { try await runtime.approve(request.id, in: chatID, decision: decision, ownerVerified: ownerVerified, alwaysAllowScreen: allowScreen) }
        catch { presentNotice(title: "Unable to Send Decision", message: error.readableMessage) }
    }

    private func syncApproval(in items: [ChatMessage]) {
        let request = chat.flatMap { runtime.runsTurn($0.id) ? items.first { $0.role.needsApproval } : nil }
        guard request != shownApproval else { return }
        shownApproval = request
        composer.showApproval(request)
    }

    @objc private dynamic func revealLatestMessage() {
        messageList.scrollToBottom(animated: !UIAccessibility.isReduceMotionEnabled)
        updateLatestMessageButton()
    }

    private func showTranscript(_ items: [ChatMessage]) {
        if let page = tracePage, let message = items.first(where: { $0.id == page.messageID }) {
            page.show(message)
        }
        messageList.apply(items.filter { !$0.role.isApproval }, animated: !isSwitchingChat && !UIAccessibility.isReduceMotionEnabled)
        syncApproval(in: items)
    }

    @objc private dynamic func updateModelSelection() {
        let selection = chat.flatMap { runtime.modelSelection(for: $0.id) } ?? ComposerModelSelection.current
        composer.modelBar.setModelName(selection?.model)
        composer.modelBar.setEfforts(selection?.supportedEfforts ?? [], selected: selection?.effort)
        composer.modelBar.setTiers(selection?.supportedTiers ?? [], selected: selection?.tier)
    }

    @objc private dynamic func scrollToLatest() {
        guard !messageList.isTracking, !messageList.isDecelerating else { return }
        // Direct `contentOffset` rides inherited composer/sidebar animations; `scrollToBottom` skips them.
        if UIView.inheritedAnimationDuration > 0 {
            messageList.contentOffset = messageList.maximumContentOffset
        } else {
            messageList.scrollToBottom(animated: false)
        }
    }

    @objc private dynamic func presentConversationHistory() {
        guard presentedViewController == nil else { return }
        let page = ChatHistorySheetController(runtime: runtime, currentChatID: chat?.id, currentProjectName: chat?.projectName)
        page.onSelect = { [weak self] selected in
            self?.onSelectHistoryChat?(selected)
        }
        presentPageAsFormSheet(page)
    }

    private func hasActivatedEventOnLabel(location: CGPoint) -> Bool {
        var lookup: [UIView] = messageList.subviews
        while !lookup.isEmpty {
            let view = lookup.removeFirst()
            lookup.append(contentsOf: view.subviews)
            if let label = view as? TextLabelView, label.selectionRange != nil {
                if label.selectionContains(location, from: messageList) {
                    return true
                }
                label.clearSelection()
            }
        }
        return false
    }

    private func messageContextMenu(for message: ChatMessage, in chatID: UUID?, row: ChatMessageRow) -> UIMenu? {
        let messageID = message.id
        let latestMessage = { [weak self] () -> ChatMessage? in
            guard let self, chat?.id == chatID else { return nil }
            return messages.first(where: { $0.id == messageID }) ?? message
        }

        var groups: [UIMenu] = []

        if message.role == .user, !message.text.isEmpty || !message.attachments.isEmpty {
            groups.append(UIMenu(options: .displayInline, children: [
                UIAction(title: String(localized: "Edit and Resend"), image: UIImage(systemName: "pencil")) { [weak self] _ in
                    guard let self, let latest = latestMessage() else { return }
                    editAndResend(latest)
                },
            ]))
        }

        if !message.text.isEmpty {
            groups.append(UIMenu(options: .displayInline, children: [
                UIAction(title: String(localized: "Copy"), image: UIImage(systemName: "doc.on.doc")) { [weak self] _ in
                    guard let self, let latest = latestMessage() else { return }
                    copyMessage(latest)
                },
                UIAction(title: String(localized: "View Raw"), image: UIImage(systemName: "eye")) { [weak self] _ in
                    guard let self, let latest = latestMessage() else { return }
                    presentRawMessage(latest)
                },
            ]))
        }

        var shareActions: [UIMenuElement] = []
        if !message.text.isEmpty || !message.attachments.isEmpty,
           row.contentView.bounds.width > 0, row.contentView.bounds.height > 0
        {
            shareActions.append(UIAction(title: String(localized: "Copy as Image"), image: UIImage(systemName: "text.below.photo")) { [weak self, weak row] _ in
                guard let self, let row, chat?.id == chatID else { return }
                copyMessageAsImage(from: row)
            })
        }
        if !message.text.isEmpty {
            shareActions.append(UIAction(title: String(localized: "Share…"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self, weak row] _ in
                guard let self, let latest = latestMessage() else { return }
                shareMessage(latest, from: row)
            })
        }
        if !shareActions.isEmpty {
            groups.append(UIMenu(options: .displayInline, children: shareActions))
        }

        guard !groups.isEmpty else { return nil }
        return UIMenu(children: groups)
    }

    private func copyMessage(_ message: ChatMessage) {
        guard !message.text.isEmpty else { return }
        UIPasteboard.general.string = message.text
        SPIndicator.present(title: String(localized: "Copied"), preset: .done, haptic: .success)
    }

    private func presentRawMessage(_ message: ChatMessage) {
        guard presentedViewController == nil, !message.text.isEmpty else { return }
        let font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: 13, weight: .regular))
        let attributed = NSAttributedString(string: message.text, attributes: [.font: font, .foregroundColor: UIColor.label])
        let page = MonospacedTextViewController(title: String(localized: "Raw Content"), attributedText: attributed)
        page.navigationItem.rightBarButtonItem = .icon(systemName: "doc.on.doc", label: String(localized: "Copy")) { [weak self] in
            self?.copyMessage(message)
        }
        presentPageAsFormSheet(page)
    }

    private func copyMessageAsImage(from row: ChatMessageRow) {
        let contentBounds = row.contentView.bounds
        guard contentBounds.width.isFinite, contentBounds.height.isFinite,
              contentBounds.width > 0, contentBounds.height > 0 else { return }
        let padding: CGFloat = 8
        let size = CGSize(width: contentBounds.width + padding * 2, height: contentBounds.height + padding * 2)
        let format = UIGraphicsImageRendererFormat(for: row.traitCollection)
        format.opaque = true
        let nativeScale = max(row.traitCollection.displayScale, 1)
        let maxDimension: CGFloat = 16384
        format.scale = min(nativeScale, maxDimension / max(size.width, size.height))
        let background = UIColor.pageBackground.resolvedColor(with: row.traitCollection)
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        var image: UIImage?
        row.traitCollection.performAsCurrent {
            image = renderer.image { context in
                background.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                context.cgContext.translateBy(x: padding, y: padding)
                row.contentView.layer.render(in: context.cgContext)
            }
        }
        guard let image else { return }
        UIPasteboard.general.image = image
        SPIndicator.present(title: String(localized: "Copied"), preset: .done, haptic: .success)
    }

    private func shareMessage(_ message: ChatMessage, from row: ChatMessageRow?) {
        guard presentedViewController == nil, !message.text.isEmpty else { return }
        let sheet = UIActivityViewController(activityItems: [message.text], applicationActivities: nil)
        if let popover = sheet.popoverPresentationController {
            if let row, row.window != nil {
                popover.sourceView = row.contentView
                popover.sourceRect = row.contentView.bounds
            } else {
                popover.sourceView = view
                popover.sourceRect = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
            }
        }
        present(sheet, animated: true)
    }

    private func editAndResend(_ message: ChatMessage) {
        guard let chat else { return }
        let draft = ComposerDraft(text: message.text, attachments: message.attachments)
        composer.restore(draft: draft)
        runtime.saveDraft(draft, for: chat.id)
        composer.beginEditing()
    }

    private func retryableUserMessage(before failureID: UUID) -> ChatMessage? {
        guard let index = messages.firstIndex(where: { $0.id == failureID }) else { return nil }
        return messages[..<index].last { $0.role == .user && (!$0.text.isEmpty || !$0.attachments.isEmpty) }
    }

    private func retryFailedTurn(at failureID: UUID) {
        guard let userMessage = retryableUserMessage(before: failureID) else { return }
        if chat?.isWorking == true {
            editAndResend(userMessage)
            return
        }
        onComposerSubmit(draft: ComposerDraft(text: userMessage.text, attachments: userMessage.attachments)) {}
    }

    private func modelMenuElements(from listed: [AgentAccount]) -> [UIMenuElement]? {
        let accounts = EnabledModels.accounts(from: listed)
        guard !accounts.isEmpty else { return nil }
        let selected = chat.flatMap { runtime.modelSelection(for: $0.id) } ?? ComposerModelSelection.current
        return accounts.map { account in
            UIMenu(title: account.account ?? account.provider.displayName, options: .displayInline, children: (account.models ?? []).map { model in
                UIAction(title: model, state: account.provider == selected?.provider && model == selected?.model ? .on : .off) { [weak self] _ in
                    let picked = ComposerModelSelection.selection(of: model, in: account)
                    ComposerModelSelection.current = picked
                    if let self, let chatID = chat?.id {
                        runtime.setModelSelection(picked, for: chatID)
                        updateModelSelection()
                    }
                }
            })
        }
    }

    @objc private dynamic func loadModelMenu(completion: @escaping ([UIMenuElement]) -> Void) {
        guard let chat else { completion([]); return }
        if let cached = AccountCatalogCache.shared.cachedAccounts, let elements = modelMenuElements(from: cached) {
            completion(elements)
            AccountCatalogCache.shared.warmUp()
            return
        }
        modelLoader?.cancel()
        modelLoader = Task { [weak self] in
            guard let self else { completion([]); return }
            do {
                let listed = try await AccountCatalogCache.shared.accounts(forceRefresh: false)
                guard !Task.isCancelled, self.chat?.id == chat.id else { completion([]); return }
                guard let elements = modelMenuElements(from: listed) else {
                    completion([])
                    DispatchQueue.main.async { [weak self] in
                        guard let self, presentedViewController == nil else { return }
                        presentPageAsFormSheet(ModelProvidersController())
                    }
                    return
                }
                completion(elements)
            } catch {
                completion([])
                guard !Task.isCancelled, self.chat?.id == chat.id else { return }
                presentNotice(title: "Models Unavailable", message: error.readableMessage)
            }
        }
    }

    private func previewAttachments(_ attachments: [ComposerAttachment], selectedID: UUID) {
        do { try present(ComposerAttachmentPreview(attachments: attachments, selectedID: selectedID), animated: true) }
        catch { presentNotice(title: "Unable to Preview Attachment", message: error.readableMessage) }
    }

    private func presentErrorIndicator(title: String, message: String, haptic: SPIndicatorHaptic, announce: Bool = true) {
        SPIndicator.present(title: title, message: message, preset: .error, haptic: haptic)
        if announce {
            UIAccessibility.post(notification: .announcement, argument: [title, message].joined(separator: ", "))
        }
    }

    private func applyModelSelection(from listed: [AgentAccount]) {
        let accounts = EnabledModels.accounts(from: listed)
        if let current = ComposerModelSelection.current {
            if let account = accounts.first(where: { $0.provider == current.provider && ($0.models ?? []).contains(current.model) }) {
                let refreshed = ComposerModelSelection.selection(of: current.model, in: account)
                if refreshed != current {
                    ComposerModelSelection.current = refreshed
                }
                return
            }
            guard !listed.contains(where: { $0.provider == current.provider && $0.signedIn && $0.models == nil }) else { return }
        }
        guard let account = accounts.first, let model = account.models?.first else { return }
        ComposerModelSelection.current = ComposerModelSelection.selection(of: model, in: account)
    }

    @objc dynamic func ensureModelSelection() {
        if let cached = AccountCatalogCache.shared.cachedAccounts {
            applyModelSelection(from: cached)
            if AccountCatalogCache.shared.isFresh {
                return
            }
        }
        selectionCheck?.cancel()
        selectionCheck = Task { [weak self] in
            guard let listed = try? await AccountCatalogCache.shared.accounts(forceRefresh: false), !Task.isCancelled else { return }
            self?.applyModelSelection(from: listed)
        }
    }

    @objc dynamic func restoreDraft(for id: UUID) {
        guard chat?.id == id, let draft = runtime.records[id]?.draft else { return }
        composer.restore(draft: draft)
    }

    func unsentReturned(_ returned: DroppedMessages.Returned, to id: UUID) {
        let earlier = unsent[id] ?? (0, 0)
        unsent[id] = (earlier.messages + returned.messages, earlier.attachmentsLeftOut + returned.attachmentsLeftOut)
        sayUnsent()
    }

    @objc private dynamic func sayUnsent() {
        guard let chat, view.window != nil, UIApplication.shared.applicationState == .active,
              let returned = unsent.removeValue(forKey: chat.id) else { return }
        let title = String(localized: "\(returned.messages) Messages Not Sent")
        let message = returned.attachmentsLeftOut > 0
            ? String(localized: "\(returned.attachmentsLeftOut) attachments could not be put back")
            : String(localized: "Back in the input box")
        presentErrorIndicator(title: title, message: message, haptic: .warning)
    }

    @objc dynamic func beginTyping() {
        guard view.window != nil else { typesOnAppear = true; return }
        composer.beginEditing()
    }

    @objc dynamic func sendPrompt(_ text: String) {
        guard chat != nil else { return }
        onComposerSubmit(draft: ComposerDraft(text: text)) {}
    }

    @objc private dynamic func updateLatestMessageButton() {
        let alpha: CGFloat = followedTurn == nil && distanceFromLatestMessage > 2 ? 1 : 0
        guard latestMessageButton.alpha != alpha else { return }
        latestMessageButton.isHidden = false
        UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.18, delay: 0, options: [.beginFromCurrentState, .allowUserInteraction]) {
            self.latestMessageButton.alpha = alpha
        } completion: { _ in
            self.latestMessageButton.isHidden = self.latestMessageButton.alpha == 0
        }
    }

    // MARK: - ComposerView.Delegate

    func onComposerSubmit(draft: ComposerDraft, completion: @escaping @MainActor () -> Void) {
        guard let chat else { completion(); return }
        ConversationNotices.shared.requestAuthorizationIfNeeded()
        let sending = runtime.submit(draft, to: chat.id)
        if let row = messages.last, row.id == draft.id, row.isQueued {
            revealLatestMessage()
        }
        Task {
            defer { completion() }
            do { try await sending.value }
            catch is CancellationError {}
            catch {
                if let reason = (error as? ApelinError)?.reason, let cause = ChatFailure.title(for: reason) {
                    presentErrorIndicator(title: String(localized: "Message Not Sent"), message: cause, haptic: .error)
                } else {
                    presentNotice(title: "Unable to Send Message", message: error.readableMessage)
                }
            }
        }
    }

    @objc dynamic func onComposerBeginEditing() {
        ensureModelSelection()
    }

    func onComposerUpdateDraft(_ draft: ComposerDraft) {
        guard let chat else { return }
        if awaitingHydration == chat.id {
            guard !draft.text.isEmpty || !draft.attachments.isEmpty else { return }
            awaitingHydration = nil
        }
        runtime.saveDraft(draft, for: chat.id)
    }

    func onComposerImport(_ action: ComposerImportAction) {
        guard let chat, presentedViewController == nil else { return }
        let draftID = composer.draft.id
        let importer = ComposerAttachmentImport(presenter: self) { [weak self] item in
            guard let self else { return }
            if self.chat?.id == chat.id, composer.draft.id == draftID {
                composer.insertAttachment(item)
            } else if var draft = runtime.records[chat.id]?.draft, draft.id == draftID {
                draft.attachments.append(item)
                runtime.saveDraft(draft, for: chat.id)
            }
        }
        attachmentImport = importer
        importer.perform(action)
    }

    func onComposerPreviewAttachment(_ attachment: ComposerAttachment) {
        previewAttachments([attachment], selectedID: attachment.id)
    }

    func onComposerRecallLastMessage() {
        guard let lastUser = messages.last(where: { $0.role == .user && (!$0.text.isEmpty || !$0.attachments.isEmpty) }) else { return }
        editAndResend(lastUser)
    }

    // MARK: - UIScrollViewDelegate

    @objc dynamic func scrollViewWillBeginDragging(_: UIScrollView) {
        (holdsLatestMessage, readingPlace, followedTurn) = (false, nil, nil)
    }

    @objc dynamic func scrollViewDidScroll(_: UIScrollView) {
        if holdsLatestMessage, distanceFromLatestMessage > 0.5 {
            scrollToLatest()
        }
        updateLatestMessageButton()
    }
}
