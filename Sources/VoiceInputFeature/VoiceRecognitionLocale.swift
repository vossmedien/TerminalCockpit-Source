import Foundation

public struct VoiceRecognitionLocale: Equatable, Identifiable, Sendable {
    public let id: String
    public let title: String

    public init(identifier: String, displayLocale: Locale = .autoupdatingCurrent) {
        id = identifier
        title = displayLocale.localizedString(forIdentifier: identifier) ?? identifier
    }
}

public enum VoiceRecognitionLocalePolicy {
    public static let germanGermanyIdentifier = "de-DE"

    public static func resolve(
        explicitIdentifier: String?,
        preferredLanguages: [String],
        supportedIdentifiers: [String],
    ) -> String? {
        let supported = canonicalSupported(supportedIdentifiers)
        if let explicitIdentifier, !explicitIdentifier.isEmpty {
            return equivalent(to: explicitIdentifier, in: supported)
        }
        for preferredLanguage in preferredLanguages {
            if let match = equivalent(to: preferredLanguage, in: supported) {
                return match
            }
        }
        return equivalent(to: germanGermanyIdentifier, in: supported)
    }

    public static func sortedLocales(
        _ identifiers: [String],
        displayLocale: Locale = .autoupdatingCurrent,
    ) -> [VoiceRecognitionLocale] {
        canonicalSupported(identifiers)
            .map { VoiceRecognitionLocale(identifier: $0, displayLocale: displayLocale) }
            .sorted {
                $0.title.localizedStandardCompare($1.title) == .orderedAscending
            }
    }

    private static func canonicalSupported(_ identifiers: [String]) -> [String] {
        var seen = Set<String>()
        return identifiers.compactMap {
            let canonical = Locale(identifier: $0).identifier
            guard seen.insert(canonical).inserted else { return nil }
            return canonical
        }
    }

    private static func equivalent(to requested: String, in supported: [String]) -> String? {
        let requestedLocale = Locale(identifier: requested)
        if let exact = supported.first(where: { Locale(identifier: $0) == requestedLocale }) {
            return exact
        }
        guard let language = requestedLocale.language.languageCode else { return nil }
        return supported.first {
            Locale(identifier: $0).language.languageCode == language
        }
    }
}
