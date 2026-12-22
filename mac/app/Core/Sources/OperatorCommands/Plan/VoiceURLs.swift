import Foundation
import OperatorCore

/// Spoken web address candidates (port of `src-tauri/src/voice_urls.rs`). It lists what the
/// transcript says and never invents or corrects a URL: suffixes stay as spoken (.com never
/// becomes .nl). The grammar opens one only when it is the sole candidate and was said whole.
public enum VoiceURLs {
    private static let dots = JSRegex(#"\s+(?:dot|punt)\s+"#, ignoreCase: true)
    // Speech sometimes fuses the command into a capitalized domain. Offer the separated reading
    // only at the start, never rewrite an explicit URL or a domain after a separate command.
    private static let fused = JSRegex(#"^\s*Open([A-Z][a-zA-Z0-9-]*\.)"#)
    private static let explicit = JSRegex(#"https?://[^\s<>"']+"#, ignoreCase: true)
    private static let domains = JSRegex(#"(?:[a-z0-9][a-z0-9-]*\s+){0,5}[a-z0-9][a-z0-9.-]*\s*\.\s*[a-z]{2,24}(?:/[^\s<>"']*)?"#, ignoreCase: true)
    private static let skipped: Set<String> = ["open", "go", "to", "visit", "please", "navigate", "launch", "the", "website", "in", "on"]

    /// Up to 24 candidates; none for a request over 1,200 bytes.
    public static func candidates(_ text: String) -> [String] {
        guard text.utf8.count <= 1200 else { return [] }
        let separated = fused.replace(text, with: "Open $1", global: false)
        let normalized = dots.replace(separated, with: ".")
        var result: [String] = []
        func add(_ url: String?) { if let url, !result.contains(url) { result.append(url) } }
        for match in explicit.matchAll(normalized) { add(validURL(trimEnd(match[0] ?? ""))) }
        let units = Array(normalized.utf16)
        for match in domains.matchAll(normalized) {
            if match.index > 0, units[match.index - 1] == 0x40 { continue }
            let words = (match[0] ?? "").split(whereSeparator: { $0.isWhitespace }).map(String.init)
            for start in words.indices where !skipped.contains(words[start].lowercased()) {
                add(validURL("https://" + trimEnd(words[start...].joined())))
            }
        }
        return Array(result.prefix(24))
    }

    private static func trimEnd(_ text: String) -> String {
        var text = text
        while let last = text.last, ".,!?)".contains(last) { text.removeLast() }
        return text
    }

    /// An http(s) URL with a dotted host of letters, digits and hyphens and no credentials, written
    /// as the URL standard would (lowercase host, "/" for an empty path).
    public static func validURL(_ text: String) -> String? {
        guard let components = URLComponents(string: text), let scheme = components.scheme?.lowercased(), ["http", "https"].contains(scheme),
              (components.user ?? "").isEmpty, components.password == nil, let host = components.host?.lowercased(), host.contains(".") else { return nil }
        let valid = host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { part in
            !part.isEmpty && !part.hasPrefix("-") && !part.hasSuffix("-") && part.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
        }
        guard valid else { return nil }
        var url = "\(scheme)://\(host)"
        if let port = components.port { url += ":\(port)" }
        url += components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        if let query = components.percentEncodedQuery { url += "?\(query)" }
        if let fragment = components.percentEncodedFragment { url += "#\(fragment)" }
        return url
    }
}
