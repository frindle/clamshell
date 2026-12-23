import Foundation

/// A display mode as CGDisplayMode reports it. Plain numbers, so the decision
/// below is tested without a display.
struct ReportedMode: Equatable {
    var width: Int
    var height: Int
    var pixelWidth: Int
    var pixelHeight: Int
}

/// What to do when a virtual display runs a different shape from the one
/// asked for. macOS sometimes picks its own 1600x1200 mode after an in-place
/// resize to a size it has not seen before, and the browser then letterboxes it.
enum DisplayShapePlan {
    enum Action: Equatable {
        /// Already the requested shape (or nothing better exists to switch to).
        case keep
        /// Wrong shape, but it may still settle or the mode may still appear.
        case wait
        /// Switch to `modes[index]`.
        case switchTo(Int)
        /// Still wrong at the last check: destroy and create the display again.
        case recreate
    }

    /// The mode macOS reports for a display made from `preset`. With hiDPI on,
    /// macOS reads the width and height passed to CGVirtualDisplayMode as
    /// POINTS and backs them at 2x, so a 733x331 @2x preset (mode 1466x662)
    /// runs as 1466x662 points on 2932x1324 pixels. Plain displays are 1:1.
    static func expected(for preset: DisplayPreset) -> ReportedMode {
        ReportedMode(width: Int(preset.pixelsWide), height: Int(preset.pixelsHigh),
                     pixelWidth: Int(preset.pixelsWide * preset.scale),
                     pixelHeight: Int(preset.pixelsHigh * preset.scale))
    }

    static func decide(preset: DisplayPreset, current: ReportedMode?, modes: [ReportedMode],
                       giveUp: Bool, mayRecreate: Bool) -> Action {
        let want = expected(for: preset)
        if current == want { return .keep }
        let exact = modes.firstIndex(of: want)
        // Same size in points, only the backing differs: switch if offered, else leave it.
        if let c = current, c.width == want.width, c.height == want.height {
            return exact.map(Action.switchTo) ?? .keep
        }
        // Same shape at another size: the picture fills the window, nothing to fix by tearing down.
        if let c = current, sameShape(c, want) { return exact.map(Action.switchTo) ?? .keep }
        // Wrong shape. Earlier checks already tried any switch, so a late check gives up on it.
        if giveUp && mayRecreate { return .recreate }
        return exact.map(Action.switchTo) ?? .wait
    }

    /// Aspect ratios within 1%: macOS may round a size by a point or two.
    private static func sameShape(_ a: ReportedMode, _ b: ReportedMode) -> Bool {
        a.width > 0 && a.height > 0
            && abs(a.width * b.height - b.width * a.height) * 100 <= a.height * b.width
    }
}

/// At most one re-create per requested size, however the display reads in between.
struct RecreateBudget {
    private var spentFor: DisplayPreset?

    /// A different requested size starts with a fresh budget; the same size keeps it.
    mutating func request(_ preset: DisplayPreset) { if spentFor != preset { spentFor = nil } }
    func mayRecreate(for preset: DisplayPreset) -> Bool { spentFor != preset }
    mutating func spend(for preset: DisplayPreset) { spentFor = preset }
}

/// Ordering rules around a re-create: restore, the page reconnects with its own
/// size while the owner waits for the windows, then the completion runs.
enum RecreateFlow {
    /// restore() sets .idle at once but puts the windows back 2 s later; a
    /// snapshot taken in between would overwrite the owner's real layout.
    static func shouldSnapshotLayout(restoreInFlight: Bool) -> Bool { !restoreInFlight }

    /// Only re-apply the old request if nobody collapsed in the gap: a
    /// reconnect already brought the page's newest size.
    static func shouldReapply(state: CollapseCoordinator.State) -> Bool { state == .idle }
}
