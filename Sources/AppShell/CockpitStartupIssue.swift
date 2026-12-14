import Foundation

public struct CockpitStartupIssue: Equatable, Sendable {
    public let title: String
    public let message: String
    public let nextAction: String

    public init(title: String, message: String, nextAction: String) {
        self.title = title
        self.message = message
        self.nextAction = nextAction
    }

    var noticeMessage: String {
        String(localized: "\(message) Nächster Schritt: \(nextAction)", bundle: .main)
    }
}
