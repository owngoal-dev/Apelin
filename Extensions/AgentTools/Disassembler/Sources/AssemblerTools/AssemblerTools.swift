// GPL-2.0 Keystone assembler extension; nothing outside apelin-assembler links this module.

import ApelinToolExtension
import Foundation
import Keystone

/// The assembler extension's one tool: `assemble`.
public enum AssemblerTools {
    static let id = "wiki.qaq.apelin.agent-tools.assembler", version = "1.0.0", maxSourceLength = 64 * 1024

    static let assembleDescriptor = ToolDescriptor(
        name: "assemble",
        description: "Assemble instructions to machine code with Keystone. Statements are separated by newlines or semicolons. "
            + "Keystone's ARM64 predates ARMv8.3, so pointer-authentication instructions (pacibsp, retab, …) are not accepted.",
        parameters: [
            "type": "object",
            "properties": [
                "arch": ["type": "string", "enum": ["arm64", "x86_64", "x86", "arm", "thumb"], "description": "Target architecture."],
                "source": ["type": "string", "minLength": 1, "maxLength": .number(Double(maxSourceLength)), "description": "Assembly source."],
                "address": ["type": "string", "description": "Address the code will run at, in hex (0x…) or decimal, for PC-relative operands. Default 0."],
                "syntax": ["type": "string", "enum": ["intel", "att"], "description": "x86 syntax. Default intel."],
            ],
            "required": ["arch", "source"],
            "additionalProperties": false,
        ],
        risk: .readOnly,
        timeoutSeconds: 30,
    )

    public static func server() -> ToolExtensionServer {
        ToolExtensionServer(peer: ToolPeer(name: id, version: version), tools: [ToolHandler(assembleDescriptor) { try assemble($0) }])
    }

    static func assemble(_ call: ToolCallContext) throws -> ToolOutput {
        let arch = call.arguments["arch"]?.stringValue ?? "", source = call.arguments["source"]?.stringValue ?? ""
        let address = try parseAddress(call.arguments["address"]?.stringValue)
        let syntax: X86Syntax = call.arguments["syntax"]?.stringValue == "att" ? .att : .intel

        let assembler: KeystoneAssembler
        do {
            assembler = switch arch {
            case "arm64": try .arm64()
            case "x86_64": try .x86_64(syntax: syntax)
            case "x86": try .x86_32(syntax: syntax)
            case "arm": try .arm(thumb: false)
            case "thumb": try .arm(thumb: true)
            default: throw ToolFailure.invalidArguments("unknown arch \(arch)")
            }
        } catch let error as KeystoneError {
            throw ToolFailure("Keystone cannot open \(arch): \(error)")
        }
        try call.checkCancellation()

        let result: AssemblyResult
        do {
            result = try assembler.assemble(source, address: address)
        } catch let error as KeystoneError {
            throw ToolFailure("assembly failed: \(error)")
        }

        let bytes = [UInt8](result.data)
        guard !bytes.isEmpty else {
            throw ToolFailure("Keystone produced no code from this source; check the mnemonics and syntax for \(arch)")
        }
        var lines = [
            "\(arch), \(bytes.count) bytes from \(result.statementCount) statements, at " + String(format: "0x%llx", address),
            "bytes: " + bytes.map { String(format: "%02x", $0) }.joined(separator: " "),
        ]
        if arch == "arm64" || arch == "arm", bytes.count % 4 == 0 {
            let words = stride(from: 0, to: bytes.count, by: 4).map { i in
                String(format: "0x%08x", UInt32(bytes[i]) | UInt32(bytes[i + 1]) << 8 | UInt32(bytes[i + 2]) << 16 | UInt32(bytes[i + 3]) << 24)
            }
            lines.append("words (little-endian): " + words.joined(separator: " "))
        }
        return .text(lines.joined(separator: "\n"))
    }

    static func parseAddress(_ text: String?) throws -> UInt64 {
        guard let text = text?.trimmingCharacters(in: .whitespaces), !text.isEmpty else { return 0 }
        guard let value = text.lowercased().hasPrefix("0x") ? UInt64(text.dropFirst(2), radix: 16) : UInt64(text) else {
            throw ToolFailure.invalidArguments("\(text) is not an address")
        }
        return value
    }
}
