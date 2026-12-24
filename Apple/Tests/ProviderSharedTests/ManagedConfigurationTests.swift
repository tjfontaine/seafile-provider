import Foundation
import Testing
@testable import ProviderShared

@Suite struct ManagedConfigurationTests {
    private func freshDefaults() -> (UserDefaults, String) {
        let suite = "seafile.test.managed.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    @Test func returnsNilWhenUnset() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(ManagedConfiguration.serverURL(defaults: defaults) == nil)
    }

    @Test func readsManagedAppConfigDictionary() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(["ServerURL": "  https://files.example.org  "], forKey: ManagedConfiguration.managedDictionaryKey)
        #expect(ManagedConfiguration.serverURL(defaults: defaults) == "https://files.example.org")
    }

    @Test func readsTopLevelManagedServerURL() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set("https://seafile.example.org", forKey: ManagedConfiguration.managedServerURLKey)
        #expect(ManagedConfiguration.serverURL(defaults: defaults) == "https://seafile.example.org")
    }

    @Test func managedDictionaryTakesPrecedenceOverTopLevel() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(["ServerURL": "https://managed.example.org"], forKey: ManagedConfiguration.managedDictionaryKey)
        defaults.set("https://fallback.example.org", forKey: ManagedConfiguration.managedServerURLKey)
        #expect(ManagedConfiguration.serverURL(defaults: defaults) == "https://managed.example.org")
    }

    @Test func blankManagedDictionaryFallsBackToTopLevel() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(["ServerURL": "   "], forKey: ManagedConfiguration.managedDictionaryKey)
        defaults.set("https://fallback.example.org", forKey: ManagedConfiguration.managedServerURLKey)
        #expect(ManagedConfiguration.serverURL(defaults: defaults) == "https://fallback.example.org")
    }

    @Test func ignoresBlankValues() {
        let (defaults, suite) = freshDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(["ServerURL": "\n\t "], forKey: ManagedConfiguration.managedDictionaryKey)
        defaults.set("   ", forKey: ManagedConfiguration.managedServerURLKey)
        #expect(ManagedConfiguration.serverURL(defaults: defaults) == nil)
    }
}
