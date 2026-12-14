import CodexAPI
import CodexAppServerAdapter
import CodexRuntime
import Foundation

struct M41ProbeContext {
    let executable: URL
    let globalHome: URL
    let profileAHome: URL
    let profileBHome: URL
    let temporaryRoot: URL
    let profileA: CodexRuntimeProfile
    let profileB: CodexRuntimeProfile
}

struct M41IsolationResult {
    let statusA: CodexAccountStatus
    let statusB: CodexAccountStatus
    let threadA: String
    let threadB: String
    let listedA: Set<String>
    let listedB: Set<String>
    let rejectedByA: Bool
    let rejectedByB: Bool
    let cleanupSucceeded: Bool
}

enum M41ProbeSupport {
    static func runtimeProfile(
        home: URL,
        sqlite: URL? = nil,
        logs: URL,
    ) -> CodexRuntimeProfile {
        CodexRuntimeProfile(
            homeDirectory: home,
            sqliteDirectory: sqlite ?? home,
            logDirectory: logs,
        )
    }

    static func allThreadIDs(_ source: AppServerSessionSource) async throws -> Set<String> {
        let page = try await source.listSessions(cursor: nil, archived: false, limit: 100)
        return Set(page.sessions.map(\.threadID))
    }

    static func archive(_ threadID: String, in source: AppServerSessionSource) async -> Bool {
        do {
            try await source.archiveSession(threadID: threadID)
            return true
        } catch { return false }
    }

    static func rejectsRename(_ threadID: String, in source: AppServerSessionSource) async -> Bool {
        do {
            try await source.renameSession(threadID: threadID, name: "M4.1 foreign mutation must fail")
            return false
        } catch { return true }
    }

    static func signedIn(_ status: CodexAccountStatus) -> Bool {
        if case .signedIn = status {
            return true
        }
        return false
    }

    static func distinctIdentities(_ first: CodexAccountStatus, _ second: CodexAccountStatus) -> Bool {
        guard case let .signedIn(firstIdentity) = first,
              case let .signedIn(secondIdentity) = second,
              let firstEmail = firstIdentity.email,
              let secondEmail = secondIdentity.email
        else { return false }
        return firstEmail.caseInsensitiveCompare(secondEmail) != .orderedSame
    }

    static func requiresRelogin(_ status: CodexAccountStatus) -> Bool {
        if case .reauthenticationRequired = status {
            return true
        }
        return false
    }

    static func reloginMessage(_ status: CodexAccountStatus) -> String {
        guard case let .reauthenticationRequired(message) = status else { return "" }
        return message
    }

    static func privateDirectory(_ url: URL) -> Bool {
        permissions(url) == 0o700
    }

    static func privateRegularAuth(in home: URL) -> Bool {
        let auth = home.appending(path: "auth.json")
        return permissions(auth) == 0o600
            && (try? FileManager.default.destinationOfSymbolicLink(atPath: auth.path)) == nil
    }

    static func productProfileRejectsCredentialLink(in root: URL, target: URL) -> Bool {
        let home = root.appending(path: "ProductLinkRejection")
        do {
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(
                at: home.appending(path: "auth.json"),
                withDestinationURL: target,
            )
            try runtimeProfile(home: home, logs: root.appending(path: "ProductLinkLogs")).prepare()
            return false
        } catch CodexRuntimeProfileError.unexpectedCredentialsLink {
            return true
        } catch {
            return false
        }
    }

    static func cliVersion(executable: URL) async throws -> String {
        let output = try await CodexProcessExecutor().run(
            executable: executable,
            arguments: ["--version"],
            environment: nil,
            timeout: .seconds(5),
        )
        return (String(bytes: output.stdout, encoding: .utf8) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func permissions(_ url: URL) -> Int {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.posixPermissions] as? Int ?? 0) & 0o777
    }
}
