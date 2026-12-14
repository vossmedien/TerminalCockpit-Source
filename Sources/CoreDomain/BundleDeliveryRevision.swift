import Foundation

/// The delivery proof a built app bundle carries: its build number and the source commit it was
/// built from (`CockpitSourceRevision`, written by `Scripts/build-release.sh`).
public struct BundleDeliveryRevision: Equatable, Sendable {
    public static let revisionKey = "CockpitSourceRevision"

    public let build: String?
    /// Empty or absent stays nil: an unset value means "unknown", never an error.
    public let revision: String?

    public init(build: String?, revision: String?) {
        self.build = build
        self.revision = revision?.isEmpty == true ? nil : revision
    }

    public var shortRevision: String? {
        revision.map { String($0.prefix(7)) }
    }

    /// Reads the keys from `<bundle>/Contents/Info.plist`; nil when the bundle has no readable Info.plist.
    public static func read(bundleURL: URL) -> BundleDeliveryRevision? {
        let plist = bundleURL.appending(path: "Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return nil }
        return BundleDeliveryRevision(
            build: info["CFBundleVersion"] as? String,
            revision: (info[revisionKey] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
        )
    }
}
