import Cocoa
import Carbon
import os.log

private let logger = Logger(subsystem: "com.eriknielsen.lockpaw", category: "HotkeyManager")

/// Manages global hotkey detection using a CGEventTap on a dedicated background thread.
/// Running on its own thread with its own run loop bypasses the LSUIElement activation
/// issue where the main run loop doesn't process events until user interaction.
/// The tap is a `.defaultTap` so the hotkey can be consumed rather than delivered to
/// whatever is frontmost as well. Requires Accessibility permission.
///
/// The same shortcut is also registered as a Carbon hotkey. While any app holds Secure
/// Input (Terminal with Secure Keyboard Entry on, a password field), macOS hands keystrokes
/// to no event tap at all, so the tap alone left the shortcut dead with no message. Carbon
/// hotkeys are matched by the system and still fire then (checked on macOS 26 with
/// Terminal holding Secure Input). Both routes report to `HotkeyPress`, which lets one
/// press toggle once.
class HotkeyManager {
    private var eventTap: CFMachPort?
    private var tapThread: Thread?
    private var tapRunLoop: CFRunLoop?
    private var carbonHotKey: EventHotKeyRef?
    private(set) var isRegistered = false

    func registerHotkey() {
        if isRegistered {
            guard !AXIsProcessTrusted() else { return }
            // Accessibility was revoked (dead tap) — tear down and re-register
            logger.info("registerHotkey: tap registered but Accessibility revoked — re-registering")
            unregisterHotkey()
        }

        guard AXIsProcessTrusted() else {
            logger.warning("registerHotkey: skipped — Accessibility not granted")
            return
        }

        logger.info("registerHotkey: accessibility=\(AXIsProcessTrusted())")

        // Create the event tap on the calling thread first
        eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: 1 << CGEventType.keyDown.rawValue,
            callback: { _, type, event, refcon -> Unmanaged<CGEvent>? in
                // Re-enable if the tap gets disabled by the system
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let refcon {
                        let manager = Unmanaged<HotkeyManager>.fromOpaque(refcon).takeUnretainedValue()
                        if let tap = manager.eventTap {
                            CGEvent.tapEnable(tap: tap, enable: true)
                        }
                    }
                    return Unmanaged.passUnretained(event)
                }

                let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
                let flags = event.flags

                let savedKeyCode = HotkeyConfig.keyCode
                let savedMods = HotkeyConfig.modifiers

                guard keyCode == savedKeyCode else { return Unmanaged.passUnretained(event) }

                var matches = true
                if savedMods & cmdKey != 0 { matches = matches && flags.contains(.maskCommand) }
                if savedMods & shiftKey != 0 { matches = matches && flags.contains(.maskShift) }
                if savedMods & optionKey != 0 { matches = matches && flags.contains(.maskAlternate) }
                if savedMods & controlKey != 0 { matches = matches && flags.contains(.maskControl) }

                if matches {
                    // A held key auto-repeats; only the first press toggles (InputBlockPolicy).
                    let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
                    if InputBlockPolicy.hotkeyShouldToggle(isAutorepeat: isRepeat) {
                        DispatchQueue.main.async { HotkeyPress.toggle() }
                    }
                    // Swallow it. A .listenOnly tap cannot, so the hotkey's own key used to
                    // reach the frontmost app as well — locking from a terminal with
                    // Cmd+Shift+L typed an "L" at the prompt. Only the matched keyDown is
                    // consumed; every other key passes through untouched. The orphaned
                    // keyUp is harmless (nothing acts on a keyUp alone).
                    return nil
                }

                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )

        guard let eventTap else {
            logger.error("Failed to create event tap for hotkey")
            return
        }

        // Run the event tap on a dedicated background thread with its own run loop.
        // This avoids the LSUIElement main run loop activation issue entirely.
        // The thread takes its own tap rather than reading `self.eventTap` once it starts:
        // a rebuild that lands before it runs must not hand it the replacement's tap.
        let thread = Thread { [weak self, tap = eventTap] in
            guard let self, CFMachPortIsValid(tap) else { return }

            self.tapRunLoop = CFRunLoopGetCurrent()

            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
            CFRunLoopAddSource(CFRunLoopGetCurrent(), source, .commonModes)
            CGEvent.tapEnable(tap: tap, enable: true)

            logger.info("registerHotkey: event tap running on background thread")

            CFRunLoopRun()

            logger.info("registerHotkey: background run loop exited")
        }
        thread.name = "com.eriknielsen.lockpaw.hotkey"
        thread.qualityOfService = .userInteractive
        thread.start()
        tapThread = thread

        registerCarbonHotkey()

        isRegistered = true
        logger.info("registerHotkey: complete")
    }

    func unregisterHotkey() {
        guard isRegistered else { return }

        if let tap = eventTap {
            CGEvent.tapEnable(tap: tap, enable: false)
            // Invalidating removes the port's run loop source, so the tap thread's run loop
            // exits even when `tapRunLoop` isn't set yet (a rebuild racing the thread's start).
            CFMachPortInvalidate(tap)
        }
        if let rl = tapRunLoop { CFRunLoopStop(rl) }
        tapRunLoop = nil
        tapThread = nil
        eventTap = nil
        unregisterCarbonHotkey()
        isRegistered = false
        logger.info("unregisterHotkey: complete")
    }

    func reregister() {
        logger.info("reregister called")
        unregisterHotkey()
        registerHotkey()
    }

    /// Rebuild a registered tap after the system slept, the macOS session was locked, or
    /// the user switched away and back. Like InputBlocker's tap, the old one may be dead
    /// even though it still exists and reads as enabled, and nothing else would ever notice:
    /// the hotkey just stops working until relaunch (#29). Unregistered stays unregistered.
    func refreshAfterSessionChange() {
        guard isRegistered else { return }
        logger.info("refreshAfterSessionChange: rebuilding the hotkey tap")
        reregister()
    }

    func setEnabled(_ enabled: Bool) {
        if enabled { registerHotkey() } else { unregisterHotkey() }
    }

    deinit { unregisterHotkey() }

    // MARK: - Carbon hotkey

    private static let carbonSignature = OSType(0x4C4B_5057) // "LKPW"
    private static var carbonHandlerInstalled = false
    /// Between a Carbon press and its release. Guards against repeats from a held key the
    /// way the taps' autorepeat check does.
    private static var carbonKeyHeld = false

    private func registerCarbonHotkey() {
        Self.installCarbonHandlerIfNeeded()
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(
            UInt32(HotkeyConfig.keyCode),
            UInt32(HotkeyConfig.modifiers),
            EventHotKeyID(signature: Self.carbonSignature, id: 1),
            GetEventDispatcherTarget(),
            0,
            &ref
        )
        // A failure leaves the tap as the only route, as before: another app may own the
        // same combination, and macOS refuses some (Option alone, Option+Shift).
        guard status == noErr, let ref else {
            logger.error("registerHotkey: Carbon hotkey refused (\(status, privacy: .public)) — tap only, so it won't work under Secure Input")
            return
        }
        carbonHotKey = ref
        logger.notice("registerHotkey: Carbon hotkey registered")
    }

    private func unregisterCarbonHotkey() {
        if let carbonHotKey { UnregisterEventHotKey(carbonHotKey) }
        carbonHotKey = nil
        Self.carbonKeyHeld = false
    }

    private static func installCarbonHandlerIfNeeded() {
        guard !carbonHandlerInstalled else { return }
        var specs = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased)),
        ]
        let status = InstallEventHandler(GetEventDispatcherTarget(), { _, event, _ -> OSStatus in
            guard let event else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            let read = GetEventParameter(
                event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                nil, MemoryLayout<EventHotKeyID>.size, nil, &id
            )
            guard read == noErr, id.signature == HotkeyManager.carbonSignature else {
                return OSStatus(eventNotHandledErr)
            }
            if GetEventKind(event) == UInt32(kEventHotKeyPressed) {
                if InputBlockPolicy.hotkeyShouldToggle(isAutorepeat: HotkeyManager.carbonKeyHeld) {
                    if IsSecureEventInputEnabled() {
                        logger.notice("hotkey: Carbon press under Secure Input")
                    }
                    HotkeyPress.toggle()
                }
                HotkeyManager.carbonKeyHeld = true
            } else {
                HotkeyManager.carbonKeyHeld = false
            }
            return noErr
        }, specs.count, &specs, nil, nil)
        carbonHandlerInstalled = status == noErr
        if status != noErr { logger.error("Carbon hotkey handler not installed (\(status, privacy: .public))") }
    }
}
