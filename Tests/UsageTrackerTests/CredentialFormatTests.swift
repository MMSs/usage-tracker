import Testing
@testable import UsageTracker

struct CredentialFormatTests {
    @Test func plainFormatAcceptsAnything() {
        #expect(CredentialFormat.plain.problem(with: "anything at all") == nil)
    }

    @Test func plainFormatMasksTheWholeValue() {
        #expect(CredentialFormat.plain.mask(of: "abcdefghijklmnop") == CredentialMask(value: "abcdefghijklmnop"))
        #expect(CredentialFormat.plain.mask(of: "abcdefghijklmnop")?.document == nil)
    }
}
