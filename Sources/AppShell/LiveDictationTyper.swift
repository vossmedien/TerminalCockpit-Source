import CoreDomain
import Foundation

/// Types a dictation into a session's terminal while it is spoken. Each new hypothesis only sends
/// the difference to what is already on screen: backspaces for characters the recognizer took
/// back, then the new ending. Nothing leaves the input line; Enter is never typed here.
struct LiveDictationTyper: Equatable {
    static let backspace: UInt8 = 0x7F
    /// The session the text went to, so a cancelled dictation can be taken back there.
    private(set) var sessionID: SessionID?
    private(set) var typed = ""

    var isEmpty: Bool {
        typed.isEmpty
    }

    /// The bytes that turn what was typed into `text` in `sessionID`'s input line.
    mutating func payload(showing text: String, in sessionID: SessionID) -> Data {
        if self.sessionID != sessionID {
            typed = ""
            self.sessionID = sessionID
        }
        let current = Array(typed)
        let wanted = Array(text)
        let common = zip(current, wanted).prefix { $0 == $1 }.count
        var payload = Data(repeating: Self.backspace, count: current.count - common)
        payload.append(Data(String(wanted[common...]).utf8))
        typed = text
        return payload
    }

    /// Removes everything typed so far, for a dictation the user discarded.
    mutating func erase() -> (sessionID: SessionID, payload: Data)? {
        guard let sessionID, !typed.isEmpty else {
            reset()
            return nil
        }
        let payload = Data(repeating: Self.backspace, count: typed.count)
        reset()
        return (sessionID, payload)
    }

    mutating func reset() {
        typed = ""
        sessionID = nil
    }
}
