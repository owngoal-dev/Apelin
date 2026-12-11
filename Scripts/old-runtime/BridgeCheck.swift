// Measures per-call autorelease footprint across @objc dynamic thunks (Data is the control).
import Darwin
import Foundation

func footprint() -> Int {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let rc = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return rc == KERN_SUCCESS ? Int(info.phys_footprint) : 0
}

final class Calls: NSObject {
    let url = URL(fileURLWithPath: "/var/mobile/Documents/wiki.qaq.apelin/Environment/Toolchains")
    let text = "/var/mobile/Documents/wiki.qaq.apelin/Environment/Toolchains"
    let table = ["alpha": "one", "beta": "two"], names: Set<String> = ["alpha", "beta"], list = ["alpha", "beta"]
    let time = Date(), id = UUID(), bytes = Data(repeating: 1, count: 1024)
    let octets = [UInt8](repeating: 1, count: 16), reference = NSData(bytes: [1, 2, 3, 4] as [UInt8], length: 4)

    @objc dynamic func returnsData() -> Data {
        Data([1, 2, 3, 4])
    }

    @objc dynamic func returnsURL() -> URL {
        url
    }

    @objc dynamic func returnsString() -> String {
        text
    }

    @objc dynamic func returnsDictionary() -> [String: String] {
        table
    }

    @objc dynamic func returnsSet() -> Set<String> {
        names
    }

    @objc dynamic func returnsArray() -> [String] {
        list
    }

    @objc dynamic func returnsDate() -> Date {
        time
    }

    @objc dynamic func returnsUUID() -> UUID {
        id
    }

    @objc dynamic func returnsBytes() -> [UInt8] {
        octets
    }

    @objc dynamic func returnsNSData() -> NSData {
        reference
    }

    @objc dynamic func takes(data: Data) -> Int {
        data.count
    }

    @objc dynamic func takes(url: URL) -> Int {
        url.path.utf8.count
    }

    @objc dynamic func takes(string: String) -> Int {
        string.utf8.count
    }

    @objc dynamic func takes(bytes: [UInt8]) -> Int {
        bytes.count
    }

    @objc dynamic func takes(table: [String: String]) -> Int {
        table.count
    }

    @objc dynamic func takes(names: Set<String>) -> Int {
        names.count
    }

    @objc dynamic func takes(list: [String]) -> Int {
        list.count
    }

    @objc dynamic func takes(time: Date) -> Int {
        Int(time.timeIntervalSince1970)
    }

    @objc dynamic func takes(id: UUID) -> Int {
        id.uuid.0 == 0 ? 0 : 1
    }
}

let done = DispatchSemaphore(value: 0)
var failed = false
Task.detached {
    let c = Calls(), iterations = 400_000
    let cases: [(Bool, String, () -> Int)] = [
        (true, "Data returned", { c.returnsData().count }), (true, "Data argument", { c.takes(data: c.bytes) }),
        (false, "URL returned", { c.returnsURL().path.utf8.count }), (false, "String returned", { c.returnsString().utf8.count }),
        (false, "Dictionary returned", { c.returnsDictionary().count }), (false, "Set returned", { c.returnsSet().count }),
        (false, "Array returned", { c.returnsArray().count }), (false, "Date returned", { Int(c.returnsDate().timeIntervalSince1970) }),
        (false, "UUID returned", { c.returnsUUID().uuid.0 == 0 ? 0 : 1 }), (false, "[UInt8] returned", { c.returnsBytes().count }),
        (false, "NSData returned", { c.returnsNSData().length }), (false, "URL argument", { c.takes(url: c.url) }),
        (false, "String argument", { c.takes(string: c.text) }), (false, "[UInt8] argument", { c.takes(bytes: c.octets) }),
        (false, "Dictionary argument", { c.takes(table: c.table) }), (false, "Set argument", { c.takes(names: c.names) }),
        (false, "Array argument", { c.takes(list: c.list) }), (false, "Date argument", { c.takes(time: c.time) }),
        (false, "UUID argument", { c.takes(id: c.id) }),
    ]
    for (isControl, name, body) in cases {
        var sum = 0
        let before = footprint()
        for _ in 0 ..< iterations {
            sum &+= body()
        }
        let left = (footprint() - before) / iterations + (sum & 0)
        print("\(name): \(left) bytes a call" + (isControl ? " stay in the autorelease pool" : ""))
        if isControl ? left == 0 : left > 0 {
            print(isControl ? "error: runtime no longer shows the Data leak" : "error: \(name) leaks in the autorelease pool")
            failed = true
        }
    }
    done.signal()
}

done.wait()
exit(failed ? 1 : 0)
