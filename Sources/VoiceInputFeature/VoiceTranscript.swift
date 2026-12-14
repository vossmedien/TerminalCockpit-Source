import Foundation

public enum VoiceTranscript {
    public static func normalized(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\u{00a0}", with: " ")
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    public static func mergingOverlapping(_ parts: [String]) -> String {
        var outputWords: [String] = []
        var comparableWords: [String] = []
        for part in parts {
            let rightWords = normalized(part).split(separator: " ").map(String.init)
            let rightComparable = normalizedWords(rightWords)
            let maximumOverlap = min(comparableWords.count, rightComparable.count)
            var overlap = stride(from: maximumOverlap, through: 1, by: -1).first {
                Array(comparableWords.suffix($0)) == Array(rightComparable.prefix($0))
            } ?? 0
            if overlap == rightWords.count {
                overlap = 0
            }
            outputWords.append(contentsOf: rightWords.dropFirst(overlap))
            comparableWords.append(contentsOf: rightComparable.dropFirst(overlap))
        }
        return outputWords.joined(separator: " ")
    }

    private static func normalizedWords(_ words: some Collection<String>) -> [String] {
        words.map {
            $0.trimmingCharacters(in: .punctuationCharacters).localizedLowercase
        }
    }
}
