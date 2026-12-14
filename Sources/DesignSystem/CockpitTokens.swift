import CoreGraphics

public enum CockpitSpacing {
    public static let xSmall: CGFloat = 4
    public static let small: CGFloat = 8
    public static let medium: CGFloat = 12
    public static let large: CGFloat = 16
    public static let xLarge: CGFloat = 24
    public static let xxLarge: CGFloat = 32
}

public enum CockpitRadius {
    public static let control: CGFloat = 8
    public static let tile: CGFloat = 12
    public static let panel: CGFloat = 16
}

public enum CockpitLayout {
    public static let minimumInteractiveSize: CGFloat = 28
    public static let compactSidebarWidth: CGFloat = 58
    public static let expandedSidebarWidth: CGFloat = 244
    public static let minimumWindowWidth: CGFloat = 760
    public static let minimumWindowHeight: CGFloat = 520
    public static let minimumTileWidth: CGFloat = 280
}
