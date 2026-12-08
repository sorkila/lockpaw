import Foundation
import Combine
import AppKit
import SwiftUI
import Carbon
import os.log

private let logger = Logger(subsystem: "com.eriknielsen.lockpaw", category: "LockController")

@MainActor
class LockController: ObservableObject {
    @Published private(set) var state: LockState = .unlocked {
        didSet {
            LockStatus.shared.update(state)
            ClaudePresenceMarker.shared.lockStateChanged(state)
        }
    }
    @Published var lockStartTime: Date?
    @Published var elapsedTime: TimeInterval = 0
    @Published private(set) var isAuthenticating = false {
        didSet { LockStatus.shared.authenticating = isAuthenticating }
    }
    @Published var lastError: String?
    @Published private(set) var unlockSucceeded = false
    @Published private(set) var failCount = 0
    /// Incremented on each agent ping that should pulse the lock screen. The lock
    /// screen watches this token to trigger a one-shot attention glow.
    @Published private(set) var pingPulse: Int = 0

    /// Every agent that pinged since the screen was locked, kept until unlock — after
    /// the glow pulses finish, the lock screen lists who is waiting and why.
    @Published private(set) var agentPings = AgentPingQueue()

    /// True while the armed-Touch-ID path is live for this lock session — deliberately not
    /// the precise in-flight state of one evaluation. The lock screen reads it for its
    /// unlock prompt, and that caption must not flicker: `.rearmImmediately` flips the
    /// in-flight state twice per finger press (a partial read is a rejection), and
    /// re-rendering the lock screen mid-breath re-targets the mascot's long breathing
    /// animation, which reads on screen as the dog stuttering and jumping in size. So this
    /// goes true on the first arm of a lock session and false only when the path really is
    /// gone — suspended, or the session over. `passiveEvaluationInFlight` carries the
    /// precise state for the tick.
    @Published private(set) var passiveAuthLive = false

    /// The overlay showing the lock screen's password field, or nil when it is closed. The
    /// armed Touch ID path is off and the app runs in kiosk mode for as long as it is set.
    @Published private(set) var passwordEntryScreen: Int? {
        didSet { LockStatus.shared.passwordEntryOpen = passwordEntryScreen != nil }
    }
    var passwordEntryActive: Bool { passwordEntryScreen != nil }

    /// The precise state: an evaluation is armed right now. Internal — never drives the UI.
    private var passiveEvaluationInFlight = false

    private let overlayManager = OverlayWindowManager()
    private let inputBlocker = InputBlocker()
    private let authenticator = Authenticator()
    private let sleepPreventer = SleepPreventer()
    private let presentationController = PresentationController()
    private let wallpaper = WallpaperController()

    private var timer: Timer?
    private var sleepObserver: Any?
    private var sessionLostObserver: Any?
    private var sessionActiveObserver: Any?
    private var inputBlockerFailedObserver: Any?
    private var accessibilityCheckTimer: Timer?
    private var errorClearTask: Task<Void, Never>?
    private var toggleObserver: Any?
    private var pingObserver: Any?
    /// `lockpaw://lock|unlock|unlock-password`. Here, not in MenuBarView: SwiftUI builds the
    /// MenuBarExtra content lazily, so observers there didn't exist until the menu had been
    /// opened once — and never with the menu bar icon hidden. Same reason as toggleObserver.
    private var urlSchemeObservers: [Any] = []
    private var systemLockObservers: [Any] = []
    /// macOS has locked its own session (lid closed with "require password", say). The
    /// Accessibility check reads false while it is, which must not force-unlock.
    private var systemScreenLocked = false
    /// A macOS lock began during this Lockpaw lock — what "unlock with your Mac" requires.
    private var systemLockSeenDuringLock = false
    private var authenticationInProgress = false
    private var sessionWasLost = false
    private var lastAuthFailTime: Date?
    private var lastPasswordActivity = Date.distantPast
    private var pingGate = PingGate()
    private var passiveAuthTask: Task<Void, Never>?
    /// Bumped by every arm and disarm so a late-resolving evaluation can tell it is stale.
    private var passiveAuthGeneration = 0
    /// Stable reasons not to arm again before the next lock(): biometry that is gone or
    /// locked out, or secure input coming up while armed.
    private var passiveAuthSuspended = false
    /// Whether this Mac can arm at all. Sampled once per lock session and again after sleep
    /// or a session switch, not on every tick — answering it builds an LAContext.
    private var biometryAvailable = false
    /// Secure-input reading taken as the current arm started, so the tick can tell a flip
    /// caused by arming from one that was already there.
    private var secureInputBeforeArm = false
    /// Consecutive lock ticks Lockpaw has been the front app while the sensor was armed.
    /// Reset by every arm.
    private var ownAppFrontTicks = 0

    init() {
        toggleObserver = NotificationCenter.default.addObserver(
            forName: .toggleLockpaw, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.state == .unlocked {
                    self.lock()
                } else if self.state == .locked {
                    if HotkeyConfig.requiresAuthenticationToUnlock {
                        self.requestUnlock()
                    } else {
                        self.quickUnlock()
                    }
                }
            }
        }

        sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Mid-check the tap needs rebuilding too, or a failed attempt returns to
                // .locked with a dead tap.
                if self.state == .unlocking { self.inputBlocker.reinstall() }
                guard self.state == .locked else { return }
                self.inputBlocker.reinstall()
                self.endPasswordEntry()
                self.overlayManager.blockSystemDialogs()
                self.armPassiveAuthAfterInterruption()
            }
        }

        sessionLostObserver = NotificationCenter.default.addObserver(
            forName: .lockpawSessionLost, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.state == .locked || self.state == .unlocking {
                    self.sessionWasLost = true
                    self.disarmPassiveAuth()
                    self.endPasswordEntry()
                    if self.authenticationInProgress {
                        self.authenticationInProgress = false
                        self.isAuthenticating = false
                        self.transitionTo(.locked)
                        self.lastError = "Session interrupted. Try again"
                        self.scheduleErrorClear()
                    }
                }
            }
        }

        sessionActiveObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self, self.state == .locked, self.sessionWasLost else { return }
                self.sessionWasLost = false
                self.inputBlocker.stopBlocking()
                self.inputBlocker.startBlocking()
                self.overlayManager.blockSystemDialogs()
                self.armPassiveAuthAfterInterruption()
            }
        }

        inputBlockerFailedObserver = NotificationCenter.default.addObserver(
            forName: .lockpawInputBlockerFailed, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.lastError = "Input blocking failed"
                try? await Task.sleep(nanoseconds: Constants.Timing.errorDisplayBeforeForceUnlockNs)
                self.forceUnlock()
            }
        }

        let urlActions: [(Notification.Name, LockState, (LockController) -> Void)] = [
            (.lockpawLock, .unlocked, { $0.lock() }),
            (.lockpawUnlock, .locked, { $0.requestUnlock() }),
            (.lockpawUnlockPassword, .locked, { $0.requestUnlock() }),
        ]
        urlSchemeObservers = urlActions.map { name, requiredState, action in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.state == requiredState else { return }
                    action(self)
                }
            }
        }

        let distributed = DistributedNotificationCenter.default()
        systemLockObservers = [
            distributed.addObserver(forName: .systemScreenLocked, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleSystemLock() }
            },
            distributed.addObserver(forName: .systemScreenUnlocked, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.handleSystemUnlock() }
            },
        ]

        _ = AgentSleepController.shared

        pingObserver = NotificationCenter.default.addObserver(
            forName: .lockpawPing, object: nil, queue: .main
        ) { [weak self] notification in
            guard let self else { return }
            let ping = AgentPing.from(userInfo: notification.userInfo)
            Task { @MainActor [weak self] in
                self?.handlePing(ping)
            }
        }
    }

    deinit {
        if let obs = toggleObserver { NotificationCenter.default.removeObserver(obs) }
        passiveAuthTask?.cancel()
        timer?.invalidate()
        accessibilityCheckTimer?.invalidate()
        errorClearTask?.cancel()
        if let obs = sleepObserver { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        if let obs = sessionLostObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = sessionActiveObserver { NSWorkspace.shared.notificationCenter.removeObserver(obs) }
        if let obs = inputBlockerFailedObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = pingObserver { NotificationCenter.default.removeObserver(obs) }
        for obs in urlSchemeObservers { NotificationCenter.default.removeObserver(obs) }
        for obs in systemLockObservers { DistributedNotificationCenter.default().removeObserver(obs) }
    }

    // MARK: - Public

    func lock() {
        guard transitionTo(.locking) else { return }
        SupportAskController.shared.lockStarted()
        guard AccessibilityChecker.isEnabled else {
            AccessibilityChecker.promptIfNeeded()
            transitionTo(.unlocked)
            return
        }

        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        sleepPreventer.preventSleep()

        let mirrorAll = UserDefaults.standard.integer(forKey: "multiDisplayMode") == 1
        let fadeTimeout = FadeToBlack.currentTimeout
        if UserDefaults.standard.bool(forKey: DesktopWallpaper.enabledKey) {
            wallpaper.begin(
                motion: WallpaperMotion.current,
                reduceMotion: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            )
        }
        guard overlayManager.showOverlay(contentFactory: { [weak self] index, isPrimary in
            guard let self else { return AnyView(Color.black) }
            let wallpaper = self.wallpaper.content(forScreenAt: index)
            return AnyView(OverlayRootView(
                controller: self,
                presentationController: self.presentationController,
                showsLockUI: isPrimary || mirrorAll,
                screenIndex: index,
                phaseOffset: mirrorAll ? 0 : CGFloat(index) * 0.15,
                wallpaper: wallpaper
            ))
        }, onOpaque: { [weak self] in
            // Arm only once the cover is opaque: the Touch ID prompt opens the moment the
            // sensor arms and would show through an overlay still fading in; after that it
            // sits behind the cover. The overlay manager drops this callback when the
            // overlay is dismissed, so a lock that ended (or was replaced) inside the fade
            // can't arm a later session early. A refusal here is covered by the tick.
            self?.armPassiveAuth()
        }) else {
            logger.error("Lock failed — no screens available for overlay")
            wallpaper.end()
            sleepPreventer.allowSleep()
            transitionTo(.unlocked)
            lastError = "No screens available"
            scheduleErrorClear()
            return
        }

        // After the overlay is up (the failure path above never starts anything) and
        // before transitionTo(.locked) below, so the state sink observes the entry
        // into .locked and arms the blackout timer.
        presentationController.start(timeout: fadeTimeout, state: $state, error: $lastError)

        Task {
            try? await Task.sleep(nanoseconds: Constants.Timing.inputBlockerDelayNs)
            // An unlock inside this window must win: starting the blocker now would leave the
            // keyboard dead with no lock screen up. See InputBlockPolicy.
            guard InputBlockPolicy.shouldStartDeferredBlocking(state: state) else { return }
            inputBlocker.startBlocking()
        }

        stopTimer()
        lockStartTime = Date()
        failCount = 0
        lastError = nil
        unlockSucceeded = false
        lastAuthFailTime = nil
        passiveAuthSuspended = false
        biometryAvailable = authenticator.isBiometryAvailable
        logger.info("lock: biometryAvailable=\(self.biometryAvailable)")
        errorClearTask?.cancel()

        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self,
                      self.state == .locked || self.state == .unlocking,
                      let start = self.lockStartTime else { return }
                self.elapsedTime = Date().timeIntervalSince(start)
                self.tickPassiveAuth()
            }
        }

        startAccessibilityMonitoring()
        sessionWasLost = false
        systemLockSeenDuringLock = false
        WebhookRelayController.shared.lockSessionBegan()
        pingGate.reset()
        transitionTo(.locked)
        LidSleepController.shared.lockBegan()
        AgentSleepController.shared.lockBegan(
            releaseHolds: { [weak self] in self?.sleepPreventer.allowSleep() },
            restoreHolds: { [weak self] in
                guard let self, self.state == .locked else { return }
                self.sleepPreventer.preventSleep()
            }
        )
    }

    /// Quick unlock via hotkey — no auth.
    func quickUnlock() {
        guard state == .locked, !authenticationInProgress else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        unlock()
    }

    /// Fallback unlock: show the password field on the lock screen. Every explicit unlock
    /// request lands here — the button, the menu, `lockpaw://unlock` and `unlock-password`,
    /// and the hotkey when authentication is required. Touch ID needs no request; it is
    /// armed while locked. `screenIndex` is the overlay the request came from, so in Mirror
    /// mode the field opens on the screen the user is looking at.
    ///
    /// Nothing here lowers the overlay. See `PasswordEntryPolicy` for why the system
    /// dialog this replaces was a bypass, and what guards the keyboard instead.
    func requestUnlock(onScreen screenIndex: Int? = nil) {
        guard state == .locked, !authenticationInProgress else { return }
        let screen = screenIndex ?? 0

        // Mirror mode: a click on another display's button moves the open field there.
        if let current = passwordEntryScreen {
            guard let screenIndex, screenIndex != current else { return }
            passwordEntryScreen = screenIndex
            overlayManager.focus(screenAt: screenIndex)
            notePasswordActivity()
            return
        }

        guard !refuseIfRateLimited() else { return }

        disarmPassiveAuth()
        passwordEntryScreen = screen
        lastError = nil
        overlayManager.enterKioskMode(screenAt: screen)
        notePasswordActivity()
    }

    /// The field is idle-checked from the lock tick, so typing keeps it open. Typing also
    /// counts as presence for fade to black: secure input hides these keystrokes from the
    /// input tap, which is what normally reports them.
    func notePasswordActivity() {
        lastPasswordActivity = Date()
        NotificationCenter.default.post(name: .lockpawPhysicalInput, object: nil)
    }

    /// Escape, the idle timeout, or the rate limit kicking in. The lock tick re-arms Touch
    /// ID within a second rather than this call: the field may still hold secure input in
    /// this turn, and arming would record it as already on and skip the tick's check.
    func cancelPasswordEntry() {
        guard passwordEntryActive, !authenticationInProgress else { return }
        endPasswordEntry()
    }

    func submitPassword(_ password: String) {
        guard state == .locked, passwordEntryActive, !authenticationInProgress else { return }
        // An empty Return is impatience, not an attempt; it must not spend the budget.
        guard !password.isEmpty else { return }
        guard !refuseIfRateLimited() else { return }
        guard transitionTo(.unlocking) else { return }
        authenticationInProgress = true
        isAuthenticating = true
        lastError = nil

        Task { @MainActor in
            let authenticated = await authenticator.verifyPassword(password)

            // A session switch mid-check already put us back to .locked.
            guard state == .unlocking else { return }
            authenticationInProgress = false
            isAuthenticating = false

            if authenticated {
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                unlockSucceeded = true
                try? await Task.sleep(nanoseconds: Constants.Timing.unlockSuccessAnimNs)
                guard !Task.isCancelled else { return }
                unlock()
            } else {
                handleAuthFailure()
            }
        }
    }

    // MARK: - Private

    /// React to an agent ping per `PingDecision` (nothing unless locked). `PingIntake`
    /// records every ping, so two agents finishing together both get a row; only the
    /// glow, the notification and the relay go through `PingGate`.
    private func handlePing(_ ping: AgentPing) {
        let soundEnabled = UserDefaults.standard.bool(forKey: Constants.agentPingSoundKey)
        let decision = PingDecision.make(state: state, soundEnabled: soundEnabled)
        var queue = agentPings
        let announce = PingIntake.receive(ping, decision: decision, queue: &queue, gate: &pingGate)
        // Publish only a real change: a repeat in the same state leaves the queue as it
        // was, and an empty publish would still re-render the lock screen mid-breath.
        if queue != agentPings { agentPings = queue }
        guard announce else { return }
        if decision.shouldPulse {
            pingPulse &+= 1
            presentationController.notePing()
        }
        if decision.shouldNotify {
            AgentNotifier.shared.notify(body: ping.summary() + ".", withSound: decision.withSound)
            WebhookRelayController.shared.relay(ping)
        }
    }

    /// The notification is only a hint (any process can post it). For holding off the
    /// Accessibility force-unlock it is enough — believing a fake one only keeps Lockpaw
    /// locked. For "Unlock with your Mac" the window server has to confirm it, now or a
    /// moment later in case the notification raced the state change.
    private func handleSystemLock() {
        systemScreenLocked = true
        guard state == .locked || state == .unlocking else { return }
        if SystemSession.isScreenLocked {
            systemLockSeenDuringLock = true
            return
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: Constants.Timing.systemLockConfirmDelayNs)
            guard let self else { return }
            guard SystemSession.isScreenLocked else {
                // Never confirmed: a stray or forged notification. Drop the hint too, so it
                // can't keep holding off a real Accessibility revocation.
                self.systemScreenLocked = false
                return
            }
            if self.state == .locked || self.state == .unlocking { self.systemLockSeenDuringLock = true }
        }
    }

    /// macOS itself was unlocked. With "unlock with your Mac" on, and a confirmed macOS lock
    /// that began during this Lockpaw lock, Lockpaw comes down too; otherwise it stays up and
    /// gets its taps and sensor back — a locked session can kill both.
    private func handleSystemUnlock() {
        let sessionStillLocked = SystemSession.isScreenLocked
        if !sessionStillLocked { systemScreenLocked = false }
        let unlocksToo = SystemLockPolicy.unlocksAfterSystemUnlock(
            state: state,
            systemLockSeenDuringLock: systemLockSeenDuringLock,
            sessionReportsLocked: sessionStillLocked,
            settingEnabled: UserDefaults.standard.bool(forKey: Constants.unlockWithMacKey)
        )
        if !sessionStillLocked { systemLockSeenDuringLock = false }
        if state == .unlocking { inputBlocker.reinstall() }
        guard state == .locked else { return }
        if unlocksToo {
            logger.info("macOS unlocked after a confirmed macOS lock during this session — unlocking (setting on)")
            unlock()
            return
        }
        inputBlocker.reinstall()
        endPasswordEntry()
        overlayManager.blockSystemDialogs()
        armPassiveAuthAfterInterruption()
    }

    private func handleAuthFailure() {
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
        failCount += 1
        lastAuthFailTime = Date()
        lastError = failCount >= Constants.Timing.maxAuthAttempts ? "Too many attempts. Wait \(Int(Constants.Timing.authRateLimitCooldown)) seconds." : "Try again"

        transitionTo(.locked)
        scheduleErrorClear()
        // Stay in the field for another try, unless the cooldown just started — then close
        // it. `armPassiveAuth` respects the cooldown, so the sensor stays cold until it ends.
        if failCount >= Constants.Timing.maxAuthAttempts {
            cancelPasswordEntry()
        }
    }

    /// True (and the error shown) when the 30s cooldown after three failures is running.
    private func refuseIfRateLimited() -> Bool {
        guard failCount >= Constants.Timing.maxAuthAttempts, let lastFail = lastAuthFailTime,
              Date().timeIntervalSince(lastFail) < Constants.Timing.authRateLimitCooldown else { return false }
        let remaining = Int(Constants.Timing.authRateLimitCooldown - Date().timeIntervalSince(lastFail))
        lastError = "Too many attempts. Wait \(remaining)s."
        scheduleErrorClear()
        return true
    }

    private func endPasswordEntry() {
        guard passwordEntryActive else { return }
        passwordEntryScreen = nil
        overlayManager.exitKioskMode()
    }

    private func scheduleErrorClear() {
        errorClearTask?.cancel()
        errorClearTask = Task {
            try? await Task.sleep(nanoseconds: Constants.Timing.errorAutoClearNs)
            if !Task.isCancelled, lastError != nil { lastError = nil }
        }
    }

    @discardableResult
    private func transitionTo(_ newState: LockState) -> Bool {
        guard state.canTransition(to: newState) else {
            logger.warning("Invalid transition: \(String(describing: self.state)) → \(String(describing: newState))")
            return false
        }
        state = newState
        return true
    }

    private func unlock() {
        // An unlock is Lockpaw having done its job: the one moment the support ask may come
        // up (the card or the menu, never here). After a ping, the card only when every
        // agent finished; one waiting on a permission prompt is not a breakpoint. Without a
        // ping, it only counts toward the cover-only route to the same card.
        if agentPings.isEmpty {
            SupportAskController.shared.noteUnlock(.plain)
        } else {
            let allFinished = agentPings.pings.allSatisfy { $0.kind.status == .done }
            SupportAskController.shared.noteUnlock(.afterPings(allFinished: allFinished))
        }
        presentationController.stop()
        disarmPassiveAuth(endingSession: true)
        endPasswordEntry()
        stopAccessibilityMonitoring()
        stopTimer()
        errorClearTask?.cancel()
        lockStartTime = nil
        elapsedTime = 0
        clearAgentAttention()
        state = .unlocked
        overlayManager.dismissOverlay(animated: true)
        wallpaper.end()
        inputBlocker.stopBlocking()
        sleepPreventer.allowSleep()
        LidSleepController.shared.lockEnded()
        AgentSleepController.shared.lockEnded()
    }

    private func forceUnlock() {
        presentationController.stop()
        disarmPassiveAuth(endingSession: true)
        endPasswordEntry()
        authenticationInProgress = false
        isAuthenticating = false
        authenticator.cancelPending()
        stopAccessibilityMonitoring()
        stopTimer()
        errorClearTask?.cancel()
        lockStartTime = nil
        elapsedTime = 0
        clearAgentAttention()
        state = .unlocked
        overlayManager.dismissOverlay()
        wallpaper.end()
        inputBlocker.stopBlocking()
        sleepPreventer.allowSleep()
        LidSleepController.shared.lockEnded()
        AgentSleepController.shared.lockEnded()
    }

    // MARK: - Passive Touch ID

    /// Arm the sensor so a finger press unlocks with no click first. Always disarms first,
    /// so there is never more than one LAContext in flight.
    private func armPassiveAuth() {
        // Ask before disarming. `disarmPassiveAuth` bumps the generation, and the generation
        // is what a committed unlock checks — so disarming first meant a tick that then
        // refused to arm (because an unlock was committed) still invalidated that unlock,
        // and the lock screen sat there with the mascot mid-success until the hotkey was
        // used. Measured: the tick landed 351ms into the 400ms success window.
        // The password field holds activation for its kiosk mode; an armed evaluation would
        // hand it to the LocalAuthentication agent and lift the kiosk options mid-typing.
        guard !passwordEntryActive else { return }
        guard PassiveAuthPolicy.shouldArm(
            state: state,
            unlockCommitted: unlockSucceeded,
            biometryAvailable: biometryAvailable,
            suspended: passiveAuthSuspended,
            authenticationInProgress: authenticationInProgress,
            failCount: failCount,
            lastFailure: lastAuthFailTime,
            now: Date()
        ) else {
            logger.debug("passiveAuth: arm refused — state=\(String(describing: self.state)), committed=\(self.unlockSucceeded), biometry=\(self.biometryAvailable), suspended=\(self.passiveAuthSuspended), authInProgress=\(self.authenticationInProgress), failCount=\(self.failCount)")
            return
        }

        disarmPassiveAuth()

        // Notice, not info: macOS keeps notice lines, so a Touch ID that went quiet can be
        // read back from the log afterwards. A handful per lock.
        logger.notice("passiveAuth: arming (failCount=\(self.failCount, privacy: .public))")
        let generation = passiveAuthGeneration
        secureInputBeforeArm = IsSecureEventInputEnabled()
        ownAppFrontTicks = 0
        passiveEvaluationInFlight = true
        passiveAuthLive = true
        passiveAuthTask = Task { @MainActor [weak self] in
            await self?.runPassiveAuth(generation: generation)
        }
    }

    /// Sleep and session switches both invalidate the evaluation and can change enrolment
    /// under us, so re-sample availability before arming again.
    private func armPassiveAuthAfterInterruption() {
        // Tear the interrupted evaluation down explicitly. `armPassiveAuth` only disarms
        // once it has decided to arm, so a refusal here (rate-limited) must not leave a
        // stale context armed behind the overlay.
        disarmPassiveAuth()
        // A stand-down is "stable for this lock session", but a wake, a macOS unlock or a
        // user switch is a fresh start: whatever ended the old evaluation (the macOS lock
        // cancelling it, the sensor gone while the display slept) may be over. Leaving the
        // latch set meant a long lock came back with Touch ID dead until the next lock.
        // One arm per interruption cannot spin, and a real lockout just stands down again.
        passiveAuthSuspended = false
        biometryAvailable = authenticator.isBiometryAvailable
        armPassiveAuth()
    }

    /// Cancelling the Swift task does not stop the evaluation — the LAContext has to be
    /// invalidated too, or the sensor stays armed after the overlay is gone.
    /// `endingSession` distinguishes a handoff from a teardown: the button path and a
    /// session switch disarm and re-arm within the same lock, and must leave the published
    /// flag alone, while unlocking really does end the path.
    private func disarmPassiveAuth(endingSession: Bool = false) {
        passiveAuthGeneration &+= 1
        passiveEvaluationInFlight = false
        if endingSession { passiveAuthLive = false }
        guard let task = passiveAuthTask else { return }
        passiveAuthTask = nil
        task.cancel()
        authenticator.cancelPending()
    }

    private func runPassiveAuth(generation: Int) async {
        let result = await authenticator.armBiometrics()
        logger.notice("passiveAuth: ended authenticated=\(result.authenticated, privacy: .public) error=\(result.errorCode.map { String($0.rawValue) } ?? "nil", privacy: .public) generation=\(generation, privacy: .public)/\(self.passiveAuthGeneration, privacy: .public) state=\(String(describing: self.state), privacy: .public)")
        guard generation == passiveAuthGeneration, state == .locked else { return }
        passiveEvaluationInFlight = false

        switch PassiveAuthPolicy.outcome(result) {
        case .unlock:
            logger.notice("passiveAuth: match, unlocking")
            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
            // The finger press is itself the confirmation, so this path does not hold the
            // lock screen for the success beat the way the button path does — after a
            // dialog a beat reads as acknowledgement, after a touch it reads as lag.
            // The mascot's scale-and-fade plays over the overlay's own dismiss animation.
            unlockSucceeded = true
            // Deliberately not generation-guarded: the sensor matched, so the unlock is
            // committed and no arming bookkeeping may cancel it. State is the only thing
            // that can still make it moot (a hotkey unlock landing first).
            guard state == .locked else { return }
            unlock()

        case .rearmImmediately:
            // Deliberately silent: no haptic, no lastError, no attempt spent. A rejected
            // finger may well be a bag strap, and the user who meant it can simply touch
            // again — the sensor is live before their hand is back.
            armPassiveAuth()

        case .rearmOnNextTick:
            break

        case .standDown:
            logger.notice("passiveAuth: standing down for this lock (error=\(result.errorCode.map { String($0.rawValue) } ?? "nil", privacy: .public))")
            passiveAuthSuspended = true
            passiveAuthLive = false
        }
    }

    /// Rides the one-second lock tick, which is already running for the elapsed clock.
    private func tickPassiveAuth() {
        guard state == .locked else { return }

        if passwordEntryActive {
            if PasswordEntryPolicy.hasExpired(lastActivity: lastPasswordActivity, now: Date()) {
                logger.info("Password field idle — closing it and re-arming Touch ID")
                cancelPasswordEntry()
            }
            return
        }

        if passiveEvaluationInFlight {
            // Secure input hides keystrokes from event taps (the #10 bypass), so an armed
            // sensor that turned it on would silently kill the unlock hotkey — the primary
            // way out. Measurement says the biometric prompt leaves it alone, unlike the
            // password sheet, but one early sample is the shape that fails worst: a later
            // flip on a slower machine or a future OS would go unnoticed for the whole
            // session with no recovery. So keep looking for as long as we stay armed.
            if PassiveAuthPolicy.secureInputBlamesArming(
                secureInputBeforeArm: secureInputBeforeArm,
                secureInputNow: IsSecureEventInputEnabled(),
                systemScreenLocked: SystemSession.isScreenLocked
            ) {
                logger.warning("Secure input came up while Touch ID was armed — standing down, hotkey unlock takes priority")
                passiveAuthSuspended = true
                disarmPassiveAuth(endingSession: true)
                return
            }
            // Another app coming forward stops the sensor without ending the evaluation,
            // so nothing else would ever notice. So does Lockpaw itself holding the front
            // (a click on the lock screen), after a few ticks' grace. Re-arming brings the
            // prompt back to the front; at tick pace, an app that keeps grabbing focus
            // costs one arm a second.
            let frontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            let own = Bundle.main.bundleIdentifier
            ownAppFrontTicks = frontmost != nil && frontmost == own ? ownAppFrontTicks + 1 : 0
            if PassiveAuthPolicy.armedPromptLostFocus(
                frontmostBundleID: frontmost,
                ownBundleID: own,
                systemScreenLocked: SystemSession.isScreenLocked,
                ownAppFrontTicks: ownAppFrontTicks
            ) {
                logger.notice("passiveAuth: Touch ID prompt lost focus to \(frontmost ?? "?", privacy: .public), re-arming")
                armPassiveAuthAfterInterruption()
            }
            return
        }

        logger.debug("passiveAuth: tick found nothing armed — re-arming")
        // Nothing armed while the screen is still covered: an evaluation the system
        // cancelled or expired under us, including after hours of being armed. Re-arming
        // from the tick rather than from the outcome caps retries at one a second, so an
        // ending that repeats without user input cannot spin.
        armPassiveAuth()
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
    }

    /// Once unlocked, the agent banners in Notification Center are stale — the user
    /// is back at the machine. Drop the queue and the delivered notifications together.
    private func clearAgentAttention() {
        agentPings.clear()
        AgentNotifier.shared.clearDelivered()
    }

    private func startAccessibilityMonitoring() {
        accessibilityCheckTimer?.invalidate()
        accessibilityCheckTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor [weak self] in
                guard let self, self.state == .locked,
                      SystemLockPolicy.forceUnlocksForAccessibility(
                          trusted: AccessibilityChecker.isEnabled,
                          systemScreenLocked: self.systemScreenLocked || SystemSession.isScreenLocked
                      ) else { return }
                logger.critical("Accessibility revoked while locked — force unlocking")
                self.lastError = "Accessibility permission revoked"
                try? await Task.sleep(nanoseconds: Constants.Timing.errorDisplayBeforeForceUnlockNs)
                self.forceUnlock()
            }
        }
    }

    private func stopAccessibilityMonitoring() {
        accessibilityCheckTimer?.invalidate()
        accessibilityCheckTimer = nil
    }
}
