import ApelinCore
import ApelinProtocol
import Darwin
import Foundation
import KWWKAI

/// Imports dropped credential files (`<store-id>.json` or `auth.json`) into the keychain and always unlinks them.
struct CredentialInbox: Sendable {
    static let maximumFileBytes = 64 * 1024
    static let knownProviders = Set(AgentProvider.allCases.map(\.storeID))

    static func isKnown(_ storeID: String) -> Bool {
        knownProviders.contains(storeID) || CredentialProviderID.endpointNumber(storeID) != nil
    }

    let directory: URL

    init(directory: URL) {
        self.directory = directory
    }

    init(home: String) {
        self.init(directory: ApelinCore.DataFolder(home: home).consoleInbox.appendingPathComponent("credentials", isDirectory: true))
    }

    func importAll(into store: any CredentialSource) async -> AgentCredentialImportResponse {
        var stored: [String] = [], rejected: [String] = []
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        for name in names {
            let contents: Data
            do { contents = try Self.readOnce(directory.appendingPathComponent(name).path) }
            catch { rejected.append("\(name): \(error)"); continue }
            do {
                for (providerID, credentials) in try Self.parse(contents, fileName: name) {
                    try await store.store(credentials, for: providerID)
                    stored.append(providerID)
                }
            } catch let error as InboxError {
                rejected.append("\(name): \(error)")
            } catch {
                // Store errors report only a status, never the secret.
                rejected.append("\(name): the keychain refused it (\(error.localizedDescription))")
            }
        }
        return await AgentCredentialImportResponse(stored: stored, rejected: rejected, available: store.providerIds())
    }

    enum InboxError: Error, CustomStringConvertible, Equatable {
        case notARegularFile, tooLarge, unreadable(Int32), notCredentials, unknownProvider(String)

        var description: String {
            switch self {
            case .notARegularFile: "not a regular file (links are not followed); removed"
            case .tooLarge: "larger than 64 KiB; removed"
            case let .unreadable(code): "could not be read (\(String(cString: strerror(code))))"
            case .notCredentials: "not a kwwk credential or auth.json map; removed"
            case let .unknownProvider(id): "\(id) is not a provider Apelin offers; removed"
            }
        }
    }

    /// Opens without following links, reads a bounded regular file, and always unlinks it.
    static func readOnce(_ path: String) throws -> Data {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else {
            let code = errno
            if code == ELOOP {
                unlink(path); throw InboxError.notARegularFile
            }
            throw InboxError.unreadable(code)
        }
        defer { unlink(path); close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw InboxError.notARegularFile }
        guard info.st_size <= maximumFileBytes else { throw InboxError.tooLarge }
        let data = try HostClient.read(fd, upTo: maximumFileBytes + 1)
        guard data.count <= maximumFileBytes else { throw InboxError.tooLarge }
        return data
    }

    static func parse(_ data: Data, fileName: String) throws -> [(String, OAuthCredentials)] {
        let decoder = JSONDecoder()
        let stem = (fileName as NSString).deletingPathExtension
        if isKnown(stem), let single = try? decoder.decode(OAuthCredentials.self, from: data) {
            return [(stem, single)]
        }
        guard let map = try? decoder.decode([String: OAuthCredentials].self, from: data), !map.isEmpty else { throw InboxError.notCredentials }
        for id in map.keys where !isKnown(id) {
            throw InboxError.unknownProvider(id)
        }
        return map.keys.sorted().map { ($0, map[$0]!) }
    }
}
