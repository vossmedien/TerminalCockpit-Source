import CodexAPI
import CodexAppServerProtocol
import Foundation

enum AppServerThreadRecordMapper {
    static func record(
        _ thread: ThreadRecord,
        archived: Bool,
        status: CodexSessionStatus,
    ) -> CodexSessionRecord {
        CodexSessionRecord(
            threadID: thread.id,
            workingDirectory: thread.cwd,
            name: thread.name,
            preview: thread.preview,
            status: status,
            modelProvider: thread.modelProvider,
            model: thread.model,
            reasoningEffort: thread.reasoningEffort,
            branch: thread.gitInfo?.branch,
            createdAt: Date(timeIntervalSince1970: TimeInterval(thread.createdAt)),
            updatedAt: Date(timeIntervalSince1970: TimeInterval(thread.recencyAt ?? thread.updatedAt)),
            archived: archived,
            sessionID: thread.sessionId,
            forkedFromThreadID: thread.forkedFromId,
            parentThreadID: thread.parentThreadId,
            source: source(thread.source),
        )
    }

    static func source(_ value: JSONValue) -> CodexThreadOrigin {
        if let source = value.stringValue {
            return simpleSource(source)
        }
        guard let fields = value.objectValue else { return .unknown }
        if let custom = fields["custom"]?.stringValue {
            return .custom(custom)
        }
        guard let subAgent = fields["subAgent"] else { return .unknown }
        return .subAgent(subAgentKind(subAgent))
    }

    private static func simpleSource(_ value: String) -> CodexThreadOrigin {
        switch value {
        case "cli": .cli
        case "vscode": .vscode
        case "exec": .exec
        case "appServer": .appServer
        default: .unknown
        }
    }

    private static func subAgentKind(_ value: JSONValue) -> CodexThreadOrigin.SubAgentKind {
        if let source = value.stringValue {
            return switch source {
            case "review": .review
            case "compact": .compact
            case "memory_consolidation": .memoryConsolidation
            default: .other(source)
            }
        }
        guard let fields = value.objectValue else { return .unknown }
        if fields["thread_spawn"] != nil {
            return .threadSpawn
        }
        if let other = fields["other"]?.stringValue {
            return .other(other)
        }
        return .unknown
    }
}
