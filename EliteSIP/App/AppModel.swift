import AdminAccess
import Compat
import CallGuard
import CallHistory
import Diagnostics
import MediaCore
import Network
import PanelLink
import SIPCore
import SwiftUI

/// Состояние приложения и владелец SIP-агента.
///
/// Единственная модель, на которую смотрят вьюхи. Агент — actor, поэтому вся
/// связь с ним асинхронная, а состояние сюда приезжает потоком событий.
///
/// `ObservableObject`, а не `@Observable`: макрос Observation появился только в
/// macOS 14, а срез x86_64 обязан работать на Catalina. Разница в цене — не
/// адресная перерисовка, а полная: `objectWillChange` не различает, какое
/// свойство изменилось. Для панели 280×500 это незаметно.
@MainActor
final class AppModel: ObservableObject {

    struct LogEntry: Identifiable, Sendable {
        let id = UUID()
        let date: Date
        let level: SIPLogLevel
        let message: String
    }

    /// Сколько строк лога держим в памяти. Больше не нужно: подробное живёт в
    /// файле (M7a), а здесь журнал только для быстрого взгляда на панели.
    private static let logCapacity = 500

    private let screening = UnfairLock<SIPUserAgent.IncomingScreen?>(initialState: nil)

    private func refreshScreening() {
        let filter = settings.callFilter
        let own = settings.account.username
        let preset = settings.panel.presetID
        screening.withLock { handler in
            handler = { number, name, distribution in
                let subject = IncomingCallSubject(
                    callerNumber: number,
                    callerName: name,
                    requestsAutoAnswer: distribution,
                    ownNumber: own
                )
                guard subject.canFilter(requestsAutoAnswer: distribution) else { return nil }
                switch filter.filterAction(for: number, preset: preset) {
                case "reject": return 486
                case "skip": return 480
                default: return nil
                }
            }
        }
    }

    @Published var settings: AppSettings {
        didSet {
            guard settings != oldValue else { return }
            refreshScreening()
            if settings.background != oldValue.background {
                WallpaperStore.shared.settings = settings.background
            }
            // Тема применяется ко всему приложению разом: окон несколько, и
            // расходиться по оформлению им нельзя.
            if settings.appearance != oldValue.appearance {
                NSApp.appearance = settings.appearance.appKitAppearance
            }
            // Оформление окна «Управления» — тем же зеркалом. Уже открытое окно
            // от этого не перестроится: корпус выбирается при сборке, а
            // пересобрать окно под курсором значило бы закрыть его вместе с
            // несохранёнными правками. Новый вид — со следующего открытия, и
            // так сказано у самого переключателя.
            if settings.plainChrome != oldValue.plainChrome {
                Theme.Chrome.prefersPlain = settings.plainChrome
            }
            // Журнал пересобирается только при смене его собственных настроек:
            // переоткрывать файл на каждое движение ползунка громкости незачем.
            if settings.logFile != oldValue.logFile {
                openLogFileIfNeeded()
            }
            // Громкость — единственная настройка звука, которая обязана
            // действовать посреди разговора. Устройство и кодек посреди него
            // не сменить (тракт пришлось бы пересобрать), а ползунок двигают
            // ровно потому, что собеседника плохо слышно ПРЯМО СЕЙЧАС, — и
            // ответ «со следующего звонка» на это не годится.
            if settings.audio.microphoneGain != oldValue.audio.microphoneGain
                || settings.audio.playbackVolume != oldValue.audio.playbackVolume
                || settings.audio.backgroundVoiceSuppression != oldValue.audio.backgroundVoiceSuppression
                || settings.audio.receiveLeveling != oldValue.audio.receiveLeveling {
                applyAudioGains()
            }
            // Срок хранения меняет администратор, и уменьшение срока обязано
            // сработать сразу, а не при следующем запуске: это удаление
            // персональных данных, а не настройка отображения.
            //
            // Но не в открытом черновике. Придержка в «Управлении» вообще-то
            // держит только запись на диск, а правки в памяти живые — для
            // громкости это и нужно. Здесь исключение, и оно единственное:
            // «Отменить» не вернёт удалённые записи. Срок применяется по
            // «Сохранить», см. `commitAdministration`.
            if settings.history != oldValue.history, !isHoldingSettingsWrites {
                openHistoryIfNeeded()
            }
            persistSettings()
        }
    }

    /// Что показать под кнопкой «Исправить сеть». Живёт до следующего нажатия:
    /// человек нажал её потому, что что-то не работает, и ответ «сделано» ему
    /// нужен на экране, а не в журнале.
    @Published var networkRepairStatus: String?

    /// Административный режим.
    ///
    /// Проверочное значение пароля живёт в настройках и переживает перезапуск,
    /// а открытость режима — только здесь и только до закрытия окна настроек.
    /// Поэтому состояние целиком в модели, а не половина в файле: единственное
    /// место, где можно спросить «закрытая часть видна?», — это оно.
    ///
    /// Сеттер открыт ради `AppModel+Admin`, и это ничего не ослабляет:
    /// `AdminAccessState` не даёт создать себя открытым, а `isUnlocked` внутри
    /// него закрыт на запись. Открыть режим можно только предъявив пароль.
    @Published var adminAccess = AdminAccessState()

    /// Настройки, какими они были при входе в «Управление». nil — черновика нет.
    /// Живёт здесь, а логика — в `AppModel+Administration`.
    var administrationSnapshot: AppSettings?

    /// Придержка записи на диск, пока открыт черновик.
    @Published var isHoldingSettingsWrites = false

    /// Конфигурация из Spark, которая ждёт конца разговора: в ней сменились
    /// номер или SIP-пароль, а перерегистрация посреди звонка кладёт трубку.
    ///
    /// **Живёт в памяти и только в памяти.** Выйди приложение до конца
    /// разговора — ничего не теряется: применённой ревизия не записана, и
    /// следующий опрос привезёт её снова.
    var pendingConfig: PanelLink.MachineConfig?

    /// Ревизия из Spark, которая оказалась **меньше** применённой, — уже
    /// сказанная в журнал. Конфигурация спрашивается каждые пятнадцать минут,
    /// и без этой отметки одна и та же строка шла бы туда весь день.
    var reportedStaleConfigRevision: Int?

    /// Короткое сообщение в строке панели — например, «Администратор сменил
    /// номер». Гаснет само через минуту; беда и обновление важнее его.
    @Published private(set) var panelNotice: String?
    private var panelNoticeTask: Task<Void, Never>?

    func showPanelNotice(_ text: String, durationSeconds: TimeInterval = 60) {
        panelNotice = text
        panelNoticeTask?.cancel()
        let nanos = UInt64(max(1, durationSeconds) * 1_000_000_000)
        panelNoticeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: nanos)
            guard !Task.isCancelled else { return }
            self?.panelNotice = nil
        }
    }


    // Отдельного черновика для пароля SIP здесь нет: он обычное поле настроек,
    // а придержку записи на диск делает `isHoldingSettingsWrites` — та же, что
    // и для всего остального в окне «Управление».

    /// Административный пароль в черновике.
    @Published var pendingAdminPassword: String?

    /// В черновике нажато «Снять пароль».
    @Published var pendingAdminPasswordRemoval = false

    /// Этап самопроверки звука. Крутит менеджерскую страницу настроек.
    @Published var selfTestPhase: VoiceSelfTest.Phase = .idle

    // MARK: - История звонков

    /// Хранилище истории. nil — история выключена настройками или база не
    /// открылась; в обоих случаях остальной код продолжает работать.
    /// Устройство и решения — `AppModel+History`.
    var historyStore: CallHistoryStore?

    /// Какой записи истории соответствует живая линия.
    ///
    /// Отдельным словарём, а не полем в `CallLine`: линия — это состояние
    /// разговора, а не бухгалтерия, и завязывать одно на другое пришлось бы во
    /// всех местах, где линия заводится.
    var historyRecordIDs: [String: UUID] = [:]

    /// Ежесуточная уборка просроченного.
    var historyPruneTask: Task<Void, Never>?

    /// Что показывает окно истории.
    @Published var historyFilter: CallHistoryStore.Filter = .all {
        didSet {
            guard historyFilter != oldValue else { return }
            reloadHistory()
        }
    }

    /// Выбранный в календаре день — начало местных суток. nil — все дни.
    @Published var historySelectedDay: Date? {
        didSet {
            guard historySelectedDay != oldValue else { return }
            reloadHistory()
        }
    }

    /// Сколько раз окно истории открывали.
    ///
    /// Не счётчик ради счётчика: он входит в личность списка, и её смена
    /// заставляет SwiftUI собрать прокрутку заново — то есть с начала. Каждое
    /// открытие обязано показывать свежие звонки, а не то место, до которого
    /// оператор долистал в прошлый раз и забыл. Прокрутить список руками нечем:
    /// `ScrollViewReader` появился в macOS 11, а срез x86_64 обязан работать на
    /// Catalina.
    ///
    /// Считается именно открытие окна, а не перечитывание списка: то случается
    /// после каждого звонка, и швырять оператора наверх посреди чтения нельзя.
    @Published private(set) var historyOpenCount = 0

    func noteCallHistoryWindowOpened() {
        historyOpenCount += 1
    }

    /// Дни, в которые у активного профиля были звонки, — точки в календаре.
    ///
    /// Считается при открытии окна и при смене профиля, а не при каждой
    /// перерисовке: запрос читает все записи профиля за срок хранения, и вешать
    /// его на раскладку календаря значило бы повторять при каждом наведении
    /// курсора.
    @Published var historyDaysWithCalls: Set<Date> = []

    /// Показанная страница истории и общее число записей под фильтром.
    @Published var historyRecords: [CallRecord] = []
    @Published var historyTotalCount: Int = 0

    /// Сколько записей у профиля всего, без оглядки на фильтр и на выбранный
    /// день.
    ///
    /// Нужно ровно одному месту — пустому состоянию окна. Без него «пусто» под
    /// фильтром и «пусто вообще» выглядят одинаково, и оператор, включивший
    /// «Пропущенные» и увидевший пустой список, читает это как «история не
    /// работает».
    @Published var historyTotalCountUnfiltered: Int = 0

    /// Есть ли что догружать ниже показанного.
    var historyHasMore: Bool { historyRecords.count < historyTotalCount }

    /// Область выборки: профиль всегда, день — если выбран.
    ///
    /// Граница жёсткая и проходит здесь, в одном месте на всё приложение. Ни
    /// окно, ни стрелки в панели своей области не строят: разойдись эти два
    /// ответа — и в поле набора «боевого» профиля всплывали бы лабораторные
    /// номера, которых оператор в истории не видит.
    var historyScope: CallHistoryStore.Scope {
        CallHistoryStore.Scope(profileID: settings.profiles.activeID, day: historySelectedDay)
    }

    /// Живая проверка. Держится здесь, потому что её нельзя терять на
    /// перерисовке формы: `deinit` останавливает движок, и запись оборвалась бы
    /// от любого движения интерфейса.
    var selfTest: VoiceSelfTest?

    /// Опрос уровней на время самопроверки. Живёт здесь, а работает в
    /// `AppModel+SelfTest`: расширение своих хранимых свойств не заводит.
    var selfTestLevelTask: Task<Void, Never>?

    /// Общий аудиотракт. Заводится при первом звонке или первой самопроверке —
    /// см. `voiceBus()`.
    var sharedVoiceBus: VoiceAudioBus?

    @Published private(set) var registration: SIPRegistrationState = .idle {
        didSet { noteRegistrationChanged() }
    }

    /// Затянулось ли подключение.
    ///
    /// Слот беды молчит про обычную регистрацию: она занимает доли секунды и
    /// текстом только мигала бы — при каждом запуске, смене сети и пробуждении.
    /// Говорить стоит о затянувшейся, и признак этого взводится по таймеру.
    @Published private(set) var isRegistrationSlow = false

    /// Ушёл ли оператор с линии сам.
    ///
    /// Только в памяти: в настройки не пишется намеренно, см. `goOffline()`.
    @Published var isOfflineByChoice = false

    private var registrationSlowTask: Task<Void, Never>?

    /// Сколько ждать, прежде чем сказать «Подключение…».
    private static let slowRegistrationDelay: Interval = .seconds(2)

    /// Наблюдатель за сетью и признак её последнего состояния.
    ///
    /// Не `private`: логика автоподключения живёт в `AppModel+AutoConnect`,
    /// а хранимые свойства расширению добавить нельзя.
    var networkMonitor: NWPathMonitor?
    /// `@Published`, потому что от него зависит слот беды: пропавшая сеть
    /// обязана появляться в строке состояния, а не только в журнале.
    @Published var lastNetworkPathIsSatisfied = false
    var lastNetworkInterfaces: Set<String> = []
    var wakeObserver: NSObjectProtocol?

    /// Канал закрылся, пока шёл разговор: пересоберём, когда линия освободится.
    ///
    /// Разговор рвать ради переподключения нельзя — он держится своим диалогом
    /// и своим сокетом RTP и переживает мёртвую сигнализацию. А вот забыть про
    /// пересборку нельзя тем более: после отбоя рабочее место осталось бы без
    /// регистрации молча.
    var isReconnectPending = false

    /// Сколько отказов регистрации подряд. Ноль после каждой удавшейся.
    var consecutiveRegistrationFailures = 0

    /// Когда в последний раз пересобирали соединение по страховке.
    var lastSafetyReconnect: Date?

    /// Адреса АТС из DNS и тот, по которому идёт регистрация по UDP.
    ///
    /// Перебираются по кругу после регистрации без ответа — см.
    /// `SIPHostResolver`. Один адрес — перебирать нечего.
    var serverAddresses: [String] = []
    var serverAddressIndex = 0

    /// Отправка формата работы в Spark идёт — см. `syncWorkFormat`.
    var isSyncingWorkFormat = false

    /// Архив для техподдержки собирается и уходит — см. `sendSupportArchive`.
    var isSendingSupportArchive = false

    /// Сеть и звуковые устройства за сеанс — см. `RuntimeDiagnostics`.
    let runtimeDiagnostics = RuntimeDiagnostics()

    /// Spark ответил, что формат закреплён: конфигурацию надо перечитать.
    var onWorkFormatConflict: (() -> Void)?

    /// Спросить Spark о своей конфигурации и дождаться ответа (или отказа).
    var refreshMachineConfig: ((@escaping @MainActor () -> Void) -> Void)?

    /// Подключение уже идёт: между проверкой `agent == nil` и его заведением
    /// теперь есть ожидание DNS, и второй вызов не должен завести второго.
    private var isConnecting = false
    @Published private(set) var log: [LogEntry] = []

    /// Набранный номер — всегда в том виде, в котором он уйдёт на сервер.
    ///
    /// Нормализация стоит в `didSet`, а не в момент звонка, и это принципиально:
    /// оператор должен видеть в поле ровно то, что уйдёт в INVITE. Номер
    /// приезжает из CRM человеческим — `+7 (918) 000-11-22`, — и если чистить
    /// его молча при отправке, в поле останется одно, а позвонит другое.
    ///
    /// Ограничение на длину тоже здесь: 32 знака — это больше любого реального
    /// добавочного и международного номера вместе с плюсом, а вставка целой
    /// страницы в поле набора не должна превращаться в попытку позвонить.
    @Published var dialedNumber: String = "" {
        didSet {
            let normalized = String(DialedNumber.normalized(dialedNumber).prefix(32))
            // Присваиваем только когда есть что менять: `didSet` сработает
            // повторно, и без проверки это был бы бесконечный цикл.
            if normalized != dialedNumber { dialedNumber = normalized }
        }
    }

    /// Где мы сейчас в истории набора. `nil` — не в ней.
    var dialHistoryIndex: Int?
    /// Что было набрано до того, как оператор полез стрелкой в историю.
    var dialHistoryDraft: String = ""

    @Published private var agent: SIPUserAgent?
    private var eventPump: Task<Void, Never>?

    /// Нужен ли мастер первоначальной настройки прямо сейчас (этап 9).
    ///
    /// Считается один раз при запуске и дальше меняется только мастером и
    /// сбросом машины: окно стоит до панели, и решение «показывать» не должно
    /// передумывать под ним.
    ///
    /// Отдельно от `settings.firstRun`, хотя значение то же. Причина в
    /// черновике: пока открыто «Управление», правки настроек придержаны
    /// (`isHoldingSettingsWrites`), и мастер, читающий признак прямо из настроек,
    /// зависел бы от того, сохранил ли администратор окно. Здесь — то, что
    /// приложение делает сейчас, а не то, что записано на диск.
    @Published var firstRun: FirstRunStage = .passed

    init() {
        // До `load()`: тот на отсутствующем файле возвращает умолчания, и после
        // него «первый запуск» от «файл испорчен» уже не отличить.
        let hadSettingsFile = SettingsStore.fileExists
        let storedVersion = SettingsStore.storedSchemaVersion()
        settings = SettingsStore.load()

        // Правило показа: файла не было — мастер с начала. Файл был — верим
        // тому, что в нём записано, а записано там `.passed` у всех, кто
        // обновился со прежних версий.
        firstRun = hadSettingsFile ? settings.firstRun : .needed
        openLogFileIfNeeded()
        if let note = SettingsStore.loadNote {
            append(level: .warning, message: note)
        }
        // После журнала: открытие истории пишет в него свой исход, включая
        // «база была повреждена».
        openHistoryIfNeeded()

        // Запуск всегда начинается с закрытого режима, чем бы ни закончился
        // предыдущий: открытость нигде не сохраняется, и это решение, а не
        // упущение.
        adminAccess.restore(credential: settings.admin.credential)

        // Наблюдатель `settings` в `init` не срабатывает, поэтому мигрированный
        // файл сам собой не перезапишется. Записываем сразу: иначе профиль,
        // полученный из старой учётки, получал бы при каждом запуске новый
        // идентификатор — и «активный профиль» указывал бы каждый раз на другой.
        if let storedVersion, storedVersion < AppSettings.currentSchemaVersion {
            persistSettings()
            // Что именно произошло, зависит от файла: старая единственная
            // учётка становится профилем, а файл, у которого профили уже были,
            // просто получает новый номер схемы. Обещать первое в обоих случаях
            // нельзя — журнал читают как свидетельство, а не как приветствие.
            append(
                level: .info,
                message: settings.profiles.profiles.count == 1
                    ? "настройки переведены в схему \(AppSettings.currentSchemaVersion): учётка стала профилем"
                    : "настройки переведены в схему \(AppSettings.currentSchemaVersion): профилей \(settings.profiles.profiles.count)"
            )
        }
    }

    // MARK: - Файловый журнал

    /// Журнал в файле. nil, когда выключен настройками.
    ///
    /// Живёт рядом с журналом в памяти, а не вместо него: на панели нужен
    /// короткий взгляд на последние строки, а в файле — подробности, по которым
    /// потом разбирают жалобу.
    private(set) var logFile: LogFile?

    private func openLogFileIfNeeded() {
        guard settings.logFile.isEnabled else {
            logFile = nil
            return
        }
        logFile = LogFile(settings: settings.logFile.storage)
    }

    /// Каталог журнала — для кнопки «Показать в Finder».
    var logDirectory: URL { AppSettings.LogFileSettings.directory }

    /// Собирает архив для поддержки: журнал плюс сведения о сборке и системе.
    ///
    /// Возвращает путь готового файла. Секреты в справку не попадают: маскирование
    /// журнала на неё не распространяется, и класть туда лишнее нельзя.
    /// - Parameter destination: куда положить архив. По умолчанию — рядом с
    ///   журналом, как делает менеджерская кнопка «Собрать логи». Раздел
    ///   «Обслуживание» передаёт сюда место, выбранное администратором, и
    ///   упаковка при этом остаётся одна: второй способ собрать архив означал
    ///   бы, что однажды в поддержку уедет не то, что мы думаем.
    ///
    /// Асинхронный, потому что синхронным он держал главный актор всё время
    /// сборки: `flush` заходит на очередь журнала, а сама упаковка запускает
    /// `ditto` и ждёт его завершения. Оператор нажимает эту кнопку тогда, когда
    /// у него уже что-то не работает, и замершее в ответ приложение — худший из
    /// возможных ответов.
    func makeSupportArchive(to destination: URL? = nil) async throws -> URL {
        let target = destination
            ?? logDirectory.appendingPathComponent(SupportArchive.suggestedName())
        let logFile = logFile
        let summary = supportSummary
        let historyStatus = historyStore?.writeStatus
        let historyFile = historyStore?.fileURL
        // Настройки снимаются здесь, на главном потоке, а не внутри очереди:
        // они читаются из модели, а модель живёт только тут.
        var settingsExtras = portableSettingsJSON.map { ["settings.json": $0] } ?? [:]
        // Что менялось за сеанс и что сейчас — сеть, звук, файлы профиля, как
        // в Windows и Linux 1.0.8.
        settingsExtras["runtime-history.txt"] = Data(runtimeDiagnostics.historyText.utf8)
        settingsExtras["runtime-status.txt"] = Data(runtimeDiagnostics.statusText.utf8)
        settingsExtras["profile-files.txt"] = Data(SettingsStore.filesStatus().utf8)
        let sessionExtras = settingsExtras

        return try await withCheckedThrowingContinuation { continuation in
            Self.archiveQueue.async {
                continuation.resume(with: Result {
                    let flushed = logFile?.flush() ?? true
                    let extras = sessionExtras.merging(
                        Self.supportExtras(
                            logFile: logFile,
                            logFlushed: flushed,
                            historyStatus: historyStatus,
                            historyFile: historyFile
                        )
                    ) { current, _ in current }
                    return try SupportArchive.make(
                        logs: logFile?.files() ?? [],
                        summary: summary,
                        extras: extras,
                        destination: target
                    )
                })
            }
        }
    }

    /// Очередь сборки архива: и журнал, и внешний архиватор блокируют надолго.
    private static let archiveQueue = DispatchQueue(label: "com.elite.EliteSIP.support-archive")

    private var supportSummary: String {
        // не переводится: шапка архива для поддержки — то же техническое
        // свидетельство, что и журнал под ней, и читают их вместе.
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "—"
        let system = ProcessInfo.processInfo.operatingSystemVersionString
        let codecs = settings.audio.prefersWideband ? "широкая полоса" : "только G.711"
        return [
            "EliteSIP \(version) (\(build))",
            system,
            "транспорт: \(settings.account.transport.protocolName)",
            "кодеки: \(codecs)",
            "уровень на экране: \(settings.minimumLogLevel.rawValue)",
            "уровень в файле: \(settings.logFile.minimumLevel.rawValue)",
            "линий сейчас: \(lines.count)",
        ].joined(separator: "\n")
    }

    // MARK: - Учётная запись

    var isConnected: Bool { registration.isRegistered }

    /// Поднят ли агент. Нужен автоподключению: сам `agent` приватный, и знать о
    /// нём снаружи надо ровно одно — существует он или нет.
    var isAgentRunning: Bool { agent != nil }

    var isBusy: Bool {
        switch registration {
        case .registering, .unregistering: true
        default: false
        }
    }

    var canConnect: Bool {
        settings.account.isUsable && !settings.sipPassword.isEmpty && agent == nil
    }

    /// Чего не хватает, чтобы подключиться.
    ///
    /// `nil` — не хватает не человеку, а обстоятельствам: сети, серверу,
    /// времени. Такое чинится само, и говорить об этом оператору нечего.
    ///
    /// Появилось вместе с автоподключением: пока в панели была кнопка
    /// «Подключить», её неактивность сама была сообщением. Кнопки нет, и
    /// «Не подключено» без причины оставляет человека гадать.
    ///
    /// Обе подписи — про настройку, а не про действие оператора. Пароль от
    /// добавочного вписывает администратор в «Управлении», и просить его у
    /// того, кто сел за машину, приложение не должно: он его не знает.
    var setupHint: String? {
        guard case .idle = registration else { return nil }
        if !settings.account.isUsable {
            return NSLocalizedString("Нет учётной записи", comment: "подсказка в шапке панели")
        }
        if settings.sipPassword.isEmpty {
            return NSLocalizedString("Профиль без пароля", comment: "подсказка в шапке панели")
        }
        return nil
    }

    var registrationTitle: String {
        switch registration {
        case .idle: setupHint ?? NSLocalizedString("Не подключено", comment: "состояние регистрации")
        case .registering: NSLocalizedString("Подключение…", comment: "состояние регистрации")
        case .registered: NSLocalizedString("На линии", comment: "состояние регистрации")
        case .unregistering: NSLocalizedString("Отключение…", comment: "состояние регистрации")
        case .failed(let reason, _): reason
        }
    }

    /// Вторая строка в бейдже. Держится короткой: панель узкая, и Contact
    /// целиком всё равно виден в диагностике и в журнале.
    var registrationDetail: String? {
        switch registration {
        case .registered(let expiresAt, _):
            String(
                format: NSLocalizedString("до %@", comment: "срок продления регистрации"),
                TimeText.short.string(from: expiresAt)
            )
        case .failed(_, let retryAt):
            retryAt.map {
                String(
                    format: NSLocalizedString("повтор в %@", comment: "время следующей попытки"),
                    TimeText.short.string(from: $0)
                )
            }
        default:
            nil
        }
    }

    // MARK: - Подключение

    func connect() async {
        guard agent == nil, !isConnecting else { return }
        isConnecting = true
        defer { isConnecting = false }

        let account = settings.account
        guard account.isUsable else {
            append(level: .error, message: "не заданы номер или домен")
            return
        }

        // Пароль лежит в самом профиле, рядом с номером и доменом: брать его
        // больше неоткуда, и ждать его появления не нужно.
        let password = settings.sipPassword
        guard !password.isEmpty else {
            append(level: .error, message: "у профиля не задан пароль")
            return
        }

        if account.transport == .tls && settings.acceptsAnyTLSCertificate {
            append(
                level: .warning,
                message: "TLS без проверки сертификата — только для лаборатории"
            )
        }

        var remote = account.signalingEndpoint
        if account.transport == .udp {
            serverAddresses = await SIPHostResolver.ipv4Addresses(of: remote.host)
            guard agent == nil else { return }
            if serverAddresses.count > 1 {
                let address = serverAddresses[serverAddressIndex % serverAddresses.count]
                append(
                    level: .info,
                    message: "сервер \(remote.host): адрес \(serverAddressIndex % serverAddresses.count + 1) из \(serverAddresses.count) — \(address)"
                )
                remote = SIPEndpoint(host: address, port: remote.port)
            }
        } else {
            serverAddresses = []
        }

        let channel = NetworkSIPTransport(
            remote: remote,
            transport: account.transport,
            tlsTrust: settings.acceptsAnyTLSCertificate ? .acceptAnyCertificateInsecurely : .system,
            serverName: account.domain
        )

        // Стук нужен только удалённому рабочему месту, и решает это профиль:
        // поле «Рабочее место», а если оно оставлено на «по адресу сервера» —
        // сам адрес. Подробности и почему это не защита — docs/remote-access.md.
        let site = settings.profiles.active.site
        let knocker = PortKnocker.forServer(
            account.signalingEndpoint.host,
            site: site,
            sequence: settings.portKnock
        ) { [weak self] level, message in
            Task { @MainActor in self?.append(level: level, message: message) }
        }

        refreshScreening()
        let screening = self.screening
        let agent = SIPUserAgent(
            account: account,
            credentials: DigestAuthentication.Credentials(
                username: account.effectiveAuthUsername,
                password: password
            ),
            channel: channel,
            screenIncoming: { number, name, queue in screening.withLock { $0 }?(number, name, queue) },
            pathOpener: knocker
        )
        self.agent = agent

        append(
            level: .info,
            message: "подключение к \(account.signalingEndpoint) по \(account.transport.protocolName)"
        )
        // Одна строка в журнале, не в интерфейсе: сотруднику про стук знать не
        // надо, а тому, кто разбирает жалобу «не регистрируется», надо в первую
        // очередь. Пишется и отсутствие стука тоже: «почему не стучим» —
        // ровно тот же вопрос, и раньше ответом на него было молчание.
        let because = PortKnockPolicy.explanation(
            serverHost: account.signalingEndpoint.host,
            site: site
        )
        if knocker != nil {
            append(
                level: .info,
                message: "стук перед регистрацией (\(because)), "
                    + "первая попытка через \(Int(settings.portKnock.estimatedDuration.seconds)) с"
            )
        } else if PortKnockPolicy.needsKnocking(
            serverHost: account.signalingEndpoint.host, site: site
        ) {
            // Стучать надо, а нечем: последовательность пуста. Это осознанное
            // выключение из файла настроек, и выглядеть оно должно именно так,
            // а не как «профиль офисный».
            append(level: .warning, message: "стук выключен настройкой, хотя \(because)")
        } else {
            append(level: .debug, message: "стука нет (\(because))")
        }

        // Ответ на чужой повторный INVITE собирает приложение: это удержание с
        // той стороны, смена кодека или переброс медиа на другой адрес — всё
        // то, о чём SIPCore не знает и знать не должен.
        await agent.setMediaRenegotiator { [weak self] callID, offer in
            guard let self else { return nil }
            return await renegotiateMedia(on: callID, offer: offer)
        }

        let events = agent.events
        eventPump = Task { [weak self] in
            for await event in events {
                self?.handle(event)
            }
        }

        await agent.start()
    }

    /// Версия, скачанная и ждущая установки (M7h), — или `nil`.
    ///
    /// Живёт в модели, а не в самом `UpdateService`, по одной причине: панель
    /// уже наблюдает модель, и заводить ради одной строки второй наблюдаемый
    /// объект и путь до него из вью — дороже, чем провести значение сюда.
    ///
    /// Смысл её в том, чтобы состояние «обновление готово» существовало не
    /// только в момент показа окна. Между предложениями раз в полчаса рабочее
    /// место иначе выглядит так, будто ничего не происходит.
    @Published private(set) var updateReadyVersion: String?

    /// Зовёт `UpdateService`. Публикация состояния, а не команда: устанавливать
    /// по этому пути ничего нельзя.
    func noteUpdateReady(_ version: String?) {
        guard updateReadyVersion != version else { return }
        updateReadyVersion = version
    }

    /// Идёт ли ручная проверка «Проверить сейчас» — кнопка в «Диагностике».
    @Published private(set) var isCheckingForUpdates = false

    /// Итог последней ручной проверки: «обновлений нет», текст ошибки или
    /// найденная версия. `nil`, пока не проверяли или проверка идёт сейчас.
    @Published private(set) var updateCheckResult: String?

    /// Зовёт `UpdateService`, тем же путём, что `noteUpdateReady`.
    func noteUpdateCheckState(checking: Bool, result: String?) {
        isCheckingForUpdates = checking
        updateCheckResult = result
    }

    /// Идёт ли ручная проверка предустановок и чем кончилась прошлая.
    ///
    /// Отдельно от обновлений, хотя выглядит так же: линии разные и отвечают
    /// разное. «Настройки уже свежие» и «новой версии нет» — два разных ответа
    /// на два разных вопроса, и сводить их в одну строку значило бы врать
    /// половине спрашивающих.
    @Published private(set) var isCheckingPresets = false
    @Published private(set) var presetCheckResult: String?

    func notePresetCheckState(checking: Bool, result: String?) {
        isCheckingPresets = checking
        presetCheckResult = result
    }

    /// Отключаться в разговоре нельзя.
    ///
    /// Снятие регистрации закрывает диалоги: кнопка «Отключить» рядом с бейджем
    /// кладёт трубку клиенту, и отменить это нечем. Соседство с индикатором
    /// делает промах особенно дешёвым, а последствия — нет. Требование M6b.
    ///
    /// Выйти из приложения это не мешает: выход спрашивает подтверждение и
    /// отключается принудительно, то есть вслух.
    var canDisconnect: Bool { lines.isEmpty }

    func disconnect(force: Bool = false) async {
        guard force || canDisconnect else {
            append(level: .warning, message: "отключение недоступно: идёт разговор")
            callStatus = NSLocalizedString("Сначала завершите разговор", comment: "состояние линии")
            return
        }

        guard let agent else {
            teardownAllLines()
            return
        }
        self.agent = nil
        // Агент сначала кладёт трубку на КАЖДОЙ линии, пока транспорт ещё жив,
        // и только потом снимает регистрацию. Порядок важен ровно так же, как
        // в M6b, только линий теперь до трёх.
        await agent.stop()
        eventPump?.cancel()
        eventPump = nil
        teardownAllLines()
        registration = .idle
        append(level: .info, message: "отключено")
    }

    /// Снимает регистрацию при сбросе машины — сразу, не дожидаясь ответа АТС.
    ///
    /// Сброс стирает настройки, а агент держит свою копию учётной записи в
    /// памяти: до 0.1.58 он переживал сброс и продолжал обновлять REGISTER и
    /// принимать INVITE. Отозванный ноутбук получал лиды из очереди под старым
    /// номером до выхода из приложения, а перепривязанный к новому номеру
    /// оставался зарегистрирован старым — `connect()` молчит, пока агент жив.
    ///
    /// Агент и насос событий отцепляются здесь же, синхронно: мастер после
    /// сброса может поднять новую регистрацию раньше, чем старая снимется, и
    /// события уходящего агента не должны перекрыть её состояние. Само снятие
    /// (REGISTER с `Expires: 0`) идёт следом, по учётке, которую агент держит
    /// в памяти. Линий здесь нет — сброс разрешён только без них.
    func dropRegistrationForReset() {
        isOfflineByChoice = false
        isReconnectPending = false
        guard let agent else { return }
        self.agent = nil
        eventPump?.cancel()
        eventPump = nil
        teardownAllLines()
        registration = .idle
        append(level: .info, message: "сброс: регистрация на АТС снимается")
        Task { await agent.stop() }
    }

    /// Следующий адрес АТС из DNS, если по текущему регистрация осталась без ответа.
    func failOverServerAddressIfSilent() async {
        guard let agent, await agent.lastRegistrationFailure == nil,
              canDisconnect, serverAddresses.count > 1
        else { return }
        serverAddressIndex = (serverAddressIndex + 1) % serverAddresses.count
        consecutiveRegistrationFailures = 0
        append(level: .warning, message: "сервер не ответил — пробую следующий адрес из DNS")
        // не переводится: событие журнала машины Spark
        ClientEventLog.shared.noteConnection("Переподключение: сервер не ответил, следующий адрес из DNS")
        await reconnect()
    }

    func reconnect() async {
        guard canDisconnect else {
            append(level: .warning, message: "переподключение недоступно: идёт разговор")
            callStatus = NSLocalizedString("Сначала завершите разговор", comment: "состояние линии")
            return
        }
        await disconnect()
        await connect()
    }

    /// Взводит и снимает признак затянувшегося подключения.
    ///
    /// Задача пересоздаётся на каждой смене состояния, а не заводится один раз:
    /// регистрация повторяется с backoff, и вторая попытка обязана отсчитывать
    /// свои две секунды заново — иначе после первого же долгого подключения
    /// надпись висела бы до конца сеанса.
    private func noteRegistrationChanged() {
        registrationSlowTask?.cancel()
        registrationSlowTask = nil

        SessionHealth.noteRegistration(registration)
        switch registration {
        case .registered: ClientEventLog.shared.noteRegistration(.registered)
        case .failed(let reason, _): ClientEventLog.shared.noteRegistration(.failed(reason: reason, code: nil))
        case .idle: ClientEventLog.shared.noteRegistration(.unregistered(byOperator: isOfflineByChoice))
        default: break
        }

        switch registration {
        case .registered: consecutiveRegistrationFailures = 0
        case .failed: noteRegistrationFailed()
        default: break
        }

        guard case .registering = registration else {
            isRegistrationSlow = false
            return
        }

        isRegistrationSlow = false
        registrationSlowTask = Task { [weak self] in
            try? await Task.sleep(Self.slowRegistrationDelay)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, case .registering = registration else { return }
                isRegistrationSlow = true
            }
        }
    }

    private func handle(_ event: SIPUserAgent.Event) {
        switch event {
        case .registration(let state):
            registration = state

        case .log(let level, let message):
            append(level: level, message: message)

        case let .screened(callID, number, name, status):
            beginHistory(lineID: callID, direction: .incoming, number: number, displayName: name)
            let reason = String(
                format: NSLocalizedString("Спам (%d)", comment: "причина отклонённого фильтром звонка в истории"),
                status
            )
            finishHistory(lineID: callID, reason: reason, outcome: .filtered)

        case .incomingCall(let call):
            if lines.isEmpty {
                handle(incoming: call)
            } else {
                Task { [weak self] in await self?.admitAfterStaleLines(call) }
            }

        case .unsupportedRequest(let method):
            append(level: .info, message: "запрос \(method.rawValue) отклонён: ещё не поддерживается")

        case .channelClosed(let reason):
            Task { [weak self] in await self?.handleChannelClosed(reason: reason) }
        }
    }

    // MARK: - Линии

    enum CallPhase: Equatable {
        case idle
        case dialing
        case ringing
        /// Нам звонят, окно на экране, решение за оператором.
        case incoming
        case active
        case ending
    }

    /// Одна линия оператора: сигнализация, медиа и всё, что про неё видно.
    ///
    /// Структура, а не класс, и ровно по той же причине, по которой модель
    /// осталась `ObservableObject`: панель перерисовывается по изменению
    /// опубликованного свойства, а класс внутри массива менялся бы молча —
    /// линия уехала бы на удержание, а кнопки остались прежними.
    struct CallLine: Identifiable {

        /// Call-ID. Им линия адресуется в `SIPCore`, и другого ключа у неё нет.
        let id: String
        let isOutgoing: Bool
        var peer: String

        /// Имя собеседника, как его прислал сервер. В шапке панели оно идёт
        /// крупным планом, а номер — мелким: оператор работает с человеком, а
        /// не с цифрами.
        var displayName: String?

        /// Про что этот вызов — тот же разбор, по которому окно входящего
        /// решает, что показать. `nil` у исходящих: там про что вызов, знает
        /// сам оператор, он его и набрал.
        ///
        /// Хранится на линии, а не пересчитывается в шапке, по двум причинам.
        /// Разбор опирается на настройки — подписи раздач и свой добавочный,
        /// — а те правятся посреди разговора, и заголовок менялся бы под
        /// оператором. И `From` после ответа уже недоступен: линия помнит
        /// только то, что в неё положили.
        var subject: IncomingCallSubject?

        /// Момент соединения. Ставится сам при переходе в разговор — иначе
        /// пришлось бы помнить об этом в трёх местах, откуда фаза меняется.
        var connectedAt: Date?

        var phase: CallPhase {
            didSet {
                if phase == .active, connectedAt == nil { connectedAt = Date() }
            }
        }

        var status: String = ""

        /// Прозвучал ли уже сигнал подключения. Ставится однажды и не
        /// сбрасывается: повторный ответ, удержание и возврат на линию
        /// сигналом не считаются. См. `signalConnectionIfNeeded`.
        var didSignalConnection = false

        /// Линия, ради которой заведена эта консультация. У обычной — nil.
        var consultsLine: String?

        var media: MediaSession?

        /// Звуковая карта для этой линии ещё открывается.
        ///
        /// Разговор при этом уже идёт и показан: время ответа, отбой и экран
        /// не ждут драйвера. Удержание, DTMF, перевод и конференция на это
        /// время недоступны — им нечем звучать.
        var isMediaStarting = false

        /// Разговор идёт без микрофона: клиента слышно, а оператора — нет.
        var isMicrophoneMissing = false

        /// Последнее описание медиа, которое мы отправили по этой линии —
        /// предложение или ответ. Из него строится повторное предложение: порт,
        /// кодеки и ключ SRTP обязаны в нём остаться прежними.
        var localDescription: SessionDescription?

        var isOnHold = false
        var isRemotelyHeld = false
        var isRenegotiating = false
        var sentDTMF = ""
        var isTransferring = false

        /// Чем закончился перевод, если он закончился успехом.
        ///
        /// Наша нога после успешного REFER завершается сразу, и обычная причина
        /// окончания («завершён») стёрла бы единственное подтверждение оператору.
        var transferOutcome: String?

        var isConferenceCommandPending = false
        var isConferenceCommandSent = false

        /// Перевод отдан серверу макросом — фич-кодом тонами, а не `REFER`.
        ///
        /// Отдельно от `isTransferring`: тот означает «наш REFER в пути» и
        /// гасит кнопки до ответа сервера, а здесь ответа не будет вовсе —
        /// Asterisk выполняет фичу внутри `Dial` и отдельного SIP-события не
        /// шлёт. Поэтому признак односторонний: он говорит «команда перевода
        /// ушла в RTP», и большего приложение не знает.
        ///
        /// Нужен истории: пометка «перевод» в записи ставится по нему через
        /// `noteHistory`.
        var didSendTransferMacro = false

        var negotiatedCodec: AudioCodec?
        var audioRoute: AudioRoute?
        var echoCancellationActive: Bool?
        var remoteAudioView: RTCPSession.RemoteView?

        /// Короткая подпись для списка линий.
        var title: String {
            peer.isEmpty ? NSLocalizedString("линия", comment: "линия без номера в списке") : peer
        }
    }

    /// Линии в порядке появления. Первая — разговор, дальше консультация и
    /// третий участник конференции.
    @Published private(set) var lines: [CallLine] = [] {
        // Самопроверка уступает звонку сразу, как только появилась линия, а не
        // когда звонок заберёт тракт: иначе она продолжала бы считать секунды
        // записи, которой уже нет, а входящий начинался бы с чужой обработкой.
        didSet { if oldValue.isEmpty, !lines.isEmpty { cancelVoiceSelfTest() } }
    }

    /// Линия, которой принадлежит звук. Остальные стоят на удержании и
    /// аудиотракта не держат: микрофон, выход и обработка голоса у оператора
    /// одни на всех.
    @Published private(set) var activeLineID: String?

    @Published private(set) var callStatus: String = ""

    private var callTasks: [String: Task<Void, Never>] = [:]

    /// Открытие звуковой карты по линиям — отдельно от сигнализации.
    ///
    /// Ключ — Call-ID: снятая линия отменяет именно свой запуск, и опоздавший
    /// запуск по чужому или уже завершённому звонку звук не забирает.
    private var mediaStartTasks: [String: Task<Void, Never>] = [:]

    /// Задачи восстановления звука по линиям (живут в `AppModel+AudioRecovery.swift`).
    var audioRecoveryTasks: [String: Task<Void, Never>] = [:]
    /// Дедлайны 12-секундного окна ответа SIP 486 во время восстановления звука (uptime ns).
    var audioRecoveryDeadlines: [String: UInt64] = [:]
    /// Остаток окна SIP 486, если линия завершилась при ещё зависшем открытии устройства.
    var hungAudioRoutingDeadline: UInt64?
    /// Задачи снятия краткой подписи «Готово. Звук восстановлен».
    var audioRecoveryDoneTasks: [String: Task<Void, Never>] = [:]
    /// Ожидающие уведомления об изменении каталога CoreAudio (для возврата с запасного звука).
    var audioCatalogWaiters: [UUID: (continuation: CheckedContinuation<Void, Never>, timeout: Task<Void, Never>)] = [:]
    /// Была ли в этом сеансе отправлена активная тревога `audio: warning` в Spark.
    var headsetAlertActive = false
    /// Отправлялось ли в этом сеансе подтверждение `audio: info` (снимает тревогу в Spark от прошлых звонков/запусков).
    var headsetHealthyReportedInSession = false

    /// Звук активной линии ещё открывается.
    var isActiveMediaStarting: Bool { activeLine?.isMediaStarting ?? false }

    var activeLine: CallLine? {
        guard let activeLineID else { return nil }
        return lines.first { $0.id == activeLineID }
    }

    private func index(of lineID: String) -> Int? {
        lines.firstIndex { $0.id == lineID }
    }

    func line(_ lineID: String) -> CallLine? {
        index(of: lineID).map { lines[$0] }
    }

    /// Единственное место, где меняется линия.
    ///
    /// Отсюда же история узнаёт про ответ, перевод и конференцию — сравнением
    /// состояния до и после. Тот же приём, что у маскирования секретов в
    /// журнале: пока путь один, забыть отметить событие можно только вместе с
    /// самим событием.
    func mutate(_ lineID: String, _ body: (inout CallLine) -> Void) {
        guard let index = index(of: lineID) else { return }
        let before = lines[index]
        body(&lines[index])
        noteHistory(before: before, after: lines[index])
        signalConnectionIfNeeded(at: index)
    }

    /// Сигнал подключения — один раз на звонок, когда разговор состоялся.
    ///
    /// Здесь, в `mutate`, а не в местах ответа, по той же причине, что и
    /// история: «разговор» складывается из двух событий в разном порядке.
    /// У входящего звук поднимается до 200 OK, а фаза приходит следом; у
    /// исходящего 200 OK бывает раньше звука, а с ранним медиа — позже.
    /// Сигнал звучит на втором из двух, каким бы оно ни было, — то есть после
    /// успешного запуска звука, как у Windows (`PhoneService.MarkAnswered`).
    ///
    /// Отметка ставится и фоновой линии, но звучит только активная: линия,
    /// соединившаяся в фоне, при переключении на неё уже не «подключилась», и
    /// сигнал на смене линии был бы ложным.
    private func signalConnectionIfNeeded(at index: Int) {
        let line = lines[index]
        guard !line.didSignalConnection, line.phase == .active, line.media != nil else { return }
        lines[index].didSignalConnection = true
        guard line.id == activeLineID, !line.isOnHold, settings.ringtone.callSoundsEnabled else { return }
        // В тракт разговора: `NSSound` поверх работающей обработки голоса
        // система приглушает до неслышного. Запасной путь — если тракт уже
        // не у этой линии.
        if line.media?.playCue(CallSounds.connectedCue) != true {
            callSounds.playConnected(outputDeviceUID: settings.audio.outputDeviceUID)
        }
    }

    /// Строка состояния показывает активную линию.
    ///
    /// Отдельным хранимым свойством, а не вычисляемым по линии: последняя
    /// причина («занято», «переведён на 601») обязана пережить саму линию —
    /// иначе оператор не увидит, чем кончился звонок.
    ///
    /// `echo` нужен консультационному переводу: REFER уходит по исходной линии,
    /// а оператор в этот момент слушает консультационную, и без него нажатие
    /// «Соединить» не отвечает ничем.
    func setStatus(_ text: String, on lineID: String, echo: Bool = false) {
        mutate(lineID) { $0.status = text }
        if echo || lineID == activeLineID { callStatus = text }
    }

    // Что видно про активную линию. Панель узкая и показывает одну линию
    // целиком; список остальных — отдельной полосой.
    var callPhase: CallPhase { activeLine?.phase ?? .idle }
    var callPeer: String { activeLine?.peer ?? "" }
    var isInCall: Bool { !lines.isEmpty }

    /// Уровень окон приложения: поверх чужих — в разговоре всегда, в покое по
    /// выбору «Поверх всех окон».
    ///
    /// Один на все окна, а не только на экран вызова: иначе поднятая панель
    /// перекрывала свои же историю и настройки, и достать их из-под неё было
    /// нечем. На одном уровне окна ведут себя между собой как обычно — сверху
    /// то, по которому щёлкнули.
    var windowLevel: NSWindow.Level {
        isInCall || settings.panelAlwaysOnTop ? .floating : .normal
    }
    var isOnHold: Bool { activeLine?.isOnHold ?? false }
    var isRemotelyHeld: Bool { activeLine?.isRemotelyHeld ?? false }
    /// Кнопка микрофона — общая для всех линий и для покоя, см.
    /// `AudioSettings.microphoneMuted`.
    var isMicrophoneMuted: Bool { settings.audio.microphoneMuted }
    var isRenegotiating: Bool { activeLine?.isRenegotiating ?? false }
    var isTransferring: Bool { lines.contains { $0.isTransferring } }
    var isConferenceCommandSent: Bool { activeLine?.isConferenceCommandSent ?? false }
    var sentDTMF: String { activeLine?.sentDTMF ?? "" }
    var negotiatedCodec: AudioCodec? { activeLine?.negotiatedCodec }
    var audioRoute: AudioRoute? { activeLine?.audioRoute }
    var echoCancellationActive: Bool? { activeLine?.echoCancellationActive }
    var remoteAudioView: RTCPSession.RemoteView? { activeLine?.remoteAudioView }

    private var media: MediaSession? { activeLine?.media }

    /// Окно входящего вызова вместе с защитой. Живёт здесь, а не в сцене:
    /// показывает его приезд INVITE, а не действие пользователя.
    let incomingCallPanel = IncomingCallPanel()
    let incomingPreviewPanel = IncomingCallPanel()
    private let ringtone = Ringtone()

    /// Тоны клавиш, сигналы подключения и отбоя.
    private let callSounds = CallSounds()

    /// Тон клавиши, набранной в поле номера.
    ///
    /// Только вне разговора: поле набора в разговоре не показывается, а тон
    /// поверх голоса собеседника был бы помехой, а не подтверждением.
    func playKeyTone(_ key: Character) {
        guard settings.ringtone.callSoundsEnabled, !isInCall else { return }
        callSounds.playKey(key, outputDeviceUID: settings.audio.outputDeviceUID)
    }

    /// Сигнал отбоя — когда кончился разговор, в котором оператор участвовал:
    /// состоявшийся или набранный им самим. Пропущенный и отклонённый входящий
    /// молчат: разговора не было, а рингтон и так замолк.
    private func playEndToneIfNeeded(for ended: [CallLine]) {
        guard wantsEndTone(for: ended) else { return }
        callSounds.playEnd(outputDeviceUID: settings.audio.outputDeviceUID)
    }

    private func wantsEndTone(for ended: [CallLine]) -> Bool {
        settings.ringtone.callSoundsEnabled
            && ended.contains(where: { $0.connectedAt != nil || $0.isOutgoing })
    }

    /// Играет ли рингтон по кнопке «Прослушать» в настройках.
    ///
    /// Отдельно от `ringtone.isPlaying`: тот не публикуется, а кнопке нужно
    /// перерисоваться в «Остановить» сразу.
    @Published private(set) var isRingtonePreviewPlaying = false

    /// Проиграть рингтон в настройках — тем же кодом и в то же устройство, что
    /// и на настоящем входящем.
    ///
    /// В разговоре и на живом входящем не работает: рингтон там занят делом,
    /// и предпрослушивание либо оборвало бы его, либо наложилось поверх.
    func startRingtonePreview() {
        guard !isInCall, incomingCall == nil else { return }
        ringtone.start(
            settings: settings.ringtone,
            outputDeviceUID: settings.audio.outputDeviceUID
        )
        isRingtonePreviewPlaying = ringtone.isPlaying
    }

    func stopRingtonePreview() {
        guard isRingtonePreviewPlaying else { return }
        ringtone.stop()
        isRingtonePreviewPlaying = false
    }

    var canTransfer: Bool {
        callPhase == .active && !isRenegotiating && !isTransferring && !isActiveMediaStarting
    }

    /// Можно ли завести консультационную линию.
    var canConsult: Bool {
        canTransfer && lines.count < SIPUserAgent.maximumLines && consultationLine == nil
    }

    /// Консультация, заведённая для какой-то из линий.
    var consultationLine: CallLine? {
        lines.first { $0.consultsLine != nil }
    }

    /// Готова ли консультация к соединению: обе линии на месте и разговор с
    /// адресатом уже идёт.
    var canCompleteConsultation: Bool {
        guard let consultation = consultationLine,
              consultation.phase == .active,
              let origin = consultation.consultsLine,
              let source = line(origin)
        else { return false }
        return source.phase == .active && !source.isTransferring
    }

    var hasTransferNumber: Bool { !normalizedTransferTarget.isEmpty }

    /// Номер перевода, приведённый к тому же виду, что и набранный.
    ///
    /// Раньше здесь вырезались только пробелы, и это закрывало половину беды:
    /// номер копируют из CRM вместе со скобками и дефисами, а они ломают
    /// разбор Request-URI так же. Правило одно на оба поля — иначе одна и та же
    /// вставка в панель работала бы, а в перевод нет.
    ///
    /// В отличие от набранного, это поле нормализуется при отправке, а не при
    /// вводе: оператор набирает номер перевода на слух под диктовку клиента, и
    /// цифры, исчезающие из-под курсора, сбивают сильнее, чем помогают.
    private var normalizedTransferTarget: String {
        DialedNumber.normalized(transferNumber)
    }

    var canStartConference: Bool {
        callPhase == .active
            && !isActiveMediaStarting
            && !isTransferring
            && !(activeLine?.isConferenceCommandPending ?? false)
            && !(activeLine?.isConferenceCommandSent ?? false)
            && settings.conference.isUsable
            && (media?.supportsTelephoneEvents ?? false)
    }

    /// Кодеки, которые предлагаем и на которые соглашаемся.
    ///
    /// Одно место на оба направления: разные списки в предложении и в ответе
    /// означали бы, что исходящий и входящий звонки звучат по-разному, а
    /// объяснить это оператору нечем.
    private var preferredCodecs: [AudioCodec] {
        settings.audio.prefersWideband ? SDPNegotiator.defaultCodecs : SDPNegotiator.narrowbandCodecs
    }

    private var mediaSecurityPolicy: MediaSecurityPolicy {
        settings.account.transport == .tls ? .sdesRequired : .none
    }

    // MARK: - Звонок

    func placeCall() async {
        guard canPlaceCall, hasDialedNumber else { return }
        incomingCallPanel.dismissNotice()
        await startOutgoingCall(to: dialedNumber, consultingFor: nil)
    }

    /// Общий путь исходящего звонка: и первого, и консультационного.
    @discardableResult
    private func startOutgoingCall(to number: String, consultingFor origin: String?) async -> Bool {
        guard let agent else { return false }

        // Спрашиваем у агента, а не считаем свои линии: место под линию он
        // занимает у себя, и решать, есть ли оно, тоже ему. Иначе под заведомо
        // отклонённый звонок успевает занять пару портов RTP.
        guard await agent.hasFreeLine else {
            append(level: .warning, message: "все линии заняты — новую не завести")
            callStatus = NSLocalizedString("Заняты все линии", comment: "состояние линии")
            return false
        }

        // Спрашиваем микрофон до набора: разрешение приходит асинхронно, и
        // просить его посреди установленного звонка поздно — в линию уже уйдёт
        // тишина, а причину по звуку не понять.
        guard await VoiceAudioEngine.requestMicrophoneAccess() else {
            append(level: .error, message: "нет доступа к микрофону — разрешите его в настройках системы")
            callStatus = NSLocalizedString("Нет доступа к микрофону", comment: "состояние линии")
            return false
        }

        // Устройства проверяются до набора, а не при подъёме звука.
        //
        // Разница для человека большая: отказ здесь — это надпись в панели и
        // ничего больше, а отказ после набора — это состоявшийся INVITE,
        // поднятая трубка на той стороне и разговор, в котором никто никого не
        // слышит.
        if let reason = missingAudioDeviceReason() {
            append(level: .error, message: "звонок не начат: \(reason.lowercased())")
            callStatus = reason
            return false
        }

        await claimHeadset()

        guard let address = await agent.mediaAddress else {
            append(level: .error, message: "неизвестен внешний адрес — нечего указать в SDP")
            return false
        }

        let prepared: (
            offer: SessionDescription,
            port: UInt16,
            reservation: RTPPortReservation
        )
        do {
            prepared = try MediaSession.makeOffer(
                localAddress: address,
                codecs: preferredCodecs,
                security: mediaSecurityPolicy
            )
        } catch {
            append(level: .error, message: "не удалось занять порт RTP: \(error.localizedDescription)")
            return false
        }

        let call = await agent.placeCall(to: number, offer: prepared.offer.encodedData)

        lines.append(CallLine(
            id: call.callID,
            isOutgoing: true,
            peer: number,
            phase: .dialing,
            status: NSLocalizedString("Набор…", comment: "состояние линии"),
            consultsLine: origin,
            localDescription: prepared.offer
        ))
        activeLineID = call.callID
        callStatus = NSLocalizedString("Набор…", comment: "состояние линии")
        applyAudioOwnership()
        append(level: .info, message: "звоню на \(number), RTP-порт \(prepared.port)")

        // Запись заводится на первом гудке, а не по факту разговора: звонок,
        // на который не ответили, — тоже история, и именно её чаще всего
        // ищут, когда вспоминают «я же ему набирал».
        //
        // SIP-логин исходящего остаётся пустым, и это не упущение. Мы набрали
        // номер; как называется этот extension на стороне FreePBX, из нашей
        // сигнализации не видно вовсе — 200 OK приходит без имени. Заполнит
        // поле синхронизация с EliteDash в M9, а до тех пор пусто честнее.
        beginHistory(
            lineID: call.callID,
            direction: .outgoing,
            number: number,
            role: origin == nil ? .primary : .consultation
        )

        callTasks[call.callID] = Task { [weak self] in
            for await event in call.events {
                await self?.handle(
                    call: event,
                    on: call.callID,
                    offer: prepared.offer,
                    reservation: prepared.reservation
                )
            }
        }
        return true
    }

    /// Кладёт трубку на активной линии.
    func hangUp() async {
        guard let activeLineID else { return }
        await hangUp(lineID: activeLineID)
    }

    func hangUp(lineID: String) async {
        guard let agent, line(lineID) != nil else { return }
        setStatus(NSLocalizedString("Завершение…", comment: "состояние линии"), on: lineID)
        mutate(lineID) { $0.phase = .ending }
        await agent.hangUp(callID: lineID)
    }

    /// Переключает звук на другую линию.
    ///
    /// Порядок обязателен: сначала активной становится новая линия и звук
    /// переезжает на неё, и только потом уходят оба повторных INVITE. Ждать
    /// ответа сервера, чтобы отдать звук, значит оставить оператора без обеих
    /// линий на время обмена.
    func switchLine(to lineID: String) async {
        guard !isSwitchingLines, lineID != activeLineID, let target = line(lineID) else { return }
        isSwitchingLines = true
        defer { isSwitchingLines = false }

        let previous = activeLineID
        activeLineID = lineID
        callStatus = target.status
        applyAudioOwnership()
        startLevelPolling()

        if let previous, line(previous)?.phase == .active {
            await setHold(true, on: previous)
        }
        if target.phase == .active {
            await setHold(false, on: lineID)
        }
    }

    /// Переключение уже идёт.
    ///
    /// Второе нажатие в этот момент — это два встречных повторных INVITE по
    /// одной линии, то есть 491 и застрявшее удержание. Оператор при быстром
    /// клике по полосе линий получал бы клиента, который остался в музыке
    /// ожидания, хотя на экране «Разговор».
    @Published private(set) var isSwitchingLines = false

    private func handle(
        call event: SIPCallEvent,
        on lineID: String,
        offer: SessionDescription,
        reservation: RTPPortReservation
    ) async {
        defer { refreshRingback() }
        switch event {
        case .state(let state):
            switch state {
            case .dialing:
                mutate(lineID) { $0.phase = .dialing }
                setStatus(NSLocalizedString("Набор…", comment: "состояние линии"), on: lineID)
            case .ringing:
                mutate(lineID) { $0.phase = .ringing }
                setStatus(NSLocalizedString("Гудки", comment: "состояние линии"), on: lineID)
            case .answered:
                mutate(lineID) { $0.phase = .active }
            case .ending:
                mutate(lineID) { $0.phase = .ending }
                setStatus(NSLocalizedString("Завершение…", comment: "состояние линии"), on: lineID)
            // Исходящий звонок входящим не бывает: это состояние принадлежит
            // другому потоку событий.
            case .incoming, .ended: break
            }

        case .earlyMedia(let body, _):
            startMedia(answerBody: body, offer: offer, reservation: reservation, on: lineID, early: true)

        case .answered(let body, _):
            startMedia(answerBody: body, offer: offer, reservation: reservation, on: lineID)

        case .failed(let status, let reason):
            reservation.release()
            append(level: .info, message: "звонок не состоялся: \(reason)")
            setStatus(reason, on: lineID)
            teardown(lineID: lineID, status: reason, outcome: .forFailure(status: status))

        case .ended(let reason):
            reservation.release()
            append(level: .info, message: "звонок завершён: \(reason)")
            if let media = line(lineID)?.media {
                append(level: .debug, message: "медиа: \(media.summary)")
                append(level: .info, message: "звук: \(media.processingSummary)")
            }
            teardown(lineID: lineID, status: line(lineID)?.transferOutcome ?? reason)
        }
    }

    /// `early` — SDP пришёл в 180/183, собеседник ещё не ответил.
    ///
    /// Раннее медиа поднимает ту же сессию, что и разговор, только с немым
    /// микрофоном и без перехода в «Разговор». Ответ потом не заводит звук
    /// заново, а продвигает уже звучащую сессию: гудки и первое «алло» идут
    /// одним потоком, без провала на открытии устройства.
    private func startMedia(
        answerBody: Data,
        offer: SessionDescription,
        reservation: RTPPortReservation,
        on lineID: String,
        early: Bool = false
    ) {
        do {
            let answer = try SessionDescription(parsing: answerBody)
            let negotiated = try SDPNegotiator.resolveAnswer(
                answer, toOffer: offer, supported: preferredCodecs
            )
            if let media = line(lineID)?.media {
                // Звук уже поднят ранним медиа. Кодек в ответе обязан совпасть
                // с ранним (RFC 3264 не даёт его менять без нового
                // предложения), но станции бывают разные: при несовпадении —
                // заново, иначе сессия проиграла бы чужой кодек шумом.
                do {
                    try media.renegotiate(to: negotiated)
                    if !early { promoteEarlyMedia(on: lineID) }
                    return
                } catch {
                    append(level: .warning, message: "ответ сменил параметры раннего медиа — звук поднимается заново")
                    mutate(lineID) { $0.media = nil }
                    // Остановка с ожиданием, а не `retire`: новая сессия встаёт
                    // на тот же локальный порт, объявленный в SDP, и сокет
                    // прежней обязан закрыться до неё. Случай редкий — станции
                    // кодек между 183 и 200 не меняют, — и секунда ожидания
                    // здесь дешевле звонка без звука.
                    mediaStartTasks.removeValue(forKey: lineID)?.cancel()
                    media.stopAfterPendingStart()
                }
            }
            startMedia(negotiated: negotiated, reservation: reservation, on: lineID, early: early)
        } catch {
            reportMediaFailure(error, on: lineID, early: early)
        }
    }

    /// Поднимает разговор по уже согласованным параметрам.
    ///
    /// Общая для обоих направлений часть: чем звонок кончился — нашим
    /// предложением или нашим ответом — звуку безразлично.
    ///
    /// Синхронно здесь только то, что не ждёт устройства: сессия, открытый
    /// порт и привязка к линии. Поэтому к возврату порт уже слушает, и 200 OK
    /// входящему можно слать сразу. Звуковая карта открывается отдельной
    /// задачей (`mediaStartTasks`): разговор показан и отбивается, даже если
    /// драйвер не ответил вовсе.
    private func startMedia(
        negotiated: NegotiatedMedia,
        reservation: RTPPortReservation,
        on lineID: String,
        early: Bool = false
    ) {
        // Звук открывает устройство — локальный гудок должен замолчать до
        // того, а не после: иначе он наложится на гудки станции.
        if early { callSounds.stopRingback() }
        let session: MediaSession
        do {
            append(
                level: .info,
                message: "медиа\(early ? " (раннее)" : ""): \(negotiated.security.isEncrypted ? "SRTP" : "RTP") \(negotiated.codec.sdpName) на \(negotiated.remoteAddress):\(negotiated.remotePort)"
            )

            session = try MediaSession(
                negotiated: negotiated,
                reservation: reservation,
                bus: voiceBus(),
                inputDeviceUID: settings.audio.inputDeviceUID,
                outputDeviceUID: settings.audio.outputDeviceUID,
                releasesDeviceWhenIdle: settings.audio.releasesDeviceWhenIdle,
                automaticGainControl: settings.audio.automaticGainControl,
                microphoneGain: Float(settings.audio.microphoneGain),
                playbackVolume: Float(settings.audio.playbackVolume),
                suppressesBackgroundVoices: settings.audio.backgroundVoiceSuppression,
                levelsReceive: settings.audio.receiveLeveling
            )
            // не переводится: строка журнала
            do {
                append(
                    level: .info,
                    message: "звук: голоса вокруг \(settings.audio.backgroundVoiceSuppression ? "приглушаются" : "не приглушаются")"
                        + (settings.audio.receiveLeveling ? ", громкость собеседника выравнивается" : "")
                )
            }
        } catch {
            reportMediaFailure(error, on: lineID, early: early)
            return
        }
        session.onDiagnostic = { [weak self] text in
            Task { @MainActor in self?.append(level: .debug, message: "звук: \(text)") }
        }
        // Отказ сокета или шифрования. Сигнализация при этом цела —
        // диалог живёт, кнопки работают, на экране «Разговор», — а звука
        // нет и не будет. Молчать об этом нельзя дважды: оператор решит,
        // что собеседник его игнорирует, а разбирающий жалобу не найдёт в
        // журнале ни одной зацепки.
        session.onTransportFailure = { [weak self] reason in
            Task { @MainActor in
                self?.append(level: .error, message: "медиа: \(reason)")
                self?.setStatus(AppModel.mediaFailureStatus, on: lineID)
            }
        }
        // Что собеседник видит про НАШ поток. Своя статистика на этот
        // вопрос не отвечает: собственный голос мы не слышим, и жалоба
        // «меня плохо слышно» иначе не проверяется ничем.
        session.onRemoteView = { [weak self] view in
            Task { @MainActor in
                self?.mutate(lineID) { $0.remoteAudioView = view }
                if view.fractionLost > 0.05 {
                    self?.append(
                        level: .warning,
                        message: "собеседник теряет наш звук: \(view.summary)"
                    )
                }
            }
        }
        session.onAudioEvent = { [weak self] event in
            Task { @MainActor in self?.handle(audio: event, on: lineID) }
        }
        // Линия могла уйти раньше: BYE или CANCEL расходится с 200 OK на
        // сети, и `teardown` успевает первым. Сессию с занятой парой портов
        // оставлять нельзя — её некому было бы остановить.
        guard line(lineID) != nil else {
            append(level: .warning, message: "линия снялась до подъёма звука — сессия закрыта")
            retire(session)
            return
        }
        // Прежняя сессия на этой же линии — повторный ответ по одному
        // Call-ID. Заменить её ссылкой значит потерять единственного, кто
        // мог бы её остановить.
        if let previous = line(lineID)?.media, previous !== session {
            append(level: .warning, message: "на линии уже был звук — прежняя сессия закрыта")
            mediaStartTasks.removeValue(forKey: lineID)?.cancel()
            retire(previous)
        }

        session.openTransport()

        // Ответ мог прийти, пока поднималось раннее медиа: тогда линия
        // уже в разговоре, и эту сессию надо сразу считать разговорной.
        let isEarly = early && line(lineID)?.phase != .active
        mutate(lineID) {
            $0.media = session
            $0.isMediaStarting = true
            $0.negotiatedCodec = negotiated.codec
            if !isEarly { $0.phase = .active }
        }
        applyAudioState(on: lineID)
        refreshRingback()
        if !isEarly {
            setStatus(NSLocalizedString("Разговор", comment: "состояние линии"), on: lineID)
        }

        mediaStartTasks[lineID] = Task { [weak self] in
            do {
                // Порт принадлежит вызову целиком (включая 183 -> 200 OK), поэтому
                // при сбое открытия карты транспорт и резервация остаются живыми.
                try await session.startAudioWithoutBlocking(keepTransportOnFailure: true)
                self?.mediaAudioStarted(session, on: lineID, early: early)
            } catch {
                guard let self, self.line(lineID)?.media === session else { return }
                self.mediaStartTasks.removeValue(forKey: lineID)
                let stillBeforeAnswer = self.line(lineID)?.phase != .active
                self.mutate(lineID) { $0.isMediaStarting = false }
                if stillBeforeAnswer {
                    self.reportMediaFailure(error, on: lineID, early: true)
                } else {
                    self.beginAudioRecovery(on: lineID, session: session, reason: self.describe(error))
                }
            }
        }
    }

    /// Звуковая карта открылась. Линия к этому моменту могла уйти или
    /// получить другую сессию — тогда эта уже снята `teardown`, и трогать
    /// экран ей нельзя: вернула бы прежний разговор поверх нового.
    private func mediaAudioStarted(_ session: MediaSession, on lineID: String, early: Bool) {
        guard line(lineID)?.media === session else { return }
        mediaStartTasks.removeValue(forKey: lineID)
        mutate(lineID) {
            $0.isMediaStarting = false
            $0.audioRoute = session.route
            $0.echoCancellationActive = session.usesEchoCancellation
            $0.isMicrophoneMissing = session.isMicrophoneUnavailable
        }
        if session.isMicrophoneUnavailable {
            setStatus(Self.microphoneMissingStatus, on: lineID)
        } else {
            noteHealthyHeadsetStart(deviceName: session.route.input?.name ?? primaryInputDeviceLabel())
            if !session.usesEchoCancellation {
                append(level: .warning, message: "звук без эхоподавления — через колонки собеседник услышит себя")
            }
        }
        applyAudioOwnership()
        startLevelPolling()
        refreshRingback()
        startMediaSummaries()
    }

    private func reportMediaFailure(_ error: Error, on lineID: String, early: Bool) {
        if early {
            // Раннее медиа — не разговор: гудки сыграет сам клиент, а звонок
            // пусть идёт своим чередом.
            append(level: .warning, message: "раннее медиа не поднялось: \(error.localizedDescription)")
            refreshRingback()
            return
        }
        append(level: .error, message: "медиа не поднялось: \(error.localizedDescription)")
        setStatus(NSLocalizedString("Ошибка звука", comment: "состояние линии"), on: lineID)
        Task { await hangUp(lineID: lineID) }
    }

    /// Ответ пришёл на линию, где уже открыта сессия раннего медиа.
    private func promoteEarlyMedia(on lineID: String) {
        mutate(lineID) { $0.phase = .active }
        applyAudioState(on: lineID)
        refreshRingback()
        if line(lineID)?.isMicrophoneMissing == true {
            setStatus(Self.microphoneMissingStatus, on: lineID)
        } else {
            setStatus(NSLocalizedString("Разговор", comment: "состояние линии"), on: lineID)
        }
        if let line = line(lineID), let media = line.media,
           !line.isMediaStarting, !media.isAudioActive {
            // не переводится: диагностическая причина для журнала Spark
            beginAudioRecovery(on: lineID, session: media, reason: "звуковая карта не открылась на раннем медиа")
        }
    }

    /// Локальный гудок: активная линия звонит, а станция своих гудков не дала.
    ///
    /// Гудки при исходящем звонке станции не обязаны: 180 Ringing без SDP
    /// означает «играй сам», и до 0.1.41 клиент не играл ничего — оператор
    /// слышал тишину и не понимал, идёт ли вызов. Когда станция отдаёт гудки
    /// сама (раннее медиа в 183), играют её гудки, а свой молчит.
    private func refreshRingback() {
        if let line = activeLine, line.phase == .ringing,
           line.media == nil || (!line.isMediaStarting && line.media?.isAudioActive != true) {
            callSounds.startRingback(outputDeviceUID: settings.audio.outputDeviceUID)
        } else {
            callSounds.stopRingback()
        }
    }

    // MARK: - Перевод

    /// Номер, на который переводим текущий разговор. Не переиспользуем
    /// `dialedNumber`: тот остаётся историей исходного набора и DTMF.
    @Published var transferNumber: String = ""
    @Published private(set) var isTransferEntryVisible = false

    /// Зачем открыто поле номера: слепой перевод или консультация.
    enum NumberEntry: Equatable {
        case blindTransfer
        case consultation
    }

    @Published private(set) var numberEntry: NumberEntry = .blindTransfer

    func showTransferEntry() {
        guard canTransfer else { return }
        numberEntry = .blindTransfer
        transferNumber = ""
        isTransferEntryVisible = true
    }

    func showConsultationEntry() {
        guard canConsult else { return }
        numberEntry = .consultation
        transferNumber = ""
        isTransferEntryVisible = true
    }

    func cancelTransferEntry() {
        guard !isTransferring else { return }
        isTransferEntryVisible = false
        transferNumber = ""
    }

    /// Слепой перевод: текущий собеседник сразу уходит на указанный номер.
    ///
    /// Успехом считаем не 202 на REFER, а только финальный NOTIFY с 2xx
    /// созданного сервером INVITE. Иначе кнопка могла бы показать «готово»,
    /// хотя адресат занят или номера не существует.
    func blindTransfer() async {
        guard let agent, canTransfer, hasTransferNumber, let lineID = activeLineID else { return }
        let target = normalizedTransferTarget

        mutate(lineID) { $0.isTransferring = true }
        setStatus(NSLocalizedString("Перевод…", comment: "состояние линии"), on: lineID)
        append(level: .info, message: "слепой перевод на \(target)")

        let events = await agent.transfer(callID: lineID, to: target)
        await consume(transfer: events, on: lineID, to: target, endsConsultation: nil)
    }

    /// Консультационный звонок: текущий собеседник уходит на удержание, а
    /// оператор набирает того, с кем хочет посоветоваться.
    func startConsultation() async {
        guard canConsult, hasTransferNumber, let origin = activeLineID else { return }
        let target = normalizedTransferTarget

        await setHold(true, on: origin)
        guard line(origin)?.isOnHold == true else {
            // Без удержания консультация означает разговор с двумя сразу:
            // клиент услышит и вопрос коллеге, и ответ.
            append(level: .warning, message: "консультация отменена: удержание не сработало")
            return
        }

        isTransferEntryVisible = false
        transferNumber = ""
        guard await startOutgoingCall(to: target, consultingFor: origin) else {
            await setHold(false, on: origin)
            return
        }
        append(level: .info, message: "консультация с \(target), клиент на удержании")
    }

    /// Соединяет собеседников после консультации: REFER с Replaces по исходной
    /// линии, ссылающийся на консультационный диалог.
    func completeConsultation() async {
        guard let agent,
              canCompleteConsultation,
              let consultation = consultationLine,
              let origin = consultation.consultsLine
        else { return }

        guard let replaces = await agent.dialogIdentifier(of: consultation.id) else {
            append(level: .error, message: "консультационный диалог ещё не установлен")
            return
        }

        mutate(origin) { $0.isTransferring = true }
        setStatus(NSLocalizedString("Соединение…", comment: "состояние линии"), on: origin, echo: true)
        append(level: .info, message: "консультационный перевод на \(consultation.peer)")

        let events = await agent.transfer(
            callID: origin,
            to: consultation.peer,
            replacing: replaces
        )
        await consume(
            transfer: events,
            on: origin,
            to: consultation.peer,
            endsConsultation: consultation.id
        )
    }

    /// Отменяет консультацию: коллега получает отбой, клиент возвращается.
    ///
    /// Возвращает клиента не эта кнопка, а общий разбор конца линии: та же
    /// дорога отрабатывает и когда коллега бросил трубку первым.
    func cancelConsultation() async {
        guard let consultation = consultationLine else { return }
        await hangUp(lineID: consultation.id)
    }

    /// Общий разбор хода перевода. Слепой и консультационный отличаются только
    /// тем, надо ли после успеха класть трубку на второй линии.
    private func consume(
        transfer events: AsyncStream<SIPTransferEvent>,
        on lineID: String,
        to target: String,
        endsConsultation consultationID: String?
    ) async {
        let echo = consultationID != nil

        for await event in events {
            switch event {
            case .accepted:
                setStatus(NSLocalizedString("Сервер переводит…", comment: "состояние линии"), on: lineID, echo: echo)

            case .succeeded:
                append(level: .info, message: "разговор переведён на \(target)")
                let outcome = String(
                    format: NSLocalizedString("Переведён на %@", comment: "состояние линии"),
                    target
                )
                mutate(lineID) {
                    $0.isTransferring = false
                    $0.transferOutcome = outcome
                }
                // Подтверждение помечает обе ноги: какая из них завершится
                // последней, заранее неизвестно, а обычное «завершён» стёрло бы
                // единственный ответ оператору на нажатие «Соединить».
                if let consultationID {
                    mutate(consultationID) { $0.transferOutcome = outcome }
                }
                setStatus(outcome, on: lineID, echo: echo)
                isTransferEntryVisible = false
                transferNumber = ""
                // После успешного REFER обе наши ноги больше не нужны. Если
                // Asterisk уже прислал BYE, hangUp станет безопасным no-op.
                //
                // Исходная линия кладётся первой: она в этот момент на
                // удержании, и её конец не поднимет разбор «оператор остался с
                // линией» — иначе консультационная получила бы повторный INVITE
                // на снятие удержания одновременно с собственным BYE.
                await hangUp(lineID: lineID)
                if let consultationID { await hangUp(lineID: consultationID) }
                return

            case .failed(_, let reason):
                // Причину показываем в строке состояния, а не только в журнале:
                // журнала на панели нет, и «не удался» без «занято» не говорит
                // оператору, звонить ли ему снова.
                append(level: .error, message: "перевод не удался: \(reason)")
                mutate(lineID) { $0.isTransferring = false }
                // «Не переведён» говорим только там, где говорить есть кому:
                // разговор уцелел и оператор решает, звонить ли снова. Если же
                // подписку закрыл конец самого разговора — а BYE от Asterisk
                // может обогнать финальный NOTIFY, — судьба перевода нам
                // неизвестна, и объявлять отказ было бы неправдой. На экране в
                // этом случае остаётся причина окончания звонка.
                if line(lineID)?.phase == .active {
                    setStatus(
                        String(
                            format: NSLocalizedString("Не переведён: %@", comment: "состояние линии"),
                            reason
                        ),
                        on: lineID
                    )
                }
                return
            }
        }

        // Поток закончился, не назвав исхода. Оставлять «Перевод…» нельзя:
        // разговор при этом никуда не делся.
        mutate(lineID) { $0.isTransferring = false }
        if let line = line(lineID), line.phase == .active {
            setStatus(line.isOnHold ? NSLocalizedString("На удержании", comment: "состояние линии") : NSLocalizedString("Разговор", comment: "состояние линии"), on: lineID)
        }
    }

    // MARK: - Конференция

    /// Отправляет серверный feature-code, который переводит оба плеча
    /// текущего разговора в одну комнату ConfBridge.
    ///
    /// Подтвердить вход отдельным SIP-событием Asterisk 13 не умеет: dynamic
    /// feature выполняется внутри Dial. Поэтому состояние называется именно
    /// «команда отправлена», а не «конференция установлена».
    func startConference() {
        guard let lineID = activeLineID, let media, canStartConference else { return }
        let command = settings.conference.command
        let timing = settings.dtmf.timing

        mutate(lineID) { $0.isConferenceCommandPending = true }
        setStatus(NSLocalizedString("Отправка команды конференции…", comment: "состояние линии"), on: lineID)

        Task { [weak self, weak media] in
            guard let self, let media else { return }
            let sent = await media.sendAndWait(dtmf: command, timing: timing)

            // Завершившаяся линия уже сброшена; результат её старой очереди не
            // должен изменить состояние другой.
            guard let line = self.line(lineID), line.media === media, line.phase == .active else { return }
            self.mutate(lineID) { $0.isConferenceCommandPending = false }

            guard sent else {
                self.setStatus(NSLocalizedString("Конференция недоступна", comment: "состояние линии"), on: lineID)
                self.append(
                    level: .warning,
                    message: "конференция: DTMF-команда не вышла в RTP"
                )
                return
            }

            self.mutate(lineID) {
                $0.sentDTMF += command.displayText
                $0.isConferenceCommandSent = true
            }
            self.setStatus(NSLocalizedString("Команда конференции отправлена", comment: "состояние линии"), on: lineID)
            self.append(
                level: .info,
                message: "конференция: отправлен серверный код \(command.displayText)"
            )
        }
    }

    // MARK: - Удержание

    var canHold: Bool { callPhase == .active && !isRenegotiating && !isActiveMediaStarting }

    func toggleHold() async {
        guard let activeLineID else { return }
        await setHold(!isOnHold, on: activeLineID)
    }

    /// Ставит линию на удержание и снимает с него.
    ///
    /// Отдельной команды в SIP для этого нет: удержание — это повторный INVITE
    /// со сменой направления в SDP. Отказ на него разговор не рвёт (RFC 3261
    /// §14.1), поэтому неудача здесь означает «удержание не сработало», а не
    /// «звонок потерян», и обрабатывается соответственно.
    @discardableResult
    func setHold(_ hold: Bool, on lineID: String) async -> Bool {
        guard let agent, let line = line(lineID), line.phase == .active, !line.isRenegotiating else { return false }
        guard line.isOnHold != hold else { return true }
        guard let media = line.media, let local = line.localDescription else {
            append(level: .error, message: "нет своего описания медиа — удержание собрать не из чего")
            return false
        }

        mutate(lineID) { $0.isRenegotiating = true }
        defer { mutate(lineID) { $0.isRenegotiating = false } }

        let reoffer = SDPNegotiator.makeReoffer(from: local, direction: hold ? .sendonly : .sendrecv)
        setStatus(hold ? NSLocalizedString("Удержание…", comment: "состояние линии") : NSLocalizedString("Возврат…", comment: "состояние линии"), on: lineID)

        do {
            let answerBody = try await agent.reinvite(callID: lineID, offer: reoffer.encodedData)
            mutate(lineID) {
                $0.localDescription = reoffer
                $0.isOnHold = hold
            }

            // Ответ без тела законен: сервер согласился, не меняя ничего.
            if !answerBody.isEmpty {
                let negotiated = try SDPNegotiator.resolveAnswer(
                    try SessionDescription(parsing: answerBody),
                    toOffer: reoffer,
                    supported: preferredCodecs
                )
                let outcome = try media.renegotiate(to: negotiated)
                if outcome == .streamRebuilt {
                    append(level: .info, message: "медиа переехало на \(negotiated.remoteAddress):\(negotiated.remotePort)")
                }
            }

            applyAudioState(on: lineID)
            setStatus(hold ? NSLocalizedString("На удержании", comment: "состояние линии") : NSLocalizedString("Разговор", comment: "состояние линии"), on: lineID)
            append(level: .info, message: hold ? "разговор на удержании" : "возврат с удержания")
            return true
        } catch {
            // Разговор продолжается на прежних параметрах — и это надо сказать
            // вслух, иначе оператор решит, что собеседник его не слышит.
            append(level: .error, message: "удержание не удалось: \(describe(error))")
            applyAudioState(on: lineID)
            setStatus(line.isOnHold ? NSLocalizedString("На удержании", comment: "состояние линии") : NSLocalizedString("Разговор", comment: "состояние линии"), on: lineID)
            return false
        }
    }

    /// Глушит или включает микрофон — в звонке и вне его.
    ///
    /// До 23 октября 2026 кнопка жила в линии: работала только в разговоре и
    /// гасла вместе с ним, и следующий звонок поднимался с открытым
    /// микрофоном. Теперь флаг в настройках, и новая линия поднимается уже
    /// заглушённой — так же, как у Windows и Linux.
    ///
    /// Открытый черновик «Управления» флаг не держит: он пишется и в снимок,
    /// как `returnPanelOnline`, — иначе «Отменить» молча включил бы микрофон,
    /// а закрытие окна без сохранения потеряло бы нажатие.
    func toggleMicrophone() {
        let muted = !settings.audio.microphoneMuted
        settings.audio.microphoneMuted = muted
        if var snapshot = administrationSnapshot {
            snapshot.audio.microphoneMuted = muted
            administrationSnapshot = snapshot
            do {
                try SettingsStore.save(snapshot)
            } catch {
                append(level: .error, message: "не удалось сохранить настройки: \(error.localizedDescription)")
            }
        }
        for line in lines { applyAudioState(on: line.id) }
        append(level: .info, message: muted ? "микрофон выключен" : "микрофон включён")
    }

    /// Раздаёт звуковую карту активной линии и отбирает у остальных.
    ///
    /// Микрофон, выход и обработка голоса у оператора одни, а разговоров до
    /// трёх. Порядок обязателен: сначала фоновые линии отпускают устройство,
    /// и только потом активная его берёт — иначе два `VoiceProcessingIO`
    /// одновременно делят одно устройство, а на Bluetooth-гарнитуре она
    /// остаётся в режиме двусторонней связи.
    private func applyAudioOwnership() {
        // Линия, у которой карта ещё открывается, пропускается: её очередь
        // подъёма и так последовательна, а ждать её здесь — ждать драйвер на
        // главном акторе. Владение ей раздаст `mediaAudioStarted`.
        for line in lines where line.id != activeLineID && !line.isMediaStarting {
            line.media?.suspendAudio()
        }
        // Условие «а не запущена ли она уже» убрано намеренно: с общим трактом
        // судить об этом линия должна по владению, а не по своему флагу, и
        // решает это `resumeAudio()`. Иначе линия, у которой тракт отобрала
        // ответившая консультация, считала бы себя звучащей и молчала.
        if let activeLineID, let active = line(activeLineID), !active.isMediaStarting,
           let media = active.media {
            do {
                try media.resumeAudio()
            } catch {
                // Сигнализация при этом цела: разговор идёт, а звука нет. Вместо
                // тишины запускаем восстановление тракта с переходом на запасной звук.
                let reason = describe(error)
                append(level: .error, message: "звук не вернулся на линию: \(reason)")
                beginAudioRecovery(on: activeLineID, session: media, reason: reason)
            }
        }
        for line in lines { applyAudioState(on: line.id) }
    }

    /// Сводит все причины молчать в одно состояние звука.
    ///
    /// Причин четыре, и они складываются: линия не активна, своё удержание,
    /// серверное удержание и кнопка микрофона. Раскладывать это по месту каждый
    /// раз — верный способ получить разговор, в котором микрофон остался
    /// выключенным после возврата.
    func applyAudioState(on lineID: String) {
        guard let line = line(lineID), let media = line.media else { return }
        let isBackground = line.id != activeLineID
        // Раннее медиа: собеседник ещё не ответил, и слышать оператора ему
        // незачем — на той стороне может быть автоответчик или чужая очередь.
        let isBeforeAnswer = line.phase != .active
        media.isMicrophoneMuted = isBackground
            || isBeforeAnswer
            || line.isOnHold
            || line.isRemotelyHeld
            || settings.audio.microphoneMuted
        // Музыку ожидания, которую включил сервер, оператор слышать должен:
        // по ней и понятно, что его поставили на удержание. А вот собственное
        // удержание глушит приём — оператор в это время говорит с другим.
        media.isReceivingAudio = !isBackground && !line.isOnHold
    }

    /// Досылает громкость во все живые линии.
    ///
    /// Во все, а не только в активную: тракт у линий общий, но значение хранит
    /// каждая своя и досылает его при получении тракта. Обойти фоновые значило
    /// бы вернуть оператору линию с прежней громкостью ровно тогда, когда он
    /// только что её и поправил.
    private func applyAudioGains() {
        let gain = Float(settings.audio.microphoneGain)
        let volume = Float(settings.audio.playbackVolume)
        let suppresses = settings.audio.backgroundVoiceSuppression
        let levels = settings.audio.receiveLeveling
        for line in lines {
            line.media?.microphoneGain = gain
            line.media?.playbackVolume = volume
            line.media?.suppressesBackgroundVoices = suppresses
            line.media?.levelsReceive = levels
        }
        selfTest?.apply(microphoneGain: gain, playbackVolume: volume)
    }

    /// Собирает ответ на чужой повторный INVITE.
    ///
    /// Возврат nil означает 488: предложение не подходит. Так бывает, когда
    /// сервер сменил кодек посреди разговора — пересобрать под него весь тракт
    /// на ходу нельзя, а сделать вид, что всё в порядке, значит получить тишину.
    private func renegotiateMedia(on lineID: String, offer body: Data) async -> Data? {
        guard let agent, let line = line(lineID), let media = line.media else { return nil }
        guard let address = await agent.mediaAddress else {
            append(level: .error, message: "неизвестен внешний адрес — пересогласовать нечем")
            return nil
        }

        do {
            let offer = try SessionDescription(parsing: body)

            // Правило TLS-профиля работает и здесь: молчаливый откат на
            // открытый RTP посреди разговора — та же дыра, что и в начале.
            if mediaSecurityPolicy == .sdesRequired,
               offer.audio?.protocolName.caseInsensitiveCompare("RTP/SAVP") != .orderedSame {
                append(level: .error, message: "пересогласование без SRTP на защищённом профиле отклонено")
                return nil
            }

            let negotiated = try SDPNegotiator.makeAnswer(
                to: offer,
                address: address,
                port: media.localPort,
                supported: preferredCodecs,
                // Ключ повторяем прежний: выпустить новый ради удержания
                // значит пересобрать поток со сменой SSRC — то есть услышать
                // разрыв там, где ничего не менялось.
                localKey: media.negotiated?.security.localKey
            )
            let outcome = try media.renegotiate(to: negotiated.media)

            mutate(lineID) {
                $0.localDescription = negotiated.answer
                $0.isRemotelyHeld = negotiated.media.isHeld
            }
            applyAudioState(on: lineID)

            if negotiated.media.isHeld {
                setStatus(NSLocalizedString("Вас поставили на удержание", comment: "состояние линии"), on: lineID)
                append(level: .info, message: "собеседник поставил разговор на удержание")
            } else {
                setStatus(line.isOnHold ? NSLocalizedString("На удержании", comment: "состояние линии") : NSLocalizedString("Разговор", comment: "состояние линии"), on: lineID)
                append(level: .info, message: "собеседник вернулся к разговору")
            }
            if outcome == .streamRebuilt {
                append(
                    level: .info,
                    message: "медиа переехало на \(negotiated.media.remoteAddress):\(negotiated.media.remotePort)"
                )
            }

            return negotiated.answer.encodedData
        } catch {
            append(level: .error, message: "пересогласование отклонено: \(describe(error))")
            return nil
        }
    }

    // MARK: - DTMF

    /// Умеет ли текущий разговор принимать тоны.
    var canSendDTMF: Bool {
        callPhase == .active && !isActiveMediaStarting && (media?.supportsTelephoneEvents ?? false)
    }

    /// Отправляет одну цифру.
    @discardableResult
    func sendDTMF(_ character: Character) -> Bool {
        guard let lineID = activeLineID, let media, callPhase == .active else { return false }
        guard media.send(dtmf: character, timing: settings.dtmf.timing) else {
            // Молча проглотить нельзя: оператор будет думать, что попал в меню,
            // а на той стороне не произошло ничего.
            append(level: .warning, message: "собеседник не подтвердил telephone-event — тоны отправить нечем")
            setStatus(NSLocalizedString("DTMF не поддерживается", comment: "состояние линии"), on: lineID)
            return false
        }
        mutate(lineID) { $0.sentDTMF.append(character) }
        return true
    }

    /// Макрос, который сейчас уходит в RTP. Пока он не `nil`, сетка нажатий не
    /// принимает.
    @Published private(set) var sendingMacroID: UUID?

    /// Только что отправленные макросы — на остывании.
    @Published private(set) var cooledMacroIDs: Set<UUID> = []

    /// Сколько клавиша не принимает повторное нажатие после успешной отправки.
    ///
    /// Остывание, а не запрет до конца звонка, как у конференции. Разница по
    /// существу: конференция — действие однократное, а среди макросов есть
    /// переключатели (боевой `apprecord` — `*1` — включает и выключает запись
    /// разговора одним и тем же кодом), и запереть их навсегда значило бы
    /// отнять половину смысла.
    ///
    /// Три секунды — время, за которое человек решает «не сработало» и тянется
    /// нажать второй раз. Именно этот второй раз и надо съесть: у макроса
    /// перевода он уходит тонами уже в разговор с коллегой, где `*02…` снова
    /// код перевода.
    static let macroCooldown: Interval = .seconds(3)

    /// Ждать ли ответа от этой клавиши.
    func isMacroBusy(_ macro: AppSettings.DTMFSettings.Macro) -> Bool {
        sendingMacroID != nil || cooledMacroIDs.contains(macro.id)
    }

    /// Отправляет макрос целиком.
    ///
    /// **Ждёт подтверждения, а не стреляет и забывает.** До 18 августа 2026
    /// успех не показывался нигде: символы копились в `line.sentDTMF`, которого
    /// не читает ни одна вьюха, и на экране не менялось ничего. Успех и мёртвая
    /// кнопка выглядели одинаково — при том, что три верхние клавиши боевой
    /// предустановки это коды перевода, то есть самое последственное действие в
    /// панели после «Завершить».
    ///
    /// Подтверждать можно ровно одно, и подпись это признаёт: команда вышла из
    /// очереди в RTP. Что с ней сделал сервер, приложению не сообщают — тот же
    /// предел, что у конференции, и по той же причине (Asterisk 13 выполняет
    /// фичу внутри `Dial`). Обещать «переведено» здесь значило бы показывать
    /// успех и при неверном коде.
    func send(macro: AppSettings.DTMFSettings.Macro) {
        guard let lineID = activeLineID, let media, callPhase == .active else { return }
        // Повтор не ставится в очередь и не копится: нажатие, пришедшее не
        // вовремя, должно пропасть, а не выстрелить через секунду.
        guard !isMacroBusy(macro) else { return }

        let sequence = settings.dtmf.sequence(of: macro)
        guard sequence.hasTones else {
            append(level: .warning, message: "клавиша «\(macro.title)» пуста")
            return
        }
        let timing = settings.dtmf.timing

        sendingMacroID = macro.id
        setStatus(
            String(
                format: NSLocalizedString("«%@» — отправка…", comment: "состояние линии при отправке клавиши"),
                macro.title
            ),
            on: lineID
        )

        Task { [weak self, weak media] in
            guard let self, let media else { return }
            let sent = await media.sendAndWait(dtmf: sequence, timing: timing)

            self.sendingMacroID = nil

            // Завершившаяся линия уже снята; итог её старой очереди не имеет
            // права переписать состояние другой — та же оговорка, что у
            // конференции.
            guard let line = self.line(lineID), line.media === media, line.phase == .active else { return }

            guard sent else {
                self.append(level: .warning, message: "собеседник не подтвердил telephone-event — клавиша не отправлена")
                self.setStatus(NSLocalizedString("DTMF не поддерживается", comment: "состояние линии"), on: lineID)
                return
            }

            self.mutate(lineID) {
                $0.sentDTMF += sequence.displayText
                // Пометку ставит сам факт отправки, и снять её нельзя: звонок
                // либо увели, либо код был неверен — и во втором случае у нас
                // нет способа об этом узнать. Пометить перевод, которого не
                // было, дешевле, чем потерять тот, который был: историю читают,
                // когда разбирают жалобу на пропавшего клиента.
                if macro.transfersCall { $0.didSendTransferMacro = true }
            }
            self.setStatus(
                macro.transfersCall
                    ? String(
                        format: NSLocalizedString("«%@» — перевод отправлен", comment: "состояние линии после клавиши перевода"),
                        macro.title
                    )
                    : String(
                        format: NSLocalizedString("«%@» — отправлено", comment: "состояние линии после клавиши"),
                        macro.title
                    ),
                on: lineID
            )
            self.append(
                level: .info,
                message: macro.transfersCall
                    ? "перевод клавишей «\(macro.title)»: \(sequence.displayText)"
                    : "клавиша «\(macro.title)»: \(sequence.displayText)"
            )
            self.startMacroCooldown(macro.id)
        }
    }

    private func startMacroCooldown(_ id: UUID) {
        cooledMacroIDs.insert(id)
        Task { @MainActor [weak self] in
            try? await Task.sleep(Self.macroCooldown)
            self?.cooledMacroIDs.remove(id)
        }
    }

    /// Макросы, годные к отправке.
    var usableMacros: [AppSettings.DTMFSettings.Macro] {
        settings.dtmf.macros.filter(\.isUsable)
    }

    func describe(_ error: Error) -> String {
        switch error {
        case let error as SIPRenegotiationError: error.description
        case let error as SDPNegotiationError: error.description
        case let error as MediaSession.SessionError: error.description
        default: error.localizedDescription
        }
    }

    /// Общий аудиотракт приложения.
    ///
    /// Один на все линии и на самопроверку: микрофон, выход и обработка голоса
    /// у оператора одни. Заводится лениво и живёт до выхода — движок, который
    /// не деаллоцируется, не может быть разобран под руками у собственного
    /// слушателя свойств, и именно это чинит падение 6 августа 2026.
    ///
    /// Пересоздать его нельзя даже при отказе: пока хоть одна линия помнит
    /// ключ владения, подмена объекта означала бы, что её остановка уходит в
    /// пустоту, а звук остаётся захваченным.
    func voiceBus() throws -> VoiceAudioBus {
        if let sharedVoiceBus { return sharedVoiceBus }
        let bus = try VoiceAudioBus(startDeadline: VoiceAudioBus.callStartDeadline)
        sharedVoiceBus = bus
        return bus
    }

    /// Просит систему перевести звук на беспроводную гарнитуру.
    ///
    /// То, чего клиенту не хватало: FaceTime и другие софтфоны в начале
    /// разговора переключают устройство на AirPods, а мы брали то, что стоит
    /// системным по умолчанию. Само открытие устройства гарнитуру не забирает —
    /// если она слушает iPhone, там и останется.
    ///
    /// Зовётся до подъёма медиа и никого не задерживает: к моменту, когда
    /// придёт 200 OK и начнётся сборка тракта, арбитраж давно закончился, а
    /// секунду ожидания в худшем случае оператор проводит, слушая гудки.
    ///
    /// Не зовётся, когда оба устройства выбраны в настройках явно. Арбитраж
    /// меняет системное умолчание, то есть звук всей машины: оператору, который
    /// сознательно посадил софтфон на USB-гарнитуру, переключение системы на
    /// AirPods — сюрприз, и не его. Когда хоть одна сторона отдана системе,
    /// спрашивать её же, какое устройство лучше, — ровно то, чего от настройки
    /// «системное по умолчанию» и ждут.
    private func claimHeadset() async {
        guard settings.audio.inputDeviceUID == nil || settings.audio.outputDeviceUID == nil else {
            return
        }
        guard let bus = try? voiceBus() else { return }

        let outcome = await bus.beginArbitration()
        // Молчим о самом обычном исходе: гарнитуры рядом нет либо она и так
        // наша. Журнал разговора не место для строки, которая всегда одинакова.
        guard outcome.defaultDeviceChanged || outcome.error != nil || outcome.timedOut else {
            return
        }
        append(level: outcome.error == nil ? .info : .warning, message: "звук: \(outcome.summary)")
    }

    /// Снимает медиа-сессию с линии.
    ///
    /// Отдельным методом, потому что дорог не сам вызов, а то, что его легко не
    /// сделать: сессия, потерянная без остановки, уносит с собой открытый
    /// микрофон, включённую обработку голоса и пару портов.
    ///
    /// Здесь была отсрочка освобождения на секунду — заплатка от падения
    /// 6 августа 2026, когда `AVAudioEngine` разбирался в том же витке, в
    /// котором наша же остановка поставила уведомления на очередь
    /// `AVAudioIOUnit`. Отсрочка снята вместе с причиной: тракт теперь общий и
    /// не деаллоцируется вовсе (`VoiceAudioBus`), а держать снятую сессию
    /// лишнюю секунду стало вредно — звонок, начатый сразу после отбоя, попадал
    /// бы на разбор её узла.
    ///
    /// Снятие уведено с главного актора: `RTPSession.stop` ждёт закрытия сокета,
    /// движок останавливается синхронно, и вместе это давало 1,4 секунды
    /// замершей панели после отбоя — ровно тогда, когда оператор набирает
    /// следующий номер. Порядок при этом не страдает: очередь снятия у
    /// `MediaSession` последовательная и общая, а владение трактом проверяется
    /// по ключу, поэтому опоздавшее снятие чужой разговор не заглушит.
    private func retire(_ media: MediaSession?) {
        media?.stopWithoutBlocking()
    }

    /// Убирает линию и, если она была последней, всё общее состояние звонка.
    private func teardown(
        lineID: String,
        status: String,
        outcome: CallRecord.Outcome? = nil
    ) {
        callTasks.removeValue(forKey: lineID)?.cancel()
        mediaStartTasks.removeValue(forKey: lineID)?.cancel()
        cancelAudioRecovery(on: lineID)
        // Отбой — сигналом в тракте самой линии, пока он жив: после остановки
        // его съедает переключение гарнитуры. Только для последней линии, как
        // и ниже: при двух линиях оператор остаётся в разговоре.
        let endsLastLine = lines.count == 1 && lines.first?.id == lineID
        var didSignalEnd = false
        if endsLastLine, let ending = line(lineID), wantsEndTone(for: [ending]), let media = ending.media {
            didSignalEnd = media.stopWithoutBlocking(playingCue: CallSounds.endCue)
        } else {
            retire(line(lineID)?.media)
        }
        defer { refreshRingback() }

        // История закрывается здесь, потому что здесь снимается линия, — и
        // ровно той причиной, которую увидит оператор. Расхождение между
        // подписью под кнопкой и строкой в истории означало бы, что верить
        // будут памяти, а не записи.
        //
        // Код исхода приходит сюда с самого события, а не выводится из
        // `status`: строка человеческая и её однажды перепишут, а слово в
        // истории должно остаться тем же.
        finishHistory(lineID: lineID, reason: status, outcome: outcome)

        let wasActive = lineID == activeLineID
        let removed = line(lineID)
        lines.removeAll { $0.id == lineID }

        // Консультация без исходной линии консультацией быть перестаёт.
        for index in lines.indices where lines[index].consultsLine == lineID {
            lines[index].consultsLine = nil
        }

        // Причину окончания в строку состояния пишет только та линия, которую
        // оператор слушал. Фоновая линия, положившая трубку, не имеет права
        // затереть «Разговор» у активной: подпись под кнопкой относится к тому,
        // с кем оператор говорит сейчас.
        if wasActive || lines.isEmpty {
            callStatus = status
        }
        append(level: .debug, message: "линия \(lineID) снята: \(status)")

        if wasActive {
            activeLineID = nil
            levelTask?.cancel()
            levelTask = nil
            audioLevels.reset()
        }

        if lines.isEmpty {
            ringtone.stop()
            // Сигнал — только когда кончилась последняя линия: при двух линиях
            // оператор остаётся в разговоре, и звук посреди него сбивал бы.
            if !didSignalEnd { playEndToneIfNeeded(for: removed.map { [$0] } ?? []) }
            // Раздача, снятая станцией до ответа. Причину станция не сообщает
            // (в CANCEL нет Reason): её мог взять другой менеджер, а мог
            // положить сам клиент, — пометка называет оба случая и не врёт.
            // Свой отказ окно уже закрыло, и пометки нет.
            if let removed, removed.phase == .incoming, removed.subject?.isDistribution == true {
                incomingCallPanel.showTaken(
                    NSLocalizedString("Отменён или принят другим менеджером", comment: "окно входящего: вызов снят до ответа"))
            } else {
                incomingCallPanel.hide()
            }
            logGuardReport(for: lineID)
            incomingCall = nil
            isTransferEntryVisible = false
            transferNumber = ""
            numberEntry = .blindTransfer
            clearMacroSending()
            // Линия освободилась — если пересборка соединения ждала конца
            // разговора, её час настал.
            reconnectIfPending()
            return
        }

        guard wasActive, let next = lines.first else { return }

        // Оператор остался с линией на удержании — а на ней ждёт живой человек.
        // Возвращать его туда должен клиент, а не память оператора.
        activeLineID = next.id
        callStatus = next.status
        applyAudioOwnership()
        startLevelPolling()
        let nextID = next.id
        Task { [weak self] in
            guard let self, !isSwitchingLines else { return }
            isSwitchingLines = true
            defer { isSwitchingLines = false }
            await setHold(false, on: nextID)
        }
    }

    /// Снимает все линии разом — при отключении от сервера.
    private func teardownAllLines() {
        for line in lines {
            callTasks.removeValue(forKey: line.id)?.cancel()
            retire(line.media)
            // Отключение от сервера рвёт разговор, и назвать это как-то иначе
            // нельзя: линия снимается не потому, что собеседник положил трубку.
            finishHistory(
                lineID: line.id,
                reason: NSLocalizedString("Отключение от сервера", comment: "причина окончания звонка")
            )
        }
        callTasks.values.forEach { $0.cancel() }
        callTasks.removeAll()
        mediaStartTasks.values.forEach { $0.cancel() }
        mediaStartTasks.removeAll()
        cancelAllAudioRecoveries()
        let ended = lines
        lines.removeAll()
        activeLineID = nil
        ringtone.stop()
        playEndToneIfNeeded(for: ended)
        incomingCallPanel.hide()
        if let incomingCall { logGuardReport(for: incomingCall.callID) }
        incomingCall = nil
        isTransferEntryVisible = false
        transferNumber = ""
        numberEntry = .blindTransfer
        clearMacroSending()
        levelTask?.cancel()
        levelTask = nil
        audioLevels.reset()
    }

    /// Снимает ожидание макроса вместе с разговором.
    ///
    /// Нужно из-за одного случая: медиа-сессию снимает `retire`, и продолжение
    /// `sendAndWait` на снятой сессии может не возобновиться никогда. Без этой
    /// уборки `sendingMacroID` остался бы занят до конца работы приложения — то
    /// есть сетка макросов следующего звонка не приняла бы ни одного нажатия.
    ///
    /// Остывание сбрасывается здесь же: оно защищает от второго нажатия внутри
    /// одного разговора, а к следующему звонку отношения не имеет.
    private func clearMacroSending() {
        sendingMacroID = nil
        cooledMacroIDs.removeAll()
    }

    // MARK: - Входящий звонок

    @Published private(set) var incomingCall: SIPIncomingCall?

    /// Отчёт защиты по последнему входящему. Нужен вкладке диагностики и в M8
    /// уедет в EliteDash целиком.
    @Published private(set) var lastGuardReport: CallGuardReport?

    /// Про что вызов: звонок по сделке, раздача из очереди или обычный звонок.
    ///
    /// Раздачу опознаёт `X-Autoanswer` или форма `From`, называют её подписи
    /// из Spark (`settings.queues`) — см. `IncomingCallSubject`. Звонок по
    /// сделке узнаётся по добавочному активного профиля: Битрикс поднимает
    /// менеджера с его же номера.
    private func incomingSubject(for call: SIPIncomingCall) -> IncomingCallSubject {
        IncomingCallSubject(
            callerNumber: call.displayNumber,
            callerName: call.callerName,
            requestsAutoAnswer: call.requestsAutoAnswer,
            ownNumber: settings.account.username,
            queueRules: settings.queues.rules,
            masksMobileNumbers: settings.masksMobileNumbers
        )
    }

    /// Пропускает входящий, когда прошлая линия у нас ещё не снята.
    ///
    /// Гонка раздачи «звонить всем»: другой агент забрал вызов, пришёл CANCEL,
    /// и следом очередь шлёт новый INVITE. `SIPCore` прошлую линию к этому
    /// моменту уже закрыл — иначе новый INVITE получил бы 486, — но её `.ended`
    /// и событие нового вызова идут разными потоками, и порядок между ними не
    /// гарантирован. Новый вызов приходил раньше, `handle(incoming:)` видел
    /// непустые линии и молча его бросал: у АТС он звонил, окна не было.
    ///
    /// Линии, которых `SIPCore` уже не знает, — это именно такие хвосты.
    /// Их события не выдумываются, а дочитываются: поток закрыт, и задача
    /// линии доходит до `teardown` с настоящей причиной окончания — история
    /// записывает её же, что и без гонки.
    private func admitAfterStaleLines(_ call: SIPIncomingCall) async {
        guard let agent else { return }
        for lineID in lines.map(\.id) {
            guard await agent.callState(of: lineID) == nil else { continue }
            await callTasks[lineID]?.value
        }
        handle(incoming: call)
    }

    private func handle(incoming call: SIPIncomingCall) {
        if shouldRejectIncomingForAudioRecovery() {
            append(level: .warning, message: "входящий \(call.displayNumber): 486, пока восстанавливается звук")
            showPanelNotice(Self.audioRecoveryReroutingStatus, durationSeconds: 6)
            Task { [weak self] in await self?.agent?.rejectIncomingCall(callID: call.callID, status: 486) }
            return
        }

        // Занятому оператору агент отвечает 486 ещё до события: раздача лидов
        // должна отдать вызов следующему агенту. Проверка здесь — на случай
        // рассогласования, а не на нормальный ход. Отказ обязателен: без него
        // `SIPCore` держал бы вызов на 180, и очередь ждала бы ответа от
        // оператора, который об этом вызове не знает.
        guard lines.isEmpty else {
            append(level: .warning, message: "входящий \(call.displayNumber) при занятой линии — отклонён 486")
            Task { [weak self] in await self?.agent?.rejectIncomingCall(callID: call.callID, status: 486) }
            return
        }

        pendingAutoTransfer = nil
        incomingCall = call
        lines.append(CallLine(
            id: call.callID,
            isOutgoing: false,
            peer: call.displayNumber,
            displayName: call.callerName,
            subject: incomingSubject(for: call),
            phase: .incoming,
            status: NSLocalizedString("Входящий", comment: "состояние линии")
        ))
        activeLineID = call.callID
        callStatus = NSLocalizedString("Входящий", comment: "состояние линии")
        incomingPreviewPanel.hide()
        lastGuardReport = nil

        // Номер и SIP-логин пишутся как пришли, без нормализации — решение
        // 30 июля 2026. Оба берутся из From, и сегодня они совпадают: FreePBX
        // кладёт техническое имя extension в тот же user-part, что и номер.
        // Хранятся всё равно порознь — в M9 CDR различает эти две вещи, и
        // тогда колонка уже будет нужного вида, а не заведена задним числом.
        //
        // Имя из From идёт третьим полем, а не поверх номера: в M9 его
        // переопределит EliteDash, и исходное обязано остаться — пересчитать
        // псевдоним заново потом будет не из чего.
        beginHistory(
            lineID: call.callID,
            direction: .incoming,
            number: call.callerNumber,
            sipLogin: call.callerNumber.isEmpty ? nil : call.callerNumber,
            displayName: call.callerName,
            // Признак раздачи хранится в записи: заголовок, по которому она
            // узнаётся, живёт не дольше вызова, а номер и имя у раздачи и у
            // звонка коллеги неотличимы. Раздача — как её назвал разбор:
            // `X-Autoanswer` или форма `From`, как в Windows и Linux.
            wasDistribution: incomingSubject(for: call).isDistribution
        )

        if !settings.incomingCall.isEnabled {
            // Выключить защиту можно, скрыть факт — нет. Та же запись уедет в
            // панель отметкой машины, когда отчёты защиты доедут до неё.
            append(level: .warning, message: "защита от автокликеров выключена на этом вызове")
        }

        // Предпрослушивание держит тот же движок, и `Ringtone.start` на занятом
        // движке молча ничего не делает — то есть настоящий входящий пришёл бы
        // беззвучно. Настройки в этот момент вполне могут быть открыты.
        stopRingtonePreview()
        // Самопроверка держит микрофон и наушники; входящий важнее.
        cancelVoiceSelfTest()

        callTasks[call.callID] = Task { [weak self] in
            for await event in call.events {
                self?.handle(incomingEvent: event, on: call.callID)
            }
        }

        let subject = incomingSubject(for: call)

        // Автоподъём: без звонка и без окна, сразу ответ. При разговоре сюда
        // не доходит вовсе — занятому агент отвечает 486, см. guard выше.
        let direct: Bool
        if case .caller = subject { direct = true } else { direct = false }
        let transfer = direct ? settings.autoTransfer.transferTarget(for: call.callerNumber) : nil
        if let transfer { pendingAutoTransfer = (call.callID, transfer) }
        if transfer != nil || settings.autoAnswer.answers(call, numbers: settings.autoAnswerNumbers) {
            // не переводится: строка журнала
            let reason = transfer.map { "автоперевод на \($0)" } ?? "автоподъём (\(settings.autoAnswer.rawValue))"
            append(level: .info, message: "\(reason): вызов принят без оператора")
            // Окна входящего нет — тем важнее показать главное: иначе при
            // закрытой или свёрнутой панели разговор шёл бы молча, без
            // «Завершить» и громкости под рукой (Linux 1.0.6, Windows 1.0.6).
            NSApp.sendAction(#selector(AppDelegate.showPhoneWindow(_:)), to: nil, from: nil)
            Task { await self.answerIncomingCall(callID: call.callID) }
            return
        }

        // Подпись внешнего вызова влияет на карточку, но фильтр не отключает.
        let silent = subject.canFilter(requestsAutoAnswer: call.requestsAutoAnswer)
            && settings.callFilter.filterAction(for: call.callerNumber, preset: settings.panel.presetID) == "silent"
        if silent {
            append(level: .info, message: "входящий от \(call.callerNumber): фильтр — без звука")
        } else {
            ringtone.start(settings: settings.ringtone, outputDeviceUID: settings.audio.outputDeviceUID)
        }

        incomingCallPanel.show(
            callID: call.callID,
            subject: subject,
            policy: settings.incomingCall,
            log: { [weak self] message in self?.append(level: .debug, message: message) },
            onAnswer: { [weak self] in
                // Принятый вызов — сразу главное окно: громкость, удержание и
                // «Завершить» там, а панель могли закрыть или свернуть.
                NSApp.sendAction(#selector(AppDelegate.showPhoneWindow(_:)), to: nil, from: nil)
                Task { await self?.answerIncomingCall(callID: call.callID) }
            },
            onDecline: { [weak self] in
                Task { await self?.declineIncomingCall(callID: call.callID) }
            }
        )
    }

    private var pendingAutoTransfer: (id: String, target: String)?

    private func handle(incomingEvent event: SIPCallEvent, on lineID: String) {
        switch event {
        case .state(let state):
            switch state {
            case .incoming:
                mutate(lineID) { $0.phase = .incoming }
                setStatus(NSLocalizedString("Входящий", comment: "состояние линии"), on: lineID)
            case .answered:
                mutate(lineID) { $0.phase = .active }
                if let pending = pendingAutoTransfer, pending.id == lineID, let agent {
                    pendingAutoTransfer = nil
                    mutate(lineID) { $0.isTransferring = true }
                    Task {
                        let events = await agent.transfer(callID: lineID, to: pending.target)
                        await consume(transfer: events, on: lineID, to: pending.target, endsConsultation: nil)
                    }
                }
            case .ending:
                mutate(lineID) { $0.phase = .ending }
                setStatus(NSLocalizedString("Завершение…", comment: "состояние линии"), on: lineID)
            case .dialing, .ringing, .ended: break
            }

        case .answered, .earlyMedia:
            // Для входящего звонка ответ — это наш собственный 200 OK, и медиа
            // поднимается там же, где он отправляется. Раннего медиа у
            // входящего не бывает: предварительные ответы шлём мы.
            break

        case .failed(let status, let reason):
            append(level: .info, message: "входящий не состоялся: \(reason)")
            // Код всё равно передаём, хотя у входящего без ответа исход и так
            // «пропущен»: он записан в базу и пригодится, когда историю начнут
            // сверять с CDR в M9. На экран его в этом случае не выпускает
            // `CallRecord.outcome` — там пропущенный решается направлением.
            teardown(lineID: lineID, status: reason, outcome: .forFailure(status: status))

        case .ended(let reason):
            append(level: .info, message: "входящий завершён: \(reason)")
            if let media = line(lineID)?.media {
                append(level: .debug, message: "медиа: \(media.summary)")
                append(level: .info, message: "звук: \(media.processingSummary)")
            }
            teardown(lineID: lineID, status: line(lineID)?.transferOutcome ?? reason)
        }
    }

    /// Принимает вызов: SDP-ответ, 200 OK и сразу звук.
    ///
    /// Порядок обязателен именно такой. Микрофон спрашивается до 200 OK: если
    /// разрешение придёт после, в линию уйдёт тишина, а по звуку причину не
    /// понять. И наоборот, медиа поднимается сразу после 200 OK, не дожидаясь
    /// ACK: Asterisk начинает слать RTP по 200-му.
    private func answerIncomingCall(callID: String) async {
        guard let agent, let call = incomingCall, call.callID == callID, callPhase == .incoming else { return }
        let lineID = call.callID

        ringtone.stop()
        setStatus(NSLocalizedString("Соединение…", comment: "состояние линии"), on: lineID)

        // Без микрофона вызов принимается на приём: клиента слышно, оператор
        // видит предупреждение. Отклонять его хуже — лид из очереди уходит.
        if !(await VoiceAudioEngine.requestMicrophoneAccess()) {
            append(level: .warning, message: "нет доступа к микрофону — принимаю без микрофона")
        }

        // Не на чем слушать — вызов не берём. 480 «Temporarily Unavailable», а
        // не 486 «Busy»: занято означает «этот человек говорит», а он не
        // говорит — ему нечем.
        if let reason = missingAudioOutputReason() {
            append(level: .error, message: "вызов отклонён: \(reason.lowercased())")
            setStatus(reason, on: lineID)
            await agent.rejectIncomingCall(callID: lineID, status: 480)
            return
        }

        await claimHeadset()

        guard let address = await agent.mediaAddress else {
            append(level: .error, message: "неизвестен внешний адрес — нечего указать в SDP")
            await agent.rejectIncomingCall(callID: lineID, status: 500)
            return
        }

        let prepared: (
            answer: SessionDescription,
            media: NegotiatedMedia,
            port: UInt16,
            reservation: RTPPortReservation
        )
        do {
            prepared = try MediaSession.makeAnswer(
                to: try SessionDescription(parsing: call.offer),
                localAddress: address,
                codecs: preferredCodecs,
                security: mediaSecurityPolicy
            )
        } catch {
            // 488 — это «предложение не подходит», ровно наш случай: нет общего
            // кодека или сервер не предложил SRTP на защищённом профиле.
            append(level: .error, message: "не удалось ответить на предложение: \(error.localizedDescription)")
            setStatus(NSLocalizedString("Несовместимое медиа", comment: "состояние линии"), on: lineID)
            await agent.rejectIncomingCall(callID: lineID, status: 488)
            return
        }

        append(
            level: .info,
            message: "принимаю вызов от \(call.displayNumber), RTP-порт \(prepared.port)"
        )

        // Порт открывается ДО 200 OK, а звуковая карта догоняет отдельно.
        //
        // `makeAnswer` порт только примеряет — открывает сокет и тут же
        // закрывает, — поэтому до `startMedia` на нём никто не слушает.
        // Asterisk начинает слать RTP по 200 OK, и в зазоре между ответом и
        // подъёмом тракта первые кадры уходят в закрытый порт, а сам порт в это
        // время может занять кто угодно ещё.
        await confirmHistoryWritten(lineID: lineID)
        guard line(lineID) != nil else { return }
        mutate(lineID) { $0.localDescription = prepared.answer }
        startMedia(negotiated: prepared.media, reservation: prepared.reservation, on: lineID)
        guard line(lineID)?.media != nil else { return }

        guard await agent.answerIncomingCall(
            callID: lineID,
            answer: prepared.answer.encodedData
        ) else {
            append(level: .warning, message: "ответить не удалось: вызова уже нет")
            teardown(lineID: lineID, status: NSLocalizedString("вызова уже нет", comment: "состояние линии"))
            return
        }

        logGuardReport(for: lineID)
    }

    private func declineIncomingCall(callID: String) async {
        guard let agent, let lineID = activeLineID, lineID == callID, callPhase == .incoming else { return }
        ringtone.stop()
        setStatus(NSLocalizedString("Отклонение…", comment: "состояние линии"), on: lineID)
        await agent.rejectIncomingCall(callID: lineID, status: 486)
    }

    private func logGuardReport(for callID: String) {
        guard let report = incomingCallPanel.takeReport(for: callID) else { return }
        lastGuardReport = report
        append(
            level: report.looksAutomated ? .warning : .info,
            message: "защита: \(report.summary)"
        )
    }


    // MARK: - Аудиотракт

    // Маршрут, эхоподавление, кодек и отчёт собеседника — свойства линии, а не
    // приложения: линий до трёх, и у каждой свой поток. Наружу отдаётся
    // активная (см. раздел «Линии»).

    /// Уровни для индикатора: микрофон и приём, от 0 до 1.
    /// Уровни живут отдельно — см. `AudioLevels`: они меняются двадцать раз в
    /// секунду, а `ObservableObject` не различает, какое свойство изменилось.
    let audioLevels = AudioLevels()

    private var levelTask: Task<Void, Never>?

    /// Сводки звука раз в 30 с и наблюдение за главным потоком — см.
    /// `AppModel+Diagnostics`.
    var mediaSummaryTask: Task<Void, Never>?
    var mainThreadWatch: Task<Void, Never>?

    /// Опрос уровней для индикатора.
    ///
    /// Опрос, а не поток событий: индикатор рисуется двадцать раз в секунду, а
    /// кадры приходят пятьдесят, и гнать через главный поток вдвое больше
    /// обновлений, чем видно глазу, незачем.
    func startLevelPolling() {
        levelTask?.cancel()
        streamWatch = InboundStreamWatch()
        lastStreamState = .flowing
        levelTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(.milliseconds(50))
                guard let self, let media else { return }
                audioLevels.update(input: media.inputLevel, output: media.outputLevel)
                reportInboundStream(of: media)
            }
        }
    }

    private var streamWatch = InboundStreamWatch()
    private var lastStreamState = InboundStreamWatch.State.flowing

    /// Говорит вслух, когда от собеседника не идёт поток.
    ///
    /// Разговор без единого принятого пакета снаружи неотличим от сломанного
    /// звука: в трубке тишина. Разница при этом принципиальная — чинить надо
    /// разные вещи, — и молчать о ней значит каждый раз начинать разбор с
    /// неверных гипотез. Ровно это и случилось на стенде 3 августа: 29 секунд
    /// разговора, принято ноль пакетов, и узнать об этом можно было только из
    /// сводки после звонка.
    ///
    /// Сообщение выводится на смене состояния, а не на каждом опросе: опрос идёт
    /// двадцать раз в секунду, и журнал был бы залит одинаковыми строками.
    private func reportInboundStream(of media: MediaSession) {
        guard let lineID = activeLineID else { return }

        // Пока приём выключен нами самими — на удержании, — ругаться на тишину
        // не на что: её устроили мы. Живой прогон 18 августа 2026 дал сорок
        // строк «поток прервался» подряд ровно на удержанной линии, плюс
        // ложную подпись под кнопкой. Наблюдение заводится заново при
        // возврате, поэтому у потока снова есть законная фора на разбег.
        guard media.isReceivingAudio else {
            streamWatch.reset()
            lastStreamState = .flowing
            return
        }

        let state = streamWatch.update(received: media.statistics.received)
        // Сравниваем состояния, а не их подробности: в подробностях лежит
        // счётчик секунд, и по нему «изменилось» верно всегда.
        guard state.kind != lastStreamState.kind else { return }
        let previous = lastStreamState
        lastStreamState = state

        switch state {
        case .neverStarted(let seconds):
            append(
                level: .warning,
                message: "от собеседника не пришло ни одного пакета за \(Int(seconds)) с"
                    + " — звук в трубке будет молчать, и дело не в устройстве"
            )
            setStatus(NSLocalizedString("Нет потока от собеседника", comment: "состояние линии"), on: lineID)

        case .stalled(let seconds):
            append(level: .warning, message: "поток от собеседника прервался \(Int(seconds)) с назад")
            setStatus(NSLocalizedString("Поток прервался", comment: "состояние линии"), on: lineID)

        case .flowing:
            guard previous.kind != .flowing else { return }
            append(level: .info, message: "поток от собеседника пошёл")
            if let line = line(lineID), Self.streamWarningStatuses.contains(line.status) {
                setStatus(line.isOnHold ? NSLocalizedString("На удержании", comment: "состояние линии") : NSLocalizedString("Разговор", comment: "состояние линии"), on: lineID)
            }
        }
    }

    /// Подпись линии при отказе транспорта медиа.
    ///
    /// Отдельной константой по той же причине, что и «Восстанавливаю звук…»:
    /// ставит её одно место, а снимает другое — наблюдение за потоком, когда
    /// пакеты пойдут снова. Разъехавшиеся строки означали бы подпись, которая
    /// не гаснет никогда.
    static let mediaFailureStatus = NSLocalizedString(
        "Сбой звука",
        comment: "состояние линии при отказе сокета или шифрования"
    )

    /// Подписи, которые ставит наблюдение за потоком. Снимает их оно же, и
    /// список нужен затем, чтобы не затереть чужую подпись — например
    /// «Восстанавливаю звук…» от пересборки тракта.
    ///
    /// «Сбой звука» здесь же, хотя ставит её не наблюдение: отказ приёма и
    /// молчание собеседника — про одно и то же с точки зрения оператора, и
    /// снимать подпись должен тот, кто первым увидит пошедшие пакеты.
    private static let streamWarningStatuses: Set<String> = [
        NSLocalizedString("Нет потока от собеседника", comment: "состояние линии"),
        NSLocalizedString("Поток прервался", comment: "состояние линии"),
        AppModel.mediaFailureStatus,
    ]

    /// Гарнитура в двустороннем режиме: у всей системы приглушён звук, и
    /// пользователю стоит про это сказать, пока он не решил, что сломались мы.
    var isHeadsetModeActive: Bool { audioRoute?.isHeadsetMode ?? false }

    /// Подпись линии, пока тракт пересобирается после неудачи. Вынесена в
    /// константу, потому что её ставит один обработчик, а снимает другой:
    /// разъехавшиеся строки означали бы надпись, которая никогда не гаснет.
    static let audioRecoveringStatus = NSLocalizedString(
        "Восстанавливаю звук…",
        comment: "состояние линии, пока пересобирается звуковой тракт"
    )

    /// Подпись линии, пока разговор идёт без микрофона.
    static let microphoneMissingStatus = NSLocalizedString(
        "Нет микрофона — вас не слышно",
        comment: "состояние линии: разговор только на приём"
    )

    private func handle(audio event: VoiceAudioEngine.Event, on lineID: String) {
        switch event {
        case .microphoneUnavailable(let reason):
            // Трубку не вешаем: клиента слышно, а оператор видит, что его — нет,
            // и может переключить гарнитуру или перезвонить. Отклонённый вызов
            // из очереди раздачи ушёл бы коллеге, а лид — в тишину.
            append(level: .warning, message: "разговор без микрофона: \(reason)")
            mutate(lineID) { $0.isMicrophoneMissing = true }
            setStatus(Self.microphoneMissingStatus, on: lineID)

        case .inputStalled(let deviceName):
            // не переводится: записи журнала приложения и Spark
            do {
                let display = deviceName.isEmpty ? "микрофон" : deviceName
                append(level: .warning, message: "звук: захват завис («\(display)»)")
                recordAudioRepair(stage: "захват", result: "нет кадров", device: display)
                recordHeadsetFailure("микрофон не отдаёт кадры: «\(display)»")
            }
            setStatus(Self.microphoneStalledStatus, on: lineID)

        case .microphoneRestored:
            append(level: .info, message: "микрофон вернулся")
            let wasStalled = line(lineID)?.status == Self.microphoneStalledStatus
            mutate(lineID) { $0.isMicrophoneMissing = false }
            if let line = line(lineID),
               line.status == Self.microphoneMissingStatus || line.status == Self.microphoneStalledStatus {
                setStatus(line.isOnHold ? NSLocalizedString("На удержании", comment: "состояние линии") : NSLocalizedString("Разговор", comment: "состояние линии"), on: lineID)
            }
            if wasStalled {
                // не переводится: запись журнала Spark
                do { recordHeadsetBack("микрофон снова отдаёт кадры") }
            }

        case .routeChanged(let route):
            mutate(lineID) { $0.audioRoute = route }
            append(level: .info, message: "звук: \(route.summary)")

        case .restarted(let reason):
            // Пересборка занимает около сотой доли секунды и слышна как
            // короткий провал. Сообщение нужно затем, чтобы жалобу «звук
            // дёрнулся» можно было связать с подключением наушников.
            append(level: .info, message: "звук: тракт пересобран (\(reason))")
            // Если до этого была серия попыток, на линии висит «Восстанавливаю
            // звук…». Снять её обязательно: надпись, которая осталась после
            // того, как всё починилось, врёт ровно так же, как её отсутствие
            // во время поломки.
            if let line = line(lineID),
               line.status == Self.audioRecoveringStatus || line.status == Self.microphoneStalledStatus {
                setStatus(line.isOnHold ? NSLocalizedString("На удержании", comment: "состояние линии") : NSLocalizedString("Разговор", comment: "состояние линии"), on: lineID)
            }

        case .restarting(let reason, let attempt):
            // Трубку НЕ вешаем. Перевод AirPods на телефон и обратно снимает
            // устройство на несколько секунд, и разговор это переживает — а
            // раньше не переживал: любая неудачная пересборка означала обрыв.
            // Оператору надо сказать, что происходит, иначе несколько секунд
            // тишины он прочтёт как «связь пропала» и положит трубку сам.
            append(level: .warning, message: "звук восстанавливается (попытка \(attempt)): \(reason)")
            setStatus(Self.audioRecoveringStatus, on: lineID)

        case .broken(let reason):
            // Вместо немедленного отбоя запускаем восстановление тракта (с
            // опциональным удержанием и переключением на встроенный запасной звук).
            append(level: .error, message: "звук пропал: \(reason)")
            if line(lineID)?.phase != .active {
                refreshRingback()
            } else if let session = line(lineID)?.media {
                beginAudioRecovery(on: lineID, session: session, reason: reason)
            } else {
                setStatus(NSLocalizedString("Звук пропал", comment: "состояние линии"), on: lineID)
            }
        }
    }

    /// Что показать в «Звуке»: устройства и то, во что обращается «системное по
    /// умолчанию».
    ///
    /// Снимок, а не четыре вычисляемых свойства, и это правка задержки, которую
    /// было видно глазом. Раньше раздел спрашивал CoreAudio из своего
    /// `onAppear`: окно успевало нарисоваться с пустыми списками и без строк «в
    /// звонке: …», а через мгновение строки появлялись — и оба выключателя
    /// съезжали вниз уже на глазах у человека. Опрос стоит десятки миллисекунд
    /// на главном потоке (перечисление устройств плюс несколько свойств у
    /// каждого), и звал его раздел четыре раза за одно открытие.
    ///
    /// Теперь ответ уже есть к первой отрисовке: снимок снимается один раз при
    /// запуске и обновляется по извещению CoreAudio — тому же, по которому
    /// список менялся и раньше.
    struct AudioCatalog {

        var inputs: [AudioDevice] = []
        var outputs: [AudioDevice] = []
        /// Во что обращается «системный по умолчанию» на этой машине. Правило —
        /// не устройство, и ответ у него меняется вместе с наушниками.
        var defaultInputName: String?
        var defaultOutputName: String?
    }

    @Published private(set) var audioCatalog = AudioCatalog()

    /// Наблюдатель за сменой устройств. Один на всё приложение: раздел
    /// «Звук» заводил своего на каждое открытие окна и снимал на закрытие.
    private var audioCatalogObservation: AudioDeviceCatalog.Observation?

    /// Микрофоны, доступные для выбора.
    var inputDevices: [AudioDevice] { audioCatalog.inputs }

    /// Устройства вывода, доступные для выбора.
    var outputDevices: [AudioDevice] { audioCatalog.outputs }

    /// Перечитать каталог. `devices()` зовётся **один раз**: прежние четыре
    /// вызова за открытие и были той самой задержкой.
    func refreshAudioCatalog() {
        let all = AudioDeviceCatalog.devices()
        let byName: (AudioDevice, AudioDevice) -> Bool = {
            $0.name.localizedCompare($1.name) == .orderedAscending
        }
        audioCatalog = AudioCatalog(
            inputs: all.filter(\.isInput).sorted(by: byName),
            outputs: all.filter(\.isOutput).sorted(by: byName),
            defaultInputName: AudioDeviceCatalog.defaultInput?.name,
            defaultOutputName: AudioDeviceCatalog.defaultOutput?.name
        )
        notifyAudioCatalogChangedForRecovery()
    }

    /// Есть ли на чём разговаривать: хотя бы один вход и хотя бы один выход.
    ///
    /// Ноутбук с закрытой крышкой на внешнем мониторе, машина без встроенного
    /// звука, вынутая USB-гарнитура — состояния обычные, а не исключительные. До
    /// 18 августа 2026 звонок в таком состоянии ронял приложение целиком:
    /// `AVAudioEngine.inputNode` на машине без устройств возбуждает исключение
    /// Objective-C. Движок теперь такой звонок отклоняет ошибкой, а панель до
    /// него и не доводит — и говорит человеку, чего не хватает.
    var hasAudioDevices: Bool {
        !audioCatalog.inputs.isEmpty && !audioCatalog.outputs.isEmpty
    }

    /// Подпись для линии и журнала, когда разговаривать не на чем.
    ///
    /// Каталог перечитывается на месте: между наблюдением за устройствами и
    /// нажатием «Позвонить» гарнитуру могли и подключить, и вынуть, а отказ по
    /// устаревшему снимку — это отказ на ровном месте.
    /// Нет выхода — принимать разговор не на чем. Без микрофона принять можно.
    func missingAudioOutputReason() -> String? {
        refreshAudioCatalog()
        guard audioCatalog.outputs.isEmpty else { return nil }
        return audioCatalog.inputs.isEmpty
            ? NSLocalizedString("Нет звуковых устройств", comment: "состояние линии: ни микрофона, ни выхода")
            : NSLocalizedString("Нет звукового выхода", comment: "состояние линии")
    }

    func missingAudioDeviceReason() -> String? {
        refreshAudioCatalog()
        switch (audioCatalog.inputs.isEmpty, audioCatalog.outputs.isEmpty) {
        case (true, true):
            return NSLocalizedString(
                "Нет звуковых устройств", comment: "состояние линии: ни микрофона, ни выхода"
            )
        case (true, false):
            return NSLocalizedString("Нет микрофона", comment: "состояние линии")
        case (false, true):
            return NSLocalizedString("Нет звукового выхода", comment: "состояние линии")
        default:
            return nil
        }
    }

    /// Начинает следить за устройствами. Зовётся один раз, при запуске.
    ///
    /// Слежка живёт всё время работы приложения, а не пока открыт раздел: снимок
    /// обязан быть готов **до** первой отрисовки, а значит не может заводиться
    /// вместе с ней.
    func startWatchingAudioDevices() {
        startMainThreadWatch()
        guard audioCatalogObservation == nil else { return }
        refreshAudioCatalog()
        audioCatalogObservation = AudioDeviceCatalog.observe { _ in
            Task { @MainActor [weak self] in self?.refreshAudioCatalog() }
        }
    }

    // MARK: - Набор номера

    /// Кнопка «Позвонить» заводит первую линию. Вторая и третья заводятся
    /// только консультацией: набирать вслепую поверх идущего разговора — это
    /// клиент, который слышит чужой набор.
    var canPlaceCall: Bool {
        // Устройства входят в условие, а не проверяются при нажатии.
        //
        // Живая проверка 19 августа 2026: панель писала «Нет звука», а зелёная
        // кнопка оставалась живой. Надпись при живой кнопке читается как
        // замечание, а не как запрет, — жать её человек будет, и правильно
        // сделает: ему сказали, что что-то не так, но не сказали, что нельзя.
        registration.isRegistered && lines.isEmpty && hasAudioDevices
    }

    /// Есть ли что набирать. Один плюс номером не считается: он признак
    /// формата, а не адрес.
    var hasDialedNumber: Bool { DialedNumber.isDialable(dialedNumber) }

    /// Нажатие на клавиатуру. В разговоре это тон, вне разговора — цифра номера.
    ///
    /// Одна кнопка на оба смысла — то, как устроен любой телефон: набирать
    /// номер во время разговора незачем, а вот попасть в голосовое меню нужно
    /// ровно теми же клавишами.
    func press(_ digit: Character) {
        if callPhase == .active {
            sendDTMF(digit)
        } else {
            append(digit)
        }
    }

    /// Что показывать в поле номера: набранное или уже отправленные тоны.
    var displayedNumber: String {
        callPhase == .active && !sentDTMF.isEmpty ? sentDTMF : dialedNumber
    }

    func append(_ digit: Character) {
        // Ни длину, ни допустимость символа здесь не проверяем: и то и другое
        // делает `didSet` самого поля, и правило одно на ввод с клавиатуры,
        // вставку из буфера и перезвон из истории.
        dialedNumber.append(digit)
    }

    func removeLastDigit() {
        guard !dialedNumber.isEmpty else { return }
        dialedNumber.removeLast()
    }

    func clearDialedNumber() {
        dialedNumber.removeAll()
    }

    // MARK: - Лог

    /// Не `private`: административный режим и самопроверка звука живут в
    /// расширениях соседними файлами, и своего пути в журнал у них быть не
    /// должно — иначе однажды появится вторая запись, которая не попадает в
    /// файл и не маскируется.
    func append(level: SIPLogLevel, message: String) {
        if level == .error {
            ClientEventLog.shared.noteError(message)
        }
        // В файл — до фильтра экрана и по своему уровню. Иначе «покажите
        // поменьше» на панели молча обрезало бы и то, ради чего журнал заводили.
        if let logFile, level >= settings.logFile.minimumLevel {
            logFile.write(message, level: level.rawValue)
        }

        #if DEBUG
        // Журнал приложения живёт только во вкладке «Диагностика», и при
        // запуске из скрипта его негде посмотреть. Флаг зеркалит его в stderr.
        if ProcessInfo.processInfo.arguments.contains("--log-to-stderr") {
            FileHandle.standardError.write(Data("[\(level.rawValue)] \(message)\n".utf8))
        }
        #endif

        guard level >= settings.minimumLogLevel else { return }
        log.append(LogEntry(date: Date(), level: level, message: message))
        if log.count > Self.logCapacity {
            log.removeFirst(log.count - Self.logCapacity)
        }
    }

    func clearLog() {
        log.removeAll()
    }

    var logText: String {
        log.map { entry in
            let time = TimeText.withSeconds.string(from: entry.date)
            return "\(time) [\(entry.level.rawValue)] \(entry.message)"
        }
        .joined(separator: "\n")
    }

    // MARK: - Настройки

    /// Пока открыто окно «Управление», на диск не пишется ничего.
    ///
    /// Правки живут в памяти и откатываются по «Отменить». Иначе «сохранения на
    /// горячую нет» было бы неправдой: наблюдатель `settings` пишет файл на
    /// каждое движение ползунка, и передумать после этого было бы уже нечем.
    func persistSettings() {
        guard !isHoldingSettingsWrites else { return }
        do {
            try SettingsStore.save(settings)
        } catch {
            append(level: .error, message: "не удалось сохранить настройки: \(error.localizedDescription)")
        }
    }

    func applyLabPreset(_ preset: AppSettings.LabPreset) {
        guard canSwitchProfile else {
            refuseProfileChange()
            return
        }
        settings.profiles.upsert(
            preset.account,
            label: preset.label,
            site: preset.site,
            acceptsAnyTLSCertificate: preset.acceptsAnyTLSCertificate
        )
        settings.minimumLogLevel = preset.minimumLogLevel
        append(level: .info, message: "применены настройки лаборатории: \(preset.account.username)")
    }

    // MARK: - Профили

    var profiles: [SIPProfile] { settings.profiles.profiles }

    var activeProfileID: UUID { settings.profiles.activeID }

    /// Менять профиль в разговоре нельзя — по той же причине, по которой в M6b
    /// запрещено отключение: смена профиля снимает регистрацию и закрывает
    /// диалоги. Кнопка стоит в настройках, а трубка от этого кладётся так же.
    var canSwitchProfile: Bool { lines.isEmpty }

    func refuseProfileChange() {
        append(level: .warning, message: "смена профиля недоступна: идёт разговор")
        callStatus = NSLocalizedString("Сначала завершите разговор", comment: "состояние линии")
    }

    /// Делает профиль активным: снимает регистрацию со старого и, если у нового
    /// есть пароль, поднимает её заново.
    ///
    /// Молча оставаться отключённым нельзя — оператор нажал на профиль, а не на
    /// «Отключить», — но и подключиться без пароля не получится. Поэтому второй
    /// случай проговаривается вслух, и говорится он про настройку профиля:
    /// вписывать пароль оператору нечем и незачем.
    func selectProfile(_ id: UUID) async {
        guard id != settings.profiles.activeID else { return }
        guard settings.profiles[id] != nil else { return }
        guard canSwitchProfile else {
            refuseProfileChange()
            return
        }

        let wasConnected = agent != nil
        if wasConnected { await disconnect() }

        settings.profiles.activate(id)
        append(level: .info, message: "профиль: \(profileTitle(id))")
        // История жёстко ограничена активным профилем, поэтому она обязана
        // смениться вместе с ним — в том числе в уже открытом окне.
        historyDidChangeProfile()

        guard wasConnected else { return }
        if !settings.sipPassword.isEmpty {
            await connect()
        } else {
            append(level: .warning, message: "у профиля не задан пароль — подключение не восстановлено")
            callStatus = NSLocalizedString("Профиль без пароля", comment: "состояние линии")
        }
    }

    /// Добавляет пустой профиль и делает его активным: заполнять его всё равно
    /// сразу же. Сервер и транспорт наследуются от текущего — обычно добавляют
    /// второй добавочный на той же АТС.
    func addProfile() {
        guard canSwitchProfile else {
            refuseProfileChange()
            return
        }
        // Рабочее место наследуется от текущего профиля: второй добавочный
        // заводят с того же места, что и первый. Доверие к сертификату — нет,
        // у него безопасное умолчание.
        settings.profiles.add(
            SIPProfile.blank(basedOn: settings.account, site: settings.profiles.active.site)
        )
        append(level: .info, message: "добавлен профиль")
    }

    /// Удаляет профиль вместе с его паролем.
    ///
    /// Пароль уходит с профилем сам: он его поле. Отдельной проверки «не делит
    /// ли эту запись кто-то ещё» больше нет — делить стало нечего.
    func removeProfile(_ id: UUID) async {
        let isActive = id == settings.profiles.activeID
        if isActive {
            guard canSwitchProfile else {
                refuseProfileChange()
                return
            }
            if agent != nil { await disconnect() }
        }

        guard settings.profiles[id] != nil else { return }
        settings.profiles.remove(id)
        append(level: .info, message: "профиль удалён вместе с паролем")
    }

    /// Метка пишется как введена, без подрезки пробелов: подрезать на каждом
    /// нажатии — значит не дать набрать метку из двух слов.
    func renameProfile(_ id: UUID, to label: String) {
        settings.profiles.rename(id, to: label)
    }

    /// Переезд между офисом и удалёнкой: пометка, адрес АТС и перерегистрация.
    ///
    /// **Вернулась 19 августа 2026** — вместе с разделом «Работа» в настройках
    /// менеджера. В этапе 5 её убрали по доводу «рабочее место у машины одно и
    /// не меняется»; довод верен для машины и неверен для человека — тот же
    /// менеджер с тем же номером работает то из офиса, то из дома. Новое здесь
    /// одно: переключает не администратор, а сам менеджер, и потому метод
    /// молчалив к ошибкам настройки — он не открывает закрытых настроек, а
    /// пользуется парой адресов, которую туда уже вписали.
    ///
    /// **Переезд, а не пометка.** Вместе с рабочим местом меняется адрес АТС:
    /// изнутри внутренний, снаружи внешний. Одно без другого бессмысленно — из
    /// дома внутренний адрес недостижим, а из офиса внешний ведёт на тот же
    /// сервер длинной дорогой через шлюз.
    ///
    /// Адрес переписывается **только у профиля из пары**: лабораторный
    /// `127.0.0.1` и чужая АТС остаются на месте — пометка не должна незаметно
    /// уводить профиль на другой сервер. Такой профиль получает только пометку,
    /// и журнал об этом говорит.
    ///
    /// Перерегистрация нужна ровно из-за адреса. Пометка сама по себе решает
    /// только, стучать ли перед следующим подключением, и рвать ради неё живую
    /// регистрацию незачем; стук уйдёт сам на первой же регистрации по новому
    /// адресу.
    func setProfileSite(_ site: SIPProfileSite, for id: UUID) async {
        guard let profile = settings.profiles[id], profile.site != site else { return }
        // Переезд снимает регистрацию, значит запрет тот же, что у смены
        // профиля и у отключения из M6b: посреди разговора — нельзя.
        guard canSwitchProfile else {
            refuseProfileChange()
            return
        }

        let addresses = settings.siteAddresses
        let currentHost = profile.account.domain
        let newHost = addresses.host(for: site)
        let movesAddress =
            !addresses.isEmpty && addresses.recognizes(currentHost) && newHost != nil
            && newHost != currentHost

        let wasConnected = agent != nil
        if movesAddress && wasConnected { await disconnect() }

        _ = settings.profiles.setSite(site, for: id)

        if movesAddress, let newHost {
            // Пароль переносить не нужно: он поле профиля и переезжает вместе
            // с ним.
            var moved = settings.profiles[id]?.account
            moved?.domain = newHost
            if let moved, settings.profiles.setAccount(moved, for: id) {
                append(
                    level: .info,
                    message: "профиль \(profileTitle(id)): \(site.title), адрес АТС \(currentHost) → \(newHost)"
                )
            }
        } else {
            // не переводится: строка журнала — он остаётся техническим, потому
            // что его сравнивают между машинами (решение этапа 8).
            let kept = addresses.recognizes(currentHost)
                ? ""
                : ", адрес \(currentHost) оставлен как есть"
            append(level: .info, message: "профиль \(profileTitle(id)): \(site.title)" + kept)
        }

        guard wasConnected, movesAddress else { return }
        if !settings.sipPassword.isEmpty {
            await connect()
        } else {
            append(level: .warning, message: "у профиля не задан пароль — подключение не восстановлено")
            callStatus = NSLocalizedString("Профиль без пароля", comment: "состояние линии")
        }
    }

    /// Где стоит рабочее место активного профиля — для раздела «Работа».
    ///
    /// `.automatic` наружу не выходит: менеджеру нечего ответить на «по адресу
    /// сервера», он знает только, откуда он сегодня работает. Догадка по адресу
    /// остаётся умолчанием модели, а на экране показывается тем из двух, к чему
    /// она сейчас сводится.
    var workplaceSite: SIPProfileSite {
        let profile = settings.profiles.active
        // Тем же `resolvedSite`, каким решает стук: два ответа на экране и в
        // сети обязаны совпадать, иначе «Офис» показан, а стучим мы как из
        // дома.
        return PortKnockPolicy.resolvedSite(
            serverHost: profile.account.signalingEndpoint.host,
            site: profile.site
        )
    }

    /// «Исправить сеть»: стук по портам один раз, прямо сейчас.
    ///
    /// Существует на случай, когда доступ потерян не по нашей логике: сменился
    /// публичный адрес, шлюз забыл прежний, а приложение считает себя
    /// подключённым. Пропуск по времени здесь не действует — повод тот же, что
    /// у повтора после отказа, и пропускать его нельзя.
    ///
    /// Стучим независимо от пометки рабочего места: кнопку нажимают тогда, когда
    /// что-то уже не работает, и спорить с человеком в этот момент неуместно.
    func repairNetwork() async {
        // Место закреплено за офисом: снаружи стучаться незачем. Проверка и
        // здесь, а не только погашенной кнопкой, — кнопка не единственный
        // вызывающий навсегда.
        guard !isNetworkRepairLocked else {
            networkRepairStatus = NSLocalizedString("Место закреплено за офисом", comment: "«Исправить сеть»")
            return
        }
        guard !settings.portKnock.isEmpty else {
            networkRepairStatus = NSLocalizedString("Стук выключен в настройках", comment: "«Исправить сеть»")
            return
        }
        let host = settings.account.signalingEndpoint.host
        let log: PortKnocker.Log = { [weak self] level, message in
            Task { @MainActor in self?.append(level: level, message: message) }
        }
        guard let knocker = PortKnocker.forServer(
            host,
            site: .remote,
            sequence: settings.portKnock,
            log: log
        ) else {
            networkRepairStatus = NSLocalizedString("Стучать некуда", comment: "«Исправить сеть»")
            return
        }

        networkRepairStatus = String(
            format: NSLocalizedString("Открываем дорогу до %@…", comment: "«Исправить сеть»"),
            host
        )
        append(level: .info, message: "«Исправить сеть»: стук по требованию, адрес \(host)")
        await knocker.openPath(reason: .retry)
        // Успех здесь недоказуем: правило срабатывает на исходящий пакет, а
        // ответа может не быть вовсе. Единственная настоящая проверка — это
        // прошедшая следом регистрация, и её делает не эта кнопка.
        networkRepairStatus = NSLocalizedString(
            "Готово. Если не помогло — переподключитесь",
            comment: "«Исправить сеть»"
        )
    }

    /// Подпись профиля для списка и журнала.
    func profileTitle(_ id: UUID) -> String {
        guard let profile = settings.profiles[id] else {
            return NSLocalizedString("профиль", comment: "профиль, которого уже нет")
        }
        return profile.title.isEmpty
            ? NSLocalizedString("новый профиль", comment: "профиль без подписи")
            : profile.title
    }
}
