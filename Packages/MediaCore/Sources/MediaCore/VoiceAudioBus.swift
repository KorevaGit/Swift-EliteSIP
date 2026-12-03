import AVFoundation
import Compat
import Foundation

// не переводится: арбитраж маршрута — журнал.

/// Минимальный интерфейс движка для шины — позволяет проверять дедлайн,
/// зависание драйвера и бесшовное переключение маршрута тестами без звуковой карты.
protocol VoiceAudioEngineDriver: AnyObject, Sendable {
    var onDiagnostic: (@Sendable (String) -> Void)? { get set }
    var onEvent: (@Sendable (VoiceAudioEngine.Event) -> Void)? { get set }
    var onEncodedFrame: (@Sendable (Data) -> Void)? { get set }
    var onDecodedSamples: (@Sendable ([Int16]) -> Void)? { get set }
    var onNeedsFrame: (@Sendable () -> VoiceAudioEngine.PlaybackFrame?)? { get set }
    func reconfigure(to configuration: VoiceAudioEngine.Configuration) throws
    func start() throws
    func stop()
    func restart(reason: String)
}

extension VoiceAudioEngine: VoiceAudioEngineDriver {}

/// Один аудиотракт на приложение, который берут по очереди.
///
/// **Зачем.** Микрофон, выход и обработка голоса у оператора одни, а разговоров
/// до трёх, и активная аудиолиния всегда одна (`docs/lines.md`). Раньше это
/// выражалось объектом `VoiceAudioEngine` на каждый звонок: фоновые линии
/// держали свои остановленные движки, активная — работающий. Работало, но
/// стоило падения.
///
/// Шина разводит отбой и освобождение движка во времени, а также ограничивает
/// время открытия устройства дедлайном: зависший драйвер CoreAudio остаётся на
/// своём фоновом потоке, а шина сразу освобождается для запасного маршрута.
public final class VoiceAudioBus: @unchecked Sendable {

    /// Отсрочка освобождения движка после отбоя.
    public static let defaultRetirementDelay: TimeInterval = 1

    /// Сколько ждать подъёма тракта по умолчанию, прежде чем признать устройство зависшим.
    public static let defaultStartDeadline: TimeInterval = 3

    /// Дедлайн открытия тракта в звонке (достаточно для переключения Bluetooth HFP).
    public static let callStartDeadline: TimeInterval = 7

    /// Ключ владельца. Ссылочная тождественность, а не имя: линии приходят и
    /// уходят, а совпадение по Call-ID означало бы, что новая сессия той же
    /// линии может остановить предыдущую.
    public typealias Token = ObjectIdentifier

    /// Обработчики разговора. Переезжают вместе с владением.
    public struct Handlers: Sendable {
        public var diagnostic: (@Sendable (String) -> Void)?
        public var event: (@Sendable (VoiceAudioEngine.Event) -> Void)?
        public var encodedFrame: (@Sendable (Data) -> Void)?
        public var decodedSamples: (@Sendable ([Int16]) -> Void)?
        public var needsFrame: (@Sendable () -> VoiceAudioEngine.PlaybackFrame?)?

        public init() {}
    }

    private struct DevicePair: Equatable {
        var input: String?
        var output: String?
    }

    private struct HungState {
        var devices: [DevicePair] = []
    }

    private struct StartOutcome {
        var result: Result<Void, Error>?
        var timedOut = false
    }

    /// Текущий движок. Заменяется на свежий при освобождении тракта или при
    /// зависании открытия устройства.
    private let current: UnfairLock<any VoiceAudioEngineDriver>
    private let factory: @Sendable (VoiceAudioEngine.Configuration) throws -> any VoiceAudioEngineDriver
    private let startDeadline: TimeInterval
    private let retirementDelay: TimeInterval

    /// Очередь смены владельца. Последовательная: захват и отпускание не должны
    /// наложиться, а зависшее открытие отпускает очередь по дедлайну.
    private let gate = DispatchQueue(label: "com.elite.EliteSIP.audio-bus")
    private let ownership = UnfairLock(initialState: AudioOwnership())
    private let hungState = UnfairLock(initialState: HungState())

    /// Идентификатор брошенного движка, если свежий сразу не собрался. Только на `gate`.
    private var unreplacedAbandonedID: ObjectIdentifier?

    /// Отложенная замена движка. Трогается только на `gate`.
    private var retirement: DispatchWorkItem?
    /// Настройки последнего разговора: под них собирается сменный движок, и по
    /// ним же решается, надо ли вообще его менять. Только на `gate`.
    private var lastConfiguration: VoiceAudioEngine.Configuration?

    public init(
        engine: VoiceAudioEngine,
        startDeadline: TimeInterval = VoiceAudioBus.defaultStartDeadline
    ) {
        self.current = UnfairLock(initialState: engine)
        self.factory = { try VoiceAudioEngine(configuration: $0) }
        self.startDeadline = max(0.05, startDeadline)
        self.retirementDelay = Self.defaultRetirementDelay
    }

    public convenience init(
        configuration: VoiceAudioEngine.Configuration = .init(),
        startDeadline: TimeInterval = VoiceAudioBus.defaultStartDeadline
    ) throws {
        self.init(
            engine: try VoiceAudioEngine(configuration: configuration),
            startDeadline: startDeadline
        )
    }

    init(
        driver: any VoiceAudioEngineDriver,
        factory: @escaping @Sendable (VoiceAudioEngine.Configuration) throws -> any VoiceAudioEngineDriver,
        startDeadline: TimeInterval = VoiceAudioBus.defaultStartDeadline,
        retirementDelay: TimeInterval = VoiceAudioBus.defaultRetirementDelay
    ) {
        self.current = UnfairLock(initialState: driver)
        self.factory = factory
        self.startDeadline = max(0.01, startDeadline)
        self.retirementDelay = retirementDelay
    }

    /// Кто держит тракт сейчас. Нужен фоновым линиям: у них своего движка
    /// больше нет, и «мой ли это звук» — единственный способ не тронуть чужой.
    public func isOwner(_ token: Token) -> Bool {
        ownership.withLock { $0.isOwner(token) }
    }

    public var isBusy: Bool { ownership.withLock { $0.isBusy } }

    /// Есть ли зависшее открытие устройства, ещё не вернувшееся из системы.
    public var isDeviceHung: Bool { hungState.withLock { !$0.devices.isEmpty } }

    /// Зависло ли открытие именно этой пары устройств.
    public func isDeviceHung(inputUID: String?, outputUID: String?) -> Bool {
        let pair = DevicePair(input: inputUID, output: outputUID)
        return hungState.withLock { $0.devices.contains(pair) }
    }

    /// Забирает тракт себе и запускает его.
    ///
    /// Прежний владелец отпускается здесь же и до запуска. Если открытие
    /// устройства не укладывается в `startDeadline`, зависший движок уходит на
    /// фоновое завершение, а шина заменяет его свежим — чтобы сразу можно было
    /// переключиться на запасное устройство.
    public func claim(
        _ token: Token,
        configuration: VoiceAudioEngine.Configuration,
        handlers: Handlers
    ) throws {
        try gate.sync {
            // Замена движка отменяется: он снова нужен. Заодно это быстрый путь
            // для звонка сразу после отбоя — устройство не успело закрыться.
            retirement?.cancel()
            retirement = nil
            lastConfiguration = configuration

            // Другие устройства (например, встроенный запасной звук) разрешаем,
            // пока зависшая гарнитура ещё не вернулась из CoreAudio.
            if isDeviceHung(inputUID: configuration.inputDeviceUID, outputUID: configuration.outputDeviceUID) {
                throw VoiceAudioEngine.AudioError.deviceHung
            }

            var engine = current.withLock { $0 }
            if unreplacedAbandonedID == ObjectIdentifier(engine) {
                let fresh = try factory(configuration)
                current.withLock { $0 = fresh }
                unreplacedAbandonedID = nil
                engine = fresh
            }

            engine.stop()
            ownership.withLock { $0 = AudioOwnership() }

            try engine.reconfigure(to: configuration)
            apply(handlers, to: engine)

            do {
                try startWithDeadline(engine, configuration: configuration, replacesCurrentOnTimeout: true)
            } catch {
                // Тракт не поднялся — владельцем никто не становится, иначе
                // линия считала бы своим звук, которого нет, и не отдала бы его
                // следующей.
                apply(Handlers(), to: engine)
                throw error
            }
            ownership.withLock { _ = $0.take(token) }
        }
    }

    /// Пробует открыть новый маршрут до отключения текущего рабочего тракта.
    ///
    /// Нужен для бесшовного возврата с запасного звука на гарнитуру: если
    /// гарнитура откажет или зависнет на открытии, запасной звук продолжает
    /// вести разговор без паузы.
    public func trySwitchRoute(
        _ token: Token,
        configuration: VoiceAudioEngine.Configuration,
        handlers: Handlers
    ) throws -> Bool {
        try gate.sync {
            guard isOwner(token), !isDeviceHung else { return false }

            let candidate = try factory(configuration)
            apply(Handlers(), to: candidate)
            do {
                try startWithDeadline(candidate, configuration: configuration, replacesCurrentOnTimeout: false)
            } catch {
                if case VoiceAudioEngine.AudioError.startTimedOut = error {
                    // Зависший кандидат сам остановится, когда вернётся из драйвера.
                } else {
                    DispatchQueue.global(qos: .userInitiated).async {
                        candidate.stop()
                        withExtendedLifetime(candidate) {}
                    }
                }
                throw error
            }

            let previous = current.withLock { engine -> any VoiceAudioEngineDriver in
                let previous = engine
                engine = candidate
                return previous
            }
            apply(Handlers(), to: previous)
            lastConfiguration = configuration
            apply(handlers, to: candidate)
            DispatchQueue.global(qos: .userInitiated).async {
                previous.stop()
                withExtendedLifetime(previous) {}
            }
            return true
        }
    }

    /// Отпускает тракт, если он всё ещё за этим владельцем.
    ///
    /// Чужой ключ — тихий отказ, а не ошибка: сюда приходят и по отбою, и из
    /// `deinit` снятой сессии, и второй раз подряд. Единственное, чего делать
    /// нельзя, — заглушить разговор, который сейчас идёт на другой линии.
    @discardableResult
    public func release(_ token: Token) -> Bool {
        gate.sync {
            let released = ownership.withLock { $0.release(token) }
            guard released else { return false }
            let engine = current.withLock { $0 }
            engine.stop()
            apply(Handlers(), to: engine)
            scheduleRetirement()
            return true
        }
    }

    // MARK: - Запуск с дедлайном

    private func startWithDeadline(
        _ engine: any VoiceAudioEngineDriver,
        configuration: VoiceAudioEngine.Configuration,
        replacesCurrentOnTimeout: Bool
    ) throws {
        let outcomeLock = UnfairLock(initialState: StartOutcome())
        let finished = DispatchSemaphore(value: 0)
        let hungState = self.hungState
        let pair = DevicePair(
            input: configuration.inputDeviceUID,
            output: configuration.outputDeviceUID
        )

        let thread = Thread {
            let result: Result<Void, Error>
            do {
                try engine.start()
                result = .success(())
            } catch {
                result = .failure(error)
            }

            let wasTimedOut = outcomeLock.withLock { state -> Bool in
                state.result = result
                return state.timedOut
            }
            finished.signal()

            if wasTimedOut {
                engine.onDiagnostic = nil
                engine.onEvent = nil
                engine.onEncodedFrame = nil
                engine.onDecodedSamples = nil
                engine.onNeedsFrame = nil
                engine.stop()
                hungState.withLock { state in
                    if let index = state.devices.firstIndex(of: pair) {
                        state.devices.remove(at: index)
                    }
                }
                withExtendedLifetime(engine) {}
            }
        }
        thread.name = "com.elite.EliteSIP.audio-start"
        thread.qualityOfService = .userInitiated
        thread.start()

        _ = finished.wait(timeout: .now() + startDeadline)

        let resolved: Result<Void, Error>? = outcomeLock.withLock { state in
            if let result = state.result {
                return result
            }
            state.timedOut = true
            // Регистрируем зависание до выхода из outcomeLock: фоновый поток
            // сможет снять запись только после того, как прочитает timedOut == true.
            hungState.withLock { $0.devices.append(pair) }
            return nil
        }

        if let resolved {
            try resolved.get()
            return
        }

        apply(Handlers(), to: engine)

        if replacesCurrentOnTimeout {
            if let fresh = try? factory(configuration) {
                current.withLock { currentEngine in
                    if ObjectIdentifier(currentEngine) == ObjectIdentifier(engine) {
                        currentEngine = fresh
                    }
                }
                unreplacedAbandonedID = nil
            } else {
                unreplacedAbandonedID = ObjectIdentifier(engine)
            }
        }

        throw VoiceAudioEngine.AudioError.startTimedOut(
            seconds: max(1, Int(startDeadline.rounded()))
        )
    }

    // MARK: - Арбитраж маршрута

    /// Чем кончилась заявка на гарнитуру.
    public struct ArbitrationOutcome: Sendable {
        /// Система сменила устройство по умолчанию — то есть звук действительно
        /// переехал на гарнитуру.
        public var defaultDeviceChanged = false
        /// Арбитраж недоступен: macOS 10.15. Не ошибка, просто нечем.
        public var isUnavailable = false
        public var timedOut = false
        public var error: String?

        public var summary: String {
            if isUnavailable { return "арбитраж маршрута недоступен до macOS 11" }
            if let error { return "арбитраж маршрута не удался: \(error)" }
            if timedOut { return "арбитраж маршрута не ответил вовремя" }
            return defaultDeviceChanged
                ? "устройство по умолчанию переключено системой"
                : "устройство по умолчанию оставлено прежним"
        }
    }

    /// Просит систему отдать нам ближайшую беспроводную гарнитуру.
    public func beginArbitration() async -> ArbitrationOutcome {
        guard #available(macOS 11.0, *) else {
            return ArbitrationOutcome(isUnavailable: true)
        }

        return await withCheckedContinuation { continuation in
            let answered = UnfairLock(initialState: false)
            @Sendable func finish(_ outcome: ArbitrationOutcome) {
                let isFirst = answered.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if isFirst { continuation.resume(returning: outcome) }
            }

            gate.asyncAfter(deadline: .now() + 1) {
                finish(ArbitrationOutcome(timedOut: true))
            }

            AVAudioRoutingArbiter.shared.begin(
                category: .playAndRecordVoice
            ) { defaultDeviceChanged, error in
                finish(ArbitrationOutcome(
                    defaultDeviceChanged: defaultDeviceChanged,
                    error: error?.localizedDescription
                ))
            }
        }
    }

    /// Сообщает системе, что звук нам больше не нужен.
    private func leaveArbitration() {
        guard #available(macOS 11.0, *) else { return }
        AVAudioRoutingArbiter.shared.leave()
    }

    private func scheduleRetirement() {
        retirement?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.retireEngine() }
        retirement = work
        gate.asyncAfter(deadline: .now() + retirementDelay, execute: work)
    }

    /// Отпускает всё, что держало устройство. Вызывается на `gate`.
    private func retireEngine() {
        retirement = nil
        guard !isBusy else { return }

        leaveArbitration()

        guard lastConfiguration?.releasesDeviceWhenIdle ?? true else { return }

        guard let replacement = try? factory(lastConfiguration ?? .init()) else {
            return
        }

        let previous = current.withLock { engine -> any VoiceAudioEngineDriver in
            let previous = engine
            engine = replacement
            return previous
        }
        withExtendedLifetime(previous) {}
    }

    /// Даёт добраться до движка тому, кто им владеет.
    ///
    /// Возврат nil означает «звук сейчас не ваш» — для фоновой линии это
    /// обычное состояние, а не отказ.
    public func withEngine<T>(_ token: Token, _ body: (VoiceAudioEngine) -> T) -> T? {
        guard isOwner(token) else { return nil }
        guard let engine = current.withLock({ $0 }) as? VoiceAudioEngine else { return nil }
        return body(engine)
    }

    /// Перезапускает тракт по требованию владельца — смена устройства в
    /// настройках, ручная пересборка.
    public func restart(_ token: Token, reason: String) {
        guard isOwner(token) else { return }
        current.withLock { $0 }.restart(reason: reason)
    }

    private func apply(_ handlers: Handlers, to engine: any VoiceAudioEngineDriver) {
        engine.onDiagnostic = handlers.diagnostic
        engine.onEvent = handlers.event
        engine.onEncodedFrame = handlers.encodedFrame
        engine.onDecodedSamples = handlers.decodedSamples
        engine.onNeedsFrame = handlers.needsFrame
    }
}
