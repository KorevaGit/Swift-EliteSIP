import AdminAccess
import AppKit
import CallGuard
import CallHistory
import Diagnostics
import Foundation
import MediaCore
import PanelLink
import SIPCore

/// Всё, что приложение помнит между запусками, кроме пароля.
///
/// Один плоский `Codable` с версией схемы — под будущую синхронизацию с
/// EliteDash и баш-скрипт провижининга: им нужен предсказуемый формат, который
/// можно сгенерировать снаружи и положить в файл.
extension ClosedRange where Bound == Int {

    /// Те же границы дробными — под ползунок, который умеет только `Double`.
    /// Иначе пределы пришлось бы писать дважды и однажды разойтись.
    var asDouble: ClosedRange<Double> { Double(lowerBound)...Double(upperBound) }
}

extension Comparable {

    /// Загоняет значение в границы. Нужно ровно затем, зачем нужны сами
    /// границы: правленный руками файл настроек может принести и ноль колонок,
    /// и тысячу точек высоты, а приложение обязано открыться и с таким файлом.
    func clamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

struct AppSettings: Codable, Sendable, Equatable {

    /// Версия схемы. Растёт, когда формат меняется несовместимо.
    ///
    /// 1 — единственный `account`. 2 — список профилей с активным (M7b).
    static let currentSchemaVersion = 2

    var schemaVersion: Int = AppSettings.currentSchemaVersion

    /// Ревизия однократных правок значений — в отличие от схемы, формат она не
    /// меняет. Каждая правка выполняется один раз: файл, прочитанный однажды,
    /// сохраняется уже с текущей ревизией, и сознательный выбор после неё не
    /// перезаписывается при следующем запуске.
    ///
    /// 1 — штатный повтор стука 600 с становится 3600 с, нестандартные
    /// значения остаются.
    /// 2 — файл журнала включается, а уровень в файле опускается до debug, где
    /// идёт SIP-трасса: без неё разбор инцидента 724 упёрся в пустоту. Явное
    /// выключение после этой ревизии сохраняется.
    static let currentSettingsRevision = 2

    var settingsRevision: Int = AppSettings.currentSettingsRevision

    /// Сохранённые учётные записи. Зарегистрирован одновременно ровно один
    /// профиль — активный.
    var profiles: SIPProfileList
    var audio: AudioSettings = AudioSettings()

    /// Защита приёма вызова от автокликеров.
    ///
    /// Ключ в файле остался прежним (`incomingCall`): у `CallGuardPolicy` те же
    /// три поля, что были у настроек окна, а остальные её декодер добирает
    /// значениями по умолчанию. Файл настроек от обновления не пострадает.
    var incomingCall: CallGuardPolicy

    /// Автоподъём входящего: выключен, всегда или по SIP-заголовку.
    ///
    /// Общий на все профили, как и прочие настройки приёма. Управляется
    /// панелью полем `autoAnswer`. Во время разговора не срабатывает ни в
    /// каком режиме: второй вызов занятому агент отклоняет сам.
    var autoAnswer: AutoAnswerMode = .off

    /// Номера для режима автоподъёма «По списку». Сравниваются с номером
    /// звонящего по цифрам. В других режимах хранится, но не действует.
    var callFilter = RoutingPolicy()
    var autoTransfer = RoutingPolicy()
    var autoAnswerNumbers: [AutoAnswerNumber] = []

    /// Прятать ли мобильный номер звонящего под маской `+7**********` — в окне
    /// входящего, в шапке панели и в истории.
    ///
    /// Умолчание — прятать. Отделам, которые перезванивают клиенту сами, номер
    /// нужен открытым; решает панель полем `masksMobileNumbers` или
    /// администратор в «Управление → Входящие». Городские и внутренние номера
    /// видны всегда, исходящие не маскируются никогда.
    var masksMobileNumbers: Bool = true
    var ringtone: RingtoneSettings = RingtoneSettings()
    var dtmf: DTMFSettings = DTMFSettings()
    var conference: ConferenceSettings = ConferenceSettings()

    /// Подписи раздач из Spark — см. `QueueDirectory`.
    var queues: QueueDirectory = QueueDirectory()

    var minimumLogLevel: SIPLogLevel

    /// Журнал в файле. Отдельно от `minimumLogLevel`: на экране нужен короткий,
    /// в файле — подробный.
    var logFile: LogFileSettings = LogFileSettings()

    /// Локальная история звонков: вести ли её и сколько дней хранить.
    ///
    /// Схема не выросла: старый файл читается терпимым декодером и получает
    /// умолчания — история включена, срок 30 дней. Версия растёт от
    /// несовместимости, а не от прибавления.
    var history: CallHistorySettings = CallHistorySettings()

    /// Светлая тема, тёмная или как в системе.
    ///
    /// Схема не выросла: старый файл читается терпимым декодером и получает
    /// `.system` — ровно прежнее поведение, когда приложение просто следовало
    /// за системой.
    var appearance: AppearanceSetting = .system

    /// Показывать приложение без стекла — так, как оно выглядит на системах до
    /// macOS 26.
    ///
    /// Оформлений два (`Theme.Chrome`), и обычно вариант выбирает версия
    /// системы. Это — ручной перевод на обычный, и не для одного окна: матовые
    /// поверхности вместо стекла во всех окнах, а в «Управлении» ещё и список
    /// слева на системном фоне с разделителем вместо плавающей вставки.
    ///
    /// Нужен по двум причинам. Первая: обычный вариант надо кому-то смотреть
    /// глазами, а на машине с Tahoe он иначе не показывается вовсе — и до
    /// первой установки на Catalina мы о нём знаем только то, что он собрался.
    /// Вторая: стекло нравится не всем, а окно администратора открывают надолго.
    ///
    /// Обратного перевода нет: включить стекло там, где его нет в системе,
    /// нельзя, и на старых системах этот переключатель ничего не меняет.
    ///
    /// Схема не выросла: старый файл читается терпимым декодером и получает
    /// `false` — ровно прежнее поведение, когда вариант выбирала только версия.
    var plainChrome: Bool = false

    /// Ползунки громкости собеседника и микрофона на главном окне — «Оформление
    /// → Ползунки громкости на главном окне», как в Windows и Linux. Без них в
    /// ряду клавиш появляется четвёртая — микрофон. Старый файл получает
    /// `true`: ползунки и есть новый вид панели.
    var showsPanelVolume: Bool = true

    /// Панель поверх всех окон и в покое — «Поверх всех окон» Windows 1.0.4,
    /// включено по умолчанию, как там. Выключено — поверх только в разговоре.
    var panelAlwaysOnTop: Bool = true

    /// Фоновые обои окон — с Windows-клиентом 1.0.4. Старый файл без поля
    /// получает «без обоев».
    var background = BackgroundSettings()

    /// Предустановки — сохранённые копии настроек рабочего места.
    ///
    /// Схема не выросла: старый файл читается терпимым декодером и получает
    /// пустой список — ровно прежнее поведение, когда каждое место настраивали
    /// с нуля.
    var presets: [SettingsPreset] = []

    /// По какой предустановке настроена эта машина и когда.
    ///
    /// Пустое имя — «настроена вручную». Нужно затем, что список предустановок
    /// отвечал на вопрос «какие шаблоны у нас есть», но не отвечал на «а это
    /// место по какому заведено»: заводская предустановка мастера первого
    /// запуска в список не попадает вовсе, и администратор, открывший раздел на
    /// готовой машине, видел пустоту. Живая проверка 19 августа 2026.
    ///
    /// В снимок предустановки не идёт: происхождение принадлежит машине, а не
    /// шаблону, — см. `SettingsPreset.stripped`.
    var appliedPresetName: String = ""
    var appliedPresetAt: Date?

    /// Административный доступ: пароль и то, кто управляет настройками.
    ///
    /// Схема не выросла до 3, хотя поле новое: старый файл читается терпимым
    /// декодером и получает `AdminSettings()` — «пароль не задан, управляет
    /// администратор этой машины». Это ровно прежнее поведение, а версия схемы
    /// растёт от несовместимости, а не от прибавления.
    var admin: AdminSettings = AdminSettings()

    /// На каком месте стоит мастер первоначальной настройки (этап 9).
    ///
    /// Умолчание — `.passed`, и это главное в поле. Мастер показывается по
    /// **отсутствию файла настроек**, а не по этому признаку: у машин беты файл
    /// есть и признака в нём нет, и умолчание `.needed` погнало бы их всех в
    /// мастер при первом же обновлении — требовать административный пропуск у
    /// сотрудников, которые его не знают.
    ///
    /// Само поле нужно ровно для двух случаев, когда файл есть, а мастер не
    /// пройден: `.awaitingFinale` — всё применено и приложение перезапустилось
    /// ради языка и стекла, остался последний экран; `.needed` — машину сбросили,
    /// и настройки записались обратно умолчаниями.
    var firstRun: FirstRunStage = .passed

    /// Что машина знает о панели EliteSIP (M9).
    ///
    /// Всё, что здесь лежит, приезжает пакетом активации и живёт до сброса
    /// машины. Пустой блок означает «машину поднимали не ключом» — вручную, из
    /// файла или предустановкой, — и это обычное состояние, а не недонастройка.
    var panel: PanelSettings = PanelSettings()

    /// Доверять любому сертификату TLS активного профиля.
    ///
    /// Отключает защиту от подмены сервера: перехватчик увидит и пароль, и
    /// разговор. Существует ровно ради самоподписанного сертификата
    /// лаборатории на localhost. В бою должно быть выключено.
    ///
    /// Хранится в профиле, а не здесь: это свойство сервера. Общим на
    /// приложение оно оставалось включённым после переключения с лабораторного
    /// профиля на боевой — молча и ровно в том случае, ради которого его
    /// включали один раз.
    var acceptsAnyTLSCertificate: Bool {
        get { profiles.active.acceptsAnyTLSCertificate }
        set { profiles.active.acceptsAnyTLSCertificate = newValue }
    }

    /// Стук по портам для удалённого рабочего места.
    ///
    /// В интерфейс не выведено намеренно: сотруднику эту последовательность не
    /// объяснить и незачем — для него подключение должно просто работать, как
    /// оно «просто работало» со скриптом. Но в файле настроек она лежит и
    /// правится, потому что живёт на чужом шлюзе и может измениться без нас.
    var portKnock: PortKnockSequence = .production

    /// Пара адресов одной АТС: изнутри и снаружи.
    ///
    /// Убрана в этапе 5 и возвращена 19 августа 2026 вместе с разделом
    /// «Работа» в настройках менеджера. Довод, по которому её убирали, —
    /// «рабочее место у машины одно и не меняется» — верен для машины и неверен
    /// для человека: тот же менеджер с тем же номером работает то из офиса, то
    /// из дома, и переключает это он сам, а не администратор.
    ///
    /// Схема не выросла: старый файл читается терпимым декодером и получает
    /// заводскую пару — то же, что стояло бы на свежей машине.
    var siteAddresses: SIPSiteAddresses = .production

    /// Учётная запись активного профиля.
    ///
    /// Остальное приложение работает ровно с одной учёткой — той, которой
    /// сейчас регистрируются, — и после появления списка это не изменилось.
    /// Поэтому доступ к ней остался прежним свойством, а не разошёлся по коду
    /// цепочками `profiles.active.account`.
    var account: SIPAccount {
        get { profiles.active.account }
        set { profiles.active.account = newValue }
    }

    /// Пароль активного профиля — тем же коротким путём, что и учётка.
    ///
    /// Живёт в настройках, а не в связке ключей (решение от 5 августа 2026,
    /// см. `SIPProfile`): это часть настройки рабочего места, которую делает
    /// администратор, а не секрет того, кто за машиной сидит.
    var sipPassword: String {
        get { profiles.active.password }
        set { profiles.active.password = newValue }
    }

    /// Свой почленный инициализатор: наличие `init(from:)` отменяет
    /// синтезированный.
    init(
        schemaVersion: Int = AppSettings.currentSchemaVersion,
        profiles: SIPProfileList,
        audio: AudioSettings = AudioSettings(),
        incomingCall: CallGuardPolicy = CallGuardPolicy(),
        queues: QueueDirectory = QueueDirectory(),
        ringtone: RingtoneSettings = RingtoneSettings(),
        dtmf: DTMFSettings = DTMFSettings(),
        conference: ConferenceSettings = ConferenceSettings(),
        minimumLogLevel: SIPLogLevel = .info,
        logFile: LogFileSettings = LogFileSettings(),
        history: CallHistorySettings = CallHistorySettings(),
        admin: AdminSettings = AdminSettings(),
        acceptsAnyTLSCertificate: Bool = false,
        portKnock: PortKnockSequence = .production,
        siteAddresses: SIPSiteAddresses = .production
    ) {
        self.schemaVersion = schemaVersion
        self.profiles = profiles
        self.audio = audio
        self.incomingCall = incomingCall
        self.queues = queues
        self.ringtone = ringtone
        self.dtmf = dtmf
        self.conference = conference
        self.minimumLogLevel = minimumLogLevel
        self.logFile = logFile
        self.history = history
        self.admin = admin
        self.portKnock = portKnock
        self.siteAddresses = siteAddresses
        // После `profiles`: свойство живёт в активном профиле.
        self.acceptsAnyTLSCertificate = acceptsAnyTLSCertificate
    }

    /// Разбор терпим к отсутствующим полям.
    ///
    /// Синтезированный декодер этого не умеет: значение по умолчанию у свойства
    /// он игнорирует и падает на первом же незнакомом файле. А падение здесь —
    /// это молчаливый откат к пустым настройкам в `SettingsStore.load`, то есть
    /// потерянная учётная запись при обычном обновлении версии.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Прочитанная версия схемы наружу не выходит: файл, прочитанный
        // однажды, сохраняется уже во второй схеме. Держать в модели «версию,
        // которая была» значило бы записать её обратно и мигрировать ещё раз.
        _ = try container.decodeIfPresent(Int.self, forKey: .schemaVersion)
        schemaVersion = AppSettings.currentSchemaVersion
        let storedRevision = (try? container.decodeIfPresent(Int.self, forKey: .settingsRevision)).flatMap { $0 } ?? 0
        settingsRevision = AppSettings.currentSettingsRevision
        profiles = try AppSettings.decodedProfiles(from: decoder)
        audio = try container.decodeIfPresent(AudioSettings.self, forKey: .audio) ?? AudioSettings()
        incomingCall = try container.decodeIfPresent(
            CallGuardPolicy.self, forKey: .incomingCall
        ) ?? CallGuardPolicy()
        // Незнакомое значение — выключенный автоподъём, а не сломанный файл.
        autoAnswer = (try? container.decodeIfPresent(AutoAnswerMode.self, forKey: .autoAnswer)).flatMap { $0 } ?? .off
        callFilter = try container.decodeIfPresent(RoutingPolicy.self, forKey: .callFilter) ?? RoutingPolicy()
        autoTransfer = try container.decodeIfPresent(RoutingPolicy.self, forKey: .autoTransfer) ?? RoutingPolicy()
        autoAnswerNumbers =
            (try? container.decodeIfPresent([AutoAnswerNumber].self, forKey: .autoAnswerNumbers)).flatMap { $0 } ?? []
        // Старый файл поля не знает — и номера от обновления открыться не должны.
        masksMobileNumbers =
            (try? container.decodeIfPresent(Bool.self, forKey: .masksMobileNumbers)).flatMap { $0 } ?? true
        queues = try container.decodeIfPresent(QueueDirectory.self, forKey: .queues) ?? QueueDirectory()
        ringtone = try container.decodeIfPresent(RingtoneSettings.self, forKey: .ringtone) ?? RingtoneSettings()
        dtmf = try container.decodeIfPresent(DTMFSettings.self, forKey: .dtmf) ?? DTMFSettings()
        conference =
            try container.decodeIfPresent(ConferenceSettings.self, forKey: .conference)
                ?? ConferenceSettings()
        minimumLogLevel = try container.decodeIfPresent(SIPLogLevel.self, forKey: .minimumLogLevel) ?? .info
        // Файла настроек без этого ключа достаточно, чтобы журнал заработал:
        // умолчание включено. Диагностика, которую надо сперва включить, не
        // помогает там, где нужна, — жалоба всегда про то, что уже случилось.
        logFile = try container.decodeIfPresent(LogFileSettings.self, forKey: .logFile) ?? LogFileSettings()
        // Умолчание тоже включено, и по той же причине: историю открывают,
        // чтобы вспомнить уже состоявшийся звонок, а «сперва включите» на этот
        // вопрос не отвечает.
        history =
            try container.decodeIfPresent(CallHistorySettings.self, forKey: .history)
                ?? CallHistorySettings()
        // Испорченный блок доступа читается как «пароля нет», а не роняет весь
        // файл: иначе одна битая строка стоила бы учётной записи. Открытые
        // настройки на машине, где пароль был, заметят сразу — в отличие от
        // потерянного профиля.
        admin = (try? container.decodeIfPresent(AdminSettings.self, forKey: .admin)) ?? AdminSettings()
        portKnock =
            try container.decodeIfPresent(PortKnockSequence.self, forKey: .portKnock) ?? .production
        siteAddresses =
            try container.decodeIfPresent(SIPSiteAddresses.self, forKey: .siteAddresses) ?? .production
        // Оформление читается здесь же — и до этой строки не читалось вовсе.
        //
        // Свойству хватало значения по умолчанию, чтобы код собрался, а
        // терпимый декодер молча оставлял его нетронутым: тема записывалась в
        // файл синтезированным `encode(to:)` и терялась при следующем запуске.
        // Снаружи это выглядело как «настройка темы не работает» — и так и было.
        appearance = try container.decodeIfPresent(
            AppearanceSetting.self, forKey: .appearance
        ) ?? .system
        plainChrome = try container.decodeIfPresent(Bool.self, forKey: .plainChrome) ?? false
        showsPanelVolume = try container.decodeIfPresent(Bool.self, forKey: .showsPanelVolume) ?? true
        panelAlwaysOnTop = (try? container.decodeIfPresent(Bool.self, forKey: .panelAlwaysOnTop)).flatMap { $0 } ?? true
        background = (try? container.decodeIfPresent(BackgroundSettings.self, forKey: .background)).flatMap { $0 }
            ?? BackgroundSettings()
        // Испорченная предустановка читается как «их нет», а не роняет весь
        // файл: по той же причине, что и блок доступа. Потерять шаблон обидно,
        // потерять из-за него учётную запись — несоизмеримо хуже.
        presets = (try? container.decodeIfPresent([SettingsPreset].self, forKey: .presets)) ?? []
        appliedPresetName = (try? container.decodeIfPresent(String.self, forKey: .appliedPresetName)) ?? ""
        appliedPresetAt = try? container.decodeIfPresent(Date.self, forKey: .appliedPresetAt)
        // Отсутствие ключа означает «пройден», а не «нужен»: файл есть — значит
        // машину уже настраивали. Умолчание наоборот погнало бы в мастер все
        // машины беты при обновлении. Незнакомое значение читается так же
        // терпимо, как у `site`: файл правят руками, и опечатка в нём не должна
        // запирать приложение мастером.
        firstRun =
            (try? container.decodeIfPresent(FirstRunStage.self, forKey: .firstRun))
            .flatMap { $0 } ?? .passed
        // Испорченный блок читается как «панели нет», а не роняет файл: по той
        // же причине, что блок доступа и предустановки. Машина, потерявшая
        // связь с панелью, продолжает звонить — это прямо записано в M7c и в
        // границах M9.
        panel = (try? container.decodeIfPresent(PanelSettings.self, forKey: .panel)) ?? PanelSettings()
        // Доверие к сертификату переехало в профиль. Общий ключ старого файла
        // достаётся активному профилю, а не всем: включали его ради одного
        // сервера, и раздать его остальным значило бы размножить ровно ту
        // ошибку, из-за которой поле и переехало.
        let legacyTrust = try decoder.container(keyedBy: LegacyKeys.self)
        if let trusted = try legacyTrust.decodeIfPresent(
            Bool.self, forKey: .acceptsAnyTLSCertificate
        ), trusted, !profiles.active.acceptsAnyTLSCertificate {
            profiles.active.acceptsAnyTLSCertificate = true
        }
        applyRevisions(from: storedRevision)
    }

    /// Однократные правки значений — см. `settingsRevision`.
    private mutating func applyRevisions(from stored: Int) {
        if stored < 1, portKnock.repeatIntervalSeconds == PortKnockSequence.legacyRepeatIntervalSeconds {
            portKnock.repeatIntervalSeconds = PortKnockSequence.defaultRepeatIntervalSeconds
        }
        if stored < 2 {
            logFile.isEnabled = true
            logFile.minimumLevel = .debug
        }
    }

    /// Ключи, которых в модели больше нет: схема 1 целиком и поля, переехавшие
    /// в профиль.
    ///
    /// Отдельным типом, а не лишними случаями в `CodingKeys`: синтезированный
    /// `encode(to:)` перебирает именно `CodingKeys`, и случай без хранимого
    /// свойства сломал бы синтез. Заодно видно, что ключ читается и не пишется.
    private enum LegacyKeys: String, CodingKey {
        case account
        case acceptsAnyTLSCertificate
    }

    /// Список профилей из файла любой из двух схем.
    ///
    /// Решает наличие ключа, а не номер версии: файл провижининга или правка
    /// руками вполне может нести профили при версии 1, и «мигрировать» такой
    /// файл значило бы выбросить всё, кроме первого профиля. Отсутствие обоих
    /// ключей — первый запуск, а не порча: получится один пустой профиль.
    private static func decodedProfiles(from decoder: Decoder) throws -> SIPProfileList {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if let stored = try container.decodeIfPresent(SIPProfileList.self, forKey: .profiles) {
            return stored
        }
        let legacy = try decoder.container(keyedBy: LegacyKeys.self)
        if let account = try legacy.decodeIfPresent(SIPAccount.self, forKey: .account) {
            return SIPProfileList(migrating: account)
        }
        return SIPProfileList()
    }

    /// Файловый журнал.
    ///
    /// Уровень отдельный от экранного и по умолчанию подробнее: на панели
    /// пятьсот строк живут в памяти и нужны для быстрого взгляда, а в файл
    /// пишется то, по чему потом разбирают жалобу. Разбирать «info» бесполезно —
    /// в нём нет ни кодов ответов, ни причин пересогласования.
    struct LogFileSettings: Codable, Sendable, Equatable {

        var isEnabled: Bool = true
        var minimumLevel: SIPLogLevel = .debug

        /// Потолок одного файла в мегабайтах.
        var maximumFileMegabytes: Int = 4

        /// Сколько отложенных файлов держим, не считая текущего.
        var keptFiles: Int = 5

        /// Сколько дней храним отложенные файлы. Записи содержат номера лидов,
        /// поэтому «хранить вечно» — решение не про диск.
        var maximumAgeInDays: Int = 14

        init(
            isEnabled: Bool = true,
            minimumLevel: SIPLogLevel = .debug,
            maximumFileMegabytes: Int = 4,
            keptFiles: Int = 5,
            maximumAgeInDays: Int = 14
        ) {
            self.isEnabled = isEnabled
            self.minimumLevel = minimumLevel
            self.maximumFileMegabytes = maximumFileMegabytes
            self.keptFiles = keptFiles
            self.maximumAgeInDays = maximumAgeInDays
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
            minimumLevel = try container.decodeIfPresent(SIPLogLevel.self, forKey: .minimumLevel) ?? .debug
            maximumFileMegabytes =
                try container.decodeIfPresent(Int.self, forKey: .maximumFileMegabytes) ?? 4
            keptFiles = try container.decodeIfPresent(Int.self, forKey: .keptFiles) ?? 5
            maximumAgeInDays = try container.decodeIfPresent(Int.self, forKey: .maximumAgeInDays) ?? 14
        }

        /// Приводит настройки к тому, что понимает `Diagnostics`, и заодно к
        /// разумным границам: значения приезжают из файла, который правит
        /// человек, и «ноль мегабайт» означал бы ротацию на каждой строке.
        var storage: LogFile.Settings {
            LogFile.Settings(
                directory: LogFileSettings.directory,
                maximumFileBytes: min(max(maximumFileMegabytes, 1), 64) * 1024 * 1024,
                keptFiles: min(max(keptFiles, 0), 50),
                maximumAgeInDays: min(max(maximumAgeInDays, 0), 365)
            )
        }

        /// `~/Library/Logs/EliteSIP` — то место, куда смотрят и Console, и
        /// человек, которого попросили прислать журнал. Настройки лежат в
        /// Application Support, но журналу там не место: это разные вещи по
        /// сроку жизни и по тому, кто их читает.
        static var directory: URL {
            let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            return base
                .appendingPathComponent("Logs", isDirectory: true)
                .appendingPathComponent("EliteSIP", isDirectory: true)
        }
    }

    /// Локальная история звонков.
    ///
    /// Настройка закрытая, административная, и это не про удобство. В записях
    /// лежат номера лидов, то есть персональные данные, и «сколько мы их
    /// храним» — политика заказчика, а не привычка менеджера. Умолчание в
    /// 30 дней согласовано 3 августа 2026; в M8 то же значение приедет файлом
    /// конфигурации и перестанет зависеть от того, кто сидит за машиной.
    ///
    /// Ручного удаления записей в интерфейсе нет намеренно (там же). История
    /// нужна в том числе как свидетельство при разборе жалобы, а свидетельство,
    /// которое может убрать заинтересованная сторона, свидетельством не
    /// является. Уходят записи только по сроку.
    struct CallHistorySettings: Codable, Sendable, Equatable {

        /// Вести историю вообще.
        ///
        /// Выключатель существует ради машин, где хранить номера лидов нельзя
        /// вовсе. Выключение не стирает уже накопленное — стирает срок.
        var isEnabled: Bool = true

        var maximumAgeInDays: Int = 30

        init(isEnabled: Bool = true, maximumAgeInDays: Int = 30) {
            self.isEnabled = isEnabled
            self.maximumAgeInDays = maximumAgeInDays
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
            maximumAgeInDays = try container.decodeIfPresent(Int.self, forKey: .maximumAgeInDays) ?? 30
        }

        /// То же, что понимает `CallHistory`, и в тех же границах: значение
        /// приезжает из файла, который правит человек.
        var storage: CallHistoryStore.Settings {
            CallHistoryStore.Settings(
                fileURL: CallHistorySettings.fileURL,
                maximumAgeInDays: min(max(maximumAgeInDays, 1), 3650)
            )
        }

        /// Рядом с настройками, а не в `~/Library/Logs`.
        ///
        /// Журнал отдаёт в поддержку сам оператор, и туда его кладут именно
        /// поэтому. Историю в поддержку не отправляют никогда: это накопленные
        /// персональные данные со своим сроком жизни, и попадать в архив для
        /// поддержки заодно с журналом она не должна.
        static var fileURL: URL {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            return base
                .appendingPathComponent("EliteSIP", isDirectory: true)
                .appendingPathComponent("call-history.sqlite")
        }
    }

    /// Административный доступ, как он лежит в файле.
    ///
    /// Самого пароля здесь нет — только проверочное значение и запечатанная
    /// копия, которую открывает код восстановления. Устройство и цена решения —
    /// в пакете `AdminAccess`.
    struct AdminSettings: Codable, Sendable, Equatable {

        /// nil — пароль не задан, закрытая часть открыта всем.
        var credential: AdminCredential?

        /// Кто управляет закрытыми настройками. Пока всегда локально.

        init(credential: AdminCredential? = nil) {
            self.credential = credential
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            credential = try container.decodeIfPresent(AdminCredential.self, forKey: .credential)
        }
    }

    struct AudioSettings: Codable, Sendable, Equatable {

        /// Микрофон (`AudioDevice.uid`). nil — системный по умолчанию.
        ///
        /// Хранится именно uid, а не имя и не номер: номер HAL живёт до
        /// переподключения устройства, а имён «AirPods Pro» в доме может быть
        /// несколько.
        var inputDeviceUID: String?

        /// Устройство вывода. nil — системное по умолчанию.
        ///
        /// Если оно отличается от микрофона, тракт соберёт приватное агрегатное
        /// устройство — иначе macOS не даёт развести стороны.
        var outputDeviceUID: String?

        /// Как назывались выбранные устройства, когда их выбирали.
        ///
        /// Хранятся ТОЛЬКО чтобы назвать пропавшее устройство человеку. Ни на
        /// один выбор тракта они не влияют — устройство ищется по `uid`, и
        /// только по нему: имён «AirPods Pro» в доме бывает несколько.
        ///
        /// Нужны из-за состояния, которое до этого выглядело поломкой: вынули
        /// гарнитуру — и в настройках пустое невыбранное поле. Пустым оно было
        /// потому, что выбранный `uid` пропадал из списка живых устройств, а
        /// назвать его строкой было нечем. Разговор при этом шёл: движок не
        /// нашёл `uid` и честно взял системное умолчание, — то есть поле врало
        /// молчанием.
        ///
        /// Пустая строка — файл, записанный до этой правки, или выбор
        /// «системное по умолчанию». В обоих случаях звать пропавшее устройство
        /// по имени нечем, и оно называется общим словом.
        var inputDeviceName: String = ""
        var outputDeviceName: String = ""

        /// Отпускать звуковое устройство между звонками — всегда.
        ///
        /// Ради Bluetooth-гарнитур: пока микрофон открыт, AirPods работают в
        /// двустороннем режиме, и у всей системы приглушён звук. Переключатель
        /// убран, как и в Windows-клиенте 1.0.2: выигрыш от выключения — доли
        /// секунды на проводной гарнитуре, а забытая выключенной галочка
        /// держала устройство занятым. Старое `false` в файле не читается.
        var releasesDeviceWhenIdle: Bool { true }

        /// Предлагать широкую полосу (G.722).
        ///
        /// Против боевого Asterisk выключатель сейчас ни на что не влияет:
        /// сервер отвечает по своему порядку `allow` и всегда берёт G.711
        /// (решение M2c). Остаётся он ради двух случаев — прямого разговора со
        /// стороной, которая уважает наш порядок, и возможной смены настройки
        /// АТС. Значение по умолчанию оставлено включённым: предложить лишний
        /// кодек последним не стоит ничего.
        var prefersWideband: Bool = true

        /// Автоусиление в блоке обработки голоса.
        ///
        /// Система включает его сама, мы его сразу выключаем. На хорошей
        /// гарнитуре оно «дышит»: подтягивает шум в паузах и приседает на громком
        /// слоге. Эхоподавитель при выключенном AGC остаётся — это независимые
        /// блоки, так что цена решения нулевая, а вернуть его можно галочкой.
        var automaticGainControl: Bool = false

        /// Усиление микрофона и громкость наушников — множителями, где 1 —
        /// «как есть».
        ///
        /// Своя пара ручек, а не системная громкость, по двум причинам. Первая:
        /// системную оператор крутит на всю машину, а тише надо сделать только
        /// собеседника — уведомления и музыка в это не входят. Вторая: половина
        /// гарнитур своего регулятора микрофона не имеет вовсе, и «меня плохо
        /// слышно» до сих пор лечилось только сменой гарнитуры.
        ///
        /// Оба пускаются до двойного. Выход выше единицы умножается в самих
        /// отсчётах, а за умножением стоит мягкий ограничитель: уровень
        /// городских линий гуляет на 10–15 дБ, и единицы не хватало. Больше
        /// двух не даётся — на громкой линии ограничитель работал бы всё время.
        ///
        /// Схема не выросла: старый файл читается терпимым декодером и получает
        /// единицы — ровно прежнее поведение, когда ручек не было.
        var microphoneGain: Double = 1
        var playbackVolume: Double = 1

        /// Границы ползунков. Здесь, а не во вью: правленный руками файл
        /// проверяет тот же предел, что и ползунок, — иначе они разойдутся.
        static let microphoneGainRange: ClosedRange<Double> = 0...2
        static let playbackVolumeRange: ClosedRange<Double> = 0...2

        /// Приглушать голоса вокруг — всё, что заметно тише голоса оператора,
        /// в его паузах (`BackgroundVoiceGate`). Шумодав Voice Processing
        /// вычитает только ровный фон, чужую речь он пропускает.
        var backgroundVoiceSuppression: Bool = true

        /// Выравнивать громкость собеседника. Выключено по решению заказчика:
        /// автоматику на приёме включает оператор сам.
        var receiveLeveling: Bool = false

        /// Микрофон заглушён кнопкой панели.
        ///
        /// Хранится в настройках, а не в линии: оператор глушит микрофон и до
        /// звонка, и заглушённым он остаётся, пока его не включат, — через
        /// звонки, переподключение и перезапуск. Так же у Windows и Linux
        /// (`AudioSettings.MicrophoneMuted`, 23 октября 2026).
        var microphoneMuted: Bool = false

        /// Отвечать «Занято» (SIP 486) на новые входящие в первые 12 секунд
        /// восстановления звука, чтобы АТС могла передать вызов другому оператору.
        /// По умолчанию выключено — включается явно в «Настройках → Звук».
        var rejectIncomingDuringAudioRecovery: Bool = false

        init(
            inputDeviceUID: String? = nil,
            outputDeviceUID: String? = nil,
            inputDeviceName: String = "",
            outputDeviceName: String = "",
            prefersWideband: Bool = true,
            automaticGainControl: Bool = false,
            microphoneGain: Double = 1,
            playbackVolume: Double = 1,
            backgroundVoiceSuppression: Bool = true,
            receiveLeveling: Bool = false,
            microphoneMuted: Bool = false,
            rejectIncomingDuringAudioRecovery: Bool = false
        ) {
            self.inputDeviceUID = inputDeviceUID
            self.outputDeviceUID = outputDeviceUID
            self.inputDeviceName = inputDeviceName
            self.outputDeviceName = outputDeviceName
            self.prefersWideband = prefersWideband
            self.automaticGainControl = automaticGainControl
            self.microphoneGain = microphoneGain.clamped(to: Self.microphoneGainRange)
            self.playbackVolume = playbackVolume.clamped(to: Self.playbackVolumeRange)
            self.backgroundVoiceSuppression = backgroundVoiceSuppression
            self.receiveLeveling = receiveLeveling
            self.microphoneMuted = microphoneMuted
            self.rejectIncomingDuringAudioRecovery = rejectIncomingDuringAudioRecovery
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            inputDeviceUID = try container.decodeIfPresent(String.self, forKey: .inputDeviceUID)
            outputDeviceUID = try container.decodeIfPresent(String.self, forKey: .outputDeviceUID)
            inputDeviceName = try container.decodeIfPresent(String.self, forKey: .inputDeviceName) ?? ""
            outputDeviceName = try container.decodeIfPresent(String.self, forKey: .outputDeviceName) ?? ""
            prefersWideband = try container.decodeIfPresent(Bool.self, forKey: .prefersWideband) ?? true
            // Отсутствие ключа — это файл, записанный до продуктового решения
            // «AGC по умолчанию выключено». Возвращать там `true` значило бы
            // молча оставить прежним рабочим местам поведение, от которого
            // отказались; явно записанное значение пользователя уважается.
            automaticGainControl =
                try container.decodeIfPresent(Bool.self, forKey: .automaticGainControl) ?? false
            microphoneGain = (try container.decodeIfPresent(Double.self, forKey: .microphoneGain) ?? 1)
                .clamped(to: Self.microphoneGainRange)
            playbackVolume = (try container.decodeIfPresent(Double.self, forKey: .playbackVolume) ?? 1)
                .clamped(to: Self.playbackVolumeRange)
            backgroundVoiceSuppression =
                try container.decodeIfPresent(Bool.self, forKey: .backgroundVoiceSuppression) ?? true
            receiveLeveling = try container.decodeIfPresent(Bool.self, forKey: .receiveLeveling) ?? false
            microphoneMuted = try container.decodeIfPresent(Bool.self, forKey: .microphoneMuted) ?? false
            rejectIncomingDuringAudioRecovery =
                try container.decodeIfPresent(Bool.self, forKey: .rejectIncomingDuringAudioRecovery) ?? false
        }
    }

    struct RingtoneSettings: Codable, Sendable, Equatable {

        var isEnabled: Bool = true

        /// Громкость, от 0 до 1.
        var volume: Double = 0.5

        /// Играть в системное устройство вывода, а не в выбранное для разговора.
        ///
        /// Смысл в гарнитуре: пока она лежит на столе, звонок нужно слышать
        /// колонками. А вот отдать рингтон в ту же гарнитуру полезно, когда она
        /// на голове, — поэтому это выбор, а не решение за пользователя.
        ///
        /// По умолчанию — устройство разговора (с Windows-клиентом 1.0.2):
        /// звонок там, где оператор его ждёт. Явно сохранённый выбор не
        /// трогается; файл без этого поля получает новое умолчание.
        var usesSystemOutput: Bool = false

        /// Свой звук вместо синтезированного. nil — стандартный.
        ///
        /// Путь, а не закладка безопасности: App Sandbox выключен осознанно
        /// (см. `EliteSIP.entitlements`), и закладка здесь была бы обвязкой без
        /// причины. Пропавший файл не ломает звонок — рингтон молча возвращается
        /// к стандартному, потому что беззвучный входящий хуже неожиданного.
        var customSoundPath: String?

        /// Тоны клавиш поля набора, сигналы подключения и отбоя (`CallSounds`).
        ///
        /// Живут в разделе рингтона, но от его выключателя не зависят: рингтон
        /// выключают, когда входящий и так видно, а тоны клавиш — дело вкуса
        /// самого оператора. Громкости у них нет — они тихие намеренно.
        var callSoundsEnabled: Bool = true

        init(
            isEnabled: Bool = true,
            volume: Double = 0.5,
            usesSystemOutput: Bool = false,
            customSoundPath: String? = nil,
            callSoundsEnabled: Bool = true
        ) {
            self.isEnabled = isEnabled
            self.volume = volume
            self.usesSystemOutput = usesSystemOutput
            self.customSoundPath = customSoundPath
            self.callSoundsEnabled = callSoundsEnabled
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? true
            volume = try container.decodeIfPresent(Double.self, forKey: .volume) ?? 0.5
            usesSystemOutput = try container.decodeIfPresent(Bool.self, forKey: .usesSystemOutput) ?? false
            customSoundPath = try container.decodeIfPresent(String.self, forKey: .customSoundPath)
            // Файлы до 0.1.38 поля не знают — звуки у них включены, как у новых.
            callSoundsEnabled = try container.decodeIfPresent(Bool.self, forKey: .callSoundsEnabled) ?? true
        }

        /// Файл рингтона, если он задан и на месте.
        var customSoundURL: URL? {
            guard let customSoundPath, !customSoundPath.isEmpty else { return nil }
            let url = URL(fileURLWithPath: customSoundPath)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
    }

    /// Серверная конференция через dynamic feature Asterisk.
    ///
    /// Клиент не смешивает звук сам: код переводит оба плеча текущего Dial в
    /// одну комнату ConfBridge.
    ///
    /// **`*3` — это не догадка, а то, чем контора пользуется сегодня.**
    /// 18 августа 2026 пришли два документа, и они противоречат друг другу.
    /// `core show features` с боевого сервера конференции не содержит вовсе:
    /// там перехват `*8`, слепой перевод `##`, консультационный `*02`, отбой
    /// `**`, запись `*1` и отмена перевода `*77`. А настройки боевого MicroSIP
    /// показывают горячую клавишу «КОНФЕРЕНЦИЯ» с типом DTMF и значением `*3`
    /// — рядом с макросами `*029999#`, которые заведомо работают.
    ///
    /// Объяснить это расхождение мы не можем, и врать в комментарии не будем.
    /// Но ставить своё объяснение выше рабочей настройки заказчика нельзя:
    /// один раз это уже сделали в обратную сторону — сняли `*3` как
    /// «опровергнутый», — и сняли ровно то, что у людей работает.
    ///
    /// Поэтому значение прежнее, а разбор — в docs/conference.md.
    struct ConferenceSettings: Codable, Sendable, Equatable {

        var featureCode: String = "*3"

        /// Добавочный прямого входа в комнату. Нужен для проверки и станет
        /// целью третьей линии после появления многолинейного UI.
        var roomExtension: String = "8000"

        init(featureCode: String = "*3", roomExtension: String = "8000") {
            self.featureCode = featureCode
            self.roomExtension = roomExtension
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            featureCode = try container.decodeIfPresent(String.self, forKey: .featureCode) ?? "*3"
            roomExtension = try container.decodeIfPresent(String.self, forKey: .roomExtension) ?? "8000"
        }

        var command: DTMFSequence { DTMFSequence(featureCode) }

        var isUsable: Bool {
            command.hasTones
                && DTMFSequence.unsupportedCharacters(in: featureCode).isEmpty
        }
    }

    /// DTMF: длительность тонов и макросы.
    ///
    /// Формат макроса заказчиком пока не задан — это открытый вопрос 1 в README.
    /// Здесь принято то, к чему привыкли по телефонам: цифры, `*`, `#`, `A`–`D`
    /// и запятая как секундная пауза. Автоотправки нет: макрос уходит по
    /// нажатию оператора, а не сам по себе. Из готовых макросов не поставляется
    /// ни одного — боевые коды переводов известны только по виду (открытый
    /// вопрос 4), и вписывать догадку в настройки по умолчанию нельзя.
    struct DTMFSettings: Codable, Sendable, Equatable {

        struct Macro: Codable, Sendable, Equatable, Identifiable, Hashable {
            var id: UUID = UUID()
            /// Подпись на кнопке. Коротко: панель узкая.
            var title: String = ""
            /// Запись набора: цифры и запятые.
            var sequence: String = ""

            /// Уводит ли этот макрос звонок к другому человеку.
            ///
            /// **Признаком, а не догадкой по коду.** Соблазн опознавать перевод
            /// по началу последовательности («`*02` — значит перевод») ложный:
            /// `*02` — это Attended Transfer *боевого* сервера EliteSochi,
            /// полученный `core show features` 30 июля 2026, а не общее правило
            /// Asterisk. У другой установки там `#`, `*2` или своя запись в
            /// `[applicationmap]`, и зашитый префикс начал бы помечать переводом
            /// что попало — а пометка идёт в историю, которую читают как
            /// свидетельство при разборе жалобы.
            ///
            /// Поэтому отвечает администратор: он и так вписывает сюда коды под
            /// свою АТС и один он знает, что они делают. Умолчание — «нет»:
            /// молчание не должно превращаться в утверждение о звонке.
            var transfersCall: Bool = false

            init(
                id: UUID = UUID(),
                title: String = "",
                sequence: String = "",
                transfersCall: Bool = false
            ) {
                self.id = id
                self.title = title
                self.sequence = sequence
                self.transfersCall = transfersCall
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
                title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
                sequence = try container.decodeIfPresent(String.self, forKey: .sequence) ?? ""
                // Старый файл настроек этого поля не знает, и решать за него
                // нельзя: `false` означает «администратор не сказал», а не
                // «перевода тут нет».
                transfersCall = try container.decodeIfPresent(Bool.self, forKey: .transfersCall) ?? false
            }

            /// Годен ли макрос к отправке.
            var isUsable: Bool {
                !title.trimmingCharacters(in: .whitespaces).isEmpty
                    && DTMFSequence(sequence).hasTones
                    && DTMFSequence.unsupportedCharacters(in: sequence).isEmpty
            }
        }

        var toneMilliseconds: Int = 120
        var gapMilliseconds: Int = 80
        var pauseMilliseconds: Int = DTMFSequence.defaultPauseMilliseconds
        var macros: [Macro] = []

        /// Сколько клавиш в ряду на панели.
        ///
        /// Было константой `Theme.Metrics.macroColumns` — три, — и константа
        /// верна ровно для коротких подписей вроде «Юрист». Живой прогон
        /// 19 августа 2026 показал обратный случай: у отдела свои названия, они
        /// длиннее, и три в ряд ужимают их до нечитаемого. Ширина панели при
        /// этом задана, поэтому выбор простой — меньше кнопок в ряду и шире
        /// каждая либо наоборот.
        ///
        /// Задаёт администратор вместе с самими клавишами: он их и пишет, и
        /// только он знает, какой длины подписи будут.
        var macroColumns: Int = 3

        /// Высота клавиши в точках. Читается только при `macroHeightIsManual`.
        ///
        /// Вторая половина того же выбора: подпись в три строки требует места
        /// по вертикали, а лишняя вертикаль у панели не бесплатна — она стоит
        /// поверх CRM и растёт вниз.
        var macroHeight: Int = 58

        /// Кто задаёт высоту клавиши — человек или сама панель.
        ///
        /// По умолчанию сама: она меряет самую длинную подпись при текущем
        /// числе колонок и берёт столько, сколько той нужно. Число в ползунке
        /// администратору обычно не нужно — ему нужно, чтобы подписи влезали, а
        /// это панель умеет посчитать точнее, чем человек на глаз, и пересчитать
        /// заново при смене колонок или переименовании клавиши.
        ///
        /// Ручной режим оставлен затем же, зачем он у расстояний защиты: бывает
        /// нужно ровно то число, которое человек решил, — например чтобы две
        /// машины выглядели одинаково при разных подписях.
        var macroHeightIsManual: Bool = false

        /// Пределы того и другого. Ниже — нечитаемо, выше — панель перестаёт
        /// быть панелью.
        static let columnRange = 1...4
        static let heightRange = 44...96

        /// Высота клавиши, с которой приложение жило до появления настройки.
        ///
        /// В режиме «авто» она же — нижняя граница: подпись в одну строку
        /// требует куда меньше, но клавиша в сорок точек становится полоской, а
        /// в неё целятся мышью не глядя. Авто добавляет высоты там, где подпись
        /// не влезла, и не отнимает там, где влезла с запасом.
        static let defaultMacroHeight = 58

        /// Потолок числа макросов.
        ///
        /// Не вкусовщина: высота панели выведена из числа макросов и обязана
        /// оставаться константой установки (принцип 3). `MacroGrid` кладёт их по
        /// три в ряд, ряд стоит 64 точки вместе с промежутком, и восемнадцать
        /// дают шесть рядов — 586 точек содержимого против 193 у панели без
        /// макросов. Это принято сознательно: на экране 1280×800 панель займёт
        /// около трёх четвертей высоты и станет тесной для замысла «поверх чужой
        /// CRM», но останется предсказуемой.
        ///
        /// Порядок хранится самим массивом: JSON его сохраняет, и отдельного
        /// поля под номер позиции не нужно.
        static let maximumMacros = 18

        init(
            toneMilliseconds: Int = 120,
            gapMilliseconds: Int = 80,
            pauseMilliseconds: Int = DTMFSequence.defaultPauseMilliseconds,
            macros: [Macro] = [],
            macroColumns: Int = 3,
            macroHeight: Int = 58,
            macroHeightIsManual: Bool = false
        ) {
            self.toneMilliseconds = toneMilliseconds
            self.gapMilliseconds = gapMilliseconds
            self.pauseMilliseconds = pauseMilliseconds
            self.macros = macros
            self.macroColumns = macroColumns
            self.macroHeight = macroHeight
            self.macroHeightIsManual = macroHeightIsManual
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            toneMilliseconds = try container.decodeIfPresent(Int.self, forKey: .toneMilliseconds) ?? 120
            gapMilliseconds = try container.decodeIfPresent(Int.self, forKey: .gapMilliseconds) ?? 80
            pauseMilliseconds = try container.decodeIfPresent(Int.self, forKey: .pauseMilliseconds)
                ?? DTMFSequence.defaultPauseMilliseconds
            macros = try container.decodeIfPresent([Macro].self, forKey: .macros) ?? []
            // Файл настроек старше 19 августа 2026 этих полей не знает, и
            // подставляются те же три колонки по 58 точек, что были константами
            // темы: раскладка панели у таких машин не должна поехать от одного
            // обновления.
            macroColumns = (try container.decodeIfPresent(Int.self, forKey: .macroColumns) ?? 3)
                .clamped(to: Self.columnRange)
            macroHeight = (try container.decodeIfPresent(Int.self, forKey: .macroHeight) ?? 58)
                .clamped(to: Self.heightRange)
            macroHeightIsManual = (try container.decodeIfPresent(Bool.self, forKey: .macroHeightIsManual)) ?? false
        }

        /// То же самое в терминах MediaCore.
        var timing: DTMFTiming {
            DTMFTiming(
                toneMilliseconds: toneMilliseconds,
                gapMilliseconds: gapMilliseconds
            )
        }

        func sequence(of macro: Macro) -> DTMFSequence {
            DTMFSequence(macro.sequence, pauseMilliseconds: pauseMilliseconds)
        }
    }

    /// Подписи раздач: что искать в имени звонящего и как это показать.
    ///
    /// Заводятся в Spark (вкладка «Очереди») и приезжают в файле предустановок
    /// блоком `queues` со своей ревизией (`PanelSettings.appliedQueuesRevision`).
    /// На месте не редактируются: «Управление → Очереди» их только показывает.
    ///
    /// Раздачу опознают не они, а `X-Autoanswer` или форма `From` — см.
    /// `IncomingCallSubject`. Правила её только называют; без правила раздача
    /// подписывается своим именем в читаемом виде (`QueueTitles.tidy`).
    ///
    /// **Прежний словарь «номер очереди → название» удалён (ноябрь 2026).**
    /// Номер очереди в вызов не попадает, и словарь не сработал ни разу. Его
    /// записи — без поля `match` — отбрасываются при чтении файла: остались бы
    /// пустыми строками в списке.
    struct QueueDirectory: Codable, Sendable, Equatable {

        struct Queue: Codable, Sendable, Equatable, Identifiable, Hashable {
            var id: UUID = UUID()
            /// Что искать в имени звонящего — без регистра, пробелов и подчёркиваний.
            var match: String = ""
            /// Как называть раздачу оператору.
            var title: String = ""

            init(id: UUID = UUID(), match: String = "", title: String = "") {
                self.id = id
                self.match = match
                self.title = title
            }

            init(from decoder: Decoder) throws {
                let container = try decoder.container(keyedBy: CodingKeys.self)
                id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
                match = try container.decodeIfPresent(String.self, forKey: .match) ?? ""
                title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
            }
        }

        var queues: [Queue] = []

        init(queues: [Queue] = []) {
            self.queues = queues
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            queues = (try container.decodeIfPresent([Queue].self, forKey: .queues) ?? [])
                .filter { !$0.match.trimmingCharacters(in: .whitespaces).isEmpty }
        }

        /// Правила, готовые к сверке с именем звонящего.
        var rules: [QueueTitles.Rule] {
            QueueTitles.rules(queues.map { PresetBundle.QueueTitle(match: $0.match, title: $0.title) })
        }
    }

    static let `default` = AppSettings(
        profiles: SIPProfileList(),
        incomingCall: CallGuardPolicy(),
        minimumLogLevel: .info,
        acceptsAnyTLSCertificate: false
    )

    /// Пресет лаборатории — чтобы проверить регистрацию одним нажатием.
    ///
    /// Со списком профилей пресет перестал быть «настройками целиком»: он
    /// добавляет профиль и трогает только то, что относится к серверу. Иначе
    /// нажатие «Пир 100» стирало бы выбранные устройства, макросы и политику
    /// защиты — раньше именно так и было, и заметить это было негде.
    struct LabPreset {
        var label: String
        var account: SIPAccount
        var acceptsAnyTLSCertificate: Bool
        var minimumLogLevel: SIPLogLevel = .debug

        /// Стенд — заведомо не удалённое рабочее место, и пресет это
        /// проставляет явно: профиль до него мог быть помечен удалённым, а
        /// стучать в `127.0.0.1` бессмысленно и стоит семь секунд на запуск.
        var site: SIPProfileSite = .office
    }
}

/// Пресеты лаборатории — отдельным расширением, чтобы `applyLabPreset(.labUDP)`
/// читался по месту вызова без имени типа.
extension AppSettings.LabPreset {

    // не переводится: вызывать пресеты неоткуда, кроме отладчика, — в
    // интерфейсе их не осталось (см. `AccountSettingsTab`).

    static let labUDP = Self(
        label: "Лаборатория · UDP",
        account: SIPAccount(
            username: "100",
            displayName: "Agent 100",
            domain: "127.0.0.1",
            serverPort: 5060,
            transport: .udp,
            registrationExpires: 120
        ),
        acceptsAnyTLSCertificate: false
    )

    static let labTLS = Self(
        label: "Лаборатория · TLS",
        account: SIPAccount(
            username: "200",
            displayName: "Agent 200 secure",
            domain: "127.0.0.1",
            serverPort: 5061,
            transport: .tls,
            registrationExpires: 120
        ),
        acceptsAnyTLSCertificate: true
    )
}

/// Чтение и запись настроек в Application Support.
/// На каком месте стоит мастер первоначальной настройки.
///
/// Три состояния, а не флаг: «не пройден» и «остался последний экран» ведут себя
/// по-разному, и различать их приходится ровно потому, что между экраном
/// «Стекло» и финалом приложение перезапускается — язык и корпус берутся при
/// старте процесса и иначе не применяются.
enum FirstRunStage: String, Codable, Sendable, Equatable {

    /// Машину надо настроить с начала. Ставится сбросом машины: настройки после
    /// него записываются умолчаниями, файл появляется снова, и по отсутствию
    /// файла мастер уже не позвать.
    case needed

    /// Язык выбран, приложение перезапустилось, мастер продолжается со второго
    /// экрана.
    ///
    /// Перезапуск стоит сразу после выбора языка — по решению 17 августа 2026.
    /// Иначе выбранный язык не показывался до самого конца: он берётся при
    /// старте процесса (`AppleLanguages`), и мастер шёл на том, что угадала
    /// система. Момент для перезапуска идеальный: на первом экране, кроме языка,
    /// человек ещё ничего не ввёл, и терять при перезапуске нечего.
    case languageChosen

    /// Мастер пройден. Умолчание для файлов, в которых признака нет вовсе.
    case passed
}

enum SettingsStore {

    private static let fileName = "settings.json"

    static var fileURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("EliteSIP", isDirectory: true)
            .appendingPathComponent(fileName)
    }

    /// Есть ли файл настроек вообще.
    ///
    /// По этому и решается, звать ли мастер первоначальной настройки: файл есть —
    /// машину уже настраивали, чем бы ни закончилось. Проверять приходится до
    /// `load()`: тот на отсутствующем файле возвращает умолчания, и отличить
    /// «первый запуск» от «файл испорчен» после него уже нельзя.
    static var fileExists: Bool {
        FileManager.default.fileExists(atPath: fileURL.path) || recoverableBackup() != nil
    }

    /// Резервная копия последнего настроенного профиля — как в Windows и
    /// Linux 1.0.8. Пишется рядом с основным файлом при каждом сохранении
    /// настроенной машины; основной файл пропал, испорчен или остался с
    /// незавершённой настройкой — привязка возвращается из копии.
    static var backupURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("settings.backup.json")
    }

    /// Признак начатого сброса. Пока он лежит, копия не восстанавливается, а
    /// при запуске сброс доводится до конца: иначе прерванный сброс воскресил
    /// бы из копии ту самую привязку, которую стирали.
    static var resetMarkerURL: URL {
        fileURL.deletingLastPathComponent().appendingPathComponent("settings.reset-pending")
    }

    /// Что сделал последний `load()` — для журнала: сам он пишет раньше,
    /// чем журнал открыт.
    nonisolated(unsafe) static var loadNote: String?

    /// Настроена ли машина настолько, что её стоит хранить в копии.
    static func isConfigured(_ settings: AppSettings) -> Bool {
        settings.firstRun == .passed
            && (settings.panel.hasChannelKey || !settings.profiles.active.account.username.isEmpty)
    }

    private static func recoverableBackup() -> (Data, AppSettings)? {
        guard !FileManager.default.fileExists(atPath: resetMarkerURL.path),
              let data = try? Data(contentsOf: backupURL),
              let settings = try? JSONDecoder().decode(AppSettings.self, from: data),
              isConfigured(settings)
        else { return nil }
        return (data, settings)
    }

    /// Довести прерванный сброс: копия и основной файл уходят вместе с признаком.
    private static func finishInterruptedReset() {
        // не переводится: диагностическая заметка для архива поддержки
        guard FileManager.default.fileExists(atPath: resetMarkerURL.path) else { return }
        try? FileManager.default.removeItem(at: backupURL)
        try? FileManager.default.removeItem(at: fileURL)
        try? FileManager.default.removeItem(at: resetMarkerURL)
        loadNote = "настройки: прерванный сброс доведён до конца"
    }

    /// Вернуть привязку из копии; негодный основной файл остаётся рядом для разбора.
    private static func restore(reason: String, broken: Data?) -> AppSettings? {
        // не переводится: диагностическая заметка для архива поддержки
        guard let (data, settings) = recoverableBackup() else { return nil }
        if let broken { preserveUnreadable(broken) }
        try? data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        loadNote = "настройки: \(reason) — привязка восстановлена из резервной копии"
        return settings
    }

    /// Не прочитался ни основной файл, ни копия: настроенную машину вернуть
    /// нечем. Запуск покажет окно восстановления с архивом поддержки.
    nonisolated(unsafe) static var lostProfile = false

    /// Файлы профиля как есть — для архива поддержки.
    static func filesStatus() -> String {
        // не переводится: диагностическая сводка файлов настроек для архива поддержки
        let formatter = ISO8601DateFormatter()
        func line(_ url: URL) -> String {
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) else {
                return "\(url.lastPathComponent): нет"
            }
            let size = (attributes[.size] as? NSNumber)?.intValue ?? 0
            let date = (attributes[.modificationDate] as? Date).map(formatter.string(from:)) ?? "—"
            let readable: String
            if url.pathExtension == "json", let data = try? Data(contentsOf: url) {
                if let settings = try? JSONDecoder().decode(AppSettings.self, from: data) {
                    readable = isConfigured(settings) ? "читается, настроен" : "читается, не настроен"
                } else {
                    readable = "НЕ ЧИТАЕТСЯ"
                }
            } else {
                readable = "—"
            }
            return "\(url.lastPathComponent): \(size) байт, изменён \(date), \(readable)"
        }
        let directory = fileURL.deletingLastPathComponent()
        let others = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .filter { $0.hasPrefix("settings.") && $0 != "settings.json" && $0 != "settings.backup.json" }
            .sorted()
        return ([line(fileURL), line(backupURL), line(resetMarkerURL)]
            + others.map { "рядом: \($0)" }
            + ["при запуске: \(loadNote ?? "прочитан без происшествий")"]).joined(separator: "\n") + "\n"
    }

    /// Начать сброс: признак до удаления файлов, копия — первой.
    static func beginReset() {
        FileManager.default.createFile(atPath: resetMarkerURL.path, contents: Data())
        try? FileManager.default.removeItem(at: backupURL)
    }

    /// Сброс закончен: признак больше не нужен.
    static func finishReset() {
        try? FileManager.default.removeItem(at: resetMarkerURL)
    }

    static func load() -> AppSettings {
        // не переводится: диагностические причины восстановления настроек для журнала
        loadNote = nil
        finishInterruptedReset()
        let data: Data
        do {
            data = try Data(contentsOf: fileURL)
        } catch {
            // Отсутствие файла — норма при первом запуске. Но если рядом
            // настроенная копия, файл потерян, а не не заводился.
            return restore(reason: "основного файла нет", broken: nil) ?? .default
        }
        do {
            let settings = try JSONDecoder().decode(AppSettings.self, from: data)
            // Незавершённая настройка поверх настроенной копии — след
            // оборванной записи или сбоя, а не нового рабочего места.
            if !isConfigured(settings),
               let restored = restore(reason: "основной файл с незавершённой настройкой", broken: data) {
                return restored
            }
            return settings
        } catch {
            if let restored = restore(reason: "основной файл не читается", broken: data) {
                return restored
            }
            // Испорченный файл тоже не повод падать: пользователь увидит пустые
            // настройки. Но прежде — копия рядом: умолчания уйдут на диск
            // первой же записью и затрут единственный след того, что было.
            preserveUnreadable(data)
            loadNote = "настройки: основной файл не читается, резервной копии нет — умолчания"
            lostProfile = true
            return .default
        }
    }

    /// Версия схемы, как она записана в файле. nil — файла нет или он испорчен.
    ///
    /// Нужна ровно для одного: понять при запуске, что файл мигрировали, и
    /// записать его в новой схеме сразу. Иначе старая схема живёт до первой
    /// правки настроек, и «мигрировано» превращается в «мигрируется каждый раз
    /// заново» — с новыми идентификаторами профилей при каждом запуске.
    static func storedSchemaVersion() -> Int? {
        struct Header: Decodable { var schemaVersion: Int? }
        guard let data = try? Data(contentsOf: fileURL),
            let header = try? JSONDecoder().decode(Header.self, from: data)
        else { return nil }
        return header.schemaVersion ?? 1
    }

    /// Копия нечитаемого файла настроек — `settings.unreadable-<время>.json`,
    /// права те же `0600`: в нём пароли профилей.
    private static func preserveUnreadable(_ data: Data) {
        let stamp = ISO8601DateFormatter().string(from: Date())
            .replacingOccurrences(of: ":", with: "-")
        let copy = fileURL.deletingLastPathComponent()
            .appendingPathComponent("settings.unreadable-\(stamp).json")
        FileManager.default.createFile(
            atPath: copy.path, contents: data, attributes: [.posixPermissions: 0o600])
    }

    static func save(_ settings: AppSettings) throws {
        let url = fileURL
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(settings).write(to: url, options: .atomic)
        // Права 0600 — потому что с 5 августа 2026 в файле лежит пароль от
        // добавочного (см. `SIPProfile`). Ставятся после каждой записи, а не
        // один раз при создании: `.atomic` пишет во временный файл и
        // переименовывает его на место старого, то есть права у файла каждый
        // раз новые, взятые из umask.
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: url.path
        )

        // Копия — только настроенной машины и не во время сброса: иначе
        // умолчания, записанные сразу после сброса, затёрли бы её, а
        // прерванный сброс — воскресил.
        guard isConfigured(settings),
              !FileManager.default.fileExists(atPath: resetMarkerURL.path) else { return }
        let backup = backupURL
        try? encoder.encode(settings).write(to: backup, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path)
    }
}

/// Оформление приложения: за системой, светлое или тёмное.
///
/// Своя настройка, а не только системная, потому что рабочее место оператора
/// живёт не по его вкусу: панель висит поверх CRM весь день, и если CRM светлая,
/// а система тёмная, то тёмная панель на светлом фоне бьёт по глазам сильнее,
/// чем несовпадение с остальной системой.
/// Режим автоподъёма входящего вызова. Строки совпадают с полем `autoAnswer`
/// предустановки в панели.
enum AutoAnswerMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case off
    case always
    /// Только если АТС просит заголовком — как в MicroSIP, см.
    /// `SIPUserAgent.asksForAutoAnswer`.
    case header
    /// Только звонки с номеров из `AppSettings.autoAnswerNumbers`.
    case list

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: return NSLocalizedString("Выключен", comment: "автоподъём")
        case .always: return NSLocalizedString("Всегда", comment: "автоподъём")
        case .header: return NSLocalizedString("По SIP-заголовку", comment: "автоподъём")
        case .list: return NSLocalizedString("По списку номеров", comment: "автоподъём")
        }
    }

    /// Короткое пояснение под выбором.
    var note: String {
        switch self {
        case .off: return NSLocalizedString("Вызов принимает оператор.", comment: "автоподъём")
        case .always: return NSLocalizedString("Любой входящий принимается сразу.", comment: "автоподъём")
        case .header: return NSLocalizedString("Если АТС просит автоответ заголовком, как в MicroSIP.", comment: "автоподъём")
        case .list: return NSLocalizedString("Звонки с номеров из списка принимаются сразу.", comment: "автоподъём")
        }
    }

    /// Принять ли этот вызов без оператора.
    func answers(_ call: SIPIncomingCall, numbers: [AutoAnswerNumber]) -> Bool {
        switch self {
        case .off: return false
        case .always: return true
        case .header: return call.asksForAutoAnswer
        case .list: return numbers.contains { $0.matches(call.callerNumber) }
        }
    }
}

/// Номер из списка автоподъёма.
struct AutoAnswerNumber: Codable, Sendable, Equatable, Identifiable, Hashable {
    var id: UUID = UUID()
    var number: String = ""

    init(id: UUID = UUID(), number: String = "") {
        self.id = id
        self.number = number
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        number = try container.decodeIfPresent(String.self, forKey: .number) ?? ""
    }

    /// Совпадает ли с номером звонящего.
    ///
    /// По цифрам, а у длинных номеров — по последним десяти: один и тот же
    /// городской приходит и как `+7…`, и как `8…`.
    func matches(_ caller: String) -> Bool {
        let mine = Self.digits(number)
        let theirs = Self.digits(caller)
        guard !mine.isEmpty, !theirs.isEmpty else { return false }
        if mine == theirs { return true }
        guard mine.count >= 10, theirs.count >= 10 else { return false }
        return mine.suffix(10) == theirs.suffix(10)
    }

    static func digits(_ number: String) -> String {
        number.filter { $0.isNumber || $0 == "*" || $0 == "#" }
    }
}

enum AppearanceSetting: String, Codable, Sendable, CaseIterable, Identifiable {

    case system
    case light
    case dark

    public var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return NSLocalizedString("Системная", comment: "тема оформления")
        case .light: return NSLocalizedString("Светлая", comment: "тема оформления")
        case .dark: return NSLocalizedString("Тёмная", comment: "тема оформления")
        }
    }

    /// `nil` — «не навязывать»: окна следуют за системой.
    var appKitAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}
