import CryptoKit
import Darwin
import Foundation
import SessionFeature

public actor RuntimeHandoffFileWriter: RuntimeHandoffWriting {
    public static let shared = RuntimeHandoffFileWriter(files: .standard)
    let files: RuntimeSwitchPrivateFiles

    init(files: RuntimeSwitchPrivateFiles) {
        self.files = files
    }

    public func write(_ package: RuntimeHandoffPackage, journal: RuntimeJournalSnapshot) throws -> RuntimeHandoffFile {
        guard package.source.sessionID == journal.sessionID, package.journalSequence == journal.sequence,
              package.deltaAfter <= journal.sequence,
              journal.segments.contains(where: { $0 == package.source }),
              journal.cursor(for: package.source)?.complete == true else { throw RuntimeJournalError.bindingChanged }
        return try files.locked(session: journal.sessionID.rawValue) { directory in
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            let manifest = try encoder.encode(package)
            let digest = SHA256.hash(data: manifest).map { String(format: "%02x", $0) }.joined()
            let stem = "handoff-\(package.requestID.uuidString.lowercased())-\(digest)"
            let result = RuntimeHandoffFile(
                manifest: directory.appending(path: stem + ".json"),
                instructions: directory.appending(path: stem + ".md"),
                journal: directory.appending(path: stem + "-journal.md"), digest: digest,
            )
            try writeOnce(Data(Self.render(journal).utf8), to: result.journal)
            try writeOnce(manifest, to: result.manifest)
            try writeOnce(Data(package.markdown(journal: result.journal, digest: digest).utf8), to: result.instructions)
            return result
        }
    }

    private func writeOnce(_ bytes: Data, to url: URL) throws {
        if FileManager.default.fileExists(atPath: url.path) {
            let fd = try files.openPrivate(url, flags: O_RDONLY)
            defer { close(fd) }
            guard try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() == bytes else {
                throw RuntimeJournalError.invalidLog
            }
            return
        }
        try files.write(bytes, to: url)
    }

    static func render(_ journal: RuntimeJournalSnapshot) -> String {
        var text = "# Sichtbarer Sessionverlauf\n\nLogische Session: \(journal.sessionID.rawValue.uuidString).\n"
        var segmentID: UUID?
        for record in journal.entries {
            guard let entry = record.entry else { continue }
            if segmentID != record.segment.id {
                segmentID = record.segment.id
                text += "\n## Segment \(record.segment.id.uuidString.lowercased()) · "
                    + "\(record.segment.target.provider.rawValue) · \(record.segment.target.model)\n"
                text += "Nativer Thread: \(record.segment.threadID)\n"
            }
            text += "\n### Sequenz \(record.sequence) · \(entry.kind.rawValue) · \(entry.nativeID)\n\n"
            text += entry.text + "\n"
        }
        for segment in journal.segments {
            if let gap = journal.cursor(for: segment)?.gap {
                text += "\nAbdeckungslücke in Segment \(segment.id.uuidString): \(gap)\n"
            }
        }
        return text
    }
}
