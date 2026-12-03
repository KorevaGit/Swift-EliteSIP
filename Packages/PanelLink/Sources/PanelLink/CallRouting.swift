import Foundation

public struct RoutingRule: Codable, Equatable, Sendable {
    public var match: String
    public var value: String
    public var action: String?
    public var target: String?
    public var comment: String?
    public var expiresAt: String?

    public init(match: String = "number", value: String = "", action: String? = nil, target: String? = nil) {
        self.match = match
        self.value = value
        self.action = action
        self.target = target
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        match = try fields.decode(String.self, forKey: .match).lowercased()
        value = try fields.decode(String.self, forKey: .value)
        if match == "category" { value = value.lowercased() }
        action = try fields.decodeIfPresent(String.self, forKey: .action)?.lowercased()
        target = try fields.decodeIfPresent(String.self, forKey: .target)
        expiresAt = try fields.decodeIfPresent(String.self, forKey: .expiresAt)
        comment = try fields.decodeIfPresent(String.self, forKey: .comment)
    }

    private static func digits(_ text: String) -> String {
        text.filter { $0.isASCII && $0.isNumber }
    }

    static func national(_ text: String) -> String {
        let n = digits(text)
        if n.count == 11 && (n.hasPrefix("7") || n.hasPrefix("8")) { return String(n.dropFirst()) }
        return n
    }

    public static func category(_ text: String) -> String {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let n = digits(raw)
        if n.isEmpty || ["anonymous","unknown","restricted","unavailable","private"].contains(where: raw.contains) { return "hidden" }
        if raw.hasPrefix("+") && !raw.hasPrefix("+7") || n.hasPrefix("00") || n.count > 11 || n.count == 11 && national(n).count == 11 { return "international" }
        let local = national(n)
        if (2...5).contains(local.count) { return "internal" }
        guard local.count == 10 else { return "other" }
        if local.hasPrefix("80") { return "tollfree" }
        switch local.first {
        case "9": return "mobile"
        case "3","4","8": return "landline"
        case "7": return "international"
        default: return "other"
        }
    }

    public func matches(_ caller: String, now: Date = Date()) -> Bool {
        if let expiresAt, !expiresAt.isEmpty {
            let formatter = ISO8601DateFormatter()
            let date = formatter.date(from: expiresAt)
            formatter.formatOptions.insert(.withFractionalSeconds)
            guard let until = date ?? formatter.date(from: expiresAt), until > now else { return false }
        }
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch match.lowercased() {
        case "number": return !Self.national(v).isEmpty && Self.national(v) == Self.national(caller)
        case "category": return v.lowercased() == Self.category(caller)
        case "prefix":
            let prefix = Self.digits(v.hasPrefix("+7") ? String(v.dropFirst(2)) : v)
            return !prefix.isEmpty && Self.category(caller) != "hidden" && Self.national(caller).hasPrefix(prefix)
        default: return false
        }
    }
}

public struct RoutingPolicy: Codable, Equatable, Sendable {
    public var enabled: Bool?
    public var revision: Int?
    public var presets: [String]?
    public var rules: [RoutingRule]
    public init() { rules = [] }

    public func transferTarget(for caller: String) -> String? {
        guard enabled == true else { return nil }
        for rule in rules where rule.matches(caller) {
            if let target = rule.target?.trimmingCharacters(in: .whitespacesAndNewlines), !target.isEmpty {
                return target
            }
        }
        return nil
    }

    public func active(for preset: String) -> Bool { presets?.contains(preset) ?? (enabled == true) }

    /// Первое действующее подходящее действие фильтра (`reject`, `skip`, `silent`) или `nil`.
    public func filterAction(for caller: String, preset: String, now: Date = Date()) -> String? {
        guard active(for: preset) else { return nil }
        return rules.first(where: { $0.matches(caller, now: now) })?.action?.lowercased()
    }
}
