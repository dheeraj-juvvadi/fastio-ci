import Darwin
import FastioRecs
import Foundation

/// Fastio's own-ratings interchange format. No web session, scripts or private
/// provider endpoints are involved. Inputs are read only after file selection.
enum IntegrationsMoctaleFile {
    typealias Rating = VisibleMoctaleImport.Rating
    static let limit = 4 * 1024 * 1024
    static let rowLimit = 5_000

    enum Issue: Error, Equatable {
        case file, tooLarge, format, noRatings, invalidRow(Int), noCatalogue, changedProfile, conflictingRows

        var message: String {
            switch self {
            case .file: "Choose a readable local file."
            case .tooLarge: "Choose a file up to 4 MB with at most 5,000 ratings."
            case .format: "Use a JSON array or CSV with title, year, language and verdict."
            case .noRatings: "No personal ratings were found in this file."
            case .invalidRow(let number): "Check the title, year, language, verdict and date in rating \(number)."
            case .noCatalogue: "For You has no local film catalogue yet. Try again after it refreshes."
            case .changedProfile: "The active profile changed. Select the file again."
            case .conflictingRows: "This file contains conflicting ratings for the same film and date."
            }
        }
    }

    private struct Row: Decodable {
        let title: String
        let year: Int
        let language: String
        let verdict: String
        let date: String?
        let review: String?
        let own: Bool?

        func rating(number: Int) throws -> Rating {
            guard own != false else { throw Issue.invalidRow(number) }
            let value = date?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parsed = value.isEmpty ? nil : IntegrationsMoctaleFile.parseDate(value)
            guard value.isEmpty || parsed != nil else { throw Issue.invalidRow(number) }
            return Rating(title: title, year: year, language: language, verdict: verdict, date: parsed, review: review)
        }
    }

    static func read(_ url: URL) throws -> [Rating] {
        guard url.isFileURL, url.host == nil || url.host == "" || url.host == "localhost" else { throw Issue.file }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let descriptor = url.withUnsafeFileSystemRepresentation { path in
            path.map { Darwin.open($0, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC) } ?? -1
        }
        guard descriptor >= 0 else { throw Issue.file }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { throw Issue.file }
        guard info.st_size <= limit else { throw Issue.tooLarge }
        guard info.st_size > 0 else { throw Issue.noRatings }
        guard let data = try handle.read(upToCount: limit + 1), data.count == info.st_size else { throw Issue.file }
        return try decode(data, fileExtension: url.pathExtension)
    }

    static func decode(_ data: Data, fileExtension: String) throws -> [Rating] {
        guard data.count <= limit else { throw Issue.tooLarge }
        guard !data.isEmpty else { throw Issue.noRatings }
        let source = VisibleMoctaleImport()
        let ratings: [Rating]
        switch fileExtension.lowercased() {
        case "json":
            guard let rows = try? JSONDecoder().decode([Row].self, from: data) else { throw Issue.format }
            guard rows.count <= rowLimit else { throw Issue.tooLarge }
            ratings = try rows.enumerated().map { try $0.element.rating(number: $0.offset + 1) }
        case "csv":
            guard let text = String(data: data, encoding: .utf8) else { throw Issue.format }
            ratings = try csv(text)
        case "html", "htm":
            // The engine recognizes only locally saved rows marked data-own-rating="true".
            guard let text = String(data: data, encoding: .utf8) else { throw Issue.format }
            ratings = source.ratings(in: text)
        default: throw Issue.format
        }
        guard ratings.count <= rowLimit else { throw Issue.tooLarge }
        guard !ratings.isEmpty else { throw Issue.noRatings }
        return try ratings.enumerated().map { index, row in
            try Task.checkCancellation()
            let title = row.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let language = row.language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let verdict = row.verdict.trimmingCharacters(in: .whitespacesAndNewlines)
            let review = row.review?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !title.isEmpty, title.utf8.count <= 1_024, !title.contains(where: \.isNewline),
                  (1888...9999).contains(row.year),
                  language.utf8.count == 2, language.utf8.allSatisfy({ (97...122).contains($0) }),
                  verdict.utf8.count <= 64, source.rating(for: verdict) != nil, review.utf8.count <= 65_536
            else { throw Issue.invalidRow(index + 1) }
            return Rating(title: title, year: row.year, language: language, verdict: verdict,
                          date: row.date, review: review.isEmpty ? nil : review)
        }
    }

    private static func parseDate(_ text: String) -> Date? {
        if text.utf8.count == 10 {
            let format = Date.ISO8601FormatStyle().year().month().day()
            guard let date = try? format.parse(text), format.format(date) == text else { return nil }
            return date
        }
        let format = Date.ISO8601FormatStyle(includingFractionalSeconds: text.contains("."))
        return try? format.parse(text)
    }

    /// Quoted commas, doubled quotes, embedded newlines, CRLF and UTF-8 BOM.
    /// Keep the column count bounded even on a file containing only commas.
    private static func csv(_ input: String) throws -> [Rating] {
        enum State { case field, quoted, afterQuote }
        var state = State.field
        var headers = [String]()
        var fields = [String]()
        var field = ""
        var result = [Rating]()
        func finishField() throws {
            guard fields.count < 32 else { throw Issue.format }
            fields.append(field)
            field = ""
            state = .field
        }
        func finishRow() throws {
            try finishField()
            defer { fields.removeAll(keepingCapacity: true) }
            if fields.count == 1, fields[0].isEmpty { return }
            if headers.isEmpty {
                headers = fields.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                guard Set(headers).count == headers.count,
                      Set(["title", "year", "language", "verdict"]).isSubset(of: Set(headers)) else { throw Issue.format }
                return
            }
            guard result.count < rowLimit else { throw Issue.tooLarge }
            guard fields.count == headers.count else { throw Issue.invalidRow(result.count + 1) }
            let values = Dictionary(uniqueKeysWithValues: zip(headers, fields))
            guard let title = values["title"], let year = Int(values["year"]?.trimmingCharacters(in: .whitespaces) ?? ""),
                  let language = values["language"], let verdict = values["verdict"] else { throw Issue.invalidRow(result.count + 1) }
            let own = values["own"].map { $0.trimmingCharacters(in: .whitespaces).lowercased() == "true" }
            let row = Row(title: title, year: year, language: language, verdict: verdict,
                          date: values["date"], review: values["review"], own: own)
            result.append(try row.rating(number: result.count + 1))
        }
        for character in input.dropFirst(input.first == "\u{FEFF}" ? 1 : 0) {
            if state == .quoted {
                if character == "\"" { state = .afterQuote }
                else { field.append(character) }
            } else if character == "," {
                try finishField()
            } else if character.isNewline {
                try Task.checkCancellation()
                try finishRow()
            } else if character == "\"" {
                if state == .afterQuote { field.append(character) }
                else if !field.isEmpty { throw Issue.format }
                state = .quoted
            } else {
                guard state != .afterQuote else { throw Issue.format }
                field.append(character)
            }
        }
        guard state != .quoted else { throw Issue.format }
        if !fields.isEmpty || !field.isEmpty || state == .afterQuote { try finishRow() }
        return result
    }
}
