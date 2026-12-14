import SwiftUI

/// Opens the dashboard in the browser: a link, nothing embedded. The address comes with the Mac's
/// heartbeat; without one there is no link.
struct DashboardLink: View {
    let title: LocalizedStringKey
    /// The dashboard's page, e.g. "arbeit"; empty opens the Lagebild.
    var page = ""
    @Environment(CompanionSync.self) private var sync
    @Environment(\.openURL) private var openURL

    var body: some View {
        if let url = Self.url(sync.heartbeat?.dashboardURL, page: page) {
            Button { openURL(url) } label: {
                HStack(spacing: 6) {
                    Text(title).multilineTextAlignment(.leading)
                    Image(systemName: "arrow.up.forward.square").accessibilityHidden(true)
                }
                .font(.subheadline.weight(.semibold)).foregroundStyle(Theme.secondary)
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Öffnet den Browser")
            .accessibilityIdentifier("dashboard.link" + (page.isEmpty ? "" : "." + page))
        }
    }

    /// Only the Mac's HTTPS address is followed; the page replaces whatever path it carried.
    static func url(_ address: String?, page: String) -> URL? {
        guard let address, var parts = URLComponents(string: address), parts.scheme == "https",
              parts.host?.isEmpty == false else { return nil }
        parts.path = "/" + page
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }
}
