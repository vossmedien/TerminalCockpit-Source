import Diagnostics
import Foundation

/// The text that leaves the app only when the user copies it or opens an issue. It is redacted here,
/// not in the view, so a test can prove that tokens, e-mail addresses and paths do not slip through.
struct ProblemReportDraft {
    let title: String
    let details: String
    let preview: DiagnosticExportPreview?
    private let redactor = SensitiveValueRedactor()

    var safeTitle: String {
        redactor.redact(title.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    var text: String {
        var parts = ["# \(safeTitle)", ""]
        let cleanDetails = redactor.redact(details.trimmingCharacters(in: .whitespacesAndNewlines))
        if !cleanDetails.isEmpty {
            parts += [cleanDetails, ""]
        }
        if let preview {
            parts += [
                "## Diagnose",
                "",
                "- Ereignisse: \(preview.eventCount)",
                "- Exportgröße: "
                    + ByteCountFormatter.string(fromByteCount: Int64(preview.encodedBytes), countStyle: .file),
                "- Kategorien: " + (preview.categories.isEmpty
                    ? String(localized: "Keine", bundle: .main)
                    : preview.categories.joined(separator: ", ")),
                "",
                String(
                    localized: "Der redigierte Export wurde nicht automatisch hochgeladen.",
                    bundle: .main,
                ),
            ]
        }
        return parts.joined(separator: "\n")
    }
}
