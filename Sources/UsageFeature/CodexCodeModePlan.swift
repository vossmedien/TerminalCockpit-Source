import Foundation

/// Codex 0.162.1 in code mode calls its tools from JavaScript in one `exec` tool call, so the rollout
/// keeps the plan only as source text, e.g. `await tools.update_plan({plan:[{step:"A",status:"pending"}]})`
/// (probed 12.10.2026). The last call's literal plan is read; a plan built from variables or
/// interpolated strings is not evaluated and counts as none.
enum CodexCodeModePlan {
    static func lastSteps(in source: String) -> [(step: String, status: String?)]? {
        guard let call = source.range(of: "update_plan(", options: .backwards) else { return nil }
        let tokens = Tokenizer.tokens(of: Array(source[call.upperBound...]))
        guard let start = tokens.indices.first(where: { index in
            index + 2 < tokens.count && tokens[index].name == "plan"
                && tokens[index + 1] == .symbol(":") && tokens[index + 2] == .symbol("[")
        }) else { return nil }
        return steps(tokens, from: start + 3)
    }

    /// The objects of the plan array up to its closing bracket; each needs a literal `step`.
    private static func steps(_ tokens: [Token], from start: Int) -> [(step: String, status: String?)]? {
        var steps: [(step: String, status: String?)] = []
        var index = start
        while index < tokens.count {
            switch tokens[index] {
            case .symbol("]"):
                return steps
            case .symbol(","):
                index += 1
            case .symbol("{"):
                guard let (fields, end) = object(tokens, from: index + 1), let step = fields["step"] else { return nil }
                steps.append((step, fields["status"]))
                index = end
            default:
                return nil
            }
        }
        return nil
    }

    /// The literal string fields of one object and the index after its closing brace.
    private static func object(_ tokens: [Token], from start: Int) -> ([String: String], Int)? {
        var fields: [String: String] = [:]
        var index = start
        while index < tokens.count {
            if tokens[index] == .symbol("}") {
                return (fields, index + 1)
            }
            if tokens[index] == .symbol(",") {
                index += 1
                continue
            }
            guard index + 2 < tokens.count, let key = tokens[index].name, tokens[index + 1] == .symbol(":")
            else { return nil }
            if case let .text(value) = tokens[index + 2] {
                fields[key] = value
            } else if key == "step" || key == "status" {
                return nil
            }
            index = skipValue(tokens, from: index + 2)
        }
        return nil
    }

    /// Past one value, nested brackets included, to the next `,` or `}` of the enclosing object.
    private static func skipValue(_ tokens: [Token], from start: Int) -> Int {
        var depth = 0
        var index = start
        while index < tokens.count {
            switch tokens[index] {
            case .symbol("{"), .symbol("["), .symbol("("): depth += 1
            case .symbol("}"), .symbol("]"), .symbol(")"):
                if depth == 0 {
                    return index
                }
                depth -= 1
            case .symbol(","):
                if depth == 0 {
                    return index
                }
            default: break
            }
            index += 1
        }
        return index
    }

    enum Token: Equatable {
        case text(String)
        case word(String)
        case symbol(Character)
        case dynamic

        /// An object key: an identifier or a quoted name.
        var name: String? {
            switch self {
            case let .word(name), let .text(name): name
            default: nil
            }
        }
    }

    /// JavaScript tokens up to the call's closing parenthesis: string literals, words and symbols.
    private enum Tokenizer {
        static func tokens(of characters: [Character]) -> [Token] {
            var tokens: [Token] = []
            var depth = 0
            var index = 0
            while index < characters.count {
                let character = characters[index]
                if character == "\"" || character == "'" || character == "`" {
                    let (token, end) = literal(characters, from: index + 1, quote: character)
                    tokens.append(token)
                    index = end
                } else if character.isLetter || character == "_" || character == "$" {
                    var end = index
                    while end < characters.count, characters[end].isLetter || characters[end].isNumber
                        || characters[end] == "_" || characters[end] == "$" {
                        end += 1
                    }
                    tokens.append(.word(String(characters[index ..< end])))
                    index = end
                } else {
                    if "([{".contains(character) {
                        depth += 1
                    }
                    if ")]}".contains(character) {
                        if depth == 0 {
                            return tokens
                        }
                        depth -= 1
                    }
                    if !character.isWhitespace {
                        tokens.append(.symbol(character))
                    }
                    index += 1
                }
            }
            return tokens
        }

        /// A quoted string and the index after its closing quote; a template with `${` is dynamic.
        private static func literal(_ characters: [Character], from start: Int, quote: Character) -> (Token, Int) {
            var text = ""
            var index = start
            var isDynamic = false
            while index < characters.count, characters[index] != quote {
                if characters[index] == "\\", index + 1 < characters.count {
                    index += 1
                    text.append(unescaped(characters[index]))
                } else {
                    if quote == "`", characters[index] == "$", index + 1 < characters.count,
                       characters[index + 1] == "{" {
                        isDynamic = true
                    }
                    text.append(characters[index])
                }
                index += 1
            }
            return (isDynamic ? .dynamic : .text(text), index + 1)
        }

        private static func unescaped(_ character: Character) -> Character {
            switch character {
            case "n": "\n"
            case "t": "\t"
            default: character
            }
        }
    }
}
