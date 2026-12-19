import Foundation

/// Title matching for search-as-you-type. Pure and allocation-light: one pass
/// over tens of thousands of folded titles has to fit inside a frame.
enum TitleMatcher {
    /// Lowercase, accent-free words with one leading space: " dune part two".
    /// The space makes "starts a word" a plain substring test.
    static func fold(_ text: String) -> [UInt8] {
        let plain = text.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
        var out: [UInt8] = [0x20]
        out.reserveCapacity(plain.utf8.count + 1)
        for byte in plain.utf8 {
            switch byte {
            case 0x30...0x39, 0x61...0x7A, 0x80...0xFF: out.append(byte)
            case 0x27: continue // it's = its
            case 0x26: // & = and
                if out.last != 0x20 { out.append(0x20) }
                out.append(contentsOf: [0x61, 0x6E, 0x64, 0x20])
            default: if out.last != 0x20 { out.append(0x20) }
            }
        }
        while out.count > 1, out.last == 0x20 { out.removeLast() }
        return out
    }

    /// Where the title starts once a leading article is ignored.
    static func start(of key: [UInt8]) -> Int {
        for article in [" the ", " a ", " an "] {
            let bytes = Array(article.utf8)
            if key.count > bytes.count, key.starts(with: bytes) { return bytes.count - 1 }
        }
        return 0
    }

    struct Query {
        let key: [UInt8]
        let words: [[UInt8]]
        var isEmpty: Bool { key.count < 2 }

        init(_ text: String) {
            key = TitleMatcher.fold(text)
            words = key.split(separator: 0x20).map { word in
                // Scripts without spaces match anywhere; the rest start a word.
                (word.first ?? 0) >= 0x80 ? Array(word) : [0x20] + word
            }
        }
    }

    /// 0 the title itself, 1 it starts with the query, 2 the phrase starts a
    /// word, 3 every word is there. nil is no match.
    static func score(_ query: Query, key: [UInt8], start: Int) -> Int? {
        guard !query.isEmpty else { return nil }
        for word in query.words where !contains(key, word) { return nil }
        if hasPrefix(key, query.key, at: 0) { return key.count == query.key.count ? 0 : 1 }
        if start > 0, hasPrefix(key, query.key, at: start) { return key.count - start == query.key.count ? 0 : 1 }
        return contains(key, query.key) ? 2 : 3
    }

    /// One slip per word of four letters or more. Short words must be right.
    static func nearly(_ query: Query, key: [UInt8]) -> Bool {
        let titles = key.split(separator: 0x20)
        return query.key.split(separator: 0x20).allSatisfy { word in
            titles.contains { title in
                if title.starts(with: word) { return true }
                guard word.count >= 4, title.count + 1 >= word.count, title.first == word.first else { return false }
                return [title.prefix(word.count - 1), title.prefix(word.count), title.prefix(word.count + 1)]
                    .contains { oneSlip(Array(word), Array($0)) }
            }
        }
    }

    /// Equal, or one letter added, missing, wrong, or swapped with its neighbour.
    static func oneSlip(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        if abs(a.count - b.count) > 1 { return false }
        var i = 0
        while i < a.count, i < b.count, a[i] == b[i] { i += 1 }
        if i == a.count, i == b.count { return true }
        let restA = a[i...], restB = b[i...]
        if restA.dropFirst().elementsEqual(restB.dropFirst()) { return true }
        if restA.dropFirst().elementsEqual(restB) || restA.elementsEqual(restB.dropFirst()) { return true }
        guard restA.count >= 2, restB.count >= 2 else { return false }
        let s = restA.startIndex, t = restB.startIndex
        return restA[s] == restB[t + 1] && restA[s + 1] == restB[t]
            && restA.dropFirst(2).elementsEqual(restB.dropFirst(2))
    }

    private static func hasPrefix(_ key: [UInt8], _ prefix: [UInt8], at offset: Int) -> Bool {
        guard key.count - offset >= prefix.count else { return false }
        return key.withUnsafeBufferPointer { k in
            prefix.withUnsafeBufferPointer { memcmp(k.baseAddress! + offset, $0.baseAddress!, prefix.count) == 0 }
        }
    }

    private static func contains(_ key: [UInt8], _ needle: [UInt8]) -> Bool {
        guard key.count >= needle.count else { return false }
        return key.withUnsafeBufferPointer { k in
            needle.withUnsafeBufferPointer { memmem(k.baseAddress!, k.count, $0.baseAddress!, $0.count) != nil }
        }
    }
}
