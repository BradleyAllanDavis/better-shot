import AppKit
import UserNotifications

@MainActor
final class BetterShotDelegate: NSObject, NSApplicationDelegate {
    private var permissionPollTimer: Timer?
    private var shortcutHealthTimer: Timer?

    /// The notification delegate has to be in place before launch finishes,
    /// or the system handles clicks on export notifications itself and never
    /// calls back to reveal the file.
    func applicationWillFinishLaunching(_ notification: Notification) {
        UNUserNotificationCenter.current().delegate = RecordingExportNotificationDelegate.shared
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DeckStaging.purge()
        AppPreferences.applyAppearance()
        NSApp.setActivationPolicy(.accessory)

        MenuBarPopoverController.shared.setup()
        RecordingRecoveryCoordinator.recoverInterruptedRecordings()

        Task {
            await AppUpdater.shared.checkForUpdatesQuietly()
        }

        if ShortcutService.hasAccessibilityPermission {
            ShortcutService.shared.registerAll()

            if !ShortcutService.shared.isRegistered {
                Self.promptRestart()
            }
        } else {
            ShortcutService.requestAccessibilityPermission()
            startPermissionPolling()
        }

        startShortcutHealthCheck()
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(healShortcutsIfNeeded),
            name: NSWorkspace.didWakeNotification,
            object: nil
        )
    }

    func applicationWillTerminate(_ notification: Notification) {
        permissionPollTimer?.invalidate()
        shortcutHealthTimer?.invalidate()
        NSWorkspace.shared.notificationCenter.removeObserver(self, name: NSWorkspace.didWakeNotification, object: nil)
        ShortcutService.shared.unregisterAll()
    }

    /// Belt-and-suspenders for a silent registration failure: the initial
    /// `registerAll()` above only runs once, at launch or the moment
    /// Accessibility is first granted, and its only failure signal is a
    /// dismissible "Restart Required" alert on a menu-bar-only app with no
    /// dock icon — easy to miss, and there's normally no second chance to
    /// recover. If Accessibility is (still/again) granted but the event tap
    /// isn't live, re-arm it quietly, no dialog. Also runs right after wake,
    /// since sleep is a known trigger for an event tap going stale.
    private func startShortcutHealthCheck() {
        shortcutHealthTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.healShortcutsIfNeeded()
        }
    }

    @objc private nonisolated func healShortcutsIfNeeded() {
        Task { @MainActor in
            guard ShortcutService.hasAccessibilityPermission, !ShortcutService.shared.isRegistered else { return }
            ShortcutService.shared.registerAll()
        }
    }

    /// Quitting mid-recording finishes and saves the recording first, and
    /// Studio's debounced autosave is flushed so no edit is lost.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        StudioProjectRegistry.shared.flushDrafts()
        guard ScreenRecordingManager.shared.isActive else { return .terminateNow }

        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "A screen recording is still in progress"
        alert.informativeText = "BetterShot will finish and save the recording before quitting. This can take a moment for a long recording."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Finish Recording and Quit")

        guard alert.runModal() == .alertSecondButtonReturn else {
            return .terminateCancel
        }

        ScreenRecordingManager.shared.finishForTermination { session in
            Task { @MainActor in
                if let session {
                    _ = await ScreenshotHistoryStore.shared.importRecordingSession(session)
                }
                sender.reply(toApplicationShouldTerminate: true)
            }
        }
        return .terminateLater
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NSApp.activate(ignoringOtherApps: true)
        }
        return true
    }

    private func startPermissionPolling() {
        permissionPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            guard ShortcutService.hasAccessibilityPermission else { return }
            timer.invalidate()

            DispatchQueue.main.async {
                self?.permissionPollTimer = nil
                ShortcutService.shared.registerAll()

                if !ShortcutService.shared.isRegistered {
                    Self.promptRestart()
                }
            }
        }
    }

    private static func promptRestart() {
        let alert = NSAlert()
        alert.messageText = "Restart Required"
        alert.informativeText = "BetterShot needs to restart to activate keyboard shortcut overrides. Restart now?"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Restart")
        alert.addButton(withTitle: "Later")

        if alert.runModal() == .alertFirstButtonReturn {
            let task = Process()
            task.launchPath = "/bin/sh"
            task.arguments = ["-c", "sleep 0.5; open \"$0\"", Bundle.main.bundlePath]
            try? task.run()
            NSApp.terminate(nil)
        }
    }
}
