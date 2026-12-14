import CodexAppServerProtocol
import Foundation

extension CodexCapabilityCommandRunner {
    /// Some CLI versions put server requests in their own generated schema, outside the v2 bundle.
    /// Optional metadata shares the existing byte budget and cannot invalidate client methods.
    func addingServerRequests(to schema: JSONValue, directory: URL, remainingBytes: Int) -> JSONValue {
        guard remainingBytes > 0,
              var root = schema.objectValue,
              var definitions = root["definitions"]?.objectValue,
              definitions["ServerRequest"] == nil,
              let handle = try? FileHandle(forReadingFrom: directory.appending(path: "ServerRequest.json"))
        else { return schema }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: remainingBytes + 1),
              data.count <= remainingBytes,
              let serverRequest = try? JSONDecoder().decode(JSONValue.self, from: data)
        else { return schema }
        definitions["ServerRequest"] = serverRequest
        root["definitions"] = .object(definitions)
        return .object(root)
    }
}
