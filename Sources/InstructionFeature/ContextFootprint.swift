import Foundation

/// Something a provider puts into every session's context before any work starts.
public struct ContextFootprintItem: Equatable, Sendable, Identifiable {
    public enum Kind: String, Sendable {
        case instructions, skill, plugin, mcpServer
    }

    public let kind: Kind
    public let name: String
    public let path: String?
    /// What enters every session: whole instruction files, skill and command descriptions.
    public let alwaysLoadedBytes: Int
    public let totalBytes: Int
    /// Skills, commands and agents a plugin brings.
    public let parts: Int

    public var id: String {
        "\(kind.rawValue):\(path ?? name)"
    }

    /// A rough estimate (four bytes per token), not a tokenizer count.
    public var estimatedTokens: Int {
        (alwaysLoadedBytes + 3) / 4
    }

    public init(kind: Kind, name: String, path: String?, alwaysLoadedBytes: Int, totalBytes: Int, parts: Int = 0) {
        self.kind = kind
        self.name = name
        self.path = path
        self.alwaysLoadedBytes = alwaysLoadedBytes
        self.totalBytes = totalBytes
        self.parts = parts
    }
}

/// One account's global instructions, skills, plugins and MCP servers by size, with proposals
/// where to cut. The report only reads; it never changes a file.
public struct ContextFootprintReport: Equatable, Sendable, Identifiable {
    public let accountName: String
    public let provider: String
    public let items: [ContextFootprintItem]
    public let suggestions: [String]

    public var id: String {
        "\(provider):\(accountName)"
    }

    public var estimatedTokens: Int {
        items.reduce(0) { $0 + $1.estimatedTokens }
    }

    public init(accountName: String, provider: String, items: [ContextFootprintItem]) {
        self.accountName = accountName
        self.provider = provider
        self.items = items.sorted { $0.alwaysLoadedBytes > $1.alwaysLoadedBytes }
        suggestions = ContextFootprintAdvice.suggestions(for: self.items)
    }
}

enum ContextFootprintAdvice {
    static let instructionLimit = 8000
    static let skillDescriptionLimit = 600
    static let pluginLimit = 2000
    static let mcpServerLimit = 4

    static func suggestions(for items: [ContextFootprintItem]) -> [String] {
        var result: [String] = []
        for item in items {
            switch item.kind {
            case .instructions where item.alwaysLoadedBytes > instructionLimit:
                result.append(
                    "„\(item.name)“ belegt ca. \(item.estimatedTokens) Tokens in jeder Session: auf die Kernregeln "
                        + "kürzen und Details in Dateien auslagern, die nur bei Bedarf gelesen werden.",
                )
            case .skill where item.alwaysLoadedBytes > skillDescriptionLimit:
                result.append(
                    "Die Beschreibung des Skills „\(item.name)“ ist lang (ca. \(item.estimatedTokens) Tokens): "
                        + "auf einen Satz zum Auslöser kürzen.",
                )
            case .plugin where item.alwaysLoadedBytes > pluginLimit || item.parts >= 8:
                result.append(
                    "Das Plugin „\(item.name)“ bringt \(item.parts) Skills, Befehle oder Agenten mit "
                        + "(ca. \(item.estimatedTokens) Tokens): deaktivieren, wenn es in diesem Account selten "
                        + "gebraucht wird.",
                )
            default:
                break
            }
        }
        let servers = items.filter { $0.kind == .mcpServer }
        if servers.count >= mcpServerLimit {
            result.append(
                "\(servers.count) MCP-Server sind aktiv; ihre Werkzeugbeschreibungen belegen Kontext in jeder "
                    + "Session: nur die benötigten aktivieren.",
            )
        }
        return result
    }
}
