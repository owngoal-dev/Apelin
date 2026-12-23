import ApelinProtocol
import Foundation

/// Caches non-secret model provider/account summaries in memory and UserDefaults so model pickers appear immediately.
@MainActor
final class AccountCatalogCache {
    static let shared = AccountCatalogCache()

    private static let storageKey = "agent.cachedAccountList"
    private static let staleInterval: TimeInterval = 30

    private var memoryAccounts: [AgentAccount]?
    private var refreshedAt: Date?
    private var inFlight: Task<[AgentAccount], Error>?
    private var generation: UInt64 = 0
    private var levelsAsked: Set<AgentProvider> = []

    private init() {
        if let raw = UserDefaults.standard.data(forKey: Self.storageKey) {
            do {
                memoryAccounts = try JSONDecoder().decode([AgentAccount].self, from: raw)
            } catch {
                UserDefaults.standard.removeObject(forKey: Self.storageKey)
            }
        }
    }

    var cachedAccounts: [AgentAccount]? {
        memoryAccounts
    }

    var isFresh: Bool {
        guard let refreshedAt, memoryAccounts != nil else { return false }
        return Date().timeIntervalSince(refreshedAt) < Self.staleInterval
    }

    func warmUp() {
        guard !isFresh else { return }
        Task { [weak self] in
            _ = try? await self?.accounts(forceRefresh: false)
        }
    }

    func invalidate() {
        generation &+= 1
        refreshedAt = nil
        inFlight = nil
    }

    func update(_ accounts: [AgentAccount]) {
        memoryAccounts = accounts
        refreshedAt = Date()
        if let data = try? JSONEncoder().encode(accounts) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        }
    }

    /// Reads the levels of sign-ins whose bundled list lacks them, at most once per launch, so accounts signed in
    /// before the levels were kept get their picker without a visit to Model Providers.
    private func readLiveLevels(of accounts: [AgentAccount]) {
        for provider in accounts.filter(\.signedIn).map(\.provider) where LiveModelLevels.needsReading(for: provider) {
            guard levelsAsked.insert(provider).inserted else { continue }
            Task {
                guard let efforts = try? await ApelinService.app.agentModelList(provider: provider).reasoningEfforts else { return }
                LiveModelLevels.save(efforts, for: provider)
            }
        }
    }

    func accounts(forceRefresh: Bool = false) async throws -> [AgentAccount] {
        if !forceRefresh, isFresh, let memoryAccounts {
            return memoryAccounts
        }
        if !forceRefresh, let inFlight {
            return try await inFlight.value
        }
        if forceRefresh {
            generation &+= 1
            inFlight = nil
        }
        let startGeneration = generation
        let task = Task<[AgentAccount], Error> {
            try await ApelinService.app.agentAccountList().accounts
        }
        inFlight = task
        do {
            let listed = try await task.value
            if inFlight == task {
                inFlight = nil
            }
            if generation == startGeneration {
                update(listed)
                readLiveLevels(of: listed)
            }
            return listed
        } catch {
            if inFlight == task {
                inFlight = nil
            }
            throw error
        }
    }
}
