import Darwin
import Foundation
import Security

struct CodexManagedServerFiles: Sendable {
    let directory: URL
    let tokenURL: URL
    let bearerToken: String

    init() throws {
        directory = URL(fileURLWithPath: "/private/tmp", isDirectory: true)
            .appending(path: "terminal-cockpit-runtime-\(UUID().uuidString)", directoryHint: .isDirectory)
        guard mkdir(directory.path, 0o700) == 0 else { throw CodexManagedServerError.privateDirectory }
        tokenURL = directory.appending(path: "capability")
        do {
            var bytes = [UInt8](repeating: 0, count: 32)
            guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
                throw CodexManagedServerError.privateDirectory
            }
            bearerToken = Data(bytes).base64EncodedString()
            try Self.writePrivate(Data(bearerToken.utf8), to: tokenURL)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    func endpoint(announcement data: Data, runtimeIdentifier: String) throws -> CodexManagedServerEndpoint? {
        try Self.endpoint(announcement: data, bearerToken: bearerToken, runtimeIdentifier: runtimeIdentifier)
    }

    static func endpoint(
        announcement data: Data, bearerToken: String, runtimeIdentifier: String,
    ) throws -> CodexManagedServerEndpoint? {
        guard data.count < 8192 else { throw CodexManagedServerError.invalidAnnouncement }
        // A streamed prefix can end halfway through a valid-looking port. Only complete lines
        // are authoritative; otherwise a split write could connect to a different local service.
        // PTYs emit CRLF, represented by Swift as one Character rather than a bare LF.
        guard let newline = data.lastIndex(of: 10),
              let text = String(data: data.prefix(through: newline), encoding: .utf8) else { return nil }
        let lines = text.split(whereSeparator: \.isNewline)
        guard let announcement = lines.first(where: { $0.contains("listening on: ") }),
              let value = announcement.components(separatedBy: "listening on: ").last,
              let url = URL(string: value.trimmingCharacters(in: .whitespaces)),
              url.scheme == "ws", url.host == "127.0.0.1",
              let port = url.port, (1 ... 65535).contains(port),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
        else { return nil }
        return CodexManagedServerEndpoint(url: url, bearerToken: bearerToken, runtimeIdentifier: runtimeIdentifier)
    }

    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }

    private static func writePrivate(_ data: Data, to url: URL) throws {
        let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw CodexManagedServerError.privateDirectory }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        try handle.write(contentsOf: data)
    }
}
