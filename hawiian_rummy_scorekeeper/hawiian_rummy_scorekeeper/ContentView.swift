import SwiftUI
import SwiftData
import CloudKit
import Network

struct ContentView: View {
    @Environment(\.scenePhase) private var scenePhase
    @StateObject private var gameNight = GameNightCoordinator()
    @State private var isShowingWelcome = true
    @State private var groupsAccess = GroupsAccess.shared
    @State private var selectedTab = 0
    private var shouldPollInvitations: Bool {
        scenePhase == .active && selectedTab == 4 && groupsAccess.model?.hasPollableInvitations == true
    }

    var body: some View {
        Group {
            if isShowingWelcome {
                WelcomeView(isPresented: $isShowingWelcome)
            } else {
                MainTabView(groupsAccess: groupsAccess, selectedTab: $selectedTab)
            }
        }
        .tint(.grammyPurple)
        .environmentObject(gameNight)
        .onAppear {
            gameNight.setSceneActive(scenePhase == .active)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            gameNight.setSceneActive(phase == .active)
            if phase == .active { Task { await groupsAccess.verify() } }
        }
        .onChange(of: scenePhase == .active && groupsAccess.model != nil, initial: true) { _, active in
            guard let groups = groupsAccess.model else { return }
            groups.setGameSyncForeground(active)
            if active { Task { await groups.refresh(trigger: .foreground) } }
        }
        .task(id: groupsAccess.model != nil) {
            let groups = groupsAccess.model
            let monitor = NWPathMonitor()
            var observer = GroupsModel.NetworkPathObserver<GroupsModel.NetworkPathConfiguration>()
            for await path in monitor {
                guard !Task.isCancelled else { break }
                if let groups {
                    groups.receiveNetworkPath(path, observer: &observer)
                } else if path.status == .satisfied {
                    await groupsAccess.verify()
                }
            }
        }
        .task(id: shouldPollInvitations) {
            guard shouldPollInvitations, let groups = groupsAccess.model else { return }
            var delay = 8
            while !Task.isCancelled && shouldPollInvitations {
                do { try await Task.sleep(for: .seconds(delay)) }
                catch { return }
                guard !Task.isCancelled && shouldPollInvitations else { return }
                await groups.pollPendingInvitations()
                delay = min(delay * 2, 60)
            }
        }
        .onChange(of: groupsAccess.invitationRoute, initial: true) { _, route in
            guard route > 0 else { return }
            isShowingWelcome = false
            selectedTab = 4
            if scenePhase == .active, let groups = groupsAccess.model {
                Task { await groups.refresh(trigger: .invitationDelivery) }
            }
        }
        .onChange(of: groupsAccess.model?.gameSync.changeID) { _, _ in
            groupsAccess.model?.groupRecords.visibilityDidChange()
        }
        .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in
            Task { await groupsAccess.model?.accountDidChange() }
        }
    }
}

private struct MainTabView: View {
    let groupsAccess: GroupsAccess
    @Binding var selectedTab: Int

    var body: some View {
        TabView(selection: $selectedTab) {
            HomeView(groups: groupsAccess.model)
                .tabItem { Label("Home", systemImage: "house.fill") }
                .tag(0)
            GamesView()
                .tabItem { Label("Games", systemImage: "rectangle.stack.fill") }
                .tag(1)
            PlayersView()
                .tabItem { Label("Players", systemImage: "person.2.fill") }
                .tag(2)
            LifetimeLeaderboardView()
                .tabItem { Label("Records", systemImage: "trophy.fill") }
                .tag(3)
            Group {
                if let groups = groupsAccess.model {
                    GroupsView(model: groups)
                } else {
                    NavigationStack {
                        ContentUnavailableView {
                            Label("Groups Unavailable", systemImage: "person.3")
                        } description: {
                            Text("Connect to iCloud to verify access to Groups.")
                        } actions: {
                            if groupsAccess.isVerifying {
                                ProgressView("Checking Groups…")
                            } else {
                                Button("Try Again") { Task { await groupsAccess.verify() } }
                            }
                        }
                        .navigationTitle("Groups")
                    }
                }
            }
            .tabItem { Label("Groups", systemImage: "person.3.fill") }
            .tag(4)
        }
        .toolbarBackground(Color.softPurpleBackground, for: .tabBar)
        .toolbarBackground(.visible, for: .tabBar)
    }
}

#Preview {
    ContentView()
        .modelContainer(for: [PlayerProfile.self, Game.self, GameRound.self, RoundParticipant.self,
                              LevelResult.self, ScoreEntry.self, PersonalDeletionReceipt.self], inMemory: true)
}
