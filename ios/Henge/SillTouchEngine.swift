import Foundation
import CoreGraphics

enum TrackpadTouchMode: String, CaseIterable, Identifiable {
    case trackpad
    case directPointer
    case touchscreen

    static let storageKey = "henge.trackpad.sillTouchMode"
    var id: String { rawValue }

    static func read(from defaults: UserDefaults = .standard) -> TrackpadTouchMode {
        defaults.string(forKey: storageKey).flatMap(TrackpadTouchMode.init(rawValue:)) ?? .trackpad
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.storageKey)
    }
}

enum SillTouchAction: Equatable {
    case hidTouch(id: Int32, phase: Int32, x: Int32, y: Int32, tsMs: UInt32)
    case hidTouchFrame(tsMs: UInt32)
    case mouseMove(dx: Int32, dy: Int32)
    case mouseButton(button: Int32, down: Bool)
    case mouseScroll(dx: Int32, dy: Int32)
    case absolutePointer(x: Int32, y: Int32, buttons: Int32)
    case absoluteCancel
    case hapticLight
    case hapticMedium
    case toggleHud
    case releaseStickyKeys
}

struct SillTouchSample {
    let token: Int
    let location: CGPoint
    let previousLocation: CGPoint
    let timestamp: TimeInterval
}

/// Platform-neutral state machine for:
/// - Trackpad mode: Magic Trackpad 2 HID multi-touch, tap/double-tap/right-tap/hold-drag, and 3-finger drag.
/// - Direct Touch Pointer mode: pixel-accurate Port 3 USB absolute pointer
///   (tap/double-tap left-click, long-press right-click, long-press + move 1:1 drag, swipe scroll, 2-finger tap right-click).
/// - Touchscreen Style: one finger as on a touchscreen (tap, scroll what it touches, hold), more fingers on the
///   Magic Trackpad 2 as they are (pinch, rotate, swipes). See the extension at the end.
/// - All modes: 4-finger quick tap OR 4-finger long press cleanly toggles the floating HUD capsule.
final class SillTouchEngine {
    static let sensorW: Int32 = 8134
    static let sensorH: Int32 = 5206
    static let holdDelay: TimeInterval = 0.42
    static let fourFingerHoldDelay: TimeInterval = 0.45
    static let tapMaxDuration: TimeInterval = 0.36
    static let doubleTapMaxInterval: TimeInterval = 0.40
    static let doubleTapRadius: CGFloat = 32.0
    static let oneFingerTapTravel: CGFloat = 14.0
    static let twoFingerTapTravel: CGFloat = 20.0
    static let oneFingerHidEngageSlop: CGFloat = 8.0
    static let twoFingerHidEngageSlop: CGFloat = 10.0
    static let fourFingerMaxDuration: TimeInterval = 0.75
    static let fourFingerMaxTravel: CGFloat = 64.0
    static let threeFingerDragSlop: CGFloat = 5.0
    static let directScrollSlop: CGFloat = 16.0

    struct Finger {
        let token: Int
        let id: Int32
        let initialPoint: CGPoint
        let initialSensor: (x: Int32, y: Int32)
        let initialTimestamp: TimeInterval
        var lastPoint: CGPoint
        var lastSensor: (x: Int32, y: Int32)
        var hidDown: Bool
    }

    private(set) var mode: TrackpadTouchMode
    private var fingers: [Finger] = []
    private var freeIds = Set<Int32>(1...5)
    private var gestureStart: TimeInterval = 0
    private var startPoint: CGPoint = .zero
    private var travelled: CGFloat = 0
    private var mostFingers = 0
    private var trackpadHidEngaged = false
    private(set) var holdingDrag = false
    private(set) var threeFingerTracking = false
    private(set) var threeFingerDragActive = false
    private var threeFingerTravel: CGFloat = 0
    private var fourFingerSuppressed = false
    private(set) var fourFingerHoldFired = false

    private var directAnchorAbs: (x: Int32, y: Int32) = (0, 0)
    private var directLastAbs: (x: Int32, y: Int32) = (0, 0)
    private(set) var directHeld = false
    private(set) var directDragging = false
    private var directMovedPastSlop = false
    private(set) var directScrolling = false
    private var wheelX: CGFloat = 0.5
    private var wheelY: CGFloat = 0.5

    private var lastTapTime: TimeInterval = 0
    private var lastTapLocation: CGPoint = .zero
    private var lastTapAbs: (x: Int32, y: Int32) = (0, 0)
    private var lastTapButton: Int32 = -1
    private var doubleTapArmed = false

    private var moveRemX: CGFloat = 0
    private var moveRemY: CGFloat = 0

    /// Where a touch in Touchscreen Style has got to.
    private enum TouchStage {
        case pending   // one finger down where it landed: a tap, unless it moves or stays
        case caught    // it landed on a scroll that was still gliding and stopped it: never a tap
        case scrolling // what is under it follows it
        case held      // it stayed: a right click when it lifts, a drag when it moves
        case dragging  // the left button is down under it
        case multi     // two fingers or more, not moved yet
        case multiDown // ... and on the Mac's trackpad, as they are
        case spent     // the rest of a gesture that is over: nothing until every finger is up
    }

    static let touchSlop: CGFloat = 10.0
    static let caughtSlop: CGFloat = 4.0
    static let holdDragSlop: CGFloat = 6.0
    static let fourFingerSwipeSlop: CGFloat = 24.0
    /// Two resting contacts that come and go faster than this could be a two-finger tap to macOS (a right click).
    static let scrollPairMinimum: TimeInterval = 0.40

    private var touchStage: TouchStage = .pending
    private var primaryToken = 0
    private var tapSpoiled = false // something else came first: two fingers that lift now are no tap
    private var holdPoint: CGPoint = .zero
    private var scrollFrom: CGPoint = .zero
    private var scrollPairSince: TimeInterval = 0
    private var lastScrollMs: UInt32 = 0
    private var lastMoveTime: TimeInterval = 0
    private var glideSpeed: Double = 0
    private var glideUntil: TimeInterval = 0
    /// Touchscreen Style: how many of the Mac's points one point of this view shows, so that what scrolls keeps up
    /// with the finger at any resolution and zoom.
    var contentScale: CGFloat = 1
    /// Touchscreen Style: what the last touch was, for the log.
    private(set) var touchNote = ""

    init(mode: TrackpadTouchMode = .trackpad) {
        self.mode = mode
    }

    var activeFingerCount: Int { fingers.count }

    /// Uniformly maps view points onto the Magic Trackpad 2 sensor centered in bounds.
    static func sensorPoint(location p: CGPoint, in size: CGSize) -> (x: Int32, y: Int32) {
        let w = max(Double(size.width), 1.0)
        let h = max(Double(size.height), 1.0)
        let scale = min(Double(sensorW) / w, Double(sensorH) / h)
        let x = (Double(p.x) - w / 2.0) * scale + Double(sensorW) / 2.0
        let y = (Double(p.y) - h / 2.0) * scale + Double(sensorH) / 2.0
        return (
            Int32(min(max(x, 0.0), Double(sensorW)).rounded()),
            Int32(min(max(y, 0.0), Double(sensorH)).rounded())
        )
    }

    /// Maps a point in view coordinates into 0...32767 absolute pointer coordinates within `screenRect`.
    static func absolutePoint(location p: CGPoint, in screenRect: CGRect, fallbackSize: CGSize) -> (x: Int32, y: Int32) {
        let rect: CGRect
        if screenRect.width > 1.0 && screenRect.height > 1.0 {
            rect = screenRect
        } else {
            rect = CGRect(
                origin: .zero,
                size: CGSize(width: max(fallbackSize.width, 1.0), height: max(fallbackSize.height, 1.0))
            )
        }
        let nx = min(max((p.x - rect.minX) / rect.width, 0.0), 1.0)
        let ny = min(max((p.y - rect.minY) / rect.height, 0.0), 1.0)
        return (
            // Scale by 32766, not the 32767 logical maximum: rounding a full-scale coordinate to the
            // exact maximum lands one point off-screen, so right-edge (Notification Centre) and
            // bottom-edge (Dock) swipes never start on macOS 27.3 (found via hnewcity/TouchBridge).
            // The 0...32767 range above is unchanged; only the mapped full-scale value is pulled in
            // by one point.
            Int32((nx * 32766.0).rounded()),
            Int32((ny * 32766.0).rounded())
        )
    }

    static func ms(_ timestamp: TimeInterval) -> UInt32 {
        UInt32(truncatingIfNeeded: Int64((timestamp * 1000.0).rounded(.towardZero)))
    }

    func touchesBegan(
        _ samples: [SillTouchSample],
        viewSize: CGSize,
        screenRect: CGRect = .zero,
        tapsClick: Bool,
        now: TimeInterval
    ) -> (
        actions: [SillTouchAction],
        armHoldTimer: Bool,
        cancelHoldTimer: Bool,
        armFourFingerHoldTimer: Bool,
        cancelFourFingerHoldTimer: Bool
    ) {
        guard !samples.isEmpty else { return ([], false, false, false, false) }
        if mode == .touchscreen {
            return touchscreenBegan(samples, viewSize: viewSize, screenRect: screenRect, now: now)
        }
        var actions: [SillTouchAction] = []
        if fingers.isEmpty {
            resetGestureState(now: now)
            startPoint = samples[0].location
            let distToLastTap = hypot(startPoint.x - lastTapLocation.x, startPoint.y - lastTapLocation.y)
            doubleTapArmed = (mode == .directPointer)
                && (lastTapButton == 0)
                && (now - lastTapTime <= Self.doubleTapMaxInterval)
                && (distToLastTap <= Self.doubleTapRadius)
        }

        let uniqueNew = samples.filter { s in !fingers.contains(where: { $0.token == s.token }) }
        let projectedCount = min(fingers.count + uniqueNew.count, 5)
        let enteringFour = projectedCount >= 4
        let enteringThreeTrackpad = (mode == .trackpad && projectedCount == 3 && !fourFingerSuppressed)

        if mode == .trackpad && !enteringFour && !enteringThreeTrackpad && !fourFingerSuppressed && !threeFingerTracking && !tapsClick {
            trackpadHidEngaged = true
        }
        let emitHidDown = (mode == .trackpad && trackpadHidEngaged && !enteringFour && !enteringThreeTrackpad && !fourFingerSuppressed && !threeFingerTracking)

        for sample in uniqueNew {
            guard let id = freeIds.min() else { break }
            freeIds.remove(id)
            let pt = Self.sensorPoint(location: sample.location, in: viewSize)
            fingers.append(
                Finger(
                    token: sample.token,
                    id: id,
                    initialPoint: sample.location,
                    initialSensor: pt,
                    initialTimestamp: sample.timestamp,
                    lastPoint: sample.location,
                    lastSensor: pt,
                    hidDown: emitHidDown
                )
            )
            if emitHidDown {
                actions.append(.hidTouch(id: id, phase: 0, x: pt.x, y: pt.y, tsMs: Self.ms(sample.timestamp)))
            }
        }
        mostFingers = max(mostFingers, fingers.count)

        let ts = Self.ms(samples[0].timestamp)
        var armHold = false
        var cancelHold = false
        var armFourHold = false
        let cancelFourHold = false

        if fingers.count >= 4 {
            doubleTapArmed = false
            fourFingerSuppressed = true
            cancelHold = true
            liftActiveHidContacts(tsMs: ts, actions: &actions)
            finishSyntheticScroll(tsMs: ts, actions: &actions)
            releaseActiveDrags(at: directLastAbs, actions: &actions)
            if !fourFingerHoldFired {
                armFourHold = true
            }
            return (actions, false, cancelHold, armFourHold, cancelFourHold)
        }

        if mode == .trackpad {
            if fingers.count == 3 && !fourFingerSuppressed {
                doubleTapArmed = false
                cancelHold = true
                if holdingDrag {
                    holdingDrag = false
                    actions.append(.mouseButton(button: 0, down: false))
                }
                if !threeFingerTracking {
                    threeFingerTracking = true
                    threeFingerDragActive = false
                    threeFingerTravel = 0
                }
                liftActiveHidContacts(tsMs: ts, actions: &actions)
            } else if tapsClick && !threeFingerTracking && !fourFingerSuppressed {
                if fingers.count >= 2 {
                    doubleTapArmed = false
                    cancelHold = true
                    if holdingDrag {
                        holdingDrag = false
                        actions.append(.mouseButton(button: 0, down: false))
                    }
                } else if fingers.count == 1 {
                    armHold = true
                }
            }
        } else if !fourFingerSuppressed {
            if fingers.count == 1 {
                let rawAbs = Self.absolutePoint(location: fingers[0].lastPoint, in: screenRect, fallbackSize: viewSize)
                let absPt = doubleTapArmed ? lastTapAbs : rawAbs
                directAnchorAbs = absPt
                directLastAbs = absPt
                actions.append(.absolutePointer(x: absPt.x, y: absPt.y, buttons: 0))
                armHold = true
            } else if fingers.count >= 2 {
                doubleTapArmed = false
                cancelHold = true
                finishSyntheticScroll(tsMs: ts, actions: &actions)
                if directDragging {
                    directDragging = false
                    actions.append(.absolutePointer(x: directLastAbs.x, y: directLastAbs.y, buttons: 0))
                }
                directHeld = false
                if fingers.count == 2 {
                    let mid = CGPoint(
                        x: (fingers[0].lastPoint.x + fingers[1].lastPoint.x) * 0.5,
                        y: (fingers[0].lastPoint.y + fingers[1].lastPoint.y) * 0.5
                    )
                    directLastAbs = Self.absolutePoint(location: mid, in: screenRect, fallbackSize: viewSize)
                }
            }
        }

        return (actions, armHold, cancelHold, armFourHold, cancelFourHold)
    }

    func touchesMoved(
        _ samples: [SillTouchSample],
        viewSize: CGSize,
        screenRect: CGRect = .zero,
        tapsClick: Bool,
        pointerSpeed: Double,
        scrollSpeed: Double,
        reverseScrolling: Bool,
        frameTimestamp: TimeInterval
    ) -> (
        actions: [SillTouchAction],
        cancelHoldTimer: Bool,
        cancelFourFingerHoldTimer: Bool
    ) {
        guard !samples.isEmpty else { return ([], false, false) }
        if mode == .touchscreen {
            return touchscreenMoved(samples, viewSize: viewSize, screenRect: screenRect, scrollSpeed: scrollSpeed, frameTimestamp: frameTimestamp)
        }
        var actions: [SillTouchAction] = []
        let tsMs = Self.ms(frameTimestamp)
        var hidMoved = false
        var moveDxSum: CGFloat = 0
        var moveDySum: CGFloat = 0
        var matchedCount = 0

        for sample in samples {
            guard let idx = fingers.firstIndex(where: { $0.token == sample.token }) else { continue }
            let dx = sample.location.x - sample.previousLocation.x
            let dy = sample.location.y - sample.previousLocation.y
            fingers[idx].lastPoint = sample.location
            travelled += hypot(dx, dy)
            moveDxSum += dx
            moveDySum += dy
            matchedCount += 1
        }

        let cancelFourHold = fourFingerSuppressed && !fourFingerHoldFired && travelled >= Self.fourFingerMaxTravel

        if fourFingerSuppressed {
            return (actions, true, cancelFourHold)
        }

        if mode == .trackpad {
            let engageSlop = fingers.count >= 2 ? Self.twoFingerHidEngageSlop : Self.oneFingerHidEngageSlop
            if !trackpadHidEngaged && !threeFingerTracking && !holdingDrag && travelled >= engageSlop {
                trackpadHidEngaged = true
                for idx in fingers.indices where !fingers[idx].hidDown {
                    fingers[idx].hidDown = true
                    let initPt = fingers[idx].initialSensor
                    actions.append(.hidTouch(id: fingers[idx].id, phase: 0, x: initPt.x, y: initPt.y, tsMs: Self.ms(fingers[idx].initialTimestamp)))
                }
            }

            if trackpadHidEngaged && !threeFingerTracking {
                for sample in samples {
                    guard let idx = fingers.firstIndex(where: { $0.token == sample.token }), fingers[idx].hidDown else { continue }
                    let pt = Self.sensorPoint(location: sample.location, in: viewSize)
                    fingers[idx].lastSensor = pt
                    actions.append(.hidTouch(id: fingers[idx].id, phase: 1, x: pt.x, y: pt.y, tsMs: tsMs))
                    hidMoved = true
                }
            }

            if hidMoved {
                actions.append(.hidTouchFrame(tsMs: tsMs))
            }
            let cancelHold = tapsClick && travelled >= Self.oneFingerTapTravel && !holdingDrag
            if threeFingerTracking && matchedCount > 0 {
                let avgDx = moveDxSum / CGFloat(matchedCount)
                let avgDy = moveDySum / CGFloat(matchedCount)
                threeFingerTravel += hypot(avgDx, avgDy)
                if !threeFingerDragActive && threeFingerTravel >= Self.threeFingerDragSlop {
                    threeFingerDragActive = true
                    actions.append(.mouseButton(button: 0, down: true))
                    actions.append(.hapticLight)
                }
                if threeFingerDragActive {
                    let scale = CGFloat(max(0.25, pointerSpeed) * 1.35)
                    moveRemX += avgDx * scale
                    moveRemY += avgDy * scale
                    let ix = moveRemX.rounded()
                    let iy = moveRemY.rounded()
                    if ix != 0 || iy != 0 {
                        moveRemX -= ix
                        moveRemY -= iy
                        actions.append(.mouseMove(dx: Int32(ix), dy: Int32(iy)))
                    }
                }
            }
            return (actions, cancelHold, false)
        }

        // Direct Touch Pointer mode.
        if !directMovedPastSlop && travelled >= Self.directScrollSlop {
            directMovedPastSlop = true
            if doubleTapArmed && !directHeld && fingers.count == 1 && mostFingers == 1 {
                directHeld = true
                doubleTapArmed = false
                actions.append(.hapticLight)
            }
        }
        let cancelHold = !directHeld && travelled >= Self.directScrollSlop

        if fingers.count == 1 && mostFingers == 1 {
            let pt = fingers[0].lastPoint
            let absPt = Self.absolutePoint(location: pt, in: screenRect, fallbackSize: viewSize)
            directLastAbs = absPt
            if directHeld {
                if !directDragging {
                    directDragging = true
                    actions.append(.absolutePointer(x: directAnchorAbs.x, y: directAnchorAbs.y, buttons: 1))
                }
                actions.append(.absolutePointer(x: absPt.x, y: absPt.y, buttons: 1))
            } else if directMovedPastSlop, matchedCount > 0 {
                appendSyntheticScrollMove(
                    dx: moveDxSum / CGFloat(matchedCount),
                    dy: moveDySum / CGFloat(matchedCount),
                    scrollSpeed: scrollSpeed,
                    reverseScrolling: reverseScrolling,
                    tsMs: tsMs,
                    viewSize: viewSize,
                    actions: &actions
                )
            }
        } else if fingers.count == 2 && matchedCount > 0 {
            let mid = CGPoint(
                x: (fingers[0].lastPoint.x + fingers[1].lastPoint.x) * 0.5,
                y: (fingers[0].lastPoint.y + fingers[1].lastPoint.y) * 0.5
            )
            directLastAbs = Self.absolutePoint(location: mid, in: screenRect, fallbackSize: viewSize)
            if directMovedPastSlop {
                appendSyntheticScrollMove(
                    dx: moveDxSum / CGFloat(matchedCount),
                    dy: moveDySum / CGFloat(matchedCount),
                    scrollSpeed: scrollSpeed,
                    reverseScrolling: reverseScrolling,
                    tsMs: tsMs,
                    viewSize: viewSize,
                    actions: &actions
                )
            }
        }

        return (actions, cancelHold, false)
    }

    func fireHoldTimer() -> [SillTouchAction] {
        if mode == .touchscreen { return touchscreenHeld() }
        guard !fourFingerSuppressed, !threeFingerTracking, fingers.count == 1 else {
            return []
        }
        if mode == .directPointer {
            guard !directHeld, !directMovedPastSlop, travelled < Self.directScrollSlop else {
                return []
            }
            directHeld = true
            doubleTapArmed = false
            return [.hapticMedium]
        }
        guard !holdingDrag, travelled < Self.oneFingerTapTravel else {
            return []
        }
        holdingDrag = true
        doubleTapArmed = false
        var actions: [SillTouchAction] = []
        if !trackpadHidEngaged {
            trackpadHidEngaged = true
            let nowMs = Self.ms(ProcessInfo.processInfo.systemUptime)
            for idx in fingers.indices where !fingers[idx].hidDown {
                fingers[idx].hidDown = true
                let curPt = fingers[idx].lastSensor
                actions.append(.hidTouch(id: fingers[idx].id, phase: 0, x: curPt.x, y: curPt.y, tsMs: nowMs))
            }
        }
        actions.append(.mouseButton(button: 0, down: true))
        actions.append(.hapticMedium)
        return actions
    }

    func fireFourFingerHoldTimer() -> [SillTouchAction] {
        guard fourFingerSuppressed, !fourFingerHoldFired, fingers.count >= 4, travelled < Self.fourFingerMaxTravel else {
            return []
        }
        fourFingerHoldFired = true
        return [.hapticMedium, .toggleHud]
    }

    func touchesEnded(
        _ tokens: [Int],
        tapsClick: Bool,
        tsMs: UInt32,
        now: TimeInterval
    ) -> (
        actions: [SillTouchAction],
        cancelHoldTimer: Bool,
        cancelFourFingerHoldTimer: Bool
    ) {
        if mode == .touchscreen { return touchscreenEnded(tokens, tsMs: tsMs, now: now) }
        let tokenSet = Set(tokens)
        var liftedContacts: [(id: Int32, x: Int32, y: Int32)] = []
        var removedAny = false
        fingers.removeAll { finger in
            guard tokenSet.contains(finger.token) else { return false }
            removedAny = true
            freeIds.insert(finger.id)
            if finger.hidDown {
                liftedContacts.append((id: finger.id, x: finger.lastSensor.x, y: finger.lastSensor.y))
            }
            return true
        }
        guard removedAny else { return ([], false, false) }

        var actions: [SillTouchAction] = []
        if !liftedContacts.isEmpty {
            for contact in liftedContacts {
                actions.append(.hidTouch(id: contact.id, phase: 2, x: contact.x, y: contact.y, tsMs: tsMs))
            }
            actions.append(.hidTouchFrame(tsMs: tsMs))
        }

        guard fingers.isEmpty else {
            let cancelFourHold = fourFingerSuppressed && fingers.count < 4
            return (actions, false, cancelFourHold)
        }

        let duration = now - gestureStart
        finishSyntheticScroll(tsMs: tsMs, actions: &actions)

        if fourFingerSuppressed {
            releaseActiveDrags(at: directLastAbs, actions: &actions)
            clearTapHistory()
            if !fourFingerHoldFired && travelled < Self.fourFingerMaxTravel && duration < Self.fourFingerMaxDuration {
                actions.append(.hapticLight)
                actions.append(.toggleHud)
            }
        } else if mode == .trackpad {
            if threeFingerTracking {
                clearTapHistory()
                if threeFingerDragActive {
                    threeFingerDragActive = false
                    actions.append(.mouseButton(button: 0, down: false))
                }
            } else if holdingDrag {
                holdingDrag = false
                clearTapHistory()
                actions.append(.mouseButton(button: 0, down: false))
            } else if tapsClick && duration < Self.tapMaxDuration {
                if mostFingers == 1 && travelled < Self.oneFingerTapTravel {
                    actions.append(.mouseButton(button: 0, down: true))
                    actions.append(.mouseButton(button: 0, down: false))
                    actions.append(.hapticLight)
                    recordTap(at: startPoint, absPt: directAnchorAbs, button: 0, now: now)
                } else if mostFingers == 2 && travelled < Self.twoFingerTapTravel {
                    actions.append(.mouseButton(button: 1, down: true))
                    actions.append(.mouseButton(button: 1, down: false))
                    actions.append(.hapticLight)
                    clearTapHistory()
                } else {
                    clearTapHistory()
                }
            } else {
                clearTapHistory()
            }
        } else {
            // Direct Touch Pointer completion.
            if directHeld {
                clearTapHistory()
                if directDragging {
                    directDragging = false
                    actions.append(.absolutePointer(x: directLastAbs.x, y: directLastAbs.y, buttons: 0))
                } else {
                    actions.append(.absolutePointer(x: directAnchorAbs.x, y: directAnchorAbs.y, buttons: 2))
                    actions.append(.absolutePointer(x: directAnchorAbs.x, y: directAnchorAbs.y, buttons: 0))
                }
            } else if !directMovedPastSlop && duration < Self.tapMaxDuration {
                if mostFingers == 1 {
                    let clickPt = doubleTapArmed ? lastTapAbs : directAnchorAbs
                    actions.append(.absolutePointer(x: clickPt.x, y: clickPt.y, buttons: 1))
                    actions.append(.absolutePointer(x: clickPt.x, y: clickPt.y, buttons: 0))
                    actions.append(.hapticLight)
                    recordTap(at: startPoint, absPt: clickPt, button: 0, now: now)
                } else if mostFingers == 2 && travelled < Self.twoFingerTapTravel {
                    actions.append(.absolutePointer(x: directLastAbs.x, y: directLastAbs.y, buttons: 2))
                    actions.append(.absolutePointer(x: directLastAbs.x, y: directLastAbs.y, buttons: 0))
                    actions.append(.hapticLight)
                    clearTapHistory()
                } else {
                    clearTapHistory()
                }
            } else {
                clearTapHistory()
            }
        }

        actions.append(.releaseStickyKeys)
        resetGestureState(now: now)
        return (actions, true, true)
    }

    func switchMode(to newMode: TrackpadTouchMode, tsMs: UInt32) -> (
        actions: [SillTouchAction],
        cancelHoldTimer: Bool,
        cancelFourFingerHoldTimer: Bool
    ) {
        guard mode != newMode else { return ([], false, false) }
        let cleanup = cancelAll(tsMs: tsMs)
        mode = newMode
        return cleanup
    }

    func cancelAll(tsMs: UInt32) -> (
        actions: [SillTouchAction],
        cancelHoldTimer: Bool,
        cancelFourFingerHoldTimer: Bool
    ) {
        var actions: [SillTouchAction] = []
        var anyHidLifted = false
        for finger in fingers {
            if finger.hidDown {
                actions.append(.hidTouch(id: finger.id, phase: 2, x: finger.lastSensor.x, y: finger.lastSensor.y, tsMs: tsMs))
                anyHidLifted = true
            }
            freeIds.insert(finger.id)
        }
        if anyHidLifted {
            actions.append(.hidTouchFrame(tsMs: tsMs))
        }
        fingers.removeAll()
        finishSyntheticScroll(tsMs: tsMs, actions: &actions)
        if directDragging {
            directDragging = false
            actions.append(.absoluteCancel)
        }
        releaseActiveDrags(at: directLastAbs, actions: &actions)
        if !actions.isEmpty {
            actions.append(.releaseStickyKeys)
        }
        clearTapHistory()
        resetGestureState(now: 0)
        glideUntil = 0
        return (actions, true, true)
    }

    private func recordTap(at point: CGPoint, absPt: (x: Int32, y: Int32), button: Int32, now: TimeInterval) {
        if doubleTapArmed {
            clearTapHistory()
        } else {
            lastTapTime = now
            lastTapLocation = point
            lastTapAbs = absPt
            lastTapButton = button
        }
    }

    private func clearTapHistory() {
        lastTapTime = 0
        lastTapButton = -1
        doubleTapArmed = false
    }

    private func resetGestureState(now: TimeInterval) {
        gestureStart = now
        travelled = 0
        mostFingers = 0
        trackpadHidEngaged = false
        holdingDrag = false
        threeFingerTracking = false
        threeFingerDragActive = false
        threeFingerTravel = 0
        fourFingerSuppressed = false
        fourFingerHoldFired = false
        directHeld = false
        directDragging = false
        directMovedPastSlop = false
        directScrolling = false
        doubleTapArmed = false
        wheelX = 0.5
        wheelY = 0.5
        moveRemX = 0
        moveRemY = 0
        touchStage = .pending
        tapSpoiled = false
        lastMoveTime = 0
        glideSpeed = 0
    }

    private func liftActiveHidContacts(tsMs: UInt32, actions: inout [SillTouchAction]) {
        var liftedAny = false
        for idx in fingers.indices where fingers[idx].hidDown {
            fingers[idx].hidDown = false
            actions.append(.hidTouch(id: fingers[idx].id, phase: 2, x: fingers[idx].lastSensor.x, y: fingers[idx].lastSensor.y, tsMs: tsMs))
            liftedAny = true
        }
        if liftedAny {
            actions.append(.hidTouchFrame(tsMs: tsMs))
        }
    }

    private func finishSyntheticScroll(tsMs: UInt32, actions: inout [SillTouchAction]) {
        guard directScrolling else { return }
        directScrolling = false
        let lx = Int32(((wheelX - 0.045) * CGFloat(Self.sensorW)).rounded())
        let rx = Int32(((wheelX + 0.045) * CGFloat(Self.sensorW)).rounded())
        let cy = Int32((wheelY * CGFloat(Self.sensorH)).rounded())
        actions.append(.hidTouch(id: 9, phase: 2, x: lx, y: cy, tsMs: tsMs))
        actions.append(.hidTouch(id: 10, phase: 2, x: rx, y: cy, tsMs: tsMs))
        actions.append(.hidTouchFrame(tsMs: tsMs))
    }

    private func releaseActiveDrags(at pt: (x: Int32, y: Int32), actions: inout [SillTouchAction]) {
        if holdingDrag {
            holdingDrag = false
            actions.append(.mouseButton(button: 0, down: false))
        }
        if threeFingerDragActive {
            threeFingerDragActive = false
            actions.append(.mouseButton(button: 0, down: false))
        }
        threeFingerTracking = false
        if directDragging {
            directDragging = false
            actions.append(.absolutePointer(x: pt.x, y: pt.y, buttons: 0))
        }
        directHeld = false
    }

    private func appendSyntheticScrollMove(
        dx: CGFloat,
        dy: CGFloat,
        scrollSpeed: Double,
        reverseScrolling: Bool,
        tsMs: UInt32,
        viewSize: CGSize,
        actions: inout [SillTouchAction]
    ) {
        guard dx != 0 || dy != 0 else { return }
        let w = max(viewSize.width, 1)
        let h = max(viewSize.height, 1)
        let scale = min(CGFloat(Self.sensorW) / w, CGFloat(Self.sensorH) / h)
        let speed = CGFloat(min(max(scrollSpeed / 0.3, 0.5), 2.5))
        let way: CGFloat = reverseScrolling ? -1.0 : 1.0
        let sdx = dx * speed * way
        let sdy = dy * speed * way
        if !directScrolling {
            directScrolling = true
            wheelX = 0.5
            wheelY = 0.5
            let lx = Int32(((wheelX - 0.045) * CGFloat(Self.sensorW)).rounded())
            let rx = Int32(((wheelX + 0.045) * CGFloat(Self.sensorW)).rounded())
            let cy = Int32((wheelY * CGFloat(Self.sensorH)).rounded())
            let startTs = Self.ms(gestureStart)
            actions.append(.hidTouch(id: 9, phase: 0, x: lx, y: cy, tsMs: startTs))
            actions.append(.hidTouch(id: 10, phase: 0, x: rx, y: cy, tsMs: startTs))
        }
        wheelX = min(max(wheelX + (sdx * scale) / CGFloat(Self.sensorW), 0.055), 0.945)
        wheelY = min(max(wheelY + (sdy * scale) / CGFloat(Self.sensorH), 0.01), 0.99)
        let lx = Int32(((wheelX - 0.045) * CGFloat(Self.sensorW)).rounded())
        let rx = Int32(((wheelX + 0.045) * CGFloat(Self.sensorW)).rounded())
        let cy = Int32((wheelY * CGFloat(Self.sensorH)).rounded())
        actions.append(.hidTouch(id: 9, phase: 1, x: lx, y: cy, tsMs: tsMs))
        actions.append(.hidTouch(id: 10, phase: 1, x: rx, y: cy, tsMs: tsMs))
        actions.append(.hidTouchFrame(tsMs: tsMs))
    }
}

// MARK: - Touchscreen Style

/// The iPad's screen as the Mac's touchscreen, made of what macOS takes from the absolute pointer (port 3) and the
/// Magic Trackpad 2 (port 2), so that nothing in macOS has to know:
/// - A tap clicks where it lands. The pointer goes under the finger as it lands and nowhere else.
/// - One finger scrolls what is under it: two contacts side by side on the trackpad move as the finger does, so
///   macOS makes a real scroll of it, with its own glide when the finger lifts moving. A touch stops a glide.
/// - A finger that stays: a right click when it lifts, a drag from where it landed when it moves.
/// - Two fingers or more are on the trackpad as they are on the screen (pinch, rotate, scroll, swipes), with the
///   pointer between two of them. A two-finger tap is a right click, a four-finger tap or hold is the toolbar.
/// Assumes macOS's natural scrolling is on (its default), as a touchscreen's always is: iDream's own Natural
/// Scrolling switch, for mice, is not looked at.
extension SillTouchEngine {
    typealias TouchscreenBegan = (
        actions: [SillTouchAction],
        armHoldTimer: Bool,
        cancelHoldTimer: Bool,
        armFourFingerHoldTimer: Bool,
        cancelFourFingerHoldTimer: Bool
    )
    typealias TouchscreenResult = (
        actions: [SillTouchAction],
        cancelHoldTimer: Bool,
        cancelFourFingerHoldTimer: Bool
    )

    private func touchscreenBegan(
        _ samples: [SillTouchSample],
        viewSize: CGSize,
        screenRect: CGRect,
        now: TimeInterval
    ) -> TouchscreenBegan {
        var actions: [SillTouchAction] = []
        if fingers.isEmpty {
            resetKeepingScrollPair(now: now)
            startPoint = samples[0].location
            primaryToken = samples[0].token
            doubleTapArmed = (lastTapButton == 0)
                && (now - lastTapTime <= Self.doubleTapMaxInterval)
                && (hypot(startPoint.x - lastTapLocation.x, startPoint.y - lastTapLocation.y) <= Self.doubleTapRadius)
        }

        let before = fingers.count
        for sample in samples {
            if fingers.contains(where: { $0.token == sample.token }) { continue }
            guard let id = freeIds.min() else { break }
            freeIds.remove(id)
            let pt = Self.sensorPoint(location: sample.location, in: viewSize)
            fingers.append(
                Finger(
                    token: sample.token,
                    id: id,
                    initialPoint: sample.location,
                    initialSensor: pt,
                    initialTimestamp: sample.timestamp,
                    lastPoint: sample.location,
                    lastSensor: pt,
                    hidDown: false
                )
            )
        }
        guard fingers.count > before else { return (actions, false, false, false, false) }
        mostFingers = max(mostFingers, fingers.count)
        let ts = Self.ms(samples[0].timestamp)

        if fingers.count == 1 {
            let landed = Self.absolutePoint(location: fingers[0].lastPoint, in: screenRect, fallbackSize: viewSize)
            let place = doubleTapArmed ? lastTapAbs : landed // two taps are on one pixel, or macOS sees no double click
            directAnchorAbs = place
            directLastAbs = place
            actions.append(.absolutePointer(x: place.x, y: place.y, buttons: 0))
            if now < glideUntil && !directScrolling {
                touchStage = .caught
                doubleTapArmed = false
                placeScrollPair(x: 0.5, y: 0.5, tsMs: ts, now: now, actions: &actions)
            }
            glideUntil = 0
            return (actions, true, false, false, false)
        }

        doubleTapArmed = false
        glideUntil = 0
        switch touchStage {
        case .held, .dragging:
            break // the first finger keeps what it holds, the others do nothing
        case .multiDown:
            for idx in fingers.indices where !fingers[idx].hidDown {
                fingers[idx].hidDown = true
                let pt = fingers[idx].lastSensor
                actions.append(.hidTouch(id: fingers[idx].id, phase: 0, x: pt.x, y: pt.y, tsMs: ts))
            }
        case .pending, .caught, .scrolling, .multi, .spent:
            finishSyntheticScroll(tsMs: ts, actions: &actions)
            if touchStage != .pending && touchStage != .multi { tapSpoiled = true }
            touchStage = .multi
            rebaseFingers(viewSize: viewSize, timestamp: samples[0].timestamp)
            if fingers.count == 2 {
                let mid = CGPoint(
                    x: (fingers[0].lastPoint.x + fingers[1].lastPoint.x) * 0.5,
                    y: (fingers[0].lastPoint.y + fingers[1].lastPoint.y) * 0.5
                )
                directLastAbs = Self.absolutePoint(location: mid, in: screenRect, fallbackSize: viewSize)
                actions.append(.absolutePointer(x: directLastAbs.x, y: directLastAbs.y, buttons: 0))
            }
            if fingers.count >= 4 { fourFingerSuppressed = true }
        }
        let armFourHold = touchStage == .multi && fourFingerSuppressed && !fourFingerHoldFired
        return (actions, false, true, armFourHold, false)
    }

    private func touchscreenMoved(
        _ samples: [SillTouchSample],
        viewSize: CGSize,
        screenRect: CGRect,
        scrollSpeed: Double,
        frameTimestamp: TimeInterval
    ) -> TouchscreenResult {
        var actions: [SillTouchAction] = []
        var sumX: CGFloat = 0
        var sumY: CGFloat = 0
        var matched = 0
        for sample in samples {
            guard let idx = fingers.firstIndex(where: { $0.token == sample.token }) else { continue }
            sumX += sample.location.x - fingers[idx].lastPoint.x
            sumY += sample.location.y - fingers[idx].lastPoint.y
            fingers[idx].lastPoint = sample.location
            // How far from where it landed, not how long the way was: a finger held on glass trembles.
            let initial = fingers[idx].initialPoint
            travelled = max(travelled, hypot(sample.location.x - initial.x, sample.location.y - initial.y))
            matched += 1
        }
        guard matched > 0 else { return (actions, false, false) }
        let ts = Self.ms(frameTimestamp)
        noteSpeed(distance: hypot(sumX, sumY) / CGFloat(max(fingers.count, 1)), at: frameTimestamp)

        var cancelHold = false
        var cancelFourHold = false
        switch touchStage {
        case .pending, .caught:
            let slop = touchStage == .caught ? Self.caughtSlop : Self.touchSlop
            guard fingers.count == 1, travelled >= slop else { break }
            let finger = fingers[0]
            if !directScrolling {
                // The pad is about as tall as the screen: start at the side the finger moves away from.
                let dx = finger.lastPoint.x - finger.initialPoint.x
                let dy = finger.lastPoint.y - finger.initialPoint.y
                let upright = abs(dy) >= abs(dx)
                let x: CGFloat = upright ? 0.5 : (dx < 0 ? 0.82 : 0.18)
                let y: CGFloat = upright ? (dy < 0 ? 0.82 : 0.18) : 0.5
                placeScrollPair(x: x, y: y, tsMs: Self.ms(finger.initialTimestamp), now: frameTimestamp, actions: &actions)
            }
            touchStage = .scrolling
            clearTapHistory()
            cancelHold = true
            scrollFrom = finger.initialPoint // the way to here counts: the content catches up with the finger
            moveScrollPair(to: finger.lastPoint, viewSize: viewSize, scrollSpeed: scrollSpeed, tsMs: ts, now: frameTimestamp, actions: &actions)
        case .scrolling:
            moveScrollPair(to: fingers[0].lastPoint, viewSize: viewSize, scrollSpeed: scrollSpeed, tsMs: ts, now: frameTimestamp, actions: &actions)
        case .held:
            guard let finger = fingers.first(where: { $0.token == primaryToken }),
                  hypot(finger.lastPoint.x - holdPoint.x, finger.lastPoint.y - holdPoint.y) >= Self.holdDragSlop else { break }
            touchStage = .dragging
            directDragging = true
            directLastAbs = Self.absolutePoint(location: finger.lastPoint, in: screenRect, fallbackSize: viewSize)
            actions.append(.absolutePointer(x: directAnchorAbs.x, y: directAnchorAbs.y, buttons: 1))
            actions.append(.absolutePointer(x: directLastAbs.x, y: directLastAbs.y, buttons: 1))
        case .dragging:
            guard let finger = fingers.first(where: { $0.token == primaryToken }) else { break }
            let place = Self.absolutePoint(location: finger.lastPoint, in: screenRect, fallbackSize: viewSize)
            guard place.x != directLastAbs.x || place.y != directLastAbs.y else { break }
            directLastAbs = place
            actions.append(.absolutePointer(x: place.x, y: place.y, buttons: 1))
        case .multi:
            // One finger left of several does nothing: alone on the pad it would move the pointer.
            guard fingers.count >= 2, !fourFingerHoldFired else { break }
            let slop = fourFingerSuppressed ? Self.fourFingerSwipeSlop : Self.twoFingerHidEngageSlop
            guard travelled >= slop else { break }
            touchStage = .multiDown
            if fourFingerSuppressed { // four fingers that move are a swipe, not the toolbar's tap
                fourFingerSuppressed = false
                cancelFourHold = true
            }
            for idx in fingers.indices {
                fingers[idx].hidDown = true
                let pt = fingers[idx].initialSensor
                actions.append(.hidTouch(id: fingers[idx].id, phase: 0, x: pt.x, y: pt.y, tsMs: Self.ms(fingers[idx].initialTimestamp)))
            }
            moveContacts(viewSize: viewSize, tsMs: ts, actions: &actions)
        case .multiDown:
            moveContacts(viewSize: viewSize, tsMs: ts, actions: &actions)
        case .spent:
            break
        }
        return (actions, cancelHold, cancelFourHold)
    }

    /// The hold timer, armed when the first finger lands.
    private func touchscreenHeld() -> [SillTouchAction] {
        var actions: [SillTouchAction] = []
        let ts = Self.ms(ProcessInfo.processInfo.systemUptime)
        if fingers.isEmpty {
            // The contacts a short touch stopped a glide with have rested long enough not to be a two-finger tap.
            finishSyntheticScroll(tsMs: ts, actions: &actions)
            return actions
        }
        guard touchStage == .pending, fingers.count == 1 else { return actions }
        finishSyntheticScroll(tsMs: ts, actions: &actions)
        touchStage = .held
        clearTapHistory()
        holdPoint = fingers[0].lastPoint
        actions.append(.hapticMedium)
        return actions
    }

    private func touchscreenEnded(
        _ tokens: [Int],
        tsMs: UInt32,
        now: TimeInterval
    ) -> TouchscreenResult {
        let gone = Set(tokens)
        guard fingers.contains(where: { gone.contains($0.token) }) else { return ([], false, false) }
        var actions: [SillTouchAction] = []

        if touchStage == .multiDown {
            // Fingers never lift at the same instant. The first that does ends the gesture, and all leave the pad
            // together: one left behind would hold back the glide, or move the pointer.
            let rested = restBeforeLift(tsMs: tsMs, actions: &actions)
            liftActiveHidContacts(tsMs: tsMs, actions: &actions)
            if mostFingers == 2 && !rested { startGlide(now: now) }
            touchNote = "\(mostFingers) fingers on the trackpad"
            touchStage = .spent
        }
        if gone.contains(primaryToken) {
            if touchStage == .held {
                actions.append(.absolutePointer(x: directAnchorAbs.x, y: directAnchorAbs.y, buttons: 2))
                actions.append(.absolutePointer(x: directAnchorAbs.x, y: directAnchorAbs.y, buttons: 0))
                touchNote = "hold, right click"
                touchStage = .spent
            } else if touchStage == .dragging {
                directDragging = false
                actions.append(.absolutePointer(x: directLastAbs.x, y: directLastAbs.y, buttons: 1))
                actions.append(.absolutePointer(x: directLastAbs.x, y: directLastAbs.y, buttons: 0))
                touchNote = "hold, drag"
                touchStage = .spent
            }
        }

        let lifted = fingers.first(where: { $0.token == primaryToken })
        fingers.removeAll { finger in
            guard gone.contains(finger.token) else { return false }
            freeIds.insert(finger.id)
            return true
        }
        guard fingers.isEmpty else {
            return (actions, false, fourFingerSuppressed && fingers.count < 4)
        }

        let duration = now - gestureStart
        switch touchStage {
        case .pending:
            actions.append(.absolutePointer(x: directAnchorAbs.x, y: directAnchorAbs.y, buttons: 1))
            actions.append(.absolutePointer(x: directAnchorAbs.x, y: directAnchorAbs.y, buttons: 0))
            actions.append(.hapticLight)
            touchNote = doubleTapArmed ? "second tap" : "tap"
            recordTap(at: startPoint, absPt: directAnchorAbs, button: 0, now: now)
        case .caught:
            touchNote = "stopped a glide"
            clearTapHistory()
        case .scrolling:
            let rested = restBeforeLift(tsMs: tsMs, actions: &actions)
            finishSyntheticScroll(tsMs: tsMs, actions: &actions)
            if let lifted {
                let dx = Int(lifted.lastPoint.x - lifted.initialPoint.x)
                let dy = Int(lifted.lastPoint.y - lifted.initialPoint.y)
                touchNote = "scroll \(dx),\(dy) in \(Int(duration * 1000)) ms, lifted at \(rested ? 0 : Int(glideSpeed)) a second, scale \(contentScale)"
            }
            if !rested { startGlide(now: now) }
            clearTapHistory()
        case .multi:
            if fourFingerSuppressed {
                if !fourFingerHoldFired && duration < Self.fourFingerMaxDuration {
                    actions.append(.hapticLight)
                    actions.append(.toggleHud)
                }
                touchNote = "four fingers, toolbar"
            } else if mostFingers == 2 && !tapSpoiled && duration < Self.holdDelay {
                actions.append(.absolutePointer(x: directLastAbs.x, y: directLastAbs.y, buttons: 2))
                actions.append(.absolutePointer(x: directLastAbs.x, y: directLastAbs.y, buttons: 0))
                actions.append(.hapticLight)
                touchNote = "two-finger tap, right click"
            } else {
                touchNote = "\(mostFingers) fingers, not moved"
            }
            clearTapHistory()
        case .held, .dragging, .multiDown, .spent:
            clearTapHistory()
        }

        // The contacts that stopped a glide stay for the hold timer to lift, if lifting them now could be a tap.
        let resting = directScrolling && now - scrollPairSince < Self.scrollPairMinimum
        if !resting { finishSyntheticScroll(tsMs: tsMs, actions: &actions) }
        actions.append(.releaseStickyKeys)
        resetKeepingScrollPair(now: now)
        return (actions, !resting, true)
    }

    /// A new touch, or the end of one: everything starts again but the scroll contacts, which may still rest on the pad.
    private func resetKeepingScrollPair(now: TimeInterval) {
        let down = directScrolling
        let x = wheelX
        let y = wheelY
        resetGestureState(now: now)
        directScrolling = down
        wheelX = x
        wheelY = y
    }

    /// Another finger joined before any moved: where the fingers are now is where the gesture starts.
    private func rebaseFingers(viewSize: CGSize, timestamp: TimeInterval) {
        for idx in fingers.indices {
            let finger = fingers[idx]
            let pt = Self.sensorPoint(location: finger.lastPoint, in: viewSize)
            fingers[idx] = Finger(
                token: finger.token,
                id: finger.id,
                initialPoint: finger.lastPoint,
                initialSensor: pt,
                initialTimestamp: timestamp,
                lastPoint: finger.lastPoint,
                lastSensor: pt,
                hidDown: false
            )
        }
        travelled = 0
        lastMoveTime = 0
        glideSpeed = 0
    }

    /// Every finger on the pad at its place on the screen, in one report.
    private func moveContacts(viewSize: CGSize, tsMs: UInt32, actions: inout [SillTouchAction]) {
        for idx in fingers.indices where fingers[idx].hidDown {
            let pt = Self.sensorPoint(location: fingers[idx].lastPoint, in: viewSize)
            fingers[idx].lastSensor = pt
            actions.append(.hidTouch(id: fingers[idx].id, phase: 1, x: pt.x, y: pt.y, tsMs: tsMs))
        }
        actions.append(.hidTouchFrame(tsMs: tsMs))
    }

    /// The two contacts that scroll for one finger, as fractions of the pad: side by side, lifted by
    /// `finishSyntheticScroll`.
    private func appendScrollPair(phase: Int32, tsMs: UInt32, actions: inout [SillTouchAction]) {
        let lx = Int32(((wheelX - 0.045) * CGFloat(Self.sensorW)).rounded())
        let rx = Int32(((wheelX + 0.045) * CGFloat(Self.sensorW)).rounded())
        let cy = Int32((wheelY * CGFloat(Self.sensorH)).rounded())
        actions.append(.hidTouch(id: 9, phase: phase, x: lx, y: cy, tsMs: tsMs))
        actions.append(.hidTouch(id: 10, phase: phase, x: rx, y: cy, tsMs: tsMs))
    }

    private func placeScrollPair(x: CGFloat, y: CGFloat, tsMs: UInt32, now: TimeInterval, actions: inout [SillTouchAction]) {
        wheelX = x
        wheelY = y
        directScrolling = true
        scrollPairSince = now
        lastScrollMs = tsMs
        appendScrollPair(phase: 0, tsMs: tsMs, actions: &actions)
    }

    private func moveScrollPair(
        to point: CGPoint,
        viewSize: CGSize,
        scrollSpeed: Double,
        tsMs: UInt32,
        now: TimeInterval,
        actions: inout [SillTouchAction]
    ) {
        let w = max(viewSize.width, 1)
        let h = max(viewSize.height, 1)
        let scale = min(CGFloat(Self.sensorW) / w, CGFloat(Self.sensorH) / h)
        let speed = CGFloat(min(max(scrollSpeed / 0.3, 0.5), 2.5))
        let gain = scale * min(max(speed * contentScale, 0.3), 4.0)
        let x = wheelX + (point.x - scrollFrom.x) * gain / CGFloat(Self.sensorW)
        let y = wheelY + (point.y - scrollFrom.y) * gain / CGFloat(Self.sensorH)
        scrollFrom = point
        if x < 0.055 || x > 0.945 || y < 0.02 || y > 0.98 {
            // The drag is longer than the pad: lift the contacts and put them down where there is room to go on, as
            // fingers on a real one do. Just after the last report, so the next one's speed is still the finger's.
            let again = lastScrollMs &+ 1
            finishSyntheticScroll(tsMs: again, actions: &actions)
            let nextX: CGFloat = x < 0.055 ? 0.82 : (x > 0.945 ? 0.18 : x)
            let nextY: CGFloat = y < 0.02 ? 0.82 : (y > 0.98 ? 0.18 : y)
            placeScrollPair(x: nextX, y: nextY, tsMs: again, now: now, actions: &actions)
            return
        }
        wheelX = x
        wheelY = y
        lastScrollMs = tsMs
        appendScrollPair(phase: 1, tsMs: tsMs, actions: &actions)
        actions.append(.hidTouchFrame(tsMs: tsMs))
    }

    /// How fast the fingers go together, in points a second: a pinch goes nowhere.
    private func noteSpeed(distance: CGFloat, at time: TimeInterval) {
        let dt = time - lastMoveTime
        lastMoveTime = time
        guard dt > 0.001, dt < 0.1 else {
            if dt >= 0.1 { glideSpeed = 0 }
            return
        }
        glideSpeed = 0.5 * glideSpeed + 0.5 * Double(distance) / dt
    }

    /// iPadOS sends nothing while a finger rests. A finger that rested before it lifted says so to macOS, which
    /// would otherwise go by the last move it saw and let the content fly. True if it rested.
    private func restBeforeLift(tsMs: UInt32, actions: inout [SillTouchAction]) -> Bool {
        let still = Int32(bitPattern: tsMs &- Self.ms(lastMoveTime))
        guard still > 60 else { return false }
        actions.append(.hidTouchFrame(tsMs: tsMs &- 24))
        actions.append(.hidTouchFrame(tsMs: tsMs &- 12))
        return true
    }

    /// About how long macOS lets the content glide on after a lift at this speed, on the short side: until then a
    /// touch stops it and does not click.
    private func startGlide(now: TimeInterval) {
        guard glideSpeed > 120 else { return }
        glideUntil = now + min(1.5, 0.35 * log(glideSpeed / 40))
    }
}
