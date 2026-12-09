import AppKit
import IOKit.pwr_mgt
import os.log

private let logger = Logger(subsystem: "com.eriknielsen.lockpaw", category: "AgentSleep")

/// "Sleep when agents finish", app side. Tracks agent sessions from activity reports and
/// pings for the whole life of the app, so a session that started before the lock counts,
/// and while locked runs `AgentSleepPolicy` on every report and on a slow tick. The policy
/// decides; this class gathers the inputs and carries out the actions. Presence restarts
/// the quiet spell: keyboard, scroll and password typing arrive as `.lockpawPhysicalInput`,
/// and the mouse through monitors of its own while locked, physical events only. Before
/// asking for sleep it lifts lid-closed mode and waits for the helper, since `disablesleep`
/// refuses even an explicit sleep.
@MainActor
final class AgentSleepController {
    static let shared = AgentSleepController()

    private var activity = AgentActivity()
    private var policyState = AgentSleepPolicy.State()
    private var locked = false
    private var timer: Timer?
    private var observers: [Any] = []
    private var mouseMonitors: [Any] = []
    private var lastPresence = Date.distantPast
    private var lastStatus: String?
    private var lastPresenceLog = Date.distantPast
    private var releaseHolds: (() -> Void)?
    private var restoreHolds: (() -> Void)?

    private var enabled: Bool { UserDefaults.standard.bool(forKey: AgentSleepPolicy.enabledKey) }

    private var delay: TimeInterval {
        let minutes = UserDefaults.standard.object(forKey: AgentSleepPolicy.delayKey) as? Int
        return AgentSleepPolicy.delay(minutes: minutes ?? AgentSleepPolicy.defaultDelayMinutes)
    }

    private init() {
        observers.append(NotificationCenter.default.addObserver(
            forName: .lockpawAgentActivity, object: nil, queue: .main
        ) { [weak self] notification in
            guard let report = AgentActivity.report(from: notification.userInfo) else { return }
            Task { @MainActor in self?.record(report) }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .lockpawPing, object: nil, queue: .main
        ) { [weak self] notification in
            let ping = AgentPing.from(userInfo: notification.userInfo)
            guard let event = AgentActivity.event(for: ping.kind), let session = ping.sessionID else { return }
            Task { @MainActor in
                self?.record(AgentActivity.Report(agent: ping.agent, sessionID: session, event: event))
            }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: .lockpawPhysicalInput, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in self?.notePresence() }
        })
    }

    private func notePresence() {
        guard locked else { return }
        let now = Date()
        let next = AgentSleepPolicy.notingPresence(policyState, now: now)
        if next != policyState, now.timeIntervalSince(lastPresenceLog) >= 60 {
            lastPresenceLog = now
            logger.notice("someone is at the Mac: quiet spell restarted")
        }
        policyState = next
    }

    /// The pointer moving or clicking over the lock screen is someone at the Mac too.
    /// Physical events only, the same rule fade to black uses: agent automation nudging
    /// the mouse must not hold the Mac awake.
    private func startMouseMonitors() {
        stopMouseMonitors()
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let handle: (NSEvent) -> Void = { [weak self] event in
            guard PresentationController.isPhysical(event) else { return }
            Task { @MainActor [weak self] in
                guard let self else { return }
                let now = Date()
                guard now.timeIntervalSince(self.lastPresence) >= 1 else { return }
                self.lastPresence = now
                self.notePresence()
            }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: handle) {
            mouseMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { event in
            handle(event)
            return event
        }) {
            mouseMonitors.append(local)
        }
    }

    private func stopMouseMonitors() {
        for monitor in mouseMonitors { NSEvent.removeMonitor(monitor) }
        mouseMonitors.removeAll()
    }

    // MARK: - Lock lifecycle

    /// `release` lets the Mac sleep (Lockpaw's idle assertion); `restore` puts it back.
    func lockBegan(releaseHolds release: @escaping () -> Void, restoreHolds restore: @escaping () -> Void) {
        releaseHolds = release
        restoreHolds = restore
        locked = true
        policyState = AgentSleepPolicy.State()
        lastStatus = nil
        logger.notice("lock began: setting \(self.enabled ? "on" : "off", privacy: .public), delay \(Int(self.delay / 60), privacy: .public) min")
        startMouseMonitors()
        evaluate()
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Constants.Timing.agentSleepCheckInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.evaluate() }
        }
    }

    func lockEnded() {
        if locked { logger.notice("lock ended") }
        locked = false
        lastStatus = nil
        stopMouseMonitors()
        timer?.invalidate()
        timer = nil
        releaseHolds = nil
        restoreHolds = nil
        evaluate()
    }

    // MARK: - Policy

    private func record(_ report: AgentActivity.Report) {
        if locked, report.event == .finished || report.event == .ended || report.event == .waiting {
            logger.notice("\(report.agent ?? "-", privacy: .public) \(report.sessionID.prefix(8), privacy: .public): \(String(describing: report.event), privacy: .public)")
        }
        activity.record(report, at: Date())
        if locked { evaluate() }
    }

    private func evaluate() {
        let now = Date()
        let (next, action) = AgentSleepPolicy.step(
            policyState,
            enabled: enabled,
            locked: locked,
            activeSessions: activity.activeSessions(at: now),
            now: now,
            delay: delay
        )
        policyState = next
        if locked { logStatusChange(activeSessions: activity.liveSessions(at: now), now: now) }

        switch action {
        case .none:
            break
        case .sleep:
            logger.notice("every tracked agent session has finished: releasing holds, then sleeping")
            releaseHolds?()
            LidSleepController.shared.setReleasedForAgents(true) {
                Self.sleepNow()
            }
        case .restoreHolds:
            logger.notice("agent work resumed (or the setting was turned off): holding sleep off again")
            restoreHolds?()
            LidSleepController.shared.setReleasedForAgents(false)
        }
    }

    /// While locked, one notice line each time the reason the Mac is (or isn't) asleep
    /// changes: a session starting or finishing, the quiet spell starting, sleep. Tool calls
    /// coming and going inside a session don't change it, so a busy agent logs nothing.
    private func logStatusChange(activeSessions sessions: [AgentActivity.SessionSummary], now: Date) {
        let status: String
        if !enabled {
            status = "setting off"
        } else if !sessions.isEmpty {
            status = "held awake by \(sessions.count) session(s)"
        } else if !policyState.sawWork {
            status = "no tracked agent has worked during this lock: staying awake"
        } else if policyState.released {
            status = "sleep requested; holds stay released until an agent works again"
        } else if let since = policyState.idleSince {
            let at = since.addingTimeInterval(delay)
            status = "every tracked session has finished: quiet since \(Self.clock(since)), sleep at \(Self.clock(at))"
        } else {
            status = "idle"
        }
        guard status != lastStatus else { return }
        lastStatus = status
        let detail = sessions.map(\.line).joined(separator: "; ")
        logger.notice("\(status, privacy: .public)\(detail.isEmpty ? "" : " [\(detail)]", privacy: .public)")
    }

    private static func clock(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .standard)
    }

    /// The console user may ask for sleep. Forced sleep overrides idle-sleep assertions,
    /// other apps' included; only `disablesleep` (lifted above) can refuse it.
    private static func sleepNow() {
        let port = IOPMFindPowerManagement(mach_port_t(MACH_PORT_NULL))
        guard port != 0 else {
            logger.error("IOPMFindPowerManagement failed: can't request sleep")
            return
        }
        let result = IOPMSleepSystem(port)
        IOServiceClose(port)
        if result != kIOReturnSuccess {
            logger.error("IOPMSleepSystem failed: \(result, privacy: .public)")
        } else {
            logger.notice("IOPMSleepSystem accepted")
        }
    }
}
