public enum AgentToolName: String, Sendable, Hashable, Codable, CaseIterable {
    case fileWrite = "file_write", fileEdit = "file_edit", fileCreate = "file_create", fileRead = "file_read"
    case fileList = "file_list", fileGrep = "file_grep", fileFind = "file_find", fileShow = "file_show"
    case fileExtract = "file_extract"
    case shellRun = "shell_run"
    case sdkAnalyzeFramework = "apelin_sdk_analyze_framework", sdkReadHeader = "apelin_sdk_read_header"
    case projectBuild = "apelin_project_build", packageInstall = "apelin_package_install"
    case packageRemove = "apelin_package_remove", packageList = "apelin_package_list"
    case packagePublish = "apelin_package_publish", packageRelease = "apelin_package_release"
    case deviceRespring = "apelin_device_respring", packageConfirmLoaded = "apelin_package_confirm_loaded"
    case logRead = "apelin_log_read", crashList = "apelin_crash_list", crashRead = "apelin_crash_read"
    case crashSymbolicate = "apelin_crash_symbolicate", screenCapture = "apelin_screen_capture"
    case screenReadTree = "apelin_screen_read_tree", screenInteract = "apelin_screen_interact"
    case memoryList = "apelin_memory_list", memorySave = "apelin_memory_save", memoryDelete = "apelin_memory_delete"
    case skillList = "apelin_skill_list", skillRead = "apelin_skill_read", skillSave = "apelin_skill_save", skillRemove = "apelin_skill_remove"
    case notificationSend = "apelin_notification_send", webFetch = "apelin_web_fetch"
    case feedbackSend = "apelin_feedback_send", feedbackRead = "apelin_feedback_read", feedbackEdit = "apelin_feedback_edit"
    case projectCheckDistribution = "apelin_project_check_distribution", templateList = "apelin_template_list"
    case projectList = "apelin_project_list", projectCreate = "apelin_project_create"
    case projectRename = "apelin_project_rename", projectDelete = "apelin_project_delete"
    case gitStatus = "git_status", gitDiff = "git_diff", gitStage = "git_stage", gitUnstage = "git_unstage"
    case gitCommit = "git_commit", gitInit = "git_init", gitFetch = "git_fetch", gitPull = "git_pull"
    case gitPush = "git_push", gitClone = "git_clone", gitSquash = "git_squash"
    case gitRemoteList = "git_remote_list", gitRemoteSet = "git_remote_set", gitRemoteRemove = "git_remote_remove"
    case gitResetToRemote = "git_reset_to_remote", gitReadSettings = "apelin_git_read_settings"
    case gitSetAuthor = "apelin_git_set_author", gitSaveCredential = "apelin_git_save_credential"
    case gitRemoveCredential = "apelin_git_remove_credential", gitCreateRepository = "apelin_git_create_repository"
    case gitForkRepository = "apelin_git_fork_repository"
    case gitCreateIssue = "apelin_git_create_issue", gitCommentIssue = "apelin_git_comment_issue"
    case gitListWorkflows = "apelin_git_list_workflows", gitRunWorkflow = "apelin_git_run_workflow"
    case gitListWorkflowRuns = "apelin_git_list_workflow_runs"
    case conversationCreate = "apelin_conversation_create", conversationSend = "apelin_conversation_send"
    case conversationList = "apelin_conversation_list", conversationRead = "apelin_conversation_read"
    case conversationStop = "apelin_conversation_stop", conversationCompact = "apelin_conversation_compact"
    case modelList = "apelin_model_list"
    case toolchainList = "apelin_toolchain_list", sdkList = "apelin_sdk_list", toolchainSetup = "apelin_toolchain_setup"
    case sdkImport = "apelin_sdk_import", toolchainSelfTest = "apelin_toolchain_self_test"
    case projectSetEnvironment = "apelin_project_set_environment"
}

public extension AgentToolName {
    static let legacyNames: [String: AgentToolName] = [
        "write_file": .fileWrite, "patch_file": .fileEdit, "create_file": .fileCreate, "read_file": .fileRead,
        "list": .fileList, "grep": .fileGrep, "find": .fileFind, "run_code": .shellRun,
        "analyze_framework": .sdkAnalyzeFramework, "framework_header": .sdkReadHeader, "build": .projectBuild,
        "install": .packageInstall, "remove_package": .packageRemove, "respring": .deviceRespring,
        "confirm_loaded": .packageConfirmLoaded, "read_logs": .logRead, "list_crashes": .crashList,
        "read_crash": .crashRead, "symbolicate_crash": .crashSymbolicate, "capture_screen": .screenCapture,
        "read_ui_tree": .screenReadTree, "ui_action": .screenInteract, "memory_list": .memoryList,
        "memory_save": .memorySave, "memory_delete": .memoryDelete, "read_skill": .skillRead,
        "notify_user": .notificationSend, "check_distribution": .projectCheckDistribution,
        "project_template_list": .templateList, "project_create": .projectCreate, "git_settings": .gitReadSettings,
        "git_set_author": .gitSetAuthor, "git_save_credential": .gitSaveCredential,
        "git_remove_credential": .gitRemoveCredential, "conversation_create": .conversationCreate,
        "conversation_send": .conversationSend, "conversation_list": .conversationList,
        "conversation_read": .conversationRead, "conversation_stop": .conversationStop,
        "toolchain_list": .toolchainList, "sdk_list": .sdkList, "toolchain_setup": .toolchainSetup,
        "sdk_import": .sdkImport, "toolchain_self_test": .toolchainSelfTest,
        "project_environment_set": .projectSetEnvironment,
    ]

    static func canonical(_ name: String) -> AgentToolName? {
        AgentToolName(rawValue: name) ?? legacyNames[name]
    }
}
