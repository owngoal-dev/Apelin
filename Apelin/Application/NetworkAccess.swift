import Dog
import Foundation

/// Ensures CoreTelephony allows Wi-Fi and cellular data for this bundle (`com.apple.CommCenter.fine-grained`).
enum NetworkAccess {
    private static let cellular = "kCTCellularDataUsagePolicy", wifi = "kCTWiFiDataUsagePolicy", alwaysAllow = "kCTCellularDataUsagePolicyAlwaysAllow"

    private typealias Create = @convention(c) (CFAllocator?, UnsafeRawPointer?, UnsafeRawPointer?) -> Unmanaged<AnyObject>?
    private typealias CopyPolicy = @convention(c) (AnyObject, CFString, UnsafeMutablePointer<Unmanaged<CFDictionary>?>) -> Int64
    private typealias SetPolicy = @convention(c) (AnyObject, CFString, CFDictionary) -> Int64

    static func start() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        DispatchQueue.global(qos: .utility).async {
            if let note = allow(bundleID) {
                Dog.shared.join("Network", note, level: .info)
            }
        }
    }

    private static func allow(_ bundleID: String) -> String? {
        guard let handle = dlopen("/System/Library/Frameworks/CoreTelephony.framework/CoreTelephony", RTLD_NOW),
              let create = dlsym(handle, "_CTServerConnectionCreate"),
              let copy = dlsym(handle, "_CTServerConnectionCopyCellularUsagePolicy"),
              let set = dlsym(handle, "_CTServerConnectionSetCellularUsagePolicy")
        else { return "CoreTelephony's data policy calls are unavailable" }
        guard let connection = unsafeBitCast(create, to: Create.self)(kCFAllocatorDefault, nil, nil)?.takeRetainedValue()
        else { return "CoreTelephony did not answer" }

        var copied: Unmanaged<CFDictionary>?
        let read = unsafeBitCast(copy, to: CopyPolicy.self)(connection, bundleID as CFString, &copied)
        let policy = read == 0 ? (copied?.takeRetainedValue() as? [String: Any]) ?? [:] : nil
        if let policy, policy[cellular] as? String == alwaysAllow, policy[wifi] as? String == alwaysAllow {
            return nil
        }
        let before = policy.map { "\($0)" } ?? "unreadable (\(read))"
        let wanted = [cellular: alwaysAllow, wifi: alwaysAllow] as CFDictionary
        let written = unsafeBitCast(set, to: SetPolicy.self)(connection, bundleID as CFString, wanted)
        guard written == 0 else { return "the data policy, \(before), could not be changed (\(written))" }
        return "Wi-Fi and cellular data allowed; the data policy was \(before)"
    }
}
