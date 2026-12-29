import FastioControlKit
import Foundation
import Testing
@testable import Fastio

/// Synthetic and offline: no socket, network, store or app state.
struct AgentConsentTests {
    private let profile = UUID()

    // MARK: Legacy migration

    @Test func legacyRecordsKeepTheOldWireFormatAndDropBadEntries() throws {
        let good = UUID(), other = UUID(), third = UUID()
        let file = """
        {"\(good.uuidString)":"control","\(other.uuidString)":{"access":"read","costly":true},
         "\(third.uuidString)":{"access":"root"},"not-a-uuid":"control","\(UUID().uuidString)":7}
        """
        let records = AgentLegacyRecord.decodeAll(Data(file.utf8))
        #expect(records.count == 2)
        #expect(records[good.uuidString] == AgentLegacyRecord(access: .control))
        #expect(records[other.uuidString] == AgentLegacyRecord(access: .read, costly: true))
        #expect(AgentLegacyRecord.decodeAll(Data("[1]".utf8)).isEmpty)
        #expect(AgentLegacyRecord.decodeAll(Data(repeating: 32, count: 70_000)).isEmpty)

        let plain = try JSONEncoder().encode([good.uuidString: AgentLegacyRecord(access: .control)])
        #expect(String(decoding: plain, as: UTF8.self) == "{\"\(good.uuidString)\":\"control\"}")
        // The file the previous build wrote still decodes.
        let old = try JSONEncoder().encode([good.uuidString: AgentAccess.read])
        #expect(AgentLegacyRecord.decodeAll(old)[good.uuidString]?.access == .read)
    }

    @Test(arguments: [AgentAccess.off, .read, .control])
    func legacyRecordsNeverGrantCostlyOutsideAnIsolatedStore(_ access: AgentAccess) {
        let record = AgentLegacyRecord(access: access, costly: true)
        #expect(record.migrated(isolatedStore: false) == AgentLegacyRecord(access: access))
        #expect(record.migrated(isolatedStore: true).costly == (access == .control))
        #expect(AgentLegacyRecord(access: access).migrated(isolatedStore: true).costly == false)
    }

    // MARK: Grant scope

    @Test func costlyIsOnlyEverPartOfFullControl() {
        let now = ContinuousClock.now
        #expect(AgentGrant(profile: profile, access: .control, duration: .hour, costly: true, now: now).costly)
        #expect(!AgentGrant(profile: profile, access: .read, duration: .hour, costly: true, now: now).costly)
        #expect(!AgentGrant(profile: profile, access: .control, duration: .hour, now: now).costly)
        let grant = AgentGrant(profile: profile, access: .read, duration: .quarterHour, now: now)
        #expect(grant.remaining(now: now) == 900)
        #expect(grant.remaining(now: now + .seconds(1000)) == 0)
        #expect(AgentGrant(profile: profile, access: .read, duration: .session).remaining() == nil)
    }

    @Test func catalogueMarksCostlyCommandsAndOnlyThose() throws {
        let costly = ControlCatalog.entries.filter(\.costly).map(\.name)
        #expect(costly == ["downloads.add"])
        let entry = try #require(ControlCatalog.byName["downloads.add"])
        #expect(entry.access == .control)
        #expect(entry.manifest["costly"] as? Bool == true)
        #expect(entry.brief.contains("[control,costly]"))
        #expect(ControlCatalog.byName["sources.list"]?.manifest["costly"] == nil)
        #expect(ControlCatalog.byName["sources.list"]?.brief.contains("costly") == false)
        for entry in ControlCatalog.entries {
            #expect(JSONSerialization.isValidJSONObject(entry.manifest), "\(entry.name)")
            #expect(!entry.brief.contains("\n"), "\(entry.name)")
        }
    }

    // MARK: Reviews

    @Test func aReviewIsSingleUseProfileBoundAndChoiceBound() throws {
        var ledger = AgentReviewLedger()
        let now = ContinuousClock.now
        let token = ledger.issue(fingerprint: "a", profile: profile, now: now)
        #expect(token.hasPrefix("r") && token.count == 21)
        #expect(AgentRedactor.clean(token) == token, "tokens must survive redaction")
        try ledger.redeem(token, fingerprint: "a", profile: profile, now: now + .seconds(119))
        #expect(code { try ledger.redeem(token, fingerprint: "a", profile: profile, now: now) } == .stale)

        let wrongChoice = ledger.issue(fingerprint: "a", profile: profile, now: now)
        #expect(code { try ledger.redeem(wrongChoice, fingerprint: "b", profile: profile, now: now) } == .invalidArgument)
        #expect(code { try ledger.redeem(wrongChoice, fingerprint: "a", profile: profile, now: now) } == .stale,
                "a failed attempt spends the token")

        let otherProfile = ledger.issue(fingerprint: "a", profile: profile, now: now)
        #expect(code { try ledger.redeem(otherProfile, fingerprint: "a", profile: UUID(), now: now) } == .denied)
        let lost = ledger.issue(fingerprint: "a", profile: profile, now: now)
        #expect(code { try ledger.redeem(lost, fingerprint: "a", profile: nil, now: now) } == .denied)

        let late = ledger.issue(fingerprint: "a", profile: profile, now: now)
        #expect(code { try ledger.redeem(late, fingerprint: "a", profile: profile, now: now + .seconds(120)) } == .stale)
        #expect(code { try ledger.redeem("r00000000000000000000", fingerprint: "a", profile: profile, now: now) } == .stale)
    }

    @Test func reviewsStayBoundedAndAReReviewReplacesTheOldToken() throws {
        var ledger = AgentReviewLedger()
        let now = ContinuousClock.now
        let first = ledger.issue(fingerprint: "same", profile: profile, now: now)
        let second = ledger.issue(fingerprint: "same", profile: profile, now: now)
        #expect(first != second)
        #expect(ledger.count == 1)
        #expect(code { try ledger.redeem(first, fingerprint: "same", profile: profile, now: now) } == .stale)
        let tokens = (0..<20).map { ledger.issue(fingerprint: "f\($0)", profile: profile, now: now) }
        #expect(ledger.count == AgentReviewLedger.capacity)
        #expect(code { try ledger.redeem(tokens[0], fingerprint: "f0", profile: profile, now: now) } == .stale)
        try ledger.redeem(tokens[19], fingerprint: "f19", profile: profile, now: now)
        // Expired reviews are dropped on the next issue, without any timer.
        _ = ledger.issue(fingerprint: "late", profile: profile, now: now + .seconds(500))
        #expect(ledger.count == 1)
    }

    // MARK: Listed choices

    @Test func choicesAreShortTokensThatExpireAndStayWithTheirProfile() throws {
        var book = AgentChoiceBook<String, Int>()
        let now = ContinuousClock.now
        let number = book.store([10, 20, 30], context: "movie", profile: profile, now: now)
        let token = AgentChoiceBook<String, Int>.token(listing: number, index: 1)
        #expect(token == "s\(number).2")
        let hit = try book.lookup(token, profile: profile, now: now + .seconds(599))
        #expect(hit.row == 20 && hit.context == "movie")
        #expect(code { try book.lookup(token, profile: profile, now: now + .seconds(600)) } == .stale)
        #expect(code { try book.lookup(token, profile: UUID(), now: now) } == .stale)
        #expect(code { try book.lookup("s\(number).9", profile: profile, now: now) } == .notFound)
        for bad in ["", "s", "s1", "x1.1", "s1.0", "s1.-1", "s1.1.1", "s.1", "https://example.invalid/a"] {
            #expect(code { try book.lookup(bad, profile: profile, now: now) } == .invalidArgument, "\(bad)")
        }
        for _ in 0..<3 { _ = book.store([1], context: "later", profile: profile, now: now) }
        #expect(code { try book.lookup(token, profile: profile, now: now) } == .stale, "replaced by newer listings")
        let big = book.store(Array(0..<500), context: "big", profile: profile, now: now)
        #expect(code { try book.lookup("s\(big).201", profile: profile, now: now) } == .notFound)
        #expect(try book.lookup("s\(big).200", profile: profile, now: now).row == 199)
        book.removeAll()
        #expect(book.isEmpty)
    }

    private func code<T>(_ body: () throws -> T) -> AgentErrorCode? {
        do { _ = try body(); return nil } catch { return (error as? AgentError)?.code }
    }
}
