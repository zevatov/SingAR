import AppKit
import SwiftUI
import Combine

final class AppDelegate: NSObject, NSApplicationDelegate {

    private var statusBar: StatusBarController!
    private var dictation: DictationController!
    private var hotkey: HotkeyManager!
    private var cancellables = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Prevent duplicate SingAR bundles from competing for hotkeys, microphone, and logs.
        if !AppLogger.isRunningTests && !SingleInstanceGuard.shared.acquire() {
            AppLogger.shared.log("⚠️ Another SingAR instance is already running — terminating duplicate")
            NSApp.terminate(nil)
            return
        }

        // Reclaim any orphaned whisper-server (PPID == 1) left behind by a force-quit, crash, or .app replacement.
        if !AppLogger.isRunningTests {
            LocalWhisperServerManager.shared.cleanupOrphanedServerOnLaunch()
        }

        // Run as accessory app (menu-bar only, no Dock icon)
        NSApp.setActivationPolicy(.accessory)

        // Ensure Silero VAD model (~885 KB) is installed in the background for reliable long dictations.
        ModelDownloadManager.shared.ensureVADModelInstalledIfNeeded()

        // Initialize UI & Core subsystems
        statusBar = StatusBarController()
        dictation = DictationController(statusBar: statusBar)

        // Wire hotkey triggers
        hotkey = HotkeyManager(
            onActivate: { [weak self] in
                self?.dictation.startDictation()
            },
            onDeactivate: { [weak self] in
                self?.dictation.stopDictation()
            },
            onCancel: { [weak self] in
                self?.dictation.cancelDictation()
            }
        )
        hotkey.canCancel = { [weak self] in self?.dictation.canCancel ?? false }
        hotkey.onDisabledTrigger = { [weak self] in
            self?.dictation.showPausedFeedback()
        }

        let settings = AppSettings.shared
        AppLogger.shared.log("⚙️ Launch config: enabled=\(settings.enabled) engine=\(settings.cloudModel.rawValue) flavor=\(settings.whisperModelFlavor.rawValue) hotkey=\(settings.hotkey.rawValue) mode=\(settings.mode.rawValue)")

        // Reset hotkey state if text focus is lost
        dictation.onFocusLost = { [weak self] in
            self?.hotkey.forceReset()
        }

        // Wire status bar open actions
        statusBar.onOpenSettings = {
            WindowManager.shared.showSettings()
        }
        statusBar.onOpenOnboarding = {
            WindowManager.shared.showOnboarding()
        }

        // React to enable/pause changes (skip initial replay on launch so we never
        // emit spurious cancel/stop sounds at startup or on no-op toggles).
        AppSettings.shared.$enabled
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] enabled in
                if !enabled {
                    if self?.dictation.canCancel == true {
                        self?.dictation.cancelDictation()
                    }
                    self?.hotkey.forceReset()
                }
                self?.statusBar.renderButton()
            }
            .store(in: &cancellables)

        // Install global hotkey monitor
        hotkey.install()

        // Ensure no stray windows are visible on launch (menu bar accessory app)
        DispatchQueue.main.async {
            for window in NSApp.windows {
                window.orderOut(nil)
            }
        }

        // Present Onboarding on first launch only if essential permissions (mic + AX) are missing
        let shouldShowOnboarding = !AppSettings.shared.hasCompletedOnboarding && !PermissionChecker.shared.corePermissionsGranted
        if shouldShowOnboarding {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                WindowManager.shared.showOnboarding()
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        hotkey?.uninstall()
        dictation?.resumeMediaIfNeeded()
        LocalWhisperServerManager.shared.stop(reason: "app_terminate")
        SingleInstanceGuard.shared.release()
    }
}
