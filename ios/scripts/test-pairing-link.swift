import Foundation
@main struct CheckPairingLink {
    static func main() {
        let code = String(repeating: "A", count: 48)
        let valid = URL(string: "operator://pair?server=http%3A%2F%2F192.0.2.7%3A12332&code=\(code)")!
        assert(PairingLink(url: valid)?.platform.host == "192.0.2.7")
        assert(PairingLink(url: valid)?.code == code)
        assert(PairingLink(qrCode: valid.absoluteString)?.code == code)
        assert(PairingLink(url: URL(string: valid.absoluteString.replacingOccurrences(of: "operator://", with: "other://"))!) == nil)
        assert(PairingLink(qrCode: "http://192.0.2.7:12332/pair#code=\(code)")?.platform.absoluteString == "http://192.0.2.7:12332")
        assert(PairingLink(qrCode: "https://example.com/pair#code=\(code)")?.code == code)
        for text in ["https://example.com/wrong#code=\(code)", "https://user:secret@example.com/pair#code=\(code)", "https://example.com/pair#code=short"] {
            assert(PairingLink(qrCode: text) == nil)
        }
        for text in ["operator://dictate?server=http://example.com&code=\(code)", "operator://pair?server=file:///tmp&code=\(code)", "operator://pair?server=http://example.com&code=short", "operator://pair?server=http://user:secret@example.com&code=\(code)"] {
            assert(PairingLink(url: URL(string: text)!) == nil)
        }
        print("Pairing link checks passed")
    }
}
