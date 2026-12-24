import AppKit
import XCTest
@testable import Clamshell

/// The "Set Up Phone Approval…" window: the keys can be pasted into it, and
/// closing it leaves none behind. The keys are made up.
@MainActor
final class PhoneApprovalSetupWindowTests: XCTestCase {
    private func secureFields(in view: NSView?) -> [NSSecureTextField] {
        guard let view else { return [] }
        return (view as? NSSecureTextField).map { [$0] } ?? view.subviews.flatMap { secureFields(in: $0) }
    }

    func testClosingTheWindowClearsTheKeys() {
        _ = NSApplication.shared
        let controller = PhoneApprovalSetupWindowController()
        let fields = secureFields(in: controller.window?.contentView)
        XCTAssertEqual(fields.count, 2)
        // Not showWindow, which asks the Keychain what is saved.
        controller.window?.orderFront(nil)
        for field in fields { field.stringValue = "FakeAppToken" + String(repeating: "0", count: 18) }
        controller.close()
        XCTAssertEqual(fields.map(\.stringValue), ["", ""])
    }

    /// Text fields take these keys from the main menu only.
    func testTheMainMenuHasTheEditKeys() {
        let edit = MainMenu.make().items.last?.submenu
        XCTAssertEqual(edit?.items.map(\.keyEquivalent), ["x", "c", "v", "a"])
        XCTAssertEqual(edit?.items.map(\.action), [#selector(NSText.cut(_:)), #selector(NSText.copy(_:)),
                                                   #selector(NSText.paste(_:)), #selector(NSText.selectAll(_:))])
        XCTAssertEqual(edit?.items.allSatisfy { $0.target == nil && $0.keyEquivalentModifierMask == .command }, true)
    }
}
