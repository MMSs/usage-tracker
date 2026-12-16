import AppKit
import Foundation
import SwiftUI
import Testing
@testable import UsageTracker

func makeReport(_ percent: Double = 10) -> ProviderReport {
    ProviderReport(
        planName: "Pro",
        windows: [LimitWindow(id: "weekly", label: "Weekly", percentUsed: percent, resetsAt: nil, parentID: nil)],
        extras: [],
        spend: nil
    )
}

@Suite @MainActor struct HalfViewModelTests {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let store = MemoryCredentialStore()
    let cache = MemoryReportCache()
    let history = MemoryUsageHistoryStore()
    let fetcher = StubReportFetcher(result: .success(makeReport()))
    let key = CredentialKey(provider: .cursor, fieldID: "cursor-sign-in")

    private var fields: [CredentialField] {
        ProviderRegistry.descriptor(for: .cursor).subscriptionFields
    }

    private func makeModel() -> HalfViewModel {
        let now = now
        return HalfViewModel(
            provider: .cursor, half: .subscription, fields: fields,
            fetcher: fetcher, credentialStore: store, cache: cache, history: history, now: { now }
        )
    }

    @Test func noCredentialIsUnconfigured() async {
        cache.store(CachedReport(report: makeReport(), fetchedAt: now), provider: .cursor, half: .subscription)
        let model = makeModel()
        await model.refresh(manual: true)
        #expect(model.status == .unconfigured)
        #expect(!model.isConfigured)
        #expect(fetcher.callCount == 0)
        #expect(cache.cached(provider: .cursor, half: .subscription) == nil)
    }

    @Test func successStoresReportAndCache() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        let model = makeModel()
        await model.refresh(manual: true)
        #expect(model.status == .ready)
        #expect(model.report == makeReport())
        #expect(!model.isStale)
        #expect(model.lastSuccess == now)
        #expect(cache.cached(provider: .cursor, half: .subscription) == CachedReport(report: makeReport(), fetchedAt: now))
        #expect(fetcher.lastCredentials == ["cursor-sign-in": WebSessionCredentialStore.signedInValue])
    }

    @Test func blankCredentialIsUnconfigured() async {
        store.values[key] = "   \n"
        let model = makeModel()
        await model.refresh(manual: true)
        #expect(model.status == .unconfigured)
        #expect(fetcher.callCount == 0)
    }

    @Test func unauthorizedBlocksScheduledRefreshes() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(.unauthorized)
        let model = makeModel()
        await model.refresh(manual: false)
        #expect(model.status == .expired)
        #expect(model.scheduledRetriesBlocked)
        #expect(fetcher.callCount == 1)

        await model.refresh(manual: false)
        #expect(fetcher.callCount == 1)

        await model.refresh(manual: true)
        #expect(fetcher.callCount == 2)
    }

    @Test func successfulManualRetryClearsTheBlock() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(.unauthorized)
        let model = makeModel()
        await model.refresh(manual: true)
        #expect(model.status == .expired)

        fetcher.result = .success(makeReport())
        await model.refresh(manual: true)
        #expect(model.status == .ready)
        #expect(!model.scheduledRetriesBlocked)

        await model.refresh(manual: false)
        #expect(fetcher.callCount == 3)
    }

    @Test func errorKeepsLastReport() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        let model = makeModel()
        await model.refresh(manual: true)
        fetcher.result = .failure(.transport)
        await model.refresh(manual: true)
        #expect(model.status == .error)
        #expect(model.report == makeReport())
        #expect(model.lastSuccess == now)
        #expect(!model.scheduledRetriesBlocked)
    }

    @Test func cancelledFetchLeavesStateUnchanged() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        let model = makeModel()
        await model.refresh(manual: true)
        fetcher.thrownError = CancellationError()
        await model.refresh(manual: true)
        #expect(model.status == .ready)
        #expect(model.report == makeReport())
        #expect(model.lastSuccess == now)
        #expect(!model.scheduledRetriesBlocked)
    }

    @Test func challengeIsAnErrorAndKeepsReport() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        let model = makeModel()
        await model.refresh(manual: true)
        fetcher.result = .failure(.challenge)
        await model.refresh(manual: true)
        #expect(model.status == .error)
        #expect(model.report == makeReport())
    }

    @Test func cachedReportLoadsStaleOnInit() {
        store.values[key] = WebSessionCredentialStore.signedInValue
        let fetchedAt = now.addingTimeInterval(-60)
        cache.store(CachedReport(report: makeReport(42), fetchedAt: fetchedAt), provider: .cursor, half: .subscription)
        let model = makeModel()
        #expect(model.report == makeReport(42))
        #expect(model.lastSuccess == fetchedAt)
        #expect(model.isStale)
        #expect(model.status == .loading)
    }

    @Test func credentialWithoutCacheStartsLoading() {
        store.values[key] = WebSessionCredentialStore.signedInValue
        let model = makeModel()
        #expect(model.status == .loading)
        #expect(model.report == nil)
    }

    @Test func noCredentialAtInitIsUnconfigured() {
        let model = makeModel()
        #expect(model.status == .unconfigured)
    }

    @Test func throwingStoreAtInitIsAnErrorButKeepsCachedReport() {
        cache.store(CachedReport(report: makeReport(42), fetchedAt: now), provider: .cursor, half: .subscription)
        store.readError = FetchError.transport
        let model = makeModel()
        #expect(model.status == .error)
        #expect(model.report == makeReport(42))
        #expect(model.lastSuccess == now)
        #expect(model.isStale)
        #expect(store.removedKeys.isEmpty)
    }

    @Test func cachedReportStaysVisibleWhileRefreshing() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        cache.store(CachedReport(report: makeReport(42), fetchedAt: now), provider: .cursor, half: .subscription)
        let gate = SuspendedGate()
        fetcher.gate = gate
        let model = makeModel()
        let task = Task { await model.refresh(manual: true) }
        await settle()
        #expect(model.status == .loading)
        #expect(model.report == makeReport(42))
        gate.resume()
        await task.value
        #expect(model.status == .ready)
        #expect(model.report == makeReport())
    }

    @Test func aHalfWithAReportIsRefreshingWhileAScheduledFetchRuns() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        let model = makeModel()
        await model.refresh(manual: true)
        #expect(!model.isRefreshing)
        let gate = SuspendedGate()
        fetcher.gate = gate
        let task = Task { await model.refresh(manual: false) }
        await settle()
        #expect(model.status == .ready)
        #expect(model.isRefreshing)
        gate.resume()
        await task.value
        #expect(!model.isRefreshing)
    }

    @Test func aThrownFetchEndsNotRefreshing() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(.transport)
        let model = makeModel()

        await model.refresh(manual: true)

        #expect(model.status == .error)
        #expect(!model.isRefreshing)
    }

    @Test func aSupersededFetchEndsNotRefreshing() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        let first = SuspendedGate()
        let second = SuspendedGate()
        fetcher.script = [(first, .success(makeReport(1))), (second, .success(makeReport(2)))]
        let model = makeModel()
        let one = Task { await model.refresh(manual: true) }
        await settle()
        let two = Task { await model.refresh(manual: true) }
        await settle()
        #expect(model.isRefreshing)

        first.resume()
        await one.value
        #expect(model.isRefreshing)
        second.resume()
        await two.value

        #expect(!model.isRefreshing)
    }

    @Test func throwingStoreIsAnErrorNotUnconfigured() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        let model = makeModel()
        await model.refresh(manual: true)
        store.readError = FetchError.transport
        await model.refresh(manual: true)
        #expect(model.status == .error)
        #expect(model.report == makeReport())
        #expect(store.removedKeys.isEmpty)
        #expect(cache.clearCount == 0)
        #expect(cache.cached(provider: .cursor, half: .subscription) != nil)
    }

    @Test func credentialRemovedMidFlightDiscardsResponse() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        let gate = SuspendedGate()
        fetcher.gate = gate
        let model = makeModel()
        let task = Task { await model.refresh(manual: true) }
        await settle()
        #expect(fetcher.callCount == 1)

        store.values[key] = nil
        await model.credentialsChanged()
        gate.resume()
        await task.value

        #expect(model.status == .unconfigured)
        #expect(model.report == nil)
        #expect(model.lastSuccess == nil)
        #expect(cache.cached(provider: .cursor, half: .subscription) == nil)
    }

    @Test func removingCredentialClearsReportAndCache() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        let model = makeModel()
        await model.refresh(manual: true)
        store.values[key] = nil
        await model.credentialsChanged()
        #expect(model.status == .unconfigured)
        #expect(model.report == nil)
        #expect(model.lastSuccess == nil)
        #expect(cache.cached(provider: .cursor, half: .subscription) == nil)
    }

    @Test func aSuccessfulRefreshRecordsHistory() async throws {
        store.values[key] = WebSessionCredentialStore.signedInValue
        let model = makeModel()
        await model.refresh(manual: true)

        let call = try #require(history.recorded.first)
        #expect(history.recorded.count == 1)
        #expect(call.0 == makeReport())
        #expect(call.1 == .cursor)
        #expect(call.2 == now)
    }

    @Test func aFailedRefreshOrACachedReportRecordsNothing() async {
        cache.store(CachedReport(report: makeReport(), fetchedAt: now), provider: .cursor, half: .subscription)
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(.transport)
        let model = makeModel()
        #expect(model.report == makeReport())
        await model.refresh(manual: true)

        #expect(model.status == .error)
        #expect(history.recorded.isEmpty)
    }

    @Test func removingTheCredentialClearsHistory() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        let model = makeModel()
        await model.refresh(manual: true)
        #expect(history.clearCount == 0)

        store.values[key] = nil
        await model.credentialsChanged()
        #expect(history.clearCount == 1)
    }

    @Test func aHalfBuiltWithoutACredentialClearsHistory() {
        _ = makeModel()
        #expect(history.clearCount == 1)
    }

    @Test func credentialsChangedClearsBlockAndRefreshes() async {
        store.values[key] = "old"
        fetcher.result = .failure(.unauthorized)
        let model = makeModel()
        await model.refresh(manual: true)
        #expect(model.status == .expired)

        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .success(makeReport())
        await model.credentialsChanged()
        #expect(model.status == .ready)
        #expect(!model.scheduledRetriesBlocked)
        #expect(fetcher.lastCredentials == ["cursor-sign-in": WebSessionCredentialStore.signedInValue])
        #expect(fetcher.callCount == 2)
    }

    @Test(arguments: [FetchError.transport, .offline, .httpStatus(503), .rateLimited(until: nil)])
    func aFailureReplacingExpiredRetriesOnSchedule(error: FetchError) async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(.unauthorized)
        let model = makeModel()
        await model.refresh(manual: false)
        #expect(model.scheduledRetriesBlocked)

        // Its row says it retries automatically, so the schedule must.
        fetcher.result = .failure(error)
        await model.refresh(manual: true)
        #expect(model.status == .error)
        #expect(!model.scheduledRetriesBlocked)

        fetcher.result = .success(makeReport())
        await model.refresh(manual: false)
        #expect(fetcher.callCount == 3)
        #expect(model.status == .ready)
    }

    @Test func expiredAgainAfterAFailureBlocksScheduledRefreshesAgain() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(.unauthorized)
        let model = makeModel()
        await model.refresh(manual: false)

        fetcher.result = .failure(.transport)
        await model.refresh(manual: true)

        fetcher.result = .failure(.unauthorized)
        await model.refresh(manual: false)
        #expect(model.status == .expired)
        #expect(model.scheduledRetriesBlocked)

        await model.refresh(manual: false)
        #expect(fetcher.callCount == 3)
    }

    @Test func replacingTheCredentialEndsARateLimitWaitEarnedByTheOldOne() async {
        store.values[key] = "old"
        let until = now.addingTimeInterval(300)
        fetcher.result = .failure(.rateLimited(until: until))
        let model = makeModel()
        await model.refresh(manual: false)
        #expect(model.rateLimitedUntil == until)

        // The new key has not been limited: its scheduled refreshes must run.
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(.transport)
        await model.credentialsChanged()
        #expect(model.rateLimitedUntil == nil)
        await model.refresh(manual: false)
        #expect(fetcher.callCount == 3)
    }

    @Test func budgetFieldIsNotACredential() async {
        let descriptor = ProviderRegistry.descriptor(for: .anthropic)
        let apiStore = store
        apiStore.values[CredentialKey(provider: .anthropic, fieldID: "admin-key")] = "adm"
        let apiFetcher = StubReportFetcher(result: .success(makeReport()))
        let model = HalfViewModel(
            provider: .anthropic, half: .api, fields: descriptor.apiFields,
            fetcher: apiFetcher, credentialStore: apiStore, cache: cache, now: { [now] in now }
        )
        await model.refresh(manual: true)
        #expect(model.status == .ready)
        #expect(apiFetcher.lastCredentials == ["admin-key": "adm"])
    }
}

@Suite @MainActor struct HalfViewModelFailureTests {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let store = MemoryCredentialStore()
    let cache = MemoryReportCache()
    let fetcher = StubReportFetcher(result: .success(makeReport()))
    let key = CredentialKey(provider: .cursor, fieldID: "cursor-sign-in")

    private func makeModel() -> HalfViewModel {
        let now = now
        return HalfViewModel(
            provider: .cursor, half: .subscription,
            fields: ProviderRegistry.descriptor(for: .cursor).subscriptionFields,
            fetcher: fetcher, credentialStore: store, cache: cache, now: { now }
        )
    }

    @Test(arguments: [
        (FetchError.transport, RefreshFailure.transport),
        (.offline, .offline),
        (.challenge, .challenge),
        (.httpStatus(429), .httpStatus(429)),
        (.decoding, .decoding),
        (.invalidResponse, .decoding),
        (.unauthorized, .unauthorized),
        (.rateLimited(until: Date(timeIntervalSince1970: 1_000_120)), .rateLimited(until: Date(timeIntervalSince1970: 1_000_120))),
        (.rateLimited(until: nil), .rateLimited(until: nil)),
        (.needsOrganizationChoice, .needsOrganization),
    ])
    func fetchErrorsMapToACause(error: FetchError, cause: RefreshFailure) {
        #expect(RefreshFailure(error) == cause)
    }

    /// A fetcher that reads Keychain itself fails the way the model's own
    /// read does.
    @Test(arguments: [KeychainCredentialStoreError.unexpectedStatus(-25293), .invalidValue])
    func keychainErrorsFromAFetcherAreKeychain(error: KeychainCredentialStoreError) {
        #expect(RefreshFailure(error) == .keychain)
    }

    @Test func otherErrorsAreUnexpected() {
        struct Odd: Error {}
        #expect(RefreshFailure(Odd()) == .unexpected)
    }

    @Test func failureRecordsTheCauseAndTime() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(.httpStatus(500))
        let model = makeModel()
        await model.refresh(manual: true)
        #expect(model.status == .error)
        #expect(model.lastFailure == RecordedFailure(cause: .httpStatus(500), date: now))
    }

    @Test func expiredRecordsUnauthorized() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(.unauthorized)
        let model = makeModel()
        await model.refresh(manual: false)
        #expect(model.status == .expired)
        #expect(model.lastFailure?.cause == .unauthorized)
    }

    @Test func unexpectedErrorIsRecorded() async {
        struct Odd: Error {}
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.thrownError = Odd()
        let model = makeModel()
        await model.refresh(manual: true)
        #expect(model.status == .error)
        #expect(model.lastFailure?.cause == .unexpected)
    }

    @Test func successClearsTheFailure() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(.transport)
        let model = makeModel()
        await model.refresh(manual: true)
        #expect(model.lastFailure?.cause == .transport)

        fetcher.result = .success(makeReport())
        await model.refresh(manual: true)
        #expect(model.status == .ready)
        #expect(model.lastFailure == nil)
    }

    @Test func rateLimitedKeepsTheReportAndSkipsScheduledRefreshesUntilRetryAfter() async {
        final class Clock { var now = Date(timeIntervalSince1970: 1_000_000) }
        let clock = Clock()
        store.values[key] = WebSessionCredentialStore.signedInValue
        let model = HalfViewModel(
            provider: .cursor, half: .subscription,
            fields: ProviderRegistry.descriptor(for: .cursor).subscriptionFields,
            fetcher: fetcher, credentialStore: store, cache: cache, now: { clock.now }
        )
        await model.refresh(manual: false)
        let until = clock.now.addingTimeInterval(300)
        fetcher.result = .failure(.rateLimited(until: until))
        await model.refresh(manual: false)
        #expect(model.status == .error)
        #expect(model.report == makeReport())
        #expect(model.lastFailure?.cause == .rateLimited(until: until))
        #expect(fetcher.callCount == 2)

        clock.now = until.addingTimeInterval(-1)
        await model.refresh(manual: false)
        #expect(fetcher.callCount == 2)
        #expect(model.status == .error)

        // The owner can still ask now.
        await model.refresh(manual: true)
        #expect(fetcher.callCount == 3)

        clock.now = until
        fetcher.result = .success(makeReport(20))
        await model.refresh(manual: false)
        #expect(fetcher.callCount == 4)
        #expect(model.status == .ready)
        #expect(model.lastFailure == nil)
    }

    /// Only a success or a newer 429 ends the wait: a manual refresh that
    /// fails another way meanwhile has not told the app the limit lifted.
    @Test func rateLimitedWaitOutlastsAnotherFailureAndANewer429ReplacesIt() async {
        final class Clock { var now = Date(timeIntervalSince1970: 1_000_000) }
        let clock = Clock()
        store.values[key] = WebSessionCredentialStore.signedInValue
        let model = HalfViewModel(
            provider: .cursor, half: .subscription,
            fields: ProviderRegistry.descriptor(for: .cursor).subscriptionFields,
            fetcher: fetcher, credentialStore: store, cache: cache, now: { clock.now }
        )
        let until = clock.now.addingTimeInterval(300)
        fetcher.result = .failure(.rateLimited(until: until))
        await model.refresh(manual: false)
        #expect(model.rateLimitedUntil == until)

        fetcher.result = .failure(.transport)
        await model.refresh(manual: true)
        #expect(model.lastFailure?.cause == .transport)
        #expect(model.rateLimitedUntil == until)

        clock.now = until.addingTimeInterval(-1)
        await model.refresh(manual: false)
        #expect(fetcher.callCount == 2)

        fetcher.result = .failure(.rateLimited(until: nil))
        await model.refresh(manual: true)
        #expect(model.rateLimitedUntil == nil)
        await model.refresh(manual: false)
        #expect(fetcher.callCount == 4)

        fetcher.result = .failure(.rateLimited(until: clock.now.addingTimeInterval(60)))
        await model.refresh(manual: false)
        fetcher.result = .success(makeReport())
        await model.refresh(manual: true)
        #expect(model.rateLimitedUntil == nil)
        #expect(fetcher.callCount == 6)
    }

    @Test func rateLimitedWithoutRetryAfterKeepsTheSchedule() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(.rateLimited(until: nil))
        let model = makeModel()
        await model.refresh(manual: false)
        await model.refresh(manual: false)
        #expect(fetcher.callCount == 2)
        #expect(model.status == .error)
    }

    @Test func keychainFailureAtInitIsRecorded() {
        store.values[key] = WebSessionCredentialStore.signedInValue
        store.readError = FetchError.transport
        let model = makeModel()
        #expect(model.status == .error)
        #expect(model.lastFailure == RecordedFailure(cause: .keychain, date: now))
    }

    @Test func keychainFailureOnRefreshIsRecorded() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        let model = makeModel()
        await model.refresh(manual: true)
        store.readError = FetchError.transport
        await model.refresh(manual: true)
        #expect(model.status == .error)
        #expect(model.lastFailure?.cause == .keychain)
        #expect(fetcher.callCount == 1)
    }

    @Test func removingTheCredentialClearsTheFailure() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(.transport)
        let model = makeModel()
        await model.refresh(manual: true)
        store.values[key] = nil
        await model.credentialsChanged()
        #expect(model.status == .unconfigured)
        #expect(model.lastFailure == nil)
    }

    /// A refresh cancelled by sleep or going offline used to leave a half
    /// with no report on "Loading…", hiding the error it had before.
    @Test func cancelledRetryKeepsThePreviousErrorVisible() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(.challenge)
        let model = makeModel()
        await model.refresh(manual: false)
        #expect(model.status == .error)
        #expect(model.report == nil)

        let gate = SuspendedGate()
        fetcher.gate = gate
        fetcher.thrownError = CancellationError()
        let task = Task { await model.refresh(manual: false) }
        await settle()
        #expect(model.status == .loading)
        gate.resume()
        await task.value

        #expect(model.status == .error)
        #expect(model.lastFailure?.cause == .challenge)
    }

    /// A manual refresh from the popover overlapping a scheduled one: the
    /// older result is dropped as superseded, then sleep cancels the newer
    /// one. The newer one began on the older one's "Loading…", so restoring
    /// the status it started from left the half loading with its error hidden.
    @Test(arguments: [
        (true, FetchError.challenge, HalfStatus.error),
        (false, .challenge, .error),
        (true, .unauthorized, .expired),
    ])
    func overlappingRefreshCancelledAfterTheOlderWasSupersededShowsTheLastFailure(
        olderSucceeds: Bool,
        earlier: FetchError,
        expected: HalfStatus
    ) async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(earlier)
        let model = makeModel()
        await model.refresh(manual: true)
        #expect(model.report == nil)

        let olderGate = SuspendedGate()
        let newerGate = SuspendedGate()
        let older: Result<ProviderReport, any Error> = olderSucceeds ? .success(makeReport()) : .failure(FetchError.transport)
        fetcher.script = [(olderGate, older), (newerGate, .failure(CancellationError()))]
        let olderTask = Task { await model.refresh(manual: true) }
        await settle()
        // Scheduled refreshes are skipped once expired, so that overlap is two manual ones.
        let newerTask = Task { await model.refresh(manual: earlier == .unauthorized) }
        await settle()
        #expect(fetcher.callCount == 3)
        #expect(model.status == .loading)

        olderGate.resume()
        await olderTask.value
        newerGate.resume()
        await newerTask.value

        #expect(model.status == expected)
        #expect(model.report == nil)
        #expect(model.lastFailure?.cause == RefreshFailure(earlier))
    }

    @Test func cancelledRetryKeepsExpiredVisible() async {
        store.values[key] = WebSessionCredentialStore.signedInValue
        fetcher.result = .failure(.unauthorized)
        let model = makeModel()
        await model.refresh(manual: true)

        fetcher.thrownError = CancellationError()
        await model.refresh(manual: true)

        #expect(model.status == .expired)
        #expect(model.scheduledRetriesBlocked)
    }
}

/// Lists `listing` on every fetch and, like the Anthropic service, needs a
/// choice when it lists several organizations and none is chosen.
@MainActor
final class StubOrganizationScopedFetcher: ReportFetching, OrganizationScopedFetching {
    var listing: [AccountOrganization] = []
    /// Thrown after listing, in place of the outcome.
    var error: FetchError?
    private(set) var organizations: [AccountOrganization] = []
    private(set) var selectedOrganizationID: String?
    private(set) var callCount = 0
    private(set) var resetCount = 0

    func fetchReport(credentials: [String: String], today: Date) async throws -> ProviderReport {
        callCount += 1
        organizations = listing
        if let error {
            throw error
        }
        let chosen = listing.contains { $0.id == selectedOrganizationID }
        guard chosen || listing.count == 1 else {
            throw FetchError.needsOrganizationChoice
        }
        return makeReport()
    }

    func selectOrganization(_ id: String) {
        selectedOrganizationID = id
    }

    func resetOrganizations() {
        resetCount += 1
        selectedOrganizationID = nil
        organizations = []
    }
}

@Suite @MainActor struct HalfViewModelOrganizationTests {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let store = MemoryCredentialStore()
    let cache = MemoryReportCache()
    let history = MemoryUsageHistoryStore()
    let fetcher = StubOrganizationScopedFetcher()
    let key = CredentialKey(provider: .anthropic, fieldID: "claude-sign-in")
    let two = [AccountOrganization(id: "org-a", name: "Personal"), AccountOrganization(id: "org-b", name: "Team")]

    private func makeModel() -> HalfViewModel {
        let now = now
        return HalfViewModel(
            provider: .anthropic, half: .subscription,
            fields: ProviderRegistry.descriptor(for: .anthropic).subscriptionFields,
            fetcher: fetcher, credentialStore: store, cache: cache, history: history, now: { now }
        )
    }

    @Test func severalOrganizationsAndNoChoiceWaitForOneWithoutScheduledRefreshes() async {
        store.values[key] = "sk"
        fetcher.listing = two
        let model = makeModel()

        await model.refresh(manual: false)
        #expect(model.status == .needsOrganization)
        #expect(model.lastFailure?.cause == .needsOrganization)
        #expect(model.organizations == two)
        #expect(model.chosenOrganization == nil)
        #expect(model.offersOrganizationChoice)
        #expect(model.scheduledRetriesBlocked)

        await model.refresh(manual: false)
        #expect(fetcher.callCount == 1)

        // A manual refresh still asks, in case the account's organizations changed.
        await model.refresh(manual: true)
        #expect(fetcher.callCount == 2)
        #expect(model.status == .needsOrganization)
    }

    @Test func aFailureWhileWaitingForAChoiceRetriesOnSchedule() async {
        store.values[key] = "sk"
        fetcher.listing = two
        let model = makeModel()
        await model.refresh(manual: false)

        fetcher.error = .transport
        await model.refresh(manual: true)
        #expect(model.status == .error)
        #expect(!model.scheduledRetriesBlocked)

        // The scheduled retry lists again and is back to waiting for a choice.
        fetcher.error = nil
        await model.refresh(manual: false)
        #expect(fetcher.callCount == 3)
        #expect(model.status == .needsOrganization)
    }

    @Test func expiredWhileWaitingForAChoiceStaysBlocked() async {
        store.values[key] = "sk"
        fetcher.listing = two
        let model = makeModel()
        await model.refresh(manual: false)

        fetcher.error = .unauthorized
        await model.refresh(manual: true)

        #expect(model.status == .expired)
        #expect(model.scheduledRetriesBlocked)
    }

    @Test func waitingForAChoiceDropsTheKeptReportAndItsCache() async {
        cache.store(CachedReport(report: makeReport(), fetchedAt: now), provider: .anthropic, half: .subscription)
        store.values[key] = "sk"
        fetcher.listing = two
        let model = makeModel()
        #expect(model.report == makeReport())

        await model.refresh(manual: false)

        // It may be another organization's: not kept, not shown, not cached.
        #expect(model.status == .needsOrganization)
        #expect(model.report == nil)
        #expect(model.lastSuccess == nil)
        #expect(cache.cached(provider: .anthropic, half: .subscription) == nil)
    }

    @Test func waitingForAnOrganizationClearsHistory() async {
        store.values[key] = "sk"
        fetcher.listing = two
        let model = makeModel()
        #expect(history.clearCount == 0)

        await model.refresh(manual: false)

        #expect(model.status == .needsOrganization)
        #expect(history.clearCount == 1)
    }

    @Test func choosingADifferentOrganizationClearsHistory() async {
        store.values[key] = "sk"
        fetcher.listing = two
        let model = makeModel()
        await model.refresh(manual: false)
        let cleared = history.clearCount

        await model.selectOrganization("org-a")
        #expect(history.clearCount == cleared + 1)

        await model.selectOrganization("org-a")
        #expect(history.clearCount == cleared + 1)

        await model.selectOrganization("org-b")
        #expect(history.clearCount == cleared + 2)
    }

    @Test func choosingAnOrganizationAfterWaitingShowsItsReportAgain() async {
        cache.store(CachedReport(report: makeReport(5), fetchedAt: now), provider: .anthropic, half: .subscription)
        store.values[key] = "sk"
        fetcher.listing = two
        let model = makeModel()
        await model.refresh(manual: false)
        #expect(model.report == nil)

        await model.selectOrganization("org-b")

        #expect(model.status == .ready)
        #expect(model.report == makeReport())
        #expect(model.lastSuccess == now)
        #expect(cache.cached(provider: .anthropic, half: .subscription) == CachedReport(report: makeReport(), fetchedAt: now))
    }

    @Test func choosingAnOrganizationStoresItAndRefreshesNow() async {
        store.values[key] = "sk"
        fetcher.listing = two
        let model = makeModel()
        await model.refresh(manual: false)

        await model.selectOrganization("org-b")

        #expect(fetcher.selectedOrganizationID == "org-b")
        #expect(fetcher.callCount == 2)
        #expect(model.status == .ready)
        #expect(model.chosenOrganization == two[1])
        #expect(model.lastFailure == nil)
        #expect(!model.scheduledRetriesBlocked)
    }

    @Test func aChoiceNoLongerListedIsNotChosen() async {
        store.values[key] = "sk"
        fetcher.listing = two
        let model = makeModel()
        await model.selectOrganization("org-b")
        #expect(model.chosenOrganization == two[1])

        fetcher.listing = [two[0], AccountOrganization(id: "org-c", name: nil)]
        await model.refresh(manual: true)

        #expect(model.status == .needsOrganization)
        #expect(model.chosenOrganization == nil)
    }

    @Test func aLoneOrganizationIsUsedWithoutAChoice() async {
        store.values[key] = "sk"
        fetcher.listing = [two[0]]
        let model = makeModel()

        await model.refresh(manual: false)

        #expect(model.status == .ready)
        #expect(model.organizations == [two[0]])
        #expect(!model.offersOrganizationChoice)
        #expect(fetcher.selectedOrganizationID == nil)
    }

    @Test(arguments: [true, false])
    func replacingOrRemovingTheCredentialForgetsTheChoice(replaced: Bool) async {
        store.values[key] = "sk"
        fetcher.listing = two
        let model = makeModel()
        await model.selectOrganization("org-a")

        store.values[key] = replaced ? "sk-other" : nil
        await model.credentialsChanged()

        #expect(fetcher.resetCount == 1)
        #expect(fetcher.selectedOrganizationID == nil)
        #expect(model.status == (replaced ? .needsOrganization : .unconfigured))
        #expect(model.organizations == (replaced ? two : []))
    }

    @Test func noCredentialAtLaunchForgetsAnyStoredChoice() {
        _ = makeModel()
        #expect(fetcher.resetCount == 1)
    }

    @Test func aFetcherWithoutOrganizationsHasNone() async {
        store.values[CredentialKey(provider: .cursor, fieldID: "cursor-sign-in")] = WebSessionCredentialStore.signedInValue
        let model = HalfViewModel(
            provider: .cursor, half: .subscription,
            fields: ProviderRegistry.descriptor(for: .cursor).subscriptionFields,
            fetcher: StubReportFetcher(result: .success(makeReport())), credentialStore: store, cache: cache
        )

        await model.refresh(manual: true)
        await model.selectOrganization("org-a")

        #expect(model.organizations.isEmpty)
        #expect(!model.offersOrganizationChoice)
        #expect(model.status == .ready)
    }
}

@Suite @MainActor struct OrganizationPickerRowTests {
    @Test func longOrganizationNamesStayWithinTheSettingsCard() async {
        let store = MemoryCredentialStore()
        store.values[CredentialKey(provider: .anthropic, fieldID: "claude-sign-in")] = "sk"
        let fetcher = StubOrganizationScopedFetcher()
        let long = String(repeating: "a very long organization name ", count: 6)
        fetcher.listing = [
            AccountOrganization(id: "org-a", name: long, detail: "Ultra"),
            AccountOrganization(id: "org-b", name: long, detail: "API"),
        ]
        let model = HalfViewModel(
            provider: .anthropic, half: .subscription,
            fields: ProviderRegistry.descriptor(for: .anthropic).subscriptionFields,
            fetcher: fetcher, credentialStore: store, cache: MemoryReportCache()
        )
        await model.selectOrganization("org-a")

        let width = NSHostingView(rootView: OrganizationPickerRow(half: model)).fittingSize.width

        // The page minus its padding and the card's.
        #expect(width <= SettingsLayout.pageWidth - 2 * SettingsLayout.padding - 24)
    }
}

@Suite @MainActor struct HalfSessionStartTests {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let store = MemoryCredentialStore()
    let cache = MemoryReportCache()
    let fetcher = StubSessionFetcher(fetchResult: .success(makeReport()))
    let key = CredentialKey(provider: .anthropic, fieldID: "claude-sign-in")

    private func makeModel(fetcher: ReportFetching? = nil, store: CredentialStoring? = nil) -> HalfViewModel {
        let now = now
        return HalfViewModel(
            provider: .anthropic, half: .subscription,
            fields: ProviderRegistry.descriptor(for: .anthropic).subscriptionFields,
            fetcher: fetcher ?? self.fetcher, credentialStore: store ?? self.store, cache: cache, now: { now }
        )
    }

    @Test func aSuccessfulStartRefreshesTheHalf() async {
        store.values[key] = "sk"
        let model = makeModel()
        #expect(model.canStartSession)

        let started = await model.startSession()
        #expect(started)
        #expect(fetcher.startCount == 1)
        #expect(fetcher.startCredentials == [["claude-sign-in": "sk"]])
        #expect(fetcher.fetchCount == 1)
        #expect(model.sessionStart == .idle)
        #expect(model.status == .ready)
    }

    @Test func aFailedStartIsShownAndNothingIsRefreshed() async {
        struct Secret: Error, CustomStringConvertible { var description: String { "sk-leaked" } }
        store.values[key] = "sk"
        fetcher.startResults = [.failure(Secret())]
        let model = makeModel()

        let started = await model.startSession()
        #expect(!started)
        #expect(model.sessionStart == .failed)
        #expect(fetcher.fetchCount == 0)
    }

    @Test func aStartFailureWithCopyShowsItUntilTheNextStart() async {
        store.values[key] = "sk"
        fetcher.startResults = [.failure(ChatGPTStartError.humanCheck), .success(())]
        let model = makeModel()

        #expect(await !model.startSession())
        #expect(model.sessionStart == .failed)
        #expect(model.sessionStartMessage == ChatGPTStartError.humanCheck.userMessage)

        #expect(await model.startSession())
        #expect(model.sessionStartMessage == nil)
    }

    @Test func aStartFailureWithoutCopyHasNoMessage() async {
        store.values[key] = "sk"
        fetcher.startResults = [.failure(FetchError.offline)]
        let model = makeModel()

        #expect(await !model.startSession())
        #expect(model.sessionStartMessage == nil)
    }

    @Test func aFailedStartLeavesTheUsageFetchAlone() async {
        store.values[key] = "sk"
        fetcher.startResults = [.failure(ChatGPTStartError.pageChanged(element: "composer"))]
        let model = makeModel()

        #expect(await !model.startSession())
        await model.refresh(manual: true)

        #expect(model.status == .ready)
        #expect(model.report != nil)
    }

    @Test func aCancelledStartReturnsToIdle() async {
        store.values[key] = "sk"
        fetcher.startResults = [.failure(CancellationError())]
        let model = makeModel()

        #expect(await !model.startSession())
        #expect(model.sessionStart == .idle)
        #expect(fetcher.fetchCount == 0)
    }

    @Test func anUnreadableKeychainFailsTheStart() async {
        let failing = FailingCredentialStore()
        failing.failsReads = true
        let model = makeModel(store: failing)

        #expect(await !model.startSession())
        #expect(model.sessionStart == .failed)
        #expect(fetcher.startCount == 0)
    }

    @Test func aStartWhileOneRunsIsIgnored() async {
        store.values[key] = "sk"
        let gate = SuspendedGate()
        fetcher.startGate = gate
        let model = makeModel()

        async let first = model.startSession()
        await Task.yield()
        #expect(model.sessionStart == .starting)
        let second = await model.startSession()
        #expect(!second)

        gate.resume()
        #expect(await first)
        #expect(fetcher.startCount == 1)
        #expect(model.sessionStart == .idle)
    }

    @Test func everyStartAttemptIsTimed() async {
        store.values[key] = "sk"
        fetcher.startResults = [.failure(FetchError.transport)]
        let model = makeModel()
        #expect(model.lastSessionStartAttempt == nil)

        await model.startSession()

        #expect(model.sessionStart == .failed)
        #expect(model.lastSessionStartAttempt == now)
    }

    @Test func aSwitchedOffHalfSendsNothing() async {
        store.values[key] = "sk"
        let model = makeModel()
        model.isEnabled = false

        #expect(await !model.startSession())
        #expect(model.sessionStart == .idle)
        #expect(fetcher.startCount == 0)
        #expect(model.lastSessionStartAttempt == nil)
    }

    @Test func aHalfThatCannotStartReturnsFalse() async {
        store.values[CredentialKey(provider: .anthropic, fieldID: "claude-sign-in")] = "sk"
        let plain = StubReportFetcher(result: .success(makeReport()))
        let model = makeModel(fetcher: plain)

        #expect(!model.canStartSession)
        #expect(await !model.startSession())
        #expect(model.sessionStart == .idle)
        #expect(plain.callCount == 0)
    }
}

@Suite @MainActor struct HalfViewModelAdoptionTests {
    let now = Date(timeIntervalSince1970: 1_000_000)
    let store = MemoryCredentialStore()
    let cache = MemoryReportCache()
    let history = MemoryUsageHistoryStore()
    let fetcher = StubReportFetcher(result: .success(makeReport()))

    private func makeModel() -> HalfViewModel {
        let now = now
        store.values[CredentialKey(provider: .cursor, fieldID: "cursor-sign-in")] = WebSessionCredentialStore.signedInValue
        return HalfViewModel(
            provider: .cursor, half: .subscription, fields: ProviderRegistry.descriptor(for: .cursor).subscriptionFields,
            fetcher: fetcher, credentialStore: store, cache: cache, history: history, now: { now }
        )
    }

    @Test func aNewerReportIsTakenAsIfFetchedHere() {
        let model = makeModel()
        let fetchedAt = now.addingTimeInterval(-60)
        let state = SharedHalfState(report: makeReport(55), fetchedAt: fetchedAt, failure: nil, rateLimitedUntil: nil, retriesBlocked: false)

        #expect(model.adopt(state))
        #expect(model.status == .ready)
        #expect(model.report == makeReport(55))
        #expect(model.lastSuccess == fetchedAt)
        #expect(!model.isStale)
        #expect(cache.cached(provider: .cursor, half: .subscription) == CachedReport(report: makeReport(55), fetchedAt: fetchedAt))
        #expect(history.recorded.count == 1)
        #expect(fetcher.callCount == 0)
    }

    @Test func anOlderStateIsIgnored() async {
        let model = makeModel()
        await model.refresh(manual: true)
        let older = SharedHalfState(report: makeReport(99), fetchedAt: now.addingTimeInterval(-1), failure: nil, rateLimitedUntil: nil, retriesBlocked: false)

        #expect(!model.adopt(older))
        #expect(model.report == makeReport())
    }

    @Test func aFailureKeepsTheReportAndBlocksLikeALocalOne() {
        let model = makeModel()
        let success = SharedHalfState(report: makeReport(20), fetchedAt: now.addingTimeInterval(-120), failure: nil, rateLimitedUntil: nil, retriesBlocked: false)
        model.adopt(success)

        let expired = SharedHalfState(
            report: makeReport(20), fetchedAt: now.addingTimeInterval(-120),
            failure: RecordedFailure(cause: .unauthorized, date: now.addingTimeInterval(-10)),
            rateLimitedUntil: nil, retriesBlocked: true
        )

        #expect(model.adopt(expired))
        #expect(model.status == .expired)
        #expect(model.report == makeReport(20))
        #expect(model.scheduledRetriesBlocked)
        #expect(model.lastFailure?.cause == .unauthorized)
    }

    @Test func aSwitchedOffHalfAdoptsNothing() {
        let model = makeModel()
        model.isEnabled = false
        let state = SharedHalfState(report: makeReport(55), fetchedAt: now, failure: nil, rateLimitedUntil: nil, retriesBlocked: false)

        #expect(!model.adopt(state))
        #expect(model.report == nil)
    }

    @Test func theSharedStateRoundTripsThroughJSON() throws {
        let state = SharedHalfState(
            report: makeReport(30), fetchedAt: now,
            failure: RecordedFailure(cause: .rateLimited(until: now.addingTimeInterval(60)), date: now),
            rateLimitedUntil: now.addingTimeInterval(60), retriesBlocked: false
        )
        let data = try JSONEncoder().encode(state)

        #expect(try JSONDecoder().decode(SharedHalfState.self, from: data) == state)
    }

    @Test func aFailureAboutThisMacIsNotShared() {
        func state(_ cause: RefreshFailure) -> SharedHalfState {
            SharedHalfState(report: nil, fetchedAt: nil, failure: RecordedFailure(cause: cause, date: now), rateLimitedUntil: nil, retriesBlocked: false)
        }

        #expect(!state(.offline).isShareable)
        #expect(!state(.keychain).isShareable)
        #expect(state(.unauthorized).isShareable)
        #expect(state(.httpStatus(500)).isShareable)
    }
}
