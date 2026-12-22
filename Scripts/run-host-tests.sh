#!/bin/bash
# Build and run the Mac host test suites against ApelinCore/ApelinProtocol.
# usage: run-host-tests.sh <executable-watch|app-harness|chat-transcript|session-host> [modules-dir] [env-harness]
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
suite="${1:-}"
modules="${2:-}"
harness="${3:-}"
work="$(mktemp -d /private/tmp/apelin-host-test.XXXXXX)"
trap 'rm -rf -- "${work:?}"' EXIT

if [[ "$suite" == executable-watch ]]; then
    xcrun --sdk macosx swiftc -swift-version 5 \
        "$root/Apelin/Application/ExecutableWatch.swift" "$root/Tests/ExecutableWatch/main.swift" \
        -o "$work/executable-watch"
    for mode in unchanged remove immediate-remove replace dpkg rollback; do
        cp -p "$work/executable-watch" "$work/$mode" && "$work/$mode" "$mode" \
            || { echo "error: ExecutableWatch failed in mode $mode" >&2; exit 1; }
    done
    echo "ok: ExecutableWatch"
    exit 0
fi

[[ -n "$modules" ]] || { echo "usage: $0 <app-harness|chat-transcript|session-host> <modules-dir> [env-harness]" >&2; exit 64; }
objects=()
for module in ApelinCore ApelinProtocol; do
    if [[ -f "$modules/$module.o" ]]; then
        objects+=("$modules/$module.o")
    else
        while IFS= read -r obj; do objects+=("$obj"); done < <(find "$modules/.." "$modules" -maxdepth 2 -path "*/$module.build/*.o" | sort -u)
    fi
done
[[ ${#objects[@]} -ge 2 ]] || { echo "error: no ApelinCore/ApelinProtocol objects near $modules" >&2; exit 1; }

extra_flags=()
rel_sources=()
test_dir=
case "$suite" in
app-harness)
    extra_flags=(-parse-as-library)
    test_dir="Tests/AppHarness"
    rel_sources=(
        Shared/RoothideRoot.swift
        Apelin/Application/DeviceOwnerCheck.swift
        Apelin/Interface/Chats/Messages/MessageImageLayout.swift
        Apelin/Interface/Chats/Messages/TokenClimb.swift
        Apelin/Interface/Chats/Composer/ComposerDropPolicy.swift
        Apelin/Interface/Chats/Composer/BranchMenuTree.swift
        Apelin/Interface/Chats/Composer/Sections/ComposerBarWidths.swift
        Apelin/Interface/Settings/Git/GitHubDeviceFlow.swift
        Apelin/Interface/Settings/Logs/JournalFiles.swift
        Apelin/Interface/Settings/Logs/JournalLines.swift
        Packages/ApelinAgent/Sources/ApelinAgent/Journal/DiagnosticJournal.swift
        Widgets/Shared/ApelinLink.swift
        Widgets/Shared/ChatWidgetSnapshot.swift
        Apelin/Interface/Projects/RepositoryImport/RepositoryImportPlan.swift
        Apelin/Interface/Onboarding/WelcomeEnvironmentRecommendation.swift
        Apelin/Interface/Projects/ProjectCreationDraft.swift
        Apelin/Interface/Projects/ProjectBuildMethod.swift
        Apelin/Interface/Settings/Skills/GitHub/GitHubSkillLink.swift
        Apelin/Interface/Settings/Skills/GitHub/GitHubSkillCandidate.swift
        Apelin/Interface/Settings/Skills/GitHub/GitHubSkillScanner.swift
    )
    ;;
chat-transcript)
    test_dir="Tests/ChatTranscript"
    rel_sources=(
        Apelin/Interface/Chats/ChatSummary.swift Apelin/Interface/Chats/ChatUnread.swift
        Apelin/Interface/Chats/Composer/ComposerDraft.swift Apelin/Interface/Chats/Composer/ComposerVideo.swift
        Apelin/Interface/Chats/Messages/ChatMessage.swift
        Apelin/Interface/Chats/Messages/ChatFailure.swift Apelin/Interface/Chats/Messages/ApprovalCardText.swift
        Apelin/Interface/Chats/Messages/ToolCallBanner.swift Apelin/Interface/Chats/Messages/ToolCallDetail.swift
        Apelin/Interface/Chats/Messages/TraceStep.swift Apelin/Interface/Chats/ChatTranscript.swift
        Apelin/Interface/Chats/ChatTranscriptCache.swift Apelin/Interface/Chats/ChatStore.swift
        Apelin/Interface/Chats/ChatAdoption.swift Apelin/Interface/Chats/DroppedMessages.swift
        Apelin/Interface/Chats/DeletedProjects.swift Apelin/Application/ContainerDataFolder.swift
        Apelin/Interface/Chats/ChatDeletion.swift Apelin/Interface/Chats/TurnFollowing.swift
        Apelin/Interface/Root/SidebarOrder.swift Apelin/Interface/Root/ProjectMenuOrder.swift
        Apelin/Interface/Root/ChatRowAction.swift Apelin/Interface/Feedback/CompletedBuilds.swift
        Apelin/Interface/Feedback/StarPromptState.swift Apelin/Interface/Settings/Accounts/SignInProgress.swift
        Apelin/Interface/Settings/Accounts/ModelLimitsStore.swift Apelin/Interface/Settings/Accounts/LiveModelLevels.swift
        Apelin/Interface/Settings/Accounts/EnabledModels.swift
        Apelin/Interface/Chats/Composer/ComposerModelSelection.swift Apelin/Interface/Chats/Composer/WebAddress.swift
        Apelin/Interface/Settings/LinkedPackage.swift
    )
    ;;
session-host)
    test_dir="Tests/SessionHost"
    rel_sources=(
        Shared/Protocol/AppProtocol.swift Shared/Protocol/AppXPC.swift
        Apelind/PeerAuthenticator.swift Apelind/System.swift Apelind/Spawn.swift
        Apelind/Session/CallerPolicy.swift Apelind/Session/TaskRegistry.swift Apelind/Session/TaskResume.swift
        Apelind/Session/Approval/ApprovalLedger.swift Apelind/Session/Install/ArtifactRegistry.swift
        Apelind/Session/Install/DebControlPeek.swift Apelind/Session/Install/InstallBridge.swift
        Apelind/Session/Install/InstallConflicts.swift Apelind/Session/Install/InstallService.swift
        Apelind/Session/Install/InstallServiceDiagnosis.swift Apelind/Session/Install/InstallationStore.swift
        Apelind/Session/Install/ManagedPackagePolicy.swift Apelind/Session/Install/ToolchainTreePruner.swift
        Apelind/Session/Files/FileScopes.swift Apelind/Session/Files/ProtectedEditor.swift
        Apelind/Session/Terminal/TerminalSession.swift Apelind/Session/Terminal/TerminalHost.swift
        Apelind/Session/ToolHost/AttachmentCopies.swift Apelind/Session/Agent/AgentProjects.swift
        Apelind/Session/Agent/AgentRunCode.swift Apelind/Session/Agent/AgentRunCodePresets.swift
        Apelind/Session/Agent/AgentApprovals.swift Apelind/Session/Agent/AgentConversationRules.swift
        Apelind/Session/Agent/AgentConversationList.swift Apelind/Session/Agent/AgentActionRules.swift
        Apelind/Session/Notice/AgentNotices.swift Apelind/Session/Patience.swift
    )
    ;;
*)
    echo "error: unknown host test suite '$suite'" >&2
    exit 64
    ;;
esac

sources=("${rel_sources[@]/#/$root/}" "$root/$test_dir"/*.swift)
xcrun --sdk macosx swiftc -swift-version 5 ${extra_flags[@]+"${extra_flags[@]}"} -target arm64-apple-macos13.0 \
    -I "$root/Shared/XPCShim" -I "$modules" "${objects[@]}" "${sources[@]}" -o "$work/$suite"

if [[ "$suite" == session-host ]]; then
    APELIN_REPOSITORY="$root" APELIN_ENVIRONMENT_HARNESS="$harness" "$work/$suite"
else
    "$work/$suite"
fi
