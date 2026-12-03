import Foundation

/// Запасной звук на время отказа или зависания основной гарнитуры.
///
/// Берёт только встроенные микрофон и динамики (`AudioDevice.Transport.builtIn`),
/// исключая микрофоны вебкамер: внешние USB-устройства, мониторы HDMI/DisplayPort
/// и виртуальные карты в запас не идут.
public enum AudioFallback {

    public struct Choice: Sendable, Equatable {
        public let input: AudioDevice
        public let output: AudioDevice

        public init(input: AudioDevice, output: AudioDevice) {
            self.input = input
            self.output = output
        }
    }

    public static func find() -> Choice? {
        pick(from: AudioDeviceCatalog.devices())
    }

    public static func pick(from devices: [AudioDevice]) -> Choice? {
        let input = devices.first { $0.isInput && $0.transport == .builtIn && !isCamera($0.name) }
        let output = devices.first { $0.isOutput && $0.transport == .builtIn }
        guard let input, let output else { return nil }
        return Choice(input: input, output: output)
    }

    /// Опознаёт микрофон вебкамеры по имени устройства.
    public static func isCamera(_ name: String) -> Bool {
        guard !name.isEmpty else { return false }
        let range = NSRange(name.startIndex..<name.endIndex, in: name)
        return cameraRegex.firstMatch(in: name, range: range) != nil
    }

    // не переводится: системные названия устройств вебкамер
    private static let cameraRegex: NSRegularExpression = {
        let pattern = #"web\s?cam|camera|камер|веб-?кам|lifecam|streamcam|facecam|isight|\bbrio\b|\bkiyo\b|\bc(270|310|505|615|920|922|925|930|960|980)\w*\b"#
        return try! NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
    }()
}
