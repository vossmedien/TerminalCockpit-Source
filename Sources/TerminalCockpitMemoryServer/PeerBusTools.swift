import CockpitInboxFeature
import CoreDomain
import Foundation

/// TC#295: Direct Agent-to-Agent peer bus over MCP (`cockpit_peer`).
/// Shares `ExternalPeerBus/{peers,messages,cursors}` with `~/.local/bin/agent-bus` so Claude,
/// Codex (including `workspace-write` sandboxes), OpenCode and Antigravity exchange peer updates
/// without a daemon or open port.
extension DelegationMCPServer {
    func peerBusResult(_ arguments: [String: Any]) throws -> [String: Any] {
        guard let action = nonEmpty(arguments["action"]) else { throw DelegationToolError.missing("action") }
        let bus = ExternalPeerBus(directory: peerBusDirectory)
        switch action {
        case "register":
            return try peerRegister(arguments, bus: bus)
        case "peers":
            return try peerList(bus: bus)
        case "send":
            return try peerSend(arguments, bus: bus)
        case "inbox":
            return try peerInbox(arguments, bus: bus)
        case "ack":
            return try peerAck(arguments, bus: bus)
        default:
            throw DelegationToolError.invalid("action")
        }
    }

    private var peerBusDirectory: URL {
        inbox.directory.deletingLastPathComponent()
            .appending(path: "ExternalPeerBus", directoryHint: .isDirectory)
    }

    /// Managed tiles are locked to their own tile-bound peer identity so no sandboxed worker can
    /// spoof another peer's `from` or advance/read another peer's inbox cursor.
    private func verifiedOwnPeerID(_ requested: String?, field: String) throws -> String {
        if let bound = sessionID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !bound.isEmpty {
            if let requested, requested.lowercased() != bound {
                throw DelegationToolError.invalid(field)
            }
            return bound
        }
        guard let requested else { throw DelegationToolError.missing(field) }
        return requested
    }

    private func peerRegister(_ arguments: [String: Any], bus: ExternalPeerBus) throws -> [String: Any] {
        let id = try verifiedOwnPeerID(nonEmpty(arguments["id"]), field: "id")
        let role = nonEmpty(arguments["role"]) ?? "worker"
        let provider = nonEmpty(arguments["provider"]) ?? detectedPeerProvider()
        let scope = nonEmpty(arguments["scope"]) ?? ""
        let cwd = nonEmpty(arguments["cwd"]) ?? FileManager.default.currentDirectoryPath
        let peer = try bus.register(id: id, role: role, provider: provider, scope: scope, cwd: cwd)
        var result = MCPStdio.text("Peer registriert: \(peer.id) (\(peer.provider)/\(peer.role)).")
        result["structuredContent"] = ["peer": peerDict(peer)]
        return result
    }

    private func peerList(bus: ExternalPeerBus) throws -> [String: Any] {
        let peers = try bus.peers()
        let lines = peers.map {
            "\($0.id) [\($0.provider)/\($0.role)] \($0.alive == true ? "aktiv" : "inaktiv") \($0.scope)"
        }
        let text = lines.isEmpty ? "Keine Peers registriert." : lines.joined(separator: "\n")
        var result = MCPStdio.text(text)
        result["structuredContent"] = ["peers": peers.map(peerDict)]
        return result
    }

    private func peerSend(_ arguments: [String: Any], bus: ExternalPeerBus) throws -> [String: Any] {
        let sender = try verifiedOwnPeerID(nonEmpty(arguments["from"]), field: "from")
        guard let recipient = nonEmpty(arguments["to"]) else { throw DelegationToolError.missing("to") }
        guard let body = nonEmpty(arguments["body"]) else { throw DelegationToolError.missing("body") }
        let topic = nonEmpty(arguments["topic"]) ?? ""
        let message = try bus.send(from: sender, to: recipient, topic: topic, body: body)
        var result = MCPStdio.text("Peer-Nachricht \(message.id) an \(message.to) gesendet.")
        result["structuredContent"] = ["message": messageDict(message)]
        return result
    }

    private func peerInbox(_ arguments: [String: Any], bus: ExternalPeerBus) throws -> [String: Any] {
        let recipient = try verifiedOwnPeerID(nonEmpty(arguments["id"]) ?? nonEmpty(arguments["to"]), field: "id")
        let unread = (arguments["unread"] as? Bool) ?? true
        let markRead = (arguments["mark_read"] as? Bool) ?? false
        let limit = min(max((arguments["limit"] as? Int) ?? 20, 1), 100)
        let messages = try bus.inbox(for: recipient, unread: unread, markRead: markRead, limit: limit)
        let text: String
        if messages.isEmpty {
            text = "Keine \(unread ? "ungelesenen " : "")Peer-Nachrichten für \(recipient)."
        } else {
            let rendered = messages.map { msg in
                let topic = msg.topic.isEmpty ? "" : " [\(msg.topic)]"
                let header = "[\(msg.id)] \(msg.from) -> \(msg.to)\(topic)"
                return header + "\n" + CockpitRelayFence.wrap(msg.body, source: .peer, seed: msg.id)
            }
            text = ([CockpitRelayFence.shortRule] + rendered).joined(separator: "\n")
        }
        var result = MCPStdio.text(text)
        result["structuredContent"] = ["for": recipient, "messages": messages.map(messageDict)]
        return result
    }

    private func peerAck(_ arguments: [String: Any], bus: ExternalPeerBus) throws -> [String: Any] {
        let recipient = try verifiedOwnPeerID(nonEmpty(arguments["id"]), field: "id")
        guard let lastID = nonEmpty(arguments["last_id"]) else { throw DelegationToolError.missing("last_id") }
        try bus.acknowledge(for: recipient, lastID: lastID)
        var result = MCPStdio.text("Peer-Cursor für \(recipient) auf \(lastID) gesetzt.")
        result["structuredContent"] = ["for": recipient, "last_id": lastID]
        return result
    }

    private func detectedPeerProvider() -> String {
        let env = ProcessInfo.processInfo.environment
        if env["CLAUDECODE"] != nil || env["CLAUDE_CONFIG_DIR"] != nil {
            return "claude"
        }
        if env["CODEX_HOME"] != nil || env["CODEX_THREAD_ID"] != nil {
            return "codex"
        }
        if env["OPENCODE_CONFIG_CONTENT"] != nil || env["OPENCODE_GOAL_STATE_PATH"] != nil {
            return "opencode"
        }
        if env["ANTIGRAVITY_HOME"] != nil || env["AGY_SESSION_ID"] != nil {
            return "agy"
        }
        return "unknown"
    }

    private func peerDict(_ peer: ExternalPeerBus.Peer) -> [String: Any] {
        [
            "id": peer.id, "provider": peer.provider, "role": peer.role, "scope": peer.scope,
            "cwd": peer.cwd, "pid": peer.pid, "updated_at": peer.updatedAt, "alive": peer.alive ?? false,
        ]
    }

    private func messageDict(_ message: ExternalPeerBus.Message) -> [String: Any] {
        [
            "id": message.id, "ts": message.ts, "from": message.from, "to": message.to,
            "topic": message.topic, "body": message.body,
        ]
    }
}

enum PeerBusToolDefinitions {
    static let name = "cockpit_peer"

    static var tool: [String: Any] {
        [
            "name": name,
            "description": "Direkter Agent-to-Agent-Bus über alle Provider (Claude/Codex/OpenCode/AGY; "
                + "kompatibel mit agent-bus, auch in Sandbox): register|peers|send|inbox|ack.",
            "inputSchema": DelegationToolDefinitions.schema(properties: [
                "action": ["type": "string", "enum": ["register", "peers", "send", "inbox", "ack"]],
                "id": ["type": "string"],
                "role": ["type": "string"],
                "provider": ["type": "string"],
                "scope": ["type": "string"],
                "cwd": ["type": "string"],
                "from": ["type": "string"],
                "to": ["type": "string"],
                "topic": ["type": "string"],
                "body": ["type": "string"],
                "unread": ["type": "boolean"],
                "mark_read": ["type": "boolean"],
                "limit": ["type": "integer"],
                "last_id": ["type": "string"],
            ], required: ["action"]),
        ]
    }
}
