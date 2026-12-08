import XCTest
import AppKit

#if canImport(Programa_DEV)
@testable import Programa_DEV
#elseif canImport(Programa)
@testable import Programa
#endif

/// `macos-option-as-alt = left|right` only works when libghostty can tell which
/// physical modifier key is down, so key mods must carry the sided bits.
final class GhosttyKeyModsTests: XCTestCase {
    private func mods(_ flags: NSEvent.ModifierFlags, device: Int32 = 0) -> UInt32 {
        programaGhosttyKeyMods(modifierFlagsRawValue: flags.rawValue | UInt(device)).rawValue
    }

    func testLeftOptionSetsOnlyGenericAlt() {
        let result = mods(.option, device: NX_DEVICELALTKEYMASK)
        XCTAssertEqual(result, GHOSTTY_MODS_ALT.rawValue)
    }

    func testRightOptionSetsAltAndAltRight() {
        let result = mods(.option, device: NX_DEVICERALTKEYMASK)
        XCTAssertEqual(result, GHOSTTY_MODS_ALT.rawValue | GHOSTTY_MODS_ALT_RIGHT.rawValue)
    }

    func testEachRightModifierSetsItsSidedBit() {
        XCTAssertEqual(
            mods(.shift, device: NX_DEVICERSHIFTKEYMASK),
            GHOSTTY_MODS_SHIFT.rawValue | GHOSTTY_MODS_SHIFT_RIGHT.rawValue
        )
        XCTAssertEqual(
            mods(.control, device: NX_DEVICERCTLKEYMASK),
            GHOSTTY_MODS_CTRL.rawValue | GHOSTTY_MODS_CTRL_RIGHT.rawValue
        )
        XCTAssertEqual(
            mods(.command, device: NX_DEVICERCMDKEYMASK),
            GHOSTTY_MODS_SUPER.rawValue | GHOSTTY_MODS_SUPER_RIGHT.rawValue
        )
    }

    func testNoModifiersYieldsNone() {
        XCTAssertEqual(mods([]), GHOSTTY_MODS_NONE.rawValue)
    }
}
