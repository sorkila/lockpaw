import Foundation

/// "Sleep when agents finish": while locked, once every agent session Lockpaw saw active
/// (working, running a command, or waiting on the user) has finished and the chosen delay
/// has passed, put the Mac to sleep. A pure reducer, so every branch is unit-tested;
/// `AgentSleepController` gathers the inputs and runs the actions.
///
/// Nothing happens unless a tracked session was active during this lock (`sawWork`): a
/// lock with no agent Lockpaw can see keeps the Mac awake, as before. Sleep is asked for
/// once per quiet spell (`released`); the holds then stay released, so after a wake the Mac
/// sleeps on its own schedule until an agent starts working again (`.restoreHolds`).
/// Unlocking puts the holds back itself, and the next lock starts fresh.
enum AgentSleepPolicy {
    static let enabledKey = "sleepWhenAgentsFinish"
    static let delayKey = "sleepWhenAgentsFinishDelay"
    static let delayOptions = [5, 15, 30]
    static let defaultDelayMinutes = 5

    /// The stored delay, falling back to the default for anything not offered.
    static func delay(minutes: Int) -> TimeInterval {
        TimeInterval((delayOptions.contains(minutes) ? minutes : defaultDelayMinutes) * 60)
    }

    struct State: Equatable {
        var sawWork = false
        var idleSince: Date?
        var released = false
    }

    enum Action: Equatable {
        case none
        case sleep
        case restoreHolds
    }

    static func step(
        _ state: State,
        enabled: Bool,
        locked: Bool,
        activeSessions: Int,
        now: Date,
        delay: TimeInterval
    ) -> (State, Action) {
        guard locked else { return (State(), .none) }
        guard enabled else { return (State(), state.released ? .restoreHolds : .none) }

        var next = state
        if activeSessions > 0 {
            next.sawWork = true
            next.idleSince = nil
            guard state.released else { return (next, .none) }
            next.released = false
            return (next, .restoreHolds)
        }

        guard next.sawWork, !next.released else { return (next, .none) }
        let since = next.idleSince ?? now
        next.idleSince = since
        guard now.timeIntervalSince(since) >= delay else { return (next, .none) }
        next.released = true
        return (next, .sleep)
    }

    /// Someone is at the keyboard (typing the password, say): restart the quiet spell, so
    /// the Mac never goes to sleep under them.
    static func notingPresence(_ state: State, now: Date) -> State {
        guard !state.released, state.idleSince != nil else { return state }
        var next = state
        next.idleSince = now
        return next
    }
}
