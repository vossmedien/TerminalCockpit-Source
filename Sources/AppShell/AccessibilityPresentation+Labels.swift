import Foundation

/// Pure texts for the accessibility tree of the main window (TC#362, findings A4-A7 of MT-02). What the
/// tree says is decided here, so a label can be tested without a window.
extension AccessibilityPresentation {
    /// A quota line as one label: account, remaining share and reset, never only the account name.
    static func usageLine(summary: String, note: String?) -> String {
        [summary, note].compactMap(\.self).joined(separator: ", ").replacingOccurrences(of: "\n", with: ", ")
    }

    /// A header counter such as "35 sichtbar".
    static func counter(_ value: Int, title: String) -> String {
        "\(value) \(title)"
    }

    /// The tile header's project and folder, as one readable label.
    static func tileProject(project: String, path: String) -> String {
        String(localized: "Projekt \(project), Startverzeichnis \(path)", bundle: .main)
    }

    /// A sidebar project row: name, status and how many sessions, not every session's name.
    static func projectRow(name: String, status: String, sessionCount: Int) -> String {
        guard sessionCount > 1 else { return "\(name), \(status)" }
        let sessions = String(localized: "\(sessionCount) Sessions", bundle: .main)
        return "\(name), \(status), \(sessions)"
    }
}
