import SwiftUI

/// Isolated SnapshotHarness routes. This fixture reads no account, profile,
/// playback history or recommendation store. Edits remain in memory.
struct SnapshotTaste: View {
    let route: String

    var body: some View {
        let empty = route == "stats-taste-empty"
        TasteScreen(model: TasteModel(initial: route == "stats-wrapped" ? .wrapped : .overview,
                                      loader: { TasteFixture.report(empty: empty) },
                                      permitted: { true }, didChange: {}), fixture: true)
    }
}

enum TasteFixture {
    static func report(empty: Bool = false) -> TasteReport {
        func date(_ month: Int, _ day: Int, year: Int = 2026) -> Date {
            Calendar(identifier: .gregorian).date(from: DateComponents(year: year, month: month, day: day, hour: 12))
                ?? Date(timeIntervalSince1970: 0)
        }
        func person(_ id: Int, _ name: String, _ role: String) -> TasteEntry {
            TasteEntry(id: .person(id), name: name, detail: role)
        }
        func group(_ name: String, _ names: String) -> TasteEntry {
            TasteEntry(id: .group(name), name: name, detail: names)
        }
        func era(_ name: String, _ start: Int, _ end: Int, _ count: Int, _ examples: [String] = [],
                 current: Bool = false, year: Int = 2026) -> TasteInterval {
            TasteInterval(label: name, start: date(start / 100, start % 100, year: year),
                          end: date(end / 100, end % 100, year: year),
                          watches: count, current: current, series: examples.isEmpty, examples: examples)
        }
        let days = [
            era("Hindi Comedy", 107, 123, 5, ["Hera Pheri", "Khosla Ka Ghosla!", "Gol Maal"]),
            era("Frieren", 202, 316, 25),
            era("Telugu Drama", 404, 427, 7, ["Jersey", "Mahanati", "Vedam"]),
            era("Panchayat", 514, 627, 22),
            era("Tamil Thriller", 803, 829, 6, ["Ratsasan", "Dhuruvangal Pathinaaru", "Vikram Vedha"]),
            era("Brooklyn Nine-Nine", 904, 1025, 31),
            era("The Bear", 1105, 1217, 18, current: true)
        ]
        let groups = [
            group("Telugu Drama", "Jersey · Mahanati · Vedam"),
            group("Anime Comedy", "The Disastrous Life of Saiki K. · Nichijou"),
            group("English Comedy", "The Bear · Brooklyn Nine-Nine"),
            group("Tamil Thriller", "Ratsasan · Vikram Vedha"),
            group("Hindi Comedy", "Panchayat · Hera Pheri"),
            group("English Horror", "")
        ]
        let people = [
            person(1, "A. R. Rahman", "Composer"), person(2, "Nani", "Actor"),
            person(3, "Greta Gerwig", "Director"), person(4, "S. S. Rajamouli", "Director"),
            person(5, "Samantha Ruth Prabhu", "Actor"), person(6, "Michael Schur", "Writer")
        ]
        let current = TasteYear(year: 2026, through: date(12, 19), minutes: empty ? 0 : 16_764,
                                titles: empty ? 0 : 72, episodes: empty ? 0 : 137,
                                languages: empty ? [] : ["Telugu", "English", "Tamil", "Hindi", "Japanese"],
                                people: empty ? [] : [people[0], people[1], people[5], people[2], person(8, "Sai Pallavi", "Actor")],
                                eras: empty ? [] : days)
        let prior = TasteYear(year: 2025, through: date(12, 31, year: 2025), minutes: 13_071, titles: 49, episodes: 116,
                              languages: ["English", "Telugu", "Japanese", "Tamil", "Hindi"],
                              people: [person(10, "Hans Zimmer", "Composer"), person(9, "Hayao Miyazaki", "Director"),
                                       people[2], people[0], person(7, "M. M. Keeravani", "Composer")],
                              eras: [
                                era("English Action", 103, 222, 9, ["Mad Max: Fury Road", "John Wick", "RoboCop"], year: 2025),
                                era("The Office", 303, 331, 22, year: 2025),
                                era("Telugu Drama", 504, 525, 7, ["C/o Kancharapalem", "Pelli Choopulu", "Jersey"], year: 2025),
                                era("My Hero Academia", 605, 806, 29, year: 2025),
                                era("English Thriller", 907, 1031, 10, ["Prisoners", "Zodiac", "The Prestige"], year: 2025),
                                era("Arcane", 1115, 1220, 17, year: 2025)
                              ])
        return TasteReport(groups: empty ? [] : groups, people: empty ? [] : people,
                           eras: current.eras, years: empty ? [2026] : [2025, 2026], latest: current,
                           choices: empty ? [:] : [groups[0].id: .pin, groups[5].id: .mute, people[0].id: .pin],
                           yearData: { $0 == 2025 ? prior : current }, save: { _, _ in })
    }
}
