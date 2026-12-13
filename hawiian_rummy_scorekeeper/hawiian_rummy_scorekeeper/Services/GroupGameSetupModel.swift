import Observation
import Foundation

@Observable
final class GroupGameSetup {
    struct ChoicesContext: Equatable {
        let session: GroupsModel.GameCreationSession?
        let scopes: Set<GroupSummary.Scope>
    }

    struct LoadKey: Equatable {
        let scope: GroupSummary.Scope?
        let session: GroupsModel.GameCreationSession?
    }

    private struct ChoiceResult {
        let canCreate: Bool
        let needsRetry: Bool
    }

    private struct ChoiceCheck {
        let id: UUID
        let task: Task<Void, Never>
    }

    let groups: GroupsModel
    var selectedScope: GroupSummary.Scope? {
        didSet {
            guard selectedScope != oldValue else { return }
            selection = GroupGameSelection()
            roster = nil
            existingTitles = []
            titlesKey = nil
            titleIssue = nil
            loadedKey = nil
            loadIssue = nil
            saveIssue = nil
            if selectedScope != nil { permissionIssue = nil }
        }
    }
    private var isSceneActive = false
    private(set) var selection = GroupGameSelection()
    private(set) var isLoading = false
    private(set) var isSaving = false
    private(set) var loadIssue: String?
    private(set) var saveIssue: String?
    private var loadedKey: LoadKey?
    private var roster: GroupRosterContents?
    private var existingTitles: [String] = []
    private var titlesKey: LoadKey?
    private(set) var titleIssue: String?
    var customTitle: String?
    private var request = UUID()
    private var pending: GroupGameOperation?
    private let authorize: (GroupSummary, GroupsModel.GameCreationSession) async throws -> GroupRosterAccess
    private var isPickerActive = false
    private var recheckOnForeground = false
    private var isRefreshingChoices = false
    private var checkedSession: GroupsModel.GameCreationSession?
    private var choiceResults: [GroupSummary.Scope: ChoiceResult] = [:]
    private var queuedScopes: Set<GroupSummary.Scope> = []
    private var choiceChecks: [GroupSummary.Scope: ChoiceCheck] = [:]
    private var permissionIssue: String?

    init(
        groups: GroupsModel,
        authorize: ((GroupSummary, GroupsModel.GameCreationSession) async throws -> GroupRosterAccess)? = nil
    ) {
        self.groups = groups
        self.authorize = authorize ?? { try await groups.gameCreationAccess(for: $0, session: $1) }
    }

    var online: Bool { isSceneActive && groups.hasDiscoveryPath }
    var choicesContext: ChoicesContext {
        ChoicesContext(session: groups.gameCreationSession, scopes: Set(groups.groups.map(\.scope)))
    }
    var isCheckingChoices: Bool { isRefreshingChoices || !choiceChecks.isEmpty || !queuedScopes.isEmpty }
    var choices: [GroupSummary] {
        guard let session = groups.gameCreationSession, session == checkedSession else { return [] }
        return groups.groups.filter { choiceResults[$0.scope]?.canCreate == true }
    }
    var choicesIssue: String? {
        guard let session = groups.gameCreationSession, session == checkedSession else { return nil }
        if let permissionIssue { return permissionIssue }
        if choiceResults.values.contains(where: \.needsRetry) {
            return "Some groups couldn’t be verified. Refresh to try again."
        }
        return nil
    }
    var group: GroupSummary? { choices.first { $0.scope == selectedScope } }
    var loadKey: LoadKey { LoadKey(scope: group?.scope, session: groups.gameCreationSession) }
    var activePlayers: [GroupPlayerIdentity] {
        loadedKey == loadKey ? roster?.players.filter { $0.retiredAt == nil } ?? [] : []
    }
    var hasLoadedRoster: Bool { loadedKey == loadKey && roster != nil }
    var canCopyPlayers: Bool { online && canEditSelection && hasLoadedRoster && roster?.access.canAdd == true }
    var canEditSelection: Bool { !isSaving && pending == nil }
    var suggestedTitle: String { Game.nextDefaultTitle(for: .now, existingTitles: existingTitles) }
    private var canUseDefaultTitle: Bool { titlesKey == loadKey }
    var canStart: Bool {
        online && group != nil && hasLoadedRoster && roster?.access.canAdd == true && !isSaving &&
            (pending != nil || (selection.canStart && (customTitle.flatMap(Game.normalizedTitle) != nil || canUseDefaultTitle)))
    }

    func select(_ id: UUID, isSelected: Bool) {
        guard canEditSelection, activePlayers.contains(where: { $0.id == id }) else { return }
        selection.select(id, isSelected: isSelected)
    }

    func accountChanged() {
        selectedScope = nil
        pending = nil
        selection = GroupGameSelection()
        roster = nil
        existingTitles = []
        titlesKey = nil
        titleIssue = nil
        customTitle = nil
        loadedKey = nil
        saveIssue = nil
        permissionIssue = nil
    }

    func setPickerActive(_ active: Bool) {
        isPickerActive = active
        if active { updateChoices() } else { cancelChoiceChecks() }
    }

    func setSceneActive(_ active: Bool, isBackground: Bool = false) {
        isSceneActive = active
        if isBackground { recheckOnForeground = true }
        guard active else { return }
        updateChoices(recheck: recheckOnForeground)
        recheckOnForeground = false
    }

    func updateChoices(recheck: Bool = false) {
        let context = choicesContext
        if checkedSession != context.session {
            cancelChoiceChecks()
            checkedSession = context.session
            choiceResults = [:]
            permissionIssue = nil
        }
        for scope in choiceChecks.keys.filter({ !context.scopes.contains($0) }) {
            choiceChecks.removeValue(forKey: scope)?.task.cancel()
        }
        queuedScopes.formIntersection(context.scopes)
        choiceResults = choiceResults.filter { context.scopes.contains($0.key) }
        if let selectedScope, !context.scopes.contains(selectedScope) { accountChanged() }
        guard isPickerActive, online, let session = context.session else { return }
        for scope in context.scopes where choiceChecks[scope] == nil && (recheck || choiceResults[scope] == nil) {
            queuedScopes.insert(scope)
        }
        startChoiceChecks(session: session)
    }

    func refreshChoices() async {
        guard online, !isCheckingChoices else { return }
        isRefreshingChoices = true
        defer { isRefreshingChoices = false }
        await groups.refresh(trigger: .gamePicker)
        updateChoices(recheck: true)
    }

    private func startChoiceChecks(session: GroupsModel.GameCreationSession) {
        guard isPickerActive, online, groups.gameCreationSession == session else { return }
        for group in groups.groups where queuedScopes.contains(group.scope) {
            guard choiceChecks.count < 4 else { break }
            let scope = group.scope
            queuedScopes.remove(scope)
            let id = UUID()
            let task = Task { [weak self, authorize] in
                let result: Result<GroupRosterAccess, Error>
                do {
                    result = .success(try await authorize(group, session))
                } catch {
                    result = .failure(error)
                }
                guard !Task.isCancelled, let self, self.choiceChecks[scope]?.id == id else { return }
                self.choiceChecks[scope] = nil
                guard self.groups.gameCreationSession == session, self.groups.containsGroup(group) else { return }
                switch result {
                case .success(let access) where access.canAdd:
                    self.choiceResults[scope] = ChoiceResult(canCreate: true, needsRetry: false)
                    if self.selectedScope == scope { self.permissionIssue = nil }
                case .success:
                    self.denyChoice(scope)
                case .failure(let error) where Self.isPermissionLoss(error):
                    self.denyChoice(scope)
                case .failure:
                    let wasEligible = self.choiceResults[scope]?.canCreate == true
                    self.choiceResults[scope] = ChoiceResult(canCreate: wasEligible, needsRetry: true)
                }
                self.startChoiceChecks(session: session)
            }
            choiceChecks[scope] = ChoiceCheck(id: id, task: task)
        }
    }

    private func cancelChoiceChecks() {
        for check in choiceChecks.values { check.task.cancel() }
        choiceChecks = [:]
        queuedScopes = []
    }

    private func denyChoice(_ scope: GroupSummary.Scope) {
        choiceChecks.removeValue(forKey: scope)?.task.cancel()
        queuedScopes.remove(scope)
        choiceResults[scope] = ChoiceResult(canCreate: false, needsRetry: false)
        guard selectedScope == scope else { return }
        permissionIssue = "You don’t have permission to start a game in that group."
        if pending == nil { selectedScope = nil }
    }

    private static func isPermissionLoss(_ error: Error) -> Bool {
        guard let error = error as? GroupRosterError else { return false }
        return error == .accessLost || error == .notAuthorized
    }

    func loadRoster() async {
        guard !Task.isCancelled else { return }
        let key = loadKey
        let id = UUID()
        request = id
        loadedKey = nil
        isLoading = false
        loadIssue = nil
        guard let group, let session = key.session else { return }
        isLoading = true
        defer { if request == id { isLoading = false } }
        do {
            let fetched = try await groups.loadRoster(for: group)
            guard request == id, key == loadKey, !Task.isCancelled else { return }
            guard fetched.access.canAdd else {
                denyChoice(group.scope)
                return
            }
            roster = fetched
            loadedKey = key
            // An ambiguous save keeps its original ordered IDs for receipt recovery.
            if pending == nil { selection.retainActivePlayers(fetched.players) }
        } catch is CancellationError {
            return
        } catch {
            guard request == id, key == loadKey, !Task.isCancelled else { return }
            if Self.isPermissionLoss(error) { denyChoice(group.scope) }
            loadIssue = GroupsModel.message(for: error)
            return
        }
        isLoading = false
        guard titlesKey != key else { return }
        titleIssue = nil
        do {
            let headers = try await groups.withSharedGroup(group, session: session.session) { repository, account in
                try await repository.gameHistory(for: group, account: account)
            }
            guard request == id, key == loadKey, !Task.isCancelled else { return }
            existingTitles = headers.compactMap(\.title)
            titlesKey = key
        } catch {
            guard request == id, key == loadKey, !Task.isCancelled else { return }
            if Self.isPermissionLoss(error) { denyChoice(group.scope) }
            titleIssue = "Couldn’t load the default name. Enter a game name or refresh to try again."
        }
    }

    func start() async -> GroupGameRoute? {
        guard canStart, let group else { return nil }
        let session = groups.accountGeneration
        let account = groups.account
        let title = Game.titleForCreation(customTitle, suggestedTitle: suggestedTitle)
        let operation = pending ?? .create(groupID: group.id, gameID: UUID(), playerIDs: selection.playerIDs,
                                           title: title)
        pending = operation
        isSaving = true
        saveIssue = nil
        defer { isSaving = false }
        do {
            let receipt = try await groups.withSharedGroup(group, session: session) { repository, account in
                try await repository.games(for: group, account: account).perform(operation)
            }
            pending = nil
            return GroupGameRoute(group: group, gameID: receipt.gameID)
        } catch {
            guard groups.account == account else { return nil }
            if Self.isPermissionLoss(error), groups.accountGeneration == session { denyChoice(group.scope) }
            saveIssue = GroupsModel.message(for: error)
            if (error as? GroupGameError) == .invalidPlayers {
                pending = nil
                await loadRoster()
            } else if !groups.containsGroup(group) {
                pending = nil
            } else {
                saveIssue = (saveIssue ?? "") + " Tap Start Game again to check the same request."
            }
            return nil
        }
    }
}
