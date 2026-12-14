import CodexAppServerProtocol

enum HandoffItem {
    static let marker = "TERMINAL_COCKPIT_M03_HANDOFF"
    static let sourceMarker = "TERMINAL_COCKPIT_M03_SOURCE"

    static var value: JSONValue {
        message(text: marker)
    }

    static var sourceValue: JSONValue {
        message(text: sourceMarker)
    }

    private static func message(text: String) -> JSONValue {
        .object([
            "type": .string("message"),
            "role": .string("user"),
            "content": .array([
                .object([
                    "type": .string("input_text"),
                    "text": .string(text),
                ]),
            ]),
        ])
    }
}
