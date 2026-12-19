import AutoCenterCore
import CoreGraphics
import Testing

@Suite("Geometry & Multi-Monitor Math")
struct GeometryTests {
    @Test("AppKit to AX conversion matches real dual-monitor left-dock + notch geometry")
    func appKitToAXDualMonitor() {
        let layout = MockScreenProvider.dualMonitorUserSetup()
        #expect(layout.screens.count == 2)

        let primary = layout.screens[0]
        #expect(primary.isPrimary)
        #expect(primary.axFrame == CGRect(x: 0, y: 0, width: 1920, height: 1080))
        #expect(primary.axVisibleFrame == CGRect(x: 57, y: 31, width: 1863, height: 1049))

        let secondary = layout.screens[1]
        #expect(!secondary.isPrimary)
        #expect(secondary.axFrame == CGRect(x: 1920, y: 124, width: 1470, height: 956))
        #expect(secondary.axVisibleFrame == CGRect(x: 1920, y: 156, width: 1470, height: 924))
    }

    @Test("AppKit to AX conversion handles monitors above, below, and left of primary")
    func appKitToAXAllDirections() {
        let layout = ScreenLayoutSnapshot.fromAppKit([
            AppKitScreenDescriptor(
                id: 1,
                name: "Primary",
                frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                visibleFrame: CGRect(x: 0, y: 60, width: 1920, height: 995)
            ),
            AppKitScreenDescriptor(
                id: 2,
                name: "Top",
                frame: CGRect(x: 0, y: 1080, width: 1920, height: 1080),
                visibleFrame: CGRect(x: 0, y: 1080, width: 1920, height: 1055)
            ),
            AppKitScreenDescriptor(
                id: 3,
                name: "Left",
                frame: CGRect(x: -1440, y: 0, width: 1440, height: 900),
                visibleFrame: CGRect(x: -1440, y: 0, width: 1440, height: 875)
            ),
            AppKitScreenDescriptor(
                id: 4,
                name: "Bottom",
                frame: CGRect(x: 0, y: -1080, width: 1920, height: 1080),
                visibleFrame: CGRect(x: 0, y: -1020, width: 1920, height: 995)
            ),
        ])

        #expect(layout.screens[0].axVisibleFrame == CGRect(x: 0, y: 25, width: 1920, height: 995))
        #expect(layout.screens[1].axFrame == CGRect(x: 0, y: -1080, width: 1920, height: 1080))
        #expect(layout.screens[1].axVisibleFrame == CGRect(x: 0, y: -1055, width: 1920, height: 1055))
        #expect(layout.screens[2].axFrame == CGRect(x: -1440, y: 180, width: 1440, height: 900))
        #expect(layout.screens[2].axVisibleFrame == CGRect(x: -1440, y: 205, width: 1440, height: 875))
        #expect(layout.screens[3].axFrame == CGRect(x: 0, y: 1080, width: 1920, height: 1080))
        #expect(layout.screens[3].axVisibleFrame == CGRect(x: 0, y: 1105, width: 1920, height: 995))
    }

    @Test("Centered origin respects visible frame, left dock, and menu bar")
    func centeredOriginRespectsVisibleFrame() {
        let visible = CGRect(x: 57, y: 31, width: 1863, height: 1049)
        let origin = CenteringCalculator.centeredOrigin(
            forWindowSize: CGSize(width: 800, height: 600),
            inVisibleFrame: visible
        )
        #expect(origin == CGPoint(x: 589, y: 256))
    }

    @Test("Oversized window clamps to visible frame origin so titlebar stays reachable")
    func oversizedWindowClampsSafely() {
        let visible = CGRect(x: 57, y: 31, width: 1863, height: 1049)
        let origin = CenteringCalculator.centeredOrigin(
            forWindowSize: CGSize(width: 2200, height: 1400),
            inVisibleFrame: visible
        )
        #expect(origin == CGPoint(x: 57, y: 31))
    }

    @Test("Window straddling two monitors selects majority overlap screen")
    func straddlingWindowSelectsMajorityOverlap() {
        let layout = MockScreenProvider.dualMonitorUserSetup()
        let straddling = CGRect(x: 1620, y: 250, width: 1000, height: 600)
        let chosen = layout.targetScreen(
            for: straddling,
            mouseLocationAX: CGPoint(x: 200, y: 200),
            mode: .windowScreen
        )
        #expect(chosen?.id == 2)
    }

    @Test("Mouse screen mode handles cursor pinned at exact maxX/maxY edge pixel")
    func mouseScreenExactEdgePixel() {
        let layout = MockScreenProvider.dualMonitorUserSetup()
        let edgeMouse = CGPoint(x: 3390, y: 1080)
        let chosen = layout.targetScreen(
            for: CGRect(x: 100, y: 100, width: 500, height: 400),
            mouseLocationAX: edgeMouse,
            mode: .mouseScreen
        )
        #expect(chosen?.id == 2)
    }

    @Test("Far offscreen sentinel coordinates fall back to mouse screen")
    func offscreenSentinelFallback() {
        let layout = MockScreenProvider.dualMonitorUserSetup()
        let sentinel = CGRect(x: -10000, y: -10000, width: 800, height: 600)
        let chosen = layout.targetScreen(
            for: sentinel,
            mouseLocationAX: CGPoint(x: 2400, y: 500),
            mode: .windowScreen
        )
        #expect(chosen?.id == 2)
    }

    @Test("Active screen mode honors activeScreenID")
    func activeScreenMode() {
        let layout = ScreenLayoutSnapshot(
            screens: MockScreenProvider.dualMonitorUserSetup().screens,
            activeScreenID: 2
        )
        let chosen = layout.targetScreen(
            for: CGRect(x: 100, y: 100, width: 800, height: 600),
            mouseLocationAX: CGPoint(x: 200, y: 200),
            mode: .activeScreen
        )
        #expect(chosen?.id == 2)
    }

    @Test("Empty screen layout returns nil safely")
    func emptyLayoutReturnsNil() {
        let chosen = ScreenLayoutSnapshot.empty.targetScreen(
            for: CGRect(x: 0, y: 0, width: 800, height: 600),
            mouseLocationAX: .zero,
            mode: .windowScreen
        )
        #expect(chosen == nil)
    }

    @Test("Degenerate zero-size display descriptors are filtered out safely")
    func degenerateDisplaysFiltered() {
        let layout = ScreenLayoutSnapshot.fromAppKit([
            AppKitScreenDescriptor(id: 99, name: "Ghost", frame: .zero, visibleFrame: .zero),
            AppKitScreenDescriptor(
                id: 1,
                name: "Primary",
                frame: CGRect(x: 0, y: 0, width: 1920, height: 1080),
                visibleFrame: CGRect(x: 0, y: 0, width: 1920, height: 1055)
            ),
        ])
        #expect(layout.screens.count == 1)
        #expect(layout.screens[0].id == 1)
        #expect(layout.screens[0].isPrimary)
    }

    @Test("Maximized detection distinguishes full-area windows from half-tiled and normal windows")
    func maximizedDetection() {
        let visible = CGRect(x: 57, y: 31, width: 1863, height: 1049)
        #expect(CenteringCalculator.isEffectivelyMaximized(windowSize: CGSize(width: 1863, height: 1049), visibleFrame: visible))
        #expect(CenteringCalculator.isEffectivelyMaximized(windowSize: CGSize(width: 1800, height: 1020), visibleFrame: visible))
        #expect(!CenteringCalculator.isEffectivelyMaximized(windowSize: CGSize(width: 930, height: 1049), visibleFrame: visible))
        #expect(!CenteringCalculator.isEffectivelyMaximized(windowSize: CGSize(width: 1200, height: 800), visibleFrame: visible))
    }
}
