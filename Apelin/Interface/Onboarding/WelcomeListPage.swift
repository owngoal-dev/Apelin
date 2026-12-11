// Copyright (c) 2026 OwnGoal Studio. MIT; see LICENSE beside this file.
// Layout copied from Irisin/Interface/Onboarding/WelcomeRepositoriesController.swift.
import SnapKit
import UIKit

class WelcomeListPage: UIViewController {
    let tableView = FirstFillTableView(frame: .zero, style: .insetGrouped)
    let flow: WelcomeFlow
    lazy var formList = FormList(tableView: tableView)
    @objc private dynamic var action: (() -> Void)?
    @objc dynamic var secondaryTitle: String? {
        nil
    }

    @objc dynamic func secondaryAction() {}
    @objc private(set) dynamic lazy var actionBar = WelcomeActionBar(
        title: String(localized: "Next"),
        secondaryTitle: secondaryTitle,
        action: { [weak self] in self?.action?() },
        secondaryAction: { [weak self] in self?.secondaryAction() },
    )

    init(flow: WelcomeFlow) {
        self.flow = flow
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        fatalError("Use init(flow:)")
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = WelcomeFlow.groupedBackground
        view.addSubview(tableView)
        view.addSubview(actionBar)
        tableView.snp.makeConstraints {
            $0.top.leading.trailing.equalToSuperview()
            $0.bottom.equalTo(actionBar.snp.top)
        }
        actionBar.snp.makeConstraints { $0.leading.trailing.bottom.equalToSuperview() }
        tableView.backgroundColor = WelcomeFlow.groupedBackground
        tableView.delegate = formList
    }

    @objc dynamic func next(_ action: @escaping () -> Void) {
        self.action = action
    }

    func apply(_ sections: [FormSection], changedIDs: Set<String> = []) {
        formList.apply(sections, changedIDs: changedIDs)
    }

    static func introSection(_ text: String) -> FormSection {
        FormSection("intro", rows: [
            .value("intro", title: text, style: .plain, textFont: .preferredFont(forTextStyle: .body), textLines: 0),
        ])
    }
}
