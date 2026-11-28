import Foundation
import Testing

@testable import Focally

// t_e70d79c8: on the owner's Mac only 'focally-focus-on-signed' and
// 'focally-focus-off-signed' are installed — the generic
// 'focally-focus-by-name-signed' shortcut is not bundled with the app and
// does not exist there, so `shortcuts run … --input` exits with status 64.
// The focus-by-name decision is extracted into a pure function:
//
//   - by-name installed → run it with the mode name as input (unchanged)
//   - only on/off installed → emulate the by-name toggle with the on/off
//     pair, choosing the direction from the current focus state
//   - unknown/partial installation state → keep attempting the by-name
//     shortcut (previous behavior; failure still surfaces escalationFailed)

struct ManagedFocusShortcutsServiceTests {
    let byName = ManagedFocusShortcutsService.focusByNameShortcutName
    let focusOn = ManagedFocusShortcutsService.ShortcutKind.focusOn.installedShortcutName
    let focusOff = ManagedFocusShortcutsService.ShortcutKind.focusOff.installedShortcutName

    @Test func byNameInstalledUsesByNameShortcutWithModeInput() {
        let command = ManagedFocusShortcutsService.focusByNameCommand(
            installedShortcutNames: [byName, focusOn, focusOff],
            modeName: "Do Not Disturb",
            isAnyFocusActive: false
        )

        #expect(command == .byName(name: byName, input: "Do Not Disturb"))
    }

    @Test func byNameMissingAndOnOffInstalledUsesFocusOnWhenNoFocusActive() {
        // The owner-Mac scenario: on/off installed, by-name absent, call
        // just started (no Focus active yet) → activate via focus-on.
        let command = ManagedFocusShortcutsService.focusByNameCommand(
            installedShortcutNames: [focusOn, focusOff],
            modeName: "Do Not Disturb",
            isAnyFocusActive: false
        )

        #expect(command == .focusOn(name: focusOn))
    }

    @Test func byNameMissingAndOnOffInstalledUsesFocusOffWhenFocusActive() {
        // Deactivation path: DND owned by Focally is still active → the
        // by-name toggle maps to focus-off.
        let command = ManagedFocusShortcutsService.focusByNameCommand(
            installedShortcutNames: [focusOn, focusOff],
            modeName: "Do Not Disturb",
            isAnyFocusActive: true
        )

        #expect(command == .focusOff(name: focusOff))
    }

    @Test func unknownInstallationStateKeepsByNameAttempt() {
        // `shortcuts list` failed or nothing installed: keep the previous
        // behavior — attempt the by-name shortcut rather than inventing a
        // new failure path.
        let command = ManagedFocusShortcutsService.focusByNameCommand(
            installedShortcutNames: [],
            modeName: "Do Not Disturb",
            isAnyFocusActive: true
        )

        #expect(command == .byName(name: byName, input: "Do Not Disturb"))
    }

    @Test func partialOnOffInstallationKeepsByNameAttempt() {
        // Only one of on/off present: the pair cannot emulate a toggle, so
        // fall through to the by-name attempt (status-64 failure surfaces
        // escalationFailed exactly as before).
        let command = ManagedFocusShortcutsService.focusByNameCommand(
            installedShortcutNames: [focusOn],
            modeName: "Do Not Disturb",
            isAnyFocusActive: false
        )

        #expect(command == .byName(name: byName, input: "Do Not Disturb"))
    }
}
