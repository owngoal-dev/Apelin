@testable import ApelinAgentWorker
import ApelinCore
import enum ApelinProtocol.AgentToolName
import enum ApelinProtocol.TokenEstimate
import Foundation
import KWWKAgent
import KWWKAI
import Testing

@Suite("Skills, skill tools, and prompt invariants")
struct SkillAndPromptTests {
    private static let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private static let manifestCases: [(folder: String, text: String)] = [
        ("plain", "---\nname: plain\ndescription: Use when testing.\n---\n\n# Plain\nBody.\n"),
        ("quoted", "---\nname: 'quoted'\ndescription: \"Quoted: with a colon\"\n---\nBody"),
        ("crlf", "---\r\nname: crlf\r\ndescription: Windows lines.\r\n---\r\nBody\r\n"),
        ("unnamed", "---\ndescription: Named for its folder.\n---\nBody"),
        ("empty-name", "---\nname:\ndescription: An empty name.\n---\nBody"),
        ("commented", "---\n# a comment\nname: commented\n\ndescription: After a blank line.\n---\nBody"),
        ("spaced", "---\n  name  :   spaced  \ndescription:   Padded.   \n---\nBody"),
        ("none", "# No frontmatter\nJust text."),
        ("unclosed", "---\nname: unclosed\ndescription: Never closed.\n"),
        ("dashes", "----\nname: dashes\ndescription: Four dashes.\n---\nBody"),
        ("folded", "---\nname: folded\ndescription: >\n  Over lines.\n---\nBody"),
        ("command", "---\nname: command\ndescription: Typed.\ndisable-model-invocation: TRUE\n---\nBody"),
        ("Upper", "---\ndescription: An upper-case folder.\n---\nBody"),
        ("long", "---\nname: long\ndescription: \(String(repeating: "x", count: 1030))\n---\nBody"),
        ("repeated", "---\nname: repeated\ndescription: First.\ndescription: Second.\n---\nBody"),
        ("bom", "\u{FEFF}---\nname: bom\ndescription: After a byte-order mark.\n---\nBody"),
        ("bad--name", "---\ndescription: Two hyphens.\n---\nBody"),
        ("blank-description", "---\nname: blank-description\ndescription:   \n---\nBody"),
    ]

    private func writeSkill(_ home: TemporaryHome, folder: String, name: String, description: String? = nil, body: String, files: [String: String] = [:]) throws {
        let dir = home.dataRoot.skills.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let summary = description ?? "Use for \(name) work."
        try "---\nname: \(name)\ndescription: \(summary)\n---\n\(body)\n".write(to: dir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        for (path, content) in files {
            let url = dir.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try content.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    @Test
    func `prompt lists skills without leaking bodies, and apelin_skill_read enforces folder boundaries`() async throws {
        let h = try ToolHarness(mode: .confirm)
        defer { h.remove() }
        try writeSkill(h.home, folder: "theme", name: "theme-colours", body: "skill-body-marker", files: ["references/palette.md": "palette-marker", ".hidden/secret.md": "hidden"])
        try "outside-marker".write(to: h.home.dataRoot.skills.appendingPathComponent("outside.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: h.home.dataRoot.skills.appendingPathComponent("theme/link.md").path, withDestinationPath: h.home.dataRoot.skills.appendingPathComponent("outside.txt").path)

        let skills = SkillCatalog.load(userDirectory: h.home.dataRoot.skills).skills
        let prompt = SystemPrompt.make(project: h.home.project, projectRoot: h.home.projectURL.path, skills: skills)
        #expect(prompt.contains("<skill name=\"theme-colours\" source=\"user\">Use for theme-colours work.</skill>"))
        #expect(!prompt.contains("skill-body-marker") && !prompt.contains("Current date") && prompt.hasSuffix("</available_skills>"))

        let body = try await h.text(.skillRead, ["name": "theme-colours"])
        #expect(body.contains("skill-body-marker") && body.contains("references/palette.md") && !body.contains(".hidden") && !body.contains("link.md"))
        #expect(try await h.text(.skillRead, ["name": "theme-colours", "file": "references/palette.md"]) == "palette-marker")
        #expect(try await h.text(.skillRead, ["name": "apelin-tweak-development", "file": ""]).contains("# Tweak development"))
        for bad in ["../outside.txt", "link.md"] {
            await #expect(throws: (any Error).self) { _ = try await h.run(.skillRead, ["name": "theme-colours", "file": .string(bad)]) }
        }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.skillRead, ["name": "missing"]) }
        for skill in BuiltInSkills.all {
            #expect(prompt.contains("<skill name=\"\(skill.name)\">") && !prompt.contains(skill.body), "prompt \(skill.name)")
            #expect(try await h.text(.skillRead, ["name": .string(skill.name)]).contains(skill.body.prefix(32)))
        }
    }

    @Test
    func `built-in skills cover project schema, CLI entitlements parity, depiction JSON, and project instructions`() throws {
        let schemaText = try #require(BuiltInSkills.projectDescription.files["apelin-project.schema.json"])
        let schema = try #require(JSONSerialization.jsonObject(with: Data(schemaText.utf8)) as? [String: Any])
        let defs = schema["$defs"] as? [String: Any] ?? [:], props = schema["properties"] as? [String: Any] ?? [:]
        func resolved(_ node: Any?) -> [String: Any] {
            guard var n = node as? [String: Any] else { return [:] }
            if let ref = n["$ref"] as? String, let name = ref.split(separator: "/").last {
                n = defs[String(name)] as? [String: Any] ?? [:]
            }
            return n
        }
        func members(_ node: [String: Any]) -> [String] {
            (node["properties"] as? [String: Any] ?? [:]).keys.sorted()
        }
        let named = members(schema) + members(resolved(resolved(props["products"])["items"])) + members(resolved(props["package"]))
            + members(resolved(resolved(props["configurations"])["properties"].flatMap { ($0 as? [String: Any])?["Debug"] }))
        #expect(named.count > 40)
        for member in named {
            #expect(BuiltInSkills.projectDescription.body.contains(member), "guide missing \(member)")
        }

        func plist(_ data: Data) throws -> [String: Any] {
            try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        }
        let ent = try plist(Data(#require(BuiltInSkills.all.first { $0.name == "apelin-device-executables" }?.files["Tool.entitlements"]).utf8))
        let templates = Self.repository.appendingPathComponent("Extensions/Development", isDirectory: true)
        let app = try plist(Data(contentsOf: templates.appendingPathComponent("wiki.qaq.apelin.dev.app/templates/uikit-objc/Packaging/App.entitlements")))
        for template in ["c", "objc"] {
            let tool = try plist(Data(contentsOf: templates.appendingPathComponent("wiki.qaq.apelin.dev.cli/templates/\(template)/Packaging/Tool.entitlements")))
            #expect(Set(ent.keys) == Set(tool.keys))
            for (k, v) in tool {
                #expect(ent[k] as? NSObject == v as? NSObject)
            }
        }
        for key in ["com.apple.security.iokit-user-client-class", "com.apple.security.exception.iokit-user-client-class"] {
            let classes = try #require(ent[key] as? [String])
            #expect(classes == app[key] as? [String] && classes.contains("IOSurfaceRootUserClient"))
        }
        let depText = try #require(BuiltInSkills.all.first { $0.name == "apelin-package-depiction" }?.files["depiction.json"])
        #expect(try (JSONSerialization.jsonObject(with: Data(depText.utf8)) as? [String: Any])?["class"] as? String == "DepictionTabView")

        let home = try TemporaryHome()
        defer { home.remove() }
        let root = try ScopedRoot(home.projectURL)
        #expect(SystemPrompt.projectInstructions(in: root) == nil)
        try home.write("CLAUDE.md", "claude-marker")
        #expect(SystemPrompt.projectInstructions(in: root) == ProjectInstructions(file: "CLAUDE.md", text: "claude-marker"))
        try home.write("AGENTS.md", "  agents-marker\n")
        #expect(SystemPrompt.projectInstructions(in: root) == ProjectInstructions(file: "AGENTS.md", text: "agents-marker"))
        try FileManager.default.removeItem(at: home.projectURL.appendingPathComponent("AGENTS.md"))
        try FileManager.default.removeItem(at: home.projectURL.appendingPathComponent("CLAUDE.md"))
        let outside = home.home.appendingPathComponent("outside.md")
        try "outside-marker".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: home.projectURL.appendingPathComponent("AGENTS.md").path, withDestinationPath: outside.path)
        #expect(SystemPrompt.projectInstructions(in: root) == nil)
        try FileManager.default.removeItem(at: home.projectURL.appendingPathComponent("AGENTS.md"))
        try home.write("AGENTS.md", String(repeating: "a", count: SystemPrompt.maxInstructionBytes + 10))
        #expect(SystemPrompt.projectInstructions(in: root)?.text.hasSuffix("… (truncated)") == true)
    }

    @Test
    func `skill save, replace, remove, validation, symlink guard, and listing`() async throws {
        let h = try ToolHarness(mode: .confirm, decision: .approve(.once))
        defer { h.remove() }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.skillSave, ["name": "../escape", "description": "d", "instructions": "b"]) }
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.skillSave, ["name": "apelin-tweak-development", "description": "d", "instructions": "b"]) }
        #expect(h.asked.isEmpty)

        _ = try await h.run(.skillSave, ["name": "custom-tip", "description": "Custom tip.", "instructions": "# Tip\nBody."])
        #expect(h.asked.count == 1 && !h.asked[0].allowsSessionScope)
        #expect(SkillCatalog.listing(userDirectory: h.home.dataRoot.skills).skills.contains { $0.name == "custom-tip" && $0.location == "custom-tip" })

        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.skillSave, ["name": "custom-tip", "description": "New.", "instructions": "New body."]) }
        _ = try await h.run(.skillSave, ["name": "custom-tip", "description": "New.", "instructions": "New body.", "replace": true])
        if case let .skillChange(change) = h.asked.last?.detail {
            #expect(change.replacing)
        } else {
            Issue.record("expected replacing skillChange")
        }

        try "x".write(to: h.home.dataRoot.skills.appendingPathComponent("flat-tip.md"), atomically: true, encoding: .utf8)
        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.skillSave, ["name": "flat-tip", "description": "d", "instructions": "b", "replace": true]) }
        let outside = h.home.home.appendingPathComponent("target.md")
        try "untouched".write(to: outside, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: h.home.dataRoot.skills.appendingPathComponent("linked-skill").path, withDestinationPath: outside.path)
        _ = try? await h.run(.skillSave, ["name": "linked-skill", "description": "d", "instructions": "b", "replace": true])
        #expect(try String(contentsOf: outside, encoding: .utf8) == "untouched")

        await #expect(throws: ToolArgumentError.self) { _ = try await h.run(.skillRemove, ["name": "apelin-tweak-development"]) }
        _ = try await h.run(.skillRemove, ["name": "custom-tip"])
        #expect(!SkillCatalog.listing(userDirectory: h.home.dataRoot.skills).skills.contains { $0.name == "custom-tip" })
    }

    @Test
    func `SkillManifest matches kwwk loader, validates names, and guards empty frontmatter in catalog`() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("skill-manifest-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for (folder, text) in Self.manifestCases {
            let dir = root.appendingPathComponent(folder, isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: dir.appendingPathComponent("SKILL.md"))
        }
        let loaded = Skills.load(directories: [root.path], useIndex: false)
        for (folder, _) in Self.manifestCases {
            let manifest = try SkillManifest(#require(String(data: Data(contentsOf: root.appendingPathComponent("\(folder)/SKILL.md")), encoding: .utf8)))
            let skill = loaded.skills.first { URL(fileURLWithPath: $0.path).deletingLastPathComponent().lastPathComponent == folder }
            #expect((skill != nil) == (manifest.description != nil), "\(folder)")
            if let skill {
                #expect(skill.name == manifest.name(inFolderNamed: folder) && skill.description == manifest.description && skill.body == manifest.body && skill.disableModelInvocation == manifest.disablesModelInvocation, "\(folder)")
            }
            let name = manifest.name(inFolderNamed: folder)
            #expect(loaded.diagnostics.contains { $0.path.hasSuffix("/\(folder)/SKILL.md") && $0.message.hasPrefix("name ") } == (SkillManifest.nameProblem(name) != nil || name != folder), "\(folder)")
            #expect(loaded.diagnostics.contains { $0.path.hasSuffix("/\(folder)/SKILL.md") && $0.message.hasPrefix("description exceeds") } == ((manifest.description?.count ?? 0) > SkillManifest.maximumDescriptionLength), "\(folder)")
        }
        let folded = try #require(Self.manifestCases.first { $0.folder == "folded" }?.text), plain = try #require(Self.manifestCases.first { $0.folder == "plain" }?.text)
        #expect(SkillManifest(folded).describesInBlock && !SkillManifest(plain).describesInBlock)

        let empty = SkillManifest("---\n---\nNothing above.")
        #expect(empty.description == nil && empty.fields.isEmpty && SkillManifest.stopsKwwkLoader("---\n---\nNothing above.") && SkillManifest.stopsKwwkLoader("---\r\n---"))
        #expect(!SkillManifest.stopsKwwkLoader("----\n---\nBody") && !SkillManifest.stopsKwwkLoader("---\n\n---\nBody") && !SkillManifest.stopsKwwkLoader("---\nname: x\n---\nBody"))
        #expect(SkillManifest.nameProblem("release-notes") == nil && SkillManifest.nameProblem("") == .length && SkillManifest.nameProblem(String(repeating: "a", count: 65)) == .length)
        #expect(SkillManifest.nameProblem("Release") == .characters && SkillManifest.nameProblem("notes_v2") == .characters && SkillManifest.nameProblem("-notes") == .hyphens && SkillManifest.nameProblem("release--notes") == .hyphens)

        let guardRoot = FileManager.default.temporaryDirectory.appendingPathComponent("skill-guard-\(UUID().uuidString)", isDirectory: true).appendingPathComponent("skills", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: guardRoot.deletingLastPathComponent()) }
        for (place, text) in [
            "plain/SKILL.md": "---\nname: plain\ndescription: Use when testing.\n---\nBody.",
            "plain/reference.md": "---\n---\nNever read: below a SKILL.md.", "hollow/SKILL.md": "---\n---\nNothing above.",
            "group/inner/SKILL.md": "---\nname: inner\ndescription: Nested.\n---\nInner.", "group/stuck/SKILL.md": "---\r\n---\r\n",
            "loose.md": "---\nname: loose\ndescription: A file at the top.\n---\nLoose.", "empty.md": "---\n---\n",
            ".gitignore": "ignored/\n", "ignored/SKILL.md": "---\nname: ignored\ndescription: Ignored.\n---\nx",
        ] {
            let url = guardRoot.appendingPathComponent(place)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: url)
        }
        #expect(Set(SkillManifest.filesStoppingKwwk(in: guardRoot)) == ["hollow/SKILL.md", "group/stuck/SKILL.md", "empty.md"])
        let listed = SkillCatalog.load(userDirectory: guardRoot)
        let user = listed.skills.filter(\.isUserSkill)
        #expect(Set(user.map(\.name)) == ["plain", "inner", "loose"])
        #expect(user.first { $0.name == "plain" }?.directory == guardRoot.appendingPathComponent("plain").standardizedFileURL.path)
        #expect(user.first { $0.name == "inner" }?.location == "group/inner")
        for place in ["hollow/SKILL.md", "group/stuck/SKILL.md", "empty.md"] {
            #expect(listed.diagnostics.contains { $0.path == guardRoot.appendingPathComponent(place).path && $0.message == "description is required" }, "\(place)")
        }
        #expect(!listed.diagnostics.contains { $0.path.contains("/.check-") })
        #expect(try FileManager.default.contentsOfDirectory(atPath: guardRoot.path).filter { $0.hasPrefix(".check-") }.isEmpty)
    }

    @Test
    func `every built-in skill starts with apelin- and legacy names resolve to built-ins`() {
        #expect(!BuiltInSkills.all.isEmpty)
        let names = BuiltInSkills.all.map(\.name)
        #expect(Set(names).count == names.count)
        for skill in BuiltInSkills.all {
            #expect(skill.name.hasPrefix("apelin-"), "\(skill.name) must start with apelin-")
            #expect(SkillManifest.nameProblem(skill.name) == nil, "\(skill.name) has invalid skill name")
            #expect(!skill.isUserSkill, "\(skill.name) must not be marked as a user skill")
        }
        let nameSet = Set(names)
        for (legacy, current) in BuiltInSkills.legacyNames {
            #expect(!legacy.hasPrefix("apelin-"), "legacy name \(legacy) must not start with apelin-")
            #expect(current.hasPrefix("apelin-") && nameSet.contains(current), "\(legacy) -> \(current) must target a built-in")
            #expect(!nameSet.contains(legacy), "legacy name \(legacy) collides with a built-in")
        }
    }

    @Test(.timeLimit(.minutes(1)))
    func `skills are global-only and ignore project .claude/skills and .kwwk/skills`() async throws {
        let h = try ToolHarness(mode: .confirm)
        defer { h.remove() }

        try writeSkill(h.home, folder: "global-tip", name: "global-tip", body: "global-body-marker")
        let projectSkills: [(relative: String, name: String)] = [
            (".claude/skills/project-claude/SKILL.md", "project-claude"),
            (".claude/skills/loose-claude.md", "loose-claude"),
            (".kwwk/skills/project-kwwk/SKILL.md", "project-kwwk"),
            (".kwwk/skills/loose-kwwk.md", "loose-kwwk"),
        ]
        for entry in projectSkills {
            try h.home.write(
                entry.relative,
                "---\nname: \(entry.name)\ndescription: Project-local \(entry.name) skill.\n---\nBody for \(entry.name).\n",
            )
        }
        let ignoredNames = Set(projectSkills.map(\.name))

        let catalog = SkillCatalog.load(userDirectory: h.home.dataRoot.skills)
        #expect(catalog.diagnostics.isEmpty)
        let catalogNames = Set(catalog.skills.map(\.name))
        #expect(catalogNames.contains("global-tip"))
        #expect(catalogNames.isDisjoint(with: ignoredNames))

        let listing = SkillCatalog.listing(userDirectory: h.home.dataRoot.skills)
        let listingNames = Set(listing.skills.map(\.name))
        #expect(listingNames.contains("global-tip"))
        #expect(listingNames.isDisjoint(with: ignoredNames))

        let listOutput = try await h.text(.skillList)
        #expect(listOutput.contains("global-tip"))
        for ignored in ignoredNames {
            #expect(!listOutput.contains(ignored), "apelin_skill_list leaked \(ignored)")
            await #expect(throws: ToolArgumentError.self) {
                _ = try await h.run(.skillRead, ["name": .string(ignored)])
            }
        }
        #expect(try await h.text(.skillRead, ["name": "global-tip"]).contains("global-body-marker"))

        let provider = await registerFauxProvider()
        defer { provider.unregister() }
        let capturedPrompt = LockedBox<String?>(nil)
        provider.setResponses([
            .factory { context, _, _, _ in
                capturedPrompt.withValue { $0 = context.systemPrompt }
                return fauxAssistantMessage("OK.")
            },
        ])
        let session = try await h.home.session(provider: .registered(provider.getModel()), mode: .confirm)
        try await session.prompt("Check available skills.", messageID: UUID())
        await session.waitForIdle()
        await session.close()

        let systemPrompt = try #require(capturedPrompt.withValue { $0 })
        #expect(systemPrompt.contains("<skill name=\"global-tip\" source=\"user\">"))
        for ignored in ignoredNames {
            #expect(!systemPrompt.contains(ignored), "session prompt leaked \(ignored)")
        }
    }

    @Test
    func `kwwk loader traps on empty frontmatter SKILL.md`() async {
        await #expect(processExitsWith: .failure) {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent("skill-trap-\(UUID().uuidString)")
            let folder = root.appendingPathComponent("hollow", isDirectory: true)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try? Data("---\n---\nNothing above.\n".utf8).write(to: folder.appendingPathComponent("SKILL.md"))
            _ = Skills.load(directories: [root.path], useIndex: false)
        }
    }

    @Test
    func `75+ user skills stay within prompt count and token budgets and emit skills_overflow`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }

        let largeBody = String(repeating: "body-secret-marker-", count: 700)
        let longDescription = "Detailed instructions for handling complex device tasks " + String(repeating: "a", count: 200)
        for index in 1 ... 75 {
            let name = String(format: "user-skill-%02d", index)
            try writeSkill(home, folder: name, name: name, description: longDescription, body: largeBody)
        }

        let catalog = SkillCatalog.loadMetadata(userDirectory: home.dataRoot.skills)
        #expect(catalog.diagnostics.isEmpty)
        let userSkills = catalog.skills.filter(\.isUserSkill)
        #expect(userSkills.count == 75)
        #expect(userSkills.allSatisfy { $0.body.isEmpty && $0.filePath != nil })

        let prompt = SystemPrompt.make(project: home.project, projectRoot: home.projectURL.path, skills: catalog.skills)
        #expect(prompt.hasSuffix("</available_skills>"))
        #expect(!prompt.contains("body-secret-marker"))
        for builtIn in BuiltInSkills.all {
            #expect(prompt.contains("<skill name=\"\(builtIn.name)\">"), "missing built-in \(builtIn.name)")
        }

        let section = SkillCatalog.promptSection(catalog.skills)
        let userLines = section.components(separatedBy: "\n").filter { $0.contains("source=\"user\"") }
        #expect(userLines.count == SkillCatalog.maximumPromptUserSkills)
        #expect(section.contains("<skills_overflow remaining=\"55\">55 more user skills are available."))
        #expect(section.contains("apelin_skill_list") && section.contains("apelin_skill_read"))

        let userTokens = userLines.reduce(0.0) { $0 + TokenEstimate.tokens(in: $1) + 0.25 }
        #expect(userTokens <= SkillCatalog.maximumPromptUserTokens)
        for line in userLines {
            guard let open = line.range(of: ">"), let close = line.range(of: "</skill>") else {
                Issue.record("malformed skill line: \(line)")
                continue
            }
            let rendered = String(line[open.upperBound ..< close.lowerBound])
            #expect(rendered.count <= SkillCatalog.maximumPromptUserDescriptionLength)
            #expect(rendered.hasSuffix("…"))
        }

        // CJK user skills hit the token budget before the 20-skill count cap.
        let cjkSkills = BuiltInSkills.all + (1 ... 20).map { index in
            SkillDocument(
                name: String(format: "cjk-skill-%02d", index),
                description: String(repeating: "技", count: 180),
                body: "",
                isUserSkill: true,
            )
        }
        let cjkSection = SkillCatalog.promptSection(cjkSkills)
        let cjkLines = cjkSection.components(separatedBy: "\n").filter { $0.contains("source=\"user\"") }
        #expect(cjkLines.count < SkillCatalog.maximumPromptUserSkills)
        let cjkTokens = cjkLines.reduce(0.0) { $0 + TokenEstimate.tokens(in: $1) + 0.25 }
        #expect(cjkTokens <= SkillCatalog.maximumPromptUserTokens)
        #expect(cjkSection.contains("<skills_overflow remaining=\"\(20 - cjkLines.count)\">"))
        #expect(cjkSection.hasSuffix("</available_skills>"))

        // Small user skill sets render identically without an overflow tag.
        let smallSection = SkillCatalog.promptSection(BuiltInSkills.all + [
            SkillDocument(name: "tiny-tip", description: "Short tip.", body: "", isUserSkill: true),
        ])
        #expect(smallSection.contains("<skill name=\"tiny-tip\" source=\"user\">Short tip.</skill>"))
        #expect(!smallSection.contains("<skills_overflow"))
    }

    @Test
    func `SkillPreferences excludes disabled user skills from catalog and prompt and restores on re-enable`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }

        for name in ["alpha-skill", "beta-skill", "gamma-skill"] {
            try writeSkill(home, folder: name, name: name, body: "Body of \(name).")
        }

        let dataRoot = home.dataRoot.url
        let settingsURL = SkillPreferences.fileURL(in: dataRoot)
        #expect(!settingsURL.path.hasPrefix(home.dataRoot.skills.path + "/"))
        #expect(SkillPreferences.disabledNames(in: dataRoot).isEmpty)

        try SkillPreferences.setEnabled(false, name: "beta-skill", in: dataRoot)
        #expect(SkillPreferences.isDisabled("beta-skill", in: dataRoot))
        #expect(!SkillPreferences.isDisabled("alpha-skill", in: dataRoot))

        let enabledOnly = SkillCatalog.load(userDirectory: home.dataRoot.skills)
        #expect(enabledOnly.skills.contains { $0.name == "alpha-skill" })
        #expect(enabledOnly.skills.contains { $0.name == "gamma-skill" })
        #expect(!enabledOnly.skills.contains { $0.name == "beta-skill" })
        #expect(BuiltInSkills.all.allSatisfy { builtIn in enabledOnly.skills.contains { $0.name == builtIn.name } })

        let prompt = SystemPrompt.make(project: home.project, projectRoot: home.projectURL.path, skills: enabledOnly.skills)
        #expect(prompt.contains("alpha-skill") && prompt.contains("gamma-skill") && !prompt.contains("beta-skill"))

        let withDisabled = SkillCatalog.loadMetadata(userDirectory: home.dataRoot.skills, includeDisabled: true)
        #expect(withDisabled.skills.first { $0.name == "beta-skill" }?.isEnabled == false)
        #expect(withDisabled.skills.first { $0.name == "alpha-skill" }?.isEnabled == true)

        let metaListing = SkillCatalog.listing(userDirectory: home.dataRoot.skills, includeBodies: false, includeDisabled: true)
        #expect(metaListing.skills.contains { $0.name == "beta-skill" && $0.body.isEmpty && $0.files.isEmpty })

        try SkillPreferences.setAllEnabled(false, names: ["alpha-skill", "gamma-skill"], in: dataRoot)
        #expect(SkillCatalog.load(userDirectory: home.dataRoot.skills).skills.filter(\.isUserSkill).isEmpty)
        #expect(SkillCatalog.load(userDirectory: home.dataRoot.skills).skills.count == BuiltInSkills.all.count)

        try SkillPreferences.setEnabled(true, name: "beta-skill", in: dataRoot)
        #expect(SkillCatalog.load(userDirectory: home.dataRoot.skills).skills.filter(\.isUserSkill).map(\.name) == ["beta-skill"])

        try SkillPreferences.setAllEnabled(true, names: ["alpha-skill", "gamma-skill"], in: dataRoot)
        #expect(Set(SkillCatalog.load(userDirectory: home.dataRoot.skills).skills.filter(\.isUserSkill).map(\.name)) == ["alpha-skill", "beta-skill", "gamma-skill"])

        // Corrupt settings file must throw on loadState rather than silently swallowing decode errors.
        try Data("{corrupt".utf8).write(to: settingsURL)
        #expect(throws: (any Error).self) {
            _ = try SkillPreferences.loadState(in: dataRoot)
        }
        #expect(SkillPreferences.disabledNames(in: dataRoot).isEmpty)
    }

    @Test
    func `apelin_skill_list supports query, source, limit, offset pagination and compact output`() async throws {
        let h = try ToolHarness(mode: .confirm)
        defer { h.remove() }

        let longDesc = "SpringBoard layout assistant " + String(repeating: "z", count: 300)
        try writeSkill(
            h.home,
            folder: "springboard-helper",
            name: "springboard-helper",
            description: longDesc,
            body: "Full springboard body.",
            files: ["references/guide.md": "Guide text."],
        )
        for index in 1 ... 34 {
            let name = String(format: "extra-tool-%02d", index)
            try writeSkill(h.home, folder: name, name: name, body: "Body \(index).", files: ["notes/info.txt": "info"])
        }
        for index in 1 ... 25 {
            let dir = h.home.dataRoot.skills.appendingPathComponent(String(format: "broken-%02d", index), isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("---\n---\nEmpty.\n".utf8).write(to: dir.appendingPathComponent("SKILL.md"))
        }

        let defaultPage = try await h.json(.skillList)
        #expect(defaultPage["total"] as? Int == BuiltInSkills.all.count + 35)
        #expect(defaultPage["returned"] as? Int == 30)
        #expect(defaultPage["offset"] as? Int == 0)
        #expect(defaultPage["hasMore"] as? Bool == true)
        let defaultSkills = try #require(defaultPage["skills"] as? [[String: Any]])
        #expect(defaultSkills.count == 30)
        #expect(defaultSkills.allSatisfy { $0["files"] == nil })
        let problems = try #require(defaultPage["problems"] as? [[String: Any]])
        #expect(problems.count == 20)
        #expect(defaultPage["omittedProblems"] as? Int == 5)

        let userPage = try await h.json(.skillList, ["source": "user", "limit": 10, "offset": 10])
        #expect(userPage["total"] as? Int == 35)
        #expect(userPage["returned"] as? Int == 10)
        #expect(userPage["offset"] as? Int == 10)
        #expect(userPage["hasMore"] as? Bool == true)
        let userItems = try #require(userPage["skills"] as? [[String: Any]])
        #expect(userItems.allSatisfy { $0["source"] as? String == "user" })

        let builtInPage = try await h.json(.skillList, ["source": "built_in", "limit": 100])
        #expect(builtInPage["total"] as? Int == BuiltInSkills.all.count)
        #expect(builtInPage["hasMore"] as? Bool == false)
        let builtInItems = try #require(builtInPage["skills"] as? [[String: Any]])
        #expect(builtInItems.allSatisfy { $0["source"] as? String == "built_in" })

        let queried = try await h.json(.skillList, ["query": "SPRINGBOARD layout"])
        #expect(queried["total"] as? Int == 1)
        let matched = try #require((queried["skills"] as? [[String: Any]])?.first)
        #expect(matched["name"] as? String == "springboard-helper")
        let renderedDesc = try #require(matched["description"] as? String)
        #expect(renderedDesc.count <= SkillTools.maximumListDescriptionLength && renderedDesc.hasSuffix("…"))

        // apelin_skill_read still reads the full body and lists files on demand.
        let readText = try await h.text(.skillRead, ["name": "springboard-helper"])
        #expect(readText.contains("Full springboard body.") && readText.contains("references/guide.md"))

        // Missing skill error stays concise when many skills are installed.
        do {
            _ = try await h.run(.skillRead, ["name": "does-not-exist"])
            Issue.record("expected missing skill error")
        } catch let error as ToolArgumentError {
            #expect(error.message.contains("apelin_skill_list"))
            #expect(!error.message.contains("extra-tool-20"))
        }

        // AgentSession coalesces > 3 skill diagnostics into 3 events + summary.
        let sampleProblems = (1 ... 10).map { SkillProblem(path: "/p/\($0)", location: "s\($0)", message: "description is required") }
        let coalesced = AgentSession.skillProblemMessages(from: sampleProblems)
        #expect(coalesced.count == 4)
        #expect(coalesced[3].contains("and 7 more skill problems; check Settings ▸ Skills"))
    }

    @Test
    func `SkillCatalog cache invalidates immediately on add, modify, remove, and disable`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }

        let largeV1 = "alpha-body-v1\n" + String(repeating: "x", count: 16 * 1024)
        try writeSkill(home, folder: "alpha", name: "alpha", description: "Alpha v1.", body: largeV1)

        let first = SkillCatalog.loadMetadata(userDirectory: home.dataRoot.skills)
        let second = SkillCatalog.loadMetadata(userDirectory: home.dataRoot.skills)
        #expect(first.skills == second.skills)
        #expect(first.skills.first { $0.name == "alpha" }?.description == "Alpha v1.")
        #expect(first.skills.first { $0.name == "alpha" }?.body == "")
        let reader = SkillReader(userDirectory: home.dataRoot.skills)
        #expect(try reader.read(["name": "alpha"]).contains("alpha-body-v1"))

        // Modify existing SKILL.md (both description and body).
        try writeSkill(home, folder: "alpha", name: "alpha", description: "Alpha v2.", body: "alpha-body-v2")
        let modified = SkillCatalog.loadMetadata(userDirectory: home.dataRoot.skills)
        #expect(modified.skills.first { $0.name == "alpha" }?.description == "Alpha v2.")
        #expect(try reader.read(["name": "alpha"]).contains("alpha-body-v2"))

        // Add new skill.
        try writeSkill(home, folder: "beta", name: "beta", description: "Beta skill.", body: "beta-body")
        let added = SkillCatalog.loadMetadata(userDirectory: home.dataRoot.skills)
        #expect(added.skills.contains { $0.name == "beta" })

        // Disable via SkillPreferences.
        try SkillPreferences.setEnabled(false, name: "beta", in: home.dataRoot.url)
        let disabled = SkillCatalog.loadMetadata(userDirectory: home.dataRoot.skills)
        #expect(!disabled.skills.contains { $0.name == "beta" })

        // Re-enable via SkillPreferences.
        try SkillPreferences.setEnabled(true, name: "beta", in: home.dataRoot.url)
        let reenabled = SkillCatalog.loadMetadata(userDirectory: home.dataRoot.skills)
        #expect(reenabled.skills.contains { $0.name == "beta" })

        // Remove skill directory.
        try FileManager.default.removeItem(at: home.dataRoot.skills.appendingPathComponent("alpha"))
        let removed = SkillCatalog.loadMetadata(userDirectory: home.dataRoot.skills)
        #expect(!removed.skills.contains { $0.name == "alpha" })

        // SkillManifest.readHeader safely handles a multi-byte UTF-8 sequence split at maxBytes.
        let cjkFile = home.home.appendingPathComponent("cjk-header.md")
        try "---\nname: cjk\ndescription: 中文测试技能描述\n---\n正文内容。\n".write(to: cjkFile, atomically: true, encoding: .utf8)
        for limit in [25, 26, 27, 28, 29, 30] {
            let prefix = try #require(SkillManifest.readHeader(at: cjkFile, maxBytes: limit))
            #expect(prefix.hasPrefix("---\nname: cjk"))
        }
    }
}
