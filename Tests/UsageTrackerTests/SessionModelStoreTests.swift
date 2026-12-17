import Foundation
import Testing
@testable import UsageTracker

@Suite struct SessionModelStoreTests {
    @Test func defaultsAreTheCheapestKnownModels() {
        withIsolatedDefaults { defaults in
            let store = UserDefaultsSessionModelStore(defaults: defaults)
            #expect(store.model(for: .anthropic) == "claude-haiku-5-5")
            #expect(UserDefaultsSessionModelStore.defaultModels == [.anthropic: "claude-haiku-5-5"])
        }
    }

    @Test func openAINamesNoModel() {
        withIsolatedDefaults { defaults in
            #expect(UserDefaultsSessionModelStore(defaults: defaults).model(for: .openai) == "")
        }
    }

    @Test func aStoredModelOverridesTheDefault() {
        withIsolatedDefaults { defaults in
            defaults.set("custom-model", forKey: "sessionStart.model.anthropic")
            let store = UserDefaultsSessionModelStore(defaults: defaults)
            #expect(store.model(for: .anthropic) == "custom-model")
        }
    }

    @Test func aBlankStoredModelFallsBackToTheDefault() {
        withIsolatedDefaults { defaults in
            defaults.set("  \n", forKey: "sessionStart.model.anthropic")
            let store = UserDefaultsSessionModelStore(defaults: defaults)
            #expect(store.model(for: .anthropic) == "claude-haiku-5-5")
        }
    }
}
