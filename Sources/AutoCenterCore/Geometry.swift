import CoreGraphics
import Foundation

public enum TargetScreenMode: String, Codable, CaseIterable, Sendable {
    case windowScreen = "windowScreen"
    case mouseScreen = "mouseScreen"
    case activeScreen = "activeScreen"

    public var displayName: String {
        switch self {
        case .windowScreen:
            return "Same Display as Window"
        case .mouseScreen:
            return "Display with Mouse Pointer"
        case .activeScreen:
            return "Active Display"
        }
    }

    public var detailDescription: String {
        switch self {
        case .windowScreen:
            return "Centers new windows on whichever display they open on."
        case .mouseScreen:
            return "Moves and centers new windows on the display where your pointer is."
        case .activeScreen:
            return "Centers new windows on the currently active display."
        }
    }
}

public struct AppKitScreenDescriptor: Equatable, Sendable {
    public let id: UInt32
    public let name: String
    public let frame: CGRect
    public let visibleFrame: CGRect

    public init(id: UInt32, name: String, frame: CGRect, visibleFrame: CGRect) {
        self.id = id
        self.name = name
        self.frame = frame
        self.visibleFrame = visibleFrame
    }
}

public struct ScreenInfo: Equatable, Sendable {
    public let id: UInt32
    public let name: String
    /// Full screen frame in Quartz / Accessibility top-left coordinate space.
    public let axFrame: CGRect
    /// Usable screen frame (excluding menu bar, notch, Dock) in Quartz / AX top-left coordinate space.
    public let axVisibleFrame: CGRect
    public let isPrimary: Bool

    public init(
        id: UInt32,
        name: String,
        axFrame: CGRect,
        axVisibleFrame: CGRect,
        isPrimary: Bool
    ) {
        self.id = id
        self.name = name
        self.axFrame = axFrame
        self.axVisibleFrame = axVisibleFrame
        self.isPrimary = isPrimary
    }
}

public struct ScreenLayoutSnapshot: Equatable, Sendable {
    public let screens: [ScreenInfo]
    public let activeScreenID: UInt32?
    private let primaryScreenIndex: Int?
    private let activeScreenIndex: Int?

    public init(screens: [ScreenInfo], activeScreenID: UInt32? = nil) {
        self.screens = screens
        self.activeScreenID = activeScreenID

        var primaryIdx: Int?
        var activeIdx: Int?
        for i in 0..<screens.count {
            let s = screens[i]
            if primaryIdx == nil && s.isPrimary {
                primaryIdx = i
            }
            if activeIdx == nil, let activeID = activeScreenID, s.id == activeID {
                activeIdx = i
            }
        }
        self.primaryScreenIndex = primaryIdx ?? (screens.isEmpty ? nil : 0)
        self.activeScreenIndex = activeIdx
    }

    public static func == (lhs: ScreenLayoutSnapshot, rhs: ScreenLayoutSnapshot) -> Bool {
        lhs.activeScreenID == rhs.activeScreenID && lhs.screens == rhs.screens
    }

    public static let empty = ScreenLayoutSnapshot(screens: [], activeScreenID: nil)

    @inline(__always)
    public var primaryScreen: ScreenInfo? {
        guard let idx = primaryScreenIndex else { return nil }
        return screens[idx]
    }

    @inline(__always)
    public var activeScreen: ScreenInfo? {
        guard let idx = activeScreenIndex else { return nil }
        return screens[idx]
    }

    @inline(__always)
    public func screen(withID id: UInt32) -> ScreenInfo? {
        for i in 0..<screens.count {
            if screens[i].id == id {
                return screens[i]
            }
        }
        return nil
    }

    /// Converts AppKit bottom-left screen frames into Quartz / AX top-left coordinates.
    public static func fromAppKit(
        _ descriptors: [AppKitScreenDescriptor],
        activeScreenID: UInt32? = nil
    ) -> ScreenLayoutSnapshot {
        var validDescriptors: [AppKitScreenDescriptor] = []
        validDescriptors.reserveCapacity(descriptors.count)
        var primaryIndex = 0
        var foundPrimary = false

        for descriptor in descriptors {
            if descriptor.frame.width > 1 && descriptor.frame.height > 1 {
                if !foundPrimary && abs(descriptor.frame.origin.x) < 0.5 && abs(descriptor.frame.origin.y) < 0.5 {
                    primaryIndex = validDescriptors.count
                    foundPrimary = true
                }
                validDescriptors.append(descriptor)
            }
        }
        guard !validDescriptors.isEmpty else { return .empty }

        let primaryMaxY = validDescriptors[primaryIndex].frame.origin.y + validDescriptors[primaryIndex].frame.size.height

        var converted: [ScreenInfo] = []
        converted.reserveCapacity(validDescriptors.count)
        for index in 0..<validDescriptors.count {
            let descriptor = validDescriptors[index]
            let axFrame = convertAppKitRectToAX(descriptor.frame, primaryMaxY: primaryMaxY)
            let axVisible = convertAppKitRectToAX(descriptor.visibleFrame, primaryMaxY: primaryMaxY)
            // Ensure visibleFrame is never empty or outside full frame due to weird display transitions.
            let safeVisible = (axVisible.size.width > 1 && axVisible.size.height > 1) ? axVisible : axFrame
            converted.append(ScreenInfo(
                id: descriptor.id,
                name: descriptor.name,
                axFrame: axFrame,
                axVisibleFrame: safeVisible,
                isPrimary: index == primaryIndex
            ))
        }

        return ScreenLayoutSnapshot(screens: converted, activeScreenID: activeScreenID)
    }

    @inlinable
    public static func convertAppKitRectToAX(_ rect: CGRect, primaryMaxY: CGFloat) -> CGRect {
        CGRect(
            x: rect.origin.x,
            y: primaryMaxY - (rect.origin.y + rect.size.height),
            width: rect.size.width,
            height: rect.size.height
        )
    }

    /// Selects the screen containing `point` (in AX coordinates), falling back to the closest screen
    /// to handle exact boundary pixels (e.g. cursor at `maxX` or `maxY`).
    public func screen(atAXPoint point: CGPoint, maxDistance: CGFloat = 2000) -> ScreenInfo? {
        let count = screens.count
        guard count > 0 else { return nil }

        let px = point.x
        let py = point.y
        let maxD2 = maxDistance * maxDistance
        var bestIndex = -1
        var bestD2 = CGFloat.infinity

        for i in 0..<count {
            let f = screens[i].axFrame
            let minX = f.origin.x
            let minY = f.origin.y
            let maxX = minX + f.size.width
            let maxY = minY + f.size.height

            // Exact CGRect.contains half-open check [minX, maxX) x [minY, maxY) without external C call.
            if f.size.width > 0 && f.size.height > 0 && px >= minX && px < maxX && py >= minY && py < maxY {
                return screens[i]
            }

            let clampedX = px < minX ? minX : (px > maxX ? maxX : px)
            let clampedY = py < minY ? minY : (py > maxY ? maxY : py)
            let dx = px - clampedX
            let dy = py - clampedY
            let d2 = dx * dx + dy * dy
            if d2 < bestD2 {
                bestD2 = d2
                bestIndex = i
            }
        }

        if bestIndex >= 0 && bestD2 <= maxD2 {
            return screens[bestIndex]
        }
        return nil
    }

    /// Selects the screen that best owns `windowFrame` (in AX coordinates).
    public func screen(forWindowFrame windowFrame: CGRect) -> ScreenInfo? {
        let count = screens.count
        guard count > 0 else { return nil }

        let wMinX: CGFloat
        let wMaxX: CGFloat
        if windowFrame.size.width >= 0 {
            wMinX = windowFrame.origin.x
            wMaxX = wMinX + windowFrame.size.width
        } else {
            wMaxX = windowFrame.origin.x
            wMinX = wMaxX + windowFrame.size.width
        }

        let wMinY: CGFloat
        let wMaxY: CGFloat
        if windowFrame.size.height >= 0 {
            wMinY = windowFrame.origin.y
            wMaxY = wMinY + windowFrame.size.height
        } else {
            wMaxY = windowFrame.origin.y
            wMinY = wMaxY + windowFrame.size.height
        }

        // 1. Largest positive intersection area wins (pure inline AABB math, zero CGRectIntersection C calls).
        var bestIndex = -1
        var bestArea: CGFloat = 0

        for i in 0..<count {
            let f = screens[i].axFrame
            let sMinX = f.origin.x
            let sMaxX = sMinX + f.size.width
            let oMinX = wMinX > sMinX ? wMinX : sMinX
            let oMaxX = wMaxX < sMaxX ? wMaxX : sMaxX
            if oMaxX > oMinX {
                let sMinY = f.origin.y
                let sMaxY = sMinY + f.size.height
                let oMinY = wMinY > sMinY ? wMinY : sMinY
                let oMaxY = wMaxY < sMaxY ? wMaxY : sMaxY
                if oMaxY > oMinY {
                    let area = (oMaxX - oMinX) * (oMaxY - oMinY)
                    if area > bestArea {
                        bestArea = area
                        bestIndex = i
                    }
                }
            }
        }

        if bestIndex >= 0 {
            return screens[bestIndex]
        }

        // 2. Fallback to screen containing or reasonably close to window center.
        let center = CGPoint(x: (wMinX + wMaxX) * 0.5, y: (wMinY + wMaxY) * 0.5)
        return screen(atAXPoint: center, maxDistance: 2000)
    }

    public func targetScreen(
        for windowFrame: CGRect,
        mouseLocationAX: CGPoint?,
        mode: TargetScreenMode
    ) -> ScreenInfo? {
        guard !screens.isEmpty else { return nil }

        switch mode {
        case .windowScreen:
            if let windowScreen = screen(forWindowFrame: windowFrame) {
                return windowScreen
            }
            if let mouse = mouseLocationAX, let mouseScreen = screen(atAXPoint: mouse) {
                return mouseScreen
            }
            return activeScreen ?? primaryScreen

        case .mouseScreen:
            if let mouse = mouseLocationAX, let mouseScreen = screen(atAXPoint: mouse) {
                return mouseScreen
            }
            return activeScreen ?? screen(forWindowFrame: windowFrame) ?? primaryScreen

        case .activeScreen:
            if let active = activeScreen {
                return active
            }
            if let windowScreen = screen(forWindowFrame: windowFrame) {
                return windowScreen
            }
            if let mouse = mouseLocationAX, let mouseScreen = screen(atAXPoint: mouse) {
                return mouseScreen
            }
            return primaryScreen
        }
    }

    /// Resolves both target screen and (if already computed) the window's current screen,
    /// fetching mouse location lazily ONLY when needed by the mode or fallback path.
    @inline(__always)
    internal func resolveTargetScreen(
        for windowFrame: CGRect,
        mode: TargetScreenMode,
        mouseLocationProvider: () -> CGPoint?
    ) -> (target: ScreenInfo?, windowScreenID: UInt32?, computedWindowScreen: Bool) {
        guard !screens.isEmpty else { return (nil, nil, true) }

        switch mode {
        case .windowScreen:
            if let windowScreen = screen(forWindowFrame: windowFrame) {
                return (windowScreen, windowScreen.id, true)
            }
            if let mouse = mouseLocationProvider(), let mouseScreen = screen(atAXPoint: mouse) {
                return (mouseScreen, nil, true)
            }
            return (activeScreen ?? primaryScreen, nil, true)

        case .mouseScreen:
            if let mouse = mouseLocationProvider(), let mouseScreen = screen(atAXPoint: mouse) {
                return (mouseScreen, nil, false)
            }
            if let active = activeScreen {
                return (active, nil, false)
            }
            if let windowScreen = screen(forWindowFrame: windowFrame) {
                return (windowScreen, windowScreen.id, true)
            }
            return (primaryScreen, nil, true)

        case .activeScreen:
            if let active = activeScreen {
                return (active, nil, false)
            }
            if let windowScreen = screen(forWindowFrame: windowFrame) {
                return (windowScreen, windowScreen.id, true)
            }
            if let mouse = mouseLocationProvider(), let mouseScreen = screen(atAXPoint: mouse) {
                return (mouseScreen, nil, true)
            }
            return (primaryScreen, nil, true)
        }
    }
}

public enum CenteringCalculator {
    /// Default pixel tolerance below which a window is already considered centered.
    public static let defaultTolerance: CGFloat = 2.0

    /// Default coverage threshold above which a window is considered maximized / full-area.
    public static let defaultMaximizedThreshold: CGFloat = 0.96

    /// Computes the exact centered top-left AX origin for a window inside `visibleFrame`.
    /// Clamps so the window's top-left corner never moves under the menu bar or off the left dock.
    @inlinable
    public static func centeredOrigin(
        forWindowSize size: CGSize,
        inVisibleFrame visibleFrame: CGRect
    ) -> CGPoint {
        let minX = visibleFrame.origin.x
        let minY = visibleFrame.origin.y
        let vWidth = visibleFrame.size.width
        let vHeight = visibleFrame.size.height

        let clampedX: CGFloat
        if size.width >= vWidth {
            clampedX = minX
        } else {
            let rawX = minX + ((vWidth - size.width) * 0.5).rounded()
            let maxX = minX + vWidth - size.width
            clampedX = rawX < minX ? minX : (rawX > maxX ? maxX : rawX)
        }

        let clampedY: CGFloat
        if size.height >= vHeight {
            clampedY = minY
        } else {
            let rawY = minY + ((vHeight - size.height) * 0.5).rounded()
            let maxY = minY + vHeight - size.height
            clampedY = rawY < minY ? minY : (rawY > maxY ? maxY : rawY)
        }

        return CGPoint(x: clampedX, y: clampedY)
    }

    @inlinable
    public static func isApproximatelyCentered(
        currentOrigin: CGPoint,
        targetOrigin: CGPoint,
        tolerance: CGFloat = defaultTolerance
    ) -> Bool {
        abs(currentOrigin.x - targetOrigin.x) <= tolerance
            && abs(currentOrigin.y - targetOrigin.y) <= tolerance
    }

    @inlinable
    public static func isEffectivelyMaximized(
        windowSize: CGSize,
        visibleFrame: CGRect,
        threshold: CGFloat = defaultMaximizedThreshold
    ) -> Bool {
        let vw = visibleFrame.size.width
        let vh = visibleFrame.size.height
        guard vw > 0, vh > 0 else { return false }
        return (windowSize.width / vw) >= threshold && (windowSize.height / vh) >= threshold
    }
}
