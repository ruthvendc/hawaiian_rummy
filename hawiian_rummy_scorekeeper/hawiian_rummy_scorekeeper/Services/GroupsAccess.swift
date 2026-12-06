import CloudKit
import Observation
import UIKit

@Observable
final class GroupsAccess {
    static let shared = GroupsAccess()

    private(set) var model: GroupsModel?
    private(set) var isVerifying = false
    private(set) var invitationRoute = 0
    @ObservationIgnored private var pendingInvitation: CKShare.Metadata?

    private let container = hawiian_rummy_scorekeeperApp.cloudKitContainerID

    func verify() async {
        guard model == nil, !isVerifying, !Task.isCancelled,
              let configured = Bundle.main.object(forInfoDictionaryKey: GroupCloudEnvironment.infoKey) as? String,
              let environment = GroupCloudEnvironment(rawValue: configured) else { return }
        isVerifying = true
        defer { isVerifying = false }
        let executable = Bundle.main.executableURL
        let fingerprint = await Task.detached { GroupCloudEnvironment.executableFingerprint(at: executable) }.value
        do {
            guard try await environment.verifies(container: container, fingerprint: fingerprint, preferences: .standard,
                readEnvironment: { try await GroupCloudEnvironment.read(from: CKContainer(identifier: self.container)) }) else { return }
            try Task.checkCancellation()
            #if DEBUG
            let diagnostics = GroupAccountLaunchDiagnostic.activeTrace?.refreshTimeline
            #else
            let diagnostics: GroupRefreshDiagnostics? = nil
            #endif
            let groups = GroupsModel(containerIdentifier: container, environment: environment, refreshDiagnostics: diagnostics)
            if let pendingInvitation { _ = groups.receive(pendingInvitation) }
            pendingInvitation = nil
            model = groups
        } catch {
            // A later foreground transition or explicit retry can verify again. Personal games remain available.
        }
    }

    func receive(_ metadata: CKShare.Metadata) -> Bool {
        guard GroupRepository.isGroupInvitation(container: container, from: metadata.containerIdentifier,
                                               root: metadata.hierarchicalRootRecordID) else { return false }
        if let model {
            guard model.receive(metadata) else { return false }
        } else {
            pendingInvitation = metadata
        }
        invitationRoute += 1
        return true
    }
}

final class GroupInvitationAppDelegate: UIResponder, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        configurationForConnecting session: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let configuration = UISceneConfiguration(name: nil, sessionRole: session.role)
        configuration.delegateClass = GroupInvitationSceneDelegate.self
        return configuration
    }
}

final class GroupInvitationSceneDelegate: UIResponder, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options: UIScene.ConnectionOptions) {
        if let metadata = options.cloudKitShareMetadata { receive(metadata) }
    }

    func windowScene(_ windowScene: UIWindowScene, userDidAcceptCloudKitShareWith metadata: CKShare.Metadata) {
        receive(metadata)
    }

    private func receive(_ metadata: CKShare.Metadata) {
        let accepted = GroupsAccess.shared.receive(metadata)
        #if DEBUG
        if !accepted { CloudKitProbe.shared.receive(metadata) }
        #endif
    }
}
