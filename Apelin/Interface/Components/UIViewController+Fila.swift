import UIKit

extension UIViewController {
    func revealInFila(path: String) {
        var components = URLComponents()
        components.scheme = "fila"
        components.host = "reveal"
        components.queryItems = [URLQueryItem(name: "path", value: path)]
        guard let url = components.url else { return }
        UIApplication.shared.open(url) { [weak self] opened in
            guard !opened else { return }
            self?.presentConfirmation(
                title: "Install Fila",
                message: "Open files and folders with Fila. Install it from the OwnGoal Studio repository in Irisin.",
                confirmTitle: "Open Irisin",
            ) {
                guard let irisin = URL(string: "irisin://package/wiki.qaq.fila") else { return }
                UIApplication.shared.open(irisin)
            }
        }
    }
}
