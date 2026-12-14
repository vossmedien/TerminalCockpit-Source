import CoreDomain
import Foundation

/// A project resolved by AppShell before the editor opens; the editor never guesses project aliases from mail text.
public struct MailWorkProjectOption: Identifiable, Equatable, Sendable {
    public let id: ProjectID
    public let title: String

    public init(id: ProjectID, title: String) {
        self.id = id
        self.title = title
    }
}
