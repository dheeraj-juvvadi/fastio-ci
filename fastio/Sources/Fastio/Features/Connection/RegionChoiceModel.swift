import Foundation
import Observation

enum RegionChoiceAccess: Equatable {
    case offline, playing, unavailable
    case ready(TorBoxRegionScope)

    init(offline: Bool, playing: Bool, scope: @autoclosure () -> TorBoxRegionScope?) {
        if offline { self = .offline }
        else if playing { self = .playing }
        else if let value = scope() { self = .ready(value) }
        else { self = .unavailable }
    }
}

/// A speed belongs to an exact endpoint in this profile and date range.
/// Never match a city, a partial hostname, or a region code on its own.
struct RegionChoiceRow: Identifiable, Equatable {
    let choice: TorBoxRegion
    let reading: ConnectionLedgerReport.Server?
    var id: String { choice.id }

    static func sorted(_ choices: [TorBoxRegion], servers: [ConnectionLedgerReport.Server]) -> [Self] {
        let endpoints = Dictionary(grouping: choices.compactMap(\.server), by: { $0 })
        let readings = Dictionary(grouping: servers, by: \.id)
        let rows = choices.map { choice -> Self in
            guard let endpoint = choice.server, endpoints[endpoint]?.count == 1,
                  let matches = readings[endpoint], matches.count == 1, let match = matches.first,
                  match.count > 0, let speed = match.mbps, speed.isFinite, speed >= 0
            else { return Self(choice: choice, reading: nil) }
            return Self(choice: choice, reading: match)
        }
        return rows.sorted { lhs, rhs in
            let left = lhs.reading?.mbps ?? -1
            let right = rhs.reading?.mbps ?? -1
            if left != right { return left > right }
            if lhs.choice.name != rhs.choice.name { return lhs.choice.name < rhs.choice.name }
            return lhs.id < rhs.id
        }
    }
}

/// There is no startup load, polling, stored preference or automatic selection.
/// The UI supplies a fresh, short-lived credential for each explicit action.
@Observable @MainActor
final class RegionChoiceModel {
    enum Phase: Equatable {
        case idle, checking, loaded, saving, saved
        case failed(TorBoxRegionError)

        var busy: Bool { self == .checking || self == .saving }
    }

    private(set) var phase = Phase.idle
    private(set) var listing: TorBoxRegionListing?
    private(set) var pending: TorBoxRegionProposal?
    private let client: TorBoxRegionClient
    @ObservationIgnored private var generation = UUID()

    init(client: TorBoxRegionClient = .init()) {
        self.client = client
    }

    func reset() {
        generation = UUID()
        listing = nil
        pending = nil
        phase = .idle
    }

    func check(scope: TorBoxRegionScope, key: String, current: @escaping TorBoxRegionClient.Current) async {
        guard !phase.busy else { return }
        await run(nil, scope: scope, key: key, current: current)
    }

    func propose(_ code: String, scope: TorBoxRegionScope) {
        guard !phase.busy, let listing, listing.scope == scope else { return }
        pending = TorBoxRegionProposal(listing: listing, code: code)
    }

    func cancel() {
        pending = nil
    }

    func confirm(_ proposal: TorBoxRegionProposal, scope: TorBoxRegionScope,
                 key: String, current: @escaping TorBoxRegionClient.Current) async {
        guard !phase.busy, pending == proposal, listing == proposal.listing else { return }
        guard proposal.listing.scope == scope else { reset(); return }
        await run(proposal, scope: scope, key: key, current: current)
    }

    private func run(_ proposal: TorBoxRegionProposal?, scope: TorBoxRegionScope, key: String,
                     current: @escaping TorBoxRegionClient.Current) async {
        reset()
        guard !Task.isCancelled, scope.accepts(key), current() else { return }
        phase = proposal == nil ? .checking : .saving
        let ticket = generation
        let valid: TorBoxRegionClient.Current = { [weak self] in
            self?.generation == ticket && current()
        }
        do {
            let result: TorBoxRegionListing
            if let proposal {
                result = try await client.apply(proposal, key: key, current: valid)
            } else {
                result = try await client.load(scope: scope, key: key, current: valid)
            }
            guard ticket == generation else { return }
            guard !Task.isCancelled, current(), result.scope == scope else { reset(); return }
            listing = result
            phase = proposal == nil ? .loaded : .saved
        } catch {
            guard ticket == generation else { return }
            guard !Task.isCancelled, current(), !(error is CancellationError) else { reset(); return }
            phase = .failed(error as? TorBoxRegionError ?? .unavailable)
        }
    }
}
