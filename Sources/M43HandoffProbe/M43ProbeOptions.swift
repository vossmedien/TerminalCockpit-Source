import Foundation

struct M43ProbeOptions {
    let codex: URL
    let sourceHome: URL
    let targetHome: URL
    let workingDirectory: URL

    static func parse(_ arguments: [String]) throws -> Self {
        let values = try pairs(arguments)
        return try Self(
            codex: required("--codex", values),
            sourceHome: required("--source-home", values),
            targetHome: required("--target-home", values),
            workingDirectory: required("--cwd", values),
        )
    }

    private static func pairs(_ arguments: [String]) throws -> [String: String] {
        guard arguments.count.isMultiple(of: 2) else { throw M43ProbeOptionError.invalidArguments }
        return Dictionary(uniqueKeysWithValues: stride(from: 0, to: arguments.count, by: 2).map {
            (arguments[$0], arguments[$0 + 1])
        })
    }

    private static func required(_ key: String, _ values: [String: String]) throws -> URL {
        guard let value = values[key], value.hasPrefix("/") else {
            throw M43ProbeOptionError.missing(key)
        }
        return URL(filePath: value)
    }
}

enum M43ProbeOptionError: LocalizedError {
    case invalidArguments
    case missing(String)

    var errorDescription: String? {
        switch self {
        case .invalidArguments: "Argumente müssen als --name /absoluter/pfad übergeben werden."
        case let .missing(name): "Pflichtargument fehlt oder ist nicht absolut: \(name)"
        }
    }
}
