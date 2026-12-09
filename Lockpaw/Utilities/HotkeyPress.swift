import Foundation

/// Where every route that recognises the hotkey reports a press (see `HotkeyPressGate`).
/// Main thread only: the gate is plain state.
enum HotkeyPress {
    private static var gate = HotkeyPressGate()

    static func toggle() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard gate.admits(at: ProcessInfo.processInfo.systemUptime) else { return }
        NotificationCenter.default.post(name: .toggleLockpaw, object: nil)
    }
}
