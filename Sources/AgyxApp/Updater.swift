import AgyxCore
import AppKit
import Sparkle

/// Sparkle self-updates. Checks daily and installs updates on its own: Sparkle downloads
/// the update in the background, and once it is ready Agyx installs it and relaunches
/// right away, as long as the panel is closed and no sign-in is in progress (a menu bar
/// app rarely quits, so waiting for quit would mean never updating).
///
/// Active only in the packaged app (feed URL and public key in Info.plist).
@MainActor
final class Updater: NSObject, SPUUpdaterDelegate {
    static let shared = Updater()

    private var controller: SPUStandardUpdaterController?
    /// Sparkle's "install now and relaunch" block, called on the main thread only.
    private struct InstallBlock: @unchecked Sendable { let run: () -> Void }
    private var pendingInstall: InstallBlock?
    /// Asked before installing; false while the user is in the middle of something.
    var isIdle: () -> Bool = { true }

    var isAvailable: Bool { controller != nil }

    func start() {
        let info = Bundle.main.infoDictionary ?? [:]
        guard let feed = info["SUFeedURL"] as? String, !feed.isEmpty,
              let key = info["SUPublicEDKey"] as? String, !key.isEmpty else {
            NSLog("agyx: Sparkle disabled (not a packaged build)")
            return
        }
        let c = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        c.updater.automaticallyChecksForUpdates = true
        c.updater.automaticallyDownloadsUpdates = true
        c.startUpdater()
        controller = c
        NSLog("agyx: Sparkle started, feed \(feed)")
        Task { await installWhenIdle() }
    }

    func checkForUpdates() {
        NSApp.activate()
        controller?.checkForUpdates(nil)
    }

    private func installWhenIdle() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(60))
            if let install = pendingInstall, isIdle() {
                pendingInstall = nil
                NSLog("agyx: installing update and relaunching")
                install.run()
            }
        }
    }

    // MARK: SPUUpdaterDelegate

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        let install = InstallBlock(run: immediateInstallationBlock)
        // Sparkle calls its delegate on the main thread.
        MainActor.assumeIsolated {
            NSLog("agyx: update \(version) downloaded")
            if isIdle() {
                install.run()
            } else {
                pendingInstall = install
            }
        }
        return true
    }

    nonisolated func updater(_ updater: SPUUpdater, didAbortWithError error: Error) {
        NSLog("agyx: update check failed: \(error.localizedDescription)")
    }
}
