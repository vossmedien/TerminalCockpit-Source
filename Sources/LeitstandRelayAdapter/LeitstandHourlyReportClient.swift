import Foundation
import LeitstandFeature

/// Fetches the deterministic hourly report from the relay's `/api/report` endpoint (TC#322).
public enum LeitstandHourlyReportClient {
    public static func fetch(
        from address: String?,
        session: URLSession = .shared,
    ) async throws -> LeitstandHourlyReport {
        guard let url = LeitstandHourlyReport.reportURL(from: address) else { throw URLError(.badURL) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200 ..< 300).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(LeitstandHourlyReport.self, from: data)
    }
}
