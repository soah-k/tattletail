import AppKit
import Carbon
import CoreGraphics
import Foundation

enum CaptureError: LocalizedError {
    case tapCreationFailed

    var errorDescription: String? {
        switch self {
        case .tapCreationFailed:
            return "Couldn't start capturing input. Make sure Input Monitoring and Accessibility are granted."
        }
    }
}

/// Keeps mouse presses and releases paired when some are left out of a recording
/// because they hit Tattletail's own UI. A lone press would hold the button down
/// on replay.
struct ButtonPairs {
    private var recorded: Set<Int> = []   // press recorded, release still to come
    private var dropped: Set<Int> = []    // press left out, release still to come

    mutating func admits(down: Bool, button: Int, ownUI: Bool) -> Bool {
        if down {
            if ownUI { dropped.insert(button); return false }
            dropped.remove(button)
            recorded.insert(button)
            return true
        }
        if dropped.remove(button) != nil { return false }
        return recorded.remove(button) != nil || !ownUI
    }

    /// The recorded press was removed after the fact.
    mutating func retract(button: Int) {
        if recorded.remove(button) != nil { dropped.insert(button) }
    }
}

/// Thread-safe accumulator that translates raw `CGEvent`s into `RecordedEvent`s.
/// All mutation happens under `lock`; the tap thread calls `ingest`, the main
/// thread reads `snapshot()` and calls `begin`/`finish`.
private final class CaptureSession: @unchecked Sendable {
    private let lock = NSLock()
    private let tracker: FrontmostAppTracker

    private var events: [RecordedEvent] = []
    private var isActive = false
    private var startNanos: UInt64 = 0
    private var lastEventNanos: UInt64 = 0
    private var lastMoveNanos: UInt64 = 0
    private var lastFrontBundleId: String?
    private var ownBundleId: String?
    /// When on, clicks/scrolls also record a window-relative anchor (resolved
    /// asynchronously so the tap thread never blocks on Accessibility calls).
    private var windowRelative = false
    /// Off-main serial queue for AX window resolution during capture, so it never
    /// floods the main thread. `anchorGroup` lets finish() drain in-flight work.
    private let axQueue = DispatchQueue(label: "com.soahk.Tattletail.captureAX")
    private let anchorGroup = DispatchGroup()
    private var lastScrollAnchorNanos: UInt64 = 0
    /// Coalesce scroll anchoring — the window under the cursor doesn't move during
    /// a scroll gesture, so one resolution per interval is plenty.
    private let minScrollAnchorInterval: TimeInterval = 0.15
    /// When a recording is started by a global hotkey, the user is still holding
    /// the chord's modifiers; suppress those release-flagsChanged events so the
    /// recording doesn't open with phantom modifier noise.
    private var suppressLeadingFlags = false

    /// True while one of Tattletail's own menus is open; nothing is recorded.
    private var ownMenuOpen = false
    private var buttons = ButtonPairs()
    /// The last resolved press. Only touched on `axQueue`.
    private var lastPress: (button: Int, point: CGPoint, anchor: WindowAnchor?)?

    /// Minimum spacing between recorded move samples (bounds file size while
    /// preserving path shape). ~8 ms ≈ 120 samples/second.
    private let minMoveInterval: TimeInterval = 0.008

    init(tracker: FrontmostAppTracker) {
        self.tracker = tracker
    }

    func begin(ownBundleId: String?, suppressLeadingModifierNoise: Bool = false,
               windowRelative: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        events.removeAll(keepingCapacity: true)
        startNanos = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        lastEventNanos = 0
        lastMoveNanos = 0
        lastScrollAnchorNanos = 0
        lastFrontBundleId = nil
        self.ownBundleId = ownBundleId
        suppressLeadingFlags = suppressLeadingModifierNoise
        self.windowRelative = windowRelative
        // `ownMenuOpen` is left alone: the menu may already be open.
        buttons = ButtonPairs()
        axQueue.async { self.lastPress = nil }
        isActive = true
    }

    func finish() -> [RecordedEvent] {
        // Let in-flight anchor resolutions land so the final clicks keep their
        // window anchors — bounded so a hung app can't stall Stop. (The tap is
        // already stopped by the caller, so no new events arrive meanwhile.)
        _ = anchorGroup.wait(timeout: .now() + 0.3)
        lock.lock(); defer { lock.unlock() }
        isActive = false
        return events
    }

    func snapshot() -> (count: Int, duration: TimeInterval) {
        lock.lock(); defer { lock.unlock() }
        return (events.count, events.last?.offset ?? 0)
    }

    /// Everything captured so far, for the crash-recovery autosave.
    func currentEvents() -> [RecordedEvent] {
        lock.lock(); defer { lock.unlock() }
        return events
    }

    // MARK: Keeping Tattletail's own UI out of the recording

    /// One of our menus opened.
    func ownMenuDidOpen() {
        lock.lock(); defer { lock.unlock() }
        ownMenuOpen = true
        guard let mine = ownBundleId, tracker.current.bundleId != mine else { return }
        // Opened from the menu bar icon, which doesn't activate the app — so the
        // click was recorded. Replaying it would open our menu and click in it.
        dropOwnPressLocked { p in
            var display = CGDirectDisplayID(), count: UInt32 = 0
            guard CGGetDisplaysWithPoint(p, 1, &display, &count) == .success, count > 0 else { return false }
            return p.y - CGDisplayBounds(display).minY < 50
        }
    }

    func ownMenuDidClose() {
        lock.lock(); defer { lock.unlock() }
        ownMenuOpen = false
    }

    /// A click landed in one of our windows while another app was still
    /// frontmost, so its press may have been recorded.
    func ownWindowClicked(at point: CGPoint) {
        lock.lock(); defer { lock.unlock() }
        dropOwnPressLocked { hypot($0.x - point.x, $0.y - point.y) < 3 }
    }

    private func dropOwnPressLocked(where isOurs: (CGPoint) -> Bool) {
        guard isActive else { return }
        let elapsed = Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- startNanos) / 1_000_000_000
        guard let i = EventCaptureEngine.ownPressIndex(in: events, elapsed: elapsed, isOurs: isOurs) else { return }
        let button = events[i].button ?? 0
        events.removeSubrange(i...)
        lastEventNanos = events.last.map { startNanos &+ UInt64(max($0.offset, 0) * 1_000_000_000) } ?? 0
        buttons.retract(button: button)
    }

    func ingest(type: CGEventType, event: CGEvent) {
        let now = clock_gettime_nsec_np(CLOCK_UPTIME_RAW)
        lock.lock(); defer { lock.unlock() }
        guard isActive else { return }

        // Don't record the user interacting with Tattletail's own windows.
        let front = tracker.current
        let ownUI = ownMenuOpen || (ownBundleId != nil && front.bundleId == ownBundleId)
        if let (down, button) = Self.buttonChange(type, event) {
            guard buttons.admits(down: down, button: button, ownUI: ownUI) else { return }
        } else if ownUI {
            return
        }

        // Swallow the modifier releases from a start-recording hotkey chord.
        if suppressLeadingFlags {
            if type == .flagsChanged {
                let modifierMask: CGEventFlags = [
                    .maskShift, .maskControl, .maskAlternate, .maskCommand,
                ]
                if event.flags.intersection(modifierMask).isEmpty {
                    suppressLeadingFlags = false   // chord fully released
                }
                return
            }
            suppressLeadingFlags = false   // any real event ends suppression
        }

        let isMove = type == .mouseMoved
            || type == .leftMouseDragged
            || type == .rightMouseDragged
            || type == .otherMouseDragged
        if isMove {
            let dt = Double(now &- lastMoveNanos) / 1_000_000_000
            if dt < minMoveInterval { return }
        }

        guard var built = translate(type: type, event: event) else { return }

        // Insert an activation step whenever focus moved to a different app.
        if !ownUI, let fb = front.bundleId, fb != lastFrontBundleId {
            let ta = makeTimingLocked(now: now)
            events.append(.appActivate(
                bundleId: fb, appPath: front.path, appName: front.name,
                offset: ta.offset, delay: ta.delay))
            lastFrontBundleId = fb
        }

        let t = makeTimingLocked(now: now)
        built.offset = t.offset
        built.delay = t.delay
        events.append(built)
        if isMove { lastMoveNanos = now }

        // Record a window-relative anchor for targeted events (clicks/scroll).
        // Resolve on a background queue — AX calls can be slow — and backfill by
        // id. Scroll anchoring is coalesced so a fast scroll gesture can't flood.
        if windowRelative, Self.isTargeted(type) {
            var shouldAnchor = true
            if type == .scrollWheel {
                let dt = Double(now &- lastScrollAnchorNanos) / 1_000_000_000
                if dt < minScrollAnchorInterval { shouldAnchor = false }
                else { lastScrollAnchorNanos = now }
            }
            if shouldAnchor {
                let id = built.id
                let point = event.location
                let press = Self.buttonChange(type, event)
                let group = anchorGroup
                group.enter()
                axQueue.async { [weak self] in
                    defer { group.leave() }
                    guard let self else { return }
                    self.applyAnchor(self.resolveAnchor(at: point, press: press), to: id)
                }
            }
        }
    }

    /// Runs on `axQueue`. A release that ends a plain click reuses its press's
    /// window: by the time it's looked up, the click may have closed that window,
    /// and the two halves would replay at different places.
    private func resolveAnchor(at point: CGPoint, press: (down: Bool, button: Int)?) -> WindowAnchor? {
        if let press, !press.down, let last = lastPress, last.button == press.button,
           hypot(point.x - last.point.x, point.y - last.point.y) < 4 {
            var anchor = last.anchor
            anchor?.offsetX += point.x - last.point.x
            anchor?.offsetY += point.y - last.point.y
            return anchor
        }
        let anchor = WindowResolver.anchor(at: point)
        if let press, press.down { lastPress = (press.button, point, anchor) }
        return anchor
    }

    private static func buttonChange(_ type: CGEventType, _ event: CGEvent) -> (down: Bool, button: Int)? {
        switch type {
        case .leftMouseDown: return (true, 0)
        case .leftMouseUp: return (false, 0)
        case .rightMouseDown: return (true, 1)
        case .rightMouseUp: return (false, 1)
        case .otherMouseDown: return (true, Int(event.getIntegerValueField(.mouseEventButtonNumber)))
        case .otherMouseUp: return (false, Int(event.getIntegerValueField(.mouseEventButtonNumber)))
        default: return nil
        }
    }

    private static func isTargeted(_ type: CGEventType) -> Bool {
        switch type {
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
             .otherMouseDown, .otherMouseUp, .scrollWheel:
            return true
        default:
            return false
        }
    }

    private func applyAnchor(_ anchor: WindowAnchor?, to id: UUID) {
        guard let anchor else { return }
        lock.lock(); defer { lock.unlock() }
        guard let i = events.firstIndex(where: { $0.id == id }) else { return }
        events[i].windowBundleId = anchor.bundleId
        events[i].windowTitle = anchor.title
        events[i].windowOffsetX = anchor.offsetX
        events[i].windowOffsetY = anchor.offsetY
        events[i].windowWidth = anchor.width
        events[i].windowHeight = anchor.height
    }

    // MARK: - Private

    private func makeTimingLocked(now: UInt64) -> (offset: TimeInterval, delay: TimeInterval) {
        let offset = Double(now &- startNanos) / 1_000_000_000
        let delay = lastEventNanos == 0 ? 0 : Double(now &- lastEventNanos) / 1_000_000_000
        lastEventNanos = now
        return (offset, delay)
    }

    /// Convert a raw event into a `RecordedEvent` with zero timing (filled in by
    /// the caller). Returns nil for types we don't record.
    private func translate(type: CGEventType, event: CGEvent) -> RecordedEvent? {
        let loc = event.location
        switch type {
        case .mouseMoved:
            return .mouseMove(x: loc.x, y: loc.y, button: nil, offset: 0, delay: 0)
        case .leftMouseDragged:
            return .mouseMove(x: loc.x, y: loc.y, button: 0, offset: 0, delay: 0)
        case .rightMouseDragged:
            return .mouseMove(x: loc.x, y: loc.y, button: 1, offset: 0, delay: 0)
        case .otherMouseDragged:
            let n = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            return .mouseMove(x: loc.x, y: loc.y, button: n, offset: 0, delay: 0)

        case .leftMouseDown, .leftMouseUp:
            return .mouseButton(down: type == .leftMouseDown, x: loc.x, y: loc.y, button: 0,
                                clickCount: Int(event.getIntegerValueField(.mouseEventClickState)),
                                offset: 0, delay: 0)
        case .rightMouseDown, .rightMouseUp:
            return .mouseButton(down: type == .rightMouseDown, x: loc.x, y: loc.y, button: 1,
                                clickCount: Int(event.getIntegerValueField(.mouseEventClickState)),
                                offset: 0, delay: 0)
        case .otherMouseDown, .otherMouseUp:
            let n = Int(event.getIntegerValueField(.mouseEventButtonNumber))
            return .mouseButton(down: type == .otherMouseDown, x: loc.x, y: loc.y, button: n,
                                clickCount: Int(event.getIntegerValueField(.mouseEventClickState)),
                                offset: 0, delay: 0)

        case .scrollWheel:
            let continuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            return .scroll(
                lineX: event.getDoubleValueField(.scrollWheelEventDeltaAxis2),
                lineY: event.getDoubleValueField(.scrollWheelEventDeltaAxis1),
                pixelX: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis2),
                pixelY: event.getDoubleValueField(.scrollWheelEventPointDeltaAxis1),
                continuous: continuous, x: loc.x, y: loc.y, offset: 0, delay: 0)

        case .keyDown, .keyUp:
            let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            return .key(down: type == .keyDown, keyCode: code, flags: event.flags.rawValue,
                        isRepeat: isRepeat, characters: Self.characters(from: event),
                        offset: 0, delay: 0)

        case .flagsChanged:
            let code = Int(event.getIntegerValueField(.keyboardEventKeycode))
            return .flagsChanged(keyCode: code, flags: event.flags.rawValue, offset: 0, delay: 0)

        default:
            return nil
        }
    }

    private static func characters(from event: CGEvent) -> String? {
        var length = 0
        var buffer = [UniChar](repeating: 0, count: 8)
        event.keyboardGetUnicodeString(maxStringLength: 8, actualStringLength: &length, unicodeString: &buffer)
        guard length > 0 else { return nil }
        let s = String(utf16CodeUnits: buffer, count: length)
        // Ignore control characters that would render as noise in the UI.
        return s.unicodeScalars.allSatisfy { $0.value >= 32 } ? s : nil
    }
}

/// Owns the event tap and exposes observable recording state to the UI.
@MainActor
final class EventCaptureEngine: ObservableObject {
    @Published private(set) var isRecording = false
    @Published private(set) var liveEventCount = 0
    @Published private(set) var liveDuration: TimeInterval = 0
    /// True while macOS secure input mode is active (keystrokes can't be captured).
    @Published private(set) var secureInputActive = false
    /// Mirror of the user setting; when on, recordings capture window-relative
    /// anchors for clicks/scrolls.
    var windowRelativeEnabled = false

    private let tracker = FrontmostAppTracker()
    private lazy var session = CaptureSession(tracker: tracker)
    private var tap: EventTap?
    private var uiTimer: Timer?
    private var ownClickMonitor: Any?

    /// A snapshot of the recording in progress, for the crash-recovery autosave.
    var eventsSoFar: [RecordedEvent] { session.currentEvents() }

    /// Lives as long as the app. Tells the session when the user is using
    /// Tattletail itself, so stopping a recording from our menu or window never
    /// ends up in the recording. Menus are watched all the time because one can
    /// already be open when recording starts.
    init() {
        let session = self.session
        for (name, opened) in [(NSMenu.didBeginTrackingNotification, true), (NSMenu.didEndTrackingNotification, false)] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in
                if opened { session.ownMenuDidOpen() } else { session.ownMenuDidClose() }
            }
        }
    }

    /// - Parameter viaHotkey: when true, the leading modifier-release noise from
    ///   the start-recording chord is suppressed so it never enters the timeline.
    func startRecording(viaHotkey: Bool = false) throws {
        guard !isRecording else { return }
        session.begin(ownBundleId: Bundle.main.bundleIdentifier,
                      suppressLeadingModifierNoise: viaHotkey,
                      windowRelative: windowRelativeEnabled)
        tracker.start()

        let session = self.session
        let tap = EventTap(eventMask: Self.recordingEventMask()) { type, event in
            session.ingest(type: type, event: event)
        }
        guard tap.start() else {
            tracker.stop()
            throw CaptureError.tapCreationFailed
        }
        self.tap = tap
        watchOwnClicks()
        isRecording = true
        liveEventCount = 0
        liveDuration = 0
        startUITimer()
    }

    /// Stops recording and returns the captured timeline.
    ///
    /// - Parameter strippingChordKeyCode: when the stop was triggered by a
    ///   global hotkey, pass its key code so the chord's keystrokes (the key
    ///   press plus the modifier flag changes leading into it) are removed
    ///   from the tail of the timeline — the stop gesture itself must never
    ///   be part of the recording.
    @discardableResult
    func stopRecording(strippingChordKeyCode: Int? = nil) -> [RecordedEvent] {
        guard isRecording else { return [] }
        tap?.stop()
        tap = nil
        tracker.stop()
        if let ownClickMonitor { NSEvent.removeMonitor(ownClickMonitor) }
        ownClickMonitor = nil
        var events = session.finish()
        if let chordKey = strippingChordKeyCode {
            events = Self.strippingTrailingChord(from: events, keyCode: chordKey)
        }
        isRecording = false
        stopUITimer()
        liveEventCount = events.count
        liveDuration = events.last?.offset ?? 0
        return events
    }

    /// Index of the press to cut from: the latest one, and only if it just
    /// happened and is where our UI was clicked — never an earlier, genuine click.
    nonisolated static func ownPressIndex(in events: [RecordedEvent], elapsed: TimeInterval,
                              isOurs: (CGPoint) -> Bool) -> Int? {
        guard let i = events.lastIndex(where: { $0.kind == .mouseDown }),
              elapsed - events[i].offset < 0.5,
              let x = events[i].x, let y = events[i].y, isOurs(CGPoint(x: x, y: y)) else { return nil }
        return i
    }

    /// Removes the trailing hotkey chord from a timeline: walking back from the
    /// end, drops key events matching `keyCode` and the `flagsChanged` events
    /// that pressed its modifiers, stopping at the first unrelated event.
    /// Bounded so a long genuine run of modifier changes can't be eaten.
    nonisolated static func strippingTrailingChord(
        from events: [RecordedEvent], keyCode: Int, limit: Int = 8
    ) -> [RecordedEvent] {
        var result = events
        var removed = 0
        while removed < limit, let last = result.last {
            switch last.kind {
            case .keyDown, .keyUp:
                guard last.keyCode == keyCode else { return result }
            case .flagsChanged:
                break
            default:
                return result
            }
            result.removeLast()
            removed += 1
        }
        return result
    }

    private func watchOwnClicks() {
        let session = self.session
        ownClickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { event in
            if let point = event.cgEvent?.location { session.ownWindowClicked(at: point) }
            return event
        }
    }

    // MARK: - UI polling

    private func startUITimer() {
        uiTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let snap = self.session.snapshot()
                self.liveEventCount = snap.count
                self.liveDuration = snap.duration
                self.secureInputActive = IsSecureEventInputEnabled()
            }
        }
    }

    private func stopUITimer() {
        uiTimer?.invalidate()
        uiTimer = nil
        secureInputActive = false
    }

    // MARK: - Mask

    private static func recordingEventMask() -> CGEventMask {
        let types: [CGEventType] = [
            .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
            .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
            .otherMouseDown, .otherMouseUp, .scrollWheel,
            .keyDown, .keyUp, .flagsChanged,
        ]
        var mask: CGEventMask = 0
        for t in types { mask |= (CGEventMask(1) << CGEventMask(t.rawValue)) }
        return mask
    }
}
