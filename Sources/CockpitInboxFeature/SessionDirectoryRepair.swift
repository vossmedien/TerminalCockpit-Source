import CoreDomain
import Darwin
import Foundation
import PersistenceAPI
import ProjectFeature
import SessionInsightFeature

/// Repair changes one stopped session's saved descriptor, never a checkout or another process.
/// Its owner checks that exact session/runtime again after these off-main repository reads.
public enum SessionDirectoryRepair {
    public static func validate(old: String, target: URL, root: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: target.path, isDirectory: &isDirectory), isDirectory.boolValue,
              SessionInsightCaller.contains(root.path, target.path),
              let projectGit = CheckoutStatusProbe.status(of: root.path),
              let targetGit = CheckoutStatusProbe.status(of: target.path),
              projectGit.commonDirectory == targetGit.commonDirectory else { return false }
        if FileManager.default.fileExists(atPath: old),
           CheckoutStatusProbe.status(of: old)?.commonDirectory != projectGit.commonDirectory {
            return false
        }
        return true
    }

    public static func unchanged(_ selected: String, rootPath: String, target: URL, root: URL) -> Bool {
        SessionInsightCaller.standardized(selected) == SessionInsightCaller.standardized(target.path)
            && SessionInsightCaller.standardized(rootPath) == SessionInsightCaller.standardized(root.path)
            && FileManager.default.fileExists(atPath: target.path)
    }

    public static func processDirectory(_ pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.hasPrefix("/") ? path : nil
    }
}
