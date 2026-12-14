import Foundation

enum VoiceInputCustomVocabulary {
    static func terms(
        from value: String,
        limit: Int = 80,
        maximumTermLength: Int = 96,
    ) -> [String] {
        guard limit > 0, maximumTermLength > 0 else { return [] }
        var seen = Set<String>()
        var terms: [String] = []
        for component in value.components(separatedBy: CharacterSet(charactersIn: ",;\n")) {
            let term = component.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !term.isEmpty, term.count <= maximumTermLength else { continue }
            let key = term.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: Locale(identifier: "de_DE"),
            )
            if seen.insert(key).inserted {
                terms.append(term)
            }
            if terms.count == limit {
                break
            }
        }
        return terms
    }
}
