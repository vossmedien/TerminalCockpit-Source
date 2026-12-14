import CodexRuntime
import Darwin
import Foundation

struct BenchmarkProcessRow: Equatable, Hashable, Sendable {
    let processIdentifier: Int32
    let parentIdentifier: Int32
    let groupIdentifier: Int32
    let startIdentity: BenchmarkProcessStartIdentity?
    let executablePath: String?
    let rssKilobytes: Int?
    let cpuTimeSeconds: Double?

    init(
        processIdentifier: Int32,
        parentIdentifier: Int32,
        groupIdentifier: Int32,
        startIdentity: BenchmarkProcessStartIdentity? = nil,
        executablePath: String? = nil,
        rssKilobytes: Int? = nil,
        cpuTimeSeconds: Double? = nil,
    ) {
        self.processIdentifier = processIdentifier
        self.parentIdentifier = parentIdentifier
        self.groupIdentifier = groupIdentifier
        self.startIdentity = startIdentity
        self.executablePath = executablePath
        self.rssKilobytes = rssKilobytes
        self.cpuTimeSeconds = cpuTimeSeconds
    }
}

struct BenchmarkProcessStartIdentity: Equatable, Hashable, Sendable {
    let seconds: UInt64
    let microseconds: UInt64

    static func capture(_ processIdentifier: Int32) -> Self? {
        var info = proc_bsdinfo()
        let expected = Int32(MemoryLayout<proc_bsdinfo>.size)
        let captured = proc_pidinfo(
            processIdentifier,
            PROC_PIDTBSDINFO,
            0,
            &info,
            expected,
        )
        guard captured == expected else { return nil }
        return Self(seconds: info.pbi_start_tvsec, microseconds: info.pbi_start_tvusec)
    }
}

struct BenchmarkTrackedProcess: Equatable, Hashable, Sendable {
    let processIdentifier: Int32
    let groupIdentifier: Int32
    let startIdentity: BenchmarkProcessStartIdentity
    let executablePath: String
}

struct BenchmarkProcessSignalTargets: Equatable, Sendable {
    let groupLeaders: Set<BenchmarkTrackedProcess>
    let processes: Set<BenchmarkTrackedProcess>
}

protocol BenchmarkProcessListing: Sendable {
    func rows() async throws -> [BenchmarkProcessRow]
}

struct SystemBenchmarkProcessLister: BenchmarkProcessListing {
    let executor: any CodexProcessExecuting

    init(executor: any CodexProcessExecuting = CodexProcessExecutor()) {
        self.executor = executor
    }

    func rows() async throws -> [BenchmarkProcessRow] {
        let result = try await executor.run(
            executable: URL(filePath: "/bin/ps"),
            arguments: ["-ww", "-axo", "pid=,ppid=,pgid=,rss=,time=,comm="],
            environment: ["PATH": "/usr/bin:/bin"],
            timeout: .seconds(5),
        )
        guard result.status == 0, result.stderr.isEmpty,
              let text = String(data: result.stdout, encoding: .utf8)
        else {
            throw BenchmarkProcessTreeError.processListCommandFailed
        }
        let lines = text.split(separator: "\n")
        let rows = lines.compactMap(Self.parse)
        guard rows.count == lines.count else { throw BenchmarkProcessTreeError.processListParseFailed }
        return rows
    }

    static func parse(_ line: Substring) -> BenchmarkProcessRow? {
        let fields = line.split(maxSplits: 5, whereSeparator: \.isWhitespace)
        guard fields.count == 6,
              let process = Int32(fields[0]),
              let parent = Int32(fields[1]),
              let group = Int32(fields[2]),
              let rss = Int(fields[3]),
              let cpuTime = parseCPUTime(fields[4]),
              process > 0, parent >= 0, group > 0, rss >= 0,
              cpuTime.isFinite, cpuTime >= 0
        else {
            return nil
        }
        return BenchmarkProcessRow(
            processIdentifier: process,
            parentIdentifier: parent,
            groupIdentifier: group,
            executablePath: String(fields[5]),
            rssKilobytes: rss,
            cpuTimeSeconds: cpuTime,
        )
    }

    private static func parseCPUTime(_ value: Substring) -> Double? {
        let parts = value.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3,
              let seconds = Double(parts[parts.count - 1]),
              let minutes = Double(parts[parts.count - 2])
        else {
            return nil
        }
        let hours: Double
        if parts.count == 3 {
            let dayAndHour = parts[0].split(separator: "-", omittingEmptySubsequences: false)
            if dayAndHour.count == 2,
               let days = Double(dayAndHour[0]),
               let hour = Double(dayAndHour[1]) {
                hours = days * 24 + hour
            } else if dayAndHour.count == 1, let hour = Double(dayAndHour[0]) {
                hours = hour
            } else {
                return nil
            }
        } else {
            hours = 0
        }
        return hours * 3600 + minutes * 60 + seconds
    }
}

enum BenchmarkProcessExecutablePath {
    static func capture(_ processIdentifier: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let count = proc_pidpath(processIdentifier, &buffer, UInt32(buffer.count))
        guard count > 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8)
    }
}
