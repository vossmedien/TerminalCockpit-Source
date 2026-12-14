import CoreDomain
import Foundation

/// A Codex session's plan, mirrored from its rollout: the last `update_plan` call is the plan
/// (29.09.: each call carries the whole list). In code mode (Codex 0.162.1) the call is JavaScript in an
/// `exec` tool call (`CodexCodeModePlan`). Read incrementally, so a long rollout is read once.
public actor CodexPlanReader {
    public static let shared = CodexPlanReader()

    private struct Progress {
        var rollout: URL
        var offset: UInt64 = 0
        var remainder = Data()
        var plan: SessionChecklist?
    }

    private var progress: [String: Progress] = [:]

    public init() {}

    public func plan(threadID: String, codexHome: URL, provider: RuntimeProviderID) -> SessionChecklist? {
        guard var state = progress[threadID]
            ?? SessionTokenLedger.findRollout(threadID: threadID, codexHome: codexHome).map({ Progress(rollout: $0) }),
            let handle = try? FileHandle(forReadingFrom: state.rollout)
        else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        if size < state.offset {
            state = Progress(rollout: state.rollout)
        }
        try? handle.seek(toOffset: state.offset)
        let data = state.remainder + ((try? handle.readToEnd()) ?? Data())
        let complete = data.lastIndex(of: UInt8(ascii: "\n")).map { data.index(after: $0) } ?? data.startIndex
        if let latest = Self.lastPlan(in: data[data.startIndex ..< complete], provider: provider) {
            state.plan = latest
        }
        state.remainder = Data(data[complete...])
        state.offset = size
        progress[threadID] = state
        return state.plan
    }

    private struct Line: Decodable {
        struct Payload: Decodable {
            let type: String?
            let name: String?
            let arguments: String?
            let input: String?
        }

        let timestamp: String?
        let payload: Payload?
    }

    private struct Arguments: Decodable {
        struct Step: Decodable {
            let step: String
            let status: String?
        }

        let plan: [Step]
    }

    static func lastPlan(in data: Data, provider: RuntimeProviderID) -> SessionChecklist? {
        let marker = Data("update_plan".utf8)
        let decoder = JSONDecoder()
        for line in data.split(separator: UInt8(ascii: "\n")).reversed() where line.range(of: marker) != nil {
            guard let entry = try? decoder.decode(Line.self, from: Data(line)),
                  let steps = steps(of: entry.payload, decoder: decoder)
            else { continue }
            let items = steps.enumerated().map { index, step in
                SessionChecklist.Item(id: "\(index + 1)", title: step.step, state: state(step.status))
            }
            let date = entry.timestamp.flatMap { try? Date(
                $0,
                strategy: .iso8601.year().month().day()
                    .time(includingFractionalSeconds: true),
            ) } ?? Date()
            return SessionChecklist(provider: provider, items: items, changedAt: date)
        }
        return nil
    }

    /// The steps of a direct `update_plan` call or of the last one in a code-mode `exec` call.
    private static func steps(of payload: Line.Payload?, decoder: JSONDecoder) -> [(step: String, status: String?)]? {
        switch (payload?.type, payload?.name) {
        case ("function_call", "update_plan"):
            payload?.arguments
                .flatMap { try? decoder.decode(Arguments.self, from: Data($0.utf8)) }
                .map { $0.plan.map { ($0.step, $0.status) } }
        case ("custom_tool_call", "exec"):
            payload?.input.flatMap(CodexCodeModePlan.lastSteps(in:))
        default:
            nil
        }
    }

    private static func state(_ status: String?) -> SessionChecklist.State {
        switch status {
        case "in_progress": .active
        case "completed": .done
        default: .pending
        }
    }
}
