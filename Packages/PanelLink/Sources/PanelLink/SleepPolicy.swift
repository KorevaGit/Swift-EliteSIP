import Foundation

/// Политика запрета автоматического сна системы, присланная из Spark.
///
/// Режимы:
/// - `default` — запрещать автоматический сон, пока оператор на линии (`!offlineByChoice`);
/// - `always` — запрещать автоматический сон всегда;
/// - `registered` — запрещать, пока активна регистрация на АТС и не включён «Отключён»;
/// - `work_hours` — запрещать в интервале `[start, end)` по локальному времени
///   (допустим переход через полночь, например `22:00`–`06:00`).
public struct SleepPolicy: Sendable, Equatable, Codable {
    public var mode: String
    public var start: String?
    public var end: String?

    public init(mode: String, start: String? = nil, end: String? = nil) {
        self.mode = mode
        self.start = start
        self.end = end
    }

    public var isValid: Bool {
        switch mode {
        case "default", "always", "registered":
            return start == nil && end == nil
        case "work_hours":
            guard let startMinutes = Self.parseMinutes(start),
                  let endMinutes = Self.parseMinutes(end)
            else { return false }
            return startMinutes != endMinutes
        default:
            return false
        }
    }

    /// Нужно ли удерживать запрет автоматического сна в указанное локальное время.
    public func shouldHold(
        offlineByChoice: Bool,
        registered: Bool,
        localDate: Date = Date(),
        calendar: Calendar = .current
    ) -> Bool {
        let components = calendar.dateComponents([.hour, .minute], from: localDate)
        let minutes = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        return shouldHold(offlineByChoice: offlineByChoice, registered: registered, localMinutes: minutes)
    }

    /// Прямой расчёт по минутам от полуночи (`0..<1440`).
    public func shouldHold(offlineByChoice: Bool, registered: Bool, localMinutes: Int) -> Bool {
        switch mode {
        case "always":
            return true
        case "registered":
            return registered && !offlineByChoice
        case "work_hours":
            guard let startMinutes = Self.parseMinutes(start),
                  let endMinutes = Self.parseMinutes(end)
            else { return !offlineByChoice }
            return Self.isInWindow(localMinutes, start: startMinutes, end: endMinutes)
        default:
            return !offlineByChoice
        }
    }

    /// Разбирает время строго в формате `HH:mm` (`00:00`–`23:59`) в минуты от полуночи.
    public static func parseMinutes(_ raw: String?) -> Int? {
        guard let raw, raw.count == 5 else { return nil }
        let bytes = Array(raw.utf8)
        guard bytes[2] == UInt8(ascii: ":"),
              bytes[0] >= UInt8(ascii: "0"), bytes[0] <= UInt8(ascii: "9"),
              bytes[1] >= UInt8(ascii: "0"), bytes[1] <= UInt8(ascii: "9"),
              bytes[3] >= UInt8(ascii: "0"), bytes[3] <= UInt8(ascii: "9"),
              bytes[4] >= UInt8(ascii: "0"), bytes[4] <= UInt8(ascii: "9")
        else { return nil }
        let hour = Int(bytes[0] - UInt8(ascii: "0")) * 10 + Int(bytes[1] - UInt8(ascii: "0"))
        let minute = Int(bytes[3] - UInt8(ascii: "0")) * 10 + Int(bytes[4] - UInt8(ascii: "0"))
        guard (0..<24).contains(hour), (0..<60).contains(minute) else { return nil }
        return hour * 60 + minute
    }

    private static func isInWindow(_ value: Int, start: Int, end: Int) -> Bool {
        if start < end {
            return value >= start && value < end
        }
        if start > end {
            return value >= start || value < end
        }
        return false
    }
}
