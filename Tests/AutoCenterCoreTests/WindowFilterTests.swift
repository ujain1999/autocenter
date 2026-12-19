import AutoCenterCore
import CoreGraphics
import Testing

@Suite("Window Filtering Rules")
struct WindowFilterTests {
    private let regularApp = RunningAppInfo(
        pid: 1001,
        bundleID: "com.apple.TextEdit",
        localizedName: "TextEdit",
        activationPolicy: .regular
    )

    private func makeWindow(
        role: String? = "AXWindow",
        subrole: String? = "AXStandardWindow",
        position: CGPoint? = CGPoint(x: 100, y: 100),
        size: CGSize? = CGSize(width: 800, height: 600),
        isMinimized: Bool = false,
        isFullScreen: Bool = false,
        isPositionSettable: Bool = true,
        windowLayer: Int? = 0
    ) -> WindowSnapshot {
        WindowSnapshot(
            identity: .cgWindowID(42),
            pid: 1001,
            title: "Document",
            role: role,
            subrole: subrole,
            position: position,
            size: size,
            isMinimized: isMinimized,
            isFullScreen: isFullScreen,
            isPositionSettable: isPositionSettable,
            windowLayer: windowLayer
        )
    }

    @Test("Standard window is eligible")
    func standardWindowEligible() {
        #expect(WindowFilter.evaluate(window: makeWindow(), app: regularApp, preferences: .default) == .eligible)
    }

    @Test("Sheets, drawers, floating palettes, and popovers are skipped")
    func nonStandardSubrolesSkipped() {
        for subrole in ["AXSheet", "AXDrawer", "AXFloatingWindow", "AXSystemFloatingWindow", "AXPopover", "AXHelpTag", "AXUnknown"] {
            let decision = WindowFilter.evaluate(
                window: makeWindow(subrole: subrole),
                app: regularApp,
                preferences: .default
            )
            #expect(decision == .skip(.unsupportedSubrole(subrole)))
        }
    }

    @Test("Dialog windows respect centerDialogs preference")
    func dialogRespectsPreference() {
        let dialog = makeWindow(subrole: "AXDialog")
        #expect(WindowFilter.evaluate(window: dialog, app: regularApp, preferences: .default) == .skip(.unsupportedSubrole("AXDialog")))

        var allowDialogs = AppPreferences.default
        allowDialogs.centerDialogs = true
        #expect(WindowFilter.evaluate(window: dialog, app: regularApp, preferences: allowDialogs) == .eligible)
    }

    @Test("Full screen, minimized, locked position, and non-normal layers are skipped")
    func specialWindowStatesSkipped() {
        #expect(WindowFilter.evaluate(window: makeWindow(isFullScreen: true), app: regularApp, preferences: .default) == .skip(.fullScreen))
        #expect(WindowFilter.evaluate(window: makeWindow(isMinimized: true), app: regularApp, preferences: .default) == .skip(.minimized))
        #expect(WindowFilter.evaluate(window: makeWindow(isPositionSettable: false), app: regularApp, preferences: .default) == .skip(.positionNotSettable))
        #expect(WindowFilter.evaluate(window: makeWindow(windowLayer: 3), app: regularApp, preferences: .default) == .skip(.nonNormalLayer(3)))
    }

    @Test("Placeholder sizes, nil attributes, and NaN coordinates defer for readiness")
    func unreadyWindowsDefer() {
        #expect(WindowFilter.evaluate(window: makeWindow(size: .zero), app: regularApp, preferences: .default) == .deferForReadiness)
        #expect(WindowFilter.evaluate(window: makeWindow(size: CGSize(width: 1920, height: 30)), app: regularApp, preferences: .default) == .deferForReadiness)
        #expect(WindowFilter.evaluate(window: makeWindow(role: nil), app: regularApp, preferences: .default) == .deferForReadiness)
        #expect(WindowFilter.evaluate(window: makeWindow(subrole: nil), app: regularApp, preferences: .default) == .deferForReadiness)
        #expect(WindowFilter.evaluate(window: makeWindow(position: CGPoint(x: CGFloat.nan, y: 0)), app: regularApp, preferences: .default) == .deferForReadiness)
    }

    @Test("Non-regular, system, and launcher apps are excluded")
    func systemAndBackgroundAppsExcluded() {
        let accessory = RunningAppInfo(pid: 2001, bundleID: "com.example.menubar", localizedName: "Menu", activationPolicy: .accessory)
        #expect(WindowFilter.shouldObserveApp(accessory, preferences: .default) == .nonRegularApp)

        let spotlight = RunningAppInfo(pid: 2002, bundleID: "com.apple.Spotlight", localizedName: "Spotlight", activationPolicy: .regular)
        #expect(WindowFilter.shouldObserveApp(spotlight, preferences: .default) == .systemExcluded)

        let inputMethod = RunningAppInfo(pid: 2003, bundleID: "com.apple.inputmethod.Kotoeri", localizedName: "Japanese", activationPolicy: .regular)
        #expect(WindowFilter.shouldObserveApp(inputMethod, preferences: .default) == .systemExcluded)

        let raycast = RunningAppInfo(pid: 2004, bundleID: "com.raycast.macos", localizedName: "Raycast", activationPolicy: .regular)
        #expect(WindowFilter.shouldObserveApp(raycast, preferences: .default) == .systemExcluded)

        let selfApp = RunningAppInfo(pid: 2005, bundleID: "com.autocenter.app", localizedName: "AutoCenter", activationPolicy: .regular)
        #expect(WindowFilter.shouldObserveApp(selfApp, preferences: .default) == .systemExcluded)
    }

    @Test("SystemAppDenylist fast filter matches every exact entry and prefix with zero false negatives")
    func systemDenylistExhaustive() {
        for bundleID in SystemAppDenylist.exactBundleIDs {
            #expect(SystemAppDenylist.isSystemExcluded(bundleID: bundleID))
        }
        for prefix in SystemAppDenylist.bundleIDPrefixes {
            #expect(SystemAppDenylist.isSystemExcluded(bundleID: prefix + "SampleAgent"))
        }
        for allowed in [nil, "", "a", "com.a", "com.apple.", "com.apple.finder", "com.apple.Safari", "com.google.Chrome", "org.mozilla.firefox", "com.microsoft.VSCode", "com.日本語.App"] {
            #expect(!SystemAppDenylist.isSystemExcluded(bundleID: allowed))
        }
    }

    @Test("User exclusion and paused state are enforced")
    func userExclusionAndPaused() {
        var prefs = AppPreferences.default
        prefs.excludedBundleIDs.insert("com.apple.TextEdit")
        #expect(WindowFilter.evaluate(window: makeWindow(), app: regularApp, preferences: prefs) == .skip(.userExcluded))

        var paused = AppPreferences.default
        paused.isEnabled = false
        #expect(WindowFilter.evaluate(window: makeWindow(), app: regularApp, preferences: paused) == .skip(.disabled))
    }
}
