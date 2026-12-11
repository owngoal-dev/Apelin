import ApelinCore
import ApelinProtocol
import Foundation

struct EnvironmentTaskProgress {
    enum Work: Equatable {
        case toolchainSetup, toolchainRemoval, toolchainSelfTest, sdkImport
        case transferExport, transferImport(TransferKind)
        case distributionCreate, distributionLink, distributionPublish, distributionRelease
        case repositoryImport

        var includesDownload: Bool {
            switch self {
            case .toolchainSetup, .sdkImport, .transferImport(.toolchain), .distributionLink, .distributionPublish, .distributionRelease, .repositoryImport: true
            default: false
            }
        }

        var stages: [String] {
            switch self {
            case .toolchainSetup: ["sdk", "downloading", "extracting", "adapting", "packaging", "installing", "validating"]
            case .toolchainRemoval: ["removing"]
            case .toolchainSelfTest: ["validating"]
            case .sdkImport: ["fetching", "extracting", "inspecting", "registering"]
            case .transferExport: ["collecting", "hashing", "packing", "verifying"]
            case .transferImport(.toolchain): ["reading", "sdk", "packaging", "installing", "validating"]
            case .transferImport(.sdk): ["reading", "inspecting", "registering"]
            case .transferImport(.project): ["reading", "placing"]
            case .distributionCreate: ["creating", "preparing", "pushing", "publishing"]
            case .distributionLink: ["fetching", "preparing", "pushing", "publishing"]
            case .distributionPublish: ["fetching", "preparing", "pushing"]
            case .distributionRelease: ["fetching", "checking", "uploading", "releasing"]
            case .repositoryImport: ["fetching"]
            }
        }
    }

    enum StageState: Equatable { case pending, running(Double?), done, skipped, failed }

    private(set) var work: Work
    private(set) var stage, phase, detail, message: String?
    private(set) var completed: Int64 = 0
    private(set) var total, downloadedBytes, downloadTotalBytes: Int64?
    private(set) var bytesPerSecond: Double?
    private(set) var state: TaskState = .running
    private(set) var warnings: [String] = []
    private var reached: Set<String> = []
    private var samples: [(time: Date, bytes: Int64)] = []

    init(work: Work) {
        self.work = work
    }

    var fraction: Double? {
        total.flatMap { $0 > 0 ? Double(completed) / Double($0) : nil }
    }

    var isFinished: Bool {
        state.isTerminal
    }

    var stages: [String] {
        work.stages
    }

    var isDownloading: Bool {
        stage == "downloading" || stage == "fetching" || (stage == "sdk" && phase == "fetching")
    }

    var countsBytes: Bool {
        guard let stage else { return false }
        return ["downloading", "fetching", "extracting", "reading", "hashing", "packing", "verifying"].contains(stage == "sdk" ? phase ?? "" : stage)
    }

    func state(of stage: String) -> StageState {
        if stage == self.stage {
            return state == .succeeded ? .done : (state.isTerminal ? .failed : .running(fraction))
        }
        guard let index = stages.firstIndex(of: stage) else { return .pending }
        let current = self.stage.flatMap(stages.firstIndex(of:)) ?? -1
        return (index < current || state == .succeeded) ? (reached.contains(stage) ? .done : .skipped) : .pending
    }

    mutating func apply(_ event: TaskEvent) {
        let payload = event.payload
        switch event.kind {
        case "stage":
            if let name = payload?["stage"]?.stringValue {
                enter(name)
            }
        case "progress":
            if let name = payload?["stage"]?.stringValue, name != stage {
                enter(name)
            }
            let phase = payload?["phase"]?.stringValue
            if phase != self.phase {
                self.phase = phase
                samples.removeAll()
                bytesPerSecond = nil
            }
            completed = Int64(payload?["completed"]?.doubleValue ?? 0)
            total = payload?["total"]?.doubleValue.map(Int64.init)
            detail = payload?["detail"]?.stringValue
            sample(at: event.time)
            if isDownloading {
                downloadedBytes = completed
                downloadTotalBytes = total
            }
        case "warning":
            if let message = payload?["message"]?.stringValue {
                warnings.append(message)
            }
        case TaskEvent.stateKind:
            if let name = payload?["state"]?.stringValue, let value = TaskState(rawValue: name) {
                state = value
            }
            message = payload?["message"]?.stringValue
            if state.isTerminal {
                bytesPerSecond = nil
            }
        default: break
        }
    }

    mutating func lost(_ reason: String) {
        state = .failed
        message = reason
        bytesPerSecond = nil
    }

    private mutating func enter(_ name: String) {
        guard name != "ready" else { return }
        if work == .toolchainSetup, name == "removing" {
            work = .toolchainRemoval
        }
        stage = name
        phase = nil
        reached.insert(name)
        completed = 0
        total = nil
        detail = nil
        bytesPerSecond = nil
        samples.removeAll()
    }

    private mutating func sample(at time: Date) {
        guard isDownloading else { return }
        if let last = samples.last, completed < last.bytes {
            samples.removeAll()
        }
        samples.append((time, completed))
        samples.removeAll { time.timeIntervalSince($0.time) > 3 }
        guard let first = samples.first else { return }
        let elapsed = time.timeIntervalSince(first.time)
        if elapsed >= 0.5 {
            bytesPerSecond = Double(completed - first.bytes) / elapsed
        }
    }

    static func title(of stage: String) -> String {
        switch stage {
        case "sdk": String(localized: "Getting SDK")
        case "downloading", "fetching": String(localized: "Downloading")
        case "extracting": String(localized: "Extracting")
        case "adapting": String(localized: "Adapting for iOS")
        case "packaging": String(localized: "Building Package")
        case "installing": String(localized: "Installing")
        case "validating": String(localized: "Running Self-Tests")
        case "removing": String(localized: "Removing")
        case "inspecting": String(localized: "Checking SDK")
        case "registering": String(localized: "Registering")
        case "collecting": String(localized: "Collecting Files")
        case "hashing": String(localized: "Checking Files")
        case "packing": String(localized: "Writing File")
        case "verifying": String(localized: "Checking File")
        case "reading": String(localized: "Reading File")
        case "placing": String(localized: "Adding Project")
        case "creating": String(localized: "Creating Repository")
        case "preparing": String(localized: "Adding Files")
        case "pushing": String(localized: "Pushing")
        case "publishing": String(localized: "Turning On GitHub Pages")
        case "checking": String(localized: "Checking Packages")
        case "uploading": String(localized: "Uploading Packages")
        case "releasing": String(localized: "Publishing Release")
        default: stage.capitalized
        }
    }

    static func activeTitle(of stage: String) -> String {
        String(localized: "\(title(of: stage))…")
    }

    static func readableDetail(_ message: String) -> String {
        var text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        while !text.isEmpty {
            if let colon = text.firstIndex(of: ":"), ApelinError.Code(rawValue: String(text[..<colon])) != nil {
                text = String(text[text.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if let prefix = ["install bridge:", "[!!]"].first(where: { text.hasPrefix($0) }) {
                text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                break
            }
        }
        if text.contains("Unknown statoverride account") {
            return String(localized: "Installation stopped because a package permission record refers to an unknown user or group.")
        }
        guard let first = text.first else { return String(localized: "Something went wrong. Try again.") }
        let products = ["iOS", "iPadOS", "macOS", "tvOS", "watchOS", "visionOS", "iPhone", "iPad"]
        if products.contains(where: { text == $0 || text.hasPrefix($0 + " ") }) {
            return text
        }
        return first.isLowercase ? first.uppercased() + text.dropFirst() : text
    }

    var outcomeMessage: String {
        if let message, !message.isEmpty {
            return message
        }
        return switch state {
        case .cancelled: String(localized: "The task was cancelled.")
        case .interrupted: String(localized: "The task was interrupted. Try again.")
        default: String(localized: "Something went wrong. Try again.")
        }
    }
}
