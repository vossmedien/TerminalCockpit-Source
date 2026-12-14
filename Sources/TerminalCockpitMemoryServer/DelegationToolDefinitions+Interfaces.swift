import SessionInsightFeature

/// Optional interface lines of `cockpit_delegate` (plan interfaces, ADR 0040).
extension DelegationToolDefinitions {
    static var interfaceProperties: [String: Any] {
        func lines(_ description: String) -> [String: Any] {
            ["type": "array", "items": ["type": "string"], "description": description]
        }
        return [
            "provides": lines("Optional: Schnittstellen, die dieser Worker liefert, je Zeile \"Name: Form/Bedeutung\""),
            "requires": lines("Optional: Schnittstellen anderer Teilaufträge, die er voraussetzt (gleiches Format)"),
        ]
    }
}
