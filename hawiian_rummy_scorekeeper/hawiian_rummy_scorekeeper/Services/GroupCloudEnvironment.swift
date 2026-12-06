import CloudKit
import CryptoKit
import Foundation

enum GroupCloudEnvironment: String {
    case development = "Development"
    case production = "Production"

    static let infoKey = "RummyGroupsCloudKitEnvironment"
    static let verificationRecordName = "HawaiianRummy-Groups-Environment-v1"

    struct Storage {
        var cache: URL?
        var journal: URL?
        var denials: URL?
    }

    func storage(container: String, in base: URL = .applicationSupportDirectory) -> Storage {
        // The legacy defaults belong to Development. Production never opens those stores.
        guard self == .production else { return Storage() }
        let directory = base.appending(path: "GroupStorage/v1/Production/\(GroupRoster.digest(container))",
                                       directoryHint: .isDirectory)
        return Storage(cache: directory.appending(path: "GroupsCache.store"),
                       journal: directory.appending(path: "GroupGameJournal.store"),
                       denials: directory.appending(path: "Authorization", directoryHint: .isDirectory))
    }

    func verifies(
        container: String, fingerprint: String?, preferences: UserDefaults,
        readEnvironment: () async throws -> GroupCloudEnvironment?
    ) async throws -> Bool {
        guard let fingerprint, !Task.isCancelled else { return false }
        let key = "groups.cloudEnvironment.v1.\(container).\(rawValue)"
        if preferences.string(forKey: key) == fingerprint { return true }
        guard try await readEnvironment() == self else { return false }
        try Task.checkCancellation()
        preferences.set(fingerprint, forKey: key)
        return true
    }

    static func read(from container: CKContainer) async throws -> Self? {
        // The signed CloudKit entitlement routes this read. The marker contains no user data.
        let id = CKRecord.ID(recordName: verificationRecordName)
        let record = try await container.publicCloudDatabase.record(for: id)
        guard record.recordID == id, record.recordType == GroupRecordTypes.group,
              let value = record["name"] as? String else { return nil }
        return Self(rawValue: value)
    }

    nonisolated static func executableFingerprint(at url: URL?) -> String? {
        guard let url, let executable = try? Data(contentsOf: url, options: .mappedIfSafe), !executable.isEmpty else { return nil }
        // A new build or re-signing must validate through CloudKit before reusing local data.
        return SHA256.hash(data: executable).map { String(format: "%02x", $0) }.joined()
    }
}
