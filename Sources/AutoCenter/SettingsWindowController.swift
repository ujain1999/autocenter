import AppKit
import AutoCenterCore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
final class SettingsViewModel: ObservableObject {
    @Published var preferences: AppPreferences {
        didSet {
            if preferences.excludedBundleIDs != oldValue.excludedBundleIDs {
                sortedExcludedBundleIDs = preferences.excludedBundleIDs.sorted()
            }
        }
    }
    @Published var launchAtLogin: Bool
    @Published var isAccessibilityTrusted: Bool
    @Published var activityEvents: [ActivityEvent]
    private(set) var sortedExcludedBundleIDs: [String]

    private let preferencesStore: PreferencesStore
    private let onClearActivity: () -> Void
    private let onOpenAccessibilitySettings: () -> Void
    private var appDisplayInfoCache: [String: (name: String, icon: NSImage)] = [:]

    init(
        preferencesStore: PreferencesStore,
        isAccessibilityTrusted: Bool,
        initialActivity: [ActivityEvent],
        onClearActivity: @escaping () -> Void,
        onOpenAccessibilitySettings: @escaping () -> Void
    ) {
        let initialPrefs = preferencesStore.current
        self.preferencesStore = preferencesStore
        self.preferences = initialPrefs
        self.sortedExcludedBundleIDs = initialPrefs.excludedBundleIDs.sorted()
        self.launchAtLogin = LoginItemManager.isEnabled
        self.isAccessibilityTrusted = isAccessibilityTrusted
        self.activityEvents = initialActivity
        self.onClearActivity = onClearActivity
        self.onOpenAccessibilitySettings = onOpenAccessibilitySettings
    }

    func prependActivityEvent(_ event: ActivityEvent, maxCount: Int = 50) {
        activityEvents.insert(event, at: 0)
        if activityEvents.count > maxCount {
            activityEvents.removeLast(activityEvents.count - maxCount)
        }
    }

    func setEnabled(_ enabled: Bool) {
        preferences = preferencesStore.update { $0.isEnabled = enabled }
    }

    func setTargetScreenMode(_ mode: TargetScreenMode) {
        preferences = preferencesStore.update { $0.targetScreenMode = mode }
    }

    func setSkipMaximized(_ skip: Bool) {
        preferences = preferencesStore.update { $0.skipMaximizedWindows = skip }
    }

    func setCenterDialogs(_ center: Bool) {
        preferences = preferencesStore.update { $0.centerDialogs = center }
    }

    func setRaiseNewWindows(_ raise: Bool) {
        preferences = preferencesStore.update { $0.raiseNewWindows = raise }
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        _ = LoginItemManager.setEnabled(enabled)
        launchAtLogin = LoginItemManager.isEnabled
    }

    func addExcludedBundleID(_ bundleID: String) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        preferences = preferencesStore.update { $0.excludedBundleIDs.insert(trimmed) }
    }

    func removeExcludedBundleID(_ bundleID: String) {
        preferences = preferencesStore.update { $0.excludedBundleIDs.remove(bundleID) }
    }

    func clearActivity() {
        onClearActivity()
        activityEvents = []
    }

    func openAccessibilitySettings() {
        onOpenAccessibilitySettings()
    }

    func pickAppToExclude() {
        let panel = NSOpenPanel()
        panel.title = "Choose an Application to Exclude"
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")

        if panel.runModal() == .OK {
            for url in panel.urls {
                if let bundle = Bundle(url: url), let id = bundle.bundleIdentifier {
                    addExcludedBundleID(id)
                }
            }
        }
    }

    func runningRegularAppsAvailableToExclude() -> [RunningAppInfo] {
        let excluded = preferences.excludedBundleIDs
        var seen: Set<String> = []
        return NSWorkspace.shared.runningApplications
            .map(WorkspaceAppMonitor.makeInfo(from:))
            .filter { app in
                guard app.activationPolicy == .regular,
                      let bundleID = app.bundleID,
                      !excluded.contains(bundleID),
                      !SystemAppDenylist.isSystemExcluded(bundleID: bundleID),
                      seen.insert(bundleID).inserted
                else { return false }
                return true
            }
            .sorted { $0.localizedName.localizedCaseInsensitiveCompare($1.localizedName) == .orderedAscending }
    }

    func appDisplayInfo(for bundleID: String) -> (name: String, icon: NSImage) {
        if let cached = appDisplayInfoCache[bundleID] {
            return cached
        }
        let resolved: (name: String, icon: NSImage)
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) {
            let name = FileManager.default.displayName(atPath: appURL.path)
                .replacingOccurrences(of: ".app", with: "")
            let icon = NSWorkspace.shared.icon(forFile: appURL.path)
            resolved = (name, icon)
        } else {
            resolved = (bundleID, NSWorkspace.shared.icon(for: .applicationBundle))
        }
        appDisplayInfoCache[bundleID] = resolved
        return resolved
    }
}

@MainActor
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    let viewModel: SettingsViewModel
    private let onClosed: () -> Void

    init(viewModel: SettingsViewModel, onClosed: @escaping () -> Void) {
        self.viewModel = viewModel
        self.onClosed = onClosed

        let hosting = NSHostingController(rootView: SettingsRootView(viewModel: viewModel))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 425),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "AutoCenter Settings"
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
        onClosed()
    }
}

private struct SettingsRootView: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        TabView {
            GeneralSettingsTab(viewModel: viewModel)
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }

            ExcludedAppsTab(viewModel: viewModel)
                .tabItem {
                    Label("Excluded Apps", systemImage: "nosign")
                }

            ActivityLogTab(viewModel: viewModel)
                .tabItem {
                    Label("Activity", systemImage: "list.bullet.rectangle")
                }
        }
        .padding(16)
        .frame(width: 480, height: 425)
    }
}

private struct GeneralSettingsTab: View {
    @ObservedObject var viewModel: SettingsViewModel

    var body: some View {
        Form {
            Section {
                Toggle("Automatically center new windows", isOn: Binding(
                    get: { viewModel.preferences.isEnabled },
                    set: { viewModel.setEnabled($0) }
                ))

                Toggle("Launch AutoCenter at login", isOn: Binding(
                    get: { viewModel.launchAtLogin },
                    set: { viewModel.setLaunchAtLogin($0) }
                ))
            }

            Section("Placement") {
                Picker("Target display", selection: Binding(
                    get: { viewModel.preferences.targetScreenMode },
                    set: { viewModel.setTargetScreenMode($0) }
                )) {
                    ForEach(TargetScreenMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }

                Text(viewModel.preferences.targetScreenMode.detailDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Skip maximized windows", isOn: Binding(
                    get: { viewModel.preferences.skipMaximizedWindows },
                    set: { viewModel.setSkipMaximized($0) }
                ))

                Toggle("Bring new windows to the front", isOn: Binding(
                    get: { viewModel.preferences.raiseNewWindows },
                    set: { viewModel.setRaiseNewWindows($0) }
                ))

                Toggle("Also center standalone dialogs", isOn: Binding(
                    get: { viewModel.preferences.centerDialogs },
                    set: { viewModel.setCenterDialogs($0) }
                ))
            }

            Section("Permissions") {
                HStack {
                    Image(systemName: viewModel.isAccessibilityTrusted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                        .foregroundStyle(viewModel.isAccessibilityTrusted ? .green : .orange)
                    Text(viewModel.isAccessibilityTrusted ? "Accessibility access granted" : "Accessibility access required")
                    Spacer()
                    if !viewModel.isAccessibilityTrusted {
                        Button("Open Settings") {
                            viewModel.openAccessibilitySettings()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct ExcludedAppsTab: View {
    @ObservedObject var viewModel: SettingsViewModel

    private var sortedBundleIDs: [String] {
        viewModel.sortedExcludedBundleIDs
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Windows from excluded apps will open wherever macOS places them.")
                .font(.callout)
                .foregroundStyle(.secondary)

            if sortedBundleIDs.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "checkmark.shield")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                    Text("No Excluded Apps")
                        .font(.headline)
                    Text("Click Add Application below, or use the menu bar item to exclude the current app in one click.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.primary.opacity(0.03))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                List {
                    ForEach(sortedBundleIDs, id: \.self) { bundleID in
                        let info = viewModel.appDisplayInfo(for: bundleID)
                        HStack(spacing: 10) {
                            Image(nsImage: info.icon)
                                .resizable()
                                .frame(width: 22, height: 22)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(info.name)
                                    .font(.body)
                                Text(bundleID)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button {
                                viewModel.removeExcludedBundleID(bundleID)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove exclusion")
                        }
                        .padding(.vertical, 2)
                    }
                }
                .listStyle(.inset)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            HStack(spacing: 8) {
                Menu {
                    let apps = viewModel.runningRegularAppsAvailableToExclude()
                    if apps.isEmpty {
                        Text("All running apps are already excluded")
                    } else {
                        ForEach(apps, id: \.pid) { app in
                            if let bundleID = app.bundleID {
                                Button(app.localizedName) {
                                    viewModel.addExcludedBundleID(bundleID)
                                }
                            }
                        }
                    }
                } label: {
                    Label("Add Running App", systemImage: "plus")
                }

                Button {
                    viewModel.pickAppToExclude()
                } label: {
                    Label("Browse Applications…", systemImage: "folder")
                }

                Spacer()
            }
        }
        .padding(.vertical, 4)
    }
}

private struct ActivityLogTab: View {
    @ObservedObject var viewModel: SettingsViewModel

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Recent window events handled by AutoCenter.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear") {
                    viewModel.clearActivity()
                }
                .disabled(viewModel.activityEvents.isEmpty)
            }

            if viewModel.activityEvents.isEmpty {
                VStack(spacing: 8) {
                    Spacer()
                    Image(systemName: "macwindow")
                        .font(.system(size: 26))
                        .foregroundStyle(.secondary)
                    Text("No Recent Activity")
                        .font(.headline)
                    Text("Open a new window in any app to see it centered here.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.primary.opacity(0.03))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            } else {
                List(viewModel.activityEvents) { event in
                    HStack(alignment: .top, spacing: 8) {
                        outcomeBadge(event.outcome)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(event.appName)
                                    .font(.callout.weight(.medium))
                                if let title = event.windowTitle, !title.isEmpty {
                                    Text("— \(title)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                            Text(outcomeSummary(event.outcome))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(Self.timeFormatter.string(from: event.timestamp))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.inset)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func outcomeBadge(_ outcome: ActivityOutcome) -> some View {
        switch outcome {
        case .centered:
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .font(.callout)
        case .raised:
            Image(systemName: "arrow.up.circle.fill")
                .foregroundStyle(.blue)
                .font(.callout)
        case .skipped:
            Image(systemName: "minus.circle")
                .foregroundStyle(.secondary)
                .font(.callout)
        }
    }

    private func outcomeSummary(_ outcome: ActivityOutcome) -> String {
        switch outcome {
        case let .centered(from, to, size, screenName, attempt, raised):
            let verb = raised ? "Centered & raised" : "Centered"
            let suffix = attempt > 1 ? " (stabilized #\(attempt))" : ""
            return "\(verb) \(Int(size.width))×\(Int(size.height)) from (\(Int(from.x)), \(Int(from.y))) → (\(Int(to.x)), \(Int(to.y))) on \(screenName)\(suffix)"
        case let .raised(size, reason):
            return "Raised to front (\(Int(size.width))×\(Int(size.height)), \(reason.description.lowercased()))"
        case let .skipped(reason):
            return "Skipped: \(reason.description)"
        }
    }
}
