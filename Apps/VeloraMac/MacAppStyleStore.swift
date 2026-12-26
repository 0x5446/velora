import AppKit
import Foundation
import Velora

struct MacAppStyleOverride: Identifiable, Equatable, Codable, Sendable {
    var bundleID: String
    var appName: String
    var category: VeloraAppCategory

    var id: String { bundleID }
}

/// Manages user-configured Per-App Style overrides (`bundleID -> VeloraAppCategory`)
/// and resolves the active `<app>` tag for v7 polish context.
@MainActor
final class MacAppStyleStore: ObservableObject {
    static let shared = MacAppStyleStore()
    static let defaultsKey = "velora.appStyle.overrides.v1"
    static let didChangeNotification = Notification.Name("velora.appStyle.didChange")

    @Published private(set) var overrides: [MacAppStyleOverride] = []

    private init() {
        load()
    }

    func load() {
        guard let data = UserDefaults.standard.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode([MacAppStyleOverride].self, from: data) else {
            overrides = []
            return
        }
        overrides = decoded.sorted { $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }
    }

    func setOverride(bundleID: String, appName: String, category: VeloraAppCategory) {
        let trimmedBundle = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedBundle.isEmpty else { return }
        let displayName = appName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? trimmedBundle : appName
        var updated = overrides.filter { $0.bundleID.caseInsensitiveCompare(trimmedBundle) != .orderedSame }
        updated.append(MacAppStyleOverride(bundleID: trimmedBundle, appName: displayName, category: category))
        updated.sort { $0.appName.localizedCaseInsensitiveCompare($1.appName) == .orderedAscending }
        overrides = updated
        save()
    }

    func removeOverride(bundleID: String) {
        overrides.removeAll { $0.bundleID.caseInsensitiveCompare(bundleID) == .orderedSame }
        save()
    }

    func categoryMap() -> [String: VeloraAppCategory] {
        var map: [String: VeloraAppCategory] = [:]
        for item in overrides {
            map[item.bundleID] = item.category
        }
        return map
    }

    func resolve(bundleID: String?, windowTitle: String = "") -> VeloraAppCategory {
        VeloraAppCategoryClassifier.classify(
            bundleIdentifier: bundleID,
            windowTitle: windowTitle,
            overrides: categoryMap()
        )
    }

    /// Running regular macOS applications suitable for quick style override selection.
    func runningUserApps() -> [(bundleID: String, name: String, defaultCategory: VeloraAppCategory)] {
        var seen = Set<String>()
        var result: [(bundleID: String, name: String, defaultCategory: VeloraAppCategory)] = []
        let myBundle = Bundle.main.bundleIdentifier ?? "app.velora.mac"
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            guard let bundleID = app.bundleIdentifier,
                  !bundleID.isEmpty,
                  bundleID != myBundle,
                  seen.insert(bundleID).inserted else {
                continue
            }
            let name = app.localizedName ?? bundleID
            let defaultCat = VeloraAppCategoryClassifier.classify(bundleIdentifier: bundleID)
            result.append((bundleID, name, defaultCat))
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func save() {
        if let data = try? JSONEncoder().encode(overrides) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }
}
