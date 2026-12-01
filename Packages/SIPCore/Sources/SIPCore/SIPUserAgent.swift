import Compat
import Foundation

/// Пользовательский агент SIP: регистрация и ответы на входящие запросы.
///
/// На M1 умеет ровно две вещи — держать регистрацию и отвечать на OPTIONS.
/// Второе не менее важно первого: chan_sip с `qualify=yes` опрашивает пир
/// каждые 30 секунд, и молчание в ответ переводит пир в UNREACHABLE, после чего
/// входящие звонки на него не приходят вообще.
public actor SIPUserAgent {

    public enum Event: Sendable {
        case registration(SIPRegistrationState)
        case log(level: SIPLogLevel, message: String)
        /// Нам звонят. Дальше решает тот, кто это событие получил:
        /// `answerIncomingCall` или `rejectIncomingCall`.
        case incomingCall(SIPIncomingCall)
        case screened(callID: String, number: String, name: String?, status: Int)
        /// Запрос, на который мы ответили отказом, потому что он ещё не
        /// поддерживается. Нужен, чтобы такие вещи было видно, а не только в логе.
        case unsupportedRequest(method: SIPMethod)

        /// Канал закрылся насовсем: дальше без пересборки транспорта не будет
        /// ни регистрации, ни звонков.
        ///
        /// Агент сам себе помочь тут не может — транспорт ему передали снаружи,
        /// и создать новый может только тот, кто создавал прежний. Повторы
        /// регистрации в этом состоянии бессмысленны: каждая попытка падает
        /// мгновенно на мёртвом канале, а человек читает «повтор через N с» как
        /// обещание, которое не сбудется.
        case channelClosed(reason: String)
    }

    public static let defaultUserAgentName = "EliteSIP/0.1 (macOS)"

    private let account: SIPAccount
    private let credentials: DigestAuthentication.Credentials
    private let transactions: SIPTransactionLayer
    private let userAgentName: String

    /// Предел гудков этого агента. Задаётся при создании — см.
    /// `defaultRingingLimit`; параметром, а не константой, потому что иначе его
    /// не проверить: тест не станет ждать три минуты.
    private let ringingLimit: Interval

    /// События агента. Управляющие (регистрация, вызов, закрытие канала) не
    /// вытесняются журналом: у них своя полоса, см. `SIPEventQueue`.
    public nonisolated let events: SIPEventQueue<Event>

    /// Сколько строк журнала агента пропущено из-за переполнения.
    public nonisolated var droppedDiagnosticCount: Int { events.droppedCount }

    /// Предел диагностической полосы событий агента.
    public static let diagnosticEventCapacity = 256

    // Идентификаторы серии регистраций: Call-ID и tag постоянны, пока агент жив.
    private let registrationCallID = SIPToken.callID()
    private let localTag = SIPToken.tag()
    private var cseq = 0

    /// Адрес, который мы указываем в Contact. Сначала локальный, после первого
    /// ответа — тот, которым нас видит сервер.
    private var contactEndpoint: SIPEndpoint?
    private var cachedChallenge: (challenge: DigestChallenge, responseHeader: String)?
    private var nonceCount = 0

    /// Линии, адресуемые по Call-ID.
    ///
    /// Ключ именно Call-ID, а не порядковый номер линии: все входящие запросы
    /// приходят с ним, и любой другой ключ пришлось бы искать перебором на
    /// каждый BYE, повторный INVITE и NOTIFY.
    private var calls: [String: ActiveCall] = [:]

    /// Порядок появления линий. Словарь его не хранит, а оператору линии нужны
    /// в том порядке, в каком он их завёл: первая — разговор, вторая —
    /// консультация, третья — конференция.
    private var lineOrder: [String] = []

    /// Сколько разговоров агент держит одновременно.
    ///
    /// Три — это исходный разговор, консультационный звонок и третий участник
    /// для конференции. Четвёртую линию оператор не удержит в голове, а
    /// каждая занимает пару портов RTP/RTCP и свой диалог на сервере.
    public static let maximumLines = 3

    /// Сколько терпеть гудки без финального ответа — значение по умолчанию.
    ///
    /// Слой транзакций после первого 1xx не ограничивает исходящий звонок
    /// ничем, и это правильно: таймер B живёт только в состоянии calling,
    /// потому что гудеть у вызываемого может сколько угодно — обрывать это по
    /// таймеру транзакции нельзя. Но «сколько угодно» там означает буквально
    /// вечность, и линия оставалась в «Гудках» навсегда всякий раз, когда
    /// финальный ответ до нас не доехал: UDP через интернет, протухший
    /// NAT-биндинг — и все ретрансмиссии 486 по таймеру G уходят в никуда.
    /// Единственным выходом оставался отбой руками, а пара портов RTP и место
    /// линии всё это время числились занятыми.
    ///
    /// Три минуты — величина таймера C из RFC 3261 §16.6, той же природы
    /// («прокси не ждёт вечно») и с тем же смыслом: это не срок дозвона, а
    /// признак того, что разговаривать уже не с кем. Живой звонок столько не
    /// гудит: и АТС, и мобильная сеть сдаются раньше.
    public static let defaultRingingLimit: Interval = .seconds(180)

    private struct ActiveCall {

        /// Кто кому позвонил. От этого зависит буквально всё: как завершать до
        /// ответа (CANCEL против 486), чей тег в каком заголовке и кто должен
        /// прислать ACK.
        enum Role { case caller, callee }

        let role: Role
        let callID: String
        /// Номер собеседника: цель набора у исходящего, From у входящего.
        let peer: String
        let localTag: String
        let branch: String
        /// Номер CSeq INVITE. ACK на 2xx обязан повторить его.
        let inviteSequence: Int
        let continuation: AsyncStream<SIPCallEvent>.Continuation
        var dialog: SIPDialog?
        var state: SIPCallState

        /// Входящий INVITE целиком: на него надо отвечать, и не один раз.
        var inviteRequest: SIPRequest?

        /// Последнее тело SDP, которое мы отправили по этому звонку.
        ///
        /// Нужно на повторный INVITE без предложения: такой запрос означает
        /// «объяви заново, чем ты располагаешь», и отвечать на него надо тем,
        /// о чём уже договорились.
        var localSDP: Data?

        /// Наш повторный INVITE в пути.
        ///
        /// Встречное предложение в этот момент обязано получить 491, а не
        /// второй ответ: два пересогласования одного диалога, разошедшиеся в
        /// пути, — это классическая ничья, из которой без 491 не выбраться.
        var isRenegotiating = false

        /// REFER уже принят в работу. Второй перевод того же диалога до
        /// финального NOTIFY двусмысленен и потому отклоняется локально.
        var isTransferring = false

        /// Договорённость об обновлении сессии, если она состоялась.
        ///
        /// `nil` — таймера нет, и это не то же самое, что «таймер с большим
        /// сроком»: без договорённости не заводится ни обновление, ни слежение,
        /// потому что вторая сторона о них не знает.
        var sessionTimer: SIPSessionTimer?

        /// Обновление сессии или слежение за чужим — смотря какая роль нам
        /// досталась. Задача одна: ролей взаимоисключающие две.
        var sessionTimerTask: Task<Void, Never>?

        /// Предел гудков. Заводится на первом 1xx, снимается вместе с линией.
        /// Разбор — у `SIPUserAgent.ringingLimit`.
        var ringingTimeoutTask: Task<Void, Never>?

        /// Последний SDP раннего медиа, отданный наверх. См. `emitEarlyMedia`.
        var earlyMediaBody: Data?

        /// Сколько разных SDP раннего медиа уже отдано наверх. Поток событий
        /// звонка не вытесняет ничего, поэтому поток 183 с меняющимся телом
        /// обрезается здесь, а не в буфере — финал звонка остаётся на месте.
        var earlyMediaUpdates = 0
    }

    // MARK: - Линии

    /// Что снаружи видно про одну линию.
    ///
    /// Снимок, а не ссылка на живой звонок: агент — actor, и отдавать наружу
    /// изменяемое состояние значило бы отдать гонку.
    public struct Line: Sendable, Equatable {
        public let callID: String
        public let peer: String
        public let state: SIPCallState
        /// Позвонили мы. Входящая линия одна и только первая: занятому
        /// оператору второй вызов не показывается вовсе.
        public let isOutgoing: Bool
        /// Идентификатор для Replaces. До ответа диалога ещё нет.
        public let dialogIdentifier: SIPDialogIdentifier?
    }

    /// Линии в порядке появления.
    public var lines: [Line] {
        lineOrder.compactMap { callID in
            guard let call = calls[callID] else { return nil }
            return Line(
                callID: call.callID,
                peer: call.peer,
                state: call.state,
                isOutgoing: call.role == .caller,
                dialogIdentifier: call.dialog.map(SIPDialogIdentifier.init(dialog:))
            )
        }
    }

    /// Линии, место под которые занято, а диалога ещё нет.
    ///
    /// Между `placeCall` и первым INVITE есть ожидание готовности транспорта, и
    /// без этого множества два быстрых нажатия проходят проверку свободной
    /// линии оба: `calls` в этот момент ещё пуст. Занять место надо там, где
    /// решение принимается, — в синхронной части `placeCall`.
    private var reservedLines: Set<String> = []

    /// Свободна ли ещё одна линия.
    public var hasFreeLine: Bool {
        calls.count + reservedLines.count < Self.maximumLines
    }

    private func add(_ call: ActiveCall) {
        reservedLines.remove(call.callID)
        if calls.updateValue(call, forKey: call.callID) == nil {
            lineOrder.append(call.callID)
        }
    }

    private func removeCall(_ callID: String) {
        reservedLines.remove(callID)
        // Снимать таймер сессии надо именно здесь: это единственная точка, через
        // которую линия исчезает, а переживший её таймер положил бы трубку на
        // чужом разговоре — Call-ID к тому времени принадлежит уже не ему.
        let removed = calls.removeValue(forKey: callID)
        removed?.sessionTimerTask?.cancel()
        removed?.ringingTimeoutTask?.cancel()
        lineOrder.removeAll { $0 == callID }
    }

    /// Приводит необязательный Call-ID к существующей линии.
    ///
    /// Без аргумента адресуется единственная линия — так вызывают `sipcheck` и
    /// проверки, которым многолинейность не нужна. При двух и более линиях
    /// умолчания нет: догадка здесь означала бы положить трубку не тому.
    private func resolve(_ callID: String?) -> ActiveCall? {
        if let callID { return calls[callID] }
        guard lineOrder.count == 1 else { return nil }
        return calls[lineOrder[0]]
    }

    /// Линия, на которой сейчас звонят нам.
    private var incomingCall: ActiveCall? {
        lineOrder.lazy.compactMap { self.calls[$0] }.first { $0.state == .incoming }
    }

    /// Активная подписка, созданная REFER. Ключ — Call-ID исходного диалога:
    /// NOTIFY приходит внутри него и тем же ключом однозначно находится.
    private var transferSubscriptions:
        [String: AsyncStream<SIPTransferEvent>.Continuation] = [:]
    private var transferTimeoutTasks: [String: Task<Void, Never>] = [:]

    /// Сколько ждать финальный NOTIFY после принятого REFER.
    ///
    /// Настраивается только ради проверок: боевое значение согласовано с
    /// заказчиком и равно минуте.
    private let transferResultTimeout: Interval

    private var state: SIPRegistrationState = .idle
    private var registrationTask: Task<Void, Never>?
    private var requestPumpTask: Task<Void, Never>?
    private var serverInvitePumpTask: Task<Void, Never>?
    private var channelClosurePumpTask: Task<Void, Never>?
    private var keepAliveTask: Task<Void, Never>?
    private var isStopping = false

    /// Канал закрылся насовсем — и это состояние необратимо для этого агента.
    ///
    /// Отдельный признак, а не одна отмена задачи, потому что `cancel()`
    /// останавливает цикл не сразу: попытка регистрации, уже вошедшая в
    /// обработку отказа, успевает записать своё «повтор через N с» поверх
    /// нашего «канал закрыт». Ровно эту гонку и поймал тест.
    private var isChannelClosed = false

    private var consecutiveFailures = 0

    /// Доходит ли до нас опрос сервера. Устройство и цена — в `QualifyWatch`.
    private var qualifyWatch = QualifyWatch()

    /// Как часто удерживать привязку NAT пустым пакетом.
    private let keepAliveInterval: Interval

    /// Что предлагать по RFC 4028.
    private let sessionTimerPolicy: SIPSessionTimerPolicy

    /// Открыть дорогу до сервера перед тем, как по ней пойдёт SIP.
    ///
    /// Обычно `nil`: сервер во внутренней сети никаким стуком не закрыт. Для
    /// удалённого профиля сюда встаёт `PortKnocker` — см. его же описание и
    /// [docs/remote-access.md](../../../../docs/remote-access.md).
    public typealias IncomingScreen = @Sendable (String, String?, Bool) -> Int?
    private let screenIncoming: IncomingScreen?
    private var lastNATRefresh: MonotonicClock.Instant?
    private let pathOpener: SIPPathOpener?

    public init(
        account: SIPAccount,
        credentials: DigestAuthentication.Credentials,
        channel: SIPTransportChannel,
        timers: SIPTransactionLayer.Timers = .init(),
        userAgentName: String = SIPUserAgent.defaultUserAgentName,
        transferResultTimeout: Interval = .seconds(60),
        ringingLimit: Interval = SIPUserAgent.defaultRingingLimit,
        keepAliveInterval: Interval? = nil,
        sessionTimerPolicy: SIPSessionTimerPolicy = SIPSessionTimerPolicy(),
        screenIncoming: IncomingScreen? = nil,
        pathOpener: SIPPathOpener? = nil
    ) {
        self.account = account
        self.credentials = credentials
        self.transactions = SIPTransactionLayer(channel: channel, timers: timers)
        self.userAgentName = userAgentName
        self.transferResultTimeout = transferResultTimeout
        self.ringingLimit = ringingLimit
        self.keepAliveInterval =
            keepAliveInterval ?? Self.defaultKeepAliveInterval(for: account.transport)
        self.sessionTimerPolicy = sessionTimerPolicy
        self.screenIncoming = screenIncoming
        self.pathOpener = pathOpener

        events = SIPEventQueue(regularCapacity: Self.diagnosticEventCapacity) { count in
            // не переводится: строка журнала
            .log(level: .warning, message: "журнал агента переполнен: пропущено строк — \(count)")
        }
    }

    public var registrationState: SIPRegistrationState { state }

    /// Почему регистрация не удалась в последний раз — **типом**, а не строкой.
    ///
    /// `SIPRegistrationState.failed` несёт готовую подпись для оператора, и она
    /// переведена: сравнивать её в коде нельзя, иначе разбор причины сломается от
    /// смены языка машины. Мастеру первоначальной настройки (этап 9) причина нужна
    /// именно разобранной — «неверный пароль» и «сервер молчит» требуют от
    /// техподдержки разных действий, — поэтому она лежит здесь отдельно.
    ///
    /// `nil` — ни одной неудачи с последнего успеха: значение сбрасывается на
    /// каждой удавшейся регистрации, чтобы вчерашний отказ не читался как
    /// сегодняшний.
    public private(set) var lastRegistrationFailure: RegistrationError?

    // MARK: - Жизненный цикл

    public func start() async {
        guard registrationTask == nil else { return }
        isStopping = false
        isChannelClosed = false

        let events = events
        await transactions.setTrace { text in
            events.yield(.log(level: .debug, message: text), lane: .regular)
        }
        await transactions.setObservedResponse { [weak self] response in
            Task { await self?.checkNATChange(response) }
        }
        await transactions.start()

        let inbound = transactions.inboundRequests
        requestPumpTask = Task { [weak self] in
            for await request in inbound {
                await self?.handle(inbound: request)
            }
        }

        let serverInvites = transactions.serverInviteEvents
        serverInvitePumpTask = Task { [weak self] in
            for await event in serverInvites {
                await self?.handle(serverInvite: event)
            }
        }

        let closures = transactions.channelClosures
        channelClosurePumpTask = Task { [weak self] in
            for await reason in closures {
                await self?.handle(channelClosed: reason)
            }
        }

        registrationTask = Task { [weak self] in
            await self?.runRegistrationLoop()
        }

        keepAliveTask = Task { [weak self] in
            await self?.runKeepAliveLoop()
        }
    }

    /// Канал закрылся насовсем.
    ///
    /// Всё, что можно сделать изнутри агента, — перестать делать вид, что
    /// повторы помогут: цикл регистрации останавливается, а наверх уходит
    /// событие. Дальше либо приложение пересоберёт транспорт и поднимет нового
    /// агента, либо не пересоберёт — но тогда и «повтор через N с» на экране
    /// врать не будет.
    private func handle(channelClosed reason: String) {
        guard !isStopping, !isChannelClosed else { return }
        isChannelClosed = true
        registrationTask?.cancel()
        registrationTask = nil
        keepAliveTask?.cancel()
        keepAliveTask = nil
        log(.error, "канал закрыт: \(reason)")
        set(state: .failed(reason: reason, retryAt: nil))
        events.yield(.channelClosed(reason: reason), lane: .priority)
    }

    /// Немедленно перерегистрироваться, не дожидаясь планового обновления.
    ///
    /// Нужна и пользователю (кнопка «Переподключить»), и при смене сети: старая
    /// регистрация после смены адреса указывает не туда, и ждать её истечения
    /// значит не принимать звонки несколько минут.
    public func reregisterNow() async {
        guard !isStopping else { return }
        registrationTask?.cancel()
        consecutiveFailures = 0
        registrationTask = Task { [weak self] in
            await self?.runRegistrationLoop()
        }
    }

    /// Снимает регистрацию и закрывает канал.
    ///
    /// Снятие делается best-effort с коротким таймаутом: если сервер недоступен,
    /// приложение не должно висеть на выходе. Регистрация всё равно истечёт сама.
    public func stop() async {
        isStopping = true
        registrationTask?.cancel()
        registrationTask = nil
        keepAliveTask?.cancel()
        keepAliveTask = nil

        // Сначала закрываем текущий диалог, пока транспорт ещё доступен. Иначе
        // приложение уже отключено, а сервер продолжает держать канал; поток
        // событий звонка также обязан завершиться до остановки event pump.
        await hangUp()

        if state.isRegistered {
            set(state: .unregistering)
            // Именно register(expires: 0), а не одиночный sendRegister: снятие
            // регистрации сервер тоже требует авторизовать, и без обработки 401
            // пир остаётся зарегистрированным до истечения срока.
            let unregister = Task { try await self.register(expires: 0) }
            let timeout = Task {
                try? await Task.sleep(.seconds(3))
                unregister.cancel()
            }
            _ = try? await unregister.value
            timeout.cancel()
        }

        requestPumpTask?.cancel()
        requestPumpTask = nil
        serverInvitePumpTask?.cancel()
        serverInvitePumpTask = nil
        channelClosurePumpTask?.cancel()
        channelClosurePumpTask = nil
        await transactions.stop()
        set(state: .idle)
        events.finish()
    }

    // MARK: - Регистрация

    private func runRegistrationLoop() async {
        while !isStopping, !isChannelClosed, !Task.isCancelled {
            do {
                // Перед REGISTER, а не параллельно с ним: пока дорога закрыта,
                // запрос уходит в никуда и стоит нам полного цикла ожидания
                // ответа плюс шага backoff. Повод `.retry` не пропускается
                // никогда — самая правдоподобная причина отказа в том, что
                // публичный адрес сменился и в списке шлюза его больше нет.
                await pathOpener?.openPath(
                    reason: consecutiveFailures > 0 ? .retry : .registration
                )
                guard !isStopping, !Task.isCancelled else { return }

                set(state: .registering)
                let granted = try await register(expires: account.registrationExpires)
                consecutiveFailures = 0
                lastRegistrationFailure = nil

                qualifyWatch.noteReachable(at: .now)

                let expiresAt = Date().addingTimeInterval(Double(granted))
                let contact = contactEndpoint.map(\.description) ?? "—"
                set(state: .registered(expiresAt: expiresAt, contact: contact))
                log(.info, "зарегистрирован на \(granted) с, Contact \(contact)")

                let refreshAfter = Self.refreshInterval(forGrantedExpires: granted)
                log(.debug, "обновление регистрации через \(refreshAfter) с")
                try await Task.sleep(.seconds(refreshAfter))
            } catch is CancellationError {
                return
            } catch {
                // Закрытый канал уже всё сказал про себя сам, и «повтор через
                // N с» поверх этого был бы обещанием, которое не сбудется.
                guard !isStopping, !isChannelClosed else { return }
                consecutiveFailures += 1
                lastRegistrationFailure = error as? RegistrationError
                let delay = Self.backoffDelay(forAttempt: consecutiveFailures)
                let reason = Self.describe(error)
                set(state: .failed(reason: reason, retryAt: Date().addingTimeInterval(Double(delay))))
                log(.warning, "регистрация не удалась: \(reason). Повтор через \(delay) с")
                do {
                    try await Task.sleep(.seconds(delay))
                } catch {
                    return
                }
            }
        }
    }

    // MARK: - Удержание привязки NAT

    /// Держит открытой дорогу от сервера к нам.
    ///
    /// Без этого цикла единственный исходящий трафик между звонками — обновление
    /// регистрации, а оно редкое: `refreshInterval` считает от выданного сервером
    /// срока, и при боевых `Reg. default duration: 3600` пауза между пакетами
    /// доходит до часа. NAT и межсетевые экраны закрывают привязку UDP заметно
    /// раньше — типичные таймауты 30–120 секунд. Дальше выглядит это так:
    /// клиент показывает «зарегистрирован», сервер считает пир живым, а INVITE
    /// из очереди раздачи до рабочего места не доходит вовсе, потому что обратной
    /// дороги через NAT уже нет. Для колл-центра, где входящий звонок и есть
    /// работа, это отказ, который ничем себя не обнаруживает.
    ///
    /// Пакет уходит независимо от состояния регистрации: пока идёт повтор после
    /// отказа (backoff доходит до 300 секунд), привязка нужна ровно затем, чтобы
    /// до нас дошёл ответ на следующий REGISTER.
    private func runKeepAliveLoop() async {
        while !isStopping, !Task.isCancelled {
            do {
                try await Task.sleep(Self.jittered(keepAliveInterval))
            } catch {
                return
            }
            guard !isStopping, !Task.isCancelled else { return }

            // Стук едет на этом же цикле, а не на своём таймере: своя задача
            // означала бы третий жизненный цикл со своими start/stop, а нужен
            // ровно тот же — «пока мы подключены». Тик здесь частый, редким его
            // делает `PortKnockThrottle`, и при внутреннем сервере вызова нет
            // вовсе, потому что нет и `pathOpener`.
            await pathOpener?.openPath(reason: .periodic)
            guard !isStopping, !Task.isCancelled else { return }

            do {
                try await transactions.sendKeepAlive()
                // Успешную отправку тоже пишем, и это не шум. Раньше keep-alive
                // не оставлял в журнале ни строки, и разобрать по архиву жалобу
                // «перестал быть доступен» было нечем: «пакеты уходили, но не
                // помогли» и «пакеты не уходили» выглядели одинаково, а лечатся
                // по-разному. Уровень отладочный, тик редкий — 25 секунд на UDP.
                log(.debug, "keep-alive ушёл")
            } catch {
                // Молча: транспорт сообщает о своих отказах сам, через события
                // канала. Дублировать их предупреждением на каждый тик значит
                // залить журнал одним и тем же, пока сеть лежит.
                log(.debug, "keep-alive не ушёл: \(error)")
            }

            checkQualifySilence()
        }
    }

    /// Проверяет, не пропал ли опрос сервера, и лечит это перерегистрацией.
    ///
    /// Едет на такте keep-alive, а не на своём таймере: третий жизненный цикл
    /// со своими start/stop не нужен, а нужный уже есть — «пока мы подключены».
    ///
    /// Лечение выбрано по журналу, а не по догадке: в архиве 18 августа 2026
    /// каждый провал опроса кончался ровно в ту миллисекунду, когда уходил
    /// очередной REGISTER. То есть исходящий запрос открывает обратную дорогу
    /// обратно, и ждать планового обновления — значит ждать зря.
    private func checkNATChange(_ response: SIPResponse) async {
        guard state.isRegistered, !isStopping else { return }
        let now = MonotonicClock.now
        if let lastNATRefresh, (now - lastNATRefresh).seconds < 30 { return }
        guard learnObservedEndpoint(from: response) else { return }
        lastNATRefresh = now
        await reregisterNow()
    }

    private func checkQualifySilence() {
        guard state.isRegistered else { return }
        guard let silence = qualifyWatch.silenceIfLost(at: .now) else { return }

        log(
            .warning,
            "сервер не опрашивал нас \(Int(silence.seconds)) с при живой регистрации —"
                + " обратной дороги нет, перерегистрируемся"
        )
        Task { [weak self] in await self?.reregisterNow() }
    }

    /// Интервал по умолчанию для транспорта.
    ///
    /// UDP — 25 секунд: меньше самого короткого распространённого таймаута NAT
    /// (30 секунд) с запасом на дрожание. Для TCP и TLS привязка живёт кратно
    /// дольше, и там хватает 120 секунд из RFC 5626 §4.4.1.
    static func defaultKeepAliveInterval(for transport: SIPTransport) -> Interval {
        transport.isReliable ? .seconds(120) : .seconds(25)
    }

    /// Разброс ±10 %, чтобы рабочие места не били в сервер в такт.
    ///
    /// Смена в колл-центре начинается одновременно, и без разброса полсотни
    /// клиентов синхронно шлют keep-alive в одну и ту же секунду — ровно то, от
    /// чего RFC 5626 §4.4.1 и предостерегает. Пакет крошечный, но и повод
    /// синхронизировать его отсутствует.
    static func jittered(_ interval: Interval) -> Interval {
        let spread = interval.nanoseconds / 10
        guard spread > 0 else { return interval }
        return Interval(nanoseconds: interval.nanoseconds + Int64.random(in: -spread...spread))
    }

    /// Одна попытка регистрации. Возвращает выданный сервером срок в секундах.
    ///
    /// `expires: 0` означает снятие регистрации — путь тот же, включая
    /// обязательную авторизацию.
    private func register(expires: Int) async throws -> Int {
        var requestedExpires = expires
        /// Сколько раз в рамках этой попытки мы уже ответили на вызов сервера.
        var challengeAnswers = 0
        /// Сколько раз уже правили Contact по подсказке сервера.
        var contactCorrections = 0

        // Попыток немного и они разные по смыслу: ответ на вызов, повтор с
        // увеличенным сроком по 423 и повтор с исправленным Contact после того,
        // как сервер сообщил наш внешний адрес.
        for _ in 0..<4 {
            let response = try await sendRegister(expires: requestedExpires)

            // Внешний адрес узнаём из ЛЮБОГО ответа, включая 401. Тогда повтор
            // с авторизацией уже несёт правильный Contact, и лишнего круга
            // регистрации не происходит.
            let contactChanged = learnObservedEndpoint(from: response)

            if response.isSuccess {
                // Правим Contact не более одного раза за попытку. Некоторые NAT
                // (и vpnkit в Docker Desktop) выдают новый внешний порт чуть ли
                // не на каждую датаграмму — без ограничения регистрация уходила
                // бы в круг «исправили Contact, сервер видит новый порт» и
                // падала по числу попыток.
                if contactChanged, contactCorrections == 0 {
                    contactCorrections += 1
                    log(.info, "Contact исправлен на внешний адрес, перерегистрируемся")
                    continue
                }
                if contactChanged {
                    log(.debug, "сервер снова сообщил другой адрес; регистрацию принимаем как есть")
                }
                return grantedExpires(from: response, requested: requestedExpires)
            }

            if response.isAuthenticationRequired {
                guard let offered = response.authenticationChallenges.first else {
                    throw RegistrationError.rejected(status: response.statusCode, reason: response.reasonPhrase)
                }

                // Второй вызов подряд после того, как мы уже ответили, означает
                // неверные креды. Asterisk с alwaysauthreject=yes на неверный
                // пароль отвечает не 403, а тем же 401 — чтобы не выдавать,
                // существует ли такой номер. Без этой проверки самая частая
                // реальная ошибка выглядела бы как «слишком много попыток».
                if challengeAnswers >= 1, !offered.challenge.stale {
                    throw RegistrationError.authenticationFailed
                }

                cachedChallenge = offered
                nonceCount = 0
                challengeAnswers += 1
                continue
            }

            if response.statusCode == 423 {
                // Сервер считает срок слишком коротким и говорит минимум.
                guard let minimum = response.headers.integer(SIPHeaderName.minExpires),
                      minimum > requestedExpires
                else {
                    throw RegistrationError.rejected(status: 423, reason: NSLocalizedString("Interval Too Brief без Min-Expires", bundle: .module, comment: "причина, которую видит оператор"))
                }
                log(.info, "сервер требует минимум \(minimum) с")
                requestedExpires = minimum
                continue
            }

            throw RegistrationError.rejected(status: response.statusCode, reason: response.reasonPhrase)
        }

        throw RegistrationError.tooManyAttempts
    }

    private func sendRegister(expires: Int) async throws -> SIPResponse {
        let request = try await makeRegister(expires: expires)
        log(.debug, "-> REGISTER expires=\(expires) cseq=\(cseq)")
        let response = try await transactions.send(request)
        log(.debug, "<- \(response.statusCode) \(response.reasonPhrase)")
        return response
    }

    private func makeRegister(expires: Int) async throws -> SIPRequest {
        let local = try await transactions.waitUntilReady()
        if contactEndpoint == nil {
            contactEndpoint = local
        }
        let contact = contactEndpoint ?? local

        var request = SIPRequest(method: .register, uri: account.registrarURI)

        // Via содержит адрес, С КОТОРОГО отправляем, а не тот, которым нас видно:
        // rport просит сервер сообщить второе, и подменять первое нельзя.
        var via = SIPVia(transport: account.transport, host: local.host, port: local.port)
        via.branch = SIPToken.branch()
        via.requestRport()
        request.headers.append(SIPHeaderName.via, via.description)

        request.headers.append(SIPHeaderName.maxForwards, "70")

        var from = NameAddress(
            displayName: account.effectiveDisplayName,
            uri: account.addressOfRecord
        )
        from.tag = localTag
        request.headers.append(SIPHeaderName.from, from.description)
        request.headers.append(SIPHeaderName.to, NameAddress(uri: account.addressOfRecord).description)
        request.headers.append(SIPHeaderName.callID, registrationCallID)

        cseq += 1
        request.headers.append(SIPHeaderName.cseq, "\(cseq) \(SIPMethod.register.rawValue)")

        var contactURI = SIPURI(user: account.username, host: contact.host, port: contact.port)
        if account.transport != .udp {
            contactURI[parameter: "transport"] = account.transport.rawValue
        }
        request.headers.append(SIPHeaderName.contact, NameAddress(uri: contactURI).description)

        request.headers.append(SIPHeaderName.expires, String(expires))
        request.headers.append(SIPHeaderName.allow, Self.allowedMethods)
        request.headers.append(SIPHeaderName.supported, "replaces")
        request.headers.append(SIPHeaderName.userAgent, userAgentName)

        // Упреждающая авторизация: если вызов уже известен, отвечаем сразу и
        // экономим полный обмен 401 на каждом обновлении. Если nonce устарел,
        // сервер пришлёт новый вызов, и мы повторим.
        if let cached = cachedChallenge {
            nonceCount += 1
            let value = try DigestAuthentication.authorizationValue(
                credentials: DigestAuthentication.Credentials(
                    username: account.effectiveAuthUsername,
                    password: credentials.password
                ),
                challenge: cached.challenge,
                method: .register,
                digestURI: account.registrarURI.description,
                nonceCount: nonceCount
            )
            request.headers.append(cached.responseHeader, value)
        }

        return request
    }

    /// Запоминает внешний адрес, сообщённый сервером в received/rport.
    ///
    /// Возвращает true, если адрес отличается от того, что уже стоит в Contact.
    /// Без этой правки при работе через NAT регистрация формально успешна, а
    /// входящие звонки уходят на локальный адрес и не доходят никогда.
    private func learnObservedEndpoint(from response: SIPResponse) -> Bool {
        guard let observed = response.topVia?.observedAddress,
              let port = observed.port
        else { return false }

        let discovered = SIPEndpoint(host: observed.host, port: port)
        guard discovered != contactEndpoint else { return false }

        log(.debug, "сервер видит нас как \(discovered), в Contact было \(contactEndpoint?.description ?? "—")")
        contactEndpoint = discovered
        return true
    }

    private func grantedExpires(from response: SIPResponse, requested: Int) -> Int {
        // Срок может приехать и в Expires, и параметром у Contact. Второе
        // приоритетнее: оно относится именно к нашей привязке.
        let raw: Int
        if let ours = response.contacts.first(where: { $0.uri.user == account.username })?.expires {
            raw = ours
        } else if let contactExpires = response.contacts.compactMap(\.expires).first {
            raw = contactExpires
        } else if let header = response.expires {
            raw = header
        } else {
            raw = requested
        }
        return Self.sanitizedExpires(raw, requested: requested)
    }

    /// Заведомый потолок срока регистрации — сутки.
    ///
    /// У chan_sip `maxexpiry` по умолчанию час, так что суток хватает с запасом
    /// на любую настройку, которая имеет смысл.
    static let maximumExpires = 86_400

    /// Приводит срок из ответа сервера к разумным границам.
    ///
    /// Это число приезжает из сети, а дальше становится интервалом сна — и без
    /// границ ломается дважды. `Expires: 9223372036854775807` переполняет
    /// арифметику наносекунд и роняет процесс на трапе. Значение поменьше, но
    /// всё равно огромное, процесс не роняет, а делает хуже: обновление
    /// регистрации уезжает на годы, привязка на сервере тем временем истекает,
    /// и софтфон молча перестаёт принимать вызовы, считая себя на линии.
    static func sanitizedExpires(_ value: Int, requested: Int) -> Int {
        // Отрицательный срок — мусор. Берём то, что просили сами.
        guard value >= 0 else {
            return min(max(requested, 0), maximumExpires)
        }
        return min(value, maximumExpires)
    }

    // MARK: - Исходящий звонок

    /// Состояние единственной линии. При двух и более возвращает nil —
    /// спрашивать надо `callState(of:)` или `lines`.
    public var callState: SIPCallState? { resolve(nil)?.state }

    public func callState(of callID: String) -> SIPCallState? {
        calls[callID]?.state
    }

    /// Идентификатор установленного диалога для Replaces.
    ///
    /// Он нужен исходному разговору, чтобы сослаться на консультационный. До
    /// ответа диалога ещё нет, поэтому возвращается nil.
    public func dialogIdentifier(of callID: String) -> SIPDialogIdentifier? {
        calls[callID]?.dialog.map(SIPDialogIdentifier.init(dialog:))
    }

    /// То же для единственной линии.
    public var currentDialogIdentifier: SIPDialogIdentifier? {
        resolve(nil)?.dialog.map(SIPDialogIdentifier.init(dialog:))
    }

    /// Адрес, который надо указывать в SDP.
    ///
    /// Это тот же адрес, что в Contact, то есть внешний, сообщённый сервером в
    /// received. Указать в SDP локальный адрес за NAT — значит получить
    /// установленный звонок без звука.
    public var mediaAddress: String? { contactEndpoint?.host }

    /// Звонит по номеру и отдаёт поток событий звонка.
    ///
    /// `offer` — готовое тело SDP. Слой сигнализации его не разбирает: медиа
    /// согласовывает вызывающий, и благодаря этому SIPCore не зависит ни от
    /// кодеков, ни от аудио, и тестируется без звуковой карты.
    ///
    /// Возвращается не только поток событий, но и Call-ID: им линия
    /// адресуется дальше — на удержание, перевод и завершение.
    public func placeCall(
        to target: String,
        offer: Data,
        contentType: String = "application/sdp"
    ) -> SIPOutgoingCall {
        let callID = SIPToken.callID()
        let (stream, continuation) = AsyncStream<SIPCallEvent>.makeStream(bufferingPolicy: .unbounded)

        func reject(_ error: SIPCallError) -> SIPOutgoingCall {
            continuation.yield(.failed(status: 0, reason: error.description))
            continuation.finish()
            return SIPOutgoingCall(callID: callID, events: stream)
        }

        guard hasFreeLine else { return reject(.tooManyLines(maximum: Self.maximumLines)) }

        let number = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !number.isEmpty else { return reject(.emptyTarget) }

        // Место под линию занимается здесь, в синхронной части: дальше идёт
        // ожидание транспорта, и до него `calls` про эту линию ещё не знает.
        reservedLines.insert(callID)

        Task { [weak self] in
            await self?.runCall(
                callID: callID,
                to: number,
                offer: offer,
                contentType: contentType,
                continuation: continuation
            )
        }
        return SIPOutgoingCall(callID: callID, events: stream)
    }

    private func runCall(
        callID: String,
        to target: String,
        offer: Data,
        contentType: String,
        continuation: AsyncStream<SIPCallEvent>.Continuation
    ) async {
        let localTag = SIPToken.tag()
        var sequence = 0

        /// Порог сервера из ответа 422. `nil` — сервер про него ещё не говорил.
        var serverMinimumExpires: Int?
        var authenticationAttempts = 0

        // Три попытки, а не две: к вызову авторизации (chan_sip требует её не
        // только на REGISTER, но и на INVITE) добавился отказ 422 со слишком
        // коротким сроком сессии. Прийти могут оба подряд, и тогда третий
        // запрос — первый, у которого есть шанс.
        for _ in 0..<3 {
            do {
                let local = try await transactions.waitUntilReady()
                sequence += 1

                let request = makeInvite(
                    to: target,
                    callID: callID,
                    localTag: localTag,
                    sequence: sequence,
                    offer: offer,
                    contentType: contentType,
                    local: local,
                    minimumExpires: serverMinimumExpires
                )
                guard let branch = request.topVia?.branch else {
                    finishCall(
                        callID: callID,
                        with: .failed(status: 0, reason: NSLocalizedString("не удалось собрать запрос", bundle: .module, comment: "причина, которую видит оператор")),
                        continuation: continuation
                    )
                    return
                }

                add(ActiveCall(
                    role: .caller,
                    callID: callID,
                    peer: target,
                    localTag: localTag,
                    branch: branch,
                    inviteSequence: sequence,
                    continuation: continuation,
                    dialog: nil,
                    state: .dialing,
                    localSDP: offer
                ))
                emitCallState(.dialing, of: callID)
                log(.info, "-> INVITE \(target)")

                var needsRetry = false

                // Выходим из цикла на первом же финальном событии, а не по
                // закрытию потока: после отказа транзакция ещё живёт таймером D
                // тридцать две секунды, и ждать их незачем.
                events: for await event in await transactions.sendInvite(request) {
                    switch event {
                    case .provisional(let response):
                        log(.debug, "<- \(response.statusCode) \(response.reasonPhrase)")
                        if response.statusCode >= 180 {
                            emitCallState(.ringing, of: callID)
                            armRingingLimit(callID: callID)
                            emitEarlyMedia(from: response, of: callID)
                        }

                    case .success(let response):
                        await handleCallAnswered(
                            callID: callID,
                            request: request,
                            response: response,
                            local: local
                        )
                        return

                    case .failure(let response):
                        if response.isAuthenticationRequired,
                           authenticationAttempts == 0,
                           let offered = response.authenticationChallenges.first {
                            // Без этой строки в журнале оставались два подряд
                            // `-> INVITE` без всякой причины между ними, и
                            // выглядело это дефектом набора. Причина обычная:
                            // chan_sip вызывает на авторизацию и INVITE тоже.
                            log(.debug, "<- \(response.statusCode) на INVITE, отвечаем на вызов")
                            cachedChallenge = offered
                            nonceCount = 0
                            authenticationAttempts += 1
                            needsRetry = true
                            break events
                        }
                        // 422 Session Interval Too Small — не отказ по существу:
                        // сервер называет свой порог и ждёт того же запроса с
                        // ним. Повторяем только если порог назван и он вырос,
                        // иначе получился бы вечный круг одинаковых запросов.
                        if response.statusCode == 422,
                           let minimum = response.headers.integer(SIPSessionTimerHeader.minSE),
                           minimum > (serverMinimumExpires ?? 0) {
                            serverMinimumExpires = minimum
                            log(.debug, "<- 422, сервер требует Min-SE \(minimum) с")
                            needsRetry = true
                            break events
                        }
                        let reason = describeCallFailure(status: response.statusCode, reason: response.reasonPhrase)
                        log(.info, "<- \(response.statusCode) \(response.reasonPhrase)")
                        finishCall(
                            callID: callID,
                            with: .failed(status: response.statusCode, reason: reason),
                            continuation: continuation
                        )
                        return

                    case .timeout:
                        finishCall(
                            callID: callID,
                            with: .failed(status: 408, reason: NSLocalizedString("сервер не ответил", bundle: .module, comment: "причина, которую видит оператор")),
                            continuation: continuation
                        )
                        return

                    case .transportFailed(let reason):
                        finishCall(
                            callID: callID,
                            with: .failed(
                                status: 0,
                                reason: String(
                                    format: NSLocalizedString("сеть: %@", bundle: .module, comment: "причина, которую видит оператор"),
                                    reason
                                )
                            ),
                            continuation: continuation
                        )
                        return
                    }
                }

                guard needsRetry else {
                    // Линии может уже не быть: отбой оператора и предел гудков
                    // закрывают звонок сами, а поток транзакции завершается
                    // после них — своим 487 или своим же пределом ожидания.
                    // Второй финал на том же продолжении ничего не изменит, но
                    // в журнале оставит «звонок прерван» поверх настоящей
                    // причины, и разбирающий жалобу прочтёт именно его.
                    guard calls[callID] != nil else { return }
                    finishCall(
                        callID: callID,
                        with: .failed(status: 0, reason: NSLocalizedString("звонок прерван", bundle: .module, comment: "причина, которую видит оператор")),
                        continuation: continuation
                    )
                    return
                }
            } catch {
                finishCall(
                    callID: callID,
                    with: .failed(status: 0, reason: Self.describe(error)),
                    continuation: continuation
                )
                return
            }
        }

        finishCall(
            callID: callID,
            with: .failed(status: 401, reason: NSLocalizedString("сервер не принял авторизацию", bundle: .module, comment: "причина, которую видит оператор")),
            continuation: continuation
        )
    }

    private func handleCallAnswered(
        callID: String,
        request: SIPRequest,
        response: SIPResponse,
        local: SIPEndpoint
    ) async {
        // Линии уже нет: 200 OK разошёлся в сети с нашим CANCEL или с пределом
        // гудков. Промолчать нельзя — на той стороне это состоявшийся разговор.
        // Без ACK сервер повторяет ответ по таймерам, а потом остаётся с
        // диалогом, о котором мы не знаем: у вызываемого снята трубка, в
        // наушниках тишина, и кладёт её в итоге только таймаут сессии.
        guard var call = calls[callID] else {
            await closeStrayAnswer(request: request, response: response, local: local)
            return
        }

        guard let dialog = SIPDialog(initiatorRequest: request, response: response) else {
            log(.error, "в 200 OK нет Contact — диалог собрать невозможно")
            finishCall(
                callID: callID,
                with: .failed(status: 0, reason: NSLocalizedString("ответ без Contact", bundle: .module, comment: "причина, которую видит оператор")),
                continuation: call.continuation
            )
            return
        }

        call.dialog = dialog
        call.state = .answered
        // Гудки кончились ответом — предел на них больше не нужен. Сам по себе
        // он и не сработал бы (проверяет отсутствие диалога), но задача висела
        // бы до своего срока на каждом состоявшемся разговоре.
        call.ringingTimeoutTask?.cancel()
        call.ringingTimeoutTask = nil
        calls[callID] = call

        armSessionTimer(
            callID: callID,
            negotiated: sessionTimerPolicy.negotiated(fromResponse: response.headers)
        )

        // ACK на 2xx идёт ВНЕ транзакции, по маршруту диалога и с тем же
        // номером CSeq, что у INVITE.
        var via = SIPVia(transport: account.transport, host: local.host, port: local.port)
        via.branch = SIPToken.branch()
        via.requestRport()
        let ack = dialog.makeRequest(
            .ack,
            sequence: call.inviteSequence,
            via: via,
            contact: localContact(local),
            userAgent: userAgentName
        )
        try? await transactions.sendWithoutTransaction(ack)

        log(.info, "<- 200 OK, отправлен ACK")
        call.continuation.yield(.state(.answered))
        call.continuation.yield(.answered(body: response.body, contentType: response.contentType))
    }

    /// Подтверждает и тут же закрывает разговор, которого у нас уже нет.
    ///
    /// Порядок обязателен: сначала ACK, потом BYE. BYE без ACK сервер имеет
    /// полное право не принять — диалог для него ещё не подтверждён.
    private func closeStrayAnswer(
        request: SIPRequest,
        response: SIPResponse,
        local: SIPEndpoint
    ) async {
        guard let dialog = SIPDialog(initiatorRequest: request, response: response),
              let sequence = request.cseq?.number
        else {
            log(.error, "200 OK на снятую линию, а диалог собрать нечем — закрыть её нечем тоже")
            return
        }

        log(.warning, "200 OK пришёл на уже снятую линию — подтверждаем и кладём трубку")

        var via = SIPVia(transport: account.transport, host: local.host, port: local.port)
        via.branch = SIPToken.branch()
        via.requestRport()
        let ack = dialog.makeRequest(
            .ack,
            sequence: sequence,
            via: via,
            contact: localContact(local),
            userAgent: userAgentName
        )
        try? await transactions.sendWithoutTransaction(ack)

        let (updated, byeSequence) = dialog.nextSequence()
        await sendBye(dialog: updated, sequence: byeSequence, local: local)
    }

    // MARK: - Таймер сессии (RFC 4028)

    /// Заводит таймер по состоявшейся договорённости.
    ///
    /// `nil` снимает таймер и не заводит нового — так обрабатывается сервер,
    /// промолчавший про `Session-Expires`. Промолчал значит не участвует, и
    /// заводить слежение в одиночку нельзя: обновлять будет некому, а трубку в
    /// срок положим мы, посреди работающего разговора.
    private func armSessionTimer(callID: String, negotiated: SIPSessionTimer?) {
        guard var call = calls[callID] else { return }

        call.sessionTimerTask?.cancel()
        call.sessionTimer = negotiated
        call.sessionTimerTask = nil

        guard let timer = negotiated else {
            calls[callID] = call
            return
        }

        // Чья роль в диалоге — вопрос не о том, кто сейчас шлёт запрос, а о
        // том, кто позвонил. `uac` в договорённости означает звонящего, и для
        // нас это «мы» только на исходящем звонке.
        let weRefresh = (timer.refresher == .uac) == (call.role == .caller)

        if weRefresh {
            log(.debug, "таймер сессии \(timer.expires) с, обновляем мы")
            call.sessionTimerTask = Task { [weak self] in
                await self?.runSessionRefresh(callID: callID, timer: timer)
            }
        } else {
            log(.debug, "таймер сессии \(timer.expires) с, обновляет собеседник")
            call.sessionTimerTask = Task { [weak self] in
                await self?.runSessionExpiry(callID: callID, timer: timer)
            }
        }

        calls[callID] = call
    }

    /// Наша сторона обновляет сессию: повторный INVITE на середине срока.
    ///
    /// Тело берём то же, о котором уже договорились: обновление сессии — про
    /// срок, а не про медиа, и менять в нём описание потока значило бы
    /// пересогласовывать звук на ровном месте.
    private func runSessionRefresh(callID: String, timer: SIPSessionTimer) async {
        do {
            try await Task.sleep(timer.refreshAfter)
        } catch {
            return
        }
        guard !isStopping, let call = calls[callID], call.state == .answered else { return }

        guard let body = call.localSDP else {
            log(.warning, "нечем обновить сессию: своего SDP нет")
            return
        }

        do {
            _ = try await reinvite(callID: callID, offer: body)
            log(.debug, "сессия обновлена")
        } catch SIPRenegotiationError.requestPending {
            // Собеседник успел первым со своим повторным INVITE. Его запрос и
            // обновит сессию — заново заводить таймер не нужно, это сделает
            // обработчик входящего.
            log(.debug, "обновление сессии разошлось со встречным — считаем обновлённой")
        } catch {
            // Не кладём трубку: до истечения срока остаётся ещё половина, и за
            // это время собеседник может обновить сессию сам. Если не обновит,
            // разговор закончит его собственный таймер.
            log(.warning, "обновить сессию не удалось: \(error)")
        }
    }

    /// Собеседник обновляет — мы следим и кладём трубку, если не обновил.
    ///
    /// Это единственное место, где клиент завершает разговор по своему
    /// решению, а не по команде оператора или собеседника. Поэтому срабатывает
    /// оно только по состоявшейся договорённости и только на полном сроке: к
    /// этому моменту собеседник пропустил и обновление на середине, и весь
    /// остаток срока.
    private func runSessionExpiry(callID: String, timer: SIPSessionTimer) async {
        do {
            try await Task.sleep(timer.expireAfter)
        } catch {
            return
        }
        guard !isStopping, let call = calls[callID], call.state == .answered else { return }

        log(.warning, "сессия не обновлена за \(timer.expires) с — кладём трубку")
        await hangUp(callID: callID)
    }

    /// Перезаводит таймер после того, как сессию обновили.
    ///
    /// Вызывается на обе стороны обновления: и когда обновили нас чужим
    /// повторным INVITE, и когда обновили мы своим. Договорённость при этом не
    /// пересматривается — меняется только точка отсчёта.
    private func restartSessionTimer(callID: String) {
        guard let call = calls[callID], let timer = call.sessionTimer else { return }
        armSessionTimer(callID: callID, negotiated: timer)
    }

    // MARK: - Пересогласование медиа

    /// Как отвечать на чужой повторный INVITE. Задаёт приложение.
    private var mediaRenegotiator: SIPMediaRenegotiator?

    public func setMediaRenegotiator(_ handler: SIPMediaRenegotiator?) {
        mediaRenegotiator = handler
    }

    /// Пересогласовывает медиа внутри идущего разговора — наш повторный INVITE.
    ///
    /// Так делается удержание: отдельной команды «hold» в SIP нет, есть
    /// повторный INVITE со сменой направления в SDP. В консультационном
    /// переводе им же исходная линия ставится на удержание перед вторым
    /// звонком; сам перевод затем выполняется REFER с Replaces.
    ///
    /// Возвращает тело ответа — новый SDP собеседника. Разбирает его вызывающий:
    /// граница слоёв та же, что у обычного звонка.
    @discardableResult
    public func reinvite(
        callID requested: String? = nil,
        offer: Data,
        contentType: String = "application/sdp"
    ) async throws -> Data {
        guard let existing = resolve(requested), existing.dialog != nil, existing.state == .answered else {
            throw SIPRenegotiationError.noActiveCall
        }
        guard !existing.isRenegotiating else { throw SIPRenegotiationError.alreadyRenegotiating }

        let callID = existing.callID
        setRenegotiating(true, callID: callID)
        defer { setRenegotiating(false, callID: callID) }

        // Две попытки по той же причине, что и у первого INVITE: chan_sip
        // требует авторизацию и на повторный.
        for attempt in 0..<2 {
            let local: SIPEndpoint
            do {
                local = try await transactions.waitUntilReady()
            } catch {
                throw SIPRenegotiationError.transportFailed(Self.describe(error))
            }

            guard var call = calls[callID], let dialog = call.dialog else {
                throw SIPRenegotiationError.noActiveCall
            }

            let (updated, sequence) = dialog.nextSequence()
            call.dialog = updated
            calls[callID] = call

            var via = SIPVia(transport: account.transport, host: local.host, port: local.port)
            via.branch = SIPToken.branch()
            via.requestRport()

            var request = updated.makeRequest(
                .invite,
                sequence: sequence,
                via: via,
                contact: localContact(local),
                userAgent: userAgentName
            )
            request.body = offer
            request.headers.append(SIPHeaderName.contentType, contentType)
            request.headers.append(SIPHeaderName.allow, Self.allowedMethods)
            request.headers.append(SIPHeaderName.supported, Self.supportedOptionTags)
            // Повторный INVITE внутри диалога с таймером обязан нести срок
            // (RFC 4028 §7.4): без него собеседник читает запрос как отказ от
            // договорённости и снимает свой таймер. Роль не пересматриваем —
            // повторяем ту, о которой договорились при установлении.
            if let timer = call.sessionTimer {
                request.headers.append(SIPSessionTimerHeader.sessionExpires, timer.headerValue)
                request.headers.append(
                    SIPSessionTimerHeader.minSE,
                    String(sessionTimerPolicy.minimumExpires)
                )
            }
            if let cached = cachedChallenge,
               let value = try? authorization(for: .invite, uri: request.uri, challenge: cached) {
                request.headers.append(cached.responseHeader, value)
            }

            log(.debug, "-> повторный INVITE cseq=\(sequence)")

            var needsRetryWithAuth = false

            events: for await event in await transactions.sendInvite(request) {
                switch event {
                case .provisional:
                    continue

                case .success(let response):
                    await acknowledge(
                        callID: callID,
                        reinvite: response,
                        sequence: sequence,
                        local: local,
                        offer: offer
                    )
                    // Любой удавшийся повторный INVITE обновляет сессию, а не
                    // только тот, который затевался ради неё: для RFC 4028
                    // удержание и обновление — один и тот же запрос.
                    restartSessionTimer(callID: callID)
                    log(.info, "<- 200 OK на повторный INVITE")
                    return response.body

                case .failure(let response):
                    if response.isAuthenticationRequired,
                       attempt == 0,
                       let offered = response.authenticationChallenges.first {
                        cachedChallenge = offered
                        nonceCount = 0
                        needsRetryWithAuth = true
                        break events
                    }
                    // 491 — не ошибка сети и не отказ по существу: собеседник
                    // просто успел первым. Решать, ждать ли и повторять,
                    // должен вызывающий — он один знает, зачем звал.
                    if response.statusCode == 491 {
                        throw SIPRenegotiationError.requestPending
                    }
                    throw SIPRenegotiationError.rejected(
                        status: response.statusCode,
                        reason: response.reasonPhrase
                    )

                case .timeout:
                    throw SIPRenegotiationError.timeout

                case .transportFailed(let reason):
                    throw SIPRenegotiationError.transportFailed(reason)
                }
            }

            guard needsRetryWithAuth else {
                throw SIPRenegotiationError.timeout
            }
        }

        throw SIPRenegotiationError.rejected(status: 401, reason: NSLocalizedString("сервер не принял авторизацию", bundle: .module, comment: "причина, которую видит оператор"))
    }

    private func setRenegotiating(_ value: Bool, callID: String) {
        guard var call = calls[callID] else { return }
        call.isRenegotiating = value
        calls[callID] = call
    }

    /// Подтверждает 200 OK на наш повторный INVITE и запоминает новые параметры.
    private func acknowledge(
        callID: String,
        reinvite response: SIPResponse,
        sequence: Int,
        local: SIPEndpoint,
        offer: Data
    ) async {
        guard var call = calls[callID], var dialog = call.dialog else { return }

        // Contact в ответе может смениться: RFC 3261 §12.2.1.2 называет это
        // обновлением цели, и пропустить его значит слать следующий BYE туда,
        // где собеседника уже нет.
        if let contact = response.contacts.first?.uri {
            dialog.remoteTarget = contact
        }
        call.dialog = dialog
        call.localSDP = offer
        calls[callID] = call

        var via = SIPVia(transport: account.transport, host: local.host, port: local.port)
        via.branch = SIPToken.branch()
        via.requestRport()
        let ack = dialog.makeRequest(
            .ack,
            sequence: sequence,
            via: via,
            contact: localContact(local),
            userAgent: userAgentName
        )
        try? await transactions.sendWithoutTransaction(ack)
    }

    // MARK: - Перевод

    /// Переводит текущий разговор на номер через REFER (RFC 3515).
    ///
    /// Без `replacing` это слепой перевод. С `replacing` в Refer-To добавляется
    /// URI-header Replaces — адресат нового INVITE заменит уже идущий
    /// консультационный разговор (RFC 3891).
    ///
    /// `callID` — линия, ПО КОТОРОЙ уходит REFER, то есть исходный разговор.
    /// Консультационная линия при этом называется в `replacing`, и завершать её
    /// после успеха — дело вызывающего.
    public func transfer(
        callID requested: String? = nil,
        to target: String,
        replacing: SIPDialogIdentifier? = nil
    ) -> AsyncStream<SIPTransferEvent> {
        let (stream, continuation) = AsyncStream<SIPTransferEvent>.makeStream(
            bufferingPolicy: .unbounded
        )

        func reject(_ error: SIPTransferError) -> AsyncStream<SIPTransferEvent> {
            let status: Int
            switch error {
            case .rejected(let code, _): status = code
            default: status = 0
            }
            continuation.yield(.failed(status: status, reason: error.description))
            continuation.finish()
            return stream
        }

        let number = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !number.isEmpty else { return reject(.emptyTarget) }
        guard number.rangeOfCharacter(
            from: .whitespacesAndNewlines.union(.controlCharacters)
        ) == nil else {
            return reject(.invalidTarget)
        }
        guard let call = resolve(requested), call.dialog != nil, call.state == .answered else {
            return reject(.noActiveCall)
        }
        guard !call.isTransferring else { return reject(.alreadyTransferring) }

        transferSubscriptions[call.callID] = continuation
        setTransferring(true, callID: call.callID)
        Task { [weak self] in
            await self?.runTransfer(
                callID: call.callID,
                target: number,
                replacing: replacing,
                continuation: continuation
            )
        }
        return stream
    }

    private func runTransfer(
        callID: String,
        target: String,
        replacing: SIPDialogIdentifier?,
        continuation: AsyncStream<SIPTransferEvent>.Continuation
    ) async {
        defer {
            // После 202 флаг останется до NOTIFY; при ранней ошибке подписка
            // уже снята `finishTransfer`, и здесь его можно отпустить.
            if transferSubscriptions[callID] == nil {
                setTransferring(false, callID: callID)
            }
        }

        // REFER, как INVITE и BYE, chan_sip может сначала вызвать на
        // авторизацию. Повторяем один раз со свежим challenge.
        for attempt in 0..<2 {
            let local: SIPEndpoint
            do {
                local = try await transactions.waitUntilReady()
            } catch {
                finishTransfer(
                    callID: callID,
                    event: .failed(status: 0, reason: SIPTransferError.transportFailed(Self.describe(error)).description)
                )
                return
            }

            guard var call = calls[callID], let dialog = call.dialog else {
                finishTransfer(
                    callID: callID,
                    event: .failed(status: 0, reason: SIPTransferError.noActiveCall.description)
                )
                return
            }

            let (updated, sequence) = dialog.nextSequence()
            call.dialog = updated
            calls[callID] = call

            var via = SIPVia(transport: account.transport, host: local.host, port: local.port)
            via.branch = SIPToken.branch()
            via.requestRport()

            var request = updated.makeRequest(
                .refer,
                sequence: sequence,
                via: via,
                contact: localContact(local),
                userAgent: userAgentName
            )
            request.headers.append(SIPHeaderName.referTo, referTo(target: target, replacing: replacing))
            request.headers.append(SIPHeaderName.referredBy, NameAddress(uri: account.addressOfRecord).description)
            request.headers.append(SIPHeaderName.event, "refer")
            request.headers.append(SIPHeaderName.allow, Self.allowedMethods)

            if let cached = cachedChallenge,
               let value = try? authorization(for: .refer, uri: request.uri, challenge: cached) {
                request.headers.append(cached.responseHeader, value)
            }

            log(
                .info,
                replacing == nil
                    ? "-> REFER \(target)"
                    : "-> REFER \(target) с Replaces"
            )

            do {
                let response = try await transactions.send(request)
                if response.isAuthenticationRequired,
                   attempt == 0,
                   let offered = response.authenticationChallenges.first {
                    cachedChallenge = offered
                    nonceCount = 0
                    continue
                }

                guard response.isSuccess else {
                    finishTransfer(
                        callID: callID,
                        event: .failed(
                            status: response.statusCode,
                            reason: SIPTransferError.rejected(
                                status: response.statusCode,
                                reason: response.reasonPhrase
                            ).description
                        )
                    )
                    return
                }

                // На быстром сервере финальный NOTIFY теоретически может
                // обогнать 202 в транспортном потоке. Тогда подписка уже
                // закрыта, и заново заводить ей таймер нельзя.
                guard transferSubscriptions[callID] != nil else { return }
                continuation.yield(.accepted)
                transferTimeoutTasks[callID]?.cancel()
                let timeout = transferResultTimeout
                transferTimeoutTasks[callID] = Task { [weak self] in
                    do { try await Task.sleep(timeout) } catch { return }
                    await self?.expireTransfer(callID: callID)
                }
                log(.info, "<- \(response.statusCode) \(response.reasonPhrase) на REFER")
                return
            } catch let error as SIPTransactionLayer.TransactionError {
                let transferError: SIPTransferError = switch error {
                case .timeout: .timeout
                case .transportFailed(let reason): .transportFailed(reason)
                case .cancelled: .transportFailed(NSLocalizedString("соединение закрыто", bundle: .module, comment: "причина, которую видит оператор"))
                case .notReady: .transportFailed(NSLocalizedString("транспорт не готов", bundle: .module, comment: "причина, которую видит оператор"))
                case .unknownTransaction: .transportFailed(NSLocalizedString("транзакция потеряна", bundle: .module, comment: "причина, которую видит оператор"))
                }
                finishTransfer(
                    callID: callID,
                    event: .failed(status: 0, reason: transferError.description)
                )
                return
            } catch {
                finishTransfer(
                    callID: callID,
                    event: .failed(status: 0, reason: Self.describe(error))
                )
                return
            }
        }

        finishTransfer(
            callID: callID,
            event: .failed(
                status: 401,
                reason: SIPTransferError.rejected(
                    status: 401,
                    reason: NSLocalizedString("сервер не принял авторизацию", bundle: .module, comment: "причина, которую видит оператор")
                ).description
            )
        )
    }

    private func referTo(target: String, replacing: SIPDialogIdentifier?) -> String {
        // Номер — user-часть SIP URI, не готовая строка заголовка. Кодируем
        // разделители (`#`, `?`, `@`, `%`) и тем самым одновременно сохраняем
        // их смысл и исключаем подстановку второго заголовка.
        let allowed = CharacterSet.alphanumerics.union(
            CharacterSet(charactersIn: "-_.!~*'()+")
        )
        let encodedTarget = target.addingPercentEncoding(withAllowedCharacters: allowed) ?? target
        var value = "sip:\(encodedTarget)@\(account.domain)"
        if let replacing {
            value += "?Replaces=\(replacing.percentEncodedHeaderValue)"
        }
        return "<\(value)>"
    }

    private func setTransferring(_ value: Bool, callID: String) {
        guard var call = calls[callID] else { return }
        call.isTransferring = value
        calls[callID] = call
    }

    private func finishTransfer(callID: String, event: SIPTransferEvent) {
        transferTimeoutTasks.removeValue(forKey: callID)?.cancel()
        guard let continuation = transferSubscriptions.removeValue(forKey: callID) else { return }
        continuation.yield(event)
        continuation.finish()
        setTransferring(false, callID: callID)
    }

    private func expireTransfer(callID: String) {
        finishTransfer(
            callID: callID,
            event: .failed(status: 408, reason: NSLocalizedString("сервер не сообщил результат перевода", bundle: .module, comment: "причина, которую видит оператор"))
        )
    }

    /// Завершает звонок со своей стороны.
    ///
    /// Без Call-ID кладёт трубку на всех линиях сразу. Это не удобство, а
    /// требование выхода: `stop()` обязан закрыть каждый диалог, пока транспорт
    /// ещё жив, иначе сервер продолжит держать разговоры, о которых мы уже
    /// забыли.
    public func hangUp(callID: String? = nil) async {
        guard let callID else {
            for line in lineOrder { await hangUp(callID: line) }
            return
        }
        guard var call = calls[callID] else { return }

        // Входящий, на который мы ещё не ответили, завершается отказом, а не
        // CANCEL: CANCEL отменяет СВОЙ запрос, а этот запрос не наш.
        if call.role == .callee, call.dialog == nil {
            await rejectIncomingCall(callID: callID, status: 486)
            return
        }

        if let dialog = call.dialog {
            emitCallState(.ending, of: callID)
            let (updated, sequence) = dialog.nextSequence()
            call.dialog = updated
            calls[callID] = call

            if let local = try? await transactions.waitUntilReady() {
                await sendBye(dialog: updated, sequence: sequence, local: local)
            }
            finishCall(callID: callID, with: .ended(reason: NSLocalizedString("завершён", bundle: .module, comment: "причина, которую видит оператор")), continuation: call.continuation)
        } else {
            // Диалога ещё нет: собеседник не ответил, значит отменяем INVITE.
            emitCallState(.ending, of: callID)
            _ = try? await transactions.cancelInvite(branch: call.branch)
            log(.info, "-> CANCEL")
            finishCall(callID: callID, with: .ended(reason: NSLocalizedString("отменён", bundle: .module, comment: "причина, которую видит оператор")), continuation: call.continuation)
        }
    }

    private func sendBye(dialog: SIPDialog, sequence: Int, local: SIPEndpoint) async {
        var via = SIPVia(transport: account.transport, host: local.host, port: local.port)
        via.branch = SIPToken.branch()
        via.requestRport()

        var bye = dialog.makeRequest(.bye, sequence: sequence, via: via, userAgent: userAgentName)
        if let cached = cachedChallenge, let value = try? authorization(for: .bye, uri: bye.uri, challenge: cached) {
            bye.headers.append(cached.responseHeader, value)
        }

        let response = try? await transactions.send(bye)
        log(.debug, "-> BYE, ответ \(response.map { String($0.statusCode) } ?? "нет")")

        // chan_sip может потребовать авторизацию и на BYE. Один повтор со
        // свежим вызовом: без него диалог на сервере остаётся висеть.
        if let response, response.isAuthenticationRequired,
           let offered = response.authenticationChallenges.first {
            cachedChallenge = offered
            nonceCount = 0

            var retryVia = via
            retryVia.branch = SIPToken.branch()
            var retry = dialog.makeRequest(.bye, sequence: sequence + 1, via: retryVia, userAgent: userAgentName)
            if let value = try? authorization(for: .bye, uri: retry.uri, challenge: offered) {
                retry.headers.append(offered.responseHeader, value)
            }
            _ = try? await transactions.send(retry)
        }
    }

    private func makeInvite(
        to target: String,
        callID: String,
        localTag: String,
        sequence: Int,
        offer: Data,
        contentType: String,
        local: SIPEndpoint,
        minimumExpires: Int? = nil
    ) -> SIPRequest {
        let targetURI = SIPURI(user: target, host: account.domain)
        var request = SIPRequest(method: .invite, uri: targetURI, body: offer)

        var via = SIPVia(transport: account.transport, host: local.host, port: local.port)
        via.branch = SIPToken.branch()
        via.requestRport()
        request.headers.append(SIPHeaderName.via, via.description)
        request.headers.append(SIPHeaderName.maxForwards, "70")

        var from = NameAddress(
            displayName: account.effectiveDisplayName,
            uri: account.addressOfRecord
        )
        from.tag = localTag
        request.headers.append(SIPHeaderName.from, from.description)
        request.headers.append(SIPHeaderName.to, NameAddress(uri: targetURI).description)
        request.headers.append(SIPHeaderName.callID, callID)
        request.headers.append(SIPHeaderName.cseq, "\(sequence) \(SIPMethod.invite.rawValue)")
        request.headers.append(SIPHeaderName.contact, localContact(local).description)
        request.headers.append(SIPHeaderName.allow, Self.allowedMethods)
        request.headers.append(SIPHeaderName.supported, Self.supportedOptionTags)
        request.headers.append(SIPHeaderName.userAgent, userAgentName)
        request.headers.append(SIPHeaderName.contentType, contentType)
        appendSessionTimerOffer(to: &request, minimumExpires: minimumExpires)

        if let cached = cachedChallenge,
           let value = try? authorization(for: .invite, uri: targetURI, challenge: cached) {
            request.headers.append(cached.responseHeader, value)
        }

        return request
    }

    /// Дописывает предложение таймера сессии в исходящий INVITE.
    ///
    /// `minimumExpires` отличается от значения политики после ответа 422: сервер
    /// сообщает в нём свой порог, и повторять запрос с прежним, заведомо
    /// отклонённым значением бессмысленно.
    private func appendSessionTimerOffer(to request: inout SIPRequest, minimumExpires: Int?) {
        guard sessionTimerPolicy.isEnabled else { return }

        let floor = max(minimumExpires ?? sessionTimerPolicy.minimumExpires, 1)
        let expires = max(sessionTimerPolicy.expires, floor)

        // Роль указываем сразу: без параметра выбор остаётся за сервером, а нам
        // нужен предсказуемый — обновляет он.
        let offer = SIPSessionTimer(
            expires: expires,
            refresher: SIPSessionTimerPolicy.preferredPeerRefresher
        )
        request.headers.append(SIPSessionTimerHeader.sessionExpires, offer.headerValue)
        request.headers.append(SIPSessionTimerHeader.minSE, String(floor))
    }

    private func localContact(_ local: SIPEndpoint) -> NameAddress {
        let endpoint = contactEndpoint ?? local
        var uri = SIPURI(user: account.username, host: endpoint.host, port: endpoint.port)
        if account.transport != .udp {
            uri[parameter: "transport"] = account.transport.rawValue
        }
        return NameAddress(uri: uri)
    }

    private func authorization(
        for method: SIPMethod,
        uri: SIPURI,
        challenge: (challenge: DigestChallenge, responseHeader: String)
    ) throws -> String {
        nonceCount += 1
        return try DigestAuthentication.authorizationValue(
            credentials: DigestAuthentication.Credentials(
                username: account.effectiveAuthUsername,
                password: credentials.password
            ),
            challenge: challenge.challenge,
            method: method,
            digestURI: uri.description,
            nonceCount: nonceCount
        )
    }

    /// Заводит предел гудков. Повторный вызов ничего не меняет.
    ///
    /// Именно здесь, а не в слое транзакций: там знают про запрос и ответы, а
    /// «сколько уместно ждать человека у телефона» — вопрос звонка, и ответ на
    /// него один на все три линии. Взводится на первом 1xx, потому что до него
    /// звонок закрывает таймер B, и два предела подряд означали бы два разных
    /// ответа на «почему сняло».
    private func armRingingLimit(callID: String) {
        guard var call = calls[callID], call.ringingTimeoutTask == nil else { return }

        let limit = ringingLimit
        // catch с возвратом, а не `try?`: отменённая задача обязана замолчать,
        // иначе снятие линии само же и объявит её просроченной.
        call.ringingTimeoutTask = Task { [weak self] in
            do { try await Task.sleep(limit) } catch { return }
            await self?.expireRinging(callID: callID)
        }
        calls[callID] = call
    }

    /// Гудки идут дольше отпущенного — снимаем звонок.
    ///
    /// CANCEL уходит обязательно и раньше, чем закрывается линия у нас: молча
    /// забыть про INVITE значит оставить его звонить у вызываемого, а на
    /// сервере — висеть до его собственного таймаута.
    private func expireRinging(callID: String) async {
        // Диалог означает, что 200 OK всё-таки пришёл, пока мы просыпались:
        // отменять уже нечего, и это разговор, а не гудки.
        guard let call = calls[callID], call.role == .caller, call.dialog == nil else { return }

        log(.warning, "гудки без ответа дольше \(ringingLimit) — снимаем звонок")
        _ = try? await transactions.cancelInvite(branch: call.branch)

        finishCall(
            callID: callID,
            with: .failed(
                status: 408,
                reason: NSLocalizedString(
                    "никто не ответил",
                    bundle: .module,
                    comment: "причина, которую видит оператор"
                )
            ),
            continuation: call.continuation
        )
    }

    /// Раннее медиа из предварительного ответа, если в нём есть SDP.
    ///
    /// Повтор того же тела не пересылается: 180 и 183 станция шлёт по
    /// нескольку раз, и каждый повтор перезапускал бы звук посреди гудка.
    /// Предел смен раннего медиа за звонок. Живая станция меняет SDP в 1xx
    /// раз-другой; десятки смен — это уже поток, а не гудок.
    static let maximumEarlyMediaUpdates = 16

    private func emitEarlyMedia(from response: SIPResponse, of callID: String) {
        guard !response.body.isEmpty,
              response.contentType.map({ $0.lowercased().hasPrefix("application/sdp") }) ?? true,
              var call = calls[callID],
              call.earlyMediaBody != response.body
        else { return }
        guard call.earlyMediaUpdates < Self.maximumEarlyMediaUpdates else {
            if call.earlyMediaUpdates == Self.maximumEarlyMediaUpdates {
                log(.warning, "раннее медиа меняется слишком часто, дальнейшие 1xx с SDP не применяются")
                call.earlyMediaUpdates += 1
                calls[callID] = call
            }
            return
        }
        call.earlyMediaUpdates += 1
        call.earlyMediaBody = response.body
        calls[callID] = call
        call.continuation.yield(.earlyMedia(body: response.body, contentType: response.contentType))
    }

    private func emitCallState(_ newState: SIPCallState, of callID: String) {
        guard var call = calls[callID], call.state != newState else { return }
        call.state = newState
        calls[callID] = call
        call.continuation.yield(.state(newState))
    }

    private func finishCall(
        callID: String,
        with event: SIPCallEvent,
        continuation: AsyncStream<SIPCallEvent>.Continuation
    ) {
        // Серверную транзакцию снимаем вместе со звонком: ждать ACK на ответ
        // по завершённому вызову незачем, а её таймеры пережили бы сам звонок.
        if calls[callID]?.role == .callee {
            Task { await transactions.forgetServerInvite(callID: callID) }
        }
        if let transfer = transferSubscriptions.removeValue(forKey: callID) {
            transferTimeoutTasks.removeValue(forKey: callID)?.cancel()
            transfer.yield(.failed(status: 0, reason: NSLocalizedString("разговор завершился во время перевода", bundle: .module, comment: "причина, которую видит оператор")))
            transfer.finish()
        }
        removeCall(callID)

        let reason = switch event {
        case .failed(_, let text): text
        case .ended(let text): text
        default: NSLocalizedString("завершён", bundle: .module, comment: "причина, которую видит оператор")
        }

        continuation.yield(.state(.ended(reason: reason)))
        continuation.yield(event)
        continuation.finish()
    }

    // MARK: - Входящий звонок

    /// Принимает входящий INVITE и поднимает шум наверх.
    ///
    /// Быстрый порядок ответов важен: 100 гасит ретрансмиссии INVITE (на UDP
    /// они начинаются через полсекунды), 180 включает гудки у звонящего. Всё,
    /// что дольше, — уже решение оператора, и торопить его нечем.
    private func handle(invite request: SIPRequest) async {
        // Повторный INVITE внутри установленного диалога — это удержание или
        // смена медиа. Искать надо по всем линиям: пересогласовать сервер может
        // ту, которая стоит на удержании, а не ту, где идёт разговор.
        if let call = matchingCall(for: request) {
            await handle(reinvite: request, call: call)
            return
        }

        // Тот же Call-ID без To-tag — копия INVITE уже идущего к нам вызова, а
        // не второй вызов. «Занято» на неё ушло бы в ту же транзакцию и
        // сняло бы наш собственный вызов на станции (26 ноября 2026).
        if request.to?.tag == nil, let callID = request.callID, calls[callID] != nil {
            log(.debug, "<- копия INVITE уже идущего вызова — без ответа, ответит транзакция")
            return
        }

        // To-tag означает запрос внутри уже существующего диалога. Если тройка
        // идентификаторов не совпала ни с одной линией, это не новый звонок и
        // не «занято», а неизвестный диалог.
        if request.to?.tag != nil {
            var missing = SIPResponse(
                statusCode: 481,
                headers: responseHeaders(for: request)
            )
            missing.headers.append(SIPHeaderName.userAgent, userAgentName)
            try? await transactions.respondToInvite(to: request, with: missing)
            log(.warning, "<- повторный INVITE с чужими тегами, ответили 481")
            return
        }

        if let callID = request.callID, let status = screenIncoming?(request.from?.uri.user ?? "", request.from?.displayName, Self.requestsAutoAnswer(request)),
           status == 480 || status == 486 {
            let rejection = SIPResponse(statusCode: status, headers: responseHeaders(for: request, localTag: SIPToken.tag()))
            try? await transactions.respondToInvite(to: request, with: rejection)
            events.yield(.screened(callID: callID, number: request.from?.uri.user ?? "", name: request.from?.displayName, status: status), lane: .priority)
            return
        }

        // Свободные линии заводит только оператор — консультацией или третьим
        // участником конференции. Входящий вызов занятому оператору по-прежнему
        // получает «занято»: у раздачи лидов иначе нет повода отдать вызов
        // следующему агенту, а оператор с чужим лидом в ухе разговаривает с
        // текущим клиентом.
        guard calls.isEmpty else {
            var busy = SIPResponse(statusCode: 486, headers: responseHeaders(for: request))
            busy.headers.append(SIPHeaderName.userAgent, userAgentName)
            try? await transactions.respondToInvite(to: request, with: busy)
            log(.info, "<- INVITE, ответили 486: линия занята")
            return
        }

        guard let callID = request.callID, let branch = request.topVia?.branch else {
            var badRequest = SIPResponse(statusCode: 400, headers: responseHeaders(for: request))
            badRequest.headers.append(SIPHeaderName.userAgent, userAgentName)
            try? await transactions.respondToInvite(to: request, with: badRequest)
            return
        }

        // Без Contact диалог не собрать — значит и отвечать не на что: BYE
        // отправлять будет некуда. Отказ здесь честнее, чем разговор,
        // который невозможно завершить.
        guard request.contacts.first != nil else {
            var badRequest = SIPResponse(
                statusCode: 400,
                reasonPhrase: "Missing Contact",
                headers: responseHeaders(for: request)
            )
            badRequest.headers.append(SIPHeaderName.userAgent, userAgentName)
            try? await transactions.respondToInvite(to: request, with: badRequest)
            log(.warning, "<- INVITE без Contact, отклонён")
            return
        }

        let callTag = SIPToken.tag()
        let (stream, continuation) = AsyncStream<SIPCallEvent>.makeStream(bufferingPolicy: .unbounded)
        let from = request.from

        add(ActiveCall(
            role: .callee,
            callID: callID,
            peer: from?.uri.user ?? "",
            localTag: callTag,
            branch: branch,
            inviteSequence: request.cseq?.number ?? 1,
            continuation: continuation,
            dialog: nil,
            state: .incoming,
            inviteRequest: request
        ))

        let trying = SIPResponse(statusCode: 100, headers: responseHeaders(for: request, localTag: callTag))
        try? await transactions.respondToInvite(to: request, with: trying)

        var ringing = SIPResponse(statusCode: 180, headers: responseHeaders(for: request, localTag: callTag))
        ringing.headers.append(SIPHeaderName.allow, Self.allowedMethods)
        ringing.headers.append(SIPHeaderName.supported, Self.supportedOptionTags)
        ringing.headers.append(SIPHeaderName.userAgent, userAgentName)
        try? await transactions.respondToInvite(to: request, with: ringing)

        let call = SIPIncomingCall(
            callID: callID,
            callerNumber: from?.uri.user ?? "",
            callerName: from?.displayName,
            requestsAutoAnswer: Self.requestsAutoAnswer(request),
            asksForAutoAnswer: Self.asksForAutoAnswer(request.headers),
            calledNumber: request.to?.uri.user ?? account.username,
            offer: request.body,
            offerContentType: request.contentType,
            events: stream
        )

        log(.info, "<- INVITE от \(call.displayNumber), ответили 180")
        continuation.yield(.state(.incoming))
        events.yield(.incomingCall(call), lane: .priority)
    }

    /// Просит ли сервер снять трубку сам.
    ///
    /// Заголовок нестандартный и пишется у разных АТС по-разному, поэтому
    /// сравнение нечувствительно к регистру с обеих сторон: имя приводит к
    /// каноническому виду `SIPHeaders`, значение — мы здесь. `TRUE`, `true` и
    /// `True` — одно и то же слово.
    ///
    /// Всё, кроме утвердительного значения, считается отсутствием просьбы:
    /// `X-Autoanswer: FALSE` — это явное «не надо», и толковать его как признак
    /// раздачи было бы прямо наоборот смыслу.
    private static func requestsAutoAnswer(_ request: SIPRequest) -> Bool {
        guard let value = request.headers.first("X-Autoanswer") else { return false }
        let normalized = value.trimmingCharacters(in: .whitespaces).lowercased()
        return normalized == "true" || normalized == "yes" || normalized == "1"
    }

    /// Просит ли вызов автоподъём любым из известных способов.
    ///
    /// Разные АТС и телефоны пишут это по-разному; MicroSIP понимает
    /// `Call-Info: …;answer-after=N` и `Alert-Info` с `Auto Answer`, мы —
    /// это и вдобавок `X-Autoanswer`/`X-Auto-Answer`, `intercom` в
    /// `Alert-Info`/`Call-Info` и `Answer-Mode`/`Priv-Answer-Mode: Auto`
    /// из RFC 5373. Задержка из `answer-after` не учитывается: автоподъём у
    /// нас без задержки.
    public static func asksForAutoAnswer(_ headers: SIPHeaders) -> Bool {
        func truthy(_ value: String) -> Bool {
            let normalized = value.trimmingCharacters(in: .whitespaces).lowercased()
            return normalized == "true" || normalized == "yes" || normalized == "1"
        }
        for name in ["X-Autoanswer", "X-Auto-Answer"] {
            if headers.values(name).contains(where: truthy) { return true }
        }
        for name in ["Answer-Mode", "Priv-Answer-Mode"] {
            if headers.values(name).contains(where: {
                $0.split(separator: ";").first?.trimmingCharacters(in: .whitespaces).lowercased() == "auto"
            }) { return true }
        }
        let markers = ["answer-after", "auto answer", "auto-answer", "autoanswer", "intercom"]
        for name in ["Call-Info", "Alert-Info"] {
            for value in headers.values(name) {
                let lowered = value.lowercased()
                if markers.contains(where: lowered.contains) { return true }
            }
        }
        return false
    }

    /// Отвечает на чужой повторный INVITE.
    ///
    /// Это удержание с той стороны, снятие с удержания, смена кодека или
    /// переброс медиа на другой адрес. Отвечать прежним SDP, как делалось до
    /// M4, нельзя: на серверном удержании мы продолжали бы отправлять голос
    /// оператора в линию, где его слушает музыка ожидания.
    private func handle(reinvite request: SIPRequest, call: ActiveCall) async {
        // 100 сразу: разбор предложения и пересборка медиа занимают время, а
        // ретрансмиссии INVITE на UDP начинаются через полсекунды.
        let trying = SIPResponse(statusCode: 100, headers: responseHeaders(for: request, localTag: call.localTag))
        try? await transactions.respondToInvite(to: request, with: trying)

        // Встречное предложение. Ждать «своей очереди» здесь нельзя: пока мы
        // ждём, наш собственный INVITE ждёт ответа от собеседника — и это
        // взаимная блокировка, ради разрыва которой 491 и придуман.
        guard !call.isRenegotiating else {
            var pending = SIPResponse(
                statusCode: 491,
                headers: responseHeaders(for: request, localTag: call.localTag)
            )
            pending.headers.append(SIPHeaderName.userAgent, userAgentName)
            try? await transactions.respondToInvite(to: request, with: pending)
            log(.info, "<- повторный INVITE встретился с нашим, ответили 491")
            return
        }

        // Обновление цели: собеседник мог сменить Contact.
        if let contact = request.contacts.first?.uri,
           var current = calls[call.callID], var dialog = current.dialog {
            dialog.remoteTarget = contact
            current.dialog = dialog
            calls[call.callID] = current
        }

        let answer: Data?
        if request.body.isEmpty {
            // INVITE без тела означает «объяви заново, чем располагаешь».
            // Ответ на него — наше прежнее описание, и это не заглушка.
            answer = call.localSDP
            log(.debug, "<- повторный INVITE без предложения, отвечаем прежним описанием")
        } else if let renegotiator = mediaRenegotiator {
            // Линия называется явно: у оператора их до трёх, и ответить
            // описанием активной на предложение по удержанной значит переехать
            // звуком не туда.
            answer = await renegotiator(call.callID, request.body)
        } else {
            // Пересогласователь не задан — значит медиа никто не держит. Так
            // бывает только в тестах сигнализации; в приложении и в sipcheck он
            // есть всегда, и умолчание тут сказано вслух, а не спрятано.
            answer = call.localSDP
            log(.warning, "<- повторный INVITE подтверждён прежним SDP: пересогласователь не задан")
        }

        // Пока пересогласователь работал, звонок мог завершиться.
        guard let current = calls[call.callID], matchesDialog(request, call: current) else {
            log(.debug, "пересогласование закончилось позже звонка")
            return
        }

        guard let answer else {
            var unacceptable = SIPResponse(
                statusCode: 488,
                headers: responseHeaders(for: request, localTag: current.localTag)
            )
            unacceptable.headers.append(SIPHeaderName.userAgent, userAgentName)
            try? await transactions.respondToInvite(to: request, with: unacceptable)
            log(.warning, "<- повторный INVITE отклонён 488: предложение не подходит")
            return
        }

        var response = SIPResponse(
            statusCode: 200,
            headers: responseHeaders(for: request, localTag: current.localTag),
            body: answer
        )
        response.headers.append(SIPHeaderName.contentType, "application/sdp")
        response.headers.append(SIPHeaderName.allow, Self.allowedMethods)
        response.headers.append(SIPHeaderName.supported, Self.supportedOptionTags)
        response.headers.append(SIPHeaderName.userAgent, userAgentName)

        // Подтверждаем прежнюю договорённость, а не пересматриваем её: роль
        // обновляющего закреплена за стороной на весь диалог (RFC 4028 §7.4), и
        // менять её посреди разговора значит развести стороны в разные стороны.
        if let timer = current.sessionTimer {
            response.headers.append(SIPSessionTimerHeader.sessionExpires, timer.headerValue)
        }

        var updated = current
        updated.localSDP = answer
        calls[updated.callID] = updated

        try? await transactions.respondToInvite(to: request, with: response)

        // Чужой повторный INVITE обновил сессию — отсчёт начинается заново.
        // Делаем это после ответа: до него обновление ещё не состоялось.
        restartSessionTimer(callID: current.callID)

        log(.info, "<- повторный INVITE пересогласован")
    }

    /// Отвечает на входящий звонок: 200 OK с нашим SDP.
    ///
    /// Медиа надо поднимать сразу после возврата, не дожидаясь ACK: Asterisk
    /// начинает слать RTP по 200 OK, и первые полсекунды разговора иначе
    /// уходят в никуда.
    @discardableResult
    public func answerIncomingCall(
        callID requested: String? = nil,
        answer: Data,
        contentType: String = "application/sdp"
    ) async -> Bool {
        guard var call = requested.map({ calls[$0] }) ?? incomingCall,
              call.role == .callee,
              call.state == .incoming,
              let invite = call.inviteRequest
        else { return false }

        guard let dialog = SIPDialog(responderRequest: invite, localTag: call.localTag) else {
            log(.error, "во входящем INVITE нет Contact — диалог собрать невозможно")
            await rejectIncomingCall(callID: call.callID, status: 400)
            return false
        }

        var response = SIPResponse(
            statusCode: 200,
            headers: responseHeaders(for: invite, localTag: call.localTag),
            body: answer
        )
        response.headers.append(SIPHeaderName.contentType, contentType)
        response.headers.append(SIPHeaderName.allow, Self.allowedMethods)
        response.headers.append(SIPHeaderName.supported, Self.supportedOptionTags)
        response.headers.append(SIPHeaderName.userAgent, userAgentName)

        // Про таймер сессии отвечаем только тому, кто о нём заговорил: наш
        // `Session-Expires` в ответ на INVITE без него звонящий вправе не
        // понять, а следить за сроком в одиночку — способ положить трубку
        // самому себе.
        let negotiated = sessionTimerPolicy.negotiated(forIncoming: invite.headers)
        if let negotiated {
            response.headers.append(SIPSessionTimerHeader.sessionExpires, negotiated.headerValue)
            // Require, а не Supported: сторона, назначенная обновлять, обязана
            // понимать RFC 4028, иначе договорённость односторонняя.
            response.headers.append(SIPHeaderName.requireHeader, SIPSessionTimerHeader.optionTag)
        }

        call.dialog = dialog
        call.state = .answered
        call.localSDP = answer
        calls[call.callID] = call

        do {
            try await transactions.respondToInvite(to: invite, with: response)
        } catch {
            log(.error, "не удалось отправить 200 OK: \(Self.describe(error))")
            finishCall(
                callID: call.callID,
                with: .failed(status: 0, reason: NSLocalizedString("ответ не ушёл", bundle: .module, comment: "причина, которую видит оператор")),
                continuation: call.continuation
            )
            return false
        }

        armSessionTimer(callID: call.callID, negotiated: negotiated)

        log(.info, "-> 200 OK, звонок принят")
        call.continuation.yield(.state(.answered))
        return true
    }

    /// Отклоняет входящий звонок.
    ///
    /// 486 «занято» по умолчанию, а не 603 «отклонён»: при раздаче лидов
    /// первое возвращает вызов в очередь следующему агенту, второе завершает
    /// его совсем.
    public func rejectIncomingCall(callID requested: String? = nil, status: Int = 486) async {
        guard let call = requested.map({ calls[$0] }) ?? incomingCall,
              call.role == .callee,
              call.state == .incoming,
              let invite = call.inviteRequest
        else { return }

        var response = SIPResponse(
            statusCode: status,
            headers: responseHeaders(for: invite, localTag: call.localTag)
        )
        response.headers.append(SIPHeaderName.userAgent, userAgentName)
        try? await transactions.respondToInvite(to: invite, with: response)

        log(.info, "-> \(status), звонок отклонён")
        finishCall(callID: call.callID, with: .ended(reason: NSLocalizedString("отклонён", bundle: .module, comment: "причина, которую видит оператор")), continuation: call.continuation)
    }

    /// Судьба нашего 200 OK на входящий звонок.
    private func handle(serverInvite event: SIPServerInviteEvent) async {
        switch event {
        case .acknowledged(let callID):
            guard calls[callID] != nil else { return }
            log(.debug, "<- ACK, разговор подтверждён")

        case .notAcknowledged(let callID):
            guard let call = calls[callID], call.dialog != nil else { return }
            // Диалог создан нашим 200, но подтверждения нет. RFC 3261 §13.3.1.4
            // требует закрыть его через BYE: иначе на нашей стороне разговор,
            // о котором собеседник не знает, а оператор говорит в пустоту.
            log(.warning, "ACK не пришёл за 32 с — закрываем звонок")
            await hangUp(callID: call.callID)

        case .rejected(let callID):
            // Обычно вызов к этому времени уже снят тем же отказом. Если он всё
            // ещё звонит — отказ ушёл мимо звонка, и станция вызов уже отдала:
            // ответ оператора ушёл бы в пустоту.
            guard let call = calls[callID], call.role == .callee, call.dialog == nil else { return }
            log(.warning, "станция закрыла вызов отказом, а он ещё звонил — снимаем")
            finishCall(callID: callID,
                       with: .ended(reason: NSLocalizedString("вызов ушёл другому", bundle: .module, comment: "причина, которую видит оператор")),
                       continuation: call.continuation)
        }
    }

    // MARK: - Входящие запросы

    private func handle(inbound request: SIPRequest) async {
        switch request.method {
        case .options:
            // Дошедший до нас опрос — единственное доказательство обратной
            // дороги, какое у клиента есть. Свои пакеты доходят всегда: они эту
            // дорогу и открывают.
            qualifyWatch.noteQualify(at: .now)

            // Ответ на OPTIONS — это то, что держит пир в состоянии OK.
            var response = SIPResponse(statusCode: 200, headers: responseHeaders(for: request))
            response.headers.append(SIPHeaderName.allow, Self.allowedMethods)
            response.headers.append(SIPHeaderName.supported, Self.supportedOptionTags)
            response.headers.append(SIPHeaderName.userAgent, userAgentName)
            try? await transactions.respond(to: request, with: response)
            log(.debug, "<- OPTIONS, ответили 200")

        case .bye:
            guard let call = matchingCall(for: request) else {
                let missing = SIPResponse(
                    statusCode: 481,
                    headers: responseHeaders(for: request)
                )
                try? await transactions.respond(to: request, with: missing)
                log(.warning, "<- BYE вне активного диалога, ответили 481")
                return
            }

            // Собеседник положил трубку. Ответить обязаны, иначе Asterisk будет
            // повторять BYE и держать диалог открытым.
            let response = SIPResponse(statusCode: 200, headers: responseHeaders(for: request))
            try? await transactions.respond(to: request, with: response)
            log(.info, "<- BYE, собеседник завершил звонок")
            finishCall(
                callID: call.callID,
                with: .ended(reason: NSLocalizedString("собеседник завершил звонок", bundle: .module, comment: "причина, которую видит оператор")),
                continuation: call.continuation
            )

        case .ack:
            // ACK ответа не требует по определению: это подтверждение, а не
            // запрос. Отвечать на него 405 было бы протокольной ошибкой.
            break

        case .invite:
            await handle(invite: request)

        case .cancel:
            // CANCEL отменяет ещё не отвеченный INVITE. Отвечать надо дважды:
            // 200 на сам CANCEL и 487 на отменённый INVITE — иначе Asterisk
            // считает вызов живым и держит канал до таймаута.
            let response = SIPResponse(statusCode: 200, headers: responseHeaders(for: request))
            try? await transactions.respond(to: request, with: response)

            guard let callID = request.callID,
                  let call = calls[callID],
                  call.role == .callee,
                  call.dialog == nil,
                  let invite = call.inviteRequest
            else {
                log(.debug, "<- CANCEL, отменять нечего")
                return
            }

            var terminated = SIPResponse(
                statusCode: 487,
                headers: responseHeaders(for: invite, localTag: call.localTag)
            )
            terminated.headers.append(SIPHeaderName.userAgent, userAgentName)
            try? await transactions.respondToInvite(to: invite, with: terminated)

            log(.info, "<- CANCEL, вызов отменён до ответа")
            finishCall(callID: callID, with: .ended(reason: NSLocalizedString("отменён вызывающим", bundle: .module, comment: "причина, которую видит оператор")), continuation: call.continuation)

        case .notify:
            // REFER создаёт неявную подписку. Результат нового INVITE сервер
            // сообщает телом message/sipfrag. Чужой диалог подтверждать нельзя:
            // такой NOTIFY не относится к созданной нами подписке.
            guard let call = matchingCall(for: request),
                  request.headers[SIPHeaderName.event]?
                .lowercased()
                .hasPrefix("refer") == true,
                transferSubscriptions[call.callID] != nil
            else {
                let missing = SIPResponse(
                    statusCode: 481,
                    headers: responseHeaders(for: request)
                )
                try? await transactions.respond(to: request, with: missing)
                log(.debug, "<- NOTIFY без активного REFER-диалога, ответили 481")
                return
            }

            let response = SIPResponse(statusCode: 200, headers: responseHeaders(for: request))
            try? await transactions.respond(to: request, with: response)

            let fragment = parseSIPFragmentStatus(request.body)
            let isTerminated = request.headers[SIPHeaderName.subscriptionState]?
                .lowercased()
                .hasPrefix("terminated") == true

            if let fragment, (200..<300).contains(fragment.status) {
                log(.info, "<- NOTIFY: перевод завершён")
                finishTransfer(callID: call.callID, event: .succeeded)
            } else if let fragment, fragment.status >= 300 {
                let reason = describeCallFailure(status: fragment.status, reason: fragment.reason)
                log(.warning, "<- NOTIFY: перевод не состоялся, \(fragment.status) \(fragment.reason)")
                finishTransfer(
                    callID: call.callID,
                    event: .failed(status: fragment.status, reason: reason)
                )
            } else if isTerminated {
                // Подписка закрыта, а судьба созданного INVITE не названа: тела
                // нет вовсе либо в нём остался промежуточный код. Ждать после
                // этого нечего — NOTIFY больше не придёт, и без явного отказа
                // оператор просидел бы минуту до таймаута с заблокированной
                // кнопкой перевода.
                log(.warning, "<- NOTIFY: подписка закрыта без результата перевода")
                finishTransfer(
                    callID: call.callID,
                    event: .failed(status: 500, reason: NSLocalizedString("сервер завершил перевод без результата", bundle: .module, comment: "причина, которую видит оператор"))
                )
            }

        case .refer:
            // В M5 перевод инициирует оператор. Управлять нашим разговором
            // удалённой стороне не разрешаем: это отдельная политика, а не
            // обязательная часть поддержки исходящего REFER.
            var response = SIPResponse(statusCode: 501, headers: responseHeaders(for: request))
            response.headers.append(SIPHeaderName.allow, Self.allowedMethods)
            try? await transactions.respond(to: request, with: response)
            events.yield(.unsupportedRequest(method: request.method), lane: .regular)

        default:
            var response = SIPResponse(statusCode: 405, headers: responseHeaders(for: request))
            response.headers.append(SIPHeaderName.allow, Self.allowedMethods)
            try? await transactions.respond(to: request, with: response)
            events.yield(.unsupportedRequest(method: request.method), lane: .regular)
        }
    }

    /// Проверяет полную тройку идентификаторов диалога.
    ///
    /// В запросе с удалённой стороны наш тег находится в To, удалённый — во
    /// From. Один Call-ID недостаточен для BYE, re-INVITE и REFER-NOTIFY.
    /// Находит линию, которой принадлежит входящий запрос.
    ///
    /// Ищется по всей тройке идентификаторов, а не по одному Call-ID: у линий
    /// он разный, но полагаться на это нельзя — сервер вправе прислать в чужом
    /// Call-ID что угодно, а перепутанная линия означает завершённый не тот
    /// разговор.
    private func matchingCall(for request: SIPRequest) -> ActiveCall? {
        guard let callID = request.callID, let call = calls[callID] else { return nil }
        return matchesDialog(request, call: call) ? call : nil
    }

    private func matchesDialog(_ request: SIPRequest, call: ActiveCall) -> Bool {
        guard let dialog = call.dialog, let callID = request.callID else {
            return false
        }
        return dialog.matches(
            callID: callID,
            localTag: request.to?.tag,
            remoteTag: request.from?.tag
        )
    }

    /// Заголовки ответа, скопированные из запроса по RFC 3261 §8.2.6.2.
    ///
    /// Тег по умолчанию — регистрационный: им подписаны ответы на OPTIONS, и
    /// он постоянен, пока агент жив. У звонка тег свой: диалог опознаётся по
    /// тройке Call-ID и двух тегов, и подписывать разные звонки одним тегом
    /// значит склеивать их при перезвоне с тем же Call-ID.
    private func responseHeaders(for request: SIPRequest, localTag: String? = nil) -> SIPHeaders {
        let tag = localTag ?? self.localTag
        var headers = SIPHeaders()

        // Весь стек Via в исходном порядке — по нему ответ находит дорогу обратно.
        for via in request.headers.values(SIPHeaderName.via) {
            headers.append(SIPHeaderName.via, via)
        }
        if let from = request.headers[SIPHeaderName.from] {
            headers.append(SIPHeaderName.from, from)
        }

        // В To добавляем свой тег, если его там не было.
        if var to = request.to {
            if to.tag == nil {
                to.tag = tag
            }
            headers.append(SIPHeaderName.to, to.description)
        }
        if let callID = request.headers[SIPHeaderName.callID] {
            headers.append(SIPHeaderName.callID, callID)
        }
        if let cseq = request.headers[SIPHeaderName.cseq] {
            headers.append(SIPHeaderName.cseq, cseq)
        }
        if let contact = contactEndpoint {
            var uri = SIPURI(user: account.username, host: contact.host, port: contact.port)
            if account.transport != .udp {
                uri[parameter: "transport"] = account.transport.rawValue
            }
            headers.append(SIPHeaderName.contact, NameAddress(uri: uri).description)
        }
        return headers
    }

    // MARK: - Служебное

    /// Список растёт по этапам, и в нём только то, что мы действительно
    /// обрабатываем. NOTIFY появился в M5 вместе с переводом. REFER здесь нет:
    /// мы умеем его отправлять, но входящий явно получает 501, потому что
    /// удалённое управление нашим разговором — отдельная политика.
    ///
    /// INFO в списке не появился и в M4: DTMF мы шлём по RFC 4733, внутри
    /// потока RTP, и отдельный метод SIP для этого не нужен. Заявить INFO
    /// значило бы разрешить серверу присылать нам DTMF тем путём, которого мы
    /// не обрабатываем.
    static let allowedMethods = "INVITE, ACK, CANCEL, BYE, OPTIONS, NOTIFY"

    /// Что мы умеем сверх ядра RFC 3261.
    ///
    /// `timer` здесь не украшение: `chan_sip` обновляет сессию повторным INVITE
    /// ровно потому, что UPDATE в нашем `Allow` нет. Появится UPDATE в списке
    /// разрешённых методов — Asterisk начнёт слать обновления им, и обработать
    /// их будет нечем. Эти две строки связаны, хотя стоят рядом случайно.
    static let supportedOptionTags = "replaces, \(SIPSessionTimerHeader.optionTag)"

    /// Когда обновлять регистрацию.
    ///
    /// Обновляемся заведомо раньше истечения: если ждать до последней секунды,
    /// любая потеря пакета оставит нас незарегистрированными, и входящие звонки
    /// пропадут до следующей попытки.
    static func refreshInterval(forGrantedExpires expires: Int) -> Int {
        guard expires > 0 else { return 30 }
        if expires <= 20 { return max(expires - 5, 5) }
        return max(expires - 30, expires / 2)
    }

    /// Задержка перед повтором: 5, 10, 20, 40, 80, 160, дальше 300.
    static func backoffDelay(forAttempt attempt: Int) -> Int {
        guard attempt > 0 else { return 5 }
        let exponent = min(attempt - 1, 6)
        return min(5 << exponent, 300)
    }

    private static func describe(_ error: Error) -> String {
        switch error {
        case let error as RegistrationError: error.description
        case let error as SIPTransactionLayer.TransactionError:
            switch error {
            case .timeout: NSLocalizedString("сервер не ответил", bundle: .module, comment: "почему регистрация не удалась")
            case .transportFailed(let reason):
                String(format: NSLocalizedString("сеть: %@", bundle: .module, comment: "почему регистрация не удалась"), reason)
            case .cancelled: NSLocalizedString("соединение закрыто", bundle: .module, comment: "почему регистрация не удалась")
            case .notReady: NSLocalizedString("транспорт не готов", bundle: .module, comment: "почему регистрация не удалась")
            case .unknownTransaction:
                NSLocalizedString("ответ не относится ни к одному запросу", bundle: .module, comment: "почему регистрация не удалась")
            }
        default: "\(error)"
        }
    }

    private func set(state newState: SIPRegistrationState) {
        guard state != newState else { return }
        state = newState
        events.yield(.registration(newState), lane: .priority)
    }

    private func log(_ level: SIPLogLevel, _ message: String) {
        events.yield(.log(level: level, message: message), lane: .regular)
    }

    public enum RegistrationError: Error, Sendable, Equatable, CustomStringConvertible {
        case rejected(status: Int, reason: String)
        case authenticationFailed
        case tooManyAttempts

        public var description: String {
            switch self {
            case .rejected(let status, let reason):
                switch status {
                case 403: NSLocalizedString("неверный логин или пароль (403)", bundle: .module, comment: "почему регистрация не удалась")
                case 404: NSLocalizedString("такого номера нет на сервере (404)", bundle: .module, comment: "почему регистрация не удалась")
                default:
                    String(
                        format: NSLocalizedString("сервер ответил %1$lld %2$@", bundle: .module, comment: "почему регистрация не удалась"),
                        status,
                        reason
                    )
                }
            case .authenticationFailed:
                NSLocalizedString("неверный логин или пароль", bundle: .module, comment: "почему регистрация не удалась")
            case .tooManyAttempts:
                NSLocalizedString("слишком много попыток подряд", bundle: .module, comment: "почему регистрация не удалась")
            }
        }
    }
}
