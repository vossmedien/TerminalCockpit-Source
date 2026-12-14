import Foundation
import SwiftUI

/// Bridges folders opened through the system (Dock, Finder, `open -a`) into the primary window.
public enum CockpitExternalOpen {
    public static let foldersNotification = Notification.Name("TerminalCockpitOpenFolders")
    public static let urlsKey = "urls"
}
