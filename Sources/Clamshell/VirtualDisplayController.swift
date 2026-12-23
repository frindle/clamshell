import Foundation
import CoreGraphics
import CGVirtualDisplayShim

/// A resolution the virtual display can take, expressed in points.
/// The virtual display is created HiDPI (2x) by default, so pixels = points * 2;
/// `scale` 1 makes a plain display (pixels == points).
struct DisplayPreset: Equatable {
    let name: String
    let pointsWide: UInt32
    let pointsHigh: UInt32
    /// 2 = HiDPI (Retina, the default), 1 = a plain display where pixels ==
    /// points. The browser's Retina toggle picks 1 for slow links.
    var scale: UInt32 = 2

    var pixelsWide: UInt32 { pointsWide * scale }
    var pixelsHigh: UInt32 { pointsHigh * scale }

    /// iPad Air 13" is 1366x1024 points (4:3). Rendering the virtual display
    /// at exactly that shape means the client fills the iPad
    /// edge-to-edge with no letterboxing.
    static let iPadAir13 = DisplayPreset(name: "iPad Air 13\"", pointsWide: 1366, pointsHigh: 1024)
    static let iPadPro11 = DisplayPreset(name: "iPad Pro 11\"", pointsWide: 1194, pointsHigh: 834)
    static let iPadMini = DisplayPreset(name: "iPad mini", pointsWide: 1133, pointsHigh: 744)
    static let hd1080 = DisplayPreset(name: "1080p (16:9)", pointsWide: 1920, pointsHigh: 1080)
    static let all: [DisplayPreset] = [.iPadAir13, .iPadPro11, .iPadMini, .hd1080]
}

/// Which of the (at most two) virtual displays a call refers to. Single-display
/// mode only ever uses `.a`; dual display mode adds `.b`.
enum VirtualSlot: String {
    case a = "A"
    case b = "B"
}

/// Owns the lifecycle of the private-API virtual displays (up to two). Each
/// display exists exactly as long as its CGVirtualDisplay instance is retained.
final class VirtualDisplayController {
    // Fixed identity every virtual display we create advertises to
    // WindowServer. Shared between createOnce() (which sets them on the
    // descriptor) and the self-heal phantom check (which looks for a
    // pre-existing display advertising the same identity) so the two can
    // never drift apart.
    static let vendorID: UInt32 = 0x5AE1
    static let productID: UInt32 = 0xC1A5
    static func serialNum(for slot: VirtualSlot) -> UInt32 { slot == .a ? 1 : 2 }

    private var displays: [VirtualSlot: CGVirtualDisplay] = [:]
    /// Largest mode (pixels) each display was created to accept. A display
    /// made for a fixed preset (menu collapse) cannot be re-moded beyond it,
    /// whatever `apply` reports, so `reconfigure` checks this first.
    private var maxPixels: [VirtualSlot: (w: UInt32, h: UInt32)] = [:]

    /// Per-slot timers that re-assert the HiDPI mode for a few seconds after
    /// creation (macOS may async-restore a stale saved mode).
    private var hiDPITimers: [VirtualSlot: Timer] = [:]

    var displayID: CGDirectDisplayID? { displayID(for: .a) }

    func displayID(for slot: VirtualSlot) -> CGDirectDisplayID? {
        displays[slot].map { CGDirectDisplayID($0.displayID) }
    }

    var isActive: Bool { !displays.isEmpty }

    /// Fired on the main queue when the system tears down a virtual display
    /// we didn't destroy ourselves (WindowServer reclaiming it).
    var onUnexpectedTermination: ((VirtualSlot) -> Void)?

    /// Fired on the main queue when display A still has the wrong shape from the 3rd
    /// check on: the owner destroys and creates it again. At most once per
    /// requested size (`recreate`), so a size macOS cannot give never loops.
    var onWrongShape: ((DisplayPreset) -> Void)?
    private var recreate = RecreateBudget()

    /// Creates a virtual display in the given slot, retrying briefly off the
    /// caller's back (asyncAfter, never blocking the main thread). Creation
    /// can fail transiently if a display with the same vendor/product/serial
    /// is still registered (quick relaunch after a crash). Main queue only.
    /// `resizable` lets the display later change size without being torn down
    /// (see `reconfigure`): it is created with the largest pixel limit the
    /// stream will ever ask for instead of exactly the preset's.
    func create(preset: DisplayPreset, slot: VirtualSlot = .a, resizable: Bool = false,
                completion: @escaping (CGDirectDisplayID?) -> Void) {
        if displays[slot] != nil { completion(displayID(for: slot)); return }
        attemptCreate(preset: preset, slot: slot, resizable: resizable, attempt: 1, completion: completion)
    }

    private func attemptCreate(preset: DisplayPreset, slot: VirtualSlot, resizable: Bool, attempt: Int,
                               completion: @escaping (CGDirectDisplayID?) -> Void) {
        if let id = createOnce(preset: preset, slot: slot, resizable: resizable) { completion(id); return }
        clog("applySettings failed for virtual display \(slot.rawValue) (attempt \(attempt)/8)")
        guard attempt < 8 else {
            clog("virtual display \(slot.rawValue) creation gave up after 8 attempts")
            handleCreationExhausted(slot: slot)
            completion(nil)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            self?.attemptCreate(preset: preset, slot: slot, resizable: resizable, attempt: attempt + 1, completion: completion)
        }
    }

    /// Last-resort self-heal path, engaged only from the async production
    /// path above (never from the synchronous CLI smoke-test variant below —
    /// a `test-virtual-display` run should never relaunch the whole app).
    ///
    /// Scoped to slot A only: A dying/failing is fatal to the whole collapse
    /// (CollapseCoordinator restores on A's unexpected termination); slot B
    /// failing already degrades gracefully to single-display mode and isn't
    /// worth an app relaunch over.
    ///
    /// Confirms the failure is actually the known orphaned-virtual-display
    /// signature (a phantom from a prior instance still registered at
    /// WindowServer under this slot's fixed vendor/product/serial) before
    /// ever relaunching — see PhantomDisplayDetector's header comment for
    /// why this is evidence-based rather than a blind "8 attempts failed"
    /// trigger.
    private func handleCreationExhausted(slot: VirtualSlot) {
        guard slot == .a else { return }
        let phantomFound = PhantomDisplayDetector.matchingDisplayPresent(
            vendorID: Self.vendorID, productID: Self.productID,
            serialNum: Self.serialNum(for: slot), slot: slot)
        guard phantomFound else {
            clog("self-heal: no confirmed phantom for slot \(slot.rawValue) — creation failure has some other cause, not self-relaunching")
            return
        }
        clog("self-heal: confirmed phantom display for slot \(slot.rawValue) still registered at WindowServer — this matches the known orphaned-virtual-display failure signature")
        let relaunching = SelfRelaunchGuard.attemptSelfRelaunch(
            reason: "confirmed orphaned virtual display on slot \(slot.rawValue) after 8 failed creation attempts")
        if !relaunching {
            clog("self-heal: not relaunching (blocked by crash-loop guard) — this collapse attempt fails normally, same as before this feature existed")
        }
    }

    /// Synchronous variant for the CLI smoke test, where blocking is fine.
    @discardableResult
    func create(preset: DisplayPreset, slot: VirtualSlot = .a) -> CGDirectDisplayID? {
        if displays[slot] != nil { return displayID(for: slot) }
        for attempt in 1...8 {
            if let id = createOnce(preset: preset, slot: slot) { return id }
            clog("applySettings failed for virtual display \(slot.rawValue) (attempt \(attempt)/8)")
            if attempt < 8 { Thread.sleep(forTimeInterval: 0.25) }
        }
        clog("virtual display \(slot.rawValue) creation gave up after 8 attempts")
        return nil
    }

    /// Single creation attempt. Returns the display ID, or nil on failure.
    private func createOnce(preset: DisplayPreset, slot: VirtualSlot, resizable: Bool = false) -> CGDirectDisplayID? {
        let descriptor = CGVirtualDisplayDescriptor()
        descriptor.name = slot == .a ? "Clamshell" : "Clamshell B"
        descriptor.queue = DispatchQueue.main
        descriptor.maxPixelsWide = resizable ? max(preset.pixelsWide, ClientDisplayRequest.maxWidthPx) : preset.pixelsWide
        descriptor.maxPixelsHigh = resizable ? max(preset.pixelsHigh, ClientDisplayRequest.maxHeightPx) : preset.pixelsHigh
        // Physical size drives the default UI scale; 100 DPI-ish keeps text
        // sized sensibly (100 points per inch, so 200 px per inch at 2x).
        descriptor.sizeInMillimeters = Self.sizeInMillimeters(for: preset)
        descriptor.productID = Self.productID
        descriptor.vendorID = Self.vendorID
        descriptor.serialNum = Self.serialNum(for: slot) // must differ or WindowServer treats them as one device

        // Observe unexpected system-side termination (WindowServer reclaiming
        // the display) so `displays`/`isActive` never report a dead ID. Our
        // own destroy() empties `displays` first, so the guard makes that
        // path a no-op here.
        descriptor.terminationHandler = { [weak self] _, _ in
            DispatchQueue.main.async {
                guard let self, self.displays[slot] != nil else { return }
                clog("virtual display \(slot.rawValue) terminated unexpectedly by the system")
                self.displays[slot] = nil
                self.maxPixels[slot] = nil
                self.hiDPITimers[slot]?.invalidate()
                self.hiDPITimers[slot] = nil
                self.onUnexpectedTermination?(slot)
            }
        }

        // The descriptor limit and the mode width are both preset.pixelsWide, but
        // with hiDPI on macOS runs that mode as points at 2x (DisplayShapePlan.expected).
        let settings = Self.settings(for: preset)

        let newDisplay = CGVirtualDisplay(descriptor: descriptor)
        guard newDisplay.apply(settings) else { return nil }

        displays[slot] = newDisplay
        maxPixels[slot] = (descriptor.maxPixelsWide, descriptor.maxPixelsHigh)
        let id = CGDirectDisplayID(newDisplay.displayID)
        clog("virtual display \(slot.rawValue) created: id=\(id) \(preset.name) (\(preset.pointsWide)x\(preset.pointsHigh) @\(preset.scale)x)")
        startHiDPIEnforcement(id: id, preset: preset, slot: slot)
        return id
    }

    private static func settings(for preset: DisplayPreset) -> CGVirtualDisplaySettings {
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = preset.scale == 2 ? 1 : 0
        settings.modes = [
            CGVirtualDisplayMode(width: preset.pixelsWide, height: preset.pixelsHigh, refreshRate: 60),
        ]
        return settings
    }

    private static func sizeInMillimeters(for preset: DisplayPreset) -> CGSize {
        CGSize(width: Double(preset.pointsWide) * 25.4 / 100.0,
               height: Double(preset.pointsHigh) * 25.4 / 100.0)
    }

    /// Changes the size of an existing display in place: same display ID, so
    /// the stream capturing it keeps running and just re-sizes (see
    /// StreamServer.displaySizeMayHaveChanged). Returns false when the display is not
    /// there or WindowServer refuses the new mode; the caller then falls back
    /// to destroying and re-creating it. Main queue only.
    @discardableResult
    func reconfigure(preset: DisplayPreset, slot: VirtualSlot = .a) -> Bool {
        guard let display = displays[slot] else { return false }
        guard let cap = maxPixels[slot], preset.pixelsWide <= cap.w, preset.pixelsHigh <= cap.h else {
            clog("virtual display \(slot.rawValue) was created for a fixed size; \(preset.name) needs a re-create")
            return false
        }
        guard display.apply(Self.settings(for: preset)) else {
            clog("virtual display \(slot.rawValue) refused in-place resize to \(preset.name)")
            return false
        }
        clog("virtual display \(slot.rawValue) resized in place: \(preset.name) (\(preset.pointsWide)x\(preset.pointsHigh) @\(preset.scale)x)")
        startHiDPIEnforcement(id: CGDirectDisplayID(display.displayID), preset: preset, slot: slot)
        return true
    }

    /// Destroys all virtual displays.
    func destroy() {
        for (slot, d) in displays {
            clog("destroying virtual display \(slot.rawValue) id=\(d.displayID)")
        }
        for timer in hiDPITimers.values { timer.invalidate() }
        hiDPITimers = [:]
        maxPixels = [:]
        displays = [:] // releasing the instances removes the displays
    }

    // MARK: - HiDPI mode enforcement

    /// Applying settings doesn't guarantee macOS runs the requested mode: it
    /// may pick the 1x mode, async-restore a stale saved mode, or (in place,
    /// for a size it has not seen) fall back to its own 1600x1200. Check now,
    /// then every second for 6s (enforce, don't just set once), per slot; if
    /// the shape is still wrong from the 3rd check on, ask for a re-create (no
    /// switch has ever worked on this Mac, and a wrong mode never settled by itself).
    private func startHiDPIEnforcement(id: CGDirectDisplayID, preset: DisplayPreset, slot: VirtualSlot) {
        if slot == .a { recreate.request(preset) }
        assertHiDPIMode(id: id, preset: preset, slot: slot, giveUp: false)
        hiDPITimers[slot]?.invalidate()
        var ticks = 0
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] t in
            guard let self, self.displays[slot] != nil else { t.invalidate(); return }
            ticks += 1
            if ticks >= 6 { t.invalidate(); self.hiDPITimers[slot] = nil }
            self.assertHiDPIMode(id: id, preset: preset, slot: slot, giveUp: ticks >= 3)
        }
        RunLoop.main.add(timer, forMode: .common)
        hiDPITimers[slot] = timer
    }

    private static func reported(_ m: CGDisplayMode) -> ReportedMode {
        ReportedMode(width: m.width, height: m.height, pixelWidth: m.pixelWidth, pixelHeight: m.pixelHeight)
    }

    private func assertHiDPIMode(id: CGDirectDisplayID, preset: DisplayPreset, slot: VirtualSlot, giveUp: Bool) {
        let options = [kCGDisplayShowDuplicateLowResolutionModes: kCFBooleanTrue!] as CFDictionary
        let modes = CGDisplayCopyAllDisplayModes(id, options) as? [CGDisplayMode] ?? []
        let action = DisplayShapePlan.decide(
            preset: preset, current: CGDisplayCopyDisplayMode(id).map(Self.reported),
            modes: modes.map(Self.reported), giveUp: giveUp,
            mayRecreate: slot == .a && recreate.mayRecreate(for: preset))
        switch action {
        case .keep:
            break
        case .wait:
            let want = DisplayShapePlan.expected(for: preset)
            clog("virtual display \(slot.rawValue) is not yet \(want.width)x\(want.height) points (\(modes.count) modes offered)")
        case .switchTo(let i):
            var config: CGDisplayConfigRef?
            guard CGBeginDisplayConfiguration(&config) == .success, let cfg = config else {
                clog("CGBeginDisplayConfiguration failed (mode switch \(slot.rawValue))")
                return
            }
            let setErr = CGConfigureDisplayWithDisplayMode(cfg, id, modes[i], nil)
            guard setErr == .success else {
                CGCancelDisplayConfiguration(cfg)
                clog("could not select the mode on virtual display \(slot.rawValue): error \(setErr.rawValue)")
                return
            }
            let err = CGCompleteDisplayConfiguration(cfg, .permanently)
            clog("switched virtual display \(slot.rawValue) to its \(preset.pointsWide)x\(preset.pointsHigh) mode: \(err == .success ? "ok" : "error \(err.rawValue)")")
            // The stream rebuilt itself for the wrong size; make it look again.
            if err == .success { StreamFleet.shared?.displaySizeChanged() }
        case .recreate:
            recreate.spend(for: preset)
            clog("virtual display \(slot.rawValue) is still the wrong shape for \(preset.name) — creating it again")
            onWrongShape?(preset)
        }
    }
}
