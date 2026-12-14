import Foundation

/// The quality gate of a workflow task, recorded from the dashboard: what the Mac's task forms wrote
/// (assessment of a criterion, evidence of a stage, named acceptance, review order, taking over a returned
/// review, reading the task's contract document again).
public struct LeitstandTaskCommand: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable {
        case assess = "task.assess", evidence = "task.evidence", accept = "task.accept", review = "task.review"
        case verifyReview = "task.verifyReview", refresh = "task.refresh"
    }

    public var kind: Kind
    public var taskID: String
    /// The form's text fields by name, trimmed and bounded. An empty optional one is absent.
    public var fields: [String: String]
    public var independent = false
    /// The revision of the review package the browser showed (`verifyReview`).
    public var revision: Int?
    public var files: [String] = []
    public var criteria: [String] = []

    public init(kind: Kind, taskID: String, fields: [String: String]) {
        self.kind = kind
        self.taskID = taskID
        self.fields = fields
    }
}

extension LeitstandTaskCommand {
    /// Bytes, wide enough for the forms' 2000 characters; the words themselves are bounded where they
    /// are recorded (`WorkflowTaskMetadata.validate`).
    static let maximumFieldBytes = 8000
    /// What `createReviewPackage` keeps of a line; a longer one is refused here, not dropped there.
    static let maximumLineBytes = 1000

    private static let required: [Kind: [String]] = [
        .assess: ["contract", "criterionID", "status", "candidate", "environment", "evidence", "summary"],
        .evidence: ["contract", "stage", "reference", "candidate", "method"],
        .accept: ["contract", "acceptedBy", "candidate", "note"],
        .review: ["contract", "reviewerSessionID", "stage", "candidate"],
        .verifyReview: ["packageID"],
    ]
    private static let optional: [Kind: [String]] = [.evidence: ["environment", "summary", "attestation"]]

    /// Nil for a missing, empty, overlong or mistyped argument: the command is malformed.
    static func parse(_ kind: Kind, _ args: [String: Any]) -> LeitstandTaskCommand? {
        guard let taskID = field(args["taskID"]), UUID(uuidString: taskID) != nil else { return nil }
        var command = LeitstandTaskCommand(kind: kind, taskID: taskID, fields: [:])
        for name in required[kind] ?? [] {
            guard let value = field(args[name]) else { return nil }
            command.fields[name] = value
        }
        for name in optional[kind] ?? [] where args[name] != nil {
            guard let raw = args[name] as? String, raw.utf8.count <= maximumFieldBytes else { return nil }
            command.fields[name] = field(raw)
        }
        return extras(of: command, args)
    }

    /// What is no text field: the evidence's flag, the review package's revision, a review order's lines.
    private static func extras(of parsed: LeitstandTaskCommand, _ args: [String: Any]) -> LeitstandTaskCommand? {
        var command = parsed
        switch command.kind {
        case .evidence:
            guard let raw = args["independent"] else { break }
            guard let flag = raw as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return nil }
            command.independent = flag.boolValue
        case .verifyReview:
            guard let number = args["revision"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let revision = Int(exactly: number.doubleValue), revision >= 0 else { return nil }
            command.revision = revision
        case .review:
            guard let criteria = lines(args["criteria"], limit: 12), !criteria.isEmpty,
                  let files = lines(args["files"] ?? [String](), limit: 10) else { return nil }
            (command.criteria, command.files) = (criteria, files)
        case .assess, .accept, .refresh:
            break
        }
        return command
    }

    private static func field(_ raw: Any?) -> String? {
        guard let text = raw as? String, text.utf8.count <= maximumFieldBytes else { return nil }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// A list of lines; blank ones are dropped, an overlong one or too many make the command malformed.
    private static func lines(_ raw: Any?, limit: Int) -> [String]? {
        guard let list = raw as? [Any] else { return nil }
        var result: [String] = []
        for entry in list {
            guard let text = entry as? String, text.utf8.count <= maximumLineBytes else { return nil }
            let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !line.isEmpty {
                result.append(line)
            }
        }
        return result.count <= limit ? result : nil
    }
}
