import Darwin
import Foundation

// Entry point for SessionHost macOS-runnable tests (compiled with Apelind sources).

defer { try? FileManager.default.removeItem(at: scratch) }

try await taskRegistryAndResumeChecks()
try await callerPolicyAndFilesChecks()
try await agentConversationChecks()
await agentNoticeChecks()
await agentOpenAndHostRunChecks()
try await approvalLedgerAndRelayChecks()
try await agentActionRuleChecks()
await rootRunChecks()
await screenConsentChecks()
try managedPackagesAndDebChecks()
try await installBridgeAndConflictsChecks()
try await toolchainPruneChecks()
try await installServiceDiagnosisChecks()
try peerAuthenticatorChecks()

if let harness = ProcessInfo.processInfo.environment["APELIN_ENVIRONMENT_HARNESS"], !harness.isEmpty {
    try await toolchainEndToEnd(harness: harness)
} else {
    print("skip: toolchain setup end to end (APELIN_ENVIRONMENT_HARNESS is not set)")
}

try await terminalAndRunCodeChecks()

print("\(checks - failures)/\(checks) session host checks passed")
exit(failures == 0 ? 0 : 1)
