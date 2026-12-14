import CockpitInboxFeature
import DesignSystem
import InstructionFeature
import SwiftUI

/// Per account: how much global instructions, skills, plugins and MCP servers put into every
/// session, and where to cut. The Cockpit only reports; it changes none of these files.
struct OrchestrationContextReportSection: View {
    let load: () async -> [ContextFootprintReport]
    @State private var reports: [ContextFootprintReport]?
    @State private var isLoading = false

    var body: some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.medium) {
            HStack {
                Text(String(localized: "Kontext je Account", bundle: .main)).font(.title3.bold())
                Spacer()
                Button(reports == nil
                    ? String(localized: "Bericht erstellen", bundle: .main)
                    : String(localized: "Neu messen", bundle: .main)) {
                        Task {
                            isLoading = true
                            reports = await load()
                            isLoading = false
                        }
                    }
                    .disabled(isLoading)
            }
            Text(
                String(localized: "Größe in Bytes und grob geschätzten Tokens (vier Bytes je Token).", bundle: .main)
                    + " " + String(
                        localized: "Nur ein Bericht: das Cockpit ändert keine dieser Dateien.",
                        bundle: .main,
                    ),
            )
            .font(.caption).foregroundStyle(.secondary)
            ForEach(reports ?? []) { report in
                account(report)
            }
        }
        .padding(CockpitSpacing.large)
        .cockpitSignalSurface()
    }

    private func account(_ report: ContextFootprintReport) -> some View {
        VStack(alignment: .leading, spacing: CockpitSpacing.xSmall) {
            Text("\(report.provider) · \(report.accountName): ca. \(report.estimatedTokens) Tokens je Session")
                .font(.headline)
            ForEach(report.items.prefix(8)) { item in
                HStack(spacing: CockpitSpacing.small) {
                    Text(Self.kindTitle(item.kind)).foregroundStyle(.secondary)
                    Text(item.name).lineLimit(1)
                    Spacer()
                    Text("\(item.alwaysLoadedBytes) B · ca. \(item.estimatedTokens) Tokens").monospacedDigit()
                        .foregroundStyle(.secondary)
                }
                .font(.caption)
                .help(item.path ?? item.name)
            }
            ForEach(report.suggestions, id: \.self) { suggestion in
                Label(suggestion, systemImage: "scissors").font(.caption)
            }
            if report.suggestions.isEmpty {
                Text(String(localized: "Keine Kürzung nötig.", bundle: .main)).font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    static func kindTitle(_ kind: ContextFootprintItem.Kind) -> String {
        switch kind {
        case .instructions: String(localized: "Anweisungen", bundle: .main)
        case .skill: String(localized: "Skill", bundle: .main)
        case .plugin: String(localized: "Plugin", bundle: .main)
        case .mcpServer: String(localized: "MCP-Server", bundle: .main)
        }
    }
}
