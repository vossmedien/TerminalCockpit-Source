import CryptoKit
import Foundation

/// JSON object order and whitespace are not native configuration changes.
public enum CodexConfigurationJSON {
    public static func matches(_ lhs: Data?, _ rhs: Data?) -> Bool {
        guard let lhs, let rhs else { return lhs == nil && rhs == nil }
        guard let left = try? canonical(lhs), let right = try? canonical(rhs) else { return false }
        return left == right
    }

    static func digest(_ data: Data) throws -> String {
        try SHA256.hash(data: canonical(data)).map { String(format: "%02x", $0) }.joined()
    }

    private static func canonical(_ data: Data) throws -> Data {
        let object = try JSONSerialization.jsonObject(with: data)
        guard object is [String: Any] else { throw CodexManagedServerError.unavailable }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }
}
