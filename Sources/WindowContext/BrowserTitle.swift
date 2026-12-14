import Foundation

/// Turns a browser window title into the page's own title by removing the
/// owning browser's name from the end, along with the profile name Chromium
/// browsers append after it: "Quarterly plan - Google Chrome - Work
/// (example.com)" → "Quarterly plan". Pure.
///
/// Only a trailing suffix is removed, and only the name of the browser that
/// owns the window, so "Kickoff - Orion - Phase 2" or a page titled "Zen"
/// keep their words.
enum BrowserTitle {
    private struct Browser {
        /// Names as they appear in titles; longer variants first.
        let names: [String]
        /// Chrome-style "<page> - <browser> - <profile>".
        var profileAfterName = false
        /// Edge-style "<page> - <profile> - <browser>".
        var profileBeforeName = false
    }

    private static let chrome = Browser(names: ["Google Chrome"], profileAfterName: true)
    private static let browsers: [String: Browser] = [
        "com.google.Chrome": chrome,
        "com.google.Chrome.beta": Browser(names: ["Google Chrome Beta", "Google Chrome"], profileAfterName: true),
        "com.google.Chrome.dev": Browser(names: ["Google Chrome Dev", "Google Chrome"], profileAfterName: true),
        "com.google.Chrome.canary": Browser(names: ["Google Chrome Canary", "Google Chrome"], profileAfterName: true),
        "org.chromium.Chromium": Browser(names: ["Chromium"], profileAfterName: true),
        "com.brave.Browser": Browser(names: ["Brave"], profileAfterName: true),
        "com.brave.Browser.beta": Browser(names: ["Brave Beta", "Brave"], profileAfterName: true),
        "com.brave.Browser.nightly": Browser(names: ["Brave Nightly", "Brave"], profileAfterName: true),
        "com.microsoft.edgemac": Browser(names: ["Microsoft Edge"], profileBeforeName: true),
        "com.microsoft.edgemac.Beta": Browser(names: ["Microsoft Edge Beta", "Microsoft Edge"], profileBeforeName: true),
        "com.microsoft.edgemac.Dev": Browser(names: ["Microsoft Edge Dev", "Microsoft Edge"], profileBeforeName: true),
        "com.microsoft.edgemac.Canary": Browser(names: ["Microsoft Edge Canary", "Microsoft Edge"], profileBeforeName: true),
        "org.mozilla.firefox": Browser(names: ["Mozilla Firefox Private Browsing", "Mozilla Firefox"]),
        "org.mozilla.firefoxdeveloperedition": Browser(names: ["Firefox Developer Edition Private Browsing", "Firefox Developer Edition", "Mozilla Firefox"]),
        "org.mozilla.nightly": Browser(names: ["Firefox Nightly Private Browsing", "Firefox Nightly"]),
        "com.apple.Safari": Browser(names: ["Safari"]),
        "com.apple.SafariTechnologyPreview": Browser(names: ["Safari Technology Preview"]),
        "company.thebrowser.Browser": Browser(names: ["Arc"]),
        "com.vivaldi.Vivaldi": Browser(names: ["Vivaldi"]),
        "com.operasoftware.Opera": Browser(names: ["Opera"]),
        "com.kagi.kagimacOS": Browser(names: ["Orion"]),
        "app.zen-browser.zen": Browser(names: ["Zen Browser", "Zen"]),
    ]

    private static let separators = [" - ", " — ", " – ", " | "]

    /// Names Edge itself gives profiles; any other segment is page text.
    private static let edgeProfilePattern = #"^(Personal|Work|Default|Guest|\[?InPrivate\]?|Profile \d+)$"#

    /// The page title of a window owned by the app with `ownerBundleID`.
    /// Titles of apps that are not known browsers are only trimmed.
    static func clean(_ rawTitle: String, ownerBundleID: String?) -> String {
        let title = rawTitle
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{200C}", with: "")
            .replacingOccurrences(of: "\u{200D}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let ownerBundleID, let browser = browsers[ownerBundleID] else { return title }

        if var page = removingName(of: browser, from: title) {
            if browser.profileBeforeName, let (rest, segment) = splitLastSegment(page),
               segment.range(of: edgeProfilePattern, options: .regularExpression) != nil {
                page = rest
            }
            return page.isEmpty ? title : page
        }
        // "<page> - <browser> - <profile>": the profile is one segment.
        if browser.profileAfterName, let (rest, profile) = splitLastSegment(title), !profile.isEmpty,
           let page = removingName(of: browser, from: rest), !page.isEmpty {
            return page
        }
        return title
    }

    /// `text` without a trailing "<separator><browser name>", or nil.
    private static func removingName(of browser: Browser, from text: String) -> String? {
        for name in browser.names {
            for separator in separators where text.hasSuffix(separator + name) {
                return String(text.dropLast(separator.count + name.count)).trimmingCharacters(in: .whitespaces)
            }
        }
        return nil
    }

    /// Splits at the last separator: ("Plan - Draft", "Work") for
    /// "Plan - Draft - Work". Nil without a separator.
    private static func splitLastSegment(_ text: String) -> (String, String)? {
        var best: Range<String.Index>?
        for separator in separators {
            if let range = text.range(of: separator, options: .backwards),
               best.map({ range.lowerBound > $0.lowerBound }) ?? true {
                best = range
            }
        }
        guard let best else { return nil }
        return (
            String(text[..<best.lowerBound]).trimmingCharacters(in: .whitespaces),
            String(text[best.upperBound...]).trimmingCharacters(in: .whitespaces)
        )
    }
}
