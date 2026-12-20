import Litext
import Then
import UIKit

final class RootInterfaceController: UIViewController, UINavigationControllerDelegate, UIGestureRecognizerDelegate {
    private static let sidebarWidth: CGFloat = 340
    private static let minimumPageWidth: CGFloat = 402
    private static let drawerMargin: CGFloat = 64
    private static let maximumDrawerWidth: CGFloat = 400

    let navigator = DetailNavigator()
    private let sidebar = SidebarController()
    private let chatRuntime = ChatRuntime()
    @objc private dynamic var restoredChat = false
    @objc private dynamic var opensChatAfterWelcome = false
    private var pendingLink: ApelinLink?
    @objc private dynamic var isResolvingLink = false
    @objc private dynamic var isSidebarHidden = false
    @objc private dynamic var drawerProgress: CGFloat = 0
    @objc private dynamic var panStart: CGFloat = 0
    private var laidOutAsDrawer: Bool?

    @objc private dynamic lazy var sidebarNavigation = UINavigationController(rootViewController: sidebar)
    @objc private dynamic lazy var chatController = ChatController().then { page in
        page.runtime = chatRuntime
        page.onDelete = { [weak self, weak page] id in self?.sidebar.delete(id, from: .moreMenu, presenter: page) }
        page.onSelectHistoryChat = { [weak self] chat in self?.sidebar.select(chat) }
    }

    @objc private dynamic lazy var shade = UIButton(type: .custom, primaryAction: UIAction { [weak self] _ in
        self?.setDrawerOpen(false)
    }).then {
        $0.backgroundColor = UIColor.black.withAlphaComponent(0.25)
        $0.accessibilityLabel = String(localized: "Hide Sidebar")
    }

    @objc private dynamic var isDrawer: Bool {
        let width = viewIfLoaded?.bounds.width ?? 0
        return traitCollection.horizontalSizeClass == .compact || (width > 0 && width < Self.sidebarWidth + Self.minimumPageWidth)
    }

    @objc private dynamic var drawerWidth: CGFloat {
        min(view.bounds.width - Self.drawerMargin, Self.maximumDrawerWidth)
    }

    @objc private dynamic var isSidebarShown: Bool {
        isDrawer ? drawerProgress > 0 : !isSidebarHidden
    }

    @objc private dynamic static var savedChatID: UUID? {
        UserDefaults.standard.string(forKey: "chat.selectedID").flatMap(UUID.init(uuidString:))
    }

    init() {
        super.init(nibName: nil, bundle: nil)
        sidebar.runtime = chatRuntime
        sidebar.onSelect = { [weak self] chat, picked in self?.open(chat, picked: picked) }
        sidebar.onProjectsLoaded = { [weak self] in self?.restoreChatIfReady() }
        sidebar.onSendPrompt = { [weak self] text in self?.chatController.sendPrompt(text) }
        chatRuntime.onChange = { [weak self] in
            guard let self else { return }
            sidebar.refresh()
            restoreChatIfReady()
            chatController.refreshRuntime()
            ChatWidgetPublisher.shared.chatsChanged()
        }
        ChatWidgetPublisher.shared.attach(chatRuntime)
        ChatRuntime.active = chatRuntime
        chatRuntime.onDraftRestored = { [weak self] id in self?.chatController.restoreDraft(for: id) }
        chatRuntime.onUnsentReturned = { [weak self] id, returned in self?.chatController.unsentReturned(returned, to: id) }
        chatRuntime.onError = { [weak self] error in self?.presentNotice(title: "Unable to Load Chats", message: error.readableMessage) }
        chatRuntime.onSaveFailure = { [weak self] error in self.map { StorageWarning.saveFailed(error, from: $0) } }
        chatRuntime.onSaveRecovered = { StorageWarning.saveRecovered() }
        chatRuntime.onBuildsCompleted = { [weak self] count in self.map { StarPrompt.buildsCompleted(count, from: $0) } }
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) {
        fatalError("Use init()")
    }

    @objc private dynamic func restoreChatIfReady() {
        guard !WelcomeFlow.shouldPresent, chatRuntime.isLoaded, !isResolvingLink else { return }
        if let link = pendingLink {
            pendingLink = nil
            open(link)
            guard link.isImport else { return }
        }
        guard !restoredChat else { return }
        if let saved = Self.savedChatID, let summary = chatRuntime.records[saved]?.summary {
            restoredChat = true
            sidebar.select(summary)
        } else if sidebar.hasLoadedProjects {
            restoredChat = true
            if isDrawer || traitCollection.userInterfaceIdiom == .phone || opensChatAfterWelcome {
                sidebar.startNewChat(picked: false)
            }
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .panelBackground
        AccountCatalogCache.shared.warmUp()
        Task { await chatRuntime.load(keeping: Self.savedChatID) }
        for (name, action) in [
            (UIApplication.willEnterForegroundNotification, #selector(enteredForeground)),
            (UIApplication.didEnterBackgroundNotification, #selector(enteredBackground)),
            (UIApplication.didBecomeActiveNotification, #selector(syncViewedChat)),
            (UIApplication.willResignActiveNotification, #selector(resignedActive)),
        ] {
            NotificationCenter.default.addObserver(self, selector: action, name: name, object: nil)
        }
        if #available(iOS 17.0, *) {
            navigator.traitOverrides.userInterfaceLevel = .elevated
        } else {
            setOverrideTraitCollection(UITraitCollection(userInterfaceLevel: .elevated), forChild: navigator)
        }
        for child in [sidebarNavigation, navigator] {
            addChild(child)
            view.addSubview(child.view)
            child.didMove(toParent: self)
        }
        navigator.delegate = self
        navigator.view.layer.shadowColor = UIColor.black.cgColor
        navigator.view.layer.shadowRadius = 12
        view.addSubview(shade)
        for target in [shade as UIView, navigator.view!] {
            target.addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(panDrawer)).then { $0.delegate = self })
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard WelcomeFlow.shouldPresent else { StorageWarning.checkFreeSpace(from: self); return }
        presentWelcome()
    }

    @objc private dynamic func enteredForeground() {
        chatRuntime.retryUnsaved()
        StorageWarning.checkFreeSpace(from: self)
    }

    @objc private dynamic func enteredBackground() {
        let task = UIApplication.shared.beginBackgroundTask(withName: "Save Chats")
        chatRuntime.saveNow { UIApplication.shared.endBackgroundTask(task) }
    }

    @objc private dynamic func resignedActive() {
        chatRuntime.viewedChat = nil
    }

    @objc private dynamic func syncViewedChat() {
        let isLooking = UIApplication.shared.applicationState == .active && !(isDrawer && drawerProgress > 0)
        chatRuntime.viewedChat = isLooking ? (navigator.topViewController as? ChatController)?.chat?.id : nil
    }

    @objc dynamic func presentWelcome() {
        guard presentedViewController == nil else { return }
        WelcomeFlow.present(from: self) { [weak self] project in
            guard let self else { return }
            if let project {
                restoredChat = true
                sidebar.openCreatedProject(project)
            } else {
                opensChatAfterWelcome = true
            }
            restoreChatIfReady()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if laidOutAsDrawer != isDrawer {
            laidOutAsDrawer = isDrawer
            drawerProgress = 0
            isSidebarHidden = false
            syncBarItems()
            syncVisibility()
            if isDrawer, restoredChat, navigator.viewControllers.first is NothingSelectedController {
                // Re-check after this layout pass settles (issue #38).
                DispatchQueue.main.async { [weak self] in
                    guard let self, isDrawer, navigator.viewControllers.first is NothingSelectedController else { return }
                    sidebar.startNewChat(picked: false)
                }
            }
            DispatchQueue.main.async { [weak self] in self?.syncViewedChat() }
        }
        layoutColumns()
    }

    @objc private dynamic func layoutColumns() {
        let bounds = view.bounds
        let width = isDrawer ? drawerWidth : (isSidebarHidden ? 0 : Self.sidebarWidth)
        let shift = isDrawer ? view.directionalOffset(width * drawerProgress) : 0
        let sidebarFrame = CGRect(x: isDrawer ? 0 : width - Self.sidebarWidth, y: 0, width: isDrawer ? width : Self.sidebarWidth, height: bounds.height)
        let sidebarShift = isDrawer ? view.directionalOffset(-width * 0.25 * (1 - drawerProgress)) : 0
        let detailFrame = isDrawer ? bounds : view.directionalFrame(CGRect(x: width, y: 0, width: bounds.width - width, height: bounds.height))
        place(sidebarNavigation.view, in: view.directionalFrame(sidebarFrame), shift: sidebarShift)
        place(navigator.view, in: detailFrame, shift: shift)
        place(shade, in: bounds, shift: shift)
        shade.alpha = isDrawer ? drawerProgress : 0
        navigator.view.layer.shadowOpacity = isDrawer ? 0.15 : 0
        navigator.view.layer.shadowPath = UIBezierPath(rect: navigator.view.bounds).cgPath
    }

    @objc private dynamic func place(_ subview: UIView, in frame: CGRect, shift: CGFloat) {
        subview.bounds = CGRect(origin: .zero, size: frame.size)
        subview.center = CGPoint(x: frame.midX, y: frame.midY)
        subview.transform = CGAffineTransform(translationX: shift, y: 0)
    }

    @objc private dynamic func syncVisibility() {
        sidebarNavigation.view.isHidden = !isSidebarShown
        shade.isHidden = !isDrawer || drawerProgress == 0
        navigator.view.accessibilityElementsHidden = isDrawer && drawerProgress > 0
    }

    @objc private dynamic func animateLayout(velocity: CGFloat = 0) {
        sidebarNavigation.view.isHidden = false
        shade.isHidden = !isDrawer
        UIView.animate(withDuration: 0.4, delay: 0, usingSpringWithDamping: 1, initialSpringVelocity: velocity, options: [.allowUserInteraction, .beginFromCurrentState]) {
            self.layoutColumns()
            self.navigator.view.layoutIfNeeded()
        } completion: { _ in
            self.syncVisibility()
        }
    }

    @objc dynamic func setDrawerOpen(_ open: Bool, velocity: CGFloat = 0) {
        guard isDrawer else { return }
        (open ? navigator.view : sidebarNavigation.view).endEditing(true)
        drawerProgress = open ? 1 : 0
        syncBarItems()
        animateLayout(velocity: velocity)
        syncViewedChat()
    }

    @objc private dynamic func toggleSidebar() {
        if isDrawer {
            setDrawerOpen(drawerProgress == 0)
        } else {
            isSidebarHidden.toggle()
            syncBarItems()
            animateLayout()
        }
    }

    @objc private dynamic func panDrawer(_ pan: UIPanGestureRecognizer) {
        let width = drawerWidth
        guard width > 0 else { return }
        switch pan.state {
        case .began:
            panStart = drawerProgress
            navigator.view.endEditing(true)
            sidebarNavigation.view.isHidden = false
            shade.isHidden = false
        case .changed:
            drawerProgress = min(max(panStart + view.directionalOffset(pan.translation(in: view).x) / width, 0), 1)
            layoutColumns()
        case .ended:
            let velocity = view.directionalOffset(pan.velocity(in: view).x)
            let open = abs(velocity) > 300 ? velocity > 0 : drawerProgress > 0.5
            let distance = abs((open ? 1 : 0) - drawerProgress) * width
            setDrawerOpen(open, velocity: distance > 0 ? abs(velocity) / distance : 0)
        default:
            setDrawerOpen(drawerProgress > 0.5)
        }
    }

    override func accessibilityPerformEscape() -> Bool {
        guard isDrawer, drawerProgress > 0 else { return false }
        setDrawerOpen(false)
        return true
    }

    private func open(_ chat: ChatSummary?, picked: Bool) {
        defer { syncViewedChat() }
        guard let chat else {
            if isDrawer {
                sidebar.startNewChat(picked: picked)
            } else if !(navigator.viewControllers.first is NothingSelectedController) {
                navigator.show(NothingSelectedController())
            }
            return
        }
        UserDefaults.standard.set(chat.id.uuidString, forKey: "chat.selectedID")
        chatController.use(chat)
        if navigator.viewControllers.first !== chatController {
            navigator.show(chatController)
        } else if navigator.topViewController !== chatController {
            navigator.popToRootViewController(animated: false)
        }
        if picked, drawerProgress > 0 {
            setDrawerOpen(false)
        }
    }

    func open(_ link: ApelinLink) {
        guard link != .app else { return }
        guard !WelcomeFlow.shouldPresent else { pendingLink = link.isImport ? link : pendingLink; return }
        guard chatRuntime.isLoaded else { pendingLink = link; return }
        if link.isImport {
            guard case let .importRepository(address, branch) = link else { RepositoryImportFlow.reportUnreadableLink(); return }
            RepositoryImportFlow.open(RepositoryImportPlan.Request(address: address, branch: branch), from: self) { [weak self] project, imported in
                guard let self else { return }
                guard imported else { open(.project(project.projectID ?? project.name)); return }
                restoredChat = true
                sidebar.openCreatedProject(project)
            }
            return
        }
        isResolvingLink = true
        Task { [weak self] in
            guard let self else { return }
            let destination = await ChatLinkTarget.resolve(link, in: chatRuntime)
            isResolvingLink = false
            guard let destination else {
                ChatLinkTarget.reportUnresolved(link)
                restoreChatIfReady()
                return
            }
            restoredChat = true
            let (summary, draft): (ChatSummary, String?) = switch destination {
            case let .chat(summary): (summary, nil)
            case let .newChat(project, draft): (chatRuntime.newChat(project: project, preferring: nil), draft)
            }
            if let draft {
                chatRuntime.saveDraft(ComposerDraft(text: draft), for: summary.id)
            }
            sidebar.select(summary)
            setDrawerOpen(false)
            guard draft != nil else { return }
            chatController.restoreDraft(for: summary.id)
            chatController.beginTyping()
        }
    }

    @objc private dynamic func syncBarItems() {
        navigator.topViewController.map(syncBarItems(on:))
    }

    @objc private dynamic func syncBarItems(on controller: UIViewController) {
        let item = controller.navigationItem
        let isRoot = navigator.viewControllers.first === controller
        var leading = (item.leftBarButtonItems ?? []).filter { !($0 is RootBarItem) }
        var trailing = (item.rightBarButtonItems ?? []).filter { !($0 is RootBarItem) }
        if !isDrawer || isRoot {
            if leading.isEmpty {
                item.leftItemsSupplementBackButton = true
            }
            let label = isSidebarShown ? String(localized: "Hide Sidebar") : String(localized: "Show Sidebar")
            leading.insert(RootBarItem(symbol: isDrawer ? "line.3.horizontal" : "sidebar.leading", label: label) { [weak self] in self?.toggleSidebar() }, at: 0)
        }
        if isRoot, !isSidebarShown {
            trailing.insert(RootBarItem(symbol: "square.and.pencil", label: String(localized: "New Chat")) { [weak self] in self?.sidebar.startNewChat() }, at: 0)
        }
        item.leftBarButtonItems = leading.isEmpty ? nil : leading
        item.rightBarButtonItems = trailing.isEmpty ? nil : trailing
    }

    override var childForStatusBarStyle: UIViewController? {
        navigator
    }

    override var childForStatusBarHidden: UIViewController? {
        navigator
    }

    override var childForHomeIndicatorAutoHidden: UIViewController? {
        navigator
    }

    @objc dynamic func navigationController(_: UINavigationController, willShow viewController: UIViewController, animated _: Bool) {
        syncBarItems(on: viewController)
    }

    @objc dynamic func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard let pan = gesture as? UIPanGestureRecognizer, isDrawer, presentedViewController == nil else { return false }
        let velocity = pan.velocity(in: view)
        guard abs(velocity.x) > abs(velocity.y) else { return false }
        let outward = view.directionalOffset(velocity.x)
        guard pan.view !== shade else { return outward < 0 }
        let rightward = !view.laysOutRightToLeft
        var touched = navigator.view.hitTest(pan.location(in: navigator.view), with: nil)
        while let current = touched {
            let blocksPan = (current as? TextLabelView)?.selectionRange != nil
                || (current as? UIScrollView).map { scroll in
                    rightward ? scroll.contentOffset.x > -scroll.adjustedContentInset.left + 0.5
                        : scroll.contentOffset.x < scroll.contentSize.width + scroll.adjustedContentInset.right - scroll.bounds.width - 0.5
                } == true
            if blocksPan {
                return false
            }
            touched = current.superview
        }
        return drawerProgress == 0 && outward > 0 && navigator.viewControllers.count == 1
    }
}

private final class RootBarItem: UIBarButtonItem {
    convenience init(symbol: String, label: String, action: @escaping () -> Void) {
        self.init(image: UIImage(systemName: symbol), primaryAction: UIAction { _ in action() })
        accessibilityLabel = label
    }
}
