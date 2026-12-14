import Foundation
import Synchronization

/// Newline-delimited JSON-RPC over stdin/stdout, as MCP stdio servers speak it.
enum MCPStdio {
    /// Prepended to tool results while the client still holds the catalog of the build before a handover.
    private static let callNotice = Mutex<String?>(nil)

    /// Serves until stdin closes. Before each message a replaced helper file gets the chance to take
    /// over with this and every unread message (`HelperHandover`); a new image starts from them.
    /// `catalog` is this build's tool list, so both images can tell whether the client's copy is stale.
    static func run(catalog: [[String: Any]], _ handle: ([String: Any]) -> Void) {
        var handover = HelperHandover.launched() // captured before an install replaces the file
        let served = HelperHandover.digest(catalog)
        var buffer = Data(), initialized = false, held = served // the catalog the client last listed
        if let pending = HelperHandover.takePending() {
            HelperHandover.reapInheritedChildren()
            (buffer, initialized, held) = (pending.messages, pending.initialized, pending.catalog)
            // Only after the handshake; Codex 0.163 ignores it, so stale calls are also marked below.
            if initialized, held != served {
                write(["jsonrpc": "2.0", "method": "notifications/tools/list_changed"])
            }
        }
        while true {
            while let newline = buffer.firstIndex(of: 0x0A) {
                handover.continueIfReplaced(.init(messages: buffer, initialized: initialized, catalog: held))
                let line = buffer[..<newline]
                buffer.removeSubrange(...newline)
                guard !line.isEmpty,
                      let request = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any]
                else { continue }
                let method = request["method"] as? String
                initialized = initialized || method == "notifications/initialized"
                held = method == "tools/list" ? served : held
                let notice = held != served && method == "tools/call" ? HelperExecutable.catalogNotice : nil
                callNotice.withLock { $0 = notice }
                handle(request)
                callNotice.withLock { $0 = nil }
            }
            let chunk = FileHandle.standardInput.availableData
            if chunk.isEmpty {
                return
            }
            buffer.append(chunk)
        }
    }

    static func respond(id: Any?, result: Any) {
        guard let id else { return }
        var result = result
        if let callNotice = callNotice.withLock({ $0 }), var call = result as? [String: Any],
           let content = call["content"] as? [[String: Any]] {
            call["content"] = [["type": "text", "text": callNotice]] + content
            result = call
        }
        write(["jsonrpc": "2.0", "id": id, "result": result])
    }

    static func respondError(id: Any?, code: Int, message: String) {
        guard let id else { return }
        write(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    static func text(_ text: String, isError: Bool = false) -> [String: Any] {
        ["content": [["type": "text", "text": text]], "isError": isError]
    }

    private static func write(_ object: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object)
        else { return }
        data.append(0x0A)
        try? FileHandle.standardOutput.write(contentsOf: data)
    }
}
