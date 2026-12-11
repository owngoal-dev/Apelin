// Copyright (c) 2026 OwnGoal Studio. MIT; see LICENSE beside this file.
// Copied from Irisin WelcomeCautionController; title, body and completion adapted.
import SnapKit
import Then
import UIKit

class WelcomeCautionController: UIViewController {
    private static let disclaimer = """
    THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR \
    IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, \
    FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE \
    AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER \
    LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, \
    OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE \
    SOFTWARE.
    """

    private let flow: WelcomeFlow

    init(flow: WelcomeFlow) {
        self.flow = flow
        super.init(nibName: nil, bundle: nil)
        navigationItem.largeTitleDisplayMode = .always
    }

    @available(*, unavailable) required init?(coder _: NSCoder) {
        nil
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        title = String(localized: "Disclaimer")
        view.backgroundColor = WelcomeFlow.groupedBackground

        let symbol = UIImageView(image: UIImage(systemName: "exclamationmark.triangle.fill")).then {
            $0.tintColor = .systemOrange
            $0.preferredSymbolConfiguration = .init(pointSize: 44)
        }
        let body = UILabel.styled(String(localized: "Agents can make mistakes. Review generated code and important changes before you run or install them."))
        let disclaimer = UILabel.styled(Self.disclaimer, style: .footnote, color: .secondaryLabel)
        let stack = UIStackView.make([symbol, body, disclaimer], spacing: 16, alignment: .leading).then { $0.setCustomSpacing(24, after: body) }
        let actionBar = WelcomeActionBar(title: String(localized: "Get Started")) { [weak self] in self?.flow.finish() }
        WelcomeFlow.installScrollPage(in: view, stack: stack, actionBar: actionBar, insets: UIEdgeInsets(top: 8, left: 0, bottom: 24, right: 0), adjustsContentInset: true, useLayoutMargins: true)
    }
}
