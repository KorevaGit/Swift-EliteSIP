import Compat
import AVFoundation
import CoreAudio
import Foundation
import os

// не переводится: названия шагов и отказов звукового движка — журнал.

extension Float {

    /// Множитель громкости в допустимых границах.
    ///
    /// Снизу всегда ноль: отрицательное усиление — это переворот фазы, то есть
    /// не «тише», а «то же самое наоборот». Из правленного руками файла
    /// настроек прийти может и такое.
    func clampedGain(to limit: Float) -> Float {
        guard isFinite else { return 1 }
        return Swift.min(Swift.max(self, 0), limit)
    }
}

/// Аудиотракт разговора: микрофон → кодек → сеть и обратно.
///
/// Ключевое решение — `setVoiceProcessingEnabled(true)`. Это включает системный
/// блок обработки голоса (VoiceProcessingIO): тот же эхоподавитель, шумодав и
/// автоусиление, что использует FaceTime. Своего эхоподавителя мы не пишем и не
/// будем: написать сравнимый — это отдельный проект, а без эхоподавления
/// разговор через колонки невозможен.
///
/// Три вещи, которые в этом классе выглядят избыточными, но каждая закрывает
/// замеренную на живой машине неприятность (подробности — `docs/audio.md`):
///
/// 1. **Такт воспроизведения берётся от рендера, а не от таймера.** Поток
///    рендера просит ровно один кадр пакетного времени и делает это с точностью
///    кварца звуковой карты. Таймер на 20 мс — нет, и за длинный разговор
///    расхождение накапливается.
/// 2. **Перестройка графа по `AVAudioEngineConfigurationChange`.** Подключение
///    наушников на ходу меняет частоты входа и выхода. Уведомление приходит
///    пачкой, поэтому оно ещё и склеивается по времени.
/// 3. **Явное выключение обработки голоса при остановке.** `engine.stop()`
///    оставляет узел ввода-вывода в раскладке VPIO, и следующий запуск наследует
///    её вместе с чужим числом каналов. Заметьте: саму Bluetooth-гарнитуру это
///    **не** отпускает — перемерено 6 августа 2026, из режима связи её выводит
///    только освобождение объекта `AVAudioEngine`, чем занимается
///    `VoiceAudioBus`. Прежняя запись в `docs/audio.md` говорила обратное и
///    успела стоить регрессии.
///
/// Класс помечен `@unchecked Sendable`: изменяемое состояние либо живёт под
/// замком, либо трогается только на одном потоке. Где именно — отмечено по месту.
public final class VoiceAudioEngine: @unchecked Sendable {

    public struct Configuration: Sendable {
        public var codec: AudioCodec
        public var packetTimeMilliseconds: Int
        /// Глубина кольца воспроизведения в кадрах. Защита от роста задержки,
        /// если сеть отдаёт быстрее, чем звуковая карта успевает играть.
        public var maximumPlaybackFrames: Int
        /// Сколько кадров держать наготове перед потоком рендера. Два — это
        /// 40 мс: хватает пережить неровный вызов рендера и не добавляет
        /// заметной задержки поверх джиттер-буфера.
        public var targetPlaybackFrames: Int
        /// Микрофон (`AudioDevice.uid`). nil — системный по умолчанию.
        public var inputDeviceUID: String?
        /// Наушники (`AudioDevice.uid`). nil — системные по умолчанию.
        ///
        /// Если вход и выход заданы разными устройствами, движок соберёт
        /// приватное агрегатное устройство: `AVAudioEngine` на macOS держит один
        /// общий AUHAL на оба направления (проверено —
        /// `inputNode.auAudioUnit === outputNode.auAudioUnit`), и без агрегата
        /// развести их нельзя. Ровно так же поступает и сама система, когда
        /// умолчания разные.
        public var outputDeviceUID: String?
        /// Отпускать звуковое устройство при остановке.
        ///
        /// Ради AirPods: иначе они висят в режиме гарнитуры между звонками, и
        /// у всей системы приглушён звук. В прежней версии это называлось
        /// `RELEASE_AUDIO_DEVICE_WHEN_IDLE`.
        public var releasesDeviceWhenIdle: Bool
        /// Автоматическая регулировка усиления в блоке обработки голоса.
        ///
        /// Система включает её сама, поэтому по умолчанию здесь стоит `false`:
        /// продуктовое решение — выключено, включение остаётся пользовательской
        /// или административной опцией. На встроенном микрофоне AGC полезна, на
        /// хорошей гарнитуре — «дышит»: подтягивает шум в паузах и приседает на
        /// громком слоге. Эхоподавление и шумодав от неё не зависят.
        public var automaticGainControl: Bool

        /// Усиление микрофона и громкость воспроизведения, множителями.
        ///
        /// Обе — настройка рабочего места, а не свойство линии: у оператора
        /// одна пара ушей и один микрофон на все три линии. Поэтому они здесь,
        /// а не у сессии, и переживают смену владельца тракта.
        ///
        /// Границы разные, и это не небрежность. Микрофон пускается до двойного
        /// (`microphoneGainLimit`): жалоба «меня плохо слышно» — самая частая, а
        /// тихая гарнитура лечится только усилением. Воспроизведение — тоже до
        /// двойного (`playbackVolumeLimit`): уровень городских линий гуляет на
        /// 10–15 дБ. Микшер выше единицы не умеет, поэтому громкость
        /// умножается в отсчётах на потоке подачи, а за ней стоит мягкий
        /// ограничитель (`SoftLimiter`).
        public var microphoneGain: Float
        public var playbackVolume: Float

        /// Приглушать голоса вокруг (`BackgroundVoiceGate`). Правится и на
        /// работающем тракте — см. `suppressesBackgroundVoices`.
        public var suppressesBackgroundVoices: Bool
        /// Выравнивать громкость собеседника (`SpeechGainControl`).
        public var levelsReceive: Bool

        /// Сколько терпеть, если тракт не пересобирается. См.
        /// `AudioRestartPolicy`: временная пропажа устройства при переходе
        /// Bluetooth-гарнитуры на другое устройство и обратно не должна
        /// заканчиваться обрывом разговора.
        public var restartPolicy: AudioRestartPolicy

        /// Можно ли вести разговор без микрофона, если его нет или он не открылся.
        ///
        /// Принимать разговор с рабочим выходом лучше, чем отклонять его: оператор
        /// слышит клиента и видит предупреждение. Самопроверке так нельзя — она
        /// проверяет именно микрофон, — поэтому по умолчанию выключено.
        public var allowsPlaybackOnly: Bool

        public init(
            codec: AudioCodec = .pcmu,
            packetTimeMilliseconds: Int = defaultPacketTimeMilliseconds,
            maximumPlaybackFrames: Int = 25,
            targetPlaybackFrames: Int = 2,
            inputDeviceUID: String? = nil,
            outputDeviceUID: String? = nil,
            releasesDeviceWhenIdle: Bool = true,
            automaticGainControl: Bool = false,
            microphoneGain: Float = 1,
            playbackVolume: Float = 1,
            suppressesBackgroundVoices: Bool = false,
            levelsReceive: Bool = false,
            restartPolicy: AudioRestartPolicy = AudioRestartPolicy(),
            allowsPlaybackOnly: Bool = false
        ) {
            self.restartPolicy = restartPolicy
            self.allowsPlaybackOnly = allowsPlaybackOnly
            self.codec = codec
            self.packetTimeMilliseconds = packetTimeMilliseconds
            self.maximumPlaybackFrames = maximumPlaybackFrames
            self.targetPlaybackFrames = targetPlaybackFrames
            self.inputDeviceUID = inputDeviceUID
            self.outputDeviceUID = outputDeviceUID
            self.releasesDeviceWhenIdle = releasesDeviceWhenIdle
            self.automaticGainControl = automaticGainControl
            self.microphoneGain = microphoneGain.clampedGain(to: Self.microphoneGainLimit)
            self.playbackVolume = playbackVolume.clampedGain(to: Self.playbackVolumeLimit)
            self.suppressesBackgroundVoices = suppressesBackgroundVoices
            self.levelsReceive = levelsReceive
        }

        /// Потолок усиления микрофона — вдвое, то есть +6 дБ.
        ///
        /// Выше нельзя: усиление стоит ПОСЛЕ обработки голоса и после
        /// пересчёта в кодек, то есть умножает уже готовые отсчёты вместе со
        /// всем, что в них попало. Вдвое тихая гарнитура вытягивается, вчетверо
        /// — вытягивается вместе с шумом комнаты и упирается в ограничение.
        public static let microphoneGainLimit: Float = 2

        /// Потолок громкости собеседника — тоже вдвое. Больше нельзя: на
        /// громкой линии ограничитель работал бы постоянно и сплющивал звук.
        public static let playbackVolumeLimit: Float = 2

        public var samplesPerFrame: Int {
            codec.sampleCount(forPacketTime: packetTimeMilliseconds)
        }
    }

    public enum AudioError: Error, Sendable, LocalizedError {
        case microphoneDenied
        /// Ни одного звукового устройства в системе.
        ///
        /// Отдельно от `deviceUnavailable`: там выбранное устройство пропало, а
        /// остальные на месте, и тракт поднимется на умолчании. Здесь поднимать
        /// не на чем, и объяснять это надо человеку, а не в терминах CoreAudio.
        case noAudioDevices(hasInput: Bool, hasOutput: Bool)
        case formatUnavailable
        case voiceProcessingUnavailable(String)
        case deviceUnavailable(uid: String)
        /// Шаг указывается всегда: сообщение CoreAudio вида «error -10875» само
        /// по себе не говорит, какой из форматов не подошёл, и без шага
        /// приходится гадать.
        case engineFailed(step: String, reason: String)
        /// Открытие звукового тракта не завершилось в отведённый срок.
        case startTimedOut(seconds: Int)
        /// Предыдущая попытка открыть это устройство всё ещё висит в системе.
        case deviceHung

        public var errorDescription: String? {
            switch self {
            case .microphoneDenied:
                "Нет доступа к микрофону. Разрешите его в «Системных настройках → Конфиденциальность»."
            case .noAudioDevices(let hasInput, let hasOutput):
                switch (hasInput, hasOutput) {
                case (false, false):
                    "Нет активных звуковых устройств: ни микрофона, ни выхода. Подключите наушники или гарнитуру и повторите."
                case (false, true):
                    "Нет активного микрофона. Подключите его и повторите."
                default:
                    "Нет активного звукового выхода. Подключите наушники или колонки и повторите."
                }
            case .formatUnavailable:
                "Не удалось построить формат звука 8 кГц."
            case .voiceProcessingUnavailable(let reason):
                "Системное эхоподавление недоступно: \(reason)"
            case .deviceUnavailable(let uid):
                "Выбранное звуковое устройство недоступно (\(uid))."
            case .engineFailed(let step, let reason):
                "Звуковой движок не запустился на шаге «\(step)»: \(reason)"
            case .startTimedOut(let seconds):
                "Гарнитура не ответила за \(seconds) с — звуковое устройство зависло в системе."
            case .deviceHung:
                "Гарнитура не отвечает в системе: прежнее открытие ещё не вернулось."
            }
        }
    }

    /// Что случилось с трактом. Отдельно от диагностики: диагностика — текст
    /// для журнала, а на это приложению надо реагировать.
    public enum Event: Sendable {
        /// Граф пересобран после смены конфигурации звука.
        case restarted(reason: String)
        /// Пересобрать не вышло, но попытки продолжаются: звука сейчас нет, а
        /// разговор ещё жив.
        ///
        /// Отдельно от `broken` потому, что реакция обязана быть разной. Перевод
        /// AirPods на телефон и обратно снимает устройство на несколько секунд,
        /// и вешать из-за этого трубку — то же самое, что бросать разговор из-за
        /// одного потерянного пакета. Оператору надо сказать, что звук
        /// восстанавливается, и дать ему восстановиться.
        case restarting(reason: String, attempt: Int)
        /// Пересобрать не удалось и попытки исчерпаны — звука больше не будет.
        case broken(reason: String)
        /// Маршрут изменился: другое устройство или другой режим.
        case routeChanged(AudioRoute)
        /// Микрофона нет или он не открылся: разговор идёт только на приём,
        /// в линию уходит тишина. Возвращение микрофона пересобирает тракт сам.
        case microphoneUnavailable(reason: String)
        /// Микрофон вернулся, тракт снова двусторонний.
        case microphoneRestored
        /// Микрофон открыт, но не отдаёт кадры захвата: устройство зависло.
        case inputStalled(deviceName: String)
    }

    /// Обработчики разговора — все под одним замком.
    ///
    /// Замок появился вместе с общим движком. Пока движок создавался на каждый
    /// звонок, обработчики ставились один раз до `start()` и больше не
    /// менялись; теперь они переезжают с линии на линию на живом объекте, а
    /// читают их потоки подачи и кодирования. Обычное свойство здесь — гонка
    /// данных, и не теоретическая: замыкание меняется целым словом указателя
    /// плюс контекстом, и поймать его наполовину заменённым значит уйти в
    /// произвольный адрес с потока реального времени.
    private struct Handlers {
        var diagnostic: (@Sendable (String) -> Void)?
        var event: (@Sendable (Event) -> Void)?
        var encodedFrame: (@Sendable (Data) -> Void)?
        var decodedSamples: (@Sendable ([Int16]) -> Void)?
        var needsFrame: (@Sendable () -> PlaybackFrame?)?
    }

    private let handlers = UnfairLock(initialState: Handlers())

    /// Куда писать подробности о форматах. Без них разбирать отказы CoreAudio
    /// невозможно: он сообщает номер ошибки, но не то, что именно не сошлось.
    public var onDiagnostic: (@Sendable (String) -> Void)? {
        get { handlers.withLock { $0.diagnostic } }
        set { handlers.withLock { $0.diagnostic = newValue } }
    }

    /// События тракта. Вызывается на служебной очереди, не на потоке звука.
    public var onEvent: (@Sendable (Event) -> Void)? {
        get { handlers.withLock { $0.event } }
        set { handlers.withLock { $0.event = newValue } }
    }

    /// Кодированный кадр с микрофона, готовый к отправке в RTP.
    /// Вызывается на потоке звукового ввода — не блокировать.
    public var onEncodedFrame: (@Sendable (Data) -> Void)? {
        get { handlers.withLock { $0.encodedFrame } }
        set { handlers.withLock { $0.encodedFrame = newValue } }
    }

    /// Кадр для воспроизведения вместе с признаком, настоящий он или спрятанный.
    public struct PlaybackFrame: Sendable {
        public var payload: Data
        /// Кадр не пришёл и подставлен взамен. Воспроизведение накладывает на
        /// такой затухание, чтобы повтор не звучал заевшей пластинкой.
        public var isConcealment: Bool

        public init(payload: Data, isConcealment: Bool) {
            self.payload = payload
            self.isConcealment = isConcealment
        }
    }

    /// Распакованные отсчёты того, что мы услышали.
    ///
    /// Диагностический: нужен, чтобы можно было ответить на вопрос «а что
    /// именно приехало», не полагаясь на уши. Без него проверить чужой кодер
    /// нечем — совпадения счётчиков пакетов для этого мало. Вызывается на
    /// потоке подачи, поэтому обработчик обязан быть быстрым.
    public var onDecodedSamples: (@Sendable ([Int16]) -> Void)? {
        get { handlers.withLock { $0.decodedSamples } }
        set { handlers.withLock { $0.decodedSamples = newValue } }
    }

    /// Запрос очередного кадра для воспроизведения.
    ///
    /// Пул, а не толчок: спрашивает подающий поток ровно в том темпе, в каком
    /// звуковая карта забирает отсчёты. Возврат nil означает «нечего играть» —
    /// подающий поток на этом успокаивается до следующего запроса.
    /// Вызывается на выделенном потоке подачи, не на потоке рендера.
    public var onNeedsFrame: (@Sendable () -> PlaybackFrame?)? {
        get { handlers.withLock { $0.needsFrame } }
        set { handlers.withLock { $0.needsFrame = newValue } }
    }

    /// Настройки текущего разговора.
    ///
    /// Изменяемые, потому что движок переживает звонок: один `AVAudioEngine` на
    /// приложение вместо объекта на звонок — см. `reconfigure(to:)`. Трогается
    /// только на `control`.
    private var configuration: Configuration
    private let voiceEngine = AVAudioEngine()

    /// Движок разговора без микрофона.
    ///
    /// Отдельный, потому что на macOS у `AVAudioEngine` один AUHAL на оба
    /// направления, и стоит хоть раз тронуть `inputNode` — вход включён у него
    /// навсегда. Без устройства ввода такой движок не стартует. У этого
    /// `inputNode` не трогается никогда. Оба живут столько же, сколько объект:
    /// освобождать движок посреди работы нельзя — см. `deinit`.
    private let playbackEngine = AVAudioEngine()

    private let playbackOnlyFlag = UnfairLock(initialState: false)

    /// Текущий движок. Режим меняется только на `control` и только при
    /// разобранном графе.
    private var engine: AVAudioEngine {
        playbackOnlyFlag.withLock { $0 } ? playbackEngine : voiceEngine
    }

    /// Разговор идёт без микрофона.
    public var isMicrophoneUnavailable: Bool { playbackOnlyFlag.withLock { $0 } }

    /// Формат выхода, на котором собран граф без микрофона.
    private var builtPlaybackFormat: AVAudioFormat?

    /// Такт тишины в линию, пока микрофона нет или захват завис. Только поток кодирования.
    private var silenceClock: (start: UInt64, sent: Int)?
    /// Детектор зависания захвата (>200 мс — тишина в RTP, >=2,5 с — `.inputStalled`).
    private let captureStallLock = UnfairLock(initialState: CaptureStallWatch(now: DispatchTime.now().uptimeNanoseconds))
    /// Имя текущего микрофона для события `.inputStalled` без обращения к HAL с потока кодирования.
    private let cachedInputDeviceName = UnfairLock(initialState: "")
    /// Последнее увиденное потоком кодирования число захваченных отсчётов.
    private var lastSeenCapturedSamples = 0
    private var sourceNode: AVAudioSourceNode?
    private var cueNode: AVAudioSourceNode?

    /// Местный сигнал оператору: подключение, отбой. Играет только в выход и
    /// в линию не уходит — эхоподавление вычитает его из микрофона так же,
    /// как голос собеседника.
    ///
    /// Через этот же тракт, а не отдельным плеером, и это не вкус. Пока
    /// работает `VoiceProcessingIO`, система приглушает всё прочее аудио, в
    /// том числе наше собственное: `NSSound` поверх разговора был неслышен
    /// вовсе, а на AirPods ещё и терялся в переключении режима гарнитуры.
    /// Звук, проходящий через сам голосовой тракт, приглушению не подлежит.
    private let cueLock = UnfairLock(initialState: CueState())

    private struct CueState {
        var samples: [Float] = []
        var position = 0
    }

    /// Частота отсчётов сигнала для `playCue`.
    public static let cueSampleRate = 44_100.0

    /// Формат разговора: частота кодека, моно. У G.711 это 8 кГц, у G.722 —
    /// 16 кГц. Всё остальное движок пересчитывает сам.
    private var conversationFormat: AVAudioFormat

    /// Очередь, на которой происходят запуск, остановка и перестройка графа.
    /// Последовательная: пересборка и остановка не должны наложиться.
    private let control = DispatchQueue(label: "com.elite.EliteSIP.audio-control")

    // MARK: - Состояние захвата
    // Пересчёт микрофона собирает и разбирает очередь `control`, а пользуется
    // им поток кодирования — и при пересборке тракта (смена устройства) этот
    // поток не останавливается. Поэтому конвертер и форматы лежат под замком,
    // а поток берёт их снимком на каждый заход.
    //
    // До 21 ноября 2026 это были обычные поля: `teardownGraph` обнулял
    // конвертер и чистил `captureRemainder` из-под работающего потока. Окно
    // узкое — поток досчитывает последнюю пачку за доли миллисекунды, — но
    // попадание в него на загруженной машине означало порчу массива и падение
    // посреди разговора, ровно в момент смены гарнитуры.
    //
    // `captureRemainder` теперь трогает только поток кодирования: о пересборке
    // он узнаёт по номеру поколения и сам выбрасывает хвост прежнего формата.

    private struct CaptureConversion: @unchecked Sendable {
        var converter: AVAudioConverter?
        var formats: (source: AVAudioFormat, destination: AVAudioFormat)?
        var generation = 0
    }

    private let captureConversion = UnfairLock(initialState: CaptureConversion())
    private var captureRemainder: [Int16] = []
    private var captureRemainderGeneration = 0
    private var sinkNode: AVAudioSinkNode?

    /// Форматы, на которых собран текущий граф. Нужны, чтобы не пересобирать
    /// его на уведомлении, за которым ничего не стоит, — см. `isGraphStillValid`.
    /// Трогается только на `control`.
    private var builtFormats: (input: AVAudioFormat, output: AVAudioFormat)?

    /// Своё агрегатное устройство, если микрофон и наушники разные. Живёт ровно
    /// столько, сколько граф: пока оно существует, оба подчинённых устройства
    /// остаются открытыми, а Bluetooth-гарнитура — в режиме связи.
    private var aggregate: AggregateAudioDevice?

    private let captureLock: UnfairLock<CaptureState>

    private struct CaptureState {
        var ring: SampleRing
        /// Буфер под выборку канала 0 из чересполосного блока. Заведён заранее,
        /// потому что в потоке реального времени выделять память нельзя.
        var scratch: [Float]
        var capturedSamples = 0
    }

    /// Сокрытие потерь. Живёт только на потоке подачи, поэтому замок не нужен.
    private var concealer: PacketLossConcealer

    /// Пиковые уровни в обе стороны.
    ///
    /// Считаются на потоках кодирования и подачи, а не на потоках реального
    /// времени: там и так есть распакованные отсчёты, а лишняя работа в рендере
    /// не нужна. Читаются из интерфейса, отсюда замок.
    private let levelLock = UnfairLock(initialState: LevelState())

    private struct LevelState {
        var inputPeak: Float = 0
        var outputPeak: Float = 0
    }

    /// Кодек с состоянием требует, чтобы кодер и декодер жили весь разговор и
    /// обрабатывали кадры строго подряд. У G.722 предсказатель подстраивается на
    /// каждом отсчёте, и разойтись с собеседником — значит захрипеть.
    ///
    /// Каждый принадлежит своему потоку: декодер — потоку подачи, кодер — потоку
    /// кодирования. Отсюда и отсутствие замков.
    private var decoder: AudioFrameDecoder
    private var encoder: AudioFrameEncoder

    private let captureSignal = DispatchSemaphore(value: 0)
    private var encodeThread: Thread?
    private let isEncoding = UnfairLock(initialState: false)
    /// Взводится потоком кодирования на выходе — по нему остановка понимает,
    /// что кодеки больше никто не трогает.
    private let encodeExited = DispatchSemaphore(value: 0)

    // MARK: - Состояние воспроизведения
    // Читается на потоке рендера, пишется подающим потоком — отсюда замок.
    //
    // os_unfair_lock, а не очередь: критическая секция здесь несколько
    // микросекунд, а любое ожидание на потоке рендера слышно как щелчок.

    private let playbackLock: UnfairLock<PlaybackState>

    private struct PlaybackState {
        var ring: SampleRing
        var starvedRenders = 0
        var renderedSamples = 0
    }

    /// Будильник подающего потока. Взводится из рендера — только `signal`,
    /// который не выделяет память и не ждёт.
    private let feedSignal = DispatchSemaphore(value: 0)
    private var feedThread: Thread?
    private let isFeeding = UnfairLock(initialState: false)
    /// Взводится потоком подачи на выходе. См. `waitForExit`.
    private let feedExited = DispatchSemaphore(value: 0)

    // MARK: - Состояние жизненного цикла
    // Трогается только на `control`, кроме чтения `isRunning`.

    private let runningFlag = UnfairLock(initialState: false)
    public var isRunning: Bool { runningFlag.withLock { $0 } }

    private let mutedFlag = UnfairLock(initialState: false)

    /// Немой микрофон: в линию уходит тишина, но уходит.
    ///
    /// Именно тишина, а не пустота. Перестать отправлять пакеты вовсе — значит
    /// заморозить метку времени и номер пакета на всё время удержания, а потом
    /// вернуться в разговор с разрывом, который собеседник услышит как щелчок.
    /// Заодно живёт привязка в NAT, которая от нескольких минут молчания
    /// вполне может протухнуть.
    ///
    /// Отсчёты обнуляются до кодирования, а не после: у G.722 состояние, и
    /// подменять уже закодированный кадр постоянным «байтом тишины» нельзя —
    /// декодер на той стороне услышит треск (грабли M3).
    public var isMuted: Bool {
        get { mutedFlag.withLock { $0 } }
        set {
            let becameMuted = mutedFlag.withLock { current in
                let changed = !current && newValue
                current = newValue
                return changed
            }

            // На входе в mute выбрасываем ещё не обработанный хвост микрофона.
            // Иначе оператор уже видит mic.slash, а encoder ещё до четверти
            // секунды отправляет то, что лежало в кольце до нажатия.
            if becameMuted {
                captureLock.withLock { $0.ring.removeAll() }
                levelLock.withLock { $0.inputPeak = 0 }
            }
        }
    }

    /// Живые множители громкости. Отдельно от `configuration`, потому что
    /// ползунок двигают во время разговора, а конфигурация задана на запуске.
    private let gainLock = UnfairLock(initialState: (microphone: Float(1), playback: Float(1)))

    /// Усиление микрофона. Правится на работающем тракте.
    ///
    /// Применяется в потоке кодирования, после пересчёта в кодек и до замера
    /// уровня: индикатор обязан показывать то, что действительно уходит в
    /// линию, — иначе им нельзя выставить сам ползунок.
    public var microphoneGain: Float {
        get { gainLock.withLock { $0.microphone } }
        set {
            let value = newValue.clampedGain(to: Configuration.microphoneGainLimit)
            gainLock.withLock { $0.microphone = value }
        }
    }

    /// Громкость воспроизведения. Правится на работающем тракте.
    ///
    /// Через `outputVolume` микшера, а не множителем в потоке рендера: это его
    /// прямое назначение, считает его сам движок, и в реальном времени не
    /// появляется ни одного лишнего действия. Значение запоминается ещё и у
    /// себя, потому что тракт пересобирается на смене устройства — а
    /// пересобранный микшер приходит с единицей.
    ///
    /// Умножается в отсчётах на потоке подачи, а не микшером: микшер выше
    /// единицы не умеет. Задержка правки — запас кольца, десятки миллисекунд.
    public var playbackVolume: Float {
        get { gainLock.withLock { $0.playback } }
        set {
            let value = newValue.clampedGain(to: Configuration.playbackVolumeLimit)
            gainLock.withLock { $0.playback = value }
        }
    }

    /// Переключатели обработки — живые, как ползунки громкости.
    private let processingFlags = UnfairLock(
        initialState: (suppressesBackgroundVoices: false, levelsReceive: false)
    )

    /// Приглушать голоса вокруг. Меняется посреди разговора.
    public var suppressesBackgroundVoices: Bool {
        get { processingFlags.withLock { $0.suppressesBackgroundVoices } }
        set { processingFlags.withLock { $0.suppressesBackgroundVoices = newValue } }
    }

    /// Выравнивать громкость собеседника. Меняется посреди разговора.
    public var levelsReceive: Bool {
        get { processingFlags.withLock { $0.levelsReceive } }
        set { processingFlags.withLock { $0.levelsReceive = newValue } }
    }

    /// Блок приглушения — только поток кодирования; регулятор приёма и
    /// плавная громкость — только поток подачи. Замки им не нужны.
    private var voiceGate = BackgroundVoiceGate()
    private var receiveLeveler = SpeechGainControl()
    private var appliedPlaybackVolume: Float = 1

    /// Итог обработки. Пишут потоки кодирования и подачи, читает сводка.
    private let processingLock = UnfairLock(initialState: VoiceProcessingStatistics())

    /// Что обработка сделала с этим разговором с запуска тракта.
    public var processingStatistics: VoiceProcessingStatistics {
        processingLock.withLock { $0 }
    }

    /// Держит микшер на единице. Громкость собеседника умножается в отсчётах
    /// (`fillRing`), а пересобранный микшер мог бы прийти с чужим значением.
    private func applyPlaybackVolume() {
        let value: Float = 1
        // Под ловушкой: `mainMixerNode` создаётся лениво и при создании трогает
        // железо — на машине без устройств это исключение Objective-C, а не
        // ошибка Swift. Здесь оно ничего не значит: громкость доедет при
        // следующей сборке графа.
        try? AudioObjCException.trap(step: "громкость микшера") {
            engine.mainMixerNode.outputVolume = value
        }
    }

    private var configurationObserver: NSObjectProtocol?
    private var routeObservation: AudioDeviceCatalog.Observation?
    private var usesVoiceProcessing = false
    /// Последний объявленный маршрут — чтобы не сыпать одинаковыми событиями.
    private var lastRoute: AudioRoute?
    /// Склейка пачки уведомлений о смене конфигурации. Подключение AirPods даёт
    /// их несколько подряд, и перестраивать граф на каждое — верный способ
    /// получить гонку с самим собой.
    private var pendingRebuild: DispatchWorkItem?
    /// Что делать после неудачной пересборки. Трогается только на `control`.
    private var restartPolicy: AudioRestartPolicy

    public init(configuration: Configuration = Configuration()) throws {
        self.configuration = configuration
        restartPolicy = configuration.restartPolicy
        decoder = AudioFrameDecoder(codec: configuration.codec)
        encoder = AudioFrameEncoder(codec: configuration.codec)
        concealer = PacketLossConcealer(codec: configuration.codec)
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(configuration.codec.sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw AudioError.formatUnavailable
        }
        conversationFormat = format
        playbackLock = UnfairLock(initialState: PlaybackState(
            ring: SampleRing(
                capacity: configuration.maximumPlaybackFrames * configuration.samplesPerFrame,
                targetFill: configuration.targetPlaybackFrames * configuration.samplesPerFrame
            )
        ))
        // Полсекунды запаса на стороне захвата, считая по самой высокой частоте
        // устройства, какая встречается (96 кГц). Размер задан здесь и потом не
        // меняется: выделять память на потоке реального времени нельзя, а
        // частота устройства к моменту создания движка ещё неизвестна.
        captureLock = UnfairLock(initialState: CaptureState(
            ring: SampleRing(capacity: 48_000, targetFill: 0),
            scratch: [Float](repeating: 0, count: 16_384)
        ))
        gainLock.withLock {
            $0 = (configuration.microphoneGain, configuration.playbackVolume)
        }
        processingFlags.withLock {
            $0 = (configuration.suppressesBackgroundVoices, configuration.levelsReceive)
        }
        appliedPlaybackVolume = configuration.playbackVolume
    }

    /// Переводит движок на настройки следующего разговора.
    ///
    /// Существует ради общего движка: `AVAudioEngine` живёт всё время работы
    /// приложения, а кодек, размер пакета и выбранное устройство принадлежат
    /// звонку. Раньше это решалось созданием нового объекта на каждый звонок, и
    /// именно оттуда взялось падение 6 августа 2026 — движок разбирался под
    /// руками у собственного слушателя свойств.
    ///
    /// Только на остановленном тракте, и это не формальность: перенастройка
    /// заново выделяет кольца, а делать это, пока их читает поток реального
    /// времени, нельзя.
    public func reconfigure(to configuration: Configuration) throws {
        try control.sync {
            guard !isRunning else {
                throw AudioError.engineFailed(
                    step: "перенастройка тракта",
                    reason: "движок ещё работает"
                )
            }
            try applyConfiguration(configuration)
        }
    }

    /// Вызывается на `control` из `reconfigure(to:)`. `init` делает то же самое
    /// прямым присваиванием: до полной инициализации хранимых свойств методы
    /// звать нельзя.
    private func applyConfiguration(_ configuration: Configuration) throws {
        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(configuration.codec.sampleRate),
            channels: 1,
            interleaved: false
        ) else {
            throw AudioError.formatUnavailable
        }

        self.configuration = configuration
        conversationFormat = format
        restartPolicy = configuration.restartPolicy
        // Громкость приезжает вместе с настройкой звонка: перенастройка — это
        // «вот условия следующего разговора», и они полные, а не частичные.
        // Правку ползунком посреди разговора это не теряет — её хранит и
        // досылает `MediaSession`, у которой тракт можно и отобрать.
        gainLock.withLock {
            $0 = (configuration.microphoneGain, configuration.playbackVolume)
        }
        processingFlags.withLock {
            $0 = (configuration.suppressesBackgroundVoices, configuration.levelsReceive)
        }
        // Новый разговор — новые оценки: голос оператора и уровень линии
        // прошлого звонка к этому отношения не имеют.
        voiceGate = BackgroundVoiceGate()
        receiveLeveler = SpeechGainControl()
        appliedPlaybackVolume = configuration.playbackVolume
        decoder = AudioFrameDecoder(codec: configuration.codec)
        encoder = AudioFrameEncoder(codec: configuration.codec)
        concealer = PacketLossConcealer(codec: configuration.codec)

        // Кольцо воспроизведения считается от кодека: у G.722 в кадре вдвое
        // больше отсчётов при том же пакетном времени.
        playbackLock.withLock { state in
            state = PlaybackState(ring: SampleRing(
                capacity: configuration.maximumPlaybackFrames * configuration.samplesPerFrame,
                targetFill: configuration.targetPlaybackFrames * configuration.samplesPerFrame
            ))
        }
        // Кольцо захвата от кодека не зависит — оно считается по самой высокой
        // частоте устройства, — но остаток прошлого разговора из него убрать
        // надо: пересчитывать его будет уже другой конвертер.
        captureLock.withLock { state in
            state.ring.removeAll()
            state.capturedSamples = 0
        }
    }

    // MARK: - Разрешение на микрофон

    /// Спрашивает доступ к микрофону. Без него движок запустится, но в линию
    /// уйдёт тишина, и понять причину по звуку невозможно.
    public static func requestMicrophoneAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    // MARK: - Запуск

    public func start() throws {
        try control.sync {
            guard !isRunning else { return }

            guard configuration.allowsPlaybackOnly
                || AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            else {
                throw AudioError.microphoneDenied
            }

            // Устройства проверяются до того, как тронут движок.
            //
            // Не перестраховка: `AVAudioEngine.inputNode` на машине без
            // звуковых устройств возбуждает исключение Objective-C, а оно
            // кладёт процесс целиком. Живая проверка 18 августа 2026 — звонок
            // сразу после подключения на машине без активных устройств ронял
            // приложение. Ловушка ниже это же исключение перехватывает, но
            // отсутствие устройств — не исключительный случай, а обычное
            // состояние ноутбука без наушников, и человеку надо сказать
            // словами, что подключить.
            try startGraph(announcesMode: true)

            startFeeding()
            startEncoding()
            subscribeToConfigurationChanges()
            subscribeToRouteChanges()
            runningFlag.withLock { $0 = true }
            reportRoute()
        }
    }

    /// Есть ли чем говорить: устройство ввода и разрешение на него.
    private static var isMicrophoneAvailable: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
            && AudioDeviceCatalog.devices().contains(where: \.isInput)
    }

    /// Собирает граф под устройства, какие есть сейчас. Вызывается на `control`.
    ///
    /// Двусторонний тракт, если есть микрофон; иначе — или если он не
    /// открылся — только приём, когда это разрешено настройкой. Без выхода
    /// не поможет ничего, и это отказ.
    private func startGraph(announcesMode: Bool) throws {
        let devices = AudioDeviceCatalog.devices()
        let hasInput = devices.contains(where: \.isInput)
        let hasOutput = devices.contains(where: \.isOutput)
        guard hasOutput, hasInput || configuration.allowsPlaybackOnly else {
            throw AudioError.noAudioDevices(hasInput: hasInput, hasOutput: hasOutput)
        }

        let wasPlaybackOnly = isMicrophoneUnavailable
        let reason: String
        if hasInput, Self.isMicrophoneAvailable {
            setPlaybackOnly(false)
            do {
                try buildAndStart()
                if wasPlaybackOnly {
                    onDiagnostic?("микрофон вернулся — тракт снова двусторонний")
                    onEvent?(.microphoneRestored)
                }
                return
            } catch {
                // Убрать за собой обязательно. Неудачный запуск оставляет граф
                // наполовину собранным, а обработку голоса — включённой, то
                // есть устройство занятым. `stop()` тут уже не поможет: он
                // выходит по `isRunning`, а мы до него не дошли — и AirPods
                // остались бы в режиме гарнитуры после звонка, который даже не
                // состоялся.
                teardownGraph()
                releaseDeviceIfNeeded()
                guard configuration.allowsPlaybackOnly else { throw error }
                reason = "микрофон не открылся: \(error.localizedDescription)"
            }
        } else {
            reason = hasInput ? "нет доступа к микрофону" : "микрофон не подключён"
        }

        setPlaybackOnly(true)
        do {
            try startPlaybackGraph()
        } catch {
            teardownGraph()
            setPlaybackOnly(false)
            throw error
        }
        usesVoiceProcessing = false
        if announcesMode || !wasPlaybackOnly {
            onDiagnostic?("разговор без микрофона: \(reason)")
            onEvent?(.microphoneUnavailable(reason: reason))
        }
    }

    /// Меняет движок. Только при разобранном графе и только на `control`.
    private func setPlaybackOnly(_ value: Bool) {
        let changed = playbackOnlyFlag.withLock { flag in
            defer { flag = value }
            return flag != value
        }
        guard changed else { return }
        // Уведомления о конфигурации подписаны на конкретный движок.
        if configurationObserver != nil { subscribeToConfigurationChanges() }
        // Поток кодирования мог уснуть на семафоре захвата навсегда: в режиме
        // без микрофона захват его больше не разбудит.
        captureSignal.signal()
    }

    /// Граф без входа: источник → микшер → выход. Вызывается на `control`.
    private func startPlaybackGraph() throws {
        var node: AVAudioOutputNode?
        try AudioObjCException.trap(step: "получение узла выхода") {
            node = engine.outputNode
        }
        guard let output = node else {
            throw AudioError.engineFailed(step: "получение узла выхода", reason: "движок не отдал узел")
        }
        if let uid = configuration.outputDeviceUID {
            if let device = AudioDeviceCatalog.device(uid: uid), let unit = output.audioUnit {
                var id = device.id
                let status = AudioUnitSetProperty(
                    unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                    &id, UInt32(MemoryLayout<AudioDeviceID>.size)
                )
                if status == noErr {
                    onDiagnostic?("выход без микрофона: \(device.summary)")
                } else {
                    onDiagnostic?("выход «\(device.name)» не назначен (\(status)), беру системный")
                }
            } else {
                onDiagnostic?("устройство \(uid) недоступно, беру системный выход")
            }
        }

        let outputFormat = output.inputFormat(forBus: 0)
        onDiagnostic?("выход: \(Self.describe(outputFormat))")
        try AudioObjCException.trap(step: "создание микшера") {
            _ = engine.mainMixerNode
        }
        if outputFormat.sampleRate > 0 {
            engine.disconnectNodeOutput(engine.mainMixerNode)
            try AudioObjCException.trap(step: "подключение микшера к выходу") {
                engine.connect(engine.mainMixerNode, to: output, format: outputFormat)
            }
        }
        applyPlaybackVolume()
        try startPlayback()
        try AudioObjCException.trap(step: "подготовка движка") {
            engine.prepare()
        }
        do {
            try engine.start()
        } catch {
            throw AudioError.engineFailed(step: "запуск движка", reason: error.localizedDescription)
        }
        builtPlaybackFormat = output.inputFormat(forBus: 0)
    }

    /// Собирает граф и запускает движок. Вызывается на `control`.
    private func buildAndStart() throws {
        // Разные устройства на вход и выход несовместимы с обработкой голоса.
        //
        // Замерено: `kAudioOutputUnitProperty_CurrentDevice` с любым своим
        // агрегатным устройством возвращает -10851
        // (`kAudioUnitErr_InvalidPropertyValue`) при включённом VPIO —
        // и с приватным, и с публичным, и с ведущим устройством, и без него.
        // Своё агрегатное устройство VoiceProcessingIO не принимает; своё
        // собственное (`CADefaultDeviceAggregate`) он строит сам, но только для
        // системных умолчаний.
        //
        // Поэтому здесь не пытаемся и не падаем в откат, а сразу идём без
        // обработки голоса: попытка всё равно кончится тем же, только с
        // тревожным сообщением в журнале и лишней секундой на запуск.
        //
        // Но решать надо по СОБРАННОМУ агрегату, а не по запрошенному.
        //
        // Агрегат может не собраться — например, предыдущий ещё не разобран
        // после смены устройства. Тогда мы откатываемся на системные умолчания,
        // и это правильно. Неправильно было бы идти туда без обработки голоса:
        // на системных умолчаниях с выключенным VPIO движок садится на
        // устройство ВЫВОДА в обе стороны, микрофон не отдаёт ни одного отсчёта,
        // и разговор получается односторонним. Заметить это по звуку нельзя —
        // в наушниках всё в порядке, молчим только мы.
        followsSystemPair = AudioDeviceCatalog.needsAggregate(
            inputUID: configuration.inputDeviceUID,
            outputUID: configuration.outputDeviceUID
        ) && AudioDeviceCatalog.choiceMatchesSystemDefaults(
            inputUID: configuration.inputDeviceUID,
            outputUID: configuration.outputDeviceUID
        )
        if followsSystemPair {
            onDiagnostic?("выбранные микрофон и выход — системные по умолчанию: пару сводит macOS, эхоподавление остаётся")
        }

        if needsAggregateDevice {
            prepareAggregateDevice()
            if aggregate != nil {
                onDiagnostic?(
                    "микрофон и выход — разные устройства, поэтому без системного эхоподавления"
                        + " (VoiceProcessingIO не принимает агрегатные устройства)"
                )
                try startEngine(withVoiceProcessing: false)
                return
            }
            onDiagnostic?("агрегат не собрался — иду на системные устройства с эхоподавлением")
        }

        do {
            try startEngine(withVoiceProcessing: true)
        } catch {
            // Откат без обработки голоса.
            //
            // Разговор без эхоподавления хуже, чем с ним, но несравнимо лучше,
            // чем отсутствие звонка. Плюс это сразу отвечает на вопрос, в чём
            // дело: если без VPIO движок стартует, причина именно в нём.
            onDiagnostic?("с эхоподавлением не вышло (\(error.localizedDescription)), пробую без него")
            teardownGraph()
            try startEngine(withVoiceProcessing: false)
            onDiagnostic?("работаем БЕЗ системного эхоподавления")
        }
    }

    private func startEngine(withVoiceProcessing wantsVoiceProcessing: Bool) throws {
        // Даже узлы берутся под ловушкой. Между проверкой устройств в `start()`
        // и этой строкой проходят доли миллисекунды, но вынутая в этот момент
        // гарнитура — это исключение Objective-C из `inputNode`, то есть
        // падение процесса, а не отказ звонка.
        var nodes: (input: AVAudioInputNode, output: AVAudioOutputNode)?
        try AudioObjCException.trap(step: "получение узлов ввода-вывода") {
            nodes = (engine.inputNode, engine.outputNode)
        }
        guard let (input, output) = nodes else {
            throw AudioError.engineFailed(
                step: "получение узлов ввода-вывода",
                reason: "движок не отдал узлы"
            )
        }

        if wantsVoiceProcessing {
            // Включать надо ДО подключения узлов: VoiceProcessingIO меняет
            // формат входа и выхода, и уже созданные соединения после этого
            // становятся неверными.
            // Включение на одном узле включает и на другом — так сказано в
            // AVAudioIONode.h, и лишний вызов стоит лишней пересборки узла
            // ввода-вывода. Проверяем результат, а не полагаемся на слово:
            // разойдись документация с жизнью — тракт поднялся бы без
            // эхоподавления молча, а это ровно тот отказ, который не слышно.
            do {
                try input.setVoiceProcessingEnabled(true)
            } catch {
                throw AudioError.voiceProcessingUnavailable(error.localizedDescription)
            }
            guard output.isVoiceProcessingEnabled else {
                throw AudioError.voiceProcessingUnavailable(
                    "включение на входе не включило обработку на выходе"
                )
            }
            // Автоусиление обработка голоса включает сама и не спрашивает. На
            // хорошем микрофоне оно «дышит»: подтягивает шум в паузах и
            // приседает на громком слоге. Эхоподавитель при выключении AGC
            // остаётся — это независимые блоки.
            input.isVoiceProcessingAGCEnabled = configuration.automaticGainControl
            if !configuration.automaticGainControl {
                onDiagnostic?("автоусиление выключено")
            }
        } else {
            try? input.setVoiceProcessingEnabled(false)
            try? output.setVoiceProcessingEnabled(false)
        }
        usesVoiceProcessing = wantsVoiceProcessing

        // Устройство назначается ПОСЛЕ обработки голоса и ДО чтения форматов.
        //
        // Порядок выяснился замером и выглядит противоестественно.
        // `setVoiceProcessingEnabled` пересобирает узел ввода-вывода целиком, а
        // вместе с ним теряет и `kAudioOutputUnitProperty_CurrentDevice`:
        // назначение, сделанное раньше, молча отменяется, и разговор уходит на
        // системное устройство. Симптом коварный — звук есть, просто не тот, что
        // выбрал пользователь.
        //
        // А до чтения форматов потому, что смена устройства их переставляет:
        // всё, что посчитано раньше, устаревает.
        try assignDevice()

        let outputFormat = output.inputFormat(forBus: 0)
        onDiagnostic?("вход: \(Self.describe(input.outputFormat(forBus: 0)))")
        onDiagnostic?("выход: \(Self.describe(outputFormat))")
        // `mainMixerNode` создаётся лениво и при создании сам подключается к
        // выходу — то есть трогает железо. На машине без устройств это ещё одно
        // исключение Objective-C, поэтому и он под ловушкой.
        var mixerFormat: AVAudioFormat?
        try AudioObjCException.trap(step: "создание микшера") {
            mixerFormat = engine.mainMixerNode.outputFormat(forBus: 0)
        }
        onDiagnostic?("микшер: \(mixerFormat.map(Self.describe) ?? "нет")")
        onDiagnostic?("разговор: \(Self.describe(conversationFormat))")

        // Микшер пересоединяем с выходом явно.
        //
        // Обработка голоса переводит выход на свою частоту (в замерах — 24 кГц
        // на AirPods), а соединение микшера с выходом остаётся с прежней
        // (44.1 кГц). Движок на этом расхождении отказывается стартовать
        // с -10875 (kAudioUnitErr_FormatNotSupported), и по номеру ошибки
        // понять, какой из форматов не сошёлся, невозможно.
        // Формат берётся ДО отсоединения, и переставлять эти строки нельзя.
        //
        // `disconnectNodeOutput` сбрасывает формат узла выхода на движковый по
        // умолчанию — 44 100 Гц. Замерено: до отсоединения выход отдаёт 48 000,
        // сразу после — 44 100, хотя железо не менялось. Значит, «перечитать
        // формат поближе к использованию» здесь даёт ровно обратный результат:
        // подключение уедет на 44 100 при железе на 48 000, вход останется на
        // своей частоте, и движок откажется стартовать с -10875. Симптом при
        // этом — не отказ, а тихая потеря эхоподавления: откат поднимает тракт
        // без обработки голоса, и разговор через колонки начинает фонить.
        if outputFormat.sampleRate > 0 {
            engine.disconnectNodeOutput(engine.mainMixerNode)
            try AudioObjCException.trap(step: "подключение микшера к выходу") {
                engine.connect(engine.mainMixerNode, to: output, format: outputFormat)
            }
        }

        // Пересобранный микшер приходит с единицей: досылаем то, что выбрал
        // человек, до запуска — иначе первые кадры после смены устройства
        // прозвучат на полной громкости.
        applyPlaybackVolume()

        try startPlayback()
        try startCues()
        try startCapture()

        // `prepare` тоже трогает железо и тоже умеет ронять процесс
        // исключением, когда устройства не стало.
        try AudioObjCException.trap(step: "подготовка движка") {
            engine.prepare()
        }
        do {
            try engine.start()
        } catch {
            throw AudioError.engineFailed(step: "запуск движка", reason: error.localizedDescription)
        }

        // Форматы запоминаются после успешного запуска: по ним решается, надо
        // ли вообще пересобирать граф на уведомлении о смене конфигурации.
        // Читаются заново, а не берутся из локальных переменных выше: между
        // ними прошли пересоединение микшера и запуск, и интересует состояние
        // того графа, который сейчас играет.
        builtFormats = (
            input: input.outputFormat(forBus: 0),
            output: output.inputFormat(forBus: 0)
        )
    }

    /// Назначает движку выбранное устройство.
    ///
    /// Когда устройство не задано, ничего не делаем: система сама сводит
    /// умолчания — в том числе разные для входа и выхода, через собственное
    /// агрегатное устройство (`CADefaultDeviceAggregate`). Стоит вмешаться —
    /// и эта сборка ложится на нас.
    private func assignDevice() throws {
        guard let target = try resolveDevice() else { return }
        guard let unit = engine.inputNode.audioUnit else {
            throw AudioError.deviceUnavailable(uid: target.uid)
        }

        var id = target.id
        let status = AudioUnitSetProperty(
            unit,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &id,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        guard status == noErr else {
            throw AudioError.engineFailed(
                step: "назначение устройства «\(target.name)»",
                reason: "CoreAudio вернул \(status)"
            )
        }
        onDiagnostic?("устройство: \(target.name)")
    }

    /// Во что превращается выбор пользователя.
    ///
    /// Три случая. Ничего не выбрано — отдаём системе, она сведёт умолчания
    /// сама, в том числе разные. Выбрано одно устройство на обе стороны —
    /// назначаем его напрямую. Выбраны разные — собираем своё агрегатное, как
    /// это делает и macOS.
    private var needsAggregateDevice: Bool {
        !followsSystemPair && AudioDeviceCatalog.needsAggregate(
            inputUID: configuration.inputDeviceUID,
            outputUID: configuration.outputDeviceUID
        )
    }

    /// Выбранная пара совпала с системными умолчаниями, и тракт собран на
    /// них — с Voice Processing. Решается при сборке графа и держится до
    /// следующей: умолчания могут смениться посреди разговора.
    private var followsSystemPair = false

    /// Пытается собрать агрегат заранее, до решения об обработке голоса.
    ///
    /// Отдельным шагом, потому что от результата зависит, включать ли VPIO, а
    /// узнать результат можно только попыткой.
    private func prepareAggregateDevice() {
        guard let inputUID = configuration.inputDeviceUID,
              let outputUID = configuration.outputDeviceUID,
              aggregate == nil
        else { return }

        do {
            aggregate = try AggregateAudioDevice(inputUID: inputUID, outputUID: outputUID)
            let input = AudioDeviceCatalog.device(uid: inputUID)?.name ?? inputUID
            let output = AudioDeviceCatalog.device(uid: outputUID)?.name ?? outputUID
            onDiagnostic?("агрегатное устройство: микрофон \(input), выход \(output)")
        } catch {
            // Отказываться от разговора из-за этого нельзя: пусть звук пойдёт
            // через системные умолчания, но пойдёт — и с эхоподавлением.
            onDiagnostic?("агрегатное устройство не собралось: \(error.localizedDescription)")
        }
    }

    private func resolveDevice() throws -> (id: AudioDeviceID, uid: String, name: String)? {
        let inputUID = configuration.inputDeviceUID
        let outputUID = configuration.outputDeviceUID

        if let aggregate {
            return (aggregate.id, aggregate.uid, "агрегатное")
        }
        // Агрегат нужен, но не собрался: системные умолчания сведёт macOS сама.
        // То же, когда выбранная пара и есть умолчания.
        if needsAggregateDevice || followsSystemPair { return nil }

        // Одно устройство на обе стороны либо задана только одна сторона.
        guard let uid = inputUID ?? outputUID else { return nil }
        guard let device = AudioDeviceCatalog.device(uid: uid) else {
            // Наушники могли отключить между настройкой и звонком.
            onDiagnostic?("устройство \(uid) недоступно, беру системное по умолчанию")
            return nil
        }
        return (device.id, device.uid, device.summary)
    }

    /// Разбирает граф, чтобы повторная попытка начиналась с чистого состояния.
    /// Вызывается на `control`.
    private func teardownGraph() {
        engine.stop()
        if let sourceNode {
            engine.detach(sourceNode)
            self.sourceNode = nil
        }
        if let cueNode {
            engine.detach(cueNode)
            self.cueNode = nil
        }
        if let sinkNode {
            engine.detach(sinkNode)
            self.sinkNode = nil
        }
        captureConversion.withLock { state in
            state.converter = nil
            state.formats = nil
            state.generation += 1
        }
        builtFormats = nil
        builtPlaybackFormat = nil

        // Кольцо захвата чистится вместе с конвертером, и это не уборка ради
        // порядка. В нём лежат отсчёты, записанные на ПРЕЖНЕЙ частоте
        // устройства, а пересчитывать их будет уже новый конвертер — по новой.
        // Переход AirPods в режим гарнитуры и обратно меняет частоту вдвое
        // (48 ↔ 24 кГц), то есть остаток уехал бы в линию ускоренным или
        // замедленным вдвое. Слышно это как короткий писк на смене устройства и
        // списывается на Bluetooth, хотя это мы.
        captureLock.withLock { state in
            state.ring.removeAll()
        }

        // Агрегат разбирается вместе с графом: он держит открытыми оба
        // подчинённых устройства, и оставить его — то же самое, что не отпустить
        // гарнитуру.
        aggregate?.destroy()
        aggregate = nil
    }

    /// Заводит кодеки заново.
    ///
    /// Нужно только для G.722 и только там, где поток и так рвётся: между
    /// звонками. Посреди разговора этого делать нельзя — состояние кодера
    /// обязано совпадать с состоянием декодера на той стороне, а он про наш
    /// сброс не узнает.
    private func resetCoders() {
        decoder = AudioFrameDecoder(codec: configuration.codec)
        encoder = AudioFrameEncoder(codec: configuration.codec)
        concealer.reset()
    }

    private static func describe(_ format: AVAudioFormat) -> String {
        let sampleType = switch format.commonFormat {
        case .pcmFormatFloat32: "float32"
        case .pcmFormatInt16: "int16"
        default: "иной"
        }
        return "\(Int(format.sampleRate)) Гц, \(format.channelCount) кан., \(sampleType)"
    }

    // MARK: - Остановка

    public func stop() {
        control.sync { performStop() }
    }

    /// Разбирает тракт. Вызывается на `control` — из `stop()` или из `deinit`.
    private func performStop() {
        guard isRunning else { return }
        runningFlag.withLock { $0 = false }

        pendingRebuild?.cancel()
        pendingRebuild = nil
        restartPolicy.recordSuccess()

        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
            self.configurationObserver = nil
        }
        routeObservation = nil

        stopFeeding()
        stopEncoding()
        teardownGraph()
        releaseDeviceIfNeeded()

        resetCoders()
        captureLock.withLock { state in
            state.ring.removeAll()
            state.capturedSamples = 0
        }
        playbackLock.withLock { state in
            state.ring.removeAll()
            state.starvedRenders = 0
            state.renderedSamples = 0
        }
        processingLock.withLock { $0 = VoiceProcessingStatistics() }
        lastRoute = nil
        setPlaybackOnly(false)
    }

    /// Движок не может быть освобождён работающим.
    ///
    /// Это не уборка ради порядка, а починка падения: `-[AVAudioEngine dealloc]`
    /// разбирает узел ввода-вывода, и если в этот момент на приватной очереди
    /// `AVAudioIOUnit` ещё лежит отложенный блок слушателя свойств, он приходит
    /// в уже освобождённый объект. Крэш 6 августа 2026 (`EXC_BAD_ACCESS` в
    /// `objc_msgSend` из `AVAudioIOUnit::IOUnitPropertyListener`) случился ровно
    /// так: главный поток снимал линию и деаллоцировал движок сразу после того,
    /// как `releaseDeviceIfNeeded()` пересобрал узел выключением обработки
    /// голоса. Пока движок живёт по объекту на звонок, единственная защита —
    /// гарантировать, что к моменту освобождения тракт уже разобран.
    ///
    /// Без `control.sync`: последняя ссылка вполне может отпуститься на самой
    /// `control` (её берут блоки пересборки), а синхронный заход на свою же
    /// последовательную очередь — мёртвая блокировка. Взаимного исключения
    /// здесь и не нужно: в `deinit` других владельцев не осталось по
    /// определению, а потоки подачи и кодирования держат `self` слабо и уже
    /// видят nil.
    deinit {
        performStop()
    }

    /// Отпускает звуковое устройство.
    ///
    /// Замерено на AirPods Pro (macOS 26.5): после `engine.stop()`, снятия
    /// отвода, `detach` и `reset` гарнитура остаётся в режиме двусторонней
    /// связи — устройство вывода так и держит 24 кГц и входные каналы.
    /// Возвращает её обратно на 48 кГц именно выключение обработки голоса: оно
    /// разбирает и заново создаёт узел ввода-вывода, а вместе с ним закрывает
    /// устройство.
    private func releaseDeviceIfNeeded() {
        guard configuration.releasesDeviceWhenIdle, usesVoiceProcessing, !isMicrophoneUnavailable else { return }
        // Один вызов на оба узла: «disabling this mode on either of the IO nodes
        // automatically disabled it on the other IO node» (AVAudioIONode.h).
        // Второй вызов не бесплатен — каждый пересобирает узел ввода-вывода, а
        // на Bluetooth-гарнитуре это переключение режима. Замерено по журналу:
        // отбой на AirPods держал главный поток 1,37–1,46 с против 0,30 с на
        // встроенном устройстве.
        try? engine.inputNode.setVoiceProcessingEnabled(false)
        usesVoiceProcessing = false
        onDiagnostic?("устройство отпущено")
    }

    // MARK: - Перестройка при смене конфигурации

    /// Пересобирает тракт на ходу, не роняя разговор.
    ///
    /// Тем же путём, что и автоматическая перестройка после смены устройства,
    /// поэтому и путь один: два разных способа пересобрать граф — это два
    /// разных набора граблей, а слышно их одинаково плохо.
    public func restart(reason: String = "запрошено приложением") {
        // Явная просьба пересобрать выполняется всегда, даже если форматы не
        // изменились: сюда приходят со сменой устройства в настройках, а её по
        // форматам не видно — новое устройство вполне может работать на той же
        // частоте, что и прежнее.
        scheduleRebuild(reason: reason, force: true)
    }

    private func subscribeToConfigurationChanges() {
        if let configurationObserver {
            NotificationCenter.default.removeObserver(configurationObserver)
        }
        configurationObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleRebuild(reason: "конфигурация звука изменилась", force: false)
        }
    }

    private func subscribeToRouteChanges() {
        // Смена устройства по умолчанию сама по себе граф не ломает — движок
        // получит своё уведомление. Но пользователю надо сказать, куда ушёл
        // звук, и заметить переход гарнитуры в двусторонний режим.
        routeObservation = AudioDeviceCatalog.observe(queue: control) { [weak self] _ in
            guard let self else { return }
            self.reportRoute()
            // Без микрофона движок о новом устройстве ввода не узнает: входа у
            // него нет, и уведомления о конфигурации не будет.
            if self.isMicrophoneUnavailable, Self.isMicrophoneAvailable {
                self.scheduleRebuild(reason: "появился микрофон", force: true)
            }
            // Тракт стоял на умолчаниях, потому что они совпадали с выбором.
            // Умолчание сменилось — звук ушёл бы за ним, а не остался на
            // выбранном устройстве: пересобираем по выбору.
            if self.followsSystemPair, !AudioDeviceCatalog.choiceMatchesSystemDefaults(
                inputUID: self.configuration.inputDeviceUID,
                outputUID: self.configuration.outputDeviceUID
            ) {
                self.scheduleRebuild(reason: "системное устройство сменилось, возвращаю выбранное", force: true)
            }
        }
    }

    /// Откладывает пересборку, склеивая пачку уведомлений в одну.
    ///
    /// Задержка не косметическая: подключение AirPods даёт несколько
    /// уведомлений подряд (появляется агрегатное устройство обработки голоса,
    /// потом меняется частота), и перестройка на каждом успевает столкнуться со
    /// следующим.
    /// Принудительна ли ожидающая пересборка. Только на `control`.
    private var pendingRebuildIsForced = false

    private func scheduleRebuild(
        reason: String,
        force: Bool,
        after delay: TimeInterval = 0.3
    ) {
        control.async { [weak self] in
            guard let self, self.isRunning else { return }

            // Срок первой пересборки поток уведомлений не сдвигает: раньше
            // каждое новое отменяло прежнее окно, и серия уведомлений от
            // капризного драйвера откладывала пересборку бесконечно. Пришедшее
            // за время ожидания склеивается в то же окно, а явная просьба
            // делает его принудительным.
            if let pending = self.pendingRebuild, !pending.isCancelled {
                self.pendingRebuildIsForced = self.pendingRebuildIsForced || force
                return
            }
            self.pendingRebuildIsForced = force
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.rebuild(reason: reason, force: self.pendingRebuildIsForced)
            }
            self.pendingRebuild = work
            self.control.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    /// Собирает граф заново на новых форматах. Вызывается на `control`.
    private func rebuild(reason: String, force: Bool) {
        guard isRunning else { return }
        pendingRebuild = nil

        if !force, isGraphStillValid() {
            // Уведомление пришло, а пересобирать нечего: см. `isGraphStillValid`.
            reportRoute()
            return
        }

        onDiagnostic?("пересобираю тракт: \(reason)")
        teardownGraph()

        // Кольцо воспроизведения не трогаем: формат разговора не изменился,
        // накопленное в нём — обычный звук, и выбрасывать его значит добавить
        // слышимую дыру там, где её могло не быть.
        do {
            try startGraph(announcesMode: false)
            if restartPolicy.isRecovering {
                onDiagnostic?("тракт восстановлен с \(restartPolicy.attemptCount)-й попытки")
            }
            restartPolicy.recordSuccess()
            onEvent?(.restarted(reason: reason))
            onDiagnostic?("тракт пересобран")
            reportRoute()
        } catch {
            handleRebuildFailure(reason: reason, error: error)
        }
    }

    /// Годен ли собранный граф под то, что сейчас у железа.
    ///
    /// Замерено на AirPods Pro (журнал 5 и 6 августа 2026, шесть звонков
    /// подряд): захват микрофона переводит гарнитуру в режим связи, и
    /// `AVAudioEngineConfigurationChange` приходит **уже после** того, как граф
    /// собран на послепереходных форматах. Мы пересобирали его через полсекунды
    /// после начала разговора, хотя ни вход, ни выход, ни формат разговора при
    /// этом не менялись:
    ///
    /// ```
    /// 11:39:18.396  вход 24000/3, выход 24000/2, разговор 8000   ← собрали
    /// 11:39:18.871  пересобираю тракт: конфигурация звука изменилась
    /// 11:39:18.883  вход 24000/3, выход 24000/2, разговор 8000   ← то же самое
    /// ```
    ///
    /// Стоила эта пересборка провала в звуке на каждом звонке — там, где
    /// менять было нечего.
    ///
    /// Сверяются ровно те форматы, от которых зависит граф: частота и число
    /// каналов входа (по ним строится конвертер захвата) и выхода (по нему
    /// пересоединяется микшер). Смена устройства на равное по формату ловится
    /// маршрутом, а `isRunning` у самого движка — это защита от случая, когда
    /// AVFAudio остановил его сам: тогда пересобирать надо обязательно.
    private func isGraphStillValid() -> Bool {
        if isMicrophoneUnavailable {
            // Без микрофона граф годен, пока микрофон не появился: тогда его
            // надо пересобрать двусторонним.
            guard engine.isRunning, sourceNode != nil, let built = builtPlaybackFormat,
                  route == lastRoute, !Self.isMicrophoneAvailable
            else { return false }
            return Self.matches(engine.outputNode.inputFormat(forBus: 0), built)
        }
        guard engine.isRunning, sourceNode != nil, sinkNode != nil else { return false }
        guard let built = builtFormats else { return false }
        guard route == lastRoute else { return false }
        return Self.matches(engine.inputNode.outputFormat(forBus: 0), built.input)
            && Self.matches(engine.outputNode.inputFormat(forBus: 0), built.output)
    }

    /// Совпадают ли форматы в том, что важно графу.
    ///
    /// Сравниваются частота и число каналов, а не объекты: `AVAudioFormat`
    /// равными себя не считает, если разошлась раскладка каналов, а нам от неё
    /// ничего не нужно — канал берётся нулевой.
    private static func matches(_ lhs: AVAudioFormat, _ rhs: AVAudioFormat) -> Bool {
        lhs.sampleRate == rhs.sampleRate && lhs.channelCount == rhs.channelCount
    }

    /// Разбирает неудачную пересборку.
    ///
    /// Раньше здесь безусловно объявлялся `.broken`, а приложение вешало трубку.
    /// Это верно для настоящей потери устройства и неверно для временной, а
    /// временная — обычный случай: перевод AirPods на телефон и обратно снимает
    /// устройство с Mac на несколько секунд, и в этом окне CoreAudio законно
    /// отказывает. Решение о том, добивать разговор или ждать, вынесено в
    /// `AudioRestartPolicy` — там его можно проверить тестом.
    ///
    /// Пока идёт серия попыток, `runningFlag` НЕ сбрасывается, и это существенно:
    /// `scheduleRebuild` выходит по нему же, и сброшенный флаг означал бы, что
    /// повторить уже некому — ровно та ловушка, из-за которой прежний движок не
    /// воскресал даже после возвращения наушников.
    private func handleRebuildFailure(reason: String, error: Error) {
        teardownGraph()

        switch restartPolicy.recordFailure() {
        case .retry(let delay, let attempt):
            onDiagnostic?(
                "тракт не собрался (\(error.localizedDescription));"
                    + " попытка \(attempt) через \(Int(delay * 1000)) мс"
            )
            onEvent?(.restarting(reason: error.localizedDescription, attempt: attempt))
            // Повтор после неудачи — всегда настоящая пересборка: графа сейчас
            // нет вовсе, и сверять его форматы не с чем.
            scheduleRebuild(reason: reason, force: true, after: delay)

        case .giveUp(let attempts, let elapsed):
            runningFlag.withLock { $0 = false }
            stopFeeding()
            stopEncoding()
            releaseDeviceIfNeeded()
            restartPolicy.recordSuccess()
            onEvent?(.broken(reason: error.localizedDescription))
            onDiagnostic?(
                "пересобрать тракт не удалось за \(attempts) попыток"
                    + " и \(String(format: "%.1f", elapsed)) с: \(error.localizedDescription)"
            )
        }
    }

    private func reportRoute() {
        let route = self.route
        cachedInputDeviceName.withLock { $0 = route.input?.name ?? "" }
        guard route != lastRoute else { return }
        lastRoute = route
        onDiagnostic?("маршрут: \(route.summary)")
        onEvent?(.routeChanged(route))
    }

    // MARK: - Воспроизведение

    private func startPlayback() throws {
        let node = AVAudioSourceNode(format: conversationFormat) {
            [playbackLock, feedSignal] _, _, frameCount, audioBufferList in

            let requested = Int(frameCount)

            // Список буферов принадлежит вызывающему и живёт ровно до возврата
            // из этого блока. `nonisolated(unsafe)` говорит это компилятору:
            // проверять здесь нечего, гонки нет по построению.
            nonisolated(unsafe) let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)

            playbackLock.withLock { state in
                var served = 0
                for buffer in buffers {
                    guard let pointer = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                    // Каналов у нашего формата один, но цикл честный: если
                    // формат когда-нибудь станет стерео, тишина в правом канале
                    // — ошибка, которую по звуку почти не слышно.
                    served = state.ring.read(into: pointer, requested: requested)
                }
                if served < requested {
                    state.starvedRenders += 1
                }
                state.renderedSamples += requested
            }

            // Будим подающий поток. `signal` не выделяет память и не ждёт —
            // единственная разрешённая здесь форма общения с остальным миром.
            feedSignal.signal()
            return noErr
        }

        engine.attach(node)
        try AudioObjCException.trap(step: "подключение источника к микшеру") {
            engine.connect(node, to: engine.mainMixerNode, format: conversationFormat)
        }
        sourceNode = node
    }

    // MARK: - Сигналы оператору

    /// Подмешивает в выход короткий сигнал: моно, `cueSampleRate`.
    ///
    /// Новый сигнал заменяет недоигранный, а не ложится поверх: два сигнала
    /// подряд — это смена события, и слышен должен последний.
    ///
    /// - Returns: `false`, если тракт не запущен — тогда сигнал некому
    ///   играть, и вызывающий решает сам, чем его заменить.
    @discardableResult
    public func playCue(_ samples: [Float]) -> Bool {
        // Только флаг под замком: узлы графа трогаются на `control`, а сюда
        // приходят с главного потока и с очереди жизни сессии.
        guard isRunning else { return false }
        // Прежний массив освобождается здесь, на вызывающем потоке, а не в
        // рендере: тот не должен ни выделять, ни освобождать память.
        let previous = cueLock.withLock { state -> [Float] in
            let old = state.samples
            state.samples = samples
            state.position = 0
            return old
        }
        _ = previous
        return true
    }

    private func startCues() throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Self.cueSampleRate, channels: 1) else {
            return
        }
        let node = AVAudioSourceNode(format: format) {
            [cueLock] isSilence, _, frameCount, audioBufferList in

            let requested = Int(frameCount)
            nonisolated(unsafe) let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)

            let served = cueLock.withLock { state -> Int in
                let available = max(0, state.samples.count - state.position)
                let count = min(available, requested)
                for buffer in buffers {
                    guard let pointer = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                    state.samples.withUnsafeBufferPointer { source in
                        for index in 0..<count { pointer[index] = source[state.position + index] }
                    }
                    for index in count..<requested { pointer[index] = 0 }
                }
                state.position += count
                return count
            }
            // Тишину помечаем: микшер тогда не тратит на этот вход ни одного
            // сложения — а молчит он почти весь разговор.
            if served == 0 { isSilence.pointee = true }
            return noErr
        }

        engine.attach(node)
        try AudioObjCException.trap(step: "подключение сигналов к микшеру") {
            engine.connect(node, to: engine.mainMixerNode, format: format)
        }
        cueNode = node
    }

    // MARK: - Подача кадров

    /// Поток, который декодирует кадры по запросу рендера.
    ///
    /// Отдельный поток, а не очередь GCD: он должен просыпаться каждые 20 мс с
    /// предсказуемой задержкой, а очередь общего назначения такого не обещает.
    /// Приоритет — как у звука, но не realtime: тяжёлого здесь ничего нет.
    private func startFeeding() {
        isFeeding.withLock { $0 = true }
        // Счётчик мог остаться взведённым с прошлого раза: остановка из самого
        // потока подачи (`VoiceSelfTest`) не забирает сигнал.
        while feedExited.wait(timeout: .now()) == .success {}

        let thread = Thread { [weak self, feedExited] in
            defer { feedExited.signal() }
            while true {
                guard let self else { return }
                self.feedSignal.wait()
                guard self.isFeeding.withLock({ $0 }) else { return }
                self.fillRing()
            }
        }
        thread.name = "com.elite.EliteSIP.audio-feed"
        thread.qualityOfService = .userInteractive
        thread.start()
        feedThread = thread
    }

    private func stopFeeding() {
        isFeeding.withLock { $0 = false }
        // Будим поток, чтобы он увидел флаг и вышел, иначе он навсегда останется
        // висеть на семафоре.
        feedSignal.signal()
        waitForExit(of: &feedThread, signalled: feedExited, name: "подачи")
        concealer.reset()
    }

    /// Дожидается выхода служебного потока звука.
    ///
    /// Не педантизм: `fillRing` работает с `decoder` и `concealer`, а
    /// `encodePendingCapture` — с `converter` и остатком пересчёта. Всё это
    /// обычные поля без замков, и `resetCoders()` вместе с `reconfigure(to:)`
    /// переписывают их целиком. Пока остановка не дожидалась потока, она
    /// меняла кодек у него под руками — на объекте-на-звонок это почти всегда
    /// сходило с рук, потому что следом объект умирал целиком; общий движок
    /// живёт дальше и получает разговор на кодеке от прошлого звонка.
    ///
    /// Выход по своему же потоку разрешён и не ждёт ничего: `VoiceSelfTest`
    /// заканчивает проверку прямо из обработчика подачи, то есть зовёт
    /// остановку из потока, которого сам же и дожидался бы. Это не обход
    /// правила, а его единственное законное исключение — поток, дошедший до
    /// остановки, уже вышел из работы с кодеками.
    ///
    /// Полсекунды — потолок, а не ожидание: столько поток не работает никогда,
    /// а зависнуть здесь навсегда значит подвесить отбой.
    private func waitForExit(
        of thread: inout Thread?,
        signalled semaphore: DispatchSemaphore,
        name: String
    ) {
        guard let running = thread else { return }
        thread = nil
        guard running !== Thread.current else { return }
        if semaphore.wait(timeout: .now() + 0.5) == .timedOut {
            onDiagnostic?("поток \(name) не вышел за полсекунды")
        }
    }

    /// Добирает кольцо до целевого запаса. Всё тяжёлое — декодирование и
    /// выделение памяти — происходит здесь, вне потока рендера.
    private func fillRing() {
        let samplesPerFrame = configuration.samplesPerFrame

        while isFeeding.withLock({ $0 }) {
            let needed = playbackLock.withLock { state in
                min(state.ring.deficit, state.ring.freeSpace)
            }
            guard needed >= samplesPerFrame else { return }

            guard let frame = onNeedsFrame?() else { return }

            // Спрятанный кадр НЕ декодируется, хотя буфер и приложил к нему
            // повтор последнего пришедшего. Синтез идёт по отсчётам, а не по
            // байтам: продолжить голос его же периодом основного тона — совсем
            // не то же самое, что повторить случайный двадцатимиллисекундный
            // кусок, и разница слышна с первой же потери (см.
            // `PacketLossConcealer`). Заодно у G.722 не сбивается предсказатель:
            // декодер на выдуманных байтах не работает и остаётся там, где его
            // застала дырка.
            let samples = frame.isConcealment
                ? concealer.conceal(count: samplesPerFrame)
                : concealer.receive(decoder.decode(frame.payload))

            onDecodedSamples?(samples)

            var ready = samples.map { Float($0) / 32768.0 }
            processReceived(&ready)
            let peak = ready.reduce(Float(0)) { max($0, abs($1)) }
            levelLock.withLock { $0.outputPeak = max($0.outputPeak, peak) }

            playbackLock.withLock { state in
                _ = state.ring.write(ready)
            }
        }
    }

    // MARK: - Захват

    /// Ставит узел приёмника вместо отвода микрофона.
    ///
    /// `installTap` отдаёт блоки **ровно по 100 мс** на любом устройстве, и
    /// запрошенный размер буфера на это не влияет: замерено на 160, 480, 2048 и
    /// 4800 кадрах — всегда 4800 кадров на 48 кГц. Сто миллисекунд в одну
    /// сторону при норме G.114 в сто пятьдесят на весь путь — непозволительная
    /// роскошь, да ещё и RTP уходил пачками по пять пакетов.
    ///
    /// `AVAudioSinkNode` вызывается каждый цикл ввода-вывода и отдаёт блок
    /// размером с буфер устройства — замерено 512 кадров, то есть 10,67 мс.
    ///
    /// Плата за это — блок вызывается на потоке реального времени, в отличие от
    /// отвода. Поэтому здесь только копирование в кольцо и `signal`, а пересчёт,
    /// кодирование и отправка живут на своём потоке. Ровно так же устроено
    /// воспроизведение, и это не совпадение: правило одно и то же.
    private func startCapture() throws {
        let input = engine.inputNode

        let inputFormat = input.outputFormat(forBus: 0)
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0 else {
            throw AudioError.engineFailed(
                step: "чтение формата входа",
                reason: "устройство ввода не отдало формат — вероятно, микрофон занят"
            )
        }

        // Конвертер собирается из МОНО-формата устройства, а не из того, что
        // отдаёт вход.
        //
        // Обработка голоса делает вход многоканальным: замерено три канала на
        // AirPods и пять на встроенном микрофоне. Лишние — опорные дорожки
        // эхоподавителя, то есть то, что сейчас играет в наушниках; свести их с
        // микрофоном значит отправить собеседнику его собственный голос. Раньше
        // это решалось `converter.channelMap = [0]`, теперь канал 0 берётся
        // прямо в приёмнике, и конвертеру достаётся честное моно.
        guard let monoInputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: inputFormat.sampleRate,
            channels: 1,
            interleaved: false
        ), let captureFormat = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: Double(configuration.codec.sampleRate),
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: monoInputFormat, to: captureFormat) else {
            throw AudioError.formatUnavailable
        }

        // Качество пересчёта — не косметика, а главный источник грязи в голосе.
        //
        // По умолчанию `AVAudioConverter` ставит `.medium`, и при переходе с
        // 48 кГц на 8 кГц его фильтр давит зазеркалье всего на 15 дБ: тон 5 кГц
        // возвращается в полосу как 3 кГц с уровнем −14,9 дБ. В речи выше 4 кГц
        // живут шипящие, и на слух это «жестяной», подсвистывающий голос. Заодно
        // `.medium` съедает полосу: −3,7 дБ уже на 3 кГц, то есть ровно там, где
        // различаются согласные.
        //
        // Замер (`audioprobe quality`), тон 5 кГц → зеркало 3 кГц:
        //
        //     вход      medium      max
        //     24 кГц    −31,1 дБ    −234 дБ
        //     44,1 кГц  −16,9 дБ    −64,3 дБ
        //     48 кГц    −14,9 дБ    −52,3 дБ
        //
        // Стоит это 7 мкс на блок вместо 4 — при бюджете блока в 100 мс цена
        // неизмеримо мала. Ставить нужно ДО первого `convert`: потом настройка
        // не подхватится.
        converter.sampleRateConverterQuality = Int(AVAudioQuality.max.rawValue)
        captureConversion.withLock { state in
            state.converter = converter
            state.formats = (source: monoInputFormat, destination: captureFormat)
            state.generation += 1
        }
        let inputName = route.input?.name ?? ""
        cachedInputDeviceName.withLock { $0 = inputName }
        captureStallLock.withLock { $0.reset(at: DispatchTime.now().uptimeNanoseconds) }

        if inputFormat.channelCount > 1 {
            onDiagnostic?("вход многоканальный (\(inputFormat.channelCount)), беру канал 0")
        }

        let node = makeCaptureSink()
        engine.attach(node)

        // Соединение с ЯВНЫМ форматом, и обязательно через ловушку исключений.
        //
        // Формат здесь нужен настоящий: с nil движок берёт не тот, и при
        // включённой обработке голоса, когда вход трёхканальный, запуск падает
        // с -10875. Проверено — три прогона из трёх.
        //
        // А ловушка нужна потому, что несовпадение формата с железом
        // `AVAudioEngine` сообщает исключением Objective-C, которое Swift не
        // ловит: это не ошибка, а падение процесса. Окно между чтением формата
        // и соединением крохотное, но при смене устройства железо меняется
        // именно в нём — воспроизводится прогоном `audioprobe matrix`.
        // Пойманное исключение превращается в обычную ошибку, из-за которой
        // тракт пересоберётся заново, а это штатный путь.
        try AudioObjCException.trap(step: "подключение приёмника микрофона") {
            engine.connect(input, to: node, format: inputFormat)
        }
        sinkNode = node
    }

    /// Узел приёмника. Формата не знает: он забирает канал 0 из того, что
    /// пришло, а пересчётом занимается поток кодирования.
    private func makeCaptureSink() -> AVAudioSinkNode {
        AVAudioSinkNode {
            [captureLock, captureSignal, mutedFlag] _, frameCount, audioBufferList in
            // Приёмнику список приходит константным, а обёртка для перебора
            // есть только изменяемая. Мы из него только читаем.
            nonisolated(unsafe) let buffers = UnsafeMutableAudioBufferListPointer(
                UnsafeMutablePointer(mutating: audioBufferList)
            )
            guard let first = buffers.first, let raw = first.mData else { return noErr }

            nonisolated(unsafe) let samples = raw.assumingMemoryBound(to: Float.self)
            let count = Int(frameCount)
            let isMuted = mutedFlag.withLock { $0 }
            // Чересполосный буфер отдаёт все каналы одним куском, раздельный —
            // каждый своим. Нам в обоих случаях нужен канал 0, и различаются
            // они только шагом между его отсчётами.
            let stride = Int(first.mNumberChannels)

            captureLock.withLock { state in
                if isMuted {
                    // Глушим в момент захвата, а не при позднем чтении кольца.
                    // Тогда короткий mute/unmute не выпустит записанный в паузе
                    // голос после того, как кнопка уже снова включена.
                    let usable = min(count, state.scratch.count)
                    state.scratch.withUnsafeMutableBufferPointer { destination in
                        for index in 0..<usable {
                            destination[index] = 0
                        }
                        state.ring.write(destination.baseAddress!, count: usable)
                    }
                } else if stride == 1 {
                    state.ring.write(samples, count: count)
                } else {
                    // Расчёску приходится собирать поэлементно, зато буфер под
                    // неё выделен один раз при запуске.
                    let usable = min(count, state.scratch.count)
                    state.scratch.withUnsafeMutableBufferPointer { destination in
                        for index in 0..<usable {
                            destination[index] = samples[index * stride]
                        }
                        state.ring.write(destination.baseAddress!, count: usable)
                    }
                }
                state.capturedSamples += count
            }

            captureSignal.signal()
            return noErr
        }
    }

    /// Поток кодирования: забирает накопленное микрофоном, пересчитывает и режет
    /// на кадры пакетного времени.
    private func startEncoding() {
        isEncoding.withLock { $0 = true }
        while encodeExited.wait(timeout: .now()) == .success {}
        silenceClock = nil
        lastSeenCapturedSamples = captureLock.withLock { $0.capturedSamples }
        captureStallLock.withLock { $0.reset(at: DispatchTime.now().uptimeNanoseconds) }

        let thread = Thread { [weak self, encodeExited] in
            defer { encodeExited.signal() }
            while true {
                guard let self else { return }
                if self.isMicrophoneUnavailable {
                    _ = self.captureSignal.wait(timeout: .now() + .milliseconds(10))
                    guard self.isEncoding.withLock({ $0 }) else { return }
                    self.encodeSilenceIfDue()
                    continue
                }
                _ = self.captureSignal.wait(timeout: .now() + .milliseconds(20))
                guard self.isEncoding.withLock({ $0 }) else { return }
                self.stepCaptureOrStall()
            }
        }
        thread.name = "com.elite.EliteSIP.audio-encode"
        thread.qualityOfService = .userInteractive
        thread.start()
        encodeThread = thread
    }

    private func stopEncoding() {
        isEncoding.withLock { $0 = false }
        captureSignal.signal()
        waitForExit(of: &encodeThread, signalled: encodeExited, name: "кодирования")
    }

    /// Шлёт в линию тишину по часам, пока микрофона нет.
    ///
    /// Молчать в RTP нельзя: за NAT станция узнаёт наш адрес по нашим же
    /// пакетам, и без них не пришлёт и свои — разговор «без микрофона»
    /// оказался бы ещё и без звука. Такт задают часы, а не захват: захвата нет.
    private func encodeSilenceIfDue() {
        let samplesPerFrame = configuration.samplesPerFrame
        let frameNanoseconds = UInt64(max(1, configuration.packetTimeMilliseconds)) * 1_000_000
        let now = DispatchTime.now().uptimeNanoseconds
        var clock = silenceClock ?? (start: now, sent: 0)
        let due = Int((now - clock.start) / frameNanoseconds) + 1 - clock.sent
        guard due > 0 else { return }
        // Не больше пяти кадров за раз: проспавший поток не должен слать пачку.
        let silence = [Int16](repeating: 0, count: samplesPerFrame)
        for _ in 0..<min(due, 5) { onEncodedFrame?(encoder.encode(silence)) }
        clock.sent += due
        silenceClock = clock
        levelLock.withLock { $0.inputPeak = 0 }
    }

    private func stepCaptureOrStall() {
        let now = DispatchTime.now().uptimeNanoseconds
        let capturedTotal = captureLock.withLock { $0.capturedSamples }
        if capturedTotal != lastSeenCapturedSamples {
            lastSeenCapturedSamples = capturedTotal
            let (recovered, wasStalled) = captureStallLock.withLock { watch -> (Bool, Bool) in
                let stalled = watch.isStalled
                let filled = watch.recordCapture(at: now)
                return (filled, stalled)
            }
            if recovered {
                onDiagnostic?("микрофон снова отдаёт кадры")
            }
            if wasStalled {
                let emit = onEvent
                DispatchQueue.global(qos: .userInitiated).async {
                    emit?(.microphoneRestored)
                }
            }
            silenceClock = nil
            encodePendingCapture()
            return
        }

        let captureActive = captureConversion.withLock { $0.converter != nil }
        let evaluation = captureStallLock.withLock { $0.evaluate(at: now, captureActive: captureActive) }
        if evaluation.didEnterSilenceFill {
            silenceClock = nil
            onDiagnostic?("микрофон не отдаёт кадры более 200 мс — в линию идёт тишина")
        }
        if evaluation.shouldPaceSilence {
            encodeSilenceIfDue()
        }
        if evaluation.shouldReportStall {
            let name = cachedInputDeviceName.withLock { $0 }
            onDiagnostic?("микрофон «\(name)» не отдаёт кадры — устройство не отвечает в системе")
            let emit = onEvent
            DispatchQueue.global(qos: .userInitiated).async {
                emit?(.inputStalled(deviceName: name))
            }
        }
    }

    private func encodePendingCapture() {
        let conversion = captureConversion.withLock { $0 }
        if conversion.generation != captureRemainderGeneration {
            // Тракт пересобран: хвост посчитан прежним конвертером.
            captureRemainderGeneration = conversion.generation
            captureRemainder.removeAll(keepingCapacity: true)
        }
        guard let converter = conversion.converter, let formats = conversion.formats else { return }

        // Не больше четверти секунды за раз: если поток кодирования проспал,
        // выгребать всё разом значит отправить в сеть пачку пакетов, ради
        // избавления от которой всё и затевалось.
        let maximumSamples = Int(formats.source.sampleRate / 4)
        let captured = captureLock.withLock { state in
            state.ring.drain(maximum: maximumSamples)
        }
        guard !captured.isEmpty else { return }

        guard let converted = Self.resample(
            captured, using: converter, from: formats.source, to: formats.destination
        ) else { return }

        // В кольце уже лежат нули для всего, что было записано во время mute.
        // Повторная проверка ниже нужна для переключения посреди этой пачки:
        // решение принимается перед каждым 20-мс кадром, а не раз в 250 мс.
        captureRemainder.append(contentsOf: converted)

        // Режем на кадры ровно по packet time: RTP не терпит кусков
        // произвольной длины, а остаток переносим в следующий заход.
        let samplesPerFrame = configuration.samplesPerFrame
        var offset = 0
        while captureRemainder.count - offset >= samplesPerFrame {
            var capturedFrame = Array(captureRemainder[offset..<(offset + samplesPerFrame)])
            offset += samplesPerFrame
            let isMuted = mutedFlag.withLock { $0 }

            // Приглушение голосов вокруг — после Voice Processing и до своего
            // усиления: порог тишины у блока абсолютный, и ползунок микрофона
            // не должен его сдвигать. Здесь, на кадрах RTP, а не на пачке:
            // кадр кратен 10 мс, и необработанных хвостов не остаётся. На mute
            // не трогается: кадр всё равно уйдёт нулями, а оценку голоса
            // оператора тишина только испортила бы.
            if !isMuted {
                processCaptured(&capturedFrame)
            }

            // Усиление — здесь, а не в приёмнике: приёмник зовётся из потока
            // реального времени, а этот поток обычный, и лишнее умножение в нём
            // ничего не стоит. И обязательно ДО замера уровня — см.
            // `microphoneGain`.
            Self.amplify(&capturedFrame, by: gainLock.withLock { $0.microphone })

            // Индикатор микрофона на удержании обязан лежать на нуле:
            // показывать уровень голоса, который никуда не уходит, — это ровно
            // тот случай, когда оператор говорит в пустоту и уверен, что его
            // слышат.
            if !isMuted {
                observeLine(capturedFrame)
                let peak = capturedFrame.reduce(Float(0)) { max($0, abs(Float($1) / 32768)) }
                levelLock.withLock { $0.inputPeak = max($0.inputPeak, peak) }
            }

            let frame = Self.gateMicrophoneFrame(
                capturedFrame,
                isMuted: mutedFlag.withLock { $0 }
            )
            onEncodedFrame?(encoder.encode(frame))
        }
        // Один сдвиг в конце вместо `removeFirst` на каждом кадре: тот двигает
        // весь хвост заново при каждом вызове.
        if offset > 0 {
            captureRemainder.removeFirst(offset)
        }
    }

    // MARK: - Обработка голоса

    /// Отсчётов в кадре обработки — всегда 10 мс, от какого бы пакетного
    /// времени ни шли кадры RTP: числа блоков подобраны под этот шаг.
    private var processingFrameSamples: Int {
        max(1, Int(configuration.codec.sampleRate) / 100)
    }

    /// Приглушает голоса вокруг в кадре RTP и копит итог обработки.
    ///
    /// Блок работает кадрами по 10 мс; кадр, не кратный им (экзотическое
    /// пакетное время), дорабатывается коротким последним куском.
    private func processCaptured(_ samples: inout [Int16]) {
        let frameSize = processingFrameSamples
        let suppresses = suppressesBackgroundVoices
        var floats = samples.map { Float($0) / 32768 }

        var frames = 0
        var suppressed = 0
        var floorIn = NoiseFloorMeter()
        var offset = 0
        while offset < floats.count {
            let end = min(offset + frameSize, floats.count)
            var frame = floats[offset..<end]
            floorIn.observe(levelDb: rmsDecibels(frame))
            if suppresses {
                voiceGate.process(&frame)
                if voiceGate.gainDb <= -6 { suppressed += 1 }
            }
            floats.replaceSubrange(offset..<end, with: frame)
            offset = end
            frames += 1
        }

        if suppresses {
            for index in samples.indices {
                samples[index] = Int16(max(-32768, min(32767, (floats[index] * 32768).rounded())))
            }
        }

        let voice = voiceGate.voiceDb
        processingLock.withLock { stats in
            stats.frames += frames
            stats.suppressedFrames += suppressed
            stats.floorIn.merge(floorIn)
            if suppresses {
                stats.usedSuppression = true
                stats.voiceDb = voice
            }
        }
    }

    /// Фон «в линию» — после приглушения и усиления, то есть ровно то, что
    /// уходит собеседнику.
    private func observeLine(_ samples: [Int16]) {
        let frameSize = processingFrameSamples
        let floats = samples.map { Float($0) / 32768 }
        var floorOut = NoiseFloorMeter()
        var offset = 0
        while offset < floats.count {
            let end = min(offset + frameSize, floats.count)
            floorOut.observe(levelDb: rmsDecibels(floats[offset..<end]))
            offset = end
        }
        processingLock.withLock { $0.floorOut.merge(floorOut) }
    }

    /// Принятый кадр: выравнивание (если включено), громкость, ограничитель.
    ///
    /// Выравнивание стоит на декодированном сигнале кодека, до громкости:
    /// регулятор смотрит на уровень линии, а не на положение ползунка.
    /// Громкость меняется плавно внутри кадра — движение ползунка иначе
    /// слышно ступеньками. Ограничитель — после всего: громкость выше единицы
    /// без него дала бы срез.
    private func processReceived(_ samples: inout [Float]) {
        if levelsReceive {
            let frameSize = processingFrameSamples
            var offset = 0
            while offset < samples.count {
                let end = min(offset + frameSize, samples.count)
                var frame = samples[offset..<end]
                receiveLeveler.process(&frame)
                samples.replaceSubrange(offset..<end, with: frame)
                offset = end
            }
            let gain = receiveLeveler.gainDb
            processingLock.withLock { $0.receiveLevelingDb = gain }
        }

        let target = gainLock.withLock { $0.playback }
        let start = appliedPlaybackVolume
        appliedPlaybackVolume = target
        guard !samples.isEmpty, start != 1 || target != 1 || levelsReceive else { return }

        let step = (target - start) / Float(samples.count)
        for index in samples.indices {
            let volume = start + step * Float(index + 1)
            samples[index] = SoftLimiter.limit(samples[index] * volume)
        }
    }

    /// Умножает отсчёты на месте, с ограничением по границам Int16.
    ///
    /// `internal` ради теста: доказывать надо не только то, что тихое стало
    /// громче, но и то, что громкое не перевернулось знаком. Без ограничения
    /// именно это и происходит — переполнение Int16 в Swift ещё и роняет
    /// процесс, а на релизной сборке даёт треск вместо голоса.
    ///
    /// Единица не бесплатна только на словах: проверка на неё убирает проход по
    /// массиву у всех, кто ползунок не трогал, то есть почти у всех.
    ///
    /// **Усиление идёт через `SoftLimiter`, как громкость воспроизведения.**
    /// До 17 октября 2026 громкое здесь просто упиралось в шкалу: при
    /// ползунке выше единицы ударные слоги уходили в плоскую верхушку, и
    /// собеседник слышал хрип, о котором оператор узнать не мог — себя он
    /// не слышит. Мягкое колено начинается с 0,9 шкалы, поэтому всё, что
    /// ниже, по-прежнему умножается ровно. Ослабление ограничителя не
    /// требует и остаётся линейным.
    static func amplify(_ samples: inout [Int16], by gain: Float) {
        guard gain != 1 else { return }
        let low = Float(Int16.min)
        let high = Float(Int16.max)
        if gain < 1 {
            for index in samples.indices {
                let value = Float(samples[index]) * gain
                samples[index] = Int16(min(max(value, low), high))
            }
            return
        }
        for index in samples.indices {
            let value = SoftLimiter.limit(Float(samples[index]) / 32768 * gain) * 32768
            samples[index] = Int16(min(max(value.rounded(), low), high))
        }
    }

    /// Последний, кодек-независимый рубеж mute перед кодированием RTP-кадра.
    ///
    /// `internal` ради регрессионного теста: проверка должна доказывать не только
    /// смену флага, но и отсутствие исходных отсчётов в передаваемом кадре.
    static func gateMicrophoneFrame(
        _ samples: [Int16],
        isMuted: Bool
    ) -> [Int16] {
        isMuted ? [Int16](repeating: 0, count: samples.count) : samples
    }

    /// Пересчитывает моно-отсчёты микрофона в частоту кодека.
    private static func resample(
        _ samples: [Float],
        using converter: AVAudioConverter,
        from source: AVAudioFormat,
        to destination: AVAudioFormat
    ) -> [Int16]? {
        guard let input = AVAudioPCMBuffer(
            pcmFormat: source, frameCapacity: AVAudioFrameCount(samples.count)
        ) else { return nil }
        input.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer in
            input.floatChannelData![0].update(from: buffer.baseAddress!, count: samples.count)
        }

        let ratio = destination.sampleRate / source.sampleRate
        let capacity = AVAudioFrameCount(Double(samples.count) * ratio) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: destination, frameCapacity: capacity) else { return nil }

        // Блок конвертера объявлен @Sendable, хотя вызывается синхронно и из
        // того же потока. Коробка выражает это явно вместо захвата var, на
        // который компилятор справедливо ругается.
        let box = ConversionSource(buffer: input)
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            // Отдаём буфер ровно один раз: иначе конвертер зациклится, требуя
            // всё новых данных, и вызов никогда не вернётся.
            guard let next = box.take() else {
                status.pointee = .noDataNow
                return nil
            }
            status.pointee = .haveData
            return next
        }
        guard error == nil, output.frameLength > 0, let channel = output.int16ChannelData else { return nil }

        return Array(UnsafeBufferPointer(start: channel[0], count: Int(output.frameLength)))
    }

    // MARK: - Диагностика

    /// Сколько раз рендеру не хватило отсчётов. Растущее число означает, что
    /// сеть не успевает или джиттер-буфер настроен слишком мелко.
    public var starvedRenderCount: Int {
        playbackLock.withLock { $0.starvedRenders }
    }

    public var queuedPlaybackSamples: Int {
        playbackLock.withLock { $0.ring.available }
    }

    /// Пиковый уровень микрофона с прошлого чтения, от 0 до 1.
    ///
    /// Чтение сбрасывает пик — так ведут себя все стрелочные индикаторы, и
    /// иначе показания залипают на первом громком звуке за разговор.
    public var inputLevel: Float {
        levelLock.withLock { state in
            defer { state.inputPeak = 0 }
            return state.inputPeak
        }
    }

    /// Пиковый уровень принятого звука с прошлого чтения, от 0 до 1.
    public var outputLevel: Float {
        levelLock.withLock { state in
            defer { state.outputPeak = 0 }
            return state.outputPeak
        }
    }

    /// Сколько отсчётов запросила звуковая карта с момента запуска. Это и есть
    /// часы разговора: по ним видно реальную длительность, а не ту, что показал
    /// бы таймер.
    public var renderedSampleCount: Int {
        playbackLock.withLock { $0.renderedSamples }
    }

    /// Куда на самом деле идёт звук.
    ///
    /// Не `AudioRoute.current()`: тот читает системные умолчания, а движок может
    /// работать на выбранном устройстве или на своём агрегатном. Показывать
    /// пользователю системные умолчания, пока разговор идёт через другое
    /// устройство, — прямой путь к жалобе «в настройках одно, слышно другое».
    /// Работает ли системное эхоподавление прямо сейчас.
    ///
    /// Не косметика: без него разговор через колонки невозможен — собеседник
    /// услышит себя. Отпасть оно может само, без ошибки: при выборе разных
    /// устройств на вход и выход VoiceProcessingIO не запускается вовсе, а при
    /// отказе движка тракт поднимается откатом. Пользователю про это надо
    /// сказать, а не оставлять его выяснять по жалобам.
    public var usesEchoCancellation: Bool {
        control.sync { usesVoiceProcessing }
    }

    public var route: AudioRoute {
        let inputUID = configuration.inputDeviceUID
        let outputUID = configuration.outputDeviceUID
        guard inputUID != nil || outputUID != nil else { return .current() }

        return AudioRoute(
            input: inputUID.flatMap(AudioDeviceCatalog.device(uid:)) ?? AudioDeviceCatalog.defaultInput,
            output: outputUID.flatMap(AudioDeviceCatalog.device(uid:)) ?? AudioDeviceCatalog.defaultOutput
        )
    }
}

/// Одноразовая передача буфера в блок конвертера.
///
/// `AVAudioConverter.convert` вызывает блок синхронно, поэтому передача через
/// ссылку здесь безопасна — но `AVAudioPCMBuffer` не помечен Sendable, и без
/// явной коробки компилятор об этом не догадывается.
private final class ConversionSource: @unchecked Sendable {

    private var buffer: AVAudioPCMBuffer?

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }

    func take() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}
