import AppKit
import CallGuard
import SwiftUI

/// Окно входящего вызова.
///
/// Это `NSPanel`, а не сцена SwiftUI, и на то три причины, каждая из которых
/// сама по себе достаточна:
///
/// * окно не должно забирать фокус — оператор в этот момент печатает в CRM,
///   и активация чужого приложения посреди набора недопустима
///   (`.nonactivatingPanel` + `orderFrontRegardless`);
/// * оно должно висеть поверх всех окон и на всех рабочих столах
///   (`level = .floating`, `collectionBehavior`);
/// * позиция задаётся точно и случайно, а `windowLevel` и
///   `defaultWindowPlacement` в SwiftUI появились только в macOS 15.
///
/// Панель же владеет и защитой: путь курсора виден только на уровне AppKit, а
/// решение о приёме принимает `CallGuardSession` из пакета — здесь остаётся
/// сбор фактов, там разбор.
///
/// `ObservableObject`, а не `@Observable`: макрос Observation требует macOS 14,
/// а срез x86_64 обязан работать на Catalina.
@MainActor
final class IncomingCallPanel: ObservableObject {

    // Не `@Published`: ни одна вью окно не читает, а публикация перерисовывала
    // бы всех наблюдателей — панель телефона и «Управление» — на каждом вызове.
    private var panel: NSPanel?

    /// Где окно было в прошлый раз — чтобы следующая позиция гарантированно
    /// отличалась и оператор не привыкал жать в одну точку.
    private var lastOrigin: CGPoint?

    /// Область текущего вызова: тот же экран и тот же отступ, по которым
    /// выбрана позиция. Хранится, чтобы возврат окна на экран после изменения
    /// размера считал границу той же, а не выбирал экран заново — курсор к
    /// этому моменту уже уехал.
    private var placement: IncomingCallPlacement?

    private var resizeObserver: Any?
    private var moveObserver: Any?

    /// Куда окно поставили мы сами — размещением или возвратом на экран.
    ///
    /// По нему перенос оператором отличается от своего: уведомление о
    /// перемещении приходит на оба, а пометить своё флагом на время вызова
    /// нельзя — AppKit может доставить уведомление и позже. Рамка, совпавшая
    /// с поставленной нами точкой, — наша; любая другая — его.
    private var placedOrigin: CGPoint?

    /// Политика текущего вызова: решает, сохранять ли место после переноса.
    private var policy: CallGuardPolicy?

    /// Защита текущего вызова. Живёт ровно столько, сколько висит окно.
    ///
    /// Не `@Published`, и это не экономия на спичках: сессия меняется на
    /// каждом движении мыши, и публикация перерисовывала все окна, которые
    /// наблюдают за панелью, — сотни раз в секунду, пока оператор ведёт руку к
    /// кнопке. Главный поток в это время не успевал разбирать события звонка,
    /// и окно, вызов которого уже забрал другой агент, висело с задержкой.
    private var guardSession: CallGuardSession?

    /// Слежение за курсором. Локальный монитор ловит движения над нашим окном,
    /// глобальный — подход к нему из чужого приложения; без второго честный
    /// оператор, работающий в CRM, выглядел бы как телепортирующийся кликер.
    private var localCursorMonitor: Any?
    private var globalCursorMonitor: Any?

    /// Опрос позиции курсора — страховка к мониторам, а не замена им.
    ///
    /// Мониторы видят движение не всегда. Когда активно само EliteSIP (оператор
    /// только что работал в панели телефона), `mouseMoved` уходит ключевому
    /// окну приложения, а окно входящего ключевым не становится никогда: оно
    /// без рамки. Глобальный монитор чужие события в этот момент не получает,
    /// локальный — не получает свои. Путь курсора оставался нулевым, и честное
    /// нажатие отклонялось. Опрос `NSEvent.mouseLocation` от активности
    /// приложения не зависит вовсе.
    ///
    /// Телепорт курсора опрос не прячет: прыжок в точку — одно перемещение, а
    /// защита требует нескольких.
    private var cursorPollTimer: Timer?

    /// Что показать оператору, если нажатие не принято.
    @Published private(set) var refusal: String?

    /// «Отменён или принят другим менеджером» под шапкой «Вызов снят» — на месте кнопок, пока окно догорает.
    ///
    /// Раздача «звонить всем» живёт около секунды: её забирает первый
    /// нажавший, и у остальных окно просто исчезало — выглядело это как сбой
    /// («появилось и пропало»). Теперь окно говорит, что случилось, и гаснет
    /// само через `noticeDuration`; новый вызов или свой исходящий убирают его
    /// сразу, чтобы оно не мешало принять следующую раздачу.
    @Published private(set) var takenNotice: String?
    static let noticeDuration: TimeInterval = 1.3
    private var noticeTimer: Timer?

    /// Показать пометку вместо кнопок. Принять такой вызов уже нельзя.
    func showTaken(_ message: String) {
        guard panel != nil, takenNotice == nil else { return }
        stopWatchingCursor()
        if let guardSession { lastReport = guardSession.report }
        guardSession = nil
        refusal = nil
        takenNotice = message
        let noticeID = presentationID
        noticeTimer = Timer.scheduledTimer(withTimeInterval: Self.noticeDuration, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard self?.presentationID == noticeID else { return }
                self?.hide()
            }
        }
    }

    /// Убрать догорающую пометку сразу — перед своим исходящим.
    func dismissNotice() {
        if takenNotice != nil { hide() }
    }

    /// Отчёт защиты по текущему вызову. После `hide` остаётся последним, чтобы
    /// его успел прочитать тот, кто разбирает завершение звонка.
    private var lastReport: CallGuardReport?
    private var reportCallID: String?

    func takeReport(for callID: String) -> CallGuardReport? {
        guard reportCallID == callID else { return nil }
        reportCallID = nil
        return lastReport
    }

    private(set) var presentationID: UUID?

    func show(
        callID: String? = nil,
        subject: IncomingCallSubject,
        policy: CallGuardPolicy,
        log: (@MainActor (String) -> Void)? = nil,
        onAnswer: @escaping @MainActor () -> Void,
        onDecline: @escaping @MainActor () -> Void
    ) {
        hide()
        let id = UUID()
        presentationID = id
        reportCallID = callID

        var generator = SystemRandomNumberGenerator()
        let session = CallGuardSession(policy: policy, presentedAt: .now, using: &generator)
        guardSession = session
        lastReport = session.report
        refusal = nil

        // Borderless, а не titled со скрытым заголовком. Со вторым окно рисовало
        // поверх карточки собственную рамку и добавляло сверху полосу заголовка
        // — на экране это выглядело как тёмный прямоугольник вокруг панели и
        // пустая полоса внутри неё.
        let panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: CGSize(width: Theme.Metrics.incomingCallPanelWidth, height: 1)),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )

        panel.isFloatingPanel = true
        panel.level = .floating
        panel.isMovableByWindowBackground = true
        // Окно не должно исчезать, когда оператор уходит в другое приложение —
        // это единственный индикатор того, что кто-то звонит.
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.animationBehavior = .utilityWindow
        // Без этого движения над самим окном до локального монитора не доходят,
        // когда активно EliteSIP. См. `cursorPollTimer`.
        panel.acceptsMouseMovedEvents = true

        // contentViewController, а не contentView: так окно само подгоняется
        // под размер содержимого SwiftUI, и высоту не приходится держать
        // константой, которая расходится с вёрсткой при первом же изменении.
        panel.contentViewController = NSHostingController(
            rootView: IncomingCallView(
                subject: subject,
                challenge: session.challenge,
                isGuarded: policy.isEnabled,
                onAttempt: { [weak self] target in
                    guard let self, self.presentationID == id else { return }
                    self.attempt(target: target, onAnswer: onAnswer)
                },
                onDecline: { [weak self] in
                    guard let self, self.presentationID == id else { return }
                    self.hide()
                    onDecline()
                }
            )
            .environmentObject(self)
        )

        // Размер окна на этот момент — обещание, а не факт, и это стоило
        // случайной позиции целиком.
        //
        // Замер живого окна: сразу после присвоения `contentViewController`
        // рамка становится **нулевой** — 0×0, — и `layoutIfNeeded` окна её не
        // чинит. Настоящий размер окно узнаёт только при показе, то есть уже
        // после того, как позиция выбрана. Для расчёта это значило «окно нулевого
        // размера»: разрешённой оказывалась вся область целиком, и окно вылезало
        // за край ровно на свою ширину и высоту.
        //
        // Размер спрашивается у вёрстки напрямую (`layoutSubtreeIfNeeded` плюс
        // `fittingSize`) и ставится окну до расчёта. Ширина при этом известна и
        // так — окно фиксированной ширины, — но брать её константой мало:
        // ошибка была в обеих осях сразу.
        panel.contentViewController?.view.layoutSubtreeIfNeeded()
        let fitting = panel.contentViewController?.view.fittingSize ?? .zero
        panel.setContentSize(CGSize(
            width: Theme.Metrics.incomingCallPanelWidth,
            height: max(fitting.height, 1)
        ))

        self.policy = policy
        let size = panel.frame.size

        // Место оператора — только без случайной позиции: при ней каждый
        // вызов обязан появиться в новом месте, и сохранённая точка была бы
        // ровно той фиксированной координатой, которую ищет кликер.
        let saved = Self.usesRandomPosition(policy) ? nil : Self.savedOrigin
        let placement = placement(policy: policy, near: saved.map { CGRect(origin: $0, size: size) })
        self.placement = placement

        let origin = saved.map { placement.contained(CGRect(origin: $0, size: size)).origin }
            ?? nextOrigin(forPanelSize: size, placement: placement, policy: policy)
        place(panel, at: origin)

        // До показа, а не после: последний рубеж читает именно это свойство, и
        // изменение размера в момент показа заставало его пустым — то есть
        // рубеж молча пропускал ровно тот случай, ради которого заведён.
        self.panel = panel

        // Последний рубеж: любое изменение размера после размещения возвращает
        // окно внутрь области. Высота приезжает от содержимого и может прийти
        // позже — а окно, которое оператор не видит целиком, это не «мелкий
        // огрех оформления», а непринятый лид.
        resizeObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResizeNotification,
            object: panel,
            queue: .main
        ) { [weak self] _ in
            // Через `Task`, а не `MainActor.assumeIsolated`: тот появился в
            // macOS 13, а срез x86_64 обязан работать на Catalina.
            Task { @MainActor in self?.keepOnScreen() }
        }

        // Перенос оператором. Окно двигается за фон (`isMovableByWindowBackground`)
        // — то есть за любое место, кроме кнопок: нажатие на кнопку переносом
        // не становится, а перенос не принимает и не отклоняет вызов.
        moveObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didMoveNotification,
            object: panel,
            queue: .main
        ) { [weak self, weak panel] _ in
            Task { @MainActor in
                guard let self, let panel, panel === self.panel else { return }
                self.noteMove(of: panel)
            }
        }

        // Именно regardless: обычный orderFront активировал бы приложение.
        guardSession?.markPresented(at: .now)
        panel.orderFrontRegardless()

        // Показ — единственный момент, когда окно точно знает свой размер.
        // Проверка здесь дешевле любого рассуждения о том, успела ли вёрстка.
        keepOnScreen()

        log?(placementSummary(panel: panel, placement: placement))

        startWatchingCursor()
    }

    /// Строка для журнала: где окно оказалось и в какой области его держали.
    ///
    /// Пишется на каждом вызове, потому что случайная позиция — мера защиты, а
    /// не оформление: её поломка не видна ни по одному другому признаку, и
    /// разбирать жалобу «окно уехало» по памяти оператора нечем.
    // не переводится: строка уходит в журнал, а он остаётся техническим.
    private func placementSummary(panel: NSPanel, placement: IncomingCallPlacement) -> String {
        let frame = panel.frame
        let area = placement.bounds
        let fits = area.contains(frame) ? "внутри" : "ВЫШЛО ЗА ОБЛАСТЬ"
        return "окно входящего: рамка \(Self.short(frame)), область \(Self.short(area)) — \(fits)"
    }

    private static func short(_ rect: CGRect) -> String {
        "(\(Int(rect.minX)), \(Int(rect.minY)), \(Int(rect.width))×\(Int(rect.height)))"
    }

    func hide() {
        presentationID = nil
        noticeTimer?.invalidate()
        noticeTimer = nil
        takenNotice = nil
        stopWatchingCursor()
        for observer in [resizeObserver, moveObserver] {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
        resizeObserver = nil
        moveObserver = nil
        placement = nil
        placedOrigin = nil
        policy = nil
        if let guardSession {
            lastReport = guardSession.report
        }
        guardSession = nil
        refusal = nil
        // Без анимации: вызов, который забрал другой агент, должен исчезнуть
        // сразу, а не растворяться под рукой оператора, уже тянущейся к кнопке.
        panel?.animationBehavior = .none
        panel?.orderOut(nil)
        panel = nil
    }

    // MARK: - Защита

    /// Разбирает попытку принять вызов.
    ///
    /// Источник у попытки всегда один — мышь. Клавиатурного приёма нет
    /// намеренно: он не оставлял защите ни одного признака живого человека, ни
    /// пути курсора, ни его отсутствия. «Отклонить» с клавиатуры при этом
    /// работает, то есть отказаться от вызова можно и без мыши.
    private func attempt(
        target: Character,
        onAnswer: @MainActor () -> Void
    ) {
        guard var session = guardSession else { return }

        let attempt = CallGuardAttempt(
            target: target,
            isSynthetic: Self.isCurrentEventSynthetic(),
            at: .now
        )
        let verdict = session.evaluate(attempt: attempt)
        guardSession = session
        lastReport = session.report

        switch verdict {
        case .accepted:
            hide()
            onAnswer()

        case .rejected(let reason):
            // Окно остаётся на месте: скрыть его в ответ на отклонённое
            // нажатие значило бы потерять лид из-за собственной защиты.
            refusal = reason.operatorMessage
        }
    }

    /// Похоже ли текущее событие на программно созданное.
    ///
    /// `CGEventSourceStateID` у настоящего нажатия — состояние комбинированного
    /// сеанса; `CGEvent.post` по умолчанию оставляет частный источник. Признак
    /// подделывается парой строк, поэтому он идёт в телеметрию, а барьером
    /// становится только по явной настройке.
    ///
    /// Два условия, без которых честные нажатия на макбуках периодически
    /// получали «Нажатие не принято»:
    ///
    /// * судится только само нажатие кнопки мыши. Действие кнопки SwiftUI на
    ///   неактивирующей панели не всегда исполняется внутри обработки щелчка, и
    ///   `currentEvent` в этот момент бывал служебным событием AppKit — со
    ///   своим, частным источником;
    /// * настоящим считается и состояние HID-системы, а не только
    ///   комбинированное: щелчок трекпада (особенно касанием) приходит именно
    ///   оттуда.
    private static func isCurrentEventSynthetic() -> Bool? {
        guard let current = NSApp.currentEvent else { return nil }
        let mouseButtonEvents: Set<NSEvent.EventType> = [.leftMouseDown, .leftMouseUp]
        guard mouseButtonEvents.contains(current.type), let event = current.cgEvent else { return nil }

        let stateID = event.getIntegerValueField(.eventSourceStateID)
        let genuine: Set<Int64> = [
            Int64(CGEventSourceStateID.combinedSessionState.rawValue),
            Int64(CGEventSourceStateID.hidSystemState.rawValue),
        ]
        return !genuine.contains(stateID)
    }

    // MARK: - Курсор

    private func startWatchingCursor() {
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged]

        localCursorMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.noteCursor(at: NSEvent.mouseLocation)
            return event
        }
        globalCursorMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] _ in
            self?.noteCursor(at: NSEvent.mouseLocation)
        }

        // Режим `.common`: в `.default` таймер замирает, пока AppKit ведёт
        // нажатие, — ровно в тот момент, когда рука уже у кнопки.
        let timer = Timer(timeInterval: 1.0 / 60.0, repeats: true) { [weak self] _ in
            // Через `Task`, а не `MainActor.assumeIsolated`: тот появился в
            // macOS 13, а срез x86_64 обязан работать на Catalina.
            Task { @MainActor in self?.noteCursor(at: NSEvent.mouseLocation) }
        }
        RunLoop.main.add(timer, forMode: .common)
        cursorPollTimer = timer
    }

    private func stopWatchingCursor() {
        for monitor in [localCursorMonitor, globalCursorMonitor] {
            if let monitor { NSEvent.removeMonitor(monitor) }
        }
        localCursorMonitor = nil
        globalCursorMonitor = nil
        cursorPollTimer?.invalidate()
        cursorPollTimer = nil
    }

    /// Считает только те перемещения, что случились рядом с окном.
    ///
    /// Рядом, а не строго внутри: рука подходит к кнопке снаружи, и обрезать
    /// путь по рамке значит требовать движений уже над самой кнопкой.
    private func noteCursor(at point: CGPoint) {
        guard var session = guardSession, let frame = panel?.frame else { return }
        guard frame.insetBy(dx: -80, dy: -80).contains(point) else { return }

        session.noteCursor(at: point)
        guardSession = session
    }

    // MARK: - Позиционирование

    /// Область, в которой окну разрешено появиться на этом вызове.
    ///
    /// - Parameter frame: рамка, чей монитор нужен, — сохранённое место или
    ///   окно после переноса. Без неё — экран под курсором.
    private func placement(policy: CallGuardPolicy, near frame: CGRect? = nil) -> IncomingCallPlacement {
        let policy = policy.normalized
        let screen = frame.flatMap(Self.screen(holding:)) ?? Self.currentScreen()
        let area = screen.visibleFrame
            .insetBy(dx: policy.screenMargin, dy: policy.screenMargin)
        return IncomingCallPlacement(bounds: area, minimumTravel: policy.minimumTravel)
    }

    /// Монитор рамки, а не курсора; отключённый заменяет ближайший.
    private static func screen(holding frame: CGRect) -> NSScreen? {
        let screens = NSScreen.screens
        return IncomingCallPlacement.screenIndex(for: frame, among: screens.map(\.frame)).map { screens[$0] }
    }

    private static func usesRandomPosition(_ policy: CallGuardPolicy) -> Bool {
        let policy = policy.normalized
        return policy.isEnabled && policy.isRandomPositionEnabled
    }

    /// Ставит окно и помнит, что поставили его мы.
    private func place(_ panel: NSPanel, at origin: CGPoint) {
        placedOrigin = origin
        panel.setFrameOrigin(origin)
        lastOrigin = origin
    }

    /// Окно сдвинулось. Если не нами — это перенос оператором.
    ///
    /// Три следствия, все с Windows 0.1.81:
    ///
    /// * следующий случайный вызов отсчитывает смещение от того места, где
    ///   окно оказалось на самом деле, а не где мы его поставили;
    /// * граница для возврата на экран — монитора, куда окно перенесли: курсор
    ///   и окно теперь там, а прежняя область вытолкнула бы его обратно;
    /// * без случайной позиции место запоминается сразу, на каждом сдвиге, —
    ///   а не по отпусканию мыши: вызов могут принять в следующее же мгновение,
    ///   и `hide` снимает наблюдателя раньше, чем дошло бы любое «потом».
    ///   Закрытое окно сюда уже не попадает, так что позднее уведомление
    ///   место не перепишет.
    private func noteMove(of panel: NSPanel) {
        let origin = panel.frame.origin
        // С допуском в точку: AppKit вправе выровнять дробную случайную точку
        // по пикселям экрана, и своё размещение не должно читаться переносом.
        if let placedOrigin, abs(origin.x - placedOrigin.x) < 1, abs(origin.y - placedOrigin.y) < 1 {
            return
        }
        guard let policy else { return }

        lastOrigin = origin
        placement = placement(policy: policy, near: panel.frame)
        if !Self.usesRandomPosition(policy) {
            Self.savedOrigin = origin
        }
    }

    // MARK: - Место оператора

    /// Ключ места в `UserDefaults`.
    ///
    /// Не в `AppSettings`, и на то две причины. Место — не настройка рабочего
    /// места, а привычка того, кто за ним сидит: ни Spark, ни предустановки, ни
    /// сброс к заводским его трогать не должны. И пока открыто «Управление»,
    /// настройки на диск не пишутся, а «Отменить» откатывает их целиком —
    /// перенос карточки посреди этого пропал бы вместе с откатом.
    ///
    /// Точки — глобальные координаты AppKit, общие для всех мониторов: по ним
    /// же и восстанавливается монитор. Координаты Windows (физические пиксели)
    /// сюда не переносятся — у каждой системы место своё.
    static let savedOriginKey = "EliteSIPIncomingCallOrigin"

    private static var savedOrigin: CGPoint? {
        get {
            guard let pair = UserDefaults.standard.array(forKey: savedOriginKey) as? [Double],
                  pair.count == 2, pair.allSatisfy(\.isFinite)
            else { return nil }
            return CGPoint(x: pair[0], y: pair[1])
        }
        set {
            if let newValue {
                UserDefaults.standard.set([Double(newValue.x), Double(newValue.y)], forKey: savedOriginKey)
            } else {
                UserDefaults.standard.removeObject(forKey: savedOriginKey)
            }
        }
    }

    /// Экран, на котором работает оператор.
    ///
    /// Под курсором, а не «главный»: рабочее место вполне может быть на втором
    /// мониторе, а `NSScreen.main` — это экран с ключевым окном, то есть чаще
    /// всего тот, где стоит CRM, а не тот, куда смотрит человек.
    ///
    /// Поиск идёт не одним `contains`: `CGRect.contains` не считает своими
    /// точки на верхней и правой кромке, а курсор в углу экрана — обычное дело.
    /// Запасной вариант — экран, к которому курсор ближе всего: он всегда
    /// осмысленнее, чем «главный».
    private static func currentScreen() -> NSScreen {
        let cursor = NSEvent.mouseLocation
        let screens = NSScreen.screens

        if let exact = screens.first(where: { $0.frame.contains(cursor) }) {
            return exact
        }
        if let nearest = screens.min(by: {
            distance(from: cursor, to: $0.frame) < distance(from: cursor, to: $1.frame)
        }) {
            return nearest
        }
        return NSScreen.main ?? NSScreen()
    }

    private static func distance(from point: CGPoint, to rect: CGRect) -> CGFloat {
        let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
        let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
        return (dx * dx + dy * dy).squareRoot()
    }

    private func nextOrigin(
        forPanelSize size: CGSize,
        placement: IncomingCallPlacement,
        policy: CallGuardPolicy
    ) -> CGPoint {
        let area = placement.bounds

        // Без случайной позиции сюда приходят, только когда места оператора
        // ещё нет: тогда — середина экрана под курсором.
        guard Self.usesRandomPosition(policy) else {
            return CGPoint(x: area.midX - size.width / 2, y: area.midY - size.height / 2)
        }

        var generator = SystemRandomNumberGenerator()
        return placement.origin(forPanelSize: size, previous: lastOrigin, using: &generator)
    }

    /// Возвращает окно внутрь области, если оно оттуда вылезло.
    ///
    /// Позиция при этом остаётся случайной: рамка не выбирается заново, а
    /// вдвигается обратно ровно на столько, на сколько вылезла. Разбор — в
    /// `IncomingCallPlacement.contained`, здесь только применение.
    private func keepOnScreen() {
        guard let panel, let placement else { return }

        let corrected = placement.contained(panel.frame)
        guard corrected.origin != panel.frame.origin else { return }

        // Запоминаем поправленную точку, а не исходную: следующий вызов обязан
        // отсчитывать смещение от того места, где окно оказалось на самом деле.
        // Место оператора возвратом не переписывается: это наше размещение.
        place(panel, at: corrected.origin)
    }
}
