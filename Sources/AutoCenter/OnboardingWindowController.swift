import AppKit
import SwiftUI

@MainActor
final class OnboardingWindowController: NSWindowController, NSWindowDelegate {
    private let onDismiss: () -> Void

    init(
        onRequestAccess: @escaping () -> Void,
        onOpenSettings: @escaping () -> Void,
        onRecheck: @escaping () -> Bool,
        onDismiss: @escaping () -> Void
    ) {
        self.onDismiss = onDismiss

        let state = OnboardingState()
        let view = OnboardingView(
            state: state,
            onGrantAccess: {
                onRequestAccess()
                onOpenSettings()
            },
            onRecheck: onRecheck,
            onHide: {
                onDismiss()
            }
        )

        let hosting = NSHostingController(rootView: view)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 330),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "AutoCenter"
        window.contentViewController = hosting
        window.isReleasedWhenClosed = false
        window.center()

        super.init(window: window)
        window.delegate = self
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func present() {
        window?.center()
        showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        onDismiss()
    }
}

@MainActor
private final class OnboardingState: ObservableObject {
    @Published var showStaleEntryTip = false
}

private struct OnboardingView: View {
    @ObservedObject var state: OnboardingState
    let onGrantAccess: () -> Void
    let onRecheck: () -> Bool
    let onHide: () -> Void

    var body: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(Color.accentColor.opacity(0.14))
                    .frame(width: 54, height: 54)

                Image(systemName: "macwindow.on.rectangle")
                    .font(.system(size: 25, weight: .medium))
                    .foregroundStyle(Color.accentColor)
            }

            VStack(spacing: 6) {
                Text("Enable Accessibility Access")
                    .font(.title3.weight(.semibold))

                Text("AutoCenter uses macOS Accessibility to detect when new windows open and center them automatically. It runs completely locally and never reads window contents or keystrokes.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 6)

            VStack(alignment: .leading, spacing: 5) {
                Label("Click \"Open Accessibility Settings\" below.", systemImage: "1.circle.fill")
                Label("Toggle AutoCenter ON in Privacy & Security → Accessibility.", systemImage: "2.circle.fill")
                Label("AutoCenter activates automatically as soon as macOS grants access.", systemImage: "3.circle.fill")
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.primary.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            if state.showStaleEntryTip {
                Text("Still waiting for macOS trust. If AutoCenter is already toggled ON in Accessibility, select it, click the minus (−) button to remove the old entry, then re-enable it.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }

            HStack(spacing: 10) {
                Button("Hide", action: onHide)
                    .buttonStyle(.bordered)
                Button("Check Again") {
                    if !onRecheck() {
                        state.showStaleEntryTip = true
                    }
                }
                .buttonStyle(.bordered)
                Button("Open Accessibility Settings", action: onGrantAccess)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(22)
        .frame(width: 440)
    }
}
