import CoreDomain
import Foundation

/// Encodes the orchestration document from parts and re-encodes only the parts that changed since
/// the previous save: one fragment per field, one per task, work package, decision, chat message,
/// call, campaign and dictionary entry. The document stays byte for byte what `JSONEncoder` with
/// sorted keys writes, so the stored format, older builds and the load path are unchanged.
///
/// Measured on build 1909 (13.11.2026): a 2.09 MB document saved four times in 90 s, each save
/// encoding all of it. A typical save changes one task and the journal tail.
///
/// Not thread-safe; the persistence actor owns one instance.
final class OrchestrationPayloadEncoder {
    /// `OrchestrationState`'s stored properties. A new property falls back to encoding the whole
    /// state until it is assembled here too, so nothing is ever dropped.
    static let fieldNames: Set = [
        "revision", "settings", "tasks", "workPackages", "journal", "tokensUsed", "orchestratorThreadUsage",
        "chat", "calls", "orchestratorThreadBreakdown", "projectLeadCampaigns", "archivedWorkPackages",
    ]

    private struct Fragment {
        let value: Any
        let data: Data
    }

    private let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private var wholes: [String: Fragment] = [:]
    private var members: [String: [AnyHashable: Fragment]] = [:]
    /// Fragments encoded by the last call, for tests.
    private(set) var encodedFragments = 0

    func encode(_ state: OrchestrationState) throws -> Data {
        encodedFragments = 0
        let labels = Set(Mirror(reflecting: state).children.compactMap(\.label))
        guard labels == Self.fieldNames else {
            return try encoder.encode(state)
        }
        var fields: [(String, Data)] = try [
            ("revision", whole(state.revision, "revision")),
            ("settings", whole(state.settings, "settings")),
            ("tasks", array(state.tasks, "tasks")),
            ("workPackages", array(state.workPackages, "workPackages")),
            ("journal", array(state.journal, "journal")),
            ("orchestratorThreadUsage", object(state.orchestratorThreadUsage, "orchestratorThreadUsage")),
        ]
        if let tokens = state.tokensUsed {
            try fields.append(("tokensUsed", whole(tokens, "tokensUsed")))
        }
        if let chat = state.chat {
            try fields.append(("chat", array(chat, "chat")))
        }
        if let calls = state.calls {
            try fields.append(("calls", array(calls, "calls")))
        }
        if let breakdown = state.orchestratorThreadBreakdown {
            try fields.append(("orchestratorThreadBreakdown", object(breakdown, "orchestratorThreadBreakdown")))
        }
        if let campaigns = state.projectLeadCampaigns {
            try fields.append(("projectLeadCampaigns", array(campaigns, "projectLeadCampaigns")))
        }
        if let archived = state.archivedWorkPackages {
            try fields.append(("archivedWorkPackages", array(archived, "archivedWorkPackages")))
        }
        let entries = fields.sorted { $0.0 < $1.0 }.map { member(key($0.0), $0.1) }
        return joined(entries, open: "{", close: "}")
    }

    private func whole<Value: Encodable & Equatable>(_ value: Value, _ name: String) throws -> Data {
        if let cached = wholes[name], cached.value as? Value == value {
            return cached.data
        }
        let data = try encoder.encode(value)
        encodedFragments += 1
        wholes[name] = Fragment(value: value, data: data)
        return data
    }

    private func array(
        _ values: [some Encodable & Equatable & Identifiable], _ name: String,
    ) throws -> Data {
        let previous = members[name] ?? [:]
        var current: [AnyHashable: Fragment] = [:]
        let parts = try values.map { element in
            let id = AnyHashable(element.id)
            let fragment = try fragment(element, cached: previous[id])
            current[id] = fragment
            return fragment.data
        }
        members[name] = current
        return joined(parts, open: "[", close: "]")
    }

    private func object(_ values: [String: some Encodable & Equatable], _ name: String) throws -> Data {
        let previous = members[name] ?? [:]
        var current: [AnyHashable: Fragment] = [:]
        let parts = try values.sorted { $0.key < $1.key }.map { entry in
            let fragment = try fragment(entry.value, cached: previous[entry.key])
            current[entry.key] = fragment
            return member(key(entry.key), fragment.data)
        }
        members[name] = current
        return joined(parts, open: "{", close: "}")
    }

    private func fragment<Value: Encodable & Equatable>(_ value: Value, cached: Fragment?) throws -> Fragment {
        if let cached, cached.value as? Value == value {
            return cached
        }
        encodedFragments += 1
        return try Fragment(value: value, data: encoder.encode(value))
    }

    private func key(_ name: String) -> Data {
        (try? encoder.encode(name)) ?? Data("\"\(name)\"".utf8)
    }

    private func member(_ key: Data, _ value: Data) -> Data {
        var data = key
        data.append(UInt8(ascii: ":"))
        data.append(value)
        return data
    }

    private func joined(_ parts: [Data], open: Character, close: Character) -> Data {
        var data = Data(capacity: parts.reduce(2) { $0 + $1.count + 1 })
        data.append(contentsOf: String(open).utf8)
        for (index, part) in parts.enumerated() {
            if index > 0 {
                data.append(UInt8(ascii: ","))
            }
            data.append(part)
        }
        data.append(contentsOf: String(close).utf8)
        return data
    }
}
