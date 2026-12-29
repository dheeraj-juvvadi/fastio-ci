import Foundation

enum SubtitleCueParser {
    static func starts(in data: Data) throws -> [Double] {
        let unicode = data.starts(with: [0xff, 0xfe]) || data.starts(with: [0xfe, 0xff])
        guard let text = String(data: data, encoding: unicode ? .utf16 : .utf8)
                ?? String(data: data, encoding: .isoLatin1) else { throw SubtitleSyncError.unsupported }
        let lines = text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n").components(separatedBy: "\n")
        var starts: [Double] = []
        let header = lines.first?.trimmingCharacters(in: CharacterSet(charactersIn: "\u{FEFF}")) ?? ""
        let isWebVTT = header == "WEBVTT" || header.hasPrefix("WEBVTT ") || header.hasPrefix("WEBVTT\t")
        var atBlockStart = true
        var inComment = false
        for (index, line) in lines.enumerated() {
            if isWebVTT {
                if line.trimmingCharacters(in: .whitespaces).isEmpty {
                    atBlockStart = true
                    inComment = false
                    continue
                }
                if atBlockStart {
                    inComment = line == "NOTE" || line.hasPrefix("NOTE ") || line.hasPrefix("NOTE\t")
                    atBlockStart = false
                }
                if inComment { continue }
            }
            let parts = line.components(separatedBy: "-->")
            guard parts.count == 2, let start = timestamp(parts[0]),
                  let end = timestamp(parts[1].split(whereSeparator: \.isWhitespace).first.map(String.init) ?? ""),
                  end > start, index + 1 < lines.count,
                  !lines[index + 1].trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            starts.append(start)
            if starts.count == 20_000 { break }
        }
        guard !starts.isEmpty else { throw SubtitleSyncError.unsupported }
        return starts
    }

    private static func timestamp(_ value: String) -> Double? {
        let fields = value.trimmingCharacters(in: .whitespaces)
            .replacingOccurrences(of: ",", with: ".").split(separator: ":")
        guard fields.count == 2 || fields.count == 3,
              let minutes = Double(fields[fields.count - 2]), (0..<60).contains(minutes),
              let seconds = Double(fields[fields.count - 1]), (0..<60).contains(seconds) else { return nil }
        let hours = fields.count == 3 ? Double(fields[0]) : 0
        guard let hours, hours >= 0, hours <= 100 else { return nil }
        return hours * 3600 + minutes * 60 + seconds
    }
}
