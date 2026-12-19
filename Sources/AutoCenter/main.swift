import AppKit

@MainActor
private func runAutoCenterApp() {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) {
        app.run()
    }
}

runAutoCenterApp()
