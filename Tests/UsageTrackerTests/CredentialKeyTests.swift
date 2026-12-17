import Foundation
import Testing
@testable import UsageTracker

@Suite struct CredentialKeyTests {
    @Test func accountNameIsProviderDashField() {
        #expect(CredentialKey(provider: .cursor, fieldID: "session-token").account == "cursor-session-token")
    }

    @Test func memoryStoreRoundTripsAndRemoves() throws {
        let store = MemoryCredentialStore()
        let key = CredentialKey(provider: .openai, fieldID: "admin-key")
        try store.set("x", for: key)
        #expect(try store.credential(for: key) == "x")
        try store.remove(key)
        #expect(try store.credential(for: key) == nil)
    }

    @Test func webSignInFieldIsNotAKeychainKey() {
        let keys = IdentifierMigration.credentialKeys
        #expect(keys.contains(CredentialKey(provider: .anthropic, fieldID: "admin-key")))
        #expect(!keys.contains(CredentialKey(provider: .anthropic, fieldID: "claude-sign-in")))
        #expect(!keys.contains(CredentialKey(provider: .anthropic, fieldID: "session-key")))
    }

    @Test func migrationRemovesLegacySessionKey() {
        withIsolatedDefaults { defaults in
            let keys = IdentifierMigration.legacyPastedCredentialKeys
            let key = CredentialKey(provider: .anthropic, fieldID: "session-key")
            let local = MemoryCredentialStore()
            let shared = MemoryCredentialStore()
            local.values[key] = "sk-local"
            shared.values[key] = "sk-shared"

            IdentifierMigration.removeLegacyPastedCredentials(local: local, shared: shared, defaults: defaults)
            #expect(local.values.isEmpty)
            #expect(shared.values.isEmpty)
            #expect(defaults.bool(forKey: IdentifierMigration.didRemoveLegacyPastedCredentials))

            IdentifierMigration.removeLegacyPastedCredentials(local: local, shared: shared, defaults: defaults)
            #expect(local.removedKeys == keys)
            #expect(shared.removedKeys == keys)
        }
    }

    @Test func legacySessionKeyRemovalAlsoDeletesFromThePreviousBundleService() {
        withIsolatedDefaults { defaults in
            let keys = IdentifierMigration.legacyPastedCredentialKeys
            let key = CredentialKey(provider: .anthropic, fieldID: "session-key")
            let local = MemoryCredentialStore()
            let previous = MemoryCredentialStore()
            previous.values[key] = "sk-previous"

            IdentifierMigration.removeLegacyPastedCredentials(local: local, shared: nil, previous: previous, defaults: defaults)
            #expect(previous.values.isEmpty)
            #expect(previous.removedKeys == keys)

            // The same flag covers it: a later launch touches nothing.
            previous.values[key] = "sk-previous"
            IdentifierMigration.removeLegacyPastedCredentials(local: local, shared: nil, previous: previous, defaults: defaults)
            #expect(previous.removedKeys == keys)
        }
    }

    @Test func legacyPastedCredentialsRemovedOnceEvenAfterClaudeCleanup() {
        withIsolatedDefaults { defaults in
            // The earlier claude.ai-only cleanup already ran on this Mac.
            defaults.set(true, forKey: "didRemoveLegacyClaudeSessionKey")
            let keys = IdentifierMigration.legacyPastedCredentialKeys
            #expect(Set(keys) == [
                CredentialKey(provider: .anthropic, fieldID: "session-key"),
                CredentialKey(provider: .cursor, fieldID: "session-token"),
                CredentialKey(provider: .openai, fieldID: "auth-json"),
            ])
            let stores = [MemoryCredentialStore(), MemoryCredentialStore(), MemoryCredentialStore()]
            for store in stores {
                for key in keys { store.values[key] = "secret" }
            }

            IdentifierMigration.removeLegacyPastedCredentials(local: stores[0], shared: stores[1], previous: stores[2], defaults: defaults)
            for store in stores {
                #expect(store.values.isEmpty)
            }
            #expect(defaults.bool(forKey: IdentifierMigration.didRemoveLegacyPastedCredentials))

            IdentifierMigration.removeLegacyPastedCredentials(local: stores[0], shared: stores[1], previous: stores[2], defaults: defaults)
            for store in stores {
                #expect(store.removedKeys == keys)
            }
        }
    }

    @Test func webSessionStoreAnswersForTheSignInFieldAndPassesTheRestOn() throws {
        let inner = MemoryCredentialStore()
        var signedIn = true
        var signOuts = 0
        let store = WebSessionCredentialStore(inner: inner, isSignedIn: { _ in signedIn }, signOut: { _ in signOuts += 1 })
        let web = CredentialKey(provider: .anthropic, fieldID: "claude-sign-in")
        let admin = CredentialKey(provider: .anthropic, fieldID: "admin-key")

        #expect(try store.credential(for: web) == "signed-in")
        signedIn = false
        #expect(try store.credential(for: web) == nil)
        #expect(try !store.hasCredential(for: web))

        try store.set("x", for: web)
        #expect(inner.values.isEmpty)
        try store.remove(web)
        #expect(signOuts == 1)
        #expect(inner.removedKeys.isEmpty)

        try store.set("admin", for: admin)
        #expect(try store.credential(for: admin) == "admin")
    }
}
