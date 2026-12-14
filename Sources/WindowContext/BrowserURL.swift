import Foundation

/// Pure helpers for page URLs read from browsers.
enum BrowserURL {
    /// `AXDocument` / `AXURL` arrive as a CFURL from some apps and a CFString
    /// from others; anything else is not a URL.
    static func string(fromAccessibilityValue value: CFTypeRef?) -> String? {
        guard let raw = (value as? URL)?.absoluteString ?? (value as? String) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// The address-bar text when it is a URL. Browsers usually show it
    /// without the scheme ("example.com/path"), and the field holds search
    /// text or a placeholder while the user types, so only something shaped
    /// like a URL or a dotted host is accepted.
    static func addressBarURL(fromFieldValue rawValue: String) -> String? {
        let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count <= 4_096,
              value.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else { return nil }
        if value.contains("://") {
            return URL(string: value)?.host?.isEmpty == false ? value : nil
        }
        return host(of: value) != nil ? value : nil
    }

    /// The lowercased host of a URL, adding "https://" when the scheme is
    /// missing. Nil for hostless URLs (file:) and for "hosts" that are not
    /// a dotted name with a letter in the last label, or localhost.
    static func host(of urlString: String) -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        guard let host = URL(string: candidate)?.host?.lowercased(), !host.isEmpty else { return nil }
        if host == "localhost" { return host }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2,
              labels.allSatisfy({ !$0.isEmpty }),
              host.range(of: #"^[a-z0-9.-]+$"#, options: .regularExpression) != nil,
              let last = labels.last, last.contains(where: \.isLetter) else { return nil }
        return host
    }

    /// The path of a URL, adding "https://" when the scheme is missing; ""
    /// for the root. Nil when it does not parse.
    static func path(of urlString: String) -> String? {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.contains("://") ? trimmed : "https://" + trimmed
        return URLComponents(string: candidate)?.path
    }
}
