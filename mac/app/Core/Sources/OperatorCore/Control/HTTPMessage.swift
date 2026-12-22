import Foundation

/// One request or response header.
public struct HTTPHeader: Sendable, Equatable {
    public var name: String
    public var value: String
    public init(_ name: String, _ value: String) { self.name = name; self.value = value }
}

/// A parsed HTTP/1.1 request. The body is read only when it is small and not streamed
/// (`HTTPLimits.body`); otherwise `bodyUnread` is true and the dictation routes answer 413,
/// as tiny_http's lazy body did for Tauri.
public struct HTTPRequest: Sendable, Equatable {
    public var method: String
    /// The request target as sent (path and query): `/status?x` is not `/status`.
    public var target: String
    public var version: String
    public var headers: [HTTPHeader]
    public var body: Data
    public var bodyUnread: Bool

    public init(method: String, target: String, version: String = "HTTP/1.1", headers: [HTTPHeader] = [], body: Data = Data(), bodyUnread: Bool = false) {
        self.method = method; self.target = target; self.version = version
        self.headers = headers; self.body = body; self.bodyUnread = bodyUnread
    }

    /// The first header of that name, any case.
    public func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
    public var contentLength: Int? { header("Content-Length").flatMap { Int($0) } }
}

/// A response. `serialized()` adds Content-Length and `Connection: close`: the server answers one
/// request per connection.
public struct HTTPResponse: Sendable, Equatable {
    public var status: Int
    public var headers: [HTTPHeader]
    public var body: Data

    public init(status: Int, headers: [HTTPHeader] = [], body: Data = Data()) {
        self.status = status; self.headers = headers; self.body = body
    }
    public func header(_ name: String) -> String? {
        headers.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
    /// The body as JSON, for tests and callers.
    public var json: ControlJSON? { body.isEmpty ? nil : ControlJSON.parse(body) }

    public func serialized() -> Data {
        var head = "HTTP/1.1 \(status) \(HTTPResponse.reason(status))\r\n"
        for header in headers { head += "\(header.name): \(header.value)\r\n" }
        if status != 204 && status != 304 { head += "Content-Length: \(body.count)\r\n" }
        head += "Connection: close\r\n\r\n"
        var data = Data(head.utf8)
        if status != 204 && status != 304 { data.append(body) }
        return data
    }

    public static func reason(_ status: Int) -> String {
        switch status {
        case 200: "OK"
        case 202: "Accepted"
        case 204: "No Content"
        case 400: "Bad Request"
        case 401: "Unauthorized"
        case 403: "Forbidden"
        case 404: "Not Found"
        case 405: "Method Not Allowed"
        case 408: "Request Timeout"
        case 409: "Conflict"
        case 413: "Payload Too Large"
        case 422: "Unprocessable Content"
        case 431: "Request Header Fields Too Large"
        case 500: "Internal Server Error"
        case 503: "Service Unavailable"
        case 504: "Gateway Timeout"
        case 505: "HTTP Version Not Supported"
        default: "Status"
        }
    }
}

/// Size limits of the Local API.
public enum HTTPLimits {
    /// Request bodies (Tauri: `body_length() > 1024` → 413).
    public static let body = 1024
    /// The request line and headers together (new in the native server; tiny_http had none).
    public static let head = 16 * 1024
    public static let headerCount = 100
}

public enum HTTPParseResult: Sendable, Equatable {
    /// More bytes are needed.
    case incomplete
    case complete(HTTPRequest)
    /// Malformed or too large: answer this and close.
    case invalid(HTTPResponse)
}

/// Parses one request from the bytes received so far.
public enum HTTPRequestParser {
    private static let end = Data("\r\n\r\n".utf8)

    public static func parse(_ buffer: Data) -> HTTPParseResult {
        guard let headEnd = buffer.range(of: end) else {
            return buffer.count > HTTPLimits.head ? .invalid(error(431, "Request headers are too large")) : .incomplete
        }
        let headCount = headEnd.lowerBound - buffer.startIndex
        if headCount > HTTPLimits.head { return .invalid(error(431, "Request headers are too large")) }
        guard let head = String(data: buffer[buffer.startIndex..<headEnd.lowerBound], encoding: .utf8) else {
            return .invalid(error(400, "Invalid request"))
        }
        var lines = head.components(separatedBy: "\r\n")
        let requestLine = lines.removeFirst().split(separator: " ", omittingEmptySubsequences: false)
        guard requestLine.count == 3, !requestLine[0].isEmpty, requestLine[1].hasPrefix("/") || requestLine[1] == "*" else {
            return .invalid(error(400, "Invalid request"))
        }
        let version = String(requestLine[2])
        guard version == "HTTP/1.1" || version == "HTTP/1.0" else { return .invalid(error(505, "Use HTTP/1.1")) }
        if lines.count > HTTPLimits.headerCount { return .invalid(error(431, "Too many request headers")) }
        var headers: [HTTPHeader] = []
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { return .invalid(error(400, "Invalid header")) }
            let name = String(line[..<colon])
            guard !name.isEmpty, !name.contains(" "), !name.contains("\t") else { return .invalid(error(400, "Invalid header")) }
            headers.append(HTTPHeader(name, line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)))
        }
        var request = HTTPRequest(method: String(requestLine[0]), target: String(requestLine[1]), version: version, headers: headers)
        let streaming = request.header("Transfer-Encoding") != nil
        let lengthText = request.header("Content-Length")
        let length = lengthText.flatMap { Int($0) }
        if lengthText != nil && (length == nil || length! < 0) { return .invalid(error(400, "Invalid Content-Length")) }
        if streaming || (length ?? 0) > HTTPLimits.body {
            // Never read: the dictation routes refuse it with 413; other routes ignore it.
            request.bodyUnread = true
            return .complete(request)
        }
        let bodyStart = headEnd.upperBound
        let needed = length ?? 0
        guard buffer.endIndex - bodyStart >= needed else { return .incomplete }
        request.body = Data(buffer[bodyStart..<(bodyStart + needed)])
        return .complete(request)
    }

    static func error(_ status: Int, _ message: String) -> HTTPResponse {
        ControlResponses.json(status, ["error": .string(message)], cors: nil)
    }
}
