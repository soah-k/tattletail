import AppKit
import ApplicationServices

/// Where a click landed relative to a window, so a replay can re-aim it at the
/// window's CURRENT position/size instead of a fixed desktop point.
/// Coordinates are CGEvent/AX global space (top-left origin), so no conversion is
/// needed between capture, AX, and playback.
struct WindowAnchor: Sendable, Equatable {
    var bundleId: String?
    var title: String?
    var offsetX: Double   // click.x - window.origin.x
    var offsetY: Double   // click.y - window.origin.y
    var width: Double     // window size at capture (for validation/fallback)
    var height: Double
}

/// Resolves the on-screen window under a point (at capture) and re-resolves that
/// window's current frame (at replay), using the Accessibility API. Requires the
/// Accessibility grant the app already has — no Screen Recording permission.
///
/// AX messaging is synchronous IPC and thread-safe, so these run OFF the main
/// thread (a dedicated capture queue; the playback thread directly) — the main
/// run loop must stay free so the panic hotkey and abort always fire instantly.
/// A short messaging timeout keeps an unresponsive target app from hanging us.
///
/// NEVER let a query reach Tattletail's own process: AX short-circuits those into
/// direct AppKit calls on the calling thread, and AppKit off-main crashes the app
/// (and loses the recording in progress). That is why `anchor(at:)` asks specific
/// other apps instead of using a system-wide hit test.
enum WindowResolver {
    /// Cap every AX call in this process. It has to be set on the system-wide
    /// element: a timeout set on one element isn't inherited by the windows and
    /// elements it returns, which would fall back to a much longer default and
    /// hold up panic-stop behind a hung app. This only stores a value — it never
    /// queries the system-wide element.
    private static func capTimeout() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.4)
    }

    /// Things that belong to no window. A click on one must stay absolute.
    private static let windowlessRoles: Set<String> = [
        "AXDockItem", "AXMenu", "AXMenuItem", "AXMenuBar", "AXMenuBarItem",
    ]

    /// The window under `point` (top-left global coords), as a relative anchor.
    static func anchor(at point: CGPoint) -> WindowAnchor? {
        capTimeout()
        for owner in windowOwners(at: point) {
            if owner.pid == getpid() { return nil }   // our own UI — see the type's note

            let app = AXUIElementCreateApplication(owner.pid)
            var elementRef: AXUIElement?
            if AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &elementRef) == .success,
               let element = elementRef {
                if pid(of: element) == getpid() { return nil }
                if let window = windowElement(for: element), let frame = frame(of: window) {
                    return WindowAnchor(
                        bundleId: bundleId(of: window),
                        title: stringValue(window, kAXTitleAttribute),
                        offsetX: point.x - frame.origin.x,
                        offsetY: point.y - frame.origin.y,
                        width: frame.width,
                        height: frame.height
                    )
                }
                if let role = stringValue(element, kAXRoleAttribute), windowlessRoles.contains(role) { return nil }
            }
            // A normal window that can't be resolved is still what was clicked, so
            // don't anchor to whatever sits behind it. Overlays (the Dock's
            // full-screen layer, HUDs) fall through to the next window down.
            if owner.layer == 0 { return nil }
        }
        return nil
    }

    /// Apps with an on-screen window under `point`, front to back.
    private static func windowOwners(at point: CGPoint) -> [(pid: pid_t, layer: Int)] {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[CFString: Any]] ?? []
        var owners: [(pid: pid_t, layer: Int)] = []
        for info in windows {
            guard let pid = info[kCGWindowOwnerPID] as? pid_t,
                  let layer = info[kCGWindowLayer] as? Int,
                  let bounds = (info[kCGWindowBounds] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }),
                  bounds.contains(point), (info[kCGWindowAlpha] as? Double ?? 1) > 0 else { continue }
            // Our click-through activity glow is never what was clicked.
            if pid == getpid(), layer == Int(CGWindowLevelForKey(.screenSaverWindow)) { continue }
            // The menu bar: clicks there belong to no window, even when an
            // auto-hidden bar is drawn over one.
            if layer == Int(CGWindowLevelForKey(.mainMenuWindow)) { break }
            // The window server's own windows have no app to ask.
            guard NSRunningApplication(processIdentifier: pid) != nil else { continue }
            owners.append((pid, layer))
        }
        return owners
    }

    /// The current frame of the window matching `bundleId`/`title`, for replay.
    static func currentFrame(bundleId: String?, title: String?) -> CGRect? {
        guard let bundleId, bundleId != Bundle.main.bundleIdentifier,   // see the type's note
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first,
              app.processIdentifier > 0 else { return nil }

        capTimeout()
        let axApp = AXUIElementCreateApplication(app.processIdentifier)

        var windowsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &windowsRef) == .success,
              let windows = windowsRef as? [AXUIElement], !windows.isEmpty else { return nil }

        // Prefer an exact title match; then the app's main window; else the first.
        if let title, !title.isEmpty,
           let match = windows.first(where: { stringValue($0, kAXTitleAttribute) == title }),
           let f = frame(of: match) {
            return f
        }
        if let main = elementValue(axApp, kAXMainWindowAttribute), let f = frame(of: main) {
            return f
        }
        return frame(of: windows[0])
    }

    // MARK: - AX helpers

    private static func windowElement(for element: AXUIElement) -> AXUIElement? {
        // Most elements expose their containing window directly; otherwise walk
        // up the parent chain until we reach a window-role element.
        if let win = elementValue(element, "AXWindow") { return win }
        var current: AXUIElement? = element
        var hops = 0
        while let el = current, hops < 25 {
            if stringValue(el, kAXRoleAttribute) == (kAXWindowRole as String) { return el }
            current = elementValue(el, kAXParentAttribute)
            hops += 1
        }
        return nil
    }

    private static func frame(of window: AXUIElement) -> CGRect? {
        guard let posRaw = rawValue(window, kAXPositionAttribute), CFGetTypeID(posRaw) == AXValueGetTypeID(),
              let sizeRaw = rawValue(window, kAXSizeAttribute), CFGetTypeID(sizeRaw) == AXValueGetTypeID()
        else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posRaw as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeRaw as! AXValue, .cgSize, &size),
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: point, size: size)
    }

    private static func bundleId(of window: AXUIElement) -> String? {
        pid(of: window).flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
    }

    private static func pid(of element: AXUIElement) -> pid_t? {
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid > 0 else { return nil }
        return pid
    }

    private static func stringValue(_ element: AXUIElement, _ attribute: String) -> String? {
        rawValue(element, attribute) as? String
    }

    private static func elementValue(_ element: AXUIElement, _ attribute: String) -> AXUIElement? {
        guard let value = rawValue(element, attribute),
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func rawValue(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value
    }
}
