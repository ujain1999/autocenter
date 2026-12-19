import AppKit

enum MenuBarIconState: Equatable {
    case active
    case paused
    case needsPermission
}

enum MenuBarIconRenderer {
    @MainActor private static var cachedActive: NSImage?
    @MainActor private static var cachedPaused: NSImage?
    @MainActor private static var cachedNeedsPermission: NSImage?

    /// Returns a cached crisp 18×18pt macOS menu bar template icon representing a centered window inside a screen.
    @MainActor
    static func image(for state: MenuBarIconState) -> NSImage {
        switch state {
        case .active:
            if let cached = cachedActive { return cached }
            let rendered = renderImage(for: .active)
            cachedActive = rendered
            return rendered
        case .paused:
            if let cached = cachedPaused { return cached }
            let rendered = renderImage(for: .paused)
            cachedPaused = rendered
            return rendered
        case .needsPermission:
            if let cached = cachedNeedsPermission { return cached }
            let rendered = renderImage(for: .needsPermission)
            cachedNeedsPermission = rendered
            return rendered
        }
    }

    @MainActor
    private static func renderImage(for state: MenuBarIconState) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let image = NSImage(size: size, flipped: false) { _ in
            NSColor.labelColor.setStroke()
            NSColor.labelColor.setFill()

            let alpha: CGFloat = (state == .paused) ? 0.45 : 1.0
            let strokeColor = NSColor.black.withAlphaComponent(alpha)
            let fillColor = NSColor.black.withAlphaComponent(alpha)

            // Outer screen bezel
            let outerRect = NSRect(x: 1.5, y: 2.5, width: 15.0, height: 13.0)
            let outerPath = NSBezierPath(roundedRect: outerRect, xRadius: 2.6, yRadius: 2.6)
            outerPath.lineWidth = 1.35
            strokeColor.setStroke()
            outerPath.stroke()

            // Centered inner window
            let innerRect = NSRect(x: 5.25, y: 5.5, width: 7.5, height: 7.0)
            let innerPath = NSBezierPath(roundedRect: innerRect, xRadius: 1.3, yRadius: 1.3)
            fillColor.setFill()
            innerPath.fill()

            // Subtle alignment ticks pointing to center from outer frame
            let tickPath = NSBezierPath()
            tickPath.lineWidth = 1.1
            // Left tick
            tickPath.move(to: NSPoint(x: 1.8, y: 9.0))
            tickPath.line(to: NSPoint(x: 3.6, y: 9.0))
            // Right tick
            tickPath.move(to: NSPoint(x: 14.4, y: 9.0))
            tickPath.line(to: NSPoint(x: 16.2, y: 9.0))
            strokeColor.setStroke()
            tickPath.stroke()

            switch state {
            case .active:
                break
            case .paused:
                let slash = NSBezierPath()
                slash.lineWidth = 1.5
                slash.lineCapStyle = .round
                slash.move(to: NSPoint(x: 3.0, y: 3.0))
                slash.line(to: NSPoint(x: 15.0, y: 15.0))
                NSColor.black.withAlphaComponent(0.95).setStroke()
                slash.stroke()
            case .needsPermission:
                // Crisp exclamation badge dot at top-right
                let badgeRect = NSRect(x: 12.2, y: 11.8, width: 4.8, height: 4.8)
                let badge = NSBezierPath(ovalIn: badgeRect)
                NSColor.black.setFill()
                badge.fill()
            }

            return true
        }
        image.isTemplate = true
        return image
    }
}
