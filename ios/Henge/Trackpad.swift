import SwiftUI
import UIKit

/// A surface backed by `SillTouchEngine`:
/// - Sill Multi-Finger Trackpad mode: presents fingers to macOS via the emulated USB Magic Trackpad 2
///   (2-finger scroll/pinch), Mac-native 3-finger drag, plus optional tap-to-click / hold-to-drag.
/// - Direct Touch Pointer mode (Sill full-screen style): Port 3 USB absolute pointer
///   (tap to click at location, hold for right-click, hold + drag 1:1, swipe for Magic Trackpad 2 scroll).
/// - Touchscreen Style: the Mac's picture worked as a touchscreen, one finger where it touches and more fingers as
///   trackpad gestures there (`SillTouchEngine`'s extension).
/// - All modes: 4-finger tap OR 4-finger long press cleanly toggles the floating HUD capsule.
struct Trackpad: UIViewRepresentable {
    /// Four fingers tapped or held together: the session toggles its floating controls.
    static let revealTap = Notification.Name("henge.trackpad.revealTap")

    var touchMode: TrackpadTouchMode = .trackpad
    var screenRect: CGRect = .zero
    /// How many of the Mac's points `screenRect` shows across; 0 if there is no picture here.
    var macPointsWide: CGFloat = 0
    var pointerSpeed: Double = 1.0
    var scrollSpeed: Double = 0.3
    var reverseScrolling: Bool = false
    var onToggleHud: (() -> Void)? = nil

    func makeUIView(context: Context) -> Surface {
        let view = Surface()
        applyConfig(to: view)
        return view
    }

    func updateUIView(_ view: Surface, context: Context) {
        applyConfig(to: view)
    }

    private func applyConfig(to view: Surface) {
        view.screenRect = screenRect
        view.macPointsWide = macPointsWide
        view.pointerSpeed = pointerSpeed
        view.scrollSpeed = scrollSpeed
        view.reverseScrolling = reverseScrolling
        view.onToggleHud = onToggleHud
        view.setTouchMode(touchMode)
    }

    final class Surface: UIView, UIPointerInteractionDelegate {
        private static let clickPulseDuration: TimeInterval = 0.020

        private let engine = SillTouchEngine(mode: .trackpad)
        private var holdTimer: Timer?
        private var fourFingerHoldTimer: Timer?
        private var pendingClickReleaseTimer: Timer?
        private var pendingClickReleaseAction: (() -> Void)?
        private let lightBuzz = UIImpactFeedbackGenerator(style: .light)
        private let mediumBuzz = UIImpactFeedbackGenerator(style: .medium)
        private var touchesLogged = 0
        /// macOS's own touch (Settings > macOS Touchscreen): while macOS takes the USB touchscreen's
        /// fingers, each touch on the Mac's picture goes to it as is, and the Sill engine steps aside.
        private var nativeIDs: [ObjectIdentifier: Int32] = [:]
        private var nativeActive = false
        private var nativeHudShown = false
        private var nativeLogged = 0
        private var nativeLastID: Int32 = 0
        private var touchNotesLogged = 0

        var screenRect: CGRect = .zero
        var macPointsWide: CGFloat = 0
        var pointerSpeed: Double = 1.0
        var scrollSpeed: Double = 0.3
        var reverseScrolling: Bool = false
        var onToggleHud: (() -> Void)?

        private var tapsClick: Bool { VolumeClicks.inputMode == .touchscreen }

        override init(frame: CGRect) {
            super.init(frame: frame)
            isMultipleTouchEnabled = true
            backgroundColor = .clear
            addInteraction(UIPointerInteraction(delegate: self))
        }

        /// Over the Mac there is only the Mac's pointer, if iPadOS hasn't locked its own away.
        func pointerInteraction(_ interaction: UIPointerInteraction, styleFor region: UIPointerRegion) -> UIPointerStyle? { .hidden() }

        required init?(coder: NSCoder) { fatalError("made in code") }

        func setTouchMode(_ mode: TrackpadTouchMode) {
            let result = engine.switchMode(to: mode, tsMs: SillTouchEngine.ms(ProcessInfo.processInfo.systemUptime))
            if result.cancelHoldTimer { cancelHold() }
            if result.cancelFourFingerHoldTimer { cancelFourFingerHold() }
            execute(result.actions)
        }

        private func makeSamples(_ touches: Set<UITouch>) -> [SillTouchSample] {
            touches.compactMap { touch in
                guard touch.type != .indirectPointer else { return nil }
                return SillTouchSample(
                    token: ObjectIdentifier(touch).hashValue,
                    location: touch.location(in: self),
                    previousLocation: touch.previousLocation(in: self),
                    timestamp: touch.timestamp
                )
            }
        }

        // MARK: macOS touchscreen passthrough

        /// Decided when the first finger comes down: fingers go to macOS's touchscreen when macOS asked for
        /// them (or they are forced) and this surface covers the Mac's picture.
        private func nativeWanted() -> Bool {
            guard screenRect.width > 1, screenRect.height > 1 else { return false }
            return !MacSetup.touchWaits && henge_vm_ts_mode() == 2
        }

        private func nativePoint(_ touch: UITouch) -> (Int32, Int32) {
            SillTouchEngine.absolutePoint(location: touch.location(in: self), in: screenRect, fallbackSize: bounds.size)
        }

        private func nativeBegan(_ touches: Set<UITouch>) {
            for touch in touches where touch.type != .indirectPointer {
                guard nativeIDs.count < 5 else { break }
                // 1 to 9 in turn (the panel keeps 10 to 15 for itself). A finger that lifts and lands again at once
                // needs a new identifier, or macOS takes the two touches for one.
                let used = Set(nativeIDs.values)
                var id = nativeLastID
                repeat { id = id % 9 + 1 } while used.contains(id)
                nativeLastID = id
                nativeIDs[ObjectIdentifier(touch)] = id
                if nativeIDs.count >= 4 && !nativeHudShown {
                    // Four fingers: the toolbar, as in the Sill modes. macOS is told every finger lifted.
                    nativeHudShown = true
                    henge_vm_ts_release_all(SillTouchEngine.ms(touch.timestamp))
                    if let onToggleHud { onToggleHud() } else { NotificationCenter.default.post(name: Trackpad.revealTap, object: nil) }
                    return
                }
                if nativeHudShown { continue }
                let (x, y) = nativePoint(touch)
                henge_vm_ts_touch(id, 0, x, y, SillTouchEngine.ms(touch.timestamp))
                if nativeLogged < 8 {
                    nativeLogged += 1
                    HengeLog.log("input", "touchscreen: finger \(id) down at \(x),\(y)")
                }
            }
        }

        private func nativeMoved(_ touches: Set<UITouch>, event: UIEvent?) {
            guard !nativeHudShown else { return }
            var any = false
            for touch in touches {
                guard let id = nativeIDs[ObjectIdentifier(touch)] else { continue }
                let (x, y) = nativePoint(touch)
                henge_vm_ts_touch(id, 1, x, y, SillTouchEngine.ms(touch.timestamp))
                any = true
            }
            if any { henge_vm_ts_frame(SillTouchEngine.ms(event?.timestamp ?? ProcessInfo.processInfo.systemUptime)) }
        }

        private func nativeEnded(_ touches: Set<UITouch>) {
            for touch in touches {
                guard let id = nativeIDs.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
                if !nativeHudShown {
                    let (x, y) = nativePoint(touch)
                    henge_vm_ts_touch(id, 1, x, y, SillTouchEngine.ms(touch.timestamp))
                    henge_vm_ts_touch(id, 2, x, y, SillTouchEngine.ms(touch.timestamp))
                }
            }
            if nativeIDs.isEmpty {
                nativeActive = false
                nativeHudShown = false
            }
        }

        /// iPadOS stole the fingers (an edge swipe, a 4/5-finger gesture, a banner). A cancelled touch
        /// must not read as a tap on macOS: `nativeEnded` lifts each contact where it lies, and a short
        /// down/up at one spot is exactly a tap, so macOS clicks. Here each contact is lifted after being
        /// nudged well past macOS's tap-slop, so the down/up pair reads as an aborted drag, not a click.
        /// (Like `SillTouchEngine.cancelAll`, which spoils the pending tap on the non-native touchscreen
        /// path; native touch's tap recognition lives in macOS, so the only spoiler we have is movement.)
        private func nativeCancelled(_ touches: Set<UITouch>) {
            for touch in touches {
                guard let id = nativeIDs.removeValue(forKey: ObjectIdentifier(touch)) else { continue }
                if !nativeHudShown {
                    let (x, y) = nativeCancelLift(touch)
                    henge_vm_ts_touch(id, 1, x, y, SillTouchEngine.ms(touch.timestamp))
                    henge_vm_ts_touch(id, 2, x, y, SillTouchEngine.ms(touch.timestamp))
                }
            }
            if nativeIDs.isEmpty {
                nativeActive = false
                nativeHudShown = false
            }
        }

        /// The lift point for a cancelled native contact: the finger's current place pulled ~1/8 of the
        /// 0...HV_TS_MAX span toward the screen centre on each axis. That is comfortably past macOS's
        /// tap-slop (so the cancelled touch is not taken for a tap) yet always moves away from the
        /// nearest edge and never reaches the far one, so the nudge itself cannot fire a Dock or
        /// Notification Centre edge swipe. Only the lift frame is sent (phase 1 updates the position in
        /// place; phase 2 emits the report), so macOS never sees an in-range path that could read as a
        /// swipe — it sees one contact that appeared and vanished having jumped.
        private func nativeCancelLift(_ touch: UITouch) -> (Int32, Int32) {
            let (x, y) = nativePoint(touch)
            let mid: Int32 = 16384   // centre of 0...32767 (HV_TS_MAX)
            let step: Int32 = 4096   // ~1/8 of the span: > tap-slop, < the distance to any edge
            func nudged(_ v: Int32) -> Int32 { v <= mid ? v + step : v - step }
            return (nudged(x), nudged(y))
        }

        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
            if !nativeActive && nativeIDs.isEmpty && engine.activeFingerCount == 0 && nativeWanted() {
                nativeActive = true
            }
            if nativeActive {
                nativeBegan(touches)
                return
            }
            let samples = makeSamples(touches)
            guard !samples.isEmpty else { return }
            flushPendingClickRelease()
            if engine.activeFingerCount == 0 {
                lightBuzz.prepare()
                mediumBuzz.prepare()
                engine.contentScale = macPointsWide > 1 && screenRect.width > 1 ? macPointsWide / screenRect.width : 1
            }
            let result = engine.touchesBegan(
                samples,
                viewSize: bounds.size,
                screenRect: screenRect,
                tapsClick: tapsClick,
                now: ProcessInfo.processInfo.systemUptime
            )
            if result.cancelHoldTimer { cancelHold() }
            if result.cancelFourFingerHoldTimer { cancelFourFingerHold() }
            execute(result.actions)
            if result.armHoldTimer { armHold() }
            if result.armFourFingerHoldTimer { armFourFingerHold() }
        }

        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
            if nativeActive {
                nativeMoved(touches, event: event)
                return
            }
            let samples = makeSamples(touches)
            guard !samples.isEmpty else { return }
            let ts = event?.timestamp ?? samples[0].timestamp
            let result = engine.touchesMoved(
                samples,
                viewSize: bounds.size,
                screenRect: screenRect,
                tapsClick: tapsClick,
                pointerSpeed: pointerSpeed,
                scrollSpeed: scrollSpeed,
                reverseScrolling: reverseScrolling,
                frameTimestamp: ts
            )
            if result.cancelHoldTimer { cancelHold() }
            if result.cancelFourFingerHoldTimer { cancelFourFingerHold() }
            execute(result.actions)
        }

        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
            endTouches(touches)
        }

        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
            if nativeActive {
                // macOS owns the fingers: lift them so a cancel can't read as a tap (stray click).
                nativeCancelled(touches)
                return
            }
            if !nativeActive && engine.mode == .touchscreen && engine.activeFingerCount > 0
                && touches.contains(where: { $0.type != .indirectPointer }) {
                // iPadOS took the fingers for something of its own: nothing was tapped, and nothing stays down.
                let result = engine.cancelAll(tsMs: SillTouchEngine.ms(ProcessInfo.processInfo.systemUptime))
                cancelHold()
                cancelFourFingerHold()
                execute(result.actions)
                return
            }
            endTouches(touches)
        }

        private func endTouches(_ touches: Set<UITouch>) {
            if nativeActive {
                nativeEnded(touches)
                return
            }
            let tokens = touches.compactMap { touch -> Int? in
                guard touch.type != .indirectPointer else { return nil }
                return ObjectIdentifier(touch).hashValue
            }
            guard !tokens.isEmpty else { return }
            let tsMs = SillTouchEngine.ms(touches.map(\.timestamp).max() ?? ProcessInfo.processInfo.systemUptime)
            let result = engine.touchesEnded(
                tokens,
                tapsClick: tapsClick,
                tsMs: tsMs,
                now: ProcessInfo.processInfo.systemUptime
            )
            if result.cancelHoldTimer { cancelHold() }
            if result.cancelFourFingerHoldTimer { cancelFourFingerHold() }
            execute(result.actions)
            if engine.mode == .touchscreen && engine.activeFingerCount == 0 && touchNotesLogged < 40 {
                touchNotesLogged += 1
                HengeLog.log("input", "touch: \(engine.touchNote)")
            }
        }

        private func execute(_ actions: [SillTouchAction]) {
            var idx = 0
            while idx < actions.count {
                let action = actions[idx]

                if case let .mouseButton(button, true) = action,
                   idx + 1 < actions.count,
                   case let .mouseButton(nextButton, false) = actions[idx + 1],
                   button == nextButton {
                    flushPendingClickRelease()
                    HardwareMouse.shared.discardPendingMoves()
                    henge_vm_mouse_button(button, 1)
                    scheduleClickRelease {
                        HardwareMouse.shared.discardPendingMoves()
                        henge_vm_mouse_button(button, 0)
                    }
                    idx += 2
                    continue
                }

                if case let .absolutePointer(x, y, buttons) = action,
                   buttons != 0,
                   idx + 1 < actions.count,
                   case let .absolutePointer(nx, ny, nextButtons) = actions[idx + 1],
                   nextButtons == 0 {
                    flushPendingClickRelease()
                    henge_vm_absolute_pointer(x, y, buttons)
                    scheduleClickRelease {
                        henge_vm_absolute_pointer(nx, ny, 0)
                    }
                    idx += 2
                    continue
                }

                switch action {
                case let .hidTouch(id, phase, x, y, tsMs):
                    henge_vm_touch(id, phase, x, y, tsMs)
                    if phase == 0 && HardwareMouse.traceInput && touchesLogged < 12 {
                        touchesLogged += 1
                        HengeLog.log("input", "trackpad: finger \(id) down at \(x),\(y)")
                    }
                case let .hidTouchFrame(tsMs):
                    henge_vm_touch_frame(tsMs)
                case let .mouseMove(dx, dy):
                    henge_vm_mouse_move(dx, dy)
                case let .mouseButton(button, down):
                    if !down { flushPendingClickRelease() }
                    HardwareMouse.shared.discardPendingMoves()
                    henge_vm_mouse_button(button, down ? 1 : 0)
                case let .mouseScroll(dx, dy):
                    henge_vm_mouse_scroll(dx, dy)
                case let .absolutePointer(x, y, buttons):
                    if buttons == 0 { flushPendingClickRelease() }
                    henge_vm_absolute_pointer(x, y, buttons)
                case .absoluteCancel:
                    flushPendingClickRelease()
                    henge_vm_absolute_cancel()
                case .hapticLight:
                    lightBuzz.impactOccurred()
                case .hapticMedium:
                    mediumBuzz.impactOccurred()
                case .toggleHud:
                    if let onToggleHud {
                        onToggleHud()
                    } else {
                        NotificationCenter.default.post(name: Trackpad.revealTap, object: nil)
                    }
                case .releaseStickyKeys:
                    StickyKeys.shared.releaseAll()
                }
                idx += 1
            }
        }

        private func scheduleClickRelease(_ release: @escaping () -> Void) {
            pendingClickReleaseTimer?.invalidate()
            pendingClickReleaseAction = release
            let timer = Timer(timeInterval: Self.clickPulseDuration, repeats: false) { [weak self] _ in
                self?.flushPendingClickRelease()
            }
            RunLoop.main.add(timer, forMode: .common)
            pendingClickReleaseTimer = timer
        }

        private func flushPendingClickRelease() {
            pendingClickReleaseTimer?.invalidate()
            pendingClickReleaseTimer = nil
            if let release = pendingClickReleaseAction {
                pendingClickReleaseAction = nil
                release()
            }
        }

        private func armHold() {
            cancelHold()
            let timer = Timer(timeInterval: SillTouchEngine.holdDelay, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.execute(self.engine.fireHoldTimer())
            }
            RunLoop.main.add(timer, forMode: .common)
            holdTimer = timer
        }

        private func cancelHold() {
            holdTimer?.invalidate()
            holdTimer = nil
        }

        private func armFourFingerHold() {
            cancelFourFingerHold()
            let timer = Timer(timeInterval: SillTouchEngine.fourFingerHoldDelay, repeats: false) { [weak self] _ in
                guard let self else { return }
                self.execute(self.engine.fireFourFingerHoldTimer())
            }
            RunLoop.main.add(timer, forMode: .common)
            fourFingerHoldTimer = timer
        }

        private func cancelFourFingerHold() {
            fourFingerHoldTimer?.invalidate()
            fourFingerHoldTimer = nil
        }
    }
}

/// One mouse button you can hold: down when touched, up when let go.
struct MouseButton: View {
    let title: String
    let button: Int32
    @State private var down = false

    var body: some View {
        Text(title)
            .font(.system(size: 15))
            .foregroundStyle(down ? Desk.text : Desk.dim)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(down ? Desk.raised : Color.clear)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { _ in
                        guard !down else { return }
                        down = true
                        henge_vm_mouse_button(button, 1)
                        UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    }
                    .onEnded { _ in
                        down = false
                        henge_vm_mouse_button(button, 0)
                        StickyKeys.shared.releaseAll()
                    }
            )
            .accessibilityLabel(title)
    }
}
