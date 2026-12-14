import Foundation

enum VoiceVocabularyCorrector {
    static func correct(_ transcript: String, vocabulary: [String]) -> String {
        var corrected = transcript
        for term in normalizedTerms(vocabulary) {
            if let alias = spokenAlias(for: term), alias.localizedCaseInsensitiveCompare(term) != .orderedSame {
                corrected = replacing(alias, with: term, in: corrected)
            }
            corrected = replacing(term, with: term, in: corrected)
        }
        for term in normalizedTerms(vocabulary) {
            corrected = replacingFuzzySpokenAlias(of: term, in: corrected)
        }
        return corrected
    }

    private static func normalizedTerms(_ vocabulary: [String]) -> [String] {
        var seen: Set<String> = []
        return vocabulary
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.localizedLowercase).inserted }
            .sorted { $0.count > $1.count }
    }

    private static func spokenAlias(for term: String) -> String? {
        var alias = term.replacingOccurrences(
            of: #"([a-z0-9])([A-Z])"#,
            with: "$1 $2",
            options: .regularExpression,
        )
        alias = alias.replacingOccurrences(of: "_", with: " ")
        alias = alias.replacingOccurrences(of: "-", with: " ")
        alias = alias.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return alias == term ? nil : alias
    }

    private static func replacing(_ candidate: String, with term: String, in transcript: String) -> String {
        guard candidate.count >= 2 else { return transcript }
        let escaped = NSRegularExpression.escapedPattern(for: candidate)
        let leadingBoundary = boundaryNeeded(candidate.first) ? #"(?<![\p{L}\p{N}_])"# : ""
        let trailingBoundary = boundaryNeeded(candidate.last) ? #"(?![\p{L}\p{N}_])"# : ""
        guard let expression = try? NSRegularExpression(
            pattern: leadingBoundary + escaped + trailingBoundary,
            options: [.caseInsensitive],
        ) else {
            return transcript
        }
        let mutable = NSMutableString(string: transcript)
        let range = NSRange(location: 0, length: mutable.length)
        for match in expression.matches(in: transcript, range: range).reversed() {
            mutable.replaceCharacters(in: match.range, with: term)
        }
        return mutable as String
    }

    private static func replacingFuzzySpokenAlias(of term: String, in transcript: String) -> String {
        let alias = spokenAlias(for: term) ?? term
        let normalizedAlias = comparisonKey(alias)
        guard normalizedAlias.count >= 7 else { return transcript }
        let wordsPerAlias = max(1, alias.split(whereSeparator: \.isWhitespace).count)
        guard let wordExpression = try? NSRegularExpression(pattern: #"[\p{L}\p{N}_-]+"#) else {
            return transcript
        }
        let sourceRange = NSRange(transcript.startIndex..., in: transcript)
        let words = wordExpression.matches(in: transcript, range: sourceRange)
        guard words.count >= wordsPerAlias else { return transcript }
        let minimumAliasDistance = wordsPerAlias > 1 ? 2 : 1
        let maximumDistance = max(minimumAliasDistance, normalizedAlias.count / 7)
        var replacements: [NSRange] = []

        for start in 0 ... words.count - wordsPerAlias {
            let first = words[start].range
            let last = words[start + wordsPerAlias - 1].range
            let range = NSRange(
                location: first.location,
                length: NSMaxRange(last) - first.location,
            )
            guard let swiftRange = Range(range, in: transcript) else { continue }
            let candidate = comparisonKey(String(transcript[swiftRange]))
            guard candidate.count >= 7,
                  candidate != normalizedAlias,
                  abs(candidate.count - normalizedAlias.count) <= maximumDistance,
                  editDistance(candidate, normalizedAlias, limit: maximumDistance) <= maximumDistance
            else {
                continue
            }
            if replacements.last.map({ NSMaxRange($0) <= range.location }) ?? true {
                replacements.append(range)
            }
        }

        let mutable = NSMutableString(string: transcript)
        for range in replacements.reversed() {
            mutable.replaceCharacters(in: range, with: term)
        }
        return mutable as String
    }

    private static func comparisonKey(_ value: String) -> String {
        value
            .folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "de_DE"),
            )
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
    }

    private static func editDistance(_ lhs: String, _ rhs: String, limit: Int) -> Int {
        let left = Array(lhs)
        let right = Array(rhs)
        guard abs(left.count - right.count) <= limit else { return limit + 1 }
        var previous = Array(0 ... right.count)
        for (leftIndex, leftCharacter) in left.enumerated() {
            var current = [leftIndex + 1]
            var rowMinimum = current[0]
            for (rightIndex, rightCharacter) in right.enumerated() {
                let substitution = previous[rightIndex] + (leftCharacter == rightCharacter ? 0 : 1)
                let insertion = current[rightIndex] + 1
                let deletion = previous[rightIndex + 1] + 1
                let distance = min(substitution, insertion, deletion)
                current.append(distance)
                rowMinimum = min(rowMinimum, distance)
            }
            if rowMinimum > limit {
                return limit + 1
            }
            previous = current
        }
        return previous[right.count]
    }

    private static func boundaryNeeded(_ character: Character?) -> Bool {
        character?.isLetter == true || character?.isNumber == true || character == "_"
    }
}
