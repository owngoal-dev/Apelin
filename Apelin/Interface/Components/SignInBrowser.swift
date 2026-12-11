import AuthenticationServices
import UIKit

final class SignInBrowser: NSObject {
    @objc dynamic var onClosedByUser: (() -> Void)?
    @objc private dynamic weak var anchor: UIView?
    @objc private dynamic var session: ASWebAuthenticationSession?

    init(anchor: UIView) {
        self.anchor = anchor
    }

    @objc dynamic func open(_ page: URL) {
        close()
        var session: ASWebAuthenticationSession?
        session = ASWebAuthenticationSession(url: page, callbackURLScheme: "apelin-sign-in") { [weak self] _, _ in
            guard let self, let current = session, self.session === current else { return }
            self.session = nil
            onClosedByUser?()
        }
        guard let session else { return }
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = false
        self.session = session
        if !session.start() {
            self.session = nil
            UIApplication.shared.open(page)
        }
    }

    @objc dynamic func close() {
        let session = session
        self.session = nil
        session?.cancel()
    }
}

extension SignInBrowser: ASWebAuthenticationPresentationContextProviding {
    @objc dynamic func presentationAnchor(for _: ASWebAuthenticationSession) -> ASPresentationAnchor {
        anchor?.window ?? ASPresentationAnchor()
    }
}
