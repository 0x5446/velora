import Foundation

/// Developer mode gates every debugging surface: the developer submenu, the
/// text lab, diagnostics, and raw runtime knobs. Product mode shows none of
/// it — the shipping UI is the status menu plus a small settings panel.
@MainActor
final class MacDeveloperModeStore: ObservableObject {
    static let shared = MacDeveloperModeStore()
    private nonisolated static let key = "velora.developer_mode"

    /// Thread-safe read of persisted developer mode state for non-MainActor callers.
    nonisolated static var isEnabledPersisted: Bool {
        UserDefaults.standard.bool(forKey: key)
    }

    @Published var isEnabled: Bool {
        didSet {
            guard oldValue != isEnabled else {
                return
            }
            UserDefaults.standard.set(isEnabled, forKey: Self.key)
            if !isEnabled,
               UserDefaults.standard.string(forKey: MacASRArchitectureMode.defaultsKey) == MacASRArchitectureMode.abCompare.rawValue {
                MacASRArchitectureMode.current = MacASRArchitectureMode.recommendedDefault
                MacSpeculativeEngines.shared.reloadASRArchitectureMode()
            }
        }
    }

    private init() {
        isEnabled = UserDefaults.standard.bool(forKey: Self.key)
    }
}
