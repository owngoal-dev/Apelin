import ApelinCore
import ApelinProtocol

extension DiagnosticsService {
    func readUITree(_ tree: ApelinProtocol.ReadUITreeRequest) async throws -> ApelinProtocol.ReadUITreeResponse {
        let read = try await blocking {
            let front = try requireTarget(tree.targetID)
            return try mapped { try diagnostics.uiTree(UITreeRequest(), settled: front) }
        }
        return try ApelinProtocol.ReadUITreeResponse(tree: JSONValue(encoding: read))
    }

    func uiAction(_ action: ApelinProtocol.UIActionRequest) async throws -> ApelinProtocol.UIActionResponse {
        // Unlock acts device-wide and leaves Home Screen in front, never a refused app beneath Lock Screen.
        if case let .press(button) = action.action, button == DevicePasscode.unlockButton {
            guard action.targetID == nil else {
                throw ApelinError(.badRequest, "An unlock acts on the whole device and takes no target.")
            }
            let passcodes = try requireDeviceUnlock()
            let left = try await blocking { try mapped { try passcodes.unlockReporting() } }
            return ApelinProtocol.UIActionResponse(locked: left.state.locked, screenOff: left.state.screenOff, unlockedBy: left.path)
        }
        let mappedAction = try Self.action(action.action)
        let outcome = try await blocking {
            let front = try requireTarget(action.targetID, refusing: action.refusedBundleIDs ?? [])
            return try mapped { try diagnostics.perform(mappedAction, settled: front) }
        }
        return ApelinProtocol.UIActionResponse(
            locked: outcome?.lock?.locked,
            screenOff: outcome?.lock?.screenOff,
            typedTextMatches: outcome?.typed?.matches,
            fieldValues: outcome?.typed?.fieldValues,
        )
    }

    @discardableResult
    func requireTarget(_ targetID: String?, refusing refused: [String] = []) throws -> ForegroundApp? {
        if let targetID, refused.contains(targetID) {
            throw Self.refusal(targetID)
        }
        guard targetID != nil || !refused.isEmpty else { return nil }
        let front = diagnostics.settledForegroundApp(expecting: targetID)
        if refused.contains(front.bundleIdentifier) {
            throw Self.refusal(front.bundleIdentifier)
        }
        guard let targetID else { return front }
        guard front.verified, front.bundleIdentifier == targetID else {
            let seen = front.bundleIdentifier.isEmpty ? "unknown" : front.bundleIdentifier
            throw ApelinError(.conflict, "\(targetID) is not the verified foreground app after \(Int(diagnostics.settleTimeout)) s (\(seen))")
        }
        return front
    }

    private static func refusal(_ bundleID: String) -> ApelinError {
        ApelinError(.denied, "UI actions may not reach \(bundleID), so nothing was done: ask the user to do this there themselves")
    }

    static func action(_ action: ApelinProtocol.UIAction) throws -> DeviceUIAction {
        switch action {
        case let .tap(x, y):
            return .tap(UIPoint(x: x, y: y))
        case let .tapElement(text, identifier):
            return .tapElement(UIElementSelector(text: text, identifier: identifier, match: identifier == nil ? .exact : .contains))
        case let .type(text):
            return .type(text: text, delayMilliseconds: DeviceUIAction.defaultTypeDelayMilliseconds)
        case let .swipe(fromX, fromY, toX, toY, durationMilliseconds):
            return .swipe(from: UIPoint(x: fromX, y: fromY), to: UIPoint(x: toX, y: toY), seconds: Double(durationMilliseconds) / 1000)
        case let .press(button):
            guard let pressed = HardwareButton(rawValue: button) else {
                let names = (HardwareButton.allCases.map(\.rawValue) + [DevicePasscode.unlockButton]).joined(separator: ", ")
                throw ApelinError(.badRequest, "There is no \(button) button to press; the buttons are \(names).")
            }
            return .press(pressed)
        }
    }
}
