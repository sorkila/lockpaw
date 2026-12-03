import SwiftUI
import Sparkle
import os.log

private let logger = Logger(subsystem: "com.eriknielsen.lockpaw", category: "App")

@main
struct LockpawApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var lockController = LockController()
    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false
    @AppStorage(Constants.showMenuBarIconKey) private var showMenuBarIcon = true

    var body: some Scene {
        // `isInserted` removes the item entirely (not just its icon) when the user
        // hides it in Settings → General → Show in menu bar. Reopening the app from Finder or
        // `lockpaw://settings` flips the preference back on (AppDelegate).
        // Settings is a window we own (`SettingsWindowController`), not a SwiftUI
        // `Settings` scene: the scene can only be opened from inside a View on macOS 26.
        MenuBarExtra(isInserted: $showMenuBarIcon) {
            MenuBarView(controller: lockController)
        } label: {
            Image("MenuBarIcon")
                .renderingMode(.template)
                .opacity(lockController.state == .locked ? 1.0 : 0.55)
        }
    }

    init() {
        if UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") {
            if !AccessibilityChecker.isEnabled {
                logger.warning("Accessibility permission not granted — hotkey and input blocking will not work until re-granted")
            }
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    let updateCheckViewModel = UpdateCheckViewModel()
    lazy var updaterController: SPUStandardUpdaterController = {
        SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: updateCheckViewModel, userDriverDelegate: nil)
    }()
    private let hotkeyManager = HotkeyManager()
    private var hotkeyObserver: Any?
    private var accessibilityPollTimer: Timer?
    private var lastURLSchemeCall: Date = .distantPast
    private var onboardingWindow: NSWindow?
    private var pingDistributedObserver: Any?
    private var activityDistributedObserver: Any?
    private var openSettingsObserver: Any?
    private var sessionChangeObservers: [(NotificationCenter, Any)] = []
    private var hotkeyRefreshWork: DispatchWorkItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Instantiate AgentNotifier now so it registers as the notification-center
        // delegate before launch completes (required for foreground banner presentation).
        _ = AgentNotifier.shared

        // Lid-closed mode: clear a sleep block a crashed previous run may have left.
        LidSleepController.shared.applicationDidLaunch()

        // Claude Code's phone pushes: the presence marker exists while someone is at the
        // Mac. Launch rewrites it from the real state, which clears one a crash left behind.
        MainActor.assumeIsolated { ClaudePresenceMarker.shared.start() }

        // Start Sparkle after app is fully launched
        updateCheckViewModel.bind(to: updaterController.updater)
        MainActor.assumeIsolated {
            SettingsWindowController.shared.updateCheckViewModel = updateCheckViewModel
            // Created now, not on first use, so a licence entered before the first lock or
            // menu open still gets its welcome card.
            _ = SupportAskController.shared
        }
        do {
            try updaterController.updater.start()
        } catch {
            logger.error("Sparkle updater failed to start: \(error.localizedDescription)")
        }

        // Lockpaw follows the system appearance; the old Light/Dark override is gone.
        UserDefaults.standard.removeObject(forKey: "appearanceMode")

        // Only register hotkey if onboarding is complete (Accessibility granted).
        // Otherwise, wait for onboarding to finish and post the notification.
        if UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") {
            let enabled = HotkeyConfig.enabled
            hotkeyManager.setEnabled(enabled)

            // If Accessibility isn't granted yet (e.g., TCC invalidated after update),
            // poll until it's restored and then register the hotkey.
            if enabled && !hotkeyManager.isRegistered {
                startAccessibilityPoll()
            }
        }

        hotkeyObserver = NotificationCenter.default.addObserver(
            forName: .lockpawHotkeyPreferenceChanged, object: nil, queue: nil
        ) { [weak self] notification in
            DispatchQueue.main.async {
                if let enabled = notification.userInfo?["enabled"] as? Bool {
                    self?.hotkeyManager.setEnabled(enabled)
                } else {
                    // Key combo changed or onboarding completed — re-register.
                    // Delay to let Settings activate the event pipeline first.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                        self?.hotkeyManager.reregister()
                        // If registration still failed (TCC not yet updated), poll for it
                        if let self, !self.hotkeyManager.isRegistered {
                            self.startAccessibilityPoll()
                        }
                    }
                }
            }
        }

        // Bridge agent pings (posted by the `lockpaw` CLI via DistributedNotificationCenter)
        // into a local notification. Using the distributed center — not the lockpaw:// URL
        // scheme — means a background ping never launches the app when it isn't running.
        pingDistributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(Constants.pingDistributedName), object: nil, queue: .main
        ) { notification in
            NotificationCenter.default.post(name: .lockpawPing, object: nil, userInfo: notification.userInfo)
        }
        activityDistributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(AgentActivity.distributedName), object: nil, queue: .main
        ) { notification in
            NotificationCenter.default.post(name: .lockpawAgentActivity, object: nil, userInfo: notification.userInfo)
        }

        // The hotkey tap can die across sleep, a macOS lock or a user switch while still
        // looking alive (#29), so rebuild it after each. Wake and unlock often arrive
        // together; debounce them into one rebuild once the session has settled.
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        let sessionChanges: [(NotificationCenter, Notification.Name)] = [
            (workspace, NSWorkspace.didWakeNotification),
            (workspace, NSWorkspace.screensDidWakeNotification),
            (workspace, NSWorkspace.sessionDidBecomeActiveNotification),
            (distributed, .systemScreenUnlocked),
        ]
        sessionChangeObservers = sessionChanges.map { center, name in
            (center, center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.scheduleHotkeyRefresh()
            })
        }

        openSettingsObserver = NotificationCenter.default.addObserver(
            forName: .lockpawOpenSettings, object: nil, queue: .main
        ) { [weak self] _ in
            self?.openSettingsWindow()
        }

        if !UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") {
            showOnboarding()
        } else if !AccessibilityChecker.isEnabled {
            // TCC was reset (e.g., after update) — re-show onboarding to guide re-granting
            logger.notice("Accessibility revoked — re-showing onboarding")
            UserDefaults.standard.set(false, forKey: "hasCompletedOnboarding")
            showOnboarding()
        }
    }

    /// Refuse to quit while the screen is guarded. Every quit path (the menu's
    /// Cmd+Q, AppleScript, a stray keystroke reaching the app during the password
    /// sheet, when secure input hides keys from the input tap) ends here.
    /// Unlock first, then quit.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let state = LockStatus.shared.state
        if TerminationPolicy.allowsQuit(state: state) { return .terminateNow }
        logger.notice("Quit refused while \(String(describing: state))")
        return .terminateCancel
    }

    /// Quitting means nobody is watching for you any more, so Claude's pushes go to the phone.
    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { ClaudePresenceMarker.shared.handle(.willQuit) }
    }

    /// Reopening Lockpaw (double-click in Applications, `open -a Lockpaw`) is the
    /// way back when the menu bar icon is hidden: restore the icon and open Settings.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") else { return true }
        UserDefaults.standard.set(true, forKey: Constants.showMenuBarIconKey)
        openSettingsWindow()
        return false
    }

    private func openSettingsWindow() {
        MainActor.assumeIsolated { SettingsWindowController.shared.show() }
    }

    private func showOnboarding() {
        let view = OnboardingView(hasCompletedOnboarding: Binding(
            get: { UserDefaults.standard.bool(forKey: "hasCompletedOnboarding") },
            set: { newValue in
                UserDefaults.standard.set(newValue, forKey: "hasCompletedOnboarding")
                if newValue {
                    self.onboardingWindow?.close()
                    self.onboardingWindow = nil
                }
            }
        ))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 540),
            styleMask: [.titled, .closable],
            backing: .buffered, defer: false
        )
        window.title = "Welcome to Lockpaw"
        window.contentView = NSHostingView(rootView: view)
        window.center()
        window.isReleasedWhenClosed = false
        onboardingWindow = window

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    private func scheduleHotkeyRefresh() {
        hotkeyRefreshWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hotkeyRefreshWork = nil
            self.hotkeyManager.refreshAfterSessionChange()
            // Accessibility can read as revoked for a moment after a macOS unlock; the
            // rebuild then fails, and the poll registers the hotkey once it's back.
            if UserDefaults.standard.bool(forKey: "hasCompletedOnboarding"), HotkeyConfig.enabled,
               !self.hotkeyManager.isRegistered, self.accessibilityPollTimer == nil {
                self.startAccessibilityPoll()
            }
        }
        hotkeyRefreshWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Constants.Timing.hotkeyRefreshDelay, execute: work)
    }

    private func startAccessibilityPoll() {
        accessibilityPollTimer?.invalidate()
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            if AccessibilityChecker.isEnabled {
                timer.invalidate()
                self.accessibilityPollTimer = nil
                logger.info("Accessibility granted — registering hotkey")
                self.hotkeyManager.reregister()
            }
        }
        accessibilityPollTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        let now = Date()
        guard now.timeIntervalSince(lastURLSchemeCall) > Constants.Timing.urlSchemeDebounce else { return }
        lastURLSchemeCall = now

        for url in urls {
            guard url.scheme == Constants.urlScheme else { continue }
            switch url.host {
            case "lock": NotificationCenter.default.post(name: .lockpawLock, object: nil)
            case "unlock": NotificationCenter.default.post(name: .lockpawUnlock, object: nil)
            case "unlock-password": NotificationCenter.default.post(name: .lockpawUnlockPassword, object: nil)
            case "toggle": NotificationCenter.default.post(name: .toggleLockpaw, object: nil)
            case "settings":
                UserDefaults.standard.set(true, forKey: Constants.showMenuBarIconKey)
                NotificationCenter.default.post(name: .lockpawOpenSettings, object: nil)
            #if DEBUG
            // Review the supporter card without waiting for its gates. Debug builds only.
            case "support-card": SupportAskController.shared.previewCard()
            case "support-card-welcome": SupportAskController.shared.previewWelcome()
            case let host? where host.hasPrefix("settings-"):
                let name = host.dropFirst("settings-".count).lowercased()
                if let section = SettingsSection.allCases.first(where: { $0.rawValue.lowercased() == name }) {
                    SettingsRequest.open(section)
                }
            #endif
            default: logger.warning("Unknown URL scheme: \(url.host ?? "nil")")
            }
        }
    }

    deinit {
        if let obs = hotkeyObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = pingDistributedObserver { DistributedNotificationCenter.default().removeObserver(obs) }
        if let obs = activityDistributedObserver { DistributedNotificationCenter.default().removeObserver(obs) }
        if let obs = openSettingsObserver { NotificationCenter.default.removeObserver(obs) }
        for (center, obs) in sessionChangeObservers { center.removeObserver(obs) }
    }
}
