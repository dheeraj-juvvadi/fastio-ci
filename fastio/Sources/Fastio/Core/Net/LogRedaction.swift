import Foundation

// MARK: - Log redaction
//
// Auth/sync failures are logged for diagnosis but must never leak credentials.
// URLs are stripped of query values and bearer/JWT-shaped strings are masked
// before anything reaches stdout or the player log.

enum LogRedaction {
    static func redact(_ text: String) -> String {
        var value = text
        value = mask(pattern: "(?i)(access_token|refresh_token|token|api_key|apikey)=([^&\\s\"]+)", in: value)
        value = mask(pattern: "(?i)Bearer\\s+[A-Za-z0-9._~+/=-]+", in: value, template: "Bearer <redacted>")
        value = mask(pattern: "eyJ[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}\\.[A-Za-z0-9_-]{8,}", in: value, template: "<jwt>")
        return value
    }

    private static func mask(
        pattern: String,
        in text: String,
        template: String = "$1=<redacted>"
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(
            in: text,
            options: [],
            range: range,
            withTemplate: template
        )
    }
}
