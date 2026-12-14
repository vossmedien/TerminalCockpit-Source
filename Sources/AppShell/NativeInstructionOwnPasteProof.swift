import CoreDomain
import Foundation

/// Ephemeral evidence for one successful paste, never recovered from a receipt or marker.
/// The caller constructs this only in the synchronous successful-paste callback.
struct NativeInstructionOwnPasteProof {
    struct Observation {
        let attemptID: UUID
        let receipt: NativeInstructionReceipt
        let processIdentifier: Int32?
        let runtimeRevision: String?
        let permissions: SessionPermissionConfiguration
        let userInputGeneration: UInt64?
        let cachedText: String?
        let cachedProcessIdentifier: Int32?
    }

    let attemptID: UUID
    let receipt: NativeInstructionReceipt
    let processIdentifier: Int32
    let permissions: SessionPermissionConfiguration
    let userInputGeneration: UInt64

    init?(
        attemptID: UUID, receipt: NativeInstructionReceipt, processIdentifier: Int32,
        permissions: SessionPermissionConfiguration, userInputGeneration: UInt64?,
    ) {
        guard receipt.phase == .sending, receipt.sendingAt != nil, receipt.revision > 0,
              receipt.dispatchRuntimeRevision != nil, let userInputGeneration else { return nil }
        self.attemptID = attemptID
        self.receipt = receipt
        self.processIdentifier = processIdentifier
        self.permissions = permissions
        self.userInputGeneration = userInputGeneration
    }

    func ownsDraft(_ draft: String?, text: String, observation: Observation) -> Bool {
        guard attemptID == observation.attemptID, receipt == observation.receipt, receipt.phase == .sending,
              processIdentifier == observation.processIdentifier,
              observation.processIdentifier == observation.cachedProcessIdentifier,
              receipt.dispatchRuntimeRevision == observation.runtimeRevision, observation.runtimeRevision != nil,
              permissions == observation.permissions, userInputGeneration == observation.userInputGeneration,
              observation.cachedText == text, !text.isEmpty, let draft else { return false }
        // Full content equality also rejects a matching prefix with somebody else's suffix.
        if draft.filter({ !$0.isWhitespace }) == text.filter({ !$0.isWhitespace }) {
            return true
        }
        // Codex collapses a paste into a scalar-count marker. This is only a shape check;
        // every independent ownership condition above is mandatory, even for identical lengths.
        if let prefix = CockpitPlanStart.typedPrefix(of: text), draft.hasPrefix(prefix) {
            // Codex keeps a typed plan command in front of the collapsed paste marker.
            return Self.isPasteMarker(String(draft.dropFirst(prefix.count)), for: String(text.dropFirst(prefix.count)))
        }
        return Self.isPasteMarker(draft, for: text)
    }

    private static func isPasteMarker(_ draft: String, for text: String) -> Bool {
        let count = text.unicodeScalars.count
        return draft == "[Pasted Content\(count) chars]" || draft == "[Pasted Content \(count) chars]"
            || Self.isClaudePasteMarker(draft, for: text)
    }

    static func isClaudePasteMarker(_ draft: String, for text: String) -> Bool {
        let breaks = text.filter(\.isNewline).count
        let prefix = "[Pasted text #"
        let suffix = breaks > 0 ? " +\(breaks) lines]" : "]"
        guard draft.count > prefix.count + suffix.count, draft.hasPrefix(prefix), draft.hasSuffix(suffix)
        else { return false }
        let number = draft.dropFirst(prefix.count).dropLast(suffix.count)
        return number.first != "0" && number.allSatisfy { $0.isASCII && $0.isNumber }
    }
}
