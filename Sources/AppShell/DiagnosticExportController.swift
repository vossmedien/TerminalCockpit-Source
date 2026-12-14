import Diagnostics
import Foundation
import Observation
import ReleaseChannelFeature

@MainActor
@Observable
final class DiagnosticExportController {
    enum Status: Equatable {
        case idle
        case preparing
        case ready
        case exporting
        case exported(String)
        case failed(String)
    }

    private let exporter: (any DiagnosticExportProviding)?
    private(set) var preview: DiagnosticExportPreview?
    private(set) var status = Status.idle

    init(exporter: (any DiagnosticExportProviding)?) {
        self.exporter = exporter
    }

    var isAvailable: Bool {
        exporter != nil
    }

    func prepare() async {
        guard let exporter else {
            status = .failed(String(localized: "Der lokale Diagnosespeicher ist nicht verfügbar.", bundle: .main))
            return
        }
        status = .preparing
        do {
            preview = try await exporter.previewExport()
            status = .ready
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    func write(to destinationURL: URL) async {
        guard let exporter else {
            status = .failed(String(localized: "Der lokale Diagnosespeicher ist nicht verfügbar.", bundle: .main))
            return
        }
        status = .exporting
        do {
            try await exporter.writeExport(to: destinationURL)
            status = .exported(destinationURL.lastPathComponent)
        } catch {
            status = .failed(error.localizedDescription)
        }
    }
}
