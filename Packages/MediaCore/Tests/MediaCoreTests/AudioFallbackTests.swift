import CoreAudio
import Foundation
import Testing
@testable import MediaCore

@Suite("Запасной звук")
struct AudioFallbackTests {

    private func device(
        id: AudioDeviceID = 1,
        name: String,
        transport: AudioDevice.Transport,
        input: Int,
        output: Int
    ) -> AudioDevice {
        AudioDevice(
            id: id,
            uid: "uid-\(id)-\(name)",
            name: name,
            transport: transport,
            inputChannels: input,
            outputChannels: output,
            sampleRate: 48000
        )
    }

    @Test("Выбирает встроенные микрофон и динамики, игнорируя внешние устройства")
    func picksBuiltInPairOverExternal() {
        let devices = [
            device(id: 1, name: "Logitech USB Headset", transport: .usb, input: 1, output: 2),
            device(id: 2, name: "LG UltraFine HDMI", transport: .hdmi, input: 0, output: 2),
            device(id: 3, name: "AirPods Pro", transport: .bluetooth, input: 1, output: 2),
            device(id: 4, name: "BlackHole 2ch", transport: .virtual, input: 2, output: 2),
            device(id: 5, name: "MacBook Pro Microphone", transport: .builtIn, input: 1, output: 0),
            device(id: 6, name: "MacBook Pro Speakers", transport: .builtIn, input: 0, output: 2),
        ]

        let choice = AudioFallback.pick(from: devices)
        #expect(choice?.input.name == "MacBook Pro Microphone")
        #expect(choice?.output.name == "MacBook Pro Speakers")
    }

    @Test("Пропускает встроенные микрофоны вебкамер")
    func skipsCameraMicrophones() {
        let devices = [
            device(id: 1, name: "FaceTime HD Camera", transport: .builtIn, input: 1, output: 0),
            device(id: 2, name: "iSight Microphone", transport: .builtIn, input: 1, output: 0),
            device(id: 3, name: "Веб-камера встроенная", transport: .builtIn, input: 1, output: 0),
            device(id: 4, name: "MacBook Air Microphone", transport: .builtIn, input: 1, output: 0),
            device(id: 5, name: "MacBook Air Speakers", transport: .builtIn, input: 0, output: 2),
        ]

        let choice = AudioFallback.pick(from: devices)
        #expect(choice?.input.name == "MacBook Air Microphone")
        #expect(choice?.output.name == "MacBook Air Speakers")
    }

    @Test("Возвращает nil, если нет встроенного микрофона или динамиков")
    func returnsNilWhenEitherSideMissing() {
        let onlyOutput = [
            device(id: 1, name: "USB Headset", transport: .usb, input: 1, output: 2),
            device(id: 2, name: "Mac mini Speakers", transport: .builtIn, input: 0, output: 2),
        ]
        #expect(AudioFallback.pick(from: onlyOutput) == nil)

        let onlyInput = [
            device(id: 1, name: "MacBook Pro Microphone", transport: .builtIn, input: 1, output: 0),
            device(id: 2, name: "HDMI Monitor", transport: .hdmi, input: 0, output: 2),
        ]
        #expect(AudioFallback.pick(from: onlyInput) == nil)
    }

    @Test("Опознаёт популярные имена вебкамер и не путает обычные микрофоны")
    func detectsCameraNames() {
        #expect(AudioFallback.isCamera("HD Pro Webcam C920"))
        #expect(AudioFallback.isCamera("Logitech BRIO"))
        #expect(AudioFallback.isCamera("Razer Kiyo Pro"))
        #expect(AudioFallback.isCamera("FaceTime HD Camera"))
        #expect(AudioFallback.isCamera("Камера MacBook"))
        #expect(!AudioFallback.isCamera("MacBook Pro Microphone"))
        #expect(!AudioFallback.isCamera("Встроенный микрофон"))
        #expect(!AudioFallback.isCamera(""))
    }
}
