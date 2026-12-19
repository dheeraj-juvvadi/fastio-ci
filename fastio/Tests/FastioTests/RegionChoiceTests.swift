import Foundation
import Testing
@testable import Fastio

/// Scripted replies only. The recorder deliberately keeps no headers,
/// credentials, URLs returned by TorBox or raw response bodies.
private actor RegionWire {
    struct Reply: Sendable {
        let json: String
        var status: Int = 200
        var otherOrigin = false

        static let choices = Reply(json: """
        {"success":true,"data":[
          {"name":"First","region":"one","domain":"https://nexus-4.eu.tb-cdn.pw","closest":true},
          {"name":"Next","region":"TWO","domain":"https://nexus-2.apac.tb-cdn.pw","url":"https://unused.invalid/test"}
        ]}
        """)
        static let account = Reply(json: #"{"success":true,"data":{"id":7,"settings":{"cdn_selection":"one"}}}"#)
        static let updated = Reply(json: #"{"success":true,"data":{"id":7,"settings":{"cdn_selection":"TWO"}}}"#)
        static let other = Reply(json: #"{"success":true,"data":{"id":8,"settings":{"cdn_selection":"one"}}}"#)
        static let empty = Reply(json: #"{"success":true,"data":[]}"#)
        static let saved = Reply(json: #"{"success":true}"#)
    }

    struct Call: Sendable {
        let method: String
        let path: String
        let query: String?
        let privateRequest: Bool
        let authorized: Bool
        let body: [String: String]?
        let hasBody: Bool
        let json: Bool

        init(_ request: URLRequest) {
            method = request.httpMethod ?? ""
            path = request.url?.path ?? ""
            query = request.url?.query
            privateRequest = request.url?.scheme == "https" && request.url?.host == "api.torbox.app"
                && request.url?.user == nil && request.url?.password == nil && request.url?.fragment == nil
                && !request.httpShouldHandleCookies && request.cachePolicy == .reloadIgnoringLocalCacheData
                && request.value(forHTTPHeaderField: "Cache-Control") == "no-store"
            authorized = request.value(forHTTPHeaderField: "Authorization") != nil
            hasBody = request.httpBody != nil
            body = request.httpBody.flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
            json = request.value(forHTTPHeaderField: "Content-Type") == "application/json"
        }
    }

    private let replies: [Reply]
    private let after: @MainActor @Sendable (Int) async -> Void
    private(set) var calls = [Call]()

    init(_ replies: [Reply], after: @escaping @MainActor @Sendable (Int) async -> Void = { _ in }) {
        self.replies = replies
        self.after = after
    }

    nonisolated var client: TorBoxRegionClient {
        TorBoxRegionClient(fetch: { request, current in
            guard await current() else { throw TorBoxRegionError.changed }
            return try await self.receive(request)
        })
    }

    private func receive(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let index = calls.count
        calls.append(Call(request))
        guard replies.indices.contains(index), let origin = request.url else { throw URLError(.badURL) }
        let reply = replies[index]
        await after(index + 1)
        if reply.status == -1 { throw URLError(.notConnectedToInternet) }
        let url = reply.otherOrigin ? URL(string: "https://other.invalid/")! : origin
        guard let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil)
        else { throw URLError(.badServerResponse) }
        return (Data(reply.json.utf8), response)
    }
}

@MainActor private final class RegionGate {
    weak var model: RegionChoiceModel?
    var permitted = true
}

struct RegionChoiceTests {
    private let profile = UUID()
    private let settings = DebridSettings(enabled: true, torboxAPIKey: "synthetic-only")
    private var scope: TorBoxRegionScope {
        TorBoxRegionScope(profile: profile, owner: "test", settings: settings)!
    }

    @Test @MainActor func defaultOffAndUnavailableContextsDoNotContactProvider() async {
        let wire = RegionWire([])
        let model = RegionChoiceModel(client: wire.client)
        #expect(model.phase == .idle)
        #expect(model.listing == nil)
        #expect(model.pending == nil)
        model.propose("TWO", scope: scope)
        #expect(model.pending == nil)
        await model.check(scope: scope, key: settings.torboxAPIKey, current: { false })
        await model.check(scope: scope, key: "different", current: { true })
        let requests = await wire.calls
        #expect(requests.isEmpty)
        #expect(model.phase == .idle)
        var evaluated = false
        func readScope() -> TorBoxRegionScope {
            evaluated = true
            return scope
        }
        let offline = RegionChoiceAccess(offline: true, playing: false, scope: readScope())
        let playing = RegionChoiceAccess(offline: false, playing: true, scope: readScope())
        #expect(offline == .offline)
        #expect(playing == .playing)
        #expect(!evaluated)
    }

    @Test func onlyTheActiveOwnerProfileAndProviderMayUseTheKey() {
        let invalid = [
            DebridSettings(enabled: false, torboxAPIKey: "synthetic-only"),
            DebridSettings(enabled: true, providerID: "realdebrid", torboxAPIKey: "synthetic-only"),
            DebridSettings(enabled: true, torboxAPIKey: "   "),
            DebridSettings(enabled: true, torboxAPIKey: "fixture\nheader")
        ]
        for value in invalid {
            let candidate = TorBoxRegionScope(profile: profile, owner: "test", settings: value)
            #expect(candidate == nil)
        }
        #expect(TorBoxRegionScope(profile: nil, owner: "test", settings: settings) == nil)
        #expect(TorBoxRegionScope(profile: profile, owner: nil, settings: settings) == nil)
        #expect(TorBoxRegionScope(profile: profile, owner: "second", settings: settings) != scope)
        #expect(TorBoxRegionScope(profile: UUID(), owner: "test", settings: settings) != scope)
        #expect(!scope.accepts("another"))
    }

    @Test @MainActor func checkAndCancelAreReadOnlyAndNeverInventASelection() async throws {
        let wire = RegionWire([.choices, .account])
        let model = RegionChoiceModel(client: wire.client)
        await model.check(scope: scope, key: settings.torboxAPIKey, current: { true })
        #expect(model.listing?.currentLabel == "First")
        for code in ["one", "ONE", "two", "auto", "Next", "unlisted"] {
            model.propose(code, scope: scope)
            #expect(model.pending == nil)
        }
        model.propose("TWO", scope: scope)
        let proposal = try #require(model.pending)
        model.cancel()
        await model.confirm(proposal, scope: scope, key: settings.torboxAPIKey, current: { true })
        let calls = await wire.calls
        #expect(calls.count == 2)
        #expect(calls.allSatisfy { $0.method == "GET" && !$0.hasBody })
        #expect(model.listing?.account.selection == "one")
        #expect(model.phase == .loaded)
    }

    @Test @MainActor func confirmedChangeChecksAgainSendsOnlyTheReturnedCodeAndReadsBack() async throws {
        let wire = RegionWire([.choices, .account, .choices, .account, .saved, .updated])
        let model = RegionChoiceModel(client: wire.client)
        await model.check(scope: scope, key: settings.torboxAPIKey, current: { true })
        model.propose("TWO", scope: scope)
        let proposal = try #require(model.pending)
        await model.confirm(proposal, scope: scope, key: settings.torboxAPIKey, current: { true })
        await model.confirm(proposal, scope: scope, key: settings.torboxAPIKey, current: { true })
        #expect(model.phase == .saved)
        #expect(model.listing?.account.selection == "TWO")
        #expect(model.pending == nil)
        let calls = await wire.calls
        let paths = calls.map(\.path)
        let methods = calls.map(\.method)
        let auth = calls.map(\.authorized)
        let queries = calls.map(\.query)
        let publicPath = "/v1/api/speedtest"
        let accountPath = "/v1/api/user/me"
        let writePath = "/v1/api/user/settings/editsettings"
        let expectedPaths = [publicPath, accountPath, publicPath, accountPath, writePath, accountPath]
        let expectedQueries: [String?] = [nil, "settings=true", nil, "settings=true", nil, "settings=true"]
        #expect(paths == expectedPaths)
        #expect(methods == ["GET", "GET", "GET", "GET", "PUT", "GET"])
        #expect(auth == [false, true, false, true, true, true])
        #expect(queries == expectedQueries)
        let everyRequestIsPrivate = calls.allSatisfy { $0.privateRequest }
        #expect(everyRequestIsPrivate)
        let bodies = calls.filter(\.hasBody)
        #expect(bodies.count == 1)
        #expect(bodies.first?.json == true)
        #expect(bodies.first?.body == ["cdn_selection": "TWO"])
    }

    @Test @MainActor func changedLocalScopeOrKeyDropsTheConfirmationBeforeIO() async throws {
        let changed = DebridSettings(enabled: true, torboxAPIKey: "new-key")
        let contexts = [
            TorBoxRegionScope(profile: UUID(), owner: "test", settings: settings)!,
            TorBoxRegionScope(profile: profile, owner: "other", settings: settings)!,
            TorBoxRegionScope(profile: profile, owner: "test", settings: changed)!,
            scope
        ]
        for other in contexts {
            let wire = RegionWire([.choices, .account])
            let model = RegionChoiceModel(client: wire.client)
            await model.check(scope: scope, key: settings.torboxAPIKey, current: { true })
            model.propose("TWO", scope: scope)
            let proposal = try #require(model.pending)
            await model.confirm(proposal, scope: other, key: changed.torboxAPIKey, current: { true })
            let requests = await wire.calls
            #expect(requests.count == 2)
            #expect(model.pending == nil)
            #expect(model.listing == nil)
        }
    }

    @Test @MainActor func changedRemoteAccountPreferenceOrEligibilityBlocksWrites() async throws {
        let renamed = RegionWire.Reply(json: #"{"success":true,"data":[{"name":"Changed","region":"TWO"}]}"#)
        let cases: [[RegionWire.Reply]] = [[.choices, .other], [.choices, .updated], [.empty, .account], [renamed, .account]]
        for replies in cases {
            let wire = RegionWire([.choices, .account] + replies)
            let model = RegionChoiceModel(client: wire.client)
            await model.check(scope: scope, key: settings.torboxAPIKey, current: { true })
            model.propose("TWO", scope: scope)
            let proposal = try #require(model.pending)
            await model.confirm(proposal, scope: scope, key: settings.torboxAPIKey, current: { true })
            let requests = await wire.calls
            #expect(requests.count == 4)
            #expect(requests.allSatisfy { $0.method == "GET" })
            #expect(model.phase == .failed(.changed))
            #expect(model.listing == nil)
        }
    }

    @Test @MainActor func startingPlaybackDuringPreflightPreventsWrite() async throws {
        let gate = RegionGate()
        let wire = RegionWire([.choices, .account, .choices, .account]) { index in
            if index == 4 { gate.permitted = false }
        }
        let model = RegionChoiceModel(client: wire.client)
        await model.check(scope: scope, key: settings.torboxAPIKey, current: { gate.permitted })
        model.propose("TWO", scope: scope)
        let proposal = try #require(model.pending)
        await model.confirm(proposal, scope: scope, key: settings.torboxAPIKey, current: { gate.permitted })
        let requests = await wire.calls
        #expect(requests.count == 4)
        #expect(requests.allSatisfy { $0.method == "GET" })
        #expect(model.phase == .idle)
        #expect(model.listing == nil)
    }

    @Test @MainActor func aLateAccountReadCannotOverwriteANewerCheck() async {
        let gate = RegionGate()
        let selected = scope
        let key = settings.torboxAPIKey
        let wire = RegionWire([.choices, .account, .choices, .updated]) { index in
            guard index == 2, let model = gate.model else { return }
            model.reset()
            await model.check(scope: selected, key: key, current: { true })
        }
        let model = RegionChoiceModel(client: wire.client)
        gate.model = model
        await model.check(scope: selected, key: key, current: { true })
        let requests = await wire.calls
        #expect(requests.count == 4)
        #expect(model.listing?.account.selection == "TWO")
        #expect(model.phase == .loaded)
    }

    @Test @MainActor func rejectedOrUncertainWriteNeverRetriesOrReportsSuccess() async throws {
        let another = RegionWire.Reply(json: #"{"success":true,"data":{"id":8,"settings":{"cdn_selection":"TWO"}}}"#)
        let offline = RegionWire.Reply(json: "", status: -1)
        let cases: [([RegionWire.Reply], TorBoxRegionError)] = [
            ([.saved, .account], .unconfirmed), ([.saved, another], .unconfirmed),
            ([.saved, offline], .unconfirmed), ([offline], .unconfirmed),
            ([.init(json: #"{"success":false}"#)], .rejected),
            ([.init(json: "{}", status: 429)], .limited)
        ]
        for (replies, error) in cases {
            let wire = RegionWire([.choices, .account, .choices, .account] + replies)
            let model = RegionChoiceModel(client: wire.client)
            await model.check(scope: scope, key: settings.torboxAPIKey, current: { true })
            model.propose("TWO", scope: scope)
            let proposal = try #require(model.pending)
            await model.confirm(proposal, scope: scope, key: settings.torboxAPIKey, current: { true })
            let requests = await wire.calls
            let writes = requests.filter { $0.method == "PUT" }
            #expect(writes.count == 1)
            #expect(requests.count == 4 + replies.count)
            #expect(model.phase == .failed(error))
            #expect(model.listing == nil)
            #expect(model.pending == nil)
        }
    }

    @Test @MainActor func emptyListNullAndUnlistedPreferencesNeverSelectTheFirstRegion() async {
        let none = RegionWire.Reply(json: #"{"success":true,"data":{"id":7,"settings":{"cdn_selection":null}}}"#)
        let old = RegionWire.Reply(json: #"{"success":true,"data":{"id":7,"settings":{"cdn_selection":"prior"}}}"#)
        let wire = RegionWire([.empty, .account, .choices, none, .choices, old])
        let model = RegionChoiceModel(client: wire.client)
        await model.check(scope: scope, key: settings.torboxAPIKey, current: { true })
        #expect(model.listing?.regions.isEmpty == true)
        #expect(model.listing?.currentLabel == "one")
        model.propose("TWO", scope: scope)
        #expect(model.pending == nil)
        await model.check(scope: scope, key: settings.torboxAPIKey, current: { true })
        #expect(model.listing != nil)
        #expect(model.listing?.account.selection == nil)
        #expect(model.pending == nil)
        await model.check(scope: scope, key: settings.torboxAPIKey, current: { true })
        #expect(model.listing?.currentLabel == "prior")
        #expect(model.pending == nil)
        let requests = await wire.calls
        #expect(requests.allSatisfy { $0.method == "GET" })
    }

    @Test @MainActor func malformedOrUntrustedResponsesFailClosed() async {
        let conflict = RegionWire.Reply(json: """
        {"success":true,"data":[{"name":"First","region":"one"},{"name":"Other","region":"ONE"}]}
        """)
        let missing = RegionWire.Reply(json: #"{"success":true,"data":{"id":7,"settings":{}}}"#)
        let cases: [([RegionWire.Reply], TorBoxRegionError)] = [
            ([conflict], .invalidResponse), ([.choices, missing], .invalidResponse),
            ([.init(json: String(repeating: " ", count: 512 * 1024 + 1))], .invalidResponse),
            ([.init(json: "{}", otherOrigin: true)], .invalidResponse),
            ([.init(json: "", status: -1)], .offline), ([.choices, .init(json: "{}", status: 401)], .denied)
        ]
        for (replies, error) in cases {
            let wire = RegionWire(replies)
            let model = RegionChoiceModel(client: wire.client)
            await model.check(scope: scope, key: settings.torboxAPIKey, current: { true })
            let requests = await wire.calls
            #expect(model.phase == .failed(error))
            #expect(model.listing == nil)
            #expect(requests.count == replies.count)
            #expect(requests.allSatisfy { $0.method == "GET" })
        }
    }

    @Test func measuredRowsAreFastestFirstWithZeroBeforeUnknownAndNoHostGuesses() throws {
        let slow = try #require(TorBoxRegion(code: "A", name: "First", domain: "https://nexus-4.eu.tb-cdn.pw"))
        let fast = try #require(TorBoxRegion(code: "B", name: "Next", domain: "https://nexus-2.apac.tb-cdn.pw/"))
        let other = try #require(TorBoxRegion(code: "C", name: "Another", domain: "https://edge.eu.tb-cdn.pw"))
        let none = try #require(TorBoxRegion(code: "D", name: "Another", domain: nil))
        let slowID = try #require(slow.server)
        let fastID = try #require(fast.server)
        let readings: [ConnectionLedgerReport.Server] = [
            .init(id: slowID, mbps: 0, count: 4, current: true),
            .init(id: fastID, mbps: 40, count: 2, current: false),
            .init(id: PlaybackSpeedServer(host: "edge.eu.tb-cdn.pw"), mbps: 90, count: 7, current: false)
        ]
        let rows = RegionChoiceRow.sorted([none, other, slow, fast], servers: readings)
        let ids = rows.map(\.id)
        #expect(ids == ["B", "A", "C", "D"])
        #expect(rows.first?.reading?.count == 2)
        #expect(rows.first?.reading?.mbps == 40)
        #expect(rows.last?.reading == nil)
        let duplicate = try #require(TorBoxRegion(code: "E", name: "Alias", domain: "https://nexus-4.eu.tb-cdn.pw"))
        let ambiguous = RegionChoiceRow.sorted([slow, duplicate], servers: readings)
        #expect(ambiguous.allSatisfy { $0.reading == nil })
        let badDomains = [
            "nexus-4.eu.tb-cdn.pw", "https://nexus-04.eu.tb-cdn.pw", "https://nexus-4.eu.tb-cdn.pw/extra",
            "https://nexus-4.eu.tb-cdn.pw?x", "https://nexus-4.eu.tb-cdn.pw.other.invalid",
            "https://user@nexus-4.eu.tb-cdn.pw", "https://nexus-4.eu.tb-cdn.pw:443", "https://nexus-4.xy.tb-cdn.pw"
        ]
        for domain in badDomains {
            let choice = try #require(TorBoxRegion(code: "F", name: "Another", domain: domain))
            #expect(choice.server == nil)
        }
        #expect(TorBoxRegion(code: "unsafe/url", name: "Name", domain: nil) == nil)
        #expect(TorBoxRegion(code: "ok", name: "https://unused.invalid", domain: nil) == nil)
    }
}
