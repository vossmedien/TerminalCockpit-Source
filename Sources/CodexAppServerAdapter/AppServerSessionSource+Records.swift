import CodexAPI
import CodexAppServerProtocol
import Foundation

extension AppServerSessionSource {
    func map(_ thread: ThreadRecord, archived: Bool) -> CodexSessionRecord {
        AppServerThreadRecordMapper.record(
            thread,
            archived: archived,
            status: status(thread.status),
        )
    }

    func status(_ value: JSONValue) -> CodexSessionStatus {
        guard case let .object(fields) = value,
              case let .string(type) = fields["type"]
        else { return .unknown }
        if type == "active", case let .array(flags) = fields["activeFlags"] {
            let names = flags.compactMap { flag -> String? in
                guard case let .string(name) = flag else { return nil }
                return name
            }
            if names.contains("waitingOnApproval") {
                return .waitingOnApproval
            }
            if names.contains("waitingOnUserInput") {
                return .waitingOnUserInput
            }
        }
        return CodexSessionStatus(rawValue: type) ?? .unknown
    }

    func createdSession(
        _ result: ThreadOperationResult, nativeCoordinationStartup: CodexNativeCoordinationStartup? = nil,
    ) -> CodexCreatedSession {
        CodexCreatedSession(
            threadID: result.thread.id,
            name: result.thread.name,
            workingDirectory: URL(fileURLWithPath: result.cwd, isDirectory: true),
            model: result.model,
            instructionSources: result.instructionSources,
            nativeCoordinationStartup: nativeCoordinationStartup,
        )
    }
}
