import CockpitInboxFeature
import Foundation

/// TC#230: `cockpit_delegate` accepts `allow_overlap` with a non-empty reason (<= 500 chars) so a
/// lead can explicitly override an active `owned_files` overlap and start immediately.
extension DelegationMCPServer {
    static var allowOverlapProperty: [String: Any] {
        // Bare type on purpose: the catalog's byte budget (ADR 0071); the tool description and error explain it.
        ["type": "string"]
    }

    static func overlapNote(_ request: DelegationRequest) -> String {
        request.allowOverlap.map { " Überlappung freigegeben: \($0)." } ?? ""
    }

    func applyAllowOverlap(_ arguments: [String: Any], to request: inout DelegationRequest) throws {
        guard let value = arguments["allow_overlap"] else { return }
        guard let text = value as? String else {
            throw AllowOverlapArgumentError.invalid
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw AllowOverlapArgumentError.empty
        }
        guard trimmed.count <= DelegationRequest.maxAllowOverlapLength else {
            throw AllowOverlapArgumentError.tooLong(DelegationRequest.maxAllowOverlapLength)
        }
        request.allowOverlap = trimmed
    }
}

enum AllowOverlapArgumentError: LocalizedError, Equatable {
    case invalid
    case empty
    case tooLong(Int)

    var errorDescription: String? {
        switch self {
        case .invalid:
            "Das Feld „allow_overlap“ muss ein nicht leerer Text mit dem Grund für die Überlappung sein."
        case .empty:
            "Das Feld „allow_overlap“ verlangt einen nicht leeren Grund."
        case let .tooLong(limit):
            "Das Feld „allow_overlap“ darf höchstens \(limit) Zeichen lang sein."
        }
    }
}
