import CoreDomain
import Foundation
import SchedulingFeature

/// Queue admission, CLI submission, native acceptance and business verification stay distinct.
enum CockpitAutomationReceipt {
    static func scheduled(_ receipt: NativeInstructionReceipt, workPackageIDs: [UUID] = []) -> ScheduledDelivery {
        let id = receipt.receiptID.uuidString
        switch receipt.phase {
        case .waiting:
            return .queued(receiptID: id, workPackageIDs: workPackageIDs)
        case .accepted:
            return .working(receiptID: id)
        case .resultSubmitted:
            return .resultSubmitted(receiptID: id, detail: receipt.detail ?? "Ergebnis vorgelegt; Abnahme offen.")
        case .verified:
            return .verified(receiptID: id, detail: receipt.detail ?? "Abnahme durch native Evidenz bestätigt.")
        case .rejected, .failed:
            return .failed(receipt.detail ?? "Die native Zustellung wurde abgelehnt.")
        case .sending, .submitted, .unknown:
            return .unknown(receipt.detail ?? "Eingabe übermittelt; native Annahme noch nicht bestätigt.")
        }
    }
}
