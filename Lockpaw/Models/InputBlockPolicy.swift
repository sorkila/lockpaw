import Foundation

/// Pure rules that keep the lock hotkey from stranding the keyboard, free of event taps and
/// timers so both can be unit-tested directly.
enum InputBlockPolicy {
    /// Holding the hotkey auto-repeats its keyDown. Each repeat used to toggle, so a held key
    /// flipped lock → unlock → lock, fast enough to land an unlock inside the window below.
    /// Only the first press toggles; repeats are swallowed.
    static func hotkeyShouldToggle(isAutorepeat: Bool) -> Bool {
        !isAutorepeat
    }

    /// `lock()` starts the keyboard blocker a beat after the overlay appears. If an unlock
    /// lands inside that beat, starting it anyway leaves the keyboard blocked with no cover
    /// up; the hotkey is then the only way out. So the deferred start only goes ahead while
    /// the screen is still locked.
    static func shouldStartDeferredBlocking(state: LockState) -> Bool {
        state == .locked
    }
}

/// One physical press of the hotkey can reach Lockpaw by more than one route: the hotkey
/// tap, the Carbon hotkey (the only route that survives another app's Secure Input), the
/// input blocker's tap while locked, and the password field's key monitor. Each route
/// reports the press; the gate lets the first one through and drops the rest, so a press
/// toggles once. A second toggle inside the window would land on `.locking` or
/// `.unlocking` and do nothing anyway, so the window costs a real double press nothing.
struct HotkeyPressGate {
    static let window: TimeInterval = 0.35

    private var lastAdmitted: TimeInterval?

    /// `now` is a monotonic clock reading (`ProcessInfo.systemUptime`).
    mutating func admits(at now: TimeInterval) -> Bool {
        if let lastAdmitted, now >= lastAdmitted, now - lastAdmitted < Self.window { return false }
        lastAdmitted = now
        return true
    }
}
