import AutoCenterCore
import Foundation
import Testing

@Suite("Preferences Persistence")
struct PreferencesTests {
    @Test("Preferences save, reload, and notify observers accurately")
    func persistenceAndObservers() throws {
        let suiteName = "com.autocenter.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PreferencesStore(defaults: defaults)
        #expect(store.current == .default)

        final class Box: @unchecked Sendable {
            var updates: [AppPreferences] = []
        }
        let box = Box()
        let token = store.addObserver { updated in
            box.updates.append(updated)
        }

        store.update { prefs in
            prefs.isEnabled = false
            prefs.targetScreenMode = .mouseScreen
            prefs.skipMaximizedWindows = false
            prefs.centerDialogs = true
            prefs.raiseNewWindows = false
            prefs.excludedBundleIDs.insert("com.example.App")
        }

        #expect(box.updates.count == 1)
        #expect(box.updates[0].targetScreenMode == .mouseScreen)

        store.removeObserver(token)
        store.update { $0.isEnabled = true }
        #expect(box.updates.count == 1)

        let reloaded = PreferencesStore(defaults: defaults)
        #expect(reloaded.current.isEnabled)
        #expect(reloaded.current.targetScreenMode == .mouseScreen)
        #expect(!reloaded.current.skipMaximizedWindows)
        #expect(reloaded.current.centerDialogs)
        #expect(!reloaded.current.raiseNewWindows)
        #expect(reloaded.current.excludedBundleIDs == ["com.example.App"])
    }

    @Test("Preferences version increments only on actual changes and persists single-field updates")
    func versionAndDeltaPersistence() throws {
        let suiteName = "com.autocenter.tests.delta.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = PreferencesStore(defaults: defaults)
        let v0 = store.version

        store.update { _ in }
        #expect(store.version == v0)

        store.update { $0.isEnabled = false }
        let v1 = store.version
        #expect(v1 == v0 + 1)

        store.update { $0.isEnabled = false }
        #expect(store.version == v1)

        store.update { $0.targetScreenMode = .activeScreen }
        #expect(store.version == v1 + 1)

        let reloaded = PreferencesStore(defaults: defaults)
        #expect(!reloaded.current.isEnabled)
        #expect(reloaded.current.targetScreenMode == .activeScreen)
        #expect(reloaded.current.skipMaximizedWindows == true)
        #expect(reloaded.current.centerDialogs == false)
        #expect(reloaded.current.raiseNewWindows == true)
    }
}
