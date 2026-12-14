import Foundation
#if os(macOS)
    import AudioToolbox
    import CoreAudio
#endif

/// Where spoken answers go. On 28.09. every answer was played into a muted default output, and a
/// multi-output device muted the app by a tap; the conversation gave no hint at all.
struct VoiceOutputRoute: Equatable {
    var name: String
    var isMuted: Bool
    var volume: Float?
    var isAggregate: Bool

    /// A hint for the conversation window, or nil when the route should be audible.
    var notice: String? {
        if isMuted {
            return "Der Ausgang „\(name)“ ist stummgeschaltet. Antworten sind nicht zu hören."
        }
        if let volume, volume < 0.05 {
            return "Der Ausgang „\(name)“ ist fast lautlos. Bitte die Lautstärke erhöhen."
        }
        if isAggregate {
            return "Der Ton geht an „\(name)“. Ist nichts zu hören, prüfe dort Terminal Cockpit."
        }
        return nil
    }

    #if os(macOS)
        static func current() -> Self? {
            var device = AudioObjectID(kAudioObjectUnknown)
            guard read(
                AudioObjectID(kAudioObjectSystemObject),
                kAudioHardwarePropertyDefaultOutputDevice,
                into: &device,
            ),
                device != kAudioObjectUnknown
            else { return nil }
            var name: Unmanaged<CFString>?
            _ = read(device, kAudioObjectPropertyName, into: &name)
            var muted: UInt32 = 0
            let hasMute = read(device, kAudioDevicePropertyMute, scope: kAudioDevicePropertyScopeOutput, into: &muted)
            var volume: Float32 = 0
            let hasVolume = read(
                device, kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                scope: kAudioDevicePropertyScopeOutput, into: &volume,
            )
            var transport: UInt32 = 0
            _ = read(device, kAudioDevicePropertyTransportType, into: &transport)
            return .init(
                name: (name?.takeRetainedValue() as String?) ?? "Standardausgang",
                isMuted: hasMute && muted != 0, volume: hasVolume ? volume : nil,
                isAggregate: transport == kAudioDeviceTransportTypeAggregate,
            )
        }

        private static func read<Value>(
            _ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, into value: inout Value,
        ) -> Bool {
            var address = AudioObjectPropertyAddress(
                mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain,
            )
            guard AudioObjectHasProperty(object, &address) else { return false }
            var size = UInt32(MemoryLayout<Value>.size)
            return withUnsafeMutableBytes(of: &value) { bytes in
                guard let base = bytes.baseAddress else { return false }
                return AudioObjectGetPropertyData(object, &address, 0, nil, &size, base) == noErr
            }
        }
    #endif
}
