import CodexAppServerProtocol
import CoreDomain
import OrchestrationFeature

extension CodexOrchestrationRuntime {
    static let assessmentSchema: JSONValue = .object([
        "type": .string("object"),
        "additionalProperties": .bool(false),
        "properties": .object([
            "findings": .object([
                "type": .string("array"),
                "items": .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "properties": .object([
                        "taskID": .object(["type": .string("string"), "format": .string("uuid")]),
                        "status": .object([
                            "type": .string("string"),
                            "enum": .array(OrchestrationTaskStatus.allCases.map { .string($0.rawValue) }),
                        ]),
                        "summary": .object(["type": .string("string")]),
                        "reason": .object(["type": .string("string")]),
                        "proposal": nullableString,
                        "model": nullableString,
                        "effort": nullableString,
                        "evidence": .object([
                            "type": .string("array"),
                            "items": .object(["type": .string("string")]),
                        ]),
                        "effectiveActionIDs": nullableUUIDArray,
                        "delegation": delegationSchema,
                        "wrapUp": .object(["type": .string("boolean")]),
                        "answersQuestion": .object(["type": .string("boolean")]),
                        "userQuestion": nullableString,
                        "userQuestionReason": .object([
                            "type": .array([.string("string"), .string("null")]),
                            "enum": .array(OrchestrationUserQuestionReason.allCases
                                .map { .string($0.rawValue) } + [.null]),
                        ]),
                        "suggestedOptions": suggestedOptionsSchema,
                    ]),
                    "required": .array([
                        "taskID", "status", "summary", "reason", "proposal", "model", "effort", "evidence",
                        "effectiveActionIDs", "delegation", "wrapUp", "answersQuestion", "userQuestion",
                        "userQuestionReason", "suggestedOptions",
                    ].map(JSONValue.string)),
                ]),
            ]),
            "reply": nullableString,
        ]),
        "required": .array([.string("findings"), .string("reply")]),
    ])

    static var delegationSchema: JSONValue {
        .object([
            "type": .array([.string("object"), .string("null")]),
            "additionalProperties": .bool(false),
            "properties": .object([
                "title": .object(["type": .string("string")]),
                "model": nullableString,
                "effort": nullableString,
                "independentWork": independentWorkSchema,
                "additionalIndependentWork": independentWorkSchema,
            ]),
            "required": .array(["title", "model", "effort", "independentWork", "additionalIndependentWork"]
                .map(JSONValue.string)),
        ])
    }

    static var independentWorkSchema: JSONValue {
        .object([
            "type": .array([.string("object"), .string("null")]),
            "additionalProperties": .bool(false),
            "properties": .object([
                "goal": boundedString(8000), "instruction": boundedString(16000),
                "sources": boundedLines, "expectedReturn": boundedString(2000),
                "writes": .object(["type": .string("boolean")]),
                "contract": .object([
                    "type": .string("object"), "additionalProperties": .bool(false),
                    "properties": .object([
                        "abnahme": boundedLines, "dateien": boundedLines, "nicht_ziele": boundedLines,
                        "pruefbudget": boundedString(1000), "stopp": boundedString(2000),
                    ]),
                    "required": .array(["abnahme", "dateien", "nicht_ziele", "pruefbudget", "stopp"]
                        .map(JSONValue.string)),
                ]),
            ]),
            "required": .array(["goal", "instruction", "sources", "expectedReturn", "writes", "contract"]
                .map(JSONValue.string)),
        ])
    }

    /// Answers for an open question without options of its own (`OrchestrationSuggestedAnswers`).
    static var suggestedOptionsSchema: JSONValue {
        .object([
            "type": .array([.string("array"), .string("null")]),
            "minItems": .number(Double(OrchestrationSuggestedAnswers.count.lowerBound)),
            "maxItems": .number(Double(OrchestrationSuggestedAnswers.count.upperBound)),
            "items": boundedString(OrchestrationSuggestedAnswers.maximumLength),
        ])
    }

    static func boundedString(_ maximum: Int) -> JSONValue {
        .object(["type": .string("string"), "minLength": .number(1), "maxLength": .number(Double(maximum))])
    }

    static var boundedLines: JSONValue {
        .object([
            "type": .string("array"), "minItems": .number(1), "maxItems": .number(12),
            "items": boundedString(1000),
        ])
    }

    static var nullableString: JSONValue {
        .object(["type": .array([.string("string"), .string("null")])])
    }

    static var nullableUUIDArray: JSONValue {
        .object([
            "type": .array([.string("array"), .string("null")]),
            "items": .object(["type": .string("string"), "format": .string("uuid")]),
        ])
    }
}
