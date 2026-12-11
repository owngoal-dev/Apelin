// Ported from Xrash (XrashKit/Sources/XrashSymbols/Symbolicator.swift, owngoal-dev/Xrash at 9dcfb4d).
// Copyright (c) 2026 OwnGoal Studio. MIT License: see LICENSE beside this folder's sources.

import Foundation

/// Indexes project `.dSYM` bundles and DWARF Mach-O files in place by image UUID.
public struct ProjectDSYMs: Sendable {
    private let byUUID: [String: URL]

    public var uuids: Set<String> {
        Set(byUUID.keys)
    }

    public init(directories: [URL], depth: Int = 4) {
        var byUUID: [String: URL] = [:]
        for directory in directories {
            for candidate in Self.machOFiles(at: directory, depth: depth) {
                guard let data = try? Data(contentsOf: candidate, options: .mappedIfSafe),
                      let slices = try? MachOSlice.slices(of: data)
                else { continue }
                for slice in slices {
                    // Require __DWARF,__debug_line so a stripped binary never shadows its dSYM.
                    guard let uuid = slice.uuid?.uuidString,
                          slice.section(segment: "__DWARF", name: "__debug_line") != nil,
                          byUUID[uuid] == nil
                    else { continue }
                    byUUID[uuid] = candidate
                }
            }
        }
        self.byUUID = byUUID
    }

    public func url(forUUID uuid: String) -> URL? {
        byUUID[uuid.uppercased()]
    }

    private static func machOFiles(at url: URL, depth: Int) -> [URL] {
        let manager = FileManager.default
        var isDirectory: ObjCBool = false
        guard manager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return [] }
        guard isDirectory.boolValue else { return [url] }
        let dwarf = url.appendingPathComponent("Contents/Resources/DWARF")
        if manager.fileExists(atPath: dwarf.path) {
            return (try? manager.contentsOfDirectory(at: dwarf, includingPropertiesForKeys: nil)) ?? []
        }
        guard depth > 0 else { return [] }
        let children = (try? manager.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)) ?? []
        return children.prefix(256).flatMap { machOFiles(at: $0, depth: depth - 1) }
    }
}

/// Symbolicates crash report frames exclusively from `ProjectDSYMs` (never opens paths named by a report).
public enum Symbolicator {
    private struct Resolver {
        let symbols: SymbolTable
        let lines: DWARFLineTable?
        let textVMAddress: UInt64
    }

    public static func symbolicate(_ crash: CrashReport, dsyms: ProjectDSYMs) -> CrashReport {
        let referenced = Set((crash.threads.flatMap(\.frames) + crash.lastExceptionBacktrace).compactMap(\.imageIndex))
        var resolved: [Int: Resolver] = [:]
        for index in referenced where crash.images.indices.contains(index) {
            let image = crash.images[index]
            guard let uuid = UUID(uuidString: image.uuid),
                  let url = dsyms.url(forUUID: image.uuid),
                  let data = try? Data(contentsOf: url, options: .mappedIfSafe),
                  let slice = MachOSlice.slice(of: data, uuid: uuid)
            else { continue }
            let lines: DWARFLineTable? = slice.section(segment: "__DWARF", name: "__debug_line").flatMap { debugLine in
                let table = DWARFLineTable(
                    debugLine: debugLine,
                    debugLineStr: slice.section(segment: "__DWARF", name: "__debug_line_str"),
                    debugStr: slice.section(segment: "__DWARF", name: "__debug_str"),
                )
                return table.isEmpty ? nil : table
            }
            resolved[index] = Resolver(symbols: slice.symbolTable(), lines: lines, textVMAddress: slice.textVMAddress)
        }

        var crash = crash
        for ti in crash.threads.indices {
            for fi in crash.threads[ti].frames.indices {
                fill(&crash.threads[ti].frames[fi], with: resolved)
            }
        }
        for fi in crash.lastExceptionBacktrace.indices {
            fill(&crash.lastExceptionBacktrace[fi], with: resolved)
        }
        return crash
    }

    private static func fill(_ frame: inout Frame, with resolved: [Int: Resolver]) {
        guard let index = frame.imageIndex, let resolver = resolved[index],
              let found = resolver.symbols.lookup(offset: frame.imageOffset)
        else {
            if frame.symbol != nil, frame.symbolSource == nil {
                frame.symbolSource = .report
            }
            return
        }
        frame.symbol = Demangler.demangle(found.name)
        frame.symbolLocation = frame.imageOffset - found.startOffset
        frame.symbolSource = .dsym
        if let location = resolver.lines?.lookup(address: resolver.textVMAddress &+ frame.imageOffset) {
            frame.sourceFile = location.file
            frame.sourceLine = location.line
        }
    }
}
