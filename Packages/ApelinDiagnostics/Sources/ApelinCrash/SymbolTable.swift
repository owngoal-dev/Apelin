// Ported from Xrash (XrashKit/Sources/XrashSymbols/{SymbolTable,Demangler}.swift, owngoal-dev/Xrash at 9dcfb4d).
// Copyright (c) 2026 OwnGoal Studio. MIT License: see LICENSE beside this folder's sources.

import Foundation

struct SymbolTable: Sendable, Equatable {
    struct Entry: Sendable, Equatable {
        var offset: UInt64
        var name: String?
    }

    private var offsets: [UInt64] = []
    private var nameIndices: [UInt32] = []
    private var names = Data()
    private static let noName = UInt32.max

    var isEmpty: Bool {
        offsets.isEmpty
    }

    init(entries: [Entry]) {
        var index: [String: UInt32] = [:]
        offsets.reserveCapacity(entries.count)
        nameIndices.reserveCapacity(entries.count)
        for entry in entries.sorted(by: {
            $0.offset == $1.offset ? ($0.name != nil && $1.name == nil) : $0.offset < $1.offset
        }) {
            if offsets.last == entry.offset {
                continue
            }
            offsets.append(entry.offset)
            guard let name = entry.name else {
                nameIndices.append(Self.noName)
                continue
            }
            if let known = index[name] {
                nameIndices.append(known)
            } else {
                let start = UInt32(clamping: names.count)
                names.append(contentsOf: name.utf8)
                names.append(0)
                index[name] = start
                nameIndices.append(start)
            }
        }
    }

    func lookup(offset: UInt64) -> (name: String, startOffset: UInt64)? {
        var low = 0, high = offsets.count
        while low < high {
            let middle = low + (high - low) / 2
            if offsets[middle] <= offset {
                low = middle + 1
            } else {
                high = middle
            }
        }
        guard low > 0 else { return nil }
        let position = low - 1
        let nameIndex = nameIndices[position]
        guard nameIndex != Self.noName else { return nil }
        let start = names.startIndex + Int(nameIndex)
        guard start < names.endIndex else { return nil }
        var scan = start
        while scan < names.endIndex, names[scan] != 0 {
            scan += 1
        }
        guard scan > start else { return nil }
        return (String(decoding: names[start ..< scan], as: UTF8.self), offsets[position])
    }
}

enum Demangler {
    private static let swiftPrefixes = ["$s", "_$s", "$S", "_$S", "_T0"]

    private typealias SwiftDemangle = @convention(c) (
        UnsafePointer<CChar>?, Int, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UInt32,
    ) -> UnsafeMutablePointer<CChar>?

    private typealias CXXDemangle = @convention(c) (
        UnsafePointer<CChar>?, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<Int>?, UnsafeMutablePointer<Int32>?,
    ) -> UnsafeMutablePointer<CChar>?

    private static let swiftDemangle: SwiftDemangle? = load("swift_demangle")
    private static let cxxDemangle: CXXDemangle? = load("__cxa_demangle")

    static func demangle(_ symbol: String) -> String {
        // Bound length so hostile C++ mangled names cannot stack-overflow __cxa_demangle.
        guard !symbol.isEmpty, symbol.utf8.count <= 8192 else { return symbol }

        if swiftPrefixes.contains(where: symbol.hasPrefix), let swift = swiftDemangle,
           let demangled = symbol.withCString({ swift($0, strlen($0), nil, nil, 0) })
        {
            defer { free(demangled) }
            return String(cString: demangled)
        }
        if symbol.hasPrefix("_Z") || symbol.hasPrefix("__Z"), let cxx = cxxDemangle {
            let mangled = symbol.hasPrefix("__Z") ? String(symbol.dropFirst()) : symbol
            var status: Int32 = 0
            if let demangled = mangled.withCString({ cxx($0, nil, nil, &status) }) {
                defer { free(demangled) }
                if status == 0 {
                    return String(cString: demangled)
                }
            }
        }
        if symbol.hasPrefix("_"), symbol.count > 1, !symbol.hasPrefix("__") {
            return String(symbol.dropFirst())
        }
        return symbol
    }

    private static func load<T>(_ name: String) -> T? {
        guard let handle = dlsym(UnsafeMutableRawPointer(bitPattern: -2), name) else { return nil }
        return unsafeBitCast(handle, to: T.self)
    }
}
