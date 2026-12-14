import CoreDomain
import Foundation
import PersistenceAPI

struct AccountProfileStore {
    let connection: SQLiteConnection

    func load() throws -> [PersistedAccountProfile] {
        let statement = try connection.prepare(Self.select)
        var profiles: [PersistedAccountProfile] = []
        while try statement.next() {
            guard let identifier = statement.text(at: 0),
                  let uuid = UUID(uuidString: identifier),
                  let alias = statement.text(at: 1),
                  let createdAt = statement.double(at: 2),
                  let updatedAt = statement.double(at: 3)
            else {
                throw SQLitePersistenceError.corruptData(String(
                    localized: "Accountprofil ist unvollständig",
                    bundle: .main,
                ))
            }
            profiles.append(PersistedAccountProfile(
                id: AccountID(rawValue: uuid),
                alias: alias,
                createdAt: Date(timeIntervalSince1970: createdAt),
                updatedAt: Date(timeIntervalSince1970: updatedAt),
                usageProvider: statement.text(at: 4).flatMap(AccountUsageProvider.init(rawValue:)),
                homeKind: statement.text(at: 5).flatMap(CodexHomeKind.init(rawValue:)) ?? .isolated,
                workReservePercent: statement.nullableInteger(at: 6),
            ))
        }
        return profiles
    }

    func upsert(_ profile: PersistedAccountProfile) throws {
        let statement = try connection.prepare(Self.upsert)
        try statement.bind(profile.id.rawValue.uuidString, at: 1)
        try statement.bind(profile.alias, at: 2)
        try statement.bind(profile.createdAt.timeIntervalSince1970, at: 3)
        try statement.bind(profile.updatedAt.timeIntervalSince1970, at: 4)
        try statement.bind(profile.usageProvider?.rawValue, at: 5)
        try statement.bind(profile.homeKind.rawValue, at: 6)
        try statement.bindNullableInt(profile.workReservePercent, at: 7)
        try statement.run()
    }

    func remove(_ accountID: AccountID) throws {
        let statement = try connection.prepare("DELETE FROM account_profiles WHERE id = ?")
        try statement.bind(accountID.rawValue.uuidString, at: 1)
        try statement.run()
    }
}

private extension AccountProfileStore {
    static let select = """
    SELECT id, alias, created_at, updated_at, usage_provider, home_kind, work_reserve_percent
    FROM account_profiles
    ORDER BY alias COLLATE NOCASE, created_at
    """

    static let upsert = """
    INSERT INTO account_profiles (id, alias, created_at, updated_at, usage_provider, home_kind, work_reserve_percent)
    VALUES (?, ?, ?, ?, ?, ?, ?)
    ON CONFLICT(id) DO UPDATE SET
        alias = excluded.alias,
        updated_at = excluded.updated_at,
        usage_provider = excluded.usage_provider,
        home_kind = excluded.home_kind,
        work_reserve_percent = excluded.work_reserve_percent
    """
}
