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
            let key = IdentifierMigration.legacyAnthropicSessionKey
            let local = MemoryCredentialStore()
            let shared = MemoryCredentialStore()
            local.values[key] = "sk-local"
            shared.values[key] = "sk-shared"

            IdentifierMigration.removeLegacyClaudeSessionKey(local: local, shared: shared, defaults: defaults)
            #expect(local.values.isEmpty)
            #expect(shared.values.isEmpty)
            #expect(defaults.bool(forKey: IdentifierMigration.didRemoveLegacyClaudeSessionKey))

            IdentifierMigration.removeLegacyClaudeSessionKey(local: local, shared: shared, defaults: defaults)
            #expect(local.removedKeys == [key])
            #expect(shared.removedKeys == [key])
        }
    }

    @Test func legacySessionKeyRemovalAlsoDeletesFromThePreviousBundleService() {
        withIsolatedDefaults { defaults in
            let key = IdentifierMigration.legacyAnthropicSessionKey
            let local = MemoryCredentialStore()
            let previous = MemoryCredentialStore()
            previous.values[key] = "sk-previous"

            IdentifierMigration.removeLegacyClaudeSessionKey(local: local, shared: nil, previous: previous, defaults: defaults)
            #expect(previous.values.isEmpty)
            #expect(previous.removedKeys == [key])

            // The same flag covers it: a later launch touches nothing.
            previous.values[key] = "sk-previous"
            IdentifierMigration.removeLegacyClaudeSessionKey(local: local, shared: nil, previous: previous, defaults: defaults)
            #expect(previous.removedKeys == [key])
        }
    }

    @Test func webSessionStoreAnswersForTheSignInFieldAndPassesTheRestOn() throws {
        let inner = MemoryCredentialStore()
        var signedIn = true
        var signOuts = 0
        let store = WebSessionCredentialStore(inner: inner, isSignedIn: { signedIn }, signOut: { signOuts += 1 })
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
