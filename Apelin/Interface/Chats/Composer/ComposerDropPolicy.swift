import Foundation
import UniformTypeIdentifiers

enum ComposerDropPolicy {
    static func accepts(_ providers: [NSItemProvider], fromThisApp: Bool, inputCovered: Bool) -> Bool {
        guard !fromThisApp, !inputCovered else { return false }
        return providers.allSatisfy {
            !$0.hasItemConformingToTypeIdentifier(UTType.folder.identifier)
                && $0.hasItemConformingToTypeIdentifier(UTType.item.identifier)
        }
    }
}
