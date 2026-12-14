import CoreDomain
import CryptoKit
import Foundation
import PersistenceAPI
import ProjectFeature

public enum LeadHandbackError: Error, Sendable {
    case invalid, conflict, busy
    case nativeBoundary(String)
}
