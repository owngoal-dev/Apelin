import ApelinCore
import ApelinProtocol
import Foundation

extension ToolchainService {
    /// Reuses a compatible registered SDK or fetches the newest compatible offer from enabled sources.
    func resolveSDK(
        for product: ToolchainProduct, swift: Bool, staging: URL,
        journal: JobJournal, reporter: TaskReporter, resumeStage: String = "downloading",
    ) async throws -> SDKRecord {
        do {
            return try Self.selfTestSDK(for: product, among: sdks.list(), swift: swift)
        } catch let refusal as ApelinError {
            guard supplier.hasEnabledSource else { throw refusal }
            _ = journal.enter("sdk")
            reporter.stage("sdk")
            try reporter.checkCancelled()
            let offers = supplier.offers()
            try reporter.checkCancelled()
            guard let offer = Self.preferredSDK(offers.offers, version: \.version, for: product, swift: swift) else {
                throw Self.noSourceOffers(refusal, offers: offers)
            }
            let record = try await fetchSDK(offer, for: product, swift: swift, staging: staging, reporter: reporter)
            if journal.enter(resumeStage) {
                reporter.stage(resumeStage)
            }
            return record
        }
    }

    private func fetchSDK(_ offer: SDKOffer, for product: ToolchainProduct, swift: Bool, staging: URL, reporter: TaskReporter) async throws -> SDKRecord {
        reporter.emit("sdkSource", .object(["source": .string(offer.source), "url": .string(offer.url), "branch": .string(offer.branch), "version": .string(offer.version)]))
        try? FileManager.default.removeItem(at: staging)
        try layout.make(staging)
        defer { try? FileManager.default.removeItem(at: staging) }
        try reporter.checkCancelled()
        let record = try await supplier.fetch(offer, staging: staging, hasSwiftToolchain: hasSwift, reporter: Self.sdkStageReporter(reporter))
        try reporter.checkCancelled()
        try reporter.emit("sdkImported", .object(["sdk": JSONValue(encoding: record)]))
        do { return try Self.selfTestSDK(for: product, among: sdks.list(), swift: swift) }
        catch {
            throw ApelinError(
                .badRequest,
                "\(offer.source) \(offer.branch) holds iPhoneOS \(record.version), which Command Line Tools \(product.version) cannot self-test against (it reads up to \(product.newestSDK ?? "any version")); the SDK stays registered as \(record.id)",
            )
        }
    }

    /// Relays SDK import events under the setup's `sdk` stage with their original stage as `phase`.
    static func sdkStageReporter(_ reporter: TaskReporter) -> TaskReporter {
        TaskReporter(cancellation: reporter.cancellation) { kind, payload in
            switch kind {
            case "stage":
                guard let phase = payload?["stage"]?.stringValue else { return }
                reporter.emit("progress", .object(["stage": .string("sdk"), "phase": .string(phase), "completed": .number(0)]))
            case "progress":
                guard case var .object(fields)? = payload else { return }
                fields["phase"] = fields["stage"]; fields["stage"] = .string("sdk")
                reporter.emit("progress", .object(fields))
            case "warning": reporter.emit(kind, payload)
            default: break
            }
        }
    }

    static func noSourceOffers(_ refusal: ApelinError, offers: SDKOffers) -> ApelinError {
        if offers.offers.isEmpty, !offers.problems.isEmpty {
            return ApelinError(.unavailable, refusal.message + " The SDK sources could not be read to fetch one: " + offers.problems.joined(separator: "; "))
        }
        let versions = Array(Set(offers.offers.map(\.version))).sorted(by: versionOrder)
        var message = refusal.message + " No enabled SDK source offers one either" + (versions.isEmpty ? "." : " (they offer \(versions.joined(separator: ", "))).")
        if !offers.problems.isEmpty {
            message += " Not read: " + offers.problems.joined(separator: "; ")
        }
        return ApelinError(.badRequest, message)
    }

    static func newestReadable<Item>(_ items: [Item], version: (Item) -> String, for product: ToolchainProduct, swift: Bool) -> Item? {
        var readable = items.filter { product.reads(sdkVersion: version($0)) }
        if swift, let newest = product.newestSDK {
            readable = readable.filter { major(version($0)) == major(newest) }
        }
        return readable.reduce(nil) { best, item in best.map { versionOrder(version($0), version(item)) ? item : $0 } ?? item }
    }

    static func major(_ version: String) -> String {
        version.split(separator: ".").first.map(String.init) ?? version
    }

    /// Prefers the release's reviewed SDK pairing, falling back to the newest compatible SDK.
    static func preferredSDK<Item>(_ items: [Item], version: (Item) -> String, for product: ToolchainProduct, swift: Bool) -> Item? {
        let recommendation = swift ? product.compatibility?.recommendedSwiftSDK : product.compatibility?.recommendedSDK
        if let recommendation, let match = items.first(where: { version($0) == recommendation }),
           newestReadable([match], version: version, for: product, swift: swift) != nil
        {
            return match
        }
        return newestReadable(items, version: version, for: product, swift: swift)
    }

    /// Picks the self-test SDK; with Swift, requires matching iOS major so compiler macro plugins match SDK declarations.
    static func selfTestSDK(for product: ToolchainProduct, among sdks: [SDKRecord], swift: Bool = false) throws -> SDKRecord {
        if let sdk = preferredSDK(sdks, version: \.version, for: product, swift: swift) {
            return sdk
        }
        let registered = sdks.map(\.version).sorted(by: versionOrder).joined(separator: ", ")
        if swift, let newest = product.newestSDK {
            throw ApelinError(
                .badRequest,
                "Swift with Command Line Tools \(product.version) needs an iPhoneOS \(major(newest)) SDK its tools read (up to \(newest)), whose macros match its compiler; the registered SDKs are \(sdks.isEmpty ? "none" : registered). Import one first, or set the toolchain up without Swift.",
            )
        }
        let newest = product.newestSDK ?? "?"
        throw ApelinError(
            .badRequest,
            "Command Line Tools \(product.version) reads iPhoneOS SDKs up to \(newest), and the registered \(sdks.isEmpty ? "list is empty" : "ones are \(registered)"). Import an iPhoneOS \(newest) SDK or an older one first: its self-test compiles against it.",
        )
    }
}
