import CockpitInboxFeature
import SwiftUI

// The root writes these values into the environment on every body evaluation. Without `Equatable`
// SwiftUI cannot compare their closures, counts every write as a change and re-merges the
// environment of the whole window (1694, SwiftUI trace with 37 tiles: ~440 000 updates in 15 s,
// `EnvironmentWriter: MergedEnvironment` 117 000×). The closures only forward into the root, whose
// state lives in `@State` and controller storage shared by every copy of the root value; a retained
// older closure therefore acts on the current state. Only the data parts are compared.
// Ceiling: a closure that captured a plain stored value would keep its old copy. Such a value
// must become part of the comparison (as `projection` and `supervised` below) when one is added.

extension ScopeStopActions: Equatable {
    nonisolated static func == (_: Self, _: Self) -> Bool {
        true
    }
}

extension QuestionDialogSubmission: Equatable {
    nonisolated static func == (_: Self, _: Self) -> Bool {
        true
    }
}

extension SessionStatusExplainer: Equatable {
    nonisolated static func == (_: Self, _: Self) -> Bool {
        true
    }
}

extension SessionRuntimeControl: Equatable {
    nonisolated static func == (_: Self, _: Self) -> Bool {
        true
    }
}

extension PresentationRootResolver: Equatable {
    nonisolated static func == (_: Self, _: Self) -> Bool {
        true
    }
}

extension ComposerDictation: Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        MainActor.assumeIsolated { lhs.controller === rhs.controller }
    }
}

extension SessionConnectionNavigation: Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.projection == rhs.projection && lhs.supervised == rhs.supervised
    }
}
