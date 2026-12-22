import Foundation

/// A stored transcript (legacy `state/runs.json` or TranscriptArchive). Stored runs are checked
/// for `id` and `text`: every other field may be missing or of an older shape, so a field of
/// another type than expected reads as nil and stays in `extra` as stored. Fields nothing reads
/// any more (`audioPath`, `vocabulary`, `runtime`) stay in `extra` too.
public struct Run: Sendable, Hashable, Codable, Identifiable {
    public enum Mode: String, Sendable, Codable { case dictation, routine }
    /// "pasted": the paste shortcut was sent; "not_pasted": skipped, only copied.
    public enum Delivery: String, Sendable, Codable { case pasted, copied, notPasted = "not_pasted" }

    public var id: String
    public var text: String
    public var mode: Mode?
    public var model: String?
    /// Processing time in seconds.
    public var seconds: Double?
    /// Speech length in seconds.
    public var duration: Double?
    public var language: String?
    /// ISO 8601.
    public var created: String?
    /// The app focused when recording started, and a browser page title.
    public var appId: String?
    public var appName: String?
    public var place: String?
    public var delivery: Delivery?
    /// Post-processing (`RunCleanup`), Dictionary term fixes, the speech route and where the model
    /// calls ran (`RunServer`), as stored.
    public var cleanup: StoredJSON?
    public var termFix: StoredJSON?
    public var route: StoredJSON?
    public var server: StoredJSON?
    /// Every other stored field, and known fields of an unexpected type.
    public var extra: [String: StoredJSON] = [:]

    public init(id: String, text: String, mode: Mode? = nil, model: String? = nil, seconds: Double? = nil,
                duration: Double? = nil, language: String? = nil, created: String? = nil, appId: String? = nil,
                appName: String? = nil, place: String? = nil, delivery: Delivery? = nil) {
        self.id = id; self.text = text; self.mode = mode; self.model = model; self.seconds = seconds
        self.duration = duration; self.language = language; self.created = created; self.appId = appId
        self.appName = appName; self.place = place; self.delivery = delivery
    }

    /// Legacy blank records are invalid. New review records may retain an empty model result.
    public init?(stored: StoredJSON) {
        guard var json = stored.object, let id = json["id"]?.string, let text = json["text"]?.string, (!text.isJSBlank || json["reviewVersion"] != nil) else { return nil }
        self.init(id: id, text: text)
        json["id"] = nil
        json["text"] = nil
        func take<T>(_ key: String, _ read: (StoredJSON) -> T?) -> T? {
            guard let value = json[key], let typed = read(value) else { return nil }
            json[key] = nil
            return typed
        }
        mode = take("mode") { $0.string.flatMap(Mode.init(rawValue:)) }
        model = take("model", \.string)
        seconds = take("seconds", \.number)
        duration = take("duration", \.number)
        language = take("language", \.string)
        created = take("created", \.string)
        appId = take("appId", \.string)
        appName = take("appName", \.string)
        place = take("place", \.string)
        delivery = take("delivery") { $0.string.flatMap(Delivery.init(rawValue:)) }
        cleanup = take("cleanup") { $0 }
        termFix = take("termFix") { $0 }
        route = take("route") { $0 }
        server = take("server") { $0 }
        extra = json
    }

    public var stored: StoredJSON {
        var json = extra
        json["id"] = .string(id)
        json["text"] = .string(text)
        func put(_ key: String, _ value: StoredJSON?) { if let value { json[key] = value } }
        put("mode", mode.map { .string($0.rawValue) })
        put("model", model.map(StoredJSON.string))
        put("seconds", seconds.map(Run.number))
        put("duration", duration.map(Run.number))
        put("language", language.map(StoredJSON.string))
        put("created", created.map(StoredJSON.string))
        put("appId", appId.map(StoredJSON.string))
        put("appName", appName.map(StoredJSON.string))
        put("place", place.map(StoredJSON.string))
        put("delivery", delivery.map { .string($0.rawValue) })
        put("cleanup", cleanup)
        put("termFix", termFix)
        put("route", route)
        put("server", server)
        return .object(json)
    }

    /// Whole numbers stay integers, as JavaScript writes them.
    private static func number(_ value: Double) -> StoredJSON {
        if value.rounded() == value, abs(value) < 9e15 { return .int(Int64(value)) }
        return .double(value)
    }

    public init(from decoder: any Decoder) throws {
        let value = try StoredJSON(from: decoder)
        guard let run = Run(stored: value) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "A run needs an id and a nonblank text."))
        }
        self = run
    }

    public func encode(to encoder: any Encoder) throws { try stored.encode(to: encoder) }
}
