import Compat
import Foundation

// не переводится: внутренняя ошибка транзакции — журнал.

/// Слой транзакций: клиентские не-INVITE (RFC 3261 §17.1.2), клиентские INVITE
/// (§17.1.1) и приём входящих запросов.
///
/// Транзакция — это то, что отвечает за «дошло или нет». На UDP ответа можно не
/// дождаться просто потому, что пакет потерялся, и без ретрансмиссий регистрация
/// и звонки будут случайным образом отваливаться.
public actor SIPTransactionLayer {

    public enum TransactionError: Error, Sendable, Equatable {
        /// Истёк таймер F (не-INVITE) или B (INVITE): 64*T1, по умолчанию 32 с.
        case timeout
        case transportFailed(String)
        case cancelled
        case notReady
        case unknownTransaction
    }

    public struct Timers: Sendable, Hashable {
        /// Оценка RTT. Начальный интервал ретрансмиссий.
        public var t1: Interval = .milliseconds(500)
        /// Максимальный интервал ретрансмиссий.
        public var t2: Interval = .seconds(4)
        /// Максимальное время жизни сообщения в сети.
        public var t4: Interval = .seconds(5)

        /// Таймер D: сколько держать завершённую INVITE-транзакцию, чтобы
        /// поглощать ретрансмиссии неуспешного ответа.
        ///
        /// По RFC 3261 §17.1.1.2 он не выводится из T1, а задаётся отдельно и
        /// должен быть не меньше 32 секунд. Хранимое свойство, а не вычисляемое,
        /// именно поэтому — и чтобы тесты могли его укоротить.
        public var completedLifetime: Interval = .seconds(32)

        public init() {}

        /// Таймер F для не-INVITE и таймер B для INVITE.
        public var transactionTimeout: Interval { t1 * 64 }
    }

    private struct ClientTransaction {
        let method: SIPMethod
        let data: Data
        var continuation: CheckedContinuation<SIPResponse, Error>?
        var retransmitTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?
    }

    private struct InviteTransaction {
        enum State { case calling, proceeding, completed }

        let request: SIPRequest
        let data: Data
        let continuation: AsyncStream<SIPInviteEvent>.Continuation
        var state: State = .calling
        var retransmitTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?
        var completedTask: Task<Void, Never>?

        /// Отмену попросили раньше, чем пришёл первый 1xx.
        ///
        /// RFC 3261 §9.1: CANCEL нельзя слать, пока на INVITE не пришёл
        /// провизорный ответ. До него сервер мог ещё не завести транзакцию —
        /// такой CANCEL получает 481, а сам INVITE продолжает звонить у
        /// вызываемого, и вешает трубку в итоге только таймаут набора.
        /// Промах дешёвый: достаточно оператору передумать в первые полсекунды
        /// после набора.
        ///
        /// Поэтому просьба запоминается и исполняется на первом же 1xx.
        var cancelsWhenProceeding = false

        /// Сколько 1xx отдано наверх. Поток событий INVITE не вытесняет
        /// ничего — иначе поток 180 выталкивал финальный ответ, — поэтому
        /// лишние 1xx отсекаются здесь, а финал проходит всегда.
        var provisionalsDelivered = 0
    }

    /// Предел 1xx на одну транзакцию INVITE, отдаваемых наверх.
    static let maximumDeliveredProvisionals = 32

    /// Серверная сторона INVITE: RFC 3261 §17.2.1 плюс §13.3.1.4 для 2xx.
    ///
    /// Отдельный тип, а не переиспользование клиентской: у сторон разные
    /// состояния и разный смысл ретрансмиссий. Клиент повторяет запрос, пока не
    /// услышит ответ; сервер повторяет ОТВЕТ, пока не услышит подтверждение.
    private struct ServerInviteTransaction {
        enum State {
            /// Ответили 1xx, финального ещё нет.
            case proceeding
            /// Ответили 3xx–6xx, ждём ACK и повторяем ответ (таймеры G и H).
            case completed
            /// Ответили 2xx, ждём ACK и повторяем ответ (§13.3.1.4).
            case accepted
        }

        let request: SIPRequest
        let callID: String
        var state: State = .proceeding
        var retransmitTask: Task<Void, Never>?
        var timeoutTask: Task<Void, Never>?
    }

    private let channel: SIPTransportChannel
    private let timers: Timers

    /// Входящие запросы — строго по порядку прихода. ACK, CANCEL и BYE
    /// закрывают уже принятое и проходят сверх предела, но в общем порядке:
    /// CANCEL, обогнавший свой INVITE, застал бы агента без звонка, а INVITE
    /// следом звонил бы до конца — окно «Ответить» висело бы над вызовом,
    /// который забрал другой. Новые запросы при переполненной очереди не
    /// вытесняют принятые, а получают 503 — см. `enqueue(inbound:)`.
    public nonisolated let inboundRequests: SIPEventQueue<SIPRequest>

    /// Предел очереди новых входящих запросов.
    public static let inboundCapacity = 64

    /// Запас сверх предела для ACK/CANCEL/BYE: их мусором с порта тоже можно
    /// завалить, и бесконечный запас стал бы способом съесть память.
    public static let inboundPriorityCapacity = 256

    /// Сколько новых запросов отклонено ответом 503 из-за переполнения.
    public private(set) var overloadRejections = 0

    /// Судьба финальных ответов на входящие INVITE: дошли или нет.
    public nonisolated let serverInviteEvents: AsyncStream<SIPServerInviteEvent>
    private nonisolated let serverInviteContinuation: AsyncStream<SIPServerInviteEvent>.Continuation

    /// Канал закрылся насовсем — с причиной.
    ///
    /// Отдельным потоком, а не полем: закрытие надо не «спросить потом», а
    /// узнать сразу, потому что чинится оно только пересборкой транспорта, а
    /// транспорт нам передали снаружи. Своё `stop()` сюда ничего не кладёт.
    public nonisolated let channelClosures: AsyncStream<String>
    private nonisolated let channelClosureContinuation: AsyncStream<String>.Continuation

    /// Ключ — branch плюс метод: CANCEL несёт тот же branch, что отменяемый
    /// INVITE, и без метода в ключе транзакции затирали бы друг друга.
    private var clientTransactions: [String: ClientTransaction] = [:]
    private var inviteTransactions: [String: InviteTransaction] = [:]

    /// Серверные INVITE по branch входящего запроса.
    private var serverInvites: [String: ServerInviteTransaction] = [:]
    /// Call-ID плюс CSeq → branch: по этой паре ACK находит свою транзакцию,
    /// даже когда приходит со своим branch (случай 2xx).
    private var serverInviteKeys: [String: String] = [:]

    /// Ответы на входящие запросы, чтобы отвечать одинаково на ретрансмиссии
    /// (RFC 3261 §17.2.2). Ключ — branch входящего запроса.
    ///
    /// Со сроком годности у каждой записи. Раньше срок держала отдельная задача
    /// со сном на сорок секунд — по задаче на каждый отправленный ответ, — и
    /// ограничить это было нечем: поток запросов на открытый UDP-порт растил и
    /// словарь, и число задач без потолка. Теперь просроченное убирается на
    /// следующей же записи, а сверху стоит предел.
    private var sentResponses: [String: CachedResponse] = [:]

    /// Запросы, ушедшие наверх и ещё без ответа: ключ — branch и метод.
    ///
    /// Ретрансмиссия, пришедшая раньше первого ответа, в `sentResponses` ещё не
    /// найдётся — и без этого списка ушла бы наверх вторым запросом. Живой
    /// случай 26 ноября 2026: три копии INVITE за 106 мс получили «занято» на
    /// собственную транзакцию, и Asterisk отдал лид другому агенту.
    private var pendingInbound: [String: MonotonicClock.Instant] = [:]

    private struct CachedResponse {
        let response: SIPResponse
        let expiresAt: MonotonicClock.Instant
    }

    /// Сколько ответов держим одновременно.
    ///
    /// Больше сотни живых серверных транзакций у софтфона с тремя линиями не
    /// бывает: столько записей означают не работу, а поток мусора на порт.
    /// Лишнее вытесняется самым старым, потому что ретрансмиссия приходит
    /// вскоре после ответа, а не через минуту.
    static let maximumCachedResponses = 128

    /// Сколько ответов лежит в кэше. Доступно проверкам с `@testable`:
    /// потолок, который никто не считает, потолком не является.
    var cachedResponseCount: Int { sentResponses.count }

    private var localEndpoint: SIPEndpoint?

    /// Ожидающие готовности канала — каждый со своим таймером.
    ///
    /// Словарь, а не массив, потому что таймер у каждого свой. Общий таймер
    /// ронял всех разом: второй звонок, начатый через девять секунд после
    /// первого, получал чужой таймаут через секунду. На исправном транспорте
    /// это не всплывает — `localEndpoint` обычно уже известен, и до ожидания
    /// дело не доходит, — а всплывает ровно тогда, когда сеть тормозит, то
    /// есть когда разбираться труднее всего.
    private var readinessWaiters: [UUID: CheckedContinuation<SIPEndpoint, Error>] = [:]
    private var readinessTimeouts: [UUID: Task<Void, Never>] = [:]

    private var pumpTask: Task<Void, Never>?
    private var failureReason: String?

    public init(channel: SIPTransportChannel, timers: Timers = Timers()) {
        self.channel = channel
        self.timers = timers
        inboundRequests = SIPEventQueue(
            regularCapacity: Self.inboundCapacity,
            priorityCapacity: Self.inboundPriorityCapacity
        )

        let (serverStream, serverContinuation) =
            AsyncStream<SIPServerInviteEvent>.makeStream(bufferingPolicy: .unbounded)
        serverInviteEvents = serverStream
        serverInviteContinuation = serverContinuation

        let (closureStream, closureContinuation) =
            AsyncStream<String>.makeStream(bufferingPolicy: .unbounded)
        channelClosures = closureStream
        channelClosureContinuation = closureContinuation
    }

    public var transport: SIPTransport { channel.transport }
    public var remote: SIPEndpoint { channel.remote }

    // MARK: - Жизненный цикл

    public func start() async {
        guard pumpTask == nil else { return }

        let events = channel.events
        pumpTask = Task { [weak self] in
            for await event in events {
                await self?.handle(event)
            }
        }
        await channel.start()
    }

    public func stop() async {
        pumpTask?.cancel()
        pumpTask = nil
        failAll(with: .cancelled)
        for key in Array(serverInvites.keys) {
            forgetServerInvite(branch: key)
        }
        inboundRequests.finish()
        serverInviteContinuation.finish()
        channelClosureContinuation.finish()
        await channel.stop()
    }

    /// Ждёт готовности канала и возвращает локальный адрес.
    public func waitUntilReady(timeout: Interval = .seconds(10)) async throws -> SIPEndpoint {
        if let localEndpoint { return localEndpoint }
        if let failureReason { throw TransactionError.transportFailed(failureReason) }

        let id = UUID()
        // Отмена вызывающего доходит и сюда: снятие регистрации на выходе
        // ограничено по времени, и ожидание готовности не должно его пережить.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: TransactionError.cancelled)
                    return
                }
                readinessWaiters[id] = continuation
                readinessTimeouts[id] = Task { [weak self] in
                    do { try await Task.sleep(timeout) } catch { return }
                    await self?.expireReadiness(id)
                }
            }
        } onCancel: {
            Task { await self.resumeReadiness(id, with: .failure(TransactionError.cancelled)) }
        }
    }

    // MARK: - Не-INVITE

    /// Отправляет запрос и ждёт финального ответа.
    public func send(_ request: SIPRequest) async throws -> SIPResponse {
        var request = request
        guard var via = request.topVia else { throw TransactionError.notReady }
        if via.branch == nil {
            via.branch = SIPToken.branch()
            request.headers.set(SIPHeaderName.via, to: via.description)
        }
        guard let branch = via.branch else { throw TransactionError.notReady }

        let data = request.encoded()
        let method = request.method
        let key = Self.transactionKey(branch: branch, method: method)

        // Отменённый запрос снимается со своими таймерами и ретрансмиссиями
        // сразу, а не по таймеру F через 32 секунды: иначе ограничение по
        // времени у снятия регистрации на выходе было фикцией.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: TransactionError.cancelled)
                    return
                }
                clientTransactions[key] = ClientTransaction(
                    method: method,
                    data: data,
                    continuation: continuation
                )

                let timeout = timers.transactionTimeout
                clientTransactions[key]?.timeoutTask = Task { [weak self] in
                    do { try await Task.sleep(timeout) } catch { return }
                    await self?.finish(key: key, with: .failure(TransactionError.timeout))
                }

                Task { [weak self] in
                    await self?.transmit(key: key, data: data)
                }
            }
        } onCancel: {
            Task { await self.finish(key: key, with: .failure(TransactionError.cancelled)) }
        }
    }

    // MARK: - INVITE

    /// Отправляет INVITE и отдаёт поток событий транзакции.
    ///
    /// Поток заканчивается на финальном ответе, таймауте или отказе транспорта.
    public func sendInvite(_ request: SIPRequest) -> AsyncStream<SIPInviteEvent> {
        var request = request
        var branchValue: String?
        if var via = request.topVia {
            if via.branch == nil {
                via.branch = SIPToken.branch()
                request.headers.set(SIPHeaderName.via, to: via.description)
            }
            branchValue = via.branch
        }

        let (stream, continuation) = AsyncStream<SIPInviteEvent>.makeStream(bufferingPolicy: .unbounded)

        guard let branch = branchValue else {
            continuation.yield(.transportFailed(reason: "в запросе нет Via"))
            continuation.finish()
            return stream
        }

        let data = request.encoded()
        let key = Self.transactionKey(branch: branch, method: .invite)

        inviteTransactions[key] = InviteTransaction(
            request: request,
            data: data,
            continuation: continuation
        )

        // Таймер B живёт только в состоянии Calling: после первого 1xx сервер
        // уже получил запрос, и гудки могут идти сколько угодно — обрывать их
        // по таймеру нельзя, это решение пользователя.
        let timeout = timers.transactionTimeout
        // catch с возвратом, а не try?: отменённая задача обязана замолчать.
        // Иначе `try?` проглатывает CancellationError, и таймер срабатывает
        // ровно тогда, когда его уже отменили за ненадобностью.
        inviteTransactions[key]?.timeoutTask = Task { [weak self] in
            do { try await Task.sleep(timeout) } catch { return }
            await self?.expireInvite(key: key)
        }

        Task { [weak self] in
            await self?.transmitInvite(key: key, data: data)
        }

        return stream
    }

    /// Отменяет INVITE, на который ещё не пришёл финальный ответ.
    ///
    /// Возвращает false, если отменять уже нечего. CANCEL имеет смысл только
    /// после первого 1xx: до него сервер мог ещё не создать транзакцию, и
    /// отменять было бы нечего (RFC 3261 §9.1).
    @discardableResult
    public func cancelInvite(branch: String) async throws -> Bool {
        let key = Self.transactionKey(branch: branch, method: .invite)
        guard let transaction = inviteTransactions[key], transaction.state != .completed else {
            return false
        }

        // Первого 1xx ещё не было — отмену откладываем до него (RFC 3261 §9.1,
        // разбор у `cancelsWhenProceeding`). Наверх это всё равно «отменяем»:
        // для звонящего разницы нет, а таймер B в состоянии calling жив и
        // закроет транзакцию сам, если 1xx не придёт вовсе.
        guard transaction.state == .proceeding else {
            inviteTransactions[key]?.cancelsWhenProceeding = true
            return true
        }

        await sendCancel(key: key, transaction: transaction)
        return true
    }

    /// Шлёт CANCEL и заводит предел ожидания 487.
    ///
    /// Предел обязателен, и это вторая половина той же поломки. На первом 1xx
    /// таймер B снимается — гудки идут сколько угодно, обрывать их по таймеру
    /// нельзя. Но у ОТМЕНЁННОГО INVITE ждать больше нечего, кроме финального
    /// ответа, а он теряется ровно так же, как всякий другой. Без предела
    /// запись жила в таблице до выхода из приложения, и вместе с ней —
    /// подвешенная на её поток задача звонка: по одной на каждую отмену.
    private func sendCancel(key: String, transaction: InviteTransaction) async {
        let cancel = Self.makeCancel(for: transaction.request)
        _ = try? await send(cancel)

        // Место таймера B, снятого на 1xx: он уже не нужен, а поле свободно.
        let limit = timers.transactionTimeout
        inviteTransactions[key]?.timeoutTask = Task { [weak self] in
            do { try await Task.sleep(limit) } catch { return }
            await self?.expireCancelledInvite(key: key)
        }
    }

    /// Отменённый INVITE, на который так и не пришёл финальный ответ.
    private func expireCancelledInvite(key: String) {
        guard let transaction = inviteTransactions.removeValue(forKey: key) else { return }
        transaction.retransmitTask?.cancel()
        transaction.completedTask?.cancel()
        transaction.continuation.yield(.timeout)
        transaction.continuation.finish()
    }

    /// Отправляет ответ на входящий запрос и запоминает его для ретрансмиссий.
    public func respond(to request: SIPRequest, with response: SIPResponse) async throws {
        if let branch = request.topVia?.branch {
            remember(response: response, branch: branch)
        }
        if let key = Self.pendingKey(for: request) { pendingInbound.removeValue(forKey: key) }
        try await sendTraced(response.encoded())
    }

    /// Отправляет ответ на входящий INVITE и ведёт серверную транзакцию.
    ///
    /// Отдельный вход, а не `respond`, потому что у INVITE ответ живёт своей
    /// жизнью: 1xx можно послать сколько угодно, а финальный надо повторять,
    /// пока не придёт ACK. Молча положиться на ретрансмиссии самого INVITE
    /// нельзя — на 2xx собеседник INVITE больше не повторяет, и потерянный
    /// 200 OK означает разговор, о котором знаем только мы.
    public func respondToInvite(to request: SIPRequest, with response: SIPResponse) async throws {
        guard request.method == .invite, let branch = request.topVia?.branch else {
            throw TransactionError.notReady
        }
        guard let callID = request.callID else { throw TransactionError.notReady }
        if let key = Self.pendingKey(for: request) { pendingInbound.removeValue(forKey: key) }

        var transaction = serverInvites[branch]
            ?? ServerInviteTransaction(request: request, callID: callID)
        transaction.retransmitTask?.cancel()
        transaction.retransmitTask = nil
        transaction.timeoutTask?.cancel()
        transaction.timeoutTask = nil

        // Ретрансмиссия самого INVITE обязана получить последний наш ответ, а
        // не второй новый: иначе собеседник увидит два разных 1xx на один запрос.
        remember(response: response, branch: branch)

        guard response.isFinal else {
            transaction.state = .proceeding
            serverInvites[branch] = transaction
            if let key = Self.acknowledgementKey(for: request) {
                serverInviteKeys[key] = branch
            }
            try await sendTraced(response.encoded())
            return
        }

        transaction.state = response.isSuccess ? .accepted : .completed
        serverInvites[branch] = transaction
        if let key = Self.acknowledgementKey(for: request) {
            serverInviteKeys[key] = branch
        }

        try await sendTraced(response.encoded())

        // На надёжном транспорте повторять нечего: TLS сам гарантирует доставку.
        // Ждать ACK всё равно надо — он подтверждает не доставку, а согласие.
        startAwaitingAcknowledgement(branch: branch, repeats: !channel.transport.isReliable)
    }

    /// Запускает ожидание ACK: повторы финального ответа и общий предел 64*T1.
    ///
    /// Таймеры G (повтор) и H (предел) по RFC 3261 §17.2.1 — и та же схема для
    /// 2xx по §13.3.1.4. Разница между случаями только в том, что делать по
    /// истечении: на 3xx–6xx транзакция просто умирает, а на 2xx наверх уходит
    /// `notAcknowledged`, потому что диалог уже создан и его надо закрывать.
    private func startAwaitingAcknowledgement(branch: String, repeats: Bool) {
        guard var transaction = serverInvites[branch] else { return }

        let limit = timers.transactionTimeout
        transaction.timeoutTask = Task { [weak self] in
            do { try await Task.sleep(limit) } catch { return }
            await self?.expireServerInvite(branch: branch)
        }

        if repeats {
            let t1 = timers.t1
            let t2 = timers.t2
            transaction.retransmitTask = Task { [weak self] in
                var interval = t1
                while !Task.isCancelled {
                    try? await Task.sleep(interval)
                    guard !Task.isCancelled, let self else { return }
                    guard await self.resendServerInviteResponse(branch: branch) else { return }
                    interval = min(interval * 2, t2)
                }
            }
        }

        serverInvites[branch] = transaction
    }

    /// Повторяет последний финальный ответ. false — повторять больше нечего.
    private func resendServerInviteResponse(branch: String) async -> Bool {
        guard let transaction = serverInvites[branch], transaction.state != .proceeding else {
            return false
        }
        guard let cached = sentResponses[branch] else { return false }
        try? await sendTraced(cached.response.encoded())
        return true
    }

    private func expireServerInvite(branch: String) {
        guard let transaction = serverInvites[branch] else { return }
        let wasAccepted = transaction.state == .accepted
        forgetServerInvite(branch: branch)
        serverInviteContinuation.yield(wasAccepted
            ? .notAcknowledged(callID: transaction.callID)
            : .rejected(callID: transaction.callID))
    }

    /// Принимает ACK на наш финальный ответ.
    ///
    /// Возвращает true, если ACK относился к известной серверной транзакции —
    /// тогда наверх его отдавать незачем.
    private func absorbAcknowledgement(_ request: SIPRequest) -> Bool {
        // Сначала по branch: так приходит ACK на 3xx–6xx, он часть той же
        // транзакции. Потом по Call-ID и CSeq: ACK на 2xx идёт со своим branch.
        var found: String?
        if let branch = request.topVia?.branch, serverInvites[branch] != nil {
            found = branch
        } else if let key = Self.acknowledgementKey(for: request) {
            found = serverInviteKeys[key]
        }
        guard let branch = found, let transaction = serverInvites[branch] else { return false }
        guard transaction.state != .proceeding else { return false }

        let wasAccepted = transaction.state == .accepted
        forgetServerInvite(branch: branch)

        // Ответ из кэша убираем вместе с транзакцией: ретрансмиссии INVITE
        // после ACK не бывает, а вот перезвон с тем же branch — бывает.
        sentResponses.removeValue(forKey: branch)

        serverInviteContinuation.yield(wasAccepted
            ? .acknowledged(callID: transaction.callID)
            : .rejected(callID: transaction.callID))
        return true
    }

    private func forgetServerInvite(branch: String) {
        guard let transaction = serverInvites.removeValue(forKey: branch) else { return }
        transaction.retransmitTask?.cancel()
        transaction.timeoutTask?.cancel()
        if let key = Self.acknowledgementKey(for: transaction.request) {
            serverInviteKeys.removeValue(forKey: key)
        }
    }

    /// Снимает серверную транзакцию по Call-ID.
    ///
    /// Нужно ровно на одном переходе: мы ответили 200, ACK пришёл, разговор
    /// завершился. Ждать таймеров после этого не за чем.
    public func forgetServerInvite(callID: String) {
        for (branch, transaction) in serverInvites where transaction.callID == callID {
            forgetServerInvite(branch: branch)
            sentResponses.removeValue(forKey: branch)
        }
    }

    private static func pendingKey(for request: SIPRequest) -> String? {
        guard let branch = request.topVia?.branch else { return nil }
        return "\(branch)|\(request.method.rawValue)"
    }

    private func remember(response: SIPResponse, branch: String) {
        let now = MonotonicClock.now
        pruneCachedResponses(now: now)
        sentResponses[branch] = CachedResponse(
            response: response,
            expiresAt: now + timers.t4 * 8
        )

        // Предел на случай, когда просроченного ещё нет, а записей уже много:
        // так выглядит поток запросов, а не разговор.
        while sentResponses.count > Self.maximumCachedResponses,
            let oldest = sentResponses.min(by: { $0.value.expiresAt < $1.value.expiresAt })?.key
        {
            sentResponses.removeValue(forKey: oldest)
        }
    }

    private func pruneCachedResponses(now: MonotonicClock.Instant) {
        sentResponses = sentResponses.filter { $0.value.expiresAt > now }
    }

    /// Отправляет запрос, не создавая транзакцию и не ожидая ответа.
    ///
    /// Нужно ровно для одного случая: ACK на 2xx. Он идёт вне транзакции, и
    /// ответа на него не бывает.
    public func sendWithoutTransaction(_ request: SIPRequest) async throws {
        try await sendTraced(request.encoded())
    }

    /// Пустой пакет, удерживающий привязку NAT (RFC 5626 §4.4.1).
    ///
    /// Это не запрос: двойной CRLF не имеет ни метода, ни заголовков, и по
    /// RFC 5626 сервер на него либо отвечает одиночным CRLF, либо, как
    /// `chan_sip`, молча отбрасывает. Ответа мы не ждём ни в каком случае —
    /// смысл в самом факте исходящего пакета, который обновляет запись в
    /// таблице трансляции по дороге.
    ///
    /// Отдельным методом, а не `sendWithoutTransaction`: тот принимает
    /// `SIPRequest`, а здесь отправлять нечего — именно отсутствие сообщения и
    /// делает пакет безопасным для любого сервера.
    public func sendKeepAlive() async throws {
        try await channel.send(Self.keepAlivePing) // без трассы: это не сообщение
    }

    /// CRLFCRLF. Константой, чтобы не собирать четыре байта на каждый тик.
    static let keepAlivePing = Data([0x0D, 0x0A, 0x0D, 0x0A])

    // MARK: - Передача

    private func transmit(key: String, data: Data) async {
        do {
            try await sendTraced(data)
        } catch {
            finish(key: key, with: .failure(TransactionError.transportFailed("\(error)")))
            return
        }

        guard !channel.transport.isReliable else { return }

        let t1 = timers.t1
        let t2 = timers.t2
        clientTransactions[key]?.retransmitTask = Task { [weak self] in
            var interval = t1
            while !Task.isCancelled {
                try? await Task.sleep(interval)
                guard !Task.isCancelled else { return }
                guard let self, await self.isPending(key: key) else { return }
                try? await self.resend(key: key)
                interval = min(interval * 2, t2)
            }
        }
    }

    private func transmitInvite(key: String, data: Data) async {
        do {
            try await sendTraced(data)
        } catch {
            failInvite(key: key, reason: "\(error)")
            return
        }

        guard !channel.transport.isReliable else { return }

        // Таймер A: интервал удваивается без ограничения T2 — в отличие от
        // не-INVITE. Так требует RFC 3261 §17.1.1.2.
        let t1 = timers.t1
        inviteTransactions[key]?.retransmitTask = Task { [weak self] in
            var interval = t1
            while !Task.isCancelled {
                try? await Task.sleep(interval)
                guard !Task.isCancelled else { return }
                guard let self, await self.isInviteCalling(key: key) else { return }
                try? await self.resendInvite(key: key)
                interval = interval * 2
            }
        }
    }

    private func isPending(key: String) -> Bool {
        clientTransactions[key] != nil
    }

    private func isInviteCalling(key: String) -> Bool {
        inviteTransactions[key]?.state == .calling
    }

    private func resend(key: String) async throws {
        guard let data = clientTransactions[key]?.data else { return }
        try await sendTraced(data)
    }

    private func resendInvite(key: String) async throws {
        guard let data = inviteTransactions[key]?.data else { return }
        try await sendTraced(data)
    }

    // MARK: - Приём

    private func handle(_ event: SIPTransportEvent) async {
        switch event {
        case .ready(let local):
            localEndpoint = local
            failureReason = nil
            resolveReadiness(with: .success(local))

        case .received(let data):
            await handleReceived(data)

        case .failed(let reason):
            // Канал жив и повторит попытку сам. Причину запоминаем ради тех,
            // кто ждёт первой готовности: им она заменяет десять секунд
            // молчания внятным текстом. На уже поднятый канал она не влияет —
            // `waitUntilReady` сначала отдаёт известный локальный адрес, и это
            // намеренно: запрещать набор на время подрагивания Wi-Fi значит
            // ломать работу там, где ломаться нечему.
            //
            // А вот транзакции в пути больше не роняем. Раньше их убивал
            // каждый `waiting` от Network.framework, то есть каждое
            // подрагивание Wi-Fi: REGISTER обрывался, backoff рос, и после
            // перехода между точками доступа регистрация возвращалась не сразу,
            // а следующим его шагом — до пяти минут без входящих. У транзакций
            // есть собственные таймеры, и они для этого и заведены.
            failureReason = reason

        case .closed(let reason):
            failureReason = reason
            resolveReadiness(with: .failure(TransactionError.transportFailed(reason)))
            failAll(with: .transportFailed(reason))
            // Наверх — один раз и с причиной. Дальше решает тот, кто создавал
            // транспорт: сами мы его пересобрать не можем.
            channelClosureContinuation.yield(reason)

        case .cancelled:
            resolveReadiness(with: .failure(TransactionError.cancelled))
            failAll(with: .cancelled)
        }
    }

    /// Полная SIP-трасса — каждое сообщение целиком, в обе стороны.
    ///
    /// Одних строк «<- 200 OK» для разбора инцидента не хватает: нужны Call-ID,
    /// Via и SDP. Маскирование авторизации делает файл журнала на своём пути.
    private var trace: (@Sendable (String) -> Void)?

    private var observedResponse: (@Sendable (SIPResponse) -> Void)?

    func setObservedResponse(_ handler: @escaping @Sendable (SIPResponse) -> Void) {
        observedResponse = handler
    }

    public func setTrace(_ sink: (@Sendable (String) -> Void)?) {
        trace = sink
    }

    private func sendTraced(_ data: Data) async throws {
        if let trace { trace("-> \(channel.remote)\n" + String(decoding: data, as: UTF8.self)) }
        try await channel.send(data)
    }

    private func handleReceived(_ data: Data) async {
        if let trace { trace("<- \(channel.remote)\n" + String(decoding: data, as: UTF8.self)) }
        let message: SIPMessage
        do {
            message = try SIPParser.parse(data)
        } catch {
            // Битое сообщение — не повод рвать канал: на UDP это может быть
            // чужой мусор, залетевший на наш порт.
            return
        }

        switch message {
        case .response(let response):
            await handle(response: response)

        case .request(let request):
            // ACK — подтверждение, а не запрос: отвечать на него нечем, и
            // повторять ему кэшированный ответ нельзя. А он приходит с тем же
            // branch, что INVITE, и без этой проверки на каждый ACK уходил бы
            // повтор нашего же 486 — собеседник читал бы это как новый отказ.
            if request.method == .ack {
                if absorbAcknowledgement(request) { return }
                await enqueue(inbound: request)
                return
            }

            // Ретрансмиссия: тот же branch и тот же метод, что у уже отвеченного
            // запроса. Метод проверяем обязательно — CANCEL несёт branch
            // отменяемого INVITE, и без проверки получил бы в ответ его 180.
            if let branch = request.topVia?.branch,
               let previous = sentResponses[branch],
               previous.response.cseq?.method == request.method {
                try? await sendTraced(previous.response.encoded())
                return
            }
            // Копия запроса, на который мы ещё не ответили: ответ уйдёт на
            // первый экземпляр, а копии ответят из кэша, когда он появится.
            if let key = Self.pendingKey(for: request) {
                let now = MonotonicClock.now
                pendingInbound = pendingInbound.filter { now - $0.value < timers.transactionTimeout }
                guard pendingInbound[key] == nil else { return }
                pendingInbound[key] = now
            }
            await enqueue(inbound: request)
        }
    }

    /// Кладёт запрос наверх; при переполнении отвечает 503 сам.
    ///
    /// Отказ явный, а не молчаливый: на UDP молчание означает ретрансмиссии
    /// того же запроса ещё десять раз, а 503 с Retry-After станция понимает и
    /// уводит вызов дальше по очереди. На ACK ответа не бывает вовсе.
    private func enqueue(inbound request: SIPRequest) async {
        let lane: SIPEventQueue<SIPRequest>.Lane = switch request.method {
        case .ack, .cancel, .bye: .essential
        default: .regular
        }
        guard inboundRequests.yield(request, lane: lane) == .rejected,
              request.method != .ack
        else { return }
        overloadRejections += 1
        try? await respond(to: request, with: Self.makeOverloadResponse(to: request))
    }

    static func makeOverloadResponse(to request: SIPRequest) -> SIPResponse {
        var headers = SIPHeaders()
        for via in request.headers.values(SIPHeaderName.via) {
            headers.append(SIPHeaderName.via, via)
        }
        for name in [SIPHeaderName.from, SIPHeaderName.to, SIPHeaderName.callID, SIPHeaderName.cseq] {
            if let value = request.headers[name] { headers.append(name, value) }
        }
        headers.append(SIPHeaderName.retryAfter, "5")
        return SIPResponse(statusCode: 503, headers: headers)
    }

    private func handle(response: SIPResponse) async {
        // Сопоставление по RFC 3261 §17.1.3: branch верхнего Via плюс метод из
        // CSeq. Только branch недостаточно.
        guard let branch = response.topVia?.branch, let cseq = response.cseq else { return }
        let key = Self.transactionKey(branch: branch, method: cseq.method)

        if cseq.method != .register, clientTransactions[key] != nil || inviteTransactions[key] != nil {
            observedResponse?(response)
        }
        if cseq.method == .invite {
            await handleInvite(response: response, key: key)
            return
        }

        guard clientTransactions[key] != nil else { return }

        guard response.isFinal else {
            // 1xx на не-INVITE: запрос сервером получен, ретрансмиссии больше
            // не нужны.
            clientTransactions[key]?.retransmitTask?.cancel()
            clientTransactions[key]?.retransmitTask = nil
            return
        }

        finish(key: key, with: .success(response))
    }

    private func handleInvite(response: SIPResponse, key: String) async {
        guard var transaction = inviteTransactions[key], transaction.state != .completed else { return }

        if response.isProvisional {
            transaction.retransmitTask?.cancel()
            transaction.retransmitTask = nil
            transaction.timeoutTask?.cancel()
            transaction.timeoutTask = nil
            transaction.state = .proceeding
            let delivers = transaction.provisionalsDelivered < Self.maximumDeliveredProvisionals
            if delivers { transaction.provisionalsDelivered += 1 }
            inviteTransactions[key] = transaction
            if delivers { transaction.continuation.yield(.provisional(response)) }

            // Отмену просили раньше, чем сервер отозвался. Вот он отозвался —
            // теперь CANCEL законен. Наверх про этот 1xx уже сказано, и это
            // правильно: звонок в этот момент отменяется, а не начинается.
            if transaction.cancelsWhenProceeding {
                inviteTransactions[key]?.cancelsWhenProceeding = false
                await sendCancel(key: key, transaction: transaction)
            }
            return
        }

        transaction.retransmitTask?.cancel()
        transaction.timeoutTask?.cancel()

        if response.isSuccess {
            // Транзакция на 2xx завершается немедленно, а ACK отправит
            // вызывающая сторона — он идёт вне транзакции.
            inviteTransactions.removeValue(forKey: key)
            transaction.continuation.yield(.success(response))
            transaction.continuation.finish()
            return
        }

        // Состояние меняем и записываем ДО отправки ACK.
        //
        // Отправка асинхронная, а актор на каждом await переоткрывается: пока
        // ACK уходит в сеть, внутрь успевает войти уже отменённая задача
        // таймера B, увидеть состояние calling и объявить транзакцию
        // истёкшей — вместо полученного отказа. Ошибка воспроизводилась
        // стабильно и выглядела как таймаут через девять миллисекунд.
        transaction.state = .completed
        inviteTransactions[key] = transaction
        transaction.continuation.yield(.failure(response))

        // Неуспешный финальный ответ: ACK — наша обязанность и часть транзакции.
        let ack = Self.makeFailureACK(for: transaction.request, response: response)
        try? await sendTraced(ack.encoded())

        // Таймер D: держим состояние, чтобы поглощать ретрансмиссии ответа и
        // отвечать на них тем же ACK.
        let lifetime = channel.transport.isReliable ? Interval.zero : timers.completedLifetime
        inviteTransactions[key]?.completedTask = Task { [weak self] in
            if lifetime > .zero {
                do { try await Task.sleep(lifetime) } catch { return }
            }
            await self?.removeInvite(key: key)
        }
    }

    private func expireInvite(key: String) {
        guard let transaction = inviteTransactions[key], transaction.state == .calling else { return }
        inviteTransactions.removeValue(forKey: key)
        transaction.retransmitTask?.cancel()
        transaction.continuation.yield(.timeout)
        transaction.continuation.finish()
    }

    private func failInvite(key: String, reason: String) {
        guard let transaction = inviteTransactions.removeValue(forKey: key) else { return }
        transaction.retransmitTask?.cancel()
        transaction.timeoutTask?.cancel()
        transaction.continuation.yield(.transportFailed(reason: reason))
        transaction.continuation.finish()
    }

    private func removeInvite(key: String) {
        guard let transaction = inviteTransactions.removeValue(forKey: key) else { return }
        transaction.completedTask?.cancel()
        transaction.continuation.finish()
    }

    private func finish(key: String, with result: Result<SIPResponse, Error>) {
        guard var transaction = clientTransactions.removeValue(forKey: key) else { return }
        transaction.retransmitTask?.cancel()
        transaction.timeoutTask?.cancel()

        guard let continuation = transaction.continuation else { return }
        transaction.continuation = nil
        continuation.resume(with: result)
    }

    private func failAll(with error: TransactionError) {
        for key in Array(clientTransactions.keys) {
            finish(key: key, with: .failure(error))
        }
        for key in Array(inviteTransactions.keys) {
            failInvite(key: key, reason: "\(error)")
        }
    }

    /// Отвечает одному ожидающему и снимает его таймер.
    private func resumeReadiness(_ id: UUID, with result: Result<SIPEndpoint, Error>) {
        readinessTimeouts.removeValue(forKey: id)?.cancel()
        guard let waiter = readinessWaiters.removeValue(forKey: id) else { return }
        waiter.resume(with: result)
    }

    /// Истёк срок ожидания у одного — остальные ждут дальше свой.
    private func expireReadiness(_ id: UUID) {
        resumeReadiness(id, with: .failure(TransactionError.timeout))
    }

    /// Отвечает всем: канал готов, закрылся или отменён.
    private func resolveReadiness(with result: Result<SIPEndpoint, Error>) {
        for id in Array(readinessWaiters.keys) {
            resumeReadiness(id, with: result)
        }
    }
}
