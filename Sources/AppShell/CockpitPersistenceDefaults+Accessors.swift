import Foundation

/// Every `UserDefaults` accessor the app uses, routed: a business key reads and writes its region,
/// any other key goes to `.standard` unchanged. The typed getters convert like `UserDefaults` does,
/// so a reader cannot tell where the value lives.
extension CockpitPersistenceDefaults {
    override func object(forKey defaultName: String) -> Any? {
        storedValue(defaultName)
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        guard isBusiness(defaultName) else {
            fallback.set(value, forKey: defaultName)
            return
        }
        store(value, forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        guard isBusiness(defaultName) else {
            fallback.removeObject(forKey: defaultName)
            return
        }
        store(nil, forKey: defaultName)
    }

    override func value(forKey key: String) -> Any? {
        storedValue(key)
    }

    override func setValue(_ value: Any?, forKey key: String) {
        set(value, forKey: key)
    }

    override func string(forKey defaultName: String) -> String? {
        guard isBusiness(defaultName) else { return fallback.string(forKey: defaultName) }
        let value = storedValue(defaultName)
        return value as? String ?? (value as? NSNumber)?.stringValue
    }

    override func array(forKey defaultName: String) -> [Any]? {
        guard isBusiness(defaultName) else { return fallback.array(forKey: defaultName) }
        return storedValue(defaultName) as? [Any]
    }

    override func dictionary(forKey defaultName: String) -> [String: Any]? {
        guard isBusiness(defaultName) else { return fallback.dictionary(forKey: defaultName) }
        return storedValue(defaultName) as? [String: Any]
    }

    override func data(forKey defaultName: String) -> Data? {
        guard isBusiness(defaultName) else { return fallback.data(forKey: defaultName) }
        return storedValue(defaultName) as? Data
    }

    override func stringArray(forKey defaultName: String) -> [String]? {
        guard isBusiness(defaultName) else { return fallback.stringArray(forKey: defaultName) }
        return storedValue(defaultName) as? [String]
    }

    override func integer(forKey defaultName: String) -> Int {
        guard isBusiness(defaultName) else { return fallback.integer(forKey: defaultName) }
        return number(defaultName)?.intValue ?? 0
    }

    override func float(forKey defaultName: String) -> Float {
        guard isBusiness(defaultName) else { return fallback.float(forKey: defaultName) }
        return number(defaultName)?.floatValue ?? 0
    }

    override func double(forKey defaultName: String) -> Double {
        guard isBusiness(defaultName) else { return fallback.double(forKey: defaultName) }
        return number(defaultName)?.doubleValue ?? 0
    }

    override func bool(forKey defaultName: String) -> Bool {
        guard isBusiness(defaultName) else { return fallback.bool(forKey: defaultName) }
        if let string = storedValue(defaultName) as? String {
            return ["yes", "true", "1"].contains(string.lowercased())
        }
        return number(defaultName)?.boolValue ?? false
    }

    override func url(forKey defaultName: String) -> URL? {
        guard isBusiness(defaultName) else { return fallback.url(forKey: defaultName) }
        let value = storedValue(defaultName)
        if let path = value as? String {
            return URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        }
        let data = value as? Data
        return data.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSURL.self, from: $0) }.map { $0 as URL }
    }

    override func set(_ value: Int, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ value: Float, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ value: Double, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ value: Bool, forKey defaultName: String) {
        set(NSNumber(value: value), forKey: defaultName)
    }

    override func set(_ url: URL?, forKey defaultName: String) {
        guard isBusiness(defaultName) else {
            fallback.set(url, forKey: defaultName)
            return
        }
        store(
            url.flatMap { try? NSKeyedArchiver.archivedData(withRootObject: $0, requiringSecureCoding: true) },
            forKey: defaultName,
        )
    }

    override func register(defaults registrationDictionary: [String: Any]) {
        fallback.register(defaults: registrationDictionary)
    }

    /// The preferences plus every business entry, as `UserDefaults.standard` used to show them.
    override func dictionaryRepresentation() -> [String: Any] {
        fallback.dictionaryRepresentation().merging(businessEntries()) { _, business in business }
    }

    /// Writes every pending region and the preferences; `false` when a region did not reach the disk.
    override func synchronize() -> Bool {
        let regions = flush()
        return fallback.synchronize() && regions
    }

    private func number(_ key: String) -> NSNumber? {
        let value = storedValue(key)
        if let number = value as? NSNumber {
            return number
        }
        return (value as? String).flatMap { Double($0) }.map { NSNumber(value: $0) }
    }
}
