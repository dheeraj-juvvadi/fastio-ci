import SwiftUI
import Testing
@testable import Fastio

@MainActor
struct BrowseMountTests {
    private final class Record {
        var values: [BrowseMount] = [.primary]
        var state: Binding<BrowseMount> {
            Binding(get: { self.values.last! }, set: { self.values.append($0) })
        }
    }

    @Test func openingAppendsSectionsOnceAcrossLayoutTurns() async {
        let record = Record()
        await BrowseMount.finish(record.state)
        #expect(record.values == [.primary, .secondary, .complete])
        await BrowseMount.finish(record.state)
        #expect(record.values == [.primary, .secondary, .complete])
    }

    @Test func cancellationStopsNewSectionsAndAReopenCanComplete() async {
        let record = Record()
        let work = Task { @MainActor in await BrowseMount.finish(record.state) }
        work.cancel()
        await work.value
        #expect(record.values == [.primary])
        record.values.append(.secondary)
        await BrowseMount.finish(record.state)
        #expect(record.values == [.primary, .secondary, .complete])
    }
}
