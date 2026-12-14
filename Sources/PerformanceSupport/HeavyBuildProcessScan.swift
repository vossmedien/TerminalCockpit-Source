import Darwin
import Foundation

/// Finds heavy build and test processes of this user (`HeavyBuildRules`). One pass lists the process IDs,
/// reads the short name of each and the command line only of candidates, then their working folder and
/// their ancestors' command lines. Synchronous kernel reads: call it off the main actor, and only when the
/// host is already saturated (`HostCPUTicks`), not on every tick.
public enum HeavyBuildProcessScan {
    public static func scan() -> [HeavyBuildProcess] {
        let own = getpid()
        return allProcessIDs().compactMap { pid -> HeavyBuildProcess? in
            guard pid > 1, pid != own, let name = processName(pid),
                  HeavyBuildRules.candidateNames.contains(name),
                  let arguments = arguments(of: pid), let kind = HeavyBuildRules.kind(arguments: arguments),
                  let directory = workingDirectory(of: pid) else { return nil }
            let ancestors = ancestorIDs(of: pid).compactMap(Self.arguments(of:))
            guard !HeavyBuildRules.isSanctioned(ancestorArguments: ancestors) else { return nil }
            return HeavyBuildProcess(pid: pid, kind: kind, directory: directory)
        }
    }

    /// Whether `folder` holds a project manifest (`HeavyBuildRules.manifests`).
    public static func hasManifest(_ folder: String) -> Bool {
        HeavyBuildRules.manifests.contains { FileManager.default.fileExists(atPath: folder + "/" + $0) }
    }

    static func allProcessIDs() -> [Int32] {
        let capacity = proc_listallpids(nil, 0)
        guard capacity > 0 else { return [] }
        var pids = [Int32](repeating: 0, count: Int(capacity) + 64)
        let count = pids.withUnsafeMutableBytes {
            proc_listallpids($0.baseAddress, Int32($0.count))
        }
        return count > 0 ? Array(pids.prefix(Int(count))) : []
    }

    static func processName(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
        guard proc_name(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let length = buffer.firstIndex(of: 0) ?? buffer.count
        return String(bytes: buffer[..<length].map { UInt8(bitPattern: $0) }, encoding: .utf8)
    }

    static func workingDirectory(of pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.hasPrefix("/") ? path : nil
    }

    /// Parents up to launchd, at most `limit` steps.
    static func ancestorIDs(of pid: Int32, limit: Int = 12) -> [Int32] {
        var result: [Int32] = []
        var current = pid
        while result.count < limit {
            var info = proc_bsdinfo()
            let size = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(current, PROC_PIDTBSDINFO, 0, &info, size) == size else { break }
            let parent = Int32(info.pbi_ppid)
            guard parent > 1 else { break }
            result.append(parent)
            current = parent
        }
        return result
    }

    /// The command line of a process of this user; the environment behind it is never read.
    static func arguments(of pid: Int32) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else {
            return nil
        }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, u_int(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }
        return parsedArguments(Array(buffer.prefix(size)))
    }

    /// `KERN_PROCARGS2`: argc, the executable path, padding, then argc strings.
    static func parsedArguments(_ bytes: [UInt8]) -> [String]? {
        guard bytes.count > MemoryLayout<Int32>.size else { return nil }
        let count = bytes.prefix(4).enumerated().reduce(Int32(0)) { $0 | Int32($1.element) << (8 * $1.offset) }
        var index = 4
        while index < bytes.count, bytes[index] != 0 {
            index += 1
        }
        while index < bytes.count, bytes[index] == 0 {
            index += 1
        }
        var arguments: [String] = []
        while arguments.count < Int(count), index < bytes.count {
            let end = bytes[index...].firstIndex(of: 0) ?? bytes.count
            arguments.append(String(bytes: bytes[index ..< end], encoding: .utf8) ?? "")
            index = end + 1
        }
        return arguments.count == Int(count) ? arguments : nil
    }
}
