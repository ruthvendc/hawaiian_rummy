#if DEBUG
import CloudKit
import Foundation

struct GroupMembershipDenialStore {
    private struct Contents: Codable {
        let version: Int
        let denied: [String]
    }

    let load: (String) throws -> Set<String>
    let save: (String, Set<String>) throws -> Void

    init(load: @escaping (String) throws -> Set<String>, save: @escaping (String, Set<String>) throws -> Void) {
        self.load = load
        self.save = save
    }

    init(directory: URL) {
        self.init(load: { namespace in
            let data: Data
            do {
                data = try Data(contentsOf: directory.appending(path: namespace + ".json"))
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
                return []
            }
            let contents = try JSONDecoder().decode(Contents.self, from: data)
            guard contents.version == 1, contents.denied.allSatisfy(Self.isKey) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return Set(contents.denied)
        }, save: { namespace, denied in
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(Contents(version: 1, denied: denied.sorted()))
            try data.write(to: directory.appending(path: namespace + ".json"), options: .atomic)
        })
    }

    static func namespaceKey(_ namespace: GroupGameJournal.Namespace) -> String {
        digest(["group-authorization-v1", namespace.account, namespace.container, namespace.environment])
    }

    static func scopeKey(_ scope: GroupSummary.Scope, in namespace: GroupGameJournal.Namespace) -> String {
        let scope = canonicalScope(scope, in: namespace)
        return digest([namespaceKey(namespace), scope.id.uuidString, scope.zoneOwner, scope.isOwner ? "private" : "shared"])
    }

    static func canonicalScope(_ scope: GroupSummary.Scope, in namespace: GroupGameJournal.Namespace) -> GroupSummary.Scope {
        guard scope.isOwner && scope.zoneOwner == CKCurrentUserDefaultName else { return scope }
        return .init(id: scope.id, zoneOwner: namespace.account, isOwner: true)
    }

    private static func digest(_ fields: [String]) -> String {
        GroupRoster.digest(fields.map { "\($0.utf8.count):\($0)" }.joined())
    }

    static func isKey(_ key: String) -> Bool {
        key.utf8.count == 64 && key.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}
#endif
