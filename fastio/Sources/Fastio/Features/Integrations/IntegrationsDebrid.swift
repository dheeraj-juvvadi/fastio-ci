import Observation
import SwiftUI

/// A saved key is configuration, not a validated plan. Keep only measured
/// fields from the normal Cloud, account and stream paths. No extra requests.
struct IntegrationsDebridFacts: Equatable, Sendable {
    enum Validation: Equatable, Sendable { case unknown, accepted, rejected, unavailable }

    var validation = Validation.unknown
    var plan: String?
    var expiry: Date?
    var bytes: Int64?
    var active: Int?
    var capacity: Int?
    var cached: Int?
    var checked: Int?

    var usage: String? {
        var parts = [String]()
        if let bytes, bytes >= 0 { parts.append(DownloadFormat.bytes(bytes) + " all time") }
        if let active, active >= 0 {
            if let capacity, capacity >= active && capacity > 0 {
                parts.append("\(active) of \(capacity) slots active")
            } else {
                parts.append("\(active) active")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var cache: String? {
        guard let checked, let cached, checked > 0, (0...checked).contains(cached) else { return nil }
        return "\(cached) of \(checked) cached on the last check"
    }

    func planFact(now: Date, calendar: Calendar = .current) -> String? {
        var parts = [String]()
        if let plan, !plan.isEmpty { parts.append(plan) }
        if let expiry, plan != "Free" {
            let date = expiry.formatted(date: .abbreviated, time: .omitted)
            parts.append(expiry <= now ? "Expired \(date)" : "Expires \(date)")
            if expiry > now, let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                                                 to: calendar.startOfDay(for: expiry)).day, days > 0 {
                parts.append(days == 1 ? "1 day" : "\(days) days")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

@Observable @MainActor
final class IntegrationsDebridDiagnostics {
    static let shared = IntegrationsDebridDiagnostics()
    private struct Sample: Equatable {
        let scope: CloudLibraryScope
        var facts: IntegrationsDebridFacts
    }
    private var samples: [UUID: Sample] = [:]

    func facts(for scope: CloudLibraryScope) -> IntegrationsDebridFacts {
        guard let profile = scope.profile, let sample = samples[profile], sample.scope == scope else { return .init() }
        return sample.facts
    }

    func validated(_ account: DebridAccount, scope: CloudLibraryScope) {
        update(scope) { facts in
            facts.validation = .accepted
            facts.plan = account.planName
            facts.expiry = account.premiumExpiresAt
            facts.bytes = account.downloadedBytes
        }
    }

    func observed(_ board: CloudBoard, scope: CloudLibraryScope) {
        guard scope.account(for: .torbox) != nil else { return }
        update(scope) { facts in
            switch board.extras.account {
            case .available(let account):
                facts.validation = .accepted
                facts.plan = account.planName
                facts.expiry = account.expiry
                facts.bytes = account.lifetimeBytes
                facts.capacity = board.slots.capacity
                facts.active = board.slots.incomplete ? nil : board.slots.used
            case .unauthorized, .unavailable:
                facts.validation = board.extras.account == .unauthorized ? .rejected : .unavailable
                facts.plan = nil
                facts.expiry = nil
                facts.bytes = nil
                facts.active = nil
                facts.capacity = nil
            case .disconnected:
                return
            }
        }
    }

    func checked(_ verified: [String: Bool], scope: CloudLibraryScope) {
        guard !verified.isEmpty else { return }
        update(scope) { facts in
            facts.checked = verified.count
            facts.cached = verified.values.count { $0 }
        }
    }

    func clear(profile: UUID) {
        if samples[profile] != nil { samples.removeValue(forKey: profile) }
    }

    private func update(_ scope: CloudLibraryScope, _ edit: (inout IntegrationsDebridFacts) -> Void) {
        guard let profile = scope.profile else { return }
        var sample = Sample(scope: scope, facts: facts(for: scope))
        edit(&sample.facts)
        if sample != samples[profile] { samples[profile] = sample }
    }
}

struct IntegrationsDebridSection: View {
    let profile: UUID?
    let open: () -> Void
    @ObservedObject private var debrid = DebridStore.shared
    @Environment(\.integrationsFixture) private var fixture

    var body: some View {
        let configured = debrid.settings.cloudProviders
        let captured = SnapshotHarness.isActive ? fixture?.torBox : nil
        let hasTorBox = captured != nil || configured.contains(.torbox)
        let scope = CloudLibraryScope(profile: profile, settings: debrid.settings)
        let facts = captured ?? (hasTorBox ? IntegrationsDebridDiagnostics.shared.facts(for: scope) : .init())
        let extra = configured.contains(.premiumize)
        VStack(alignment: .leading, spacing: 0) {
            IntegrationsHeading(title: "Debrid", count: extra ? 2 : 1) {
                Button("Sources › Accounts", action: open).buttonStyle(.plain)
            }
            torbox(facts, configured: hasTorBox)
            if hasTorBox {
                IntegrationsRow(title: "Downloaded", fact: facts.usage ?? "No usage reported yet") { EmptyView() }
                IntegrationsRow(title: "Cached results", fact: facts.cache ?? "No cache check yet") { EmptyView() }
            }
            if extra {
                IntegrationsRow(title: "Premiumize", initial: "P", fact: "Cloud files") {
                    IntegrationsStatus("Configured", .on)
                    Button("Manage", action: open).buttonStyle(.plain)
                        .accessibilityLabel("Manage Premiumize")
                }
            }
        }
        .id("Connected Services")
    }

    private func torbox(_ facts: IntegrationsDebridFacts, configured: Bool) -> some View {
        let rejected = facts.validation == .rejected
        let expired = facts.expiry.map { $0 <= Date.now && facts.plan != "Free" } == true
        let fact = facts.planFact(now: .now) ?? (configured ? "Manage to check your plan" : "Resolve playable links")
        return IntegrationsRow(title: "TorBox", initial: "T", fact: fact, selected: rejected) {
            if !configured {
                IntegrationsStatus("Not connected", .off)
                Button("Connect…", action: open).accessibilityLabel("Connect TorBox")
            } else if rejected {
                IntegrationsStatus("Access denied", .issue)
                Button("Check key", action: open).accessibilityLabel("Check TorBox key")
            } else {
                if expired { IntegrationsStatus("Plan expired", .issue) }
                else if facts.validation == .unavailable { IntegrationsStatus("Check failed", .issue) }
                else if !debrid.settings.enabled && !(SnapshotHarness.isActive && fixture?.torBox != nil) {
                    IntegrationsStatus("Resolver off", .off)
                }
                else if facts.validation == .accepted { IntegrationsStatus("Connected", .on) }
                else { IntegrationsStatus("Configured", .on) }
                Button("Manage", action: open).buttonStyle(.plain)
                    .foregroundStyle(SettingsLedgerStyle.secondary)
                    .accessibilityLabel("Manage TorBox")
            }
        }
    }
}
