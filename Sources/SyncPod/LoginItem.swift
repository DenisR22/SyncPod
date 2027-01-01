import Foundation
import Observation
import ServiceManagement

/// "Open at login". macOS keeps this setting, not us: it can also be changed
/// in System Settings > General > Login Items, so we read it again each time the window opens.
@MainActor @Observable
final class LoginItem {
    /// Only for the installed app: otherwise macOS would reopen the working copy in the `build` folder.
    let isAvailable: Bool
    private(set) var isActive = false
    private(set) var message: String?

    init(isAvailable: Bool = Bundle.main.bundlePath.hasPrefix("/Applications/")) {
        self.isAvailable = isAvailable
    }

    func refresh() {
        let state = SMAppService.mainApp.status
        isActive = state == .enabled || state == .requiresApproval
        message = state == .requiresApproval ? String(localized: "Allow it in System Settings > General > Login Items.") : nil
    }

    func setActive(_ active: Bool) {
        do {
            if active { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            refresh()
        } catch {
            refresh()
            message = message ?? String(localized: "macOS refused: \(error.localizedDescription)")
        }
    }
}
