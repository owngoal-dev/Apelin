import ApelinCore
import ApelinProtocol
import UIKit

final class ToolchainCatalogController: CatalogListController {
    var onStart: ((TaskHandle) -> Void)?

    private static let savedKey = "ToolchainCatalog.products.v2"
    private var products: [ToolchainCatalogProduct] = []
    private let installedToolchains: [ToolchainRecord]

    private let columns = [
        TableColumn(title: String(localized: "Swift"), samples: ["5.7.2", "6.4", "—"]),
        TableColumn(title: String(localized: String.LocalizationValue("SDK")), samples: ["88.8", "88.x", "—"]),
        TableColumn(title: String(localized: "Size"), samples: ["888.8M", "8.8G"]),
    ]

    private var metrics: ColumnTableMetrics {
        ColumnTableMetrics(
            columns: columns, category: traitCollection.preferredContentSizeCategory,
            trailingSymbol: !installedToolchains.isEmpty, availableWidth: tableView.bounds.width > 0 ? tableView.bounds.width - 72 : nil,
        )
    }

    override dynamic var catalogRowHeight: CGFloat {
        metrics.rowHeight
    }

    init(installedToolchains: [ToolchainRecord]) {
        self.installedToolchains = installedToolchains
        super.init()
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Command Line Tools")
        tableView.register(ColumnTableHeaderView.self, forHeaderFooterViewReuseIdentifier: ColumnTableHeaderView.reuseIdentifier)
        installRefresh { [weak self] in self?.reloadCatalog() }
        if let data = UserDefaults.standard.data(forKey: Self.savedKey),
           let saved = try? JSONDecoder().decode([ToolchainCatalogProduct].self, from: data), !saved.isEmpty
        {
            products = saved
        } else {
            tableView.backgroundView = LoadingView()
        }
        updateRows()
        reloadCatalog()
    }

    override dynamic func reloadDynamicType() {
        updateRows(changedIDs: Set(formDataSource.snapshot().itemIdentifiers))
    }

    private func isInstalled(_ product: ToolchainCatalogProduct) -> Bool {
        installedToolchains.contains { record in
            !record.predatesCurrentRetarget
                && ToolchainDetailController.product(of: record) == product.productID
                && (product.supportsSwift != true || record.components.contains { $0.kind == .swift && $0.selfCheckPassed == true })
        }
    }

    @objc private dynamic func reloadCatalog() {
        loader?.cancel()
        formDataSource.beginLoad()
        loader = Task { [weak self] in
            do {
                let catalog = try await ApelinService.app.toolchainCatalog()
                guard !Task.isCancelled, let self else { return }
                refreshControl?.endRefreshing()
                products = catalog.products
                if let data = try? JSONEncoder().encode(products) {
                    UserDefaults.standard.set(data, forKey: Self.savedKey)
                }
                tableView.backgroundView = products.isEmpty ? EmptyStateView(
                    symbolName: "tray", title: String(localized: "No Toolchains Yet"),
                    text: String(localized: "Apple’s catalog lists no Command Line Tools. Check your internet connection, then pull down to try again."),
                ) : nil
                updateRows()
            } catch {
                guard !Task.isCancelled, let self else { return }
                refreshControl?.endRefreshing()
                guard products.isEmpty else { return }
                showErrorEmptyState(ToolchainController.unavailableText(error))
                updateRows()
            }
        }
    }

    @objc private dynamic func updateRows(changedIDs: Set<String> = []) {
        let footer = String(localized: """
        Downloaded from Apple. No Apple ID needed.

        Includes C, C++ and Objective-C. “—” in the Swift column means Swift is unavailable.

        SDK shows the highest supported version. A compatible iOS SDK downloads automatically.
        """)
        let rows = products.map { product in
            let installed = isInstalled(product)
            return FormRow.custom(
                product.productID, reuseID: ColumnTableCell.reuseIdentifier,
                tag: "\(product.productID)\u{1f}\(installed)\u{1f}\(product.version)\u{1f}\(product.size)\u{1f}\(product.unsupportedReason ?? "")",
                selectable: true,
                onSelect: {
                    [weak self] in if !installed {
                        self?.confirmSetup(product)
                    }
                },
            ) { [weak self] cell in self?.configureCell(cell, product: product, installed: installed) }
        }
        apply(products.isEmpty ? [] : [FormSection("catalog", footer: footer, rows: rows)], changedIDs: changedIDs)
    }

    private func configureCell(_ cell: UITableViewCell, product: ToolchainCatalogProduct, installed: Bool) {
        guard let cell = cell as? ColumnTableCell else { return }
        let supported = product.unsupportedReason == nil
        let name = product.version == "unknown" ? String(localized: "Unknown Version") : String(localized: "Command Line Tools \(product.version)")
        let shortName = product.version == "unknown" ? String(localized: "Unknown Version") : product.version
        let swiftName = product.swiftRequirements.map { String(localized: "Swift \($0.version)") } ?? String(localized: "Swift")
        var attributes: [NSAttributedString.Key: Any] = [.foregroundColor: supported ? UIColor.label : UIColor.tertiaryLabel]
        if !supported {
            attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        let spoken = [name, product.supportsSwift == true ? swiftName : nil, installed ? String(localized: "Installed") : nil, supported ? nil : String(localized: "Not Supported")].compactMap(\.self)
        cell.configure(
            name: NSAttributedString(string: shortName, attributes: attributes),
            accessibilityName: spoken.joined(separator: ", "),
            values: [
                product.supportsSwift == true ? product.swiftRequirements?.version ?? "—" : "—",
                product.newestSDK.map { $0.contains(".") ? $0 : $0 + ".x" } ?? "—",
                Self.compactSize(product.size),
            ],
            columns: columns, metrics: metrics,
            symbol: installed ? UIImage(systemName: "checkmark") : nil, symbolTint: installed ? .secondaryLabel : .tintColor,
        )
        cell.accessibilityTraits = .button
    }

    override func tableView(_ tableView: UITableView, viewForHeaderInSection _: Int) -> UIView? {
        guard !metrics.isStacked, let header = tableView.dequeueReusableHeaderFooterView(withIdentifier: ColumnTableHeaderView.reuseIdentifier) as? ColumnTableHeaderView else { return nil }
        header.configure(columns: columns, metrics: metrics, nameTitle: String(localized: "Version"))
        return header
    }

    override func tableView(_: UITableView, heightForHeaderInSection _: Int) -> CGFloat {
        metrics.isStacked ? .leastNormalMagnitude : ceil(metrics.titleFont.lineHeight) + 24
    }

    @objc private dynamic static func compactSize(_ bytes: Int64) -> String {
        for (divisor, suffix) in [(Int64(1_000_000_000), "G"), (1_000_000, "M"), (1000, "K")] where bytes >= divisor {
            return (Double(bytes) / Double(divisor)).formatted(.number.precision(.fractionLength(0 ... 1))) + suffix
        }
        return bytes.formatted() + "B"
    }

    static func details(of product: ToolchainCatalogProduct) -> String {
        let lines = [
            product.supportsSwift == true ? String(localized: "Swift is included on this device.") : String(localized: "Swift is not included on this device."),
            (product.clangModuleCPUFeatures ?? ["FEAT_SHA3"]).allSatisfy(HostCPU.has) ? nil : String(localized: "Clang modules are unavailable with this release on this device."),
        ]
        return lines.compactMap(\.self).joined(separator: "\n")
    }

    private func confirmSetup(_ product: ToolchainCatalogProduct) {
        if let reason = product.unsupportedReason {
            presentNotice(title: "Not Supported", message: reason); return
        }
        let size = ByteCountFormatter.string(fromByteCount: product.size, countStyle: .file)
        presentConfirmation(
            title: "Install Command Line Tools \(product.version)?",
            message: String.LocalizationValue("\(Self.details(of: product))\n\nDownload: \(size)\nA compatible iOS SDK is downloaded automatically when needed."),
            confirmTitle: "Install",
        ) { [weak self] in
            self?.runExclusive(errorTitle: "Unable to Start Setup") { [weak self] in
                let handle = try await ApelinService.app.toolchainSetup(ToolchainSetupRequest(
                    source: .appleCatalog(productID: product.productID),
                    components: product.supportsSwift == true ? [.c, .swift] : [.c],
                ))
                ToolchainController.remember(version: product.version, for: handle)
                self?.onStart?(handle)
            }
        }
    }
}
