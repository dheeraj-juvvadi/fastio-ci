import Foundation

extension Title {
    // Collections identify installments. Shared universes are a separate diversity key.
    var sharedUniverse: String? {
        for keyword in keywords {
            let tag = keyword.lowercased()
            if tag.contains("marvel cinematic universe") { return "marvel cinematic universe (mcu)" }
            if tag.contains("dc universe") || tag.contains("dc cinematic universe") { return "dc universe" }
            if tag.contains("star wars") { return "star wars" }
            if tag.contains("cinematic universe") || tag.hasSuffix(" shared universe") {
                if tag != "shared universe" { return tag }
            }
        }
        let banners = credits.filter { $0.role == .banner }.map { $0.name.lowercased() }
        if banners.contains("marvel studios"), genres.contains("Action") || genres.contains("Sci-Fi & Fantasy") {
            return "marvel cinematic universe (mcu)"
        }
        if banners.contains("dc studios") || banners.contains("dc films") {
            return "dc universe"
        }
        if name.localizedCaseInsensitiveContains("star wars") ||
            banners.contains(where: { $0.hasPrefix("lucasfilm") }) &&
            (genres.contains("Sci-Fi & Fantasy") || genres.contains("Science Fiction")) {
            return "star wars"
        }
        return nil
    }

    var franchiseKeys: [String] {
        var keys = franchise.map { ["collection:\($0)"] } ?? []
        if let universe = sharedUniverse { keys.append("universe:\(universe)") }
        return keys
    }

    var sequelHint: Bool {
        if keywords.contains(where: {
            ["sequel", "prequel", "spin off", "spin-off", "side story", "continuation"].contains($0.lowercased())
        }) { return true }
        return name.range(of: #"(?i)\b(?:part|chapter|season|volume|vol\.)\s+(?:[2-9]|[1-9][0-9]|ii|iii|iv|v|vi|vii|viii|ix|x)\b"#,
                          options: .regularExpression) != nil
    }

    var diversityPeople: Set<String> {
        Set(credits.filter { $0.role != .banner }.map(\.key))
    }

    var slotGenre: String {
        guard anime else { return genre }
        if genres.contains("Comedy") { return "Comedy" }
        return genres.first { $0 != "Animation" } ?? ""
    }

    var lightRegister: Bool {
        let genre = Set(genres)
        let tags = Set(keywords.map { $0.lowercased() })
        let dark = !tags.isDisjoint(with: ["dark comedy", "dark humor", "psychological thriller", "tragedy", "war", "gore"])
        return !dark && genre.isDisjoint(with: ["War", "History", "Horror", "Thriller", "War & Politics"]) &&
            (!genre.isDisjoint(with: ["Comedy", "Family"]) ||
             !tags.isDisjoint(with: ["feel-good", "slice of life", "wholesome", "heartwarming"]))
    }

    var emotionalRegister: Set<String> {
        var result = Set<String>()
        let tags = keywords.map { $0.lowercased() }
        let text = overview.lowercased()
        func has(_ terms: [String]) -> Bool {
            terms.contains { term in tags.contains(where: { $0.contains(term) }) || text.contains(term) }
        }
        if lightRegister && (genres.contains("Romance") || has(["fall in love", "romantic", "first love", "love story", "wedding"])) {
            result.insert("warm-romance")
        }
        if lightRegister && has(["slice of life", "friendship", "small town", "heartwarming", "wholesome", "coming of age"]) {
            result.insert("everyday-warmth")
        }
        if anime && lightRegister && genres.contains("Comedy") { result.insert("anime-comedy") }
        let speculative = genres.contains("Science Fiction") || genres.contains("Fantasy")
        if speculative && has(["space travel", "space exploration", "awe", "epic", "wonder", "mission", "journey"]) ||
            genres.contains("Adventure") && !scaleTraits.isEmpty {
            result.insert("scale-wonder")
        }
        return result
    }
}


enum ViewingFormat: Hashable {
    case stage, concert, documentary, short, televisionSpecial, kids
}

enum ScaleTrait: Hashable {
    case space, epic, spectacle
}

extension Title {
    var viewingFormats: Set<ViewingFormat> {
        var formats = Set<ViewingFormat>()
        if genres.contains("Documentary") { formats.insert(.documentary) }
        if id.kind == .movie, let runtime, (1...40).contains(runtime) { formats.insert(.short) }
        let tags = Set(keywords.map { $0.lowercased() })
        if !tags.isDisjoint(with: ["documentary", "documentary film"]) { formats.insert(.documentary) }
        if !tags.isDisjoint(with: ["short film", "short movie"]) { formats.insert(.short) }
        let televisionFormats = ["tv movie", "television film", "television movie", "tv special", "television special",
                                 "holiday special", "christmas special", "halloween special"]
        if genres.contains("TV Movie") || !tags.isDisjoint(with: televisionFormats) ||
            televisionFormats.contains(where: name.lowercased().hasSuffix) {
            formats.insert(.televisionSpecial)
        }
        let certificate = certification?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        if genres.contains("Kids") || genres.contains("Family") ||
            ["G", "U", "TV-Y", "TV-Y7", "TV-G", "TV-Y7-FV"].contains(certificate) ||
            !tags.isDisjoint(with: ["for children", "children's television", "preschool", "kids show"]) {
            formats.insert(.kids)
        }
        let stage = ["filmed play", "filmed theatre", "filmed theater", "stage performance", "stage recording",
                     "theater performance", "theatre performance", "theatrical performance", "live theatre",
                     "filmed stage production", "live theater", "live performance of a play", "filmed opera"]
        let concert = ["concert", "concert film", "concert movie", "live concert", "live music"]
        let description = overview.lowercased()
        let filmedStage = ["filmed stage", "filmed live on stage", "stage recording", "theatre recording",
                           "theater recording", "live theatre production", "live theater production"]
        if !tags.isDisjoint(with: stage) || filmedStage.contains(where: description.contains) ||
            (description.contains("performance of") && description.contains("in full")) {
            formats.insert(.stage)
        }
        if !tags.isDisjoint(with: concert) ||
            ["concert film", "concert recording", "recorded live in concert", "filmed in concert"].contains(where: description.contains) {
            formats.insert(.concert)
        }
        return formats
    }

    var scaleTraits: Set<ScaleTrait> {
        let tags = Set(keywords.map { $0.lowercased() })
        var traits = Set<ScaleTrait>()
        if !tags.isDisjoint(with: ["space adventure", "space travel", "space exploration", "space mission", "interstellar travel"]) {
            traits.insert(.space)
        }
        if !tags.isDisjoint(with: ["epic", "epic fantasy", "historical epic", "mythological epic", "space opera",
                                     "sword and sandal", "ancient mythology", "massive battle"]) {
            traits.insert(.epic)
        }
        let spectacle = ["imax", "spectacle", "audacious", "dream world", "high concept", "large scale",
                         "visual spectacle", "practical effects"]
        if !tags.isDisjoint(with: spectacle) &&
            genres.contains(where: ["Action", "Adventure", "Fantasy", "Science Fiction"].contains) {
            traits.insert(.spectacle)
        }
        return traits
    }
}
