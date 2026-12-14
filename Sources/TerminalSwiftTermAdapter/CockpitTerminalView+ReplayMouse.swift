import Foundation

extension CockpitTerminalView {
    static func isFocusReport(_ data: ArraySlice<UInt8>) -> Bool {
        data.elementsEqual([0x1B, 0x5B, 0x49]) || data.elementsEqual([0x1B, 0x5B, 0x4F])
    }

    static func isMouseReport(_ data: ArraySlice<UInt8>) -> Bool {
        let bytes = Array(data)
        guard bytes.starts(with: [0x1B, 0x5B]), bytes.count >= 3 else { return false }
        // X10/UTF8 mouse reports begin CSI M; SGR/SGR-pixel begin CSI <.
        if bytes[2] == 0x4D {
            return true
        }
        guard bytes[2] == 0x3C, let last = bytes.last, last == 0x4D || last == 0x6D else { return false }
        return bytes.dropFirst(3).dropLast().allSatisfy { (0x30 ... 0x39).contains($0) || $0 == 0x3B }
    }
}
