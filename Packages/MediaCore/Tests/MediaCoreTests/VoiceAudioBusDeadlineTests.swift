import Compat
import Foundation
import Testing
@testable import MediaCore

@Suite("Шина звука: дедлайн и переключение маршрута")
struct VoiceAudioBusDeadlineTests {

    private final class FakeDriver: VoiceAudioEngineDriver, @unchecked Sendable {
        struct State {
            var configuration: VoiceAudioEngine.Configuration
            var startCount = 0
            var stopCount = 0
            var restartCount = 0
        }

        let state: UnfairLock<State>
        let startBehavior: @Sendable (VoiceAudioEngine.Configuration) throws -> Void

        private let handlersLock = UnfairLock(initialState: VoiceAudioBus.Handlers())

        var onDiagnostic: (@Sendable (String) -> Void)? {
            get { handlersLock.withLock { $0.diagnostic } }
            set { handlersLock.withLock { $0.diagnostic = newValue } }
        }
        var onEvent: (@Sendable (VoiceAudioEngine.Event) -> Void)? {
            get { handlersLock.withLock { $0.event } }
            set { handlersLock.withLock { $0.event = newValue } }
        }
        var onEncodedFrame: (@Sendable (Data) -> Void)? {
            get { handlersLock.withLock { $0.encodedFrame } }
            set { handlersLock.withLock { $0.encodedFrame = newValue } }
        }
        var onDecodedSamples: (@Sendable ([Int16]) -> Void)? {
            get { handlersLock.withLock { $0.decodedSamples } }
            set { handlersLock.withLock { $0.decodedSamples = newValue } }
        }
        var onNeedsFrame: (@Sendable () -> VoiceAudioEngine.PlaybackFrame?)? {
            get { handlersLock.withLock { $0.needsFrame } }
            set { handlersLock.withLock { $0.needsFrame = newValue } }
        }

        init(
            configuration: VoiceAudioEngine.Configuration = .init(),
            startBehavior: @escaping @Sendable (VoiceAudioEngine.Configuration) throws -> Void = { _ in }
        ) {
            self.state = UnfairLock(initialState: State(configuration: configuration))
            self.startBehavior = startBehavior
        }

        func reconfigure(to configuration: VoiceAudioEngine.Configuration) throws {
            state.withLock { $0.configuration = configuration }
        }

        func start() throws {
            let config = state.withLock { s -> VoiceAudioEngine.Configuration in
                s.startCount += 1
                return s.configuration
            }
            try startBehavior(config)
        }

        func stop() {
            state.withLock { $0.stopCount += 1 }
        }

        func restart(reason: String) {
            state.withLock { $0.restartCount += 1 }
        }

        var stopCount: Int { state.withLock { $0.stopCount } }
        var startCount: Int { state.withLock { $0.startCount } }
        var hasEncodedHandler: Bool { onEncodedFrame != nil }
    }

    private final class OwnerBox {}
    private enum FakeError: Error { case deviceUnavailable }

    private func config(in input: String?, out output: String?) -> VoiceAudioEngine.Configuration {
        VoiceAudioEngine.Configuration(inputDeviceUID: input, outputDeviceUID: output)
    }

    private func waitUntil(timeout: TimeInterval = 5.0, _ predicate: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            Thread.sleep(forTimeInterval: 0.01)
        }
        return predicate()
    }

    @Test("Зависшее открытие не блокирует шину, отмечает пару и позволяет сразу перейти на запасное устройство")
    func timeoutUnblocksBusForFallbackAndCleansUpOnReturn() throws {
        let unblockHeadset = DispatchSemaphore(value: 0)
        let hungDriver = FakeDriver { config in
            if config.inputDeviceUID == "headset-in" {
                _ = unblockHeadset.wait(timeout: .now() + 5)
            }
        }
        let createdDrivers = UnfairLock(initialState: [FakeDriver]())

        let bus = VoiceAudioBus(
            driver: hungDriver,
            factory: { config in
                let driver = FakeDriver(configuration: config)
                createdDrivers.withLock { $0.append(driver) }
                return driver
            },
            startDeadline: 0.08,
            retirementDelay: 60
        )

        let owner = OwnerBox()
        let token = ObjectIdentifier(owner)
        var handlers = VoiceAudioBus.Handlers()
        handlers.encodedFrame = { _ in }

        let headset = config(in: "headset-in", out: "headset-out")
        do {
            try bus.claim(token, configuration: headset, handlers: handlers)
            Issue.record("Ожидалась ошибка startTimedOut")
        } catch VoiceAudioEngine.AudioError.startTimedOut {
            // ожидаемо
        }

        #expect(!bus.isOwner(token))
        #expect(bus.isDeviceHung)
        #expect(bus.isDeviceHung(inputUID: "headset-in", outputUID: "headset-out"))
        #expect(!bus.isDeviceHung(inputUID: "builtin-in", outputUID: "builtin-out"))
        #expect(!hungDriver.hasEncodedHandler)

        // Повторная попытка открыть ту же зависшую пару отсекается сразу.
        do {
            try bus.claim(token, configuration: headset, handlers: handlers)
            Issue.record("Ожидалась ошибка deviceHung")
        } catch VoiceAudioEngine.AudioError.deviceHung {
            // ожидаемо
        }

        // А переключение на встроенный запасной звук проходит без ожидания.
        let fallback = config(in: "builtin-in", out: "builtin-out")
        try bus.claim(token, configuration: fallback, handlers: handlers)
        #expect(bus.isOwner(token))

        // Когда зависший драйвер наконец возвращается, брошенный движок
        // останавливается сам и флаг зависания снимается.
        let stopsBeforeUnblock = hungDriver.stopCount
        unblockHeadset.signal()
        #expect(waitUntil { !bus.isDeviceHung })
        #expect(hungDriver.stopCount == stopsBeforeUnblock + 1)

        // Запасной тракт при этом не пострадал.
        #expect(bus.isOwner(token))
        bus.release(token)
    }

    @Test("trySwitchRoute при отказе кандидата оставляет текущий рабочий тракт нетронутым")
    func trySwitchRouteKeepsWorkingEngineOnCandidateFailure() throws {
        let initialDriver = FakeDriver()
        let bus = VoiceAudioBus(
            driver: initialDriver,
            factory: { config in
                FakeDriver(configuration: config) { _ in
                    throw FakeError.deviceUnavailable
                }
            },
            startDeadline: 0.1,
            retirementDelay: 60
        )

        let owner = OwnerBox()
        let token = ObjectIdentifier(owner)
        var handlers = VoiceAudioBus.Handlers()
        handlers.encodedFrame = { _ in }

        try bus.claim(token, configuration: config(in: "builtin-in", out: "builtin-out"), handlers: handlers)
        let stopsBeforeSwitch = initialDriver.stopCount

        do {
            _ = try bus.trySwitchRoute(token, configuration: config(in: "headset-in", out: "headset-out"), handlers: handlers)
            Issue.record("Ожидалась ошибка FakeError.deviceUnavailable")
        } catch FakeError.deviceUnavailable {
            // ожидаемо
        }

        #expect(bus.isOwner(token))
        #expect(initialDriver.stopCount == stopsBeforeSwitch)
        #expect(initialDriver.hasEncodedHandler)
    }

    @Test("trySwitchRoute при зависании кандидата сохраняет запасной звук, а затем чистит кандидата")
    func trySwitchRouteKeepsWorkingEngineOnCandidateTimeout() throws {
        let unblockCandidate = DispatchSemaphore(value: 0)
        let candidateRef = UnfairLock<FakeDriver?>(initialState: nil)
        let workingDriver = FakeDriver()

        let bus = VoiceAudioBus(
            driver: workingDriver,
            factory: { config in
                let driver = FakeDriver(configuration: config) { _ in
                    _ = unblockCandidate.wait(timeout: .now() + 5)
                }
                candidateRef.withLock { $0 = driver }
                return driver
            },
            startDeadline: 0.08,
            retirementDelay: 60
        )

        let owner = OwnerBox()
        let token = ObjectIdentifier(owner)
        var handlers = VoiceAudioBus.Handlers()
        handlers.encodedFrame = { _ in }

        try bus.claim(token, configuration: config(in: "builtin-in", out: "builtin-out"), handlers: handlers)
        let stopsBeforeSwitch = workingDriver.stopCount

        do {
            _ = try bus.trySwitchRoute(token, configuration: config(in: "headset-in", out: "headset-out"), handlers: handlers)
            Issue.record("Ожидалась ошибка startTimedOut")
        } catch VoiceAudioEngine.AudioError.startTimedOut {
            // ожидаемо
        }

        // Рабочий тракт продолжает жить, пока гарнитура висит.
        #expect(bus.isOwner(token))
        #expect(workingDriver.stopCount == stopsBeforeSwitch)
        #expect(workingDriver.hasEncodedHandler)
        #expect(bus.isDeviceHung)

        // Пока есть зависший кандидат, повторный trySwitchRoute тихо возвращает false.
        let secondAttempt = try bus.trySwitchRoute(
            token,
            configuration: config(in: "headset-in", out: "headset-out"),
            handlers: handlers
        )
        #expect(!secondAttempt)

        // После возврата зависшего кандидата он останавливается сам.
        unblockCandidate.signal()
        #expect(waitUntil { !bus.isDeviceHung })
        let candidate = candidateRef.withLock { $0 }
        #expect(candidate?.stopCount == 1)
    }

    @Test("trySwitchRoute при успехе переносит обработчики на новый движок и останавливает прежний")
    func trySwitchRouteSwapsEngineOnSuccess() throws {
        let initialDriver = FakeDriver()
        let candidateRef = UnfairLock<FakeDriver?>(initialState: nil)

        let bus = VoiceAudioBus(
            driver: initialDriver,
            factory: { config in
                let driver = FakeDriver(configuration: config)
                candidateRef.withLock { $0 = driver }
                return driver
            },
            startDeadline: 0.2,
            retirementDelay: 60
        )

        let owner = OwnerBox()
        let token = ObjectIdentifier(owner)
        var handlers = VoiceAudioBus.Handlers()
        handlers.encodedFrame = { _ in }

        try bus.claim(token, configuration: config(in: "builtin-in", out: "builtin-out"), handlers: handlers)
        let stopsBeforeSwitch = initialDriver.stopCount

        let switched = try bus.trySwitchRoute(
            token,
            configuration: config(in: "headset-in", out: "headset-out"),
            handlers: handlers
        )
        #expect(switched)
        #expect(bus.isOwner(token))
        #expect(!initialDriver.hasEncodedHandler)

        let candidate = candidateRef.withLock { $0 }
        #expect(candidate?.startCount == 1)
        #expect(candidate?.hasEncodedHandler == true)
        #expect(waitUntil { initialDriver.stopCount == stopsBeforeSwitch + 1 })
    }
}
