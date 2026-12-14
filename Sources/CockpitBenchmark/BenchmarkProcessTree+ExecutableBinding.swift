import CodexRuntime
import Foundation

extension BenchmarkProcessTree {
    static func canonicalExecutablePath(_ path: String) throws -> String {
        guard CodexRuntimePaths.isLexicallyCanonicalAbsolutePath(path),
              let canonical = CodexRuntimePaths.canonicalExistingURL(URL(filePath: path))
        else {
            throw BenchmarkProcessTreeError.identityUnavailable
        }
        return canonical.path
    }

    static func executableBindingFailure(
        roots: [Int32],
        processes: Set<BenchmarkTrackedProcess>,
        expectedPath: String,
        wrapperPath: String,
    ) -> BenchmarkProcessTreeError? {
        guard Set(roots).count == roots.count else { return .missingRoot }
        var rootsByIdentifier: [Int32: String] = [:]
        for process in processes {
            guard rootsByIdentifier.updateValue(process.executablePath, forKey: process.processIdentifier) == nil else {
                return .processIdentityMismatch
            }
        }
        guard roots.allSatisfy({ rootsByIdentifier[$0] != nil }) else {
            return .missingRoot
        }
        if roots.allSatisfy({ rootsByIdentifier[$0] == expectedPath }) {
            return nil
        }
        if roots.allSatisfy({ rootsByIdentifier[$0] == wrapperPath }) {
            return .wrapperStillExecuting
        }
        return .processIdentityMismatch
    }
}
