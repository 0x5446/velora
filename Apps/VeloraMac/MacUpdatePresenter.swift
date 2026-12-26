import AppKit
import Foundation
import Velora

/// Presents a native macOS update dialog on explicit user request.
/// Velora never checks for updates automatically in the background.
@MainActor
enum MacUpdatePresenter {
    private static var isChecking = false

    static func checkAndPresent() async {
        guard !isChecking else { return }
        isChecking = true
        defer { isChecking = false }

        let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "2.0"
        do {
            let result = try await VeloraUpdateChecker.checkNow(currentVersionString: currentVersion)
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .informational
            switch result {
            case .upToDate(let current):
                alert.messageText = MacL10n.tr("updates.up_to_date_title")
                alert.informativeText = MacL10n.tr("updates.up_to_date_detail", current.description)
                alert.addButton(withTitle: MacL10n.tr("common.close"))
                _ = alert.runModal()
            case .updateAvailable(let current, let latest):
                alert.messageText = MacL10n.tr("updates.available_title", latest.versionString)
                alert.informativeText = MacL10n.tr("updates.available_detail", current.description, latest.versionString)
                alert.addButton(withTitle: MacL10n.tr("updates.download_button"))
                alert.addButton(withTitle: MacL10n.tr("common.cancel"))
                if alert.runModal() == .alertFirstButtonReturn {
                    NSWorkspace.shared.open(latest.releaseNotesURL ?? latest.downloadURL)
                }
            }
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = MacL10n.tr("updates.error_title")
            alert.informativeText = MacL10n.tr("updates.error_detail", error.localizedDescription)
            alert.addButton(withTitle: MacL10n.tr("updates.open_releases"))
            alert.addButton(withTitle: MacL10n.tr("common.close"))
            if alert.runModal() == .alertFirstButtonReturn {
                NSWorkspace.shared.open(VeloraUpdateChecker.releasesPageURL)
            }
        }
    }
}
