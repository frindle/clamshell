import AppKit

/// Runs `body` from the main run loop, outside any main-queue block or main-actor task.
func onMainRunLoop(_ body: @escaping @MainActor () -> Void) {
    RunLoop.main.perform { MainActor.assumeIsolated(body) }
}

/// Quit for code that runs on the main queue. `NSApp.terminate` waits for the restore, whose last step is a
/// main-queue block. That block cannot start while the caller is one itself, so a direct call never returns.
func quitFromRunLoop() {
    onMainRunLoop { NSApp.terminate(nil) }
}
