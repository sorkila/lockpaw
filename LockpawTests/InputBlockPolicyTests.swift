import XCTest
@testable import Lockpaw

final class InputBlockPolicyTests: XCTestCase {

    func testFirstPressTogglesButAutoRepeatDoesNot() {
        XCTAssertTrue(InputBlockPolicy.hotkeyShouldToggle(isAutorepeat: false))
        XCTAssertFalse(InputBlockPolicy.hotkeyShouldToggle(isAutorepeat: true))
    }

    func testDeferredBlockerStartsOnlyWhileLocked() {
        XCTAssertTrue(InputBlockPolicy.shouldStartDeferredBlocking(state: .locked))
        for state in [LockState.unlocked, .locking, .unlocking] {
            XCTAssertFalse(InputBlockPolicy.shouldStartDeferredBlocking(state: state), "\(state)")
        }
    }

    func testOnePressReportedByTwoRoutesTogglesOnce() {
        var gate = HotkeyPressGate()
        XCTAssertTrue(gate.admits(at: 100))          // the tap
        XCTAssertFalse(gate.admits(at: 100.002))     // the Carbon hotkey, same press
        XCTAssertFalse(gate.admits(at: 100.3))
    }

    func testNextPressAfterTheWindowToggles() {
        var gate = HotkeyPressGate()
        XCTAssertTrue(gate.admits(at: 100))
        XCTAssertTrue(gate.admits(at: 100.5))
        XCTAssertFalse(gate.admits(at: 100.6))
    }

    func testDroppedPressDoesNotExtendTheWindow() {
        var gate = HotkeyPressGate()
        XCTAssertTrue(gate.admits(at: 100))
        XCTAssertFalse(gate.admits(at: 100.3))
        XCTAssertTrue(gate.admits(at: 100.4))
    }

    func testClockGoingBackwardsNeverStrandsTheHotkey() {
        var gate = HotkeyPressGate()
        XCTAssertTrue(gate.admits(at: 100))
        XCTAssertTrue(gate.admits(at: 50))
    }
}
