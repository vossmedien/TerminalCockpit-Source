import CompanionFeature
import Foundation

/// Where the Mac keeps pictures sent from the iPhone, for composition outside AppShell.
public enum CockpitCompanionPictures {
    public static var directory: URL {
        CompanionImageInbox.standard.directory
    }
}
