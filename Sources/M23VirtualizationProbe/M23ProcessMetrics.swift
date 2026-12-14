import Foundation

struct M23ProcessMetric: Sendable {
    let cpuPercent: Double
    let rssKilobytes: Int
}

enum M23ProcessMetrics {
    static func sample() async -> M23ProcessMetric? {
        await Task.detached {
            let process = Process()
            let output = Pipe()
            process.executableURL = URL(fileURLWithPath: "/bin/ps")
            process.arguments = ["-p", "\(ProcessInfo.processInfo.processIdentifier)", "-o", "%cpu=,rss="]
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            do { try process.run() } catch { return nil }
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            let values = (String(data: data, encoding: .utf8) ?? "")
                .split(whereSeparator: \.isWhitespace)
            guard values.count == 2,
                  let cpu = Double(values[0]),
                  let rss = Int(values[1])
            else { return nil }
            return M23ProcessMetric(cpuPercent: cpu, rssKilobytes: rss)
        }.value
    }
}

@MainActor
final class M23HangMonitor {
    private let intervalMilliseconds = 10.0
    private var lastTick = DispatchTime.now().uptimeNanoseconds
    private var running = false
    private(set) var maximumDelayMilliseconds = 0.0
    private(set) var delaysOver100Milliseconds = 0

    func start() {
        running = true
        lastTick = DispatchTime.now().uptimeNanoseconds
        schedule()
    }

    func stop() {
        running = false
    }

    private func schedule() {
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak self] in
            MainActor.assumeIsolated { self?.tick() }
        }
    }

    private func tick() {
        guard running else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        let delay = max(0, Double(now - lastTick) / 1_000_000 - intervalMilliseconds)
        maximumDelayMilliseconds = max(maximumDelayMilliseconds, delay)
        if delay > 100 {
            delaysOver100Milliseconds += 1
        }
        lastTick = now
        schedule()
    }
}
