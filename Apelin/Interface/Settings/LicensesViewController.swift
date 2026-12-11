import UIKit

private struct LicenseEntry: Decodable, Equatable {
    let name, license, url, text: String

    var summary: String {
        switch license {
        case "MIT": String(localized: "MIT License")
        case "Apache-2.0": String(localized: "Apache 2.0")
        default: license
        }
    }

    var attributedText: NSAttributedString {
        let footnote = UIFont.preferredFont(forTextStyle: .footnote)
        let body = NSMutableAttributedString(string: name + "\n", attributes: [.font: UIFont.preferredFont(forTextStyle: .title2), .foregroundColor: UIColor.label])
        body.append(NSAttributedString(string: summary + "\n\n", attributes: [.font: footnote, .foregroundColor: UIColor.secondaryLabel]))
        if let link = URL(string: url), ["https", "http"].contains(link.scheme) {
            body.append(NSAttributedString(string: url + "\n\n", attributes: [.font: footnote, .link: link]))
        }
        let mono = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: footnote.pointSize, weight: .regular))
        body.append(NSAttributedString(string: text, attributes: [.font: mono, .foregroundColor: UIColor.label]))
        return body
    }
}

final class LicensesViewController: FormTableController {
    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Open Source Licenses")
        navigationItem.backButtonDisplayMode = .minimal
        var entries: [LicenseEntry] = []
        if let url = Bundle.main.url(forResource: "Licenses", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([LicenseEntry].self, from: data)
        {
            entries = decoded
        }
        apply([FormSection("licenses", rows: entries.map { entry in
            .value(entry.name + "\u{1f}" + entry.url + "\u{1f}" + entry.license, title: entry.name, detail: entry.summary, style: .stacked, accessory: .disclosureIndicator, onSelect: { [weak self] in
                self?.navigationController?.pushViewController(MonospacedTextViewController(title: entry.name, attributedText: entry.attributedText), animated: true)
            })
        })])
        if entries.isEmpty {
            tableView.backgroundView = UILabel.styled(
                String(localized: "No license information is available. Reinstall Apelin to restore it."),
                color: .secondaryLabel, alignment: .center,
            )
        }
    }
}
