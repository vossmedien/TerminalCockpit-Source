import CoreFoundation
import Foundation

/// Reversible operational switch. Sampling continues; only RAM-based start/park decisions stop.
public enum HostMemoryAdmissionPolicy {
    public static let key = "CockpitRAMAdmissionEnabled"
    private static let domain = "de.exampleorg.TerminalCockpit"

    public static var isEnabled: Bool {
        let domain = domain as CFString
        CFPreferencesAppSynchronize(domain)
        return CFPreferencesCopyAppValue(key as CFString, domain) as? Bool ?? true
    }
}
