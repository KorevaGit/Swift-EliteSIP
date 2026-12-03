import Foundation
import Testing
@testable import MediaCore

@Suite("Политика восстановления звука")
struct AudioRecoveryPolicyTests {

    @Test("Новый вызов получает 486 только при включённой настройке и до истечения 12 с окна")
    func rejectsIncomingOnlyWhenEnabledAndWithinWindow() {
        #expect(!AudioRecoveryPolicy.shouldRejectIncoming(enabled: false, deadlines: [15_000], now: 10_000))
        #expect(AudioRecoveryPolicy.shouldRejectIncoming(enabled: true, deadlines: [0, 15_000], now: 10_000))
        #expect(!AudioRecoveryPolicy.shouldRejectIncoming(enabled: true, deadlines: [0, 15_000], now: 15_000))
        #expect(!AudioRecoveryPolicy.shouldRejectIncoming(enabled: true, deadlines: [0, 15_000], now: 16_000))
        #expect(!AudioRecoveryPolicy.shouldRejectIncoming(enabled: true, deadlines: [], now: 10_000))
    }

    @Test("Возврат на гарнитуру не запускается, пока драйвер ещё висит")
    func skipsReturnWhileDeviceHung() {
        let ready = AudioRecoveryPolicy.canAttemptHeadsetReturn(
            isDeviceHung: true,
            originalInputUID: "usb-headset-in",
            originalOutputUID: "usb-headset-out",
            fallbackInputUID: "builtin-mic",
            fallbackOutputUID: "builtin-spk",
            availableInputUIDs: ["usb-headset-in", "builtin-mic"],
            availableOutputUIDs: ["usb-headset-out", "builtin-spk"],
            defaultInputUID: "usb-headset-in",
            defaultOutputUID: "usb-headset-out"
        )
        #expect(!ready)
    }

    @Test("При явно выбранной гарнитуре ждёт появления обоих её UID")
    func explicitHeadsetWaitsUntilPresent() {
        let missing = AudioRecoveryPolicy.canAttemptHeadsetReturn(
            isDeviceHung: false,
            originalInputUID: "usb-headset-in",
            originalOutputUID: "usb-headset-out",
            fallbackInputUID: "builtin-mic",
            fallbackOutputUID: "builtin-spk",
            availableInputUIDs: ["builtin-mic"],
            availableOutputUIDs: ["builtin-spk"],
            defaultInputUID: "builtin-mic",
            defaultOutputUID: "builtin-spk"
        )
        #expect(!missing)

        let back = AudioRecoveryPolicy.canAttemptHeadsetReturn(
            isDeviceHung: false,
            originalInputUID: "usb-headset-in",
            originalOutputUID: "usb-headset-out",
            fallbackInputUID: "builtin-mic",
            fallbackOutputUID: "builtin-spk",
            availableInputUIDs: ["usb-headset-in", "builtin-mic"],
            availableOutputUIDs: ["usb-headset-out", "builtin-spk"],
            defaultInputUID: "builtin-mic",
            defaultOutputUID: "builtin-spk"
        )
        #expect(back)
    }

    @Test("При системном устройстве по умолчанию ждёт ухода умолчаний со встроенной карты")
    func systemDefaultWaitsForHeadsetToTakeDefault() {
        let stillBuiltIn = AudioRecoveryPolicy.canAttemptHeadsetReturn(
            isDeviceHung: false,
            originalInputUID: nil,
            originalOutputUID: nil,
            fallbackInputUID: "builtin-mic",
            fallbackOutputUID: "builtin-spk",
            availableInputUIDs: ["builtin-mic"],
            availableOutputUIDs: ["builtin-spk"],
            defaultInputUID: "builtin-mic",
            defaultOutputUID: "builtin-spk"
        )
        #expect(!stillBuiltIn)

        let headsetBack = AudioRecoveryPolicy.canAttemptHeadsetReturn(
            isDeviceHung: false,
            originalInputUID: nil,
            originalOutputUID: nil,
            fallbackInputUID: "builtin-mic",
            fallbackOutputUID: "builtin-spk",
            availableInputUIDs: ["airpods-in", "builtin-mic"],
            availableOutputUIDs: ["airpods-out", "builtin-spk"],
            defaultInputUID: "airpods-in",
            defaultOutputUID: "airpods-out"
        )
        #expect(headsetBack)
    }
}
