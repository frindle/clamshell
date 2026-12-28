import AppKit
import XCTest
@testable import Clamshell

/// `NSApp.terminate` waits in a nested run loop for a main-queue block (the window restore).
final class QuitFromRunLoopTests: XCTestCase {
    /// Waits like `NSApp.terminate` does; true if a main-queue block got to run meanwhile.
    @MainActor private func mainQueueRunsDuringNestedWait() -> Bool {
        var ran = false
        DispatchQueue.main.async { ran = true }
        let end = Date().addingTimeInterval(1)
        while !ran && Date() < end { RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(0.05)) }
        return ran
    }

    /// The hang itself: started from a main-queue block, the wait never ends.
    func testDirectCallFromMainQueueStarves() {
        let done = expectation(description: "waited")
        DispatchQueue.main.async {
            XCTAssertFalse(MainActor.assumeIsolated { self.mainQueueRunsDuringNestedWait() })
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
    }

    func testOnMainRunLoopLetsMainQueueRun() {
        for fromTask in [false, true] {
            let done = expectation(description: "waited, fromTask \(fromTask)")
            let start = {
                onMainRunLoop {
                    XCTAssertTrue(self.mainQueueRunsDuringNestedWait())
                    done.fulfill()
                }
            }
            if fromTask { Task { @MainActor in start() } } else { DispatchQueue.main.async { start() } }
            wait(for: [done], timeout: 5)
        }
    }
}
