import Darwin
import Foundation

/// Inspects running `TerminalCockpitMemoryServer` helpers for stale processes from older/removed bundles (TC#310).
public extension ReleaseChannelStatus {
    static let defaultInstalledHelperPath =
        "/Applications/Terminal Cockpit.app/Contents/Helpers/TerminalCockpitMemoryServer"

    struct MemoryHelperProcess: Equatable, Sendable {
        public let pid: Int32
        public let executablePath: String?
        public let livePath: String?
        public let regionPath: String?
        public let device: UInt64?
        public let inode: UInt64?

        public init(
            pid: Int32, executablePath: String?, livePath: String?, regionPath: String?,
            device: UInt64?, inode: UInt64?,
        ) {
            self.pid = pid
            self.executablePath = executablePath
            self.livePath = livePath
            self.regionPath = regionPath
            self.device = device
            self.inode = inode
        }
    }

    static func isStaleMemoryHelper(
        _ process: MemoryHelperProcess,
        currentHelperPath: String = defaultInstalledHelperPath,
        currentDevice: UInt64?,
        currentInode: UInt64?,
        applicationsDirectory: String = "/Applications",
    ) -> Bool {
        let names = [process.executablePath, process.livePath, process.regionPath].compactMap(\.self)
        guard names.contains(where: { URL(fileURLWithPath: $0).lastPathComponent == "TerminalCockpitMemoryServer" })
        else { return false }
        let appsPrefix = (applicationsDirectory as NSString).standardizingPath + "/"
        let inApps = names.contains { path in
            let std = (path as NSString).standardizingPath
            return std.hasPrefix(appsPrefix)
                || std.contains("/.Terminal Cockpit-rollback-")
                || std.contains("/.Terminal Cockpit-install.")
        }
        guard inApps else { return false }
        guard let live = process.livePath else { return true }
        let expected = URL(fileURLWithPath: currentHelperPath).resolvingSymlinksInPath().path
        let actual = URL(fileURLWithPath: live).resolvingSymlinksInPath().path
        if actual != expected {
            return true
        }
        if let currentDevice, let currentInode,
           let dev = process.device, let ino = process.inode,
           dev != currentDevice || ino != currentInode {
            return true
        }
        return false
    }

    static func staleMemoryHelperCount(currentHelperPath: String = defaultInstalledHelperPath) -> Int {
        let resolved = URL(fileURLWithPath: currentHelperPath).resolvingSymlinksInPath().path
        let applicationsDir = URL(fileURLWithPath: resolved)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().path
        let attrs = try? FileManager.default.attributesOfItem(atPath: resolved)
        let targetDev = (attrs?[.systemNumber] as? NSNumber)?.uint64Value
        let targetIno = (attrs?[.systemFileNumber] as? NSNumber)?.uint64Value
        return runningMemoryHelperProcesses().count {
            isStaleMemoryHelper(
                $0, currentHelperPath: resolved, currentDevice: targetDev, currentInode: targetIno,
                applicationsDirectory: applicationsDir,
            )
        }
    }

    private static func runningMemoryHelperProcesses() -> [MemoryHelperProcess] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: getuid())]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var table = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 32)
        size = table.count * stride
        guard sysctl(&mib, 4, &table, &size, nil, 0) == 0 else { return [] }
        return table.prefix(size / stride).compactMap { info -> MemoryHelperProcess? in
            let proc = info.kp_proc
            guard proc.p_pid > 1, proc.p_stat != SZOMB else { return nil }
            let comm = withUnsafeBytes(of: proc.p_comm) { bytes in
                String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8) ?? ""
            }
            guard comm.hasPrefix("TerminalCockpitM") else { return nil }
            let pid = proc.p_pid
            let execPath = executableArg0(pid: pid)
            let livePath = processLivePath(pid: pid)
            let region = regionInfo(pid: pid)
            return MemoryHelperProcess(
                pid: pid, executablePath: execPath, livePath: livePath, regionPath: region.path,
                device: region.device, inode: region.inode,
            )
        }
    }

    private static func processLivePath(pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        return String(bytes: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
    }

    private static func executableArg0(pid: Int32) -> String? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid], size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0 else { return nil }
        let start = MemoryLayout<Int32>.size
        var end = start
        while end < size, bytes[end] != 0 {
            end += 1
        }
        guard end > start else { return nil }
        return String(bytes: bytes[start ..< end], encoding: .utf8)
    }

    private static func regionInfo(pid: Int32) -> (path: String?, device: UInt64?, inode: UInt64?) {
        var info = proc_regionwithpathinfo()
        let size = Int32(MemoryLayout<proc_regionwithpathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDREGIONPATHINFO, 0, &info, size) == size else { return (nil, nil, nil) }
        let path = withUnsafeBytes(of: &info.prp_vip.vip_path) { bytes in
            String(bytes: bytes.prefix { $0 != 0 }, encoding: .utf8)
        }
        return (path, UInt64(info.prp_vip.vip_vi.vi_stat.vst_dev), UInt64(info.prp_vip.vip_vi.vi_stat.vst_ino))
    }
}
