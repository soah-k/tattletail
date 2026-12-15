import AppKit

/// A static glow along every screen's edges that signals Tattletail is actively
/// recording (amber) or replaying (red) — visible from any app or Space so you
/// always know it's running, even when the main window is hidden.
///
/// Each screen edge gets its own thin borderless, non-activating, click-through
/// `NSPanel` that floats above other apps on all Spaces. It never becomes key and
/// ignores mouse events — so it can't steal focus, block your input, or interfere
/// with capture or synthesized replay events.
///
/// Keep it four thin, unanimated strips: one transparent full-screen panel makes
/// the window server re-blend the whole display whenever anything beneath it
/// changes, and blurring/animating it used ~60% of the GPU for the entire
/// recording. The strips cost effectively nothing.
@MainActor
final class GlowOverlayController {
    enum Kind: Equatable {
        case recording   // amber
        case replaying   // red

        /// Vivid, saturated glow colors (brighter than the muted UI accents) so
        /// the activity indicator is unmistakable on any screen content.
        var color: NSColor {
            switch self {
            case .recording: return NSColor(srgbRed: 1.0, green: 0.74, blue: 0.10, alpha: 1)   // bright amber-yellow
            case .replaying: return NSColor(srgbRed: 0.97, green: 0.20, blue: 0.16, alpha: 1)  // bright red
            }
        }
    }

    private var panels: [NSPanel] = []
    private var current: Kind?
    private var screenObserver: NSObjectProtocol?

    /// Show the glow for `kind`, or hide it when `kind` is nil.
    func setState(_ kind: Kind?) {
        guard kind != current else { return }
        current = kind
        rebuild()
    }

    private func rebuild() {
        tearDownPanels()
        guard let kind = current else {
            stopObservingScreens()
            return
        }
        for screen in NSScreen.screens {
            for edge in [NSRectEdge.minX, .maxX, .minY, .maxY] {
                panels.append(makePanel(for: screen, edge: edge, color: kind.color))
            }
        }
        observeScreens()
    }

    private static let glowDepth: CGFloat = 56

    private func makePanel(for screen: NSScreen, edge: NSRectEdge, color: NSColor) -> NSPanel {
        // Strips overlap at the corners so the two glows blend there.
        let frame = screen.frame.divided(atDistance: Self.glowDepth, from: CGRectEdge(rectEdge: edge)).slice
        let panel = NSPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .screenSaver                     // above normal windows
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true                // click-through — never blocks input
        panel.collectionBehavior = [.canJoinAllSpaces, .stationary,
                                    .fullScreenAuxiliary, .ignoresCycle]
        panel.isReleasedWhenClosed = false

        let view = NSView(frame: CGRect(origin: .zero, size: frame.size))
        view.wantsLayer = true
        view.layer?.addSublayer(Self.glowLayer(bounds: view.bounds, edge: edge, color: color))
        // Dark hairline, then a crisp opaque line at the very edge, so the signal
        // stays distinct even over same-colored screen content.
        for (width, lineColor) in [(5, NSColor.black.withAlphaComponent(0.35)), (3, color)] as [(CGFloat, NSColor)] {
            let line = CALayer()
            line.frame = view.bounds.divided(atDistance: width, from: CGRectEdge(rectEdge: edge)).slice
            line.backgroundColor = lineColor.cgColor
            view.layer?.addSublayer(line)
        }
        panel.contentView = view
        panel.setFrame(frame, display: true)
        panel.orderFrontRegardless()                   // show without activating
        return panel
    }

    /// Fades from the screen edge inward.
    private static func glowLayer(bounds: CGRect, edge: NSRectEdge, color: NSColor) -> CALayer {
        let outer: CGPoint
        switch edge {
        case .minX: outer = CGPoint(x: 0, y: 0.5)
        case .maxX: outer = CGPoint(x: 1, y: 0.5)
        case .minY: outer = CGPoint(x: 0.5, y: 0)
        default: outer = CGPoint(x: 0.5, y: 1)
        }
        let layer = CAGradientLayer()
        layer.frame = bounds
        layer.startPoint = outer
        layer.endPoint = CGPoint(x: 1 - outer.x, y: 1 - outer.y)
        layer.colors = [0.95, 0.85, 0.35, 0.1, 0].map { color.withAlphaComponent($0).cgColor }
        layer.locations = [0, 0.15, 0.4, 0.7, 1]
        return layer
    }

    private func tearDownPanels() {
        for panel in panels {
            panel.orderOut(nil)
            panel.contentView = nil
        }
        panels.removeAll()
    }

    private func observeScreens() {
        guard screenObserver == nil else { return }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.rebuild() }
        }
    }

    private func stopObservingScreens() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        screenObserver = nil
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }
}
