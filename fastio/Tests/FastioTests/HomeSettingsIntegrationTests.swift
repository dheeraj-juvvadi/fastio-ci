import Testing
@testable import Fastio

@MainActor
struct HomeSettingsIntegrationTests {
    @Test func styleUsesTheProfileDefaultAndHasAnInlinePicker() throws {
        let field = try #require(SettingsLedgerFields.field("Hero style", in: .route(.home)))
        #expect(field.defaultValue == HomePreferences().heroStyle.title)
        #expect(field.control != nil)
        #expect(field.matches("hero style"))
    }

    @Test func searchByEitherStyleLeadsToTheSameHomeControl() throws {
        for term in ["Classic", "Gallery", "Hero style"] {
            let matches = SettingsSearchIndex.results(for: term).filter { $0.title == "Hero style" }
            #expect(matches.count == 1)
            let entry = try #require(matches.first)
            #expect(entry.route == .home)
            #expect(entry.targetTitle == "Hero style")
        }
    }
}
