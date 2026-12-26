import ApelinProtocol

enum Caller: Equatable, Sendable {
    case app
    case worker(WorkerRole, instance: String?)

    var isAgent: Bool {
        if case .worker(.agent, _) = self {
            true
        } else {
            false
        }
    }

    var isEnvironment: Bool {
        if case .worker(.environment, _) = self {
            true
        } else {
            false
        }
    }
}

/// Per-caller operation allowlists; per-request approval/scope rules are enforced downstream.
enum CallerPolicy {
    static let agentOperations: Set<AppOperation> = [
        .toolchainStatus, .toolchainCatalog, .toolchainSetup, .toolchainSelfTest,
        .sdkList, .sdkImport, .environmentAttach,
        .extensionList, .projectCreate, .projectCheck, .projectRename, .projectDelete,
        .buildStart, .buildAttach, .buildCancel,
        .installPackage, .removePackage, .installationList, .respring, .approvalDigestState,
        .fileRead, .archiveExtract,
        .logStream, .crashList, .crashOpen, .crashSymbolicate,
        .confirmLoaded, .confirmLoadedAttach, .confirmLoadedCancel, .captureScreen, .readUITree, .uiAction,
        .toolHostOpen, .toolHostClose, .toolHostCall,
        .gitStatus, .gitDiff, .gitStage, .gitUnstage, .gitCommit, .gitInit,
        .gitCloneInto, .gitFetch, .gitPull, .gitPush, .gitSquash,
        .gitRemoteList, .gitRemoteSet, .gitRemoteRemove, .gitResetPreview, .gitResetToRemote,
        .gitSettings, .gitAuthorSet, .gitCredentialSet, .gitCredentialRemove,
        .gitRepositoryCreate, .gitRepositoryFork, .gitIssueCreate, .gitIssueComment,
        .gitWorkflowList, .gitWorkflowRun, .gitWorkflowRunList,
        .feedbackSend, .feedbackRead, .feedbackEdit,
        .distributionPublish, .distributionRelease,
        .agentRunCode,
        .agentOpen, .agentPrompt, .agentList, .agentAttach, .agentAbort, .agentClose,
        .agentAccountList,
    ]

    static let diagnosticsOperations: Set<AppOperation> = [.crashOpen, .respring]
    static let environmentOperations: Set<AppOperation> = [.installPackage, .removePackage, .buildAttach]

    static func allows(_ caller: Caller, _ operation: AppOperation) -> Bool {
        switch caller {
        case .app: true
        case .worker(.agent, _): agentOperations.contains(operation)
        case .worker(.diagnostics, _): diagnosticsOperations.contains(operation)
        case .worker(.environment, _): environmentOperations.contains(operation)
        case .worker: false
        }
    }
}
