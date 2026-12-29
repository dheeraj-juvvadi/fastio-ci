import Foundation

/// Keep only known event names and numeric fields. Never forward arbitrary
/// daemon errors, URLs, redirect locations, headers, paths or provider text.
enum DaemonDiagnostic {
    static func safeLine(_ line: String) -> String? {
        let parts = line.split(separator: " ")
        guard parts.count >= 2, parts[0] == "nvp:" else { return nil }
        let events: Set<String> = ["origin", "origin-issued", "origin-first-byte", "origin-done",
            "origin-transport-retry", "origin-body-retry", "origin-size", "origin-size-rejected",
            "origin-budget-wait", "origin-conn-wait", "origin_down", "client-req", "client-done",
            "client-wait", "client-416", "starved-lane", "seek-new", "seek-reuse", "origin-idle-timeout", "origin-range-mismatch"]
        let name = String(parts[1])
        guard events.contains(name) else { return nil }
        let fields = parts.dropFirst(2).compactMap { part -> String? in
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2, pair[0].allSatisfy({ $0.isASCII && ($0.isLetter || $0 == "_") }),
                  !pair[1].isEmpty, pair[1].allSatisfy({ "0123456789.-".contains($0) }),
                  Double(pair[1])?.isFinite == true else { return nil }
            return String(part)
        }
        return ([name] + fields).joined(separator: " ")
    }
}
