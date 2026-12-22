import Foundation

/// A QR pairing link carries a temporary code, never a device token.
struct PairingLink: Identifiable {
    let platform: URL
    let code: String
    var id: String { platform.absoluteString + code }

    init?(url: URL) {
        guard ProductIdentity.urlSchemes.contains(url.scheme ?? ""), url.host == "pair",
              let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let server = parts.queryItems?.first(where: { $0.name == "server" })?.value,
              let platform = URL(string: server),
              ["http", "https"].contains(platform.scheme ?? ""), platform.host != nil,
              platform.user == nil, platform.password == nil,
              platform.query == nil, platform.fragment == nil,
              platform.path.isEmpty || platform.path == "/",
              let code = parts.queryItems?.first(where: { $0.name == "code" })?.value,
              code.count == 48, code.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return nil }
        self.platform = platform
        self.code = code
    }
    /// The server QR uses a web handoff with the temporary code in its fragment.
    init?(qrCode: String) {
        guard let url = URL(string: qrCode) else { return nil }
        if ProductIdentity.urlSchemes.contains(url.scheme ?? "") { self.init(url: url); return }
        guard var server = URLComponents(url: url, resolvingAgainstBaseURL: false),
              ["http", "https"].contains(server.scheme ?? ""),
              server.path == "/pair", server.query == nil,
              let fragment = server.fragment,
              let code = URLComponents(string: "?" + fragment)?.queryItems?.first(where: { $0.name == "code" })?.value else { return nil }
        server.path = ""
        server.fragment = nil
        guard let address = server.url?.absoluteString else { return nil }
        var link = URLComponents()
        link.scheme = "operator"
        link.host = "pair"
        link.queryItems = [URLQueryItem(name: "server", value: address), URLQueryItem(name: "code", value: code)]
        guard let url = link.url else { return nil }
        self.init(url: url)
    }
}
