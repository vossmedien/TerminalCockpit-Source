import SwiftUI

public enum CockpitMotion {
    public static func standard(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .snappy(duration: 0.22, extraBounce: 0)
    }
}
