import Foundation
import Security

public protocol CodexCodeSignatureVerifying: Sendable {
    func teamIdentifier(for executableURL: URL) throws -> String
}

public enum CodexCodeSignatureInspectionError: Error, Equatable {
    case invalidSignature
    case missingTeamIdentifier
}

public struct SystemCodexCodeSignatureVerifier: CodexCodeSignatureVerifying {
    public init() {}

    public func teamIdentifier(for executableURL: URL) throws -> String {
        var staticCode: SecStaticCode?
        let creationStatus = SecStaticCodeCreateWithPath(
            executableURL as CFURL,
            SecCSFlags(),
            &staticCode,
        )
        guard creationStatus == errSecSuccess, let staticCode else {
            throw CodexCodeSignatureInspectionError.invalidSignature
        }

        let validationFlags = SecCSFlags(rawValue: kSecCSStrictValidate | kSecCSCheckAllArchitectures)
        guard SecStaticCodeCheckValidity(staticCode, validationFlags, nil) == errSecSuccess else {
            throw CodexCodeSignatureInspectionError.invalidSignature
        }

        var signingInformation: CFDictionary?
        let informationStatus = SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &signingInformation,
        )
        guard informationStatus == errSecSuccess,
              let information = signingInformation as? [String: Any],
              let teamIdentifier = information[kSecCodeInfoTeamIdentifier as String] as? String,
              !teamIdentifier.isEmpty
        else {
            throw CodexCodeSignatureInspectionError.missingTeamIdentifier
        }
        return teamIdentifier
    }
}
