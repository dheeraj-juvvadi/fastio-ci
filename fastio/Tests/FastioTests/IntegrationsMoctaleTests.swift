import FastioRecs
import Foundation
import Testing
@testable import Fastio

struct IntegrationsMoctaleTests {
    private typealias File = IntegrationsMoctaleFile
    private let movieID = TitleID(.movie, 603)
    private let profile = UUID()
    private var movie: FastioRecs.Title {
        var result = FastioRecs.Title(id: movieID, name: "The Matrix", language: "en")
        result.release = Date(timeIntervalSince1970: 922838400)
        return result
    }

    private func rating(name: String = "The Matrix", year: Int = 1999, language: String = "en",
                        verdict: String = "Perfection", date: Date? = nil,
                        review: String? = nil) -> VisibleMoctaleImport.Rating {
        .init(title: name, year: year, language: language, verdict: verdict, date: date, review: review)
    }

    private func plan(_ rows: [VisibleMoctaleImport.Rating], previous: [FastioRecs.Event] = []) throws -> IntegrationsMoctalePlan {
        let snapshot = FastioRecs.Snapshot(titles: [movieID: movie], events: previous)
        return try IntegrationsMoctalePlan(profile: profile, ratings: rows, snapshot: snapshot)
    }

    @Test func jsonAcceptsEngineRatingsWithDateReviewAndAllFourVerdicts() throws {
        let date = Date(timeIntervalSince1970: 1_730_000_000)
        let source = ["Perfection", "Go for it", "Timepass", "Skip"].map {
            rating(verdict: $0, date: date, review: " A review. ")
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let rows = try File.decode(encoder.encode(source), fileExtension: "JSON")
        #expect(rows.count == 4)
        #expect(rows.first?.date == date)
        #expect(rows.last?.review == "A review.")
        let importer = VisibleMoctaleImport()
        #expect(rows.compactMap { importer.rating(for: $0.verdict) } == [5.0, 4, 2.5, 1])
    }

    @Test func csvHandlesBOMQuotesCommasUnicodeAndMultilineReviews() throws {
        let export = "\u{FEFF}Verdict,Title,Year,Language,Review,Date\r\n"
            + "\"Go for it\",\"A, B\",2024,EN,\"Line one\r\nLine \"\"two\"\" · café\",2024-02-29\r\n"
            + "Skip,Another,2000,en,,"
        let rows = try File.decode(Data(export.utf8), fileExtension: "csv")
        #expect(rows.count == 2)
        #expect(rows.first?.title == "A, B")
        #expect(rows.first?.language == "en")
        #expect(rows.first?.review == "Line one\r\nLine \"two\" · café")
        #expect(rows.first?.date?.formatted(.iso8601.year().month().day()) == "2024-02-29")
        #expect(rows.last?.date == nil)
        #expect(rows.last?.review == nil)
    }

    @Test func markedLocalHTMLIncludesOnlyOwnRowsWithoutLoadingAWebPage() throws {
        let page = """
        <article data-own-rating="true" data-title="The Matrix" data-year="1999"
          data-language="en" data-verdict="Go for it" data-review="A &amp; B"></article>
        <article data-own-rating="false" data-title="Another" data-year="2020"
          data-language="en" data-verdict="Skip"></article>
        """
        let rows = try File.decode(Data(page.utf8), fileExtension: "html")
        #expect(rows.count == 1)
        #expect(rows.first?.title == "The Matrix")
        #expect(rows.first?.review == "A & B")
        #expect(throws: File.Issue.noRatings) {
            try File.decode(Data("<html></html>".utf8), fileExtension: "html")
        }
    }

    @Test func malformedFilesAreRejectedBeforeAnyStoreWork() {
        let invalidRows = [
            "title,year,language,verdict\nFilm,1999,en,Unknown",
            "title,year,language,verdict\nFilm,1999,,Perfection",
            "title,year,language,verdict\nFilm,1999,en",
            "title,year,language,verdict,own\nFilm,1999,en,Skip,false",
            "title,year,language,verdict,date\nFilm,1999,en,Skip,2023-02-29",
            "title,year,language,verdict\n,1999,en,Perfection"
        ]
        for text in invalidRows {
            #expect(throws: File.Issue.invalidRow(1)) { try File.decode(Data(text.utf8), fileExtension: "csv") }
        }
        for text in ["title,title,language,verdict", "title,year,language,verdict\n\"Unclosed,1999,en,Skip",
                     "title,year,language,verdict\n\"Quoted\"junk,1999,en,Skip"] {
            #expect(throws: File.Issue.format) { try File.decode(Data(text.utf8), fileExtension: "csv") }
        }
        #expect(throws: File.Issue.format) { try File.decode(Data("{}".utf8), fileExtension: "json") }
        #expect(throws: File.Issue.noRatings) { try File.decode(Data("[]".utf8), fileExtension: "json") }
        #expect(throws: File.Issue.tooLarge) {
            try File.decode(Data(repeating: 65, count: File.limit + 1), fileExtension: "json")
        }
        let tooMany = "title,year,language,verdict\n" + String(repeating: "Film,2000,en,Skip\n", count: File.rowLimit + 1)
        #expect(throws: File.Issue.tooLarge) { try File.decode(Data(tooMany.utf8), fileExtension: "csv") }
    }

    @Test func matchingRequiresUniqueMovieNameReleaseYearAndLanguage() throws {
        let rows = [rating(name: " the  MATRIX "), rating(year: 2000), rating(language: "te"), rating(name: "Matrix")]
        let result = try plan(rows)
        #expect(result.unmatched == 3)
        let match = try #require(result.matches.first)
        #expect(result.matches.count == 1)
        #expect(match.event.key == "moctale:movie:603:current")
        #expect(match.event.profile == profile.uuidString.lowercased())
        #expect(match.event.title == movieID)
        #expect(match.event.source == .moctale)
        #expect(match.event.signal == .rating)
        #expect(match.event.value == 5.0)

        var duplicate = FastioRecs.Title(id: TitleID(.movie, 2), name: movie.name, language: movie.language)
        duplicate.release = movie.release
        let ambiguous = FastioRecs.Snapshot(titles: [movieID: movie, duplicate.id: duplicate], events: [])
        let skipped = try IntegrationsMoctalePlan(profile: profile, ratings: [rating()], snapshot: ambiguous)
        #expect(skipped.unmatched == 1)
        #expect(skipped.matches.isEmpty)

        var show = FastioRecs.Title(id: TitleID(.tv, 603), name: movie.name, language: movie.language)
        show.release = movie.release
        let tvOnly = FastioRecs.Snapshot(titles: [show.id: show], events: [])
        let television = try IntegrationsMoctalePlan(profile: profile, ratings: [rating()], snapshot: tvOnly)
        #expect(television.matches.isEmpty)
    }

    @Test func duplicatesAreIdempotentAndConflictsRequireCorrection() throws {
        let row = rating(review: "A review.")
        let result = try plan([row, row])
        #expect(result.matches.count == 1)
        #expect(result.reviews == 1)
        #expect(result.duplicates == 1)
        let previous = result.matches.map(\.event)
        let repeated = try plan([row], previous: previous)
        #expect(repeated.unchanged == 1)
        #expect(repeated.matches.isEmpty)
        let changed = try plan([rating(verdict: "Go for it")], previous: previous)
        #expect(changed.updates == 1)
        #expect(changed.matches.first?.event.text == "A review.")
        #expect(throws: File.Issue.conflictingRows) { try plan([row, rating(verdict: "Skip")]) }
    }

    @Test func datedRatingsAndOtherProfilesStayIndependent() throws {
        let first = rating(date: Date(timeIntervalSince1970: 1_700_000_000))
        let second = rating(date: Date(timeIntervalSince1970: 1_710_000_000))
        let original = try plan([first, second])
        #expect(original.matches.count == 2)
        #expect(Set(original.matches.map(\.id)).count == 2)
        let other = try IntegrationsMoctalePlan(profile: UUID(), ratings: [first],
            snapshot: .init(titles: [movieID: movie], events: original.matches.map(\.event)))
        #expect(other.unchanged == 0)
        #expect(other.matches.count == 1)
    }

    @Test func filePreviewAndCommitUseOnlyTheExplicitFixtureDatabase() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("integrations-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let owner = profile
        let other = UUID()
        let file = root.appendingPathComponent("own-ratings.json")
        let original = try JSONEncoder().encode([rating(review: "Only the selected profile.")])
        try original.write(to: file)
        let database = root.appendingPathComponent("recs.sqlite")
        let store = try RecsStore(at: database)
        try await store.save(titles: [movie])
        let request = try await IntegrationsMoctaleImport.prepare(file: file, profile: owner, root: root)
        let preview = try await store.snapshot(profile: owner.uuidString.lowercased())
        #expect(preview.events.isEmpty)
        await #expect(throws: File.Issue.changedProfile) {
            try await request.save { other }
        }
        let rejected = try await store.snapshot(profile: owner.uuidString.lowercased())
        #expect(rejected.events.isEmpty)
        try await request.save { owner }
        let saved = try await store.snapshot(profile: owner.uuidString.lowercased())
        #expect(saved.events.count == 1)
        #expect(saved.events.first?.text == "Only the selected profile.")
        let untouched = try await store.snapshot(profile: other.uuidString.lowercased())
        #expect(untouched.events.isEmpty)
        let again = try await IntegrationsMoctaleImport.prepare(file: file, profile: owner, root: root)
        #expect(again.plan.unchanged == 1)
        #expect(again.plan.matches.isEmpty)
        #expect(try Data(contentsOf: file) == original)
    }

    @Test func missingCatalogueDoesNotCreateAnEmptyDatabase() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("integrations-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("own-ratings.json")
        try JSONEncoder().encode([rating()]).write(to: file)
        await #expect(throws: File.Issue.noCatalogue) {
            try await IntegrationsMoctaleImport.prepare(file: file, profile: profile, root: root)
        }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("recs.sqlite").path))
    }

    @Test func pickerAcceptsOnlyRegularLocalFilesAndRejectsLinks() throws {
        let remote = try #require(URL(string: "https://example.invalid/ratings.json"))
        #expect(throws: File.Issue.file) { try File.read(remote) }
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("integrations-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        #expect(throws: File.Issue.file) { try File.read(root) }
        let original = root.appendingPathComponent("selected.json")
        let link = root.appendingPathComponent("link.json")
        try JSONEncoder().encode([rating()]).write(to: original)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: original)
        #expect(throws: File.Issue.file) { try File.read(link) }
        #expect(try File.read(original).count == 1)
    }
}
