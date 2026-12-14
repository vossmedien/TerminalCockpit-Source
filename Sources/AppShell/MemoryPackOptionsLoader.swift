import CoreDomain
import Foundation
import MemoryFeature

struct MemoryPackOptionsRequest: Equatable, Sendable {
    let projectPath: String
    let accountID: AccountID
    let selection: MemoryPackConfiguration
}

enum MemoryPackOptionsLoader {
    static func load(_ request: MemoryPackOptionsRequest) async -> [MemoryPackOption] {
        await Task.detached(priority: .utility) {
            let catalog = MemoryPackCatalog()
            var result = catalog.options(
                projectRoot: URL(fileURLWithPath: request.projectPath, isDirectory: true),
                accountID: request.accountID,
            )
            if request.selection.isEnabled,
               !result.contains(where: { $0.configuration == request.selection }) {
                let problem = request.selection.approvedRootPath.flatMap {
                    catalog.availabilityProblem(for: URL(fileURLWithPath: $0, isDirectory: true))
                }
                let title = request.selection.scope == .project
                    ? String(localized: "Projekt-Erinnerungen", bundle: .main)
                    : String(localized: "Übergreifende Erinnerungen", bundle: .main)
                let otherAccount = request.selection.crossesAccountBoundary(sessionAccountID: request.accountID)
                result.append(MemoryPackOption(
                    configuration: request.selection,
                    title: otherAccount ? String(
                        localized: "\(title) · anderer Account",
                        bundle: .main,
                    ) : title,
                    detail: problem ?? String(
                        localized: "Gespeicherte Ordnerfreigabe · nur lesend",
                        bundle: .main,
                    ),
                    available: problem == nil,
                ))
            }
            return result
        }.value
    }
}
