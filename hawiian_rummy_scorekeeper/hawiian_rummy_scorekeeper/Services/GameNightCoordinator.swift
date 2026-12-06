import UIKit
import Combine

@MainActor
final class GameNightCoordinator: ObservableObject {
    @Published var isEnabled: Bool {
        didSet {
            UserDefaults.standard.set(isEnabled, forKey: "keepScreenOn")
            apply()
        }
    }
    private var isSceneActive = true
    private var visibleGameplayScreens: Set<UUID> = []

    init() {
        isEnabled = UserDefaults.standard.bool(forKey: "keepScreenOn")
        apply()
    }

    func setSceneActive(_ active: Bool) {
        isSceneActive = active
        apply()
    }

    func setGameplayVisible(_ visible: Bool, id: UUID) {
        if visible {
            visibleGameplayScreens.insert(id)
        } else {
            visibleGameplayScreens.remove(id)
        }
        apply()
    }

    private func apply() {
        UIApplication.shared.isIdleTimerDisabled = isEnabled && isSceneActive && !visibleGameplayScreens.isEmpty
    }
}
