#if os(macOS)
    import Foundation
    import LeitstandFeature

    /// Read-only probe of the VPS rollout log for the hourly report (TC#420). One fixed command, no arguments from
    /// outside: the tail of the rotated and the current `/var/log/vps-rollouts.jsonl` (owner, exit code, times only).
    /// The `ssh` process runs on a utility queue, never on the main actor (`Scripts/check-ui-thread-io.sh`).
    /// macOS only: the iPhone app links this adapter too, and `Process` does not exist on iOS.
    public enum LeitstandDeployProbe {
        /// Hetzner VPS (hosting-access); the user's own SSH configuration supplies the key and multiplexing.
        static let destination = "root@46.225.219.193"
        /// The current log must be readable (otherwise exit 3, so "unreadable" never looks like "no deploys");
        /// the rotated one may be missing.
        static let remoteCommand = "f=/var/log/vps-rollouts.jsonl; [ -r \"$f\" ] || exit 3; "
            + "{ cat \"$f.1\" 2>/dev/null; cat \"$f\"; } | tail -n 400"
        static let timeout: TimeInterval = 12

        static func arguments() -> [String] {
            [
                "-o", "BatchMode=yes", "-o", "ConnectTimeout=8",
                "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
                destination, remoteCommand,
            ]
        }

        /// Rows for the `deploys` area; `read` is replaceable so the mapping is testable without a network.
        public static func rows(
            now: Date, read: @Sendable () async -> String? = { await readLog() },
        ) async -> [any LeitstandRow] {
            await VPSRolloutLog.rows(fromJSONL: read(), now: now)
        }

        /// The log text, or nil when ssh failed or ran past the timeout. Output is never logged.
        public static func readLog() async -> String? {
            await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: run())
                }
            }
        }

        private static func run() -> String? {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            process.arguments = arguments()
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            defer { try? output.fileHandleForReading.close() }
            do {
                try process.run()
            } catch {
                return nil
            }
            let watchdog = DispatchWorkItem {
                if process.isRunning {
                    process.terminate()
                }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: watchdog)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            watchdog.cancel()
            return process.terminationStatus == 0 ? String(bytes: data, encoding: .utf8) : nil
        }
    }
#endif
