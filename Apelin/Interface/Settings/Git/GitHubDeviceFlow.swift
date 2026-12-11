import Foundation

/// GitHub OAuth device flow using GitHub CLI's public OAuth app (cli/cli `internal/authflow/flow.go`).
struct GitHubDeviceFlow: Sendable {
    static let clientID = "178c6fc778ccc68e1d6a"
    // `workflow` allows pushing under `.github/workflows`, which `repo` alone refuses.
    static let scopes = ["repo", "workflow"]
    static let host = "github.com"
    static let codeURL = URL(string: "https://github.com/login/device/code")!
    static let tokenURL = URL(string: "https://github.com/login/oauth/access_token")!
    static let userURL = URL(string: "https://api.github.com/user")!
    static let grantType = "urn:ietf:params:oauth:grant-type:device_code"

    struct Code: Equatable, Sendable {
        let userCode: String
        let verificationURL: URL
        let deviceCode: String
        let expiresIn, interval: TimeInterval
    }

    enum Failure: Error, Equatable { case denied, expired, refused(String), unreadable }

    let exchange: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    let wait: @Sendable (TimeInterval) async throws -> Void

    static let live = GitHubDeviceFlow(
        exchange: { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let response = response as? HTTPURLResponse else { throw Failure.unreadable }
            return (data, response)
        },
        wait: { try await Task.sleep(nanoseconds: UInt64($0 * 1_000_000_000)) },
    )

    func requestCode() async throws -> Code {
        let (status, object) = try await post(Self.codeURL, ["client_id": Self.clientID, "scope": Self.scopes.joined(separator: " ")])
        if let error = object["error"] as? String {
            throw Failure.refused(object["error_description"] as? String ?? error)
        }
        guard status == 200, let userCode = object["user_code"] as? String, !userCode.isEmpty,
              let deviceCode = object["device_code"] as? String, !deviceCode.isEmpty,
              let page = (object["verification_uri"] as? String).flatMap(URL.init(string:)), page.scheme == "https",
              let expiresIn = object["expires_in"] as? Double, let interval = object["interval"] as? Double
        else { throw Failure.unreadable }
        return Code(userCode: userCode, verificationURL: page, deviceCode: deviceCode, expiresIn: expiresIn, interval: max(interval, 1))
    }

    func token(for code: Code) async throws -> String {
        var (interval, margin, waited) = (code.interval, 1.2, 0.0)
        while true {
            let pause = interval * margin
            guard waited + pause < code.expiresIn else { throw Failure.expired }
            try await wait(pause)
            waited += pause
            let (_, object) = try await post(Self.tokenURL, ["client_id": Self.clientID, "device_code": code.deviceCode, "grant_type": Self.grantType])
            if let token = object["access_token"] as? String, !token.isEmpty {
                return token
            }
            switch object["error"] as? String {
            case "authorization_pending": continue
            case "slow_down":
                // RFC 8628 § 3.5: +5s unless GitHub supplies a new interval.
                interval = (object["interval"] as? Double).map { max($0, 1) } ?? interval + 5
                margin = 1.4
            case "expired_token": throw Failure.expired
            case "access_denied": throw Failure.denied
            case let error?: throw Failure.refused(object["error_description"] as? String ?? error)
            case nil: throw Failure.unreadable
            }
        }
    }

    func login(token: String) async throws -> String {
        var request = URLRequest(url: Self.userURL)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        let (data, response) = try await exchange(request)
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard response.statusCode == 200 else { throw Failure.refused(object["message"] as? String ?? "HTTP \(response.statusCode)") }
        guard let login = object["login"] as? String, !login.isEmpty else { throw Failure.unreadable }
        return login
    }

    private func post(_ url: URL, _ form: [String: String]) async throws -> (Int, [String: Any]) {
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = Data(Self.formBody(form).utf8)
        let (data, response) = try await exchange(request)
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw response.statusCode == 200 ? Failure.unreadable : Failure.refused("HTTP \(response.statusCode)")
        }
        return (response.statusCode, object)
    }

    static func formBody(_ form: [String: String]) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let escape: (String) -> String = { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? "" }
        return form.sorted { $0.key < $1.key }.map { "\(escape($0.key))=\(escape($0.value))" }.joined(separator: "&")
    }
}
