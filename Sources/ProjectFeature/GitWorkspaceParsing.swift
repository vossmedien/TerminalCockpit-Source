import Foundation

public enum GitWorkspaceParsing {
    public static func text(_ data: Data) throws -> String {
        guard var text = String(data: data, encoding: .utf8) else { throw GitExecutionError.incompleteOutput }
        if text.hasSuffix("\n") {
            text.removeLast()
        }
        return text
    }

    public static func objectID(_ value: String) -> Bool {
        [40, 64].contains(value.utf8.count) && value.utf8.allSatisfy {
            (48 ... 57).contains($0) || (97 ... 102).contains($0)
        }
    }

    public static func paths(_ data: Data) throws -> [String] {
        try data.split(separator: 0).map {
            guard let path = String(bytes: $0, encoding: .utf8) else { throw GitExecutionError.incompleteOutput }
            return path
        }
    }

    public static func statusPaths(_ data: Data) throws -> [String] {
        let tokens = try paths(data)
        var paths: Set<String> = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            guard token.utf8.count > 3 else { throw GitExecutionError.incompleteOutput }
            paths.insert(String(token.dropFirst(3)))
            let moved = token.prefix(2).contains("R") || token.prefix(2).contains("C")
            if moved {
                guard index + 1 < tokens.count else { throw GitExecutionError.incompleteOutput }
                paths.insert(tokens[index + 1])
            }
            index += moved ? 2 : 1
        }
        guard index == tokens.count else { throw GitExecutionError.incompleteOutput }
        return paths.sorted()
    }

    static func inventory(_ data: Data) throws -> [GitWorktreeDescriptor] {
        let tokens = data.split(separator: 0, omittingEmptySubsequences: false)
        var result: [GitWorktreeDescriptor] = []
        var fields: [String] = []
        for bytes in tokens {
            guard let token = String(bytes: bytes, encoding: .utf8) else { throw GitExecutionError.incompleteOutput }
            if token.isEmpty {
                if !fields.isEmpty {
                    try result.append(descriptor(fields))
                }
                fields.removeAll()
            } else {
                fields.append(token)
            }
        }
        guard fields.isEmpty, result.count <= 1000 else { throw GitExecutionError.incompleteOutput }
        return result
    }

    /// Keep the established BranchEvidence status-code presentation without newline parsing.
    static func statusRows(_ data: Data) throws -> [String] {
        let tokens = try paths(data)
        var rows: [String] = []
        var index = 0
        while index < tokens.count {
            let token = tokens[index]
            guard token.utf8.count > 3 else { throw GitExecutionError.incompleteOutput }
            if token.prefix(2).contains("R") || token.prefix(2).contains("C") {
                guard index + 1 < tokens.count else { throw GitExecutionError.incompleteOutput }
                rows.append(String(token.prefix(3)) + tokens[index + 1] + " -> " + token.dropFirst(3))
                index += 2
            } else {
                rows.append(token)
                index += 1
            }
        }
        return rows.sorted()
    }

    private static func descriptor(_ fields: [String]) throws -> GitWorktreeDescriptor {
        func field(_ key: String) -> String? {
            fields.first { $0 == key || $0.hasPrefix(key + " ") }.map { String($0.dropFirst(key.count + 1)) }
        }
        guard let path = field("worktree"), path.hasPrefix("/") else { throw GitExecutionError.incompleteOutput }
        return GitWorktreeDescriptor(
            directory: URL(fileURLWithPath: path), head: field("HEAD"),
            branch: field("branch").map { String($0.dropFirst("refs/heads/".count)) },
            isBare: fields.contains("bare"), lockedReason: field("locked"), prunableReason: field("prunable"),
        )
    }
}
