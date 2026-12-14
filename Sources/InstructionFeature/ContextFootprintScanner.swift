import Foundation

/// Measures what Codex and Claude Code load into every session of an account. Reads only.
public enum ContextFootprintScanner {
    /// `home` is the HOME the account's Codex runs with: the user's home for the connected local
    /// login, else (nil) its CodexHome.
    public static func codex(accountName: String, codexHome: URL, home: URL? = nil) -> ContextFootprintReport {
        let config = (try? String(contentsOf: codexHome.appendingPathComponent("config.toml"), encoding: .utf8)) ?? ""
        var items = ["AGENTS.md", "AGENTS.override.md"].compactMap {
            instructions(codexHome.appendingPathComponent($0))
        }
        // Codex reads skills from CODEX_HOME/skills and from HOME/.agents/skills; the Cockpit runs
        // isolated accounts with HOME = CodexHome, where sync-core-skills.sh links the core skills.
        items += skills(in: [
            codexHome.appendingPathComponent("skills"), (home ?? codexHome).appendingPathComponent(".agents/skills"),
        ])
        let cache = codexHome.appendingPathComponent("plugins/cache")
        for plugin in enabledCodexPlugins(config) {
            let parts = plugin.split(separator: "@", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { continue }
            let folder = newest(in: cache.appendingPathComponent(parts[1]).appendingPathComponent(parts[0]))
            items.append(pluginItem(name: plugin, folder: folder))
        }
        items += codexMCPServers(config).map { ContextFootprintItem(
            kind: .mcpServer, name: $0, path: nil, alwaysLoadedBytes: 0, totalBytes: 0,
        ) }
        return ContextFootprintReport(accountName: accountName, provider: "Codex", items: items)
    }

    /// `configuration` is the account's Claude folder (`~/.claude` for the local login); MCP
    /// servers live in `.claude.json` next to it for the local login and inside it otherwise.
    public static func claude(accountName: String, configuration: URL, isLocal: Bool) -> ContextFootprintReport {
        var items = [instructions(configuration.appendingPathComponent("CLAUDE.md"))].compactMap(\.self)
        items += markdownFiles(in: configuration.appendingPathComponent("rules")).compactMap(instructions)
        items += skills(in: [configuration.appendingPathComponent("skills")])
        for (name, folder) in enabledClaudePlugins(configuration) {
            items.append(pluginItem(name: name, folder: folder))
        }
        let state = isLocal
            ? configuration.deletingLastPathComponent().appendingPathComponent(".claude.json")
            : configuration.appendingPathComponent(".claude.json")
        items += jsonKeys(state, "mcpServers").map { ContextFootprintItem(
            kind: .mcpServer, name: $0, path: nil, alwaysLoadedBytes: 0, totalBytes: 0,
        ) }
        return ContextFootprintReport(accountName: accountName, provider: "Claude", items: items)
    }

    static func instructions(_ file: URL) -> ContextFootprintItem? {
        guard let size = fileSize(file), size > 0 else { return nil }
        return .init(
            kind: .instructions,
            name: file.lastPathComponent,
            path: file.path,
            alwaysLoadedBytes: size,
            totalBytes: size,
        )
    }

    /// Skill folders are usually symlinks, which the enumerator does not enter: each entry is
    /// resolved first, and a skill reached through several folders or links counts once.
    static func skills(in folders: [URL]) -> [ContextFootprintItem] {
        var seen = Set<String>()
        var result: [ContextFootprintItem] = []
        for folder in folders {
            let entries = (try? FileManager.default.contentsOfDirectory(
                at: folder.resolvingSymlinksInPath(), includingPropertiesForKeys: nil,
            )) ?? []
            for entry in entries.sorted(by: { $0.path < $1.path }) {
                let skillFiles = markdownFiles(in: entry.resolvingSymlinksInPath())
                    .filter { $0.lastPathComponent == "SKILL.md" }
                for file in skillFiles where seen.insert(file.resolvingSymlinksInPath().path).inserted {
                    result.append(ContextFootprintItem(
                        kind: .skill, name: file.deletingLastPathComponent().lastPathComponent, path: file.path,
                        alwaysLoadedBytes: frontmatterBytes(file), totalBytes: fileSize(file) ?? 0,
                    ))
                }
            }
        }
        return result
    }

    /// A plugin's skills, commands and agents announce themselves with their descriptions.
    static func pluginItem(name: String, folder: URL?) -> ContextFootprintItem {
        let files = folder.map(markdownFiles(in:)) ?? []
        let announced = files.filter { file in
            file.lastPathComponent == "SKILL.md" || ["commands", "agents"]
                .contains(file.deletingLastPathComponent().lastPathComponent)
        }
        return .init(
            kind: .plugin, name: name, path: folder?.path,
            alwaysLoadedBytes: announced.reduce(0) { $0 + frontmatterBytes($1) },
            totalBytes: files.reduce(0) { $0 + (fileSize($1) ?? 0) }, parts: announced.count,
        )
    }

    /// `[plugins."name@marketplace"]` sections with `enabled = true`.
    static func enabledCodexPlugins(_ config: String) -> [String] {
        var result: [String] = []
        var current: String?
        for line in config.split(whereSeparator: \.isNewline).map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if line.hasPrefix("[") {
                current = line.hasPrefix("[plugins.\"") ? String(line.dropFirst(10).prefix { $0 != "\"" }) : nil
            } else if let name = current, line.replacingOccurrences(of: " ", with: "") == "enabled=true" {
                result.append(name)
            }
        }
        return result
    }

    static func codexMCPServers(_ config: String) -> [String] {
        config.split(whereSeparator: \.isNewline).compactMap { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            guard text.hasPrefix("[mcp_servers."), text.hasSuffix("]") else { return nil }
            let name = text.dropFirst(13).dropLast().trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            return name.contains(".") ? nil : name
        }
    }

    static func enabledClaudePlugins(_ configuration: URL) -> [(String, URL?)] {
        let settings = jsonObject(configuration.appendingPathComponent("settings.json"))
        let enabled = (settings?["enabledPlugins"] as? [String: Any] ?? [:]).filter { $0.value as? Bool == true }.keys
        let installed = jsonObject(configuration.appendingPathComponent("plugins/installed_plugins.json"))?["plugins"]
            as? [String: [[String: Any]]] ?? [:]
        return enabled.sorted().map { name in
            (name, (installed[name]?.first?["installPath"] as? String).map { URL(fileURLWithPath: $0) })
        }
    }

    /// The YAML header between the leading `---` lines: name and description.
    static func frontmatterBytes(_ file: URL) -> Int {
        guard let text = try? String(contentsOf: file, encoding: .utf8), text.hasPrefix("---") else { return 0 }
        let body = text.dropFirst(3)
        return body.range(of: "\n---").map { body[..<$0.lowerBound].utf8.count } ?? 0
    }

    static func markdownFiles(in folder: URL) -> [URL] {
        let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        var result: [URL] = []
        while let file = files?.nextObject() as? URL, result.count < 2000 {
            if file.pathExtension == "md" {
                result.append(file)
            }
        }
        return result.sorted { $0.path < $1.path }
    }

    static func newest(in folder: URL) -> URL? {
        let versions = (try? FileManager.default.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey],
        )) ?? []
        return versions.max { lhs, rhs in
            let date = { (url: URL) in
                (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    ?? .distantPast
            }
            return date(lhs) < date(rhs)
        } ?? (FileManager.default.fileExists(atPath: folder.path) ? folder : nil)
    }

    static func fileSize(_ file: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int
    }

    /// Only the keys: server entries can hold credentials, which the report never reads out.
    static func jsonKeys(_ file: URL, _ key: String) -> [String] {
        (jsonObject(file)?[key] as? [String: Any])?.keys.sorted() ?? []
    }

    static func jsonObject(_ file: URL) -> [String: Any]? {
        (try? Data(contentsOf: file)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
}
