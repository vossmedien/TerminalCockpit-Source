import CodexAppServerProtocol
import Foundation

struct LoginProbeChallenge: Sendable {
    let loginID: String
    let verificationURL: URL
    let userCode: String

    init(_ result: DeviceCodeLoginResult) throws {
        try self.init(
            loginType: result.type,
            loginID: result.loginId,
            verificationURL: result.verificationUrl,
            userCode: result.userCode,
        )
    }

    init(
        loginType: String = DeviceCodeLoginParams().type,
        loginID: String,
        verificationURL: String,
        userCode: String,
    ) throws {
        guard loginType == DeviceCodeLoginParams().type,
              Self.isSafeSingleLine(loginID, maximumLength: 1024),
              Self.isSafeSingleLine(userCode, maximumLength: 128),
              Self.isSafeSingleLine(verificationURL, maximumLength: 2048),
              let url = URL(string: verificationURL),
              url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false,
              url.user == nil,
              url.password == nil
        else {
            throw LoginProbeError.invalidLoginChallenge
        }
        self.loginID = loginID
        self.verificationURL = url
        self.userCode = userCode
    }

    private static func isSafeSingleLine(_ value: String, maximumLength: Int) -> Bool {
        !value.isEmpty
            && value.count <= maximumLength
            && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
            && value.rangeOfCharacter(from: .controlCharacters) == nil
    }
}
