import Foundation

/// Turns a browser window title into the page's own title by removing the
/// browser's name and anything the browser appends after it (the profile
/// name, a managed profile's domain): "Quarterly plan - Google Chrome - Work
/// (example.com)" → "Quarterly plan". Pure; safe to call on titles from any
/// app, because the browser name has to stand as a whole trailing segment.
enum BrowserTitle {
    /// Browser names as they appear in window titles. Variants are listed
    /// separately so "Google Chrome Canary" never leaves "Canary" behind.
    static let browserNames: [String] = [
        "Google Chrome Canary", "Google Chrome Beta", "Google Chrome Dev", "Google Chrome",
        "Chromium",
        "Mozilla Firefox Private Browsing", "Mozilla Firefox",
        "Firefox Developer Edition", "Firefox Nightly", "Firefox",
        "Microsoft Edge Canary", "Microsoft Edge Beta", "Microsoft Edge Dev", "Microsoft Edge",
        "Safari Technology Preview", "Safari",
        "Brave", "Arc", "Vivaldi", "Opera", "Orion", "Zen Browser", "Zen",
    ]

    private static let separators = [" - ", " — ", " – ", " | "]

    /// Edge writes "<page> - <profile> - Microsoft Edge"; only names Edge
    /// itself uses for profiles are dropped, never ordinary page text.
    private static let edgeProfilePattern = #"^(Personal|Work|Default|Guest|\[?InPrivate\]?|Profile \d+)$"#

    static func clean(_ rawTitle: String) -> String {
        let title = rawTitle
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{200C}", with: "")
            .replacingOccurrences(of: "\u{200D}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { return "" }
        if browserNames.contains(title) { return "" }

        guard let (cutIndex, brand) = lastBrowserSuffix(in: title) else { return title }
        var page = String(title[..<cutIndex]).trimmingCharacters(in: .whitespaces)
        if brand.hasPrefix("Microsoft Edge"), let profileCut = trailingSegmentStart(in: page) {
            let segment = page[profileCut.segmentStart...].trimmingCharacters(in: .whitespaces)
            if segment.range(of: edgeProfilePattern, options: .regularExpression) != nil {
                page = String(page[..<profileCut.separatorStart]).trimmingCharacters(in: .whitespaces)
            }
        }
        return page
    }

    /// The start of the last "<separator><browser name>" whose name ends the
    /// title or is followed by another separator or a parenthesis.
    private static func lastBrowserSuffix(in title: String) -> (String.Index, String)? {
        var best: (String.Index, String)?
        for separator in separators {
            var searchEnd = title.endIndex
            while let range = title.range(of: separator, options: .backwards, range: title.startIndex..<searchEnd) {
                searchEnd = range.lowerBound
                let afterSeparator = title[range.upperBound...]
                // Longest name first: "Google Chrome Canary" before "Google Chrome".
                let brand = browserNames
                    .filter { afterSeparator.hasPrefix($0) }
                    .max(by: { $0.count < $1.count })
                guard let brand else { continue }
                let rest = afterSeparator.dropFirst(brand.count)
                let boundary = rest.isEmpty
                    || separators.contains(where: { rest.hasPrefix($0) })
                    || rest.hasPrefix(" (")
                guard boundary else { continue }
                if best.map({ range.lowerBound > $0.0 }) ?? true {
                    best = (range.lowerBound, brand)
                }
                break
            }
        }
        return best
    }

    private static func trailingSegmentStart(in text: String) -> (separatorStart: String.Index, segmentStart: String.Index)? {
        var best: Range<String.Index>?
        for separator in separators {
            if let range = text.range(of: separator, options: .backwards),
               best.map({ range.lowerBound > $0.lowerBound }) ?? true {
                best = range
            }
        }
        guard let best else { return nil }
        return (best.lowerBound, best.upperBound)
    }
}
