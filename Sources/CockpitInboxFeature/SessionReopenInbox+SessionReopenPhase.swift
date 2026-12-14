import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature

public enum SessionReopenPhase: String, Codable, Sendable {
    case queued, opening, opened, noOp, refused, unknown
}
