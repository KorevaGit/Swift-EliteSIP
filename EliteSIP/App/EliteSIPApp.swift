import AppKit
import Combine
import PanelLink
import SwiftUI

/// Точка входа и владелец окон.
///
/// `NSApplicationDelegate`, а не `App` из SwiftUI: протокол `App`, сцена
/// `Window` и `openWindow` появились в macOS 11–13, а срез x86_64 обязан
/// работать на Catalina. Само содержимое окон остаётся общим SwiftUI — оно
/// показывается через `NSHostingController`, и вьюхи об этой замене не знают.
///
/// Три окна, как договорились:
///
/// 1. Панель софтфона — фиксированной ширины, со скрытым заголовком. Свой
///    размер она задаёт себе сама через `WindowAccessor`: при скрытой полосе
///    заголовка рамка выше содержимого, и снаружи эту разницу не угадать.
/// 2. Настройки — отдельное полноценное окно, а не панель `Settings`.
/// 3. Входящий вызов — вообще не окно приложения, а `NSPanel` со своим
///    уровнем и случайной позицией (см. `IncomingCallPanel`).
///
/// Точка входа лежит в `main.swift`, а не в `@main` на этом классе, и это не
/// вкусовщина: `NSApplication.delegate` — слабая ссылка, поэтому делегат,
/// созданный прямо в `@main`, освобождается сразу после
/// `applicationDidFinishLaunching`. Меню при этом остаётся (его держит `NSApp`),
/// а окна исчезают вместе с делегатом — приложение запускается и показывает
/// пустой экран с рабочим меню.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {

    private let model = AppModel()

    private var phoneWindow: NSWindow?
    /// Держит панель первого запуска в правом нижнем углу, пока оператор сам
    /// её не передвинет.
    private var phoneCornerAnchor: CornerAnchor?
    /// Заявка на восстановление в Spark — на один выпуск, см. `MachineRecovery`.
    private let machineRecovery = MachineRecovery()
    private var settingsWindow: NSWindow?

    /// Окно «Управление» — закрытые настройки.
    ///
    /// Отдельное окно, а не вкладки в настройках (решение M7c от 3 августа
    /// 2026). Причина не в раскладке: у закрытой части свой порядок работы —
    /// правки копятся и применяются кнопкой, — и в одном окне с менеджерскими
    /// настройками, которые применяются сразу, это читалось бы как неисправность.
    private var administrationWindow: NSWindow?

    /// Окно «История звонков».
    ///
    /// Своё окно, а не вкладка панели: панель фиксированной ширины и высоты по
    /// решению M0, и список с фильтром в неё влезает только ценой нечитаемых
    /// строк. Менеджерское, без пароля — историю своих же звонков менеджер
    /// смотрит сам, а закрыта в ней только настройка срока хранения.
    private var callHistoryWindow: NSWindow?

    /// Окно живой трассы SIP.
    ///
    /// Своё окно с этапа 5: внутри «Диагностики» трассу нельзя было ни
    /// растянуть под длинные строки, ни оставить открытой на время звонка — а
    /// нужна она ровно тогда.
    private var sipTraceWindow: NSWindow?

    /// Окно первоначальной настройки (этап 9).
    ///
    /// Живёт только на первом запуске и после сброса машины, стоит до панели и
    /// вместо неё. Закрытие крестиком завершает приложение: мастер закрыт
    /// административным пропуском, и обойти его одним щелчком по красной кнопке
    /// значило бы не иметь пропуска вовсе.
    private var firstRunWindow: NSWindow?

    /// Черновик мастера. Ссылка нужна сильная: окно держит вью, а состояние
    /// живёт снаружи — как `administrationRouter` у «Управления».
    private var firstRunFlow: FirstRunFlow?

    /// Значок в строке меню. Заводится при запуске и живёт до выхода.
    private var statusItemController: StatusItemController?

    /// Меню телефона в строке меню и под правой кнопкой значка. Ссылки нужны
    /// сильные: `NSMenu.delegate` слабый, и без них меню перестало бы
    /// обновляться сразу после запуска.
    private var phoneMenuInBar: PhoneMenuController?
    private var phoneMenuInStatusItem: PhoneMenuController?

    /// Автообновление (M7h). Живёт с запуска до выхода: предложение приходит
    /// раз в полчаса и обязано пережить закрытую панель.
    private(set) var updateService: UpdateService?
    private(set) var presetService: PresetService?
    private(set) var machineService: MachineService?

    /// Будильник проверки отзыва. Свой, а не общий с каналом: отзыв
    /// срабатывает ровно с задержкой опроса, и на двухчасовом такте уволенный
    /// сотрудник работал бы ещё два часа после нажатия «отозвать».
    private var revocationTimer: Timer?
    private var wakeObserver: NSObjectProtocol?

    /// Наблюдение за списком линий: предложение обновиться не показывается в
    /// разговоре, а начавшийся звонок закрывает уже открытое.
    private var lineWatch: AnyCancellable?

    /// Заголовок панели «ВАШ НОМЕР …» следует за номером активного профиля.
    private var numberTitleWatch: AnyCancellable?

    /// Слежение за открытым «Управлением» — ради отложенной предустановки.
    private var settingsHoldWatch: AnyCancellable?

    /// Отказ от App Nap на всё время работы.
    ///
    /// Софтфон большую часть дня невидим — только значок в строке меню, — и
    /// macOS усыпляет такое приложение: таймеры склеиваются, приоритет падает,
    /// обработка пришедшего из сети откладывается на секунды. Для звонилки это
    /// значит окно входящего, которое появляется с опозданием и не исчезает,
    /// когда вызов уже забрал другой агент очереди. Сон дисплея и системы
    /// при этом не запрещается.
    /// Удерживает отказ от App Nap и запрет автоматического сна по `SleepPolicy`.
    private var sleepGuard: SleepGuard?
    private var sleepPolicyWatch: AnyCancellable?
    private var sleepPolicyTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Первым делом: отметка сеанса для `X-EliteSIP-Unclean-Exit`.
        SessionHealth.noteLaunch()
        WallpaperStore.shared.settings = model.settings.background
        ClientEventLog.shared.beginSession()
        model.runtimeDiagnostics.start(model: model)
        UpdateService.reportInstalledVersionIfChanged()
        LoginItem.applyDefaultIfNeeded { [model] message in model.append(level: .warning, message: message) }
        sleepGuard = SleepGuard { [model] message in
            model.append(level: .info, message: message)
        }
        startSleepPolicyMonitoring()
        // Тема — до первого окна: иначе панель успевает нарисоваться в
        // системном оформлении и перекрашивается уже на глазах.
        NSApp.appearance = model.settings.appearance.appKitAppearance
        // То же и с корпусом «Управления»: дальше зеркало держит `AppModel`, но
        // первое значение `didSet` не приносит — он срабатывает на изменение, а
        // не на загрузку.
        Theme.Chrome.prefersPlain = model.settings.plainChrome
        #if DEBUG
        // Тот же режим ключом — посмотреть его, не трогая чужие настройки и не
        // перезапуская приложение из «Управления». Ставится в то же зеркало, а
        // не проверяется отдельно внутри `Chrome`: иначе ключ включал бы «не
        // совсем» обычный вариант, и проверяли бы мы не то, что увидит человек.
        //   EliteSIP.app/Contents/MacOS/EliteSIP --legacy-chrome
        if ProcessInfo.processInfo.arguments.contains("--legacy-chrome") {
            Theme.Chrome.prefersPlain = true
        }
        #endif
        #if DEBUG
        // Снимок обеих тем нужен для сверки контраста, а тема — настройка
        // менеджера: без ключа проверяющему пришлось бы лезть в чужие
        // настройки и возвращать их обратно.
        //   EliteSIP.app/Contents/MacOS/EliteSIP --appearance light
        if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--appearance"),
           index + 1 < ProcessInfo.processInfo.arguments.count {
            let name = ProcessInfo.processInfo.arguments[index + 1]
            NSApp.appearance = NSAppearance(named: name == "light" ? .aqua : .darkAqua)
        }
        #endif
        // Каталог устройств — до первого окна и на всё время работы: раздел
        // «Звук» обязан открываться с готовым списком, а не досчитывать его на
        // глазах у человека. См. `AppModel.startWatchingAudioDevices`.
        model.startWatchingAudioDevices()
        makePhoneMenus()
        NSApp.mainMenu = makeMainMenu()
        makeStatusItem()

        // Мастер первоначальной настройки стоит **до** панели и вместо неё:
        // свежая машина иначе открывает панель с пустым добавочным и без единого
        // слова о том, что делать дальше (этап 9).
        #if DEBUG
        // Посмотреть мастер, не стирая настоящие настройки. Показывает окно и
        // ничего не применяет само — применение висит на последней кнопке.
        //   EliteSIP.app/Contents/MacOS/EliteSIP --first-run
        //   EliteSIP.app/Contents/MacOS/EliteSIP --first-run appearance
        //
        // Имя экрана вторым словом — необязательно, но без него до «Оформления»
        // приходится проходить два экрана с вводом, и проверка вёрстки зависит от
        // того, не проскочил ли проверяющий шаг лишним нажатием Enter. Ровно это
        // и случилось 17 августа 2026.
        //
        // Иначе увидеть мастер можно только на машине без файла настроек, то
        // есть удалив рабочую конфигурацию проверяющего. Тот же довод, по
        // которому ключами открываются «Управление» и оба оформления.
        if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--first-run") {
            let name = ProcessInfo.processInfo.arguments.dropFirst(index + 1).first
            showFirstRunWindow(
                startingAt: name.flatMap(FirstRunFlow.Step.init(debugName:)),
                isPreview: true
            )
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        #endif

        // Разовый сброс машин, поднятых старым ключом активации (с 0.1.43).
        // До выбора между мастером и панелью — сброшенная машина уходит в
        // мастер тем же путём, что и свежая. См. AppModel+SparkMigrationReset.
        model.performSparkMigrationResetIfNeeded()

        // Профиль не прочитался, а копии нет: молча открыть пустую машину
        // значило бы потерять единственный след. Окно восстановления даёт
        // собрать архив до того, как что-нибудь перепишет файлы, — как в
        // Windows и Linux 1.0.8. Испорченный файл уже лежит рядом копией.
        if SettingsStore.lostProfile {
            showLostProfileDialog()
        }

        if model.firstRun != .passed {
            // Регистрация во время мастера не поднимается: до экрана «Первый
            // пользователь» подключаться нечем — добавочного нет, — а после него
            // за подключение отвечает живая проверка самого экрана.
            showFirstRunWindow()
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        showPhoneWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        #if DEBUG
        // Снимок «Управления» — по ключу, а не пятью щелчками через панель,
        // настройки и предупреждение на входе. Сверять вид сайдбара приходится
        // каждый раз в обеих темах, и путь до окна дороже самой сверки.
        //   EliteSIP.app/Contents/MacOS/EliteSIP --administration
        //   EliteSIP.app/Contents/MacOS/EliteSIP --administration incoming
        if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--administration") {
            showAdministrationWindow(nil)
            let arguments = ProcessInfo.processInfo.arguments
            if index + 1 < arguments.count, let section = AdministrationSection(rawValue: arguments[index + 1]) {
                administrationRouter?.section = section
            }
        }
        // Замер открытия окон и перемещения панели: EliteSIP --perf [--no-wallpaper]
        if ProcessInfo.processInfo.arguments.contains("--perf") {
            if ProcessInfo.processInfo.arguments.contains("--no-wallpaper") {
                WallpaperStore.shared.settings.isEnabled = false
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { self.runPerfProbe() }
        }
        // Меню значка — для сверки значков: EliteSIP --menu
        if ProcessInfo.processInfo.arguments.contains("--menu"), let menu = phoneMenuInStatusItem?.menu {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                menu.popUp(positioning: nil, at: NSPoint(x: 400, y: 700), in: nil)
            }
        }
        // Вопрос в графитовом оформлении — для сверки: EliteSIP --dialog
        if ProcessInfo.processInfo.arguments.contains("--dialog") {
            let isUpdate = ProcessInfo.processInfo.arguments.contains("update")
            let dialog = isUpdate ? UpdateService.makeOffer(
                installed: "0.1.71",
                available: "1.0.0",
                notes: (try? String(contentsOfFile: "docs/releases/1.0.0.md", encoding: .utf8))
            ) : GraphiteDialogWindow(
                icon: "save",
                title: NSLocalizedString("Настройки изменены", comment: "вопрос при закрытии «Управления»"),
                message: NSLocalizedString(
                    "Правка настроек Spark уведёт машину в оффлайн до «Вернуться в онлайн».",
                    comment: "вопрос при закрытии «Управления»"
                ),
                footnote: NSLocalizedString("Идущий разговор оборвётся.", comment: "последствие перезапуска"),
                buttons: [
                    .init(title: NSLocalizedString("Сохранить", comment: "кнопка"), role: .primary),
                    .init(title: NSLocalizedString("Не сохранять", comment: "кнопка"), role: .normal),
                    .init(title: NSLocalizedString("Отмена", comment: "кнопка"), role: .cancel),
                ]
            )
            debugDialog = dialog
            dialog.window.center()
            dialog.window.makeKeyAndOrderFront(nil)
        }
        // История — для сверки оформления: EliteSIP --history
        if ProcessInfo.processInfo.arguments.contains("--history") {
            showCallHistoryWindow(nil)
        }
        // Настройки на нужном разделе — для сверки оформления:
        //   EliteSIP.app/Contents/MacOS/EliteSIP --settings audio
        if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--settings") {
            showSettingsWindow(nil)
            let arguments = ProcessInfo.processInfo.arguments
            if index + 1 < arguments.count, let section = ManagerSection(rawValue: arguments[index + 1]) {
                settingsRouter?.section = section
            }
        }
        #endif
        #if DEBUG
        // До автоподключения: сетка макросов должна быть на экране с первого
        // кадра, а не появляться после первой записи настроек.
        model.seedDebugMacrosIfNeeded()
        #endif
        #if DEBUG
        // Перезапуск — тем же путём, каким его зовёт кнопка, но без мыши.
        //   EliteSIP.app/Contents/MacOS/EliteSIP --relaunch-in 8
        //
        // Ключ заведён 19 августа 2026 и заслужен: этот путь чинился трижды, и
        // каждый раз «проверка» шла в обход настоящего вызова — через Apple
        // Event, которым выход зовёт `⌘Q`. Разница между ними и оказалась
        // причиной: `NSApp.terminate` из действия алерта до делегата не
        // доходит, а Apple Event доходит. Ключ зовёт именно то, что зовёт
        // кнопка, — `sendAction` по цепочке ответчиков, — и потому ловит ровно
        // тот случай, который трижды проскакивал мимо проверки.
        //
        // Задержка нужна, чтобы приложение успело подняться и зарегистрироваться:
        // выход обязан проверяться на живой регистрации, а не на пустом месте.
        if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--relaunch-in"),
           let seconds = ProcessInfo.processInfo.arguments.dropFirst(index + 1).first,
           let delay = Double(seconds) {
            model.append(level: .debug, message: "отладка: перезапуск через \(seconds) с")
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
                NSApp.sendAction(#selector(AppDelegate.relaunchApplication(_:)), to: nil, from: nil)
            }
        }
        #endif

        // Регистрация поднимается сама: ручного «Подключить» в панели нет.
        model.startAutoConnect()

        startUpdateService()
    }

    /// Завести проверку отзыва, конфигурации и предустановок: раз в пятнадцать
    /// минут, сразу при запуске и после пробуждения.
    ///
    /// При запуске — не оптимизация, а требование: машину увозят выключенной, и
    /// отзыв, выложенный вечером, должен сработать при первом же включении, а
    /// не через четверть часа после начала рабочего дня.
    ///
    /// Предустановки ходят тем же тактом, а не четырёхчасовым тактом обновлений
    /// программы (тот остался как был): номер, пароль и кнопки, правленные в
    /// панели, должны доезжать за четверть часа. После сна — отдельная проверка:
    /// `Timer` не считает время сна, и кнопка, удалённая в панели днём, висела
    /// на закрытом ноутбуке до утра (30 сентября 2026).
    private func startRevocationWatch(_ machines: MachineService, presets: PresetService) {
        revocationTimer?.invalidate()
        revocationTimer = Timer.scheduledTimer(
            withTimeInterval: MachineService.revocationInterval, repeats: true
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                machines.checkRevocation()
                if let self { await self.machineRecovery.check(model: self.model) }
                await self?.model.syncWorkFormat()
                machines.checkConfig()
                machines.checkSupport()
                presets.check()
            }
        }
        Task { @MainActor [weak self] in
            machines.checkRevocation()
            if let self { await self.machineRecovery.check(model: self.model) }
            await self?.model.syncWorkFormat()
            machines.checkConfig()
            machines.checkSupport()
        }

        // Через полминуты с разбросом: сеть поднимается не сразу, а контора
        // открывает крышки в одну и ту же минуту.
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(Double.random(in: 30...60) * 1_000_000_000))
                machines.checkRevocation()
                machines.checkConfig()
                presets.check()
            }
        }
    }

    /// Поднять автообновление и связать его с состоянием линий.
    ///
    /// Отдельным методом, а не строкой в `applicationDidFinishLaunching`:
    /// связей у него четыре, и каждая объясняется отдельно.
    private func startUpdateService() {
        // Линия предустановок заводится первой: её замыкание уходит в цикл
        // проверок, а цикл начинается сразу за `service.start()`.
        let presets = PresetService(
            settings: { [weak self] in self?.model.settings ?? AppSettings.default },
            apply: { [weak self] updated, note in
                guard let self else { return }
                let addressesBefore = self.model.settings.siteAddresses
                self.model.settings = updated
                // Смена адреса АТС в панели обязана доехать до профиля, а не
                // остаться парой в настройках: регистрируется профиль.
                self.model.alignProfileAddress(previous: addressesBefore)
                self.model.persistSettings()
                self.model.append(level: .info, message: "применено с панели: \(note)")
                // Возврат в онлайн переприменяет предустановку — тем же заходом
                // площадка возвращается к закреплённой в Spark.
                self.model.enforceLockedWorkplaceSite()
            },
            // Два повода подождать, и оба объяснены в самой службе: разговор и
            // открытое «Управление» с несохранёнными правками.
            isBlocked: { [weak self] in
                guard let self else { return true }
                return self.model.isInCall || self.model.isHoldingSettingsWrites
            },
            log: { [weak self] message in self?.model.append(level: .info, message: message) }
        )
        presets.report = { [weak self] checking, result in
            self?.model.notePresetCheckState(checking: checking, result: result)
        }
        presets.applyFilter = { [weak self] filter in
            guard let self, !self.model.isHoldingSettingsWrites else { return }
            self.model.settings.callFilter = filter
        }
        presets.applyQueues = { [weak self] queues in
            guard let self else { return }
            // Открытое «Управление» держит снимок настроек, и «Отменить»
            // вернуло бы прежние подписи. Ревизия не записана — заберём
            // следующим тактом.
            guard !self.model.isHoldingSettingsWrites else { return }
            self.model.settings.queues = AppSettings.QueueDirectory(queues: queues.titles.map {
                AppSettings.QueueDirectory.Queue(match: $0.match, title: $0.title)
            })
            self.model.settings.panel.appliedQueuesRevision = queues.revision
            self.model.persistSettings()
            // не переводится: строка журнала
            self.model.append(level: .info,
                              message: "подписи раздач: ревизия \(queues.revision), правил \(queues.titles.count)")
        }
        presets.noteContact = { [weak self] in
            guard let self else { return }
            self.model.settings.panel.lastContactAt = Date()
            self.model.persistSettings()
        }
        presetService = presets

        // Помашинные объекты: своя конфигурация из Spark и свой отзыв.
        //
        // Ключ линии тот же, что у файла предустановок, — панель подписывает
        // всё одним. Второй открытый ключ в Info.plist означал бы второй способ
        // ошибиться, какой из них чей.
        let machines = MachineService(
            publicKey: PresetService.channelPublicKey,
            settings: { [weak self] in self?.model.settings ?? AppSettings.default },
            applyConfig: { [weak self] config in
                // Spark перевёл машину на другую предустановку — её запись
                // забираем сразу, а не через два часа.
                if self?.model.applyMachineConfig(config) == .applied(presetChanged: true) {
                    self?.presetService?.check()
                }
            },
            storeMachineKey: { [weak self] key in
                guard let self else { return }
                self.model.settings.panel.machineKey = key
                self.model.persistSettings()
            },
            reset: { [weak self] revocation in self?.model.resetByRevocation(revocation) },
            log: { [weak self] message in self?.model.append(level: .info, message: message) }
        )
        machines.collectSupport = { [weak self] request in
            Task { @MainActor [weak self] in await self?.model.sendSupportArchive(request) }
        }
        machineService = machines
        model.onWorkFormatConflict = { [weak machines] in machines?.checkConfig() }
        model.refreshMachineConfig = { [weak machines] done in
            guard let machines else { done(); return }
            machines.checkConfig(then: done)
        }
        ClientEventLog.shared.start(
            settings: { [weak self] in self?.model.settings ?? AppSettings.default },
            log: { [weak self] level, message in self?.model.append(level: level, message: message) })
        startRevocationWatch(machines, presets: presets)

        let service = UpdateService(
            isBusy: { [weak self] in self?.model.isInCall ?? true },
            prepareForRestart: { [weak self] done in
                guard let self else { done(); return }
                self.deregisterBeforeRestart(then: done)
            },
            // Скрытую панель показываем: предложение — лист на ней, а лист на
            // невидимом окне никто не видит. Окна нет вовсе (идёт мастер) —
            // `nil`, и сервис покажет предложение отдельным окном.
            hostWindow: { [weak self] in
                guard let self, let window = self.phoneWindow else { return nil }
                if !window.isVisible { self.showPhoneWindow(nil) }
                return window
            },
            announce: { [weak self] version in self?.model.noteUpdateReady(version) },
            reportCheckState: { [weak self] checking, result in
                self?.model.noteUpdateCheckState(checking: checking, result: result)
            },
            alsoCheckPresets: { [weak presets] in
                // Конфигурация и отзыв — свой такт, раз в пятнадцать минут.
                presets?.check()
            },
            log: { [weak self] message in self?.model.append(level: .info, message: message) }
        )
        updateService = service
        service.start()

        // `isInCall` — это `!lines.isEmpty`, тот же признак, которым M6b
        // запрещает отключение профиля в разговоре. Следим за переходами, а не
        // за каждым изменением: предложение убирается один раз на входе в
        // разговор и возвращается один раз на выходе.
        var wasBusy = model.isInCall
        lineWatch = model.$lines
            .receive(on: RunLoop.main)
            .sink { [weak self, weak service] lines in
                guard let service else { return }
                let busy = !lines.isEmpty
                defer { wasBusy = busy }
                guard busy != wasBusy else { return }
                if busy {
                    service.hostBecameBusy()
                } else {
                    service.hostBecameIdle()
                    // Отложенная предустановка ждёт того же конца разговора.
                    presets.hostBecameIdle()
                    // Отложенная конфигурация из Spark ждёт того же.
                    if self?.model.applyPendingConfigIfIdle() == .applied(presetChanged: true) {
                        presets.check()
                    }
                }
            }

        // Второй повод подождать — открытое «Управление». Закрылось, правки
        // легли или откатились — можно применять.
        //
        // Без этого наблюдателя отложенное дождалось бы следующего такта, то
        // есть получаса. Полчаса не беда, но администратор, только что
        // закрывший окно, за это время успевает решить, что правка не доехала.
        var wasHolding = model.isHoldingSettingsWrites
        settingsHoldWatch = model.$isHoldingSettingsWrites
            .receive(on: RunLoop.main)
            .sink { [weak presets] holding in
                defer { wasHolding = holding }
                guard wasHolding, !holding else { return }
                presets?.hostBecameIdle()
            }
    }

    /// Кнопка «Обновить» в панели, между предложениями.
    ///
    /// Через цепочку ответчиков, как и вход в настройки: панель не знает ни об
    /// `UpdateService`, ни о делегате, и знать не должна.
    @objc func installUpdate(_ sender: Any?) {
        updateService?.installNow()
    }

    /// Кнопка «Проверить сейчас» в «Диагностике» → «Сборка».
    @objc func checkForUpdatesNow(_ sender: Any?) {
        updateService?.checkNow()
    }

    /// Спросить канал про настройки прямо сейчас.
    ///
    /// Отдельно от проверки обновлений: при четырёхчасовом такте администратор,
    /// сменивший адрес АТС, не должен ждать четыре часа, чтобы убедиться, что
    /// правка доехала. Раньше, на получасовом такте, это было удобством.
    @objc func checkPresetsNow(_ sender: Any?) {
        presetService?.check()
        machineService?.checkConfig()
    }

    /// «Вернуться в онлайн» — на месте «Проверить настройки сейчас» у машины
    /// в оффлайне. Сразу же спрашивает канал: иначе возврат доехал бы только
    /// через два часа.
    @objc func returnPanelOnline(_ sender: Any?) {
        model.returnPanelOnline()
        checkPresetsNow(sender)
    }

    /// Снять регистрацию перед подменой бандла и позвать продолжение.
    ///
    /// То же, что делает `tearDownAndExit`, минус сам выход: завершать процесс
    /// будет установщик Sparkle, а не мы. Ограничение по времени обязательно —
    /// зависшее снятие регистрации повесило бы установщик, и рабочее место
    /// осталось бы с наполовину заменённым приложением.
    /// Снять регистрацию, но ждать этого не дольше `seconds`.
    ///
    /// Гонка двух задач, а не отмена одной. До 17 октября 2026 здесь стояло
    /// `teardown.cancel()` по таймеру и следом `await teardown.value` — и предел
    /// не работал: отмена не доходит до `agent.stop()` (внутри несвязанные
    /// задачи, `hangUp()` и остановка транзакций), а `value` всё равно ждёт
    /// конца. Без ответа АТС на BYE выход и установка обновления стояли
    /// десятки секунд. Теперь по истечении срока мы просто идём дальше, а
    /// снятие доделывает что успеет, пока процесс жив.
    private func disconnectAtMost(seconds: Double) async {
        @MainActor final class Once {
            var continuation: CheckedContinuation<Void, Never>?
            func finish() {
                continuation?.resume()
                continuation = nil
            }
        }
        let once = Once()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            once.continuation = continuation
            Task { @MainActor in
                await self.model.disconnect(force: true)
                once.finish()
            }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                once.finish()
            }
        }
    }

    private func deregisterBeforeRestart(then done: @escaping () -> Void) {
        // не переводится: причина завершения для журнала Spark
        ClientEventLog.shared.noteShutdown("установка обновления")
        Task { @MainActor in
            await self.disconnectAtMost(seconds: 2)
            self.model.append(level: .info, message: "обновление: регистрация снята, ставим")
            await ClientEventLog.shared.finishSession()
            UserDefaults.standard.synchronize()
            SessionHealth.noteCleanExit()
            done()
        }
    }

    /// Закрытая панель приложение не завершает: софтфон обязан оставаться на
    /// линии и принимать вызовы, даже когда оператор убрал окно с глаз.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    /// Выход уже решён и идёт: спрашивать второй раз не о чем.
    private var isTearingDown = false

    /// Перезапуск уже затеян: ждущий потомок заведён, второго не надо.
    private var isRelaunching = false

    /// Выход снимает регистрацию и закрывает диалоги, пока транспорт жив.
    ///
    /// Без этого сервер держит и привязку пира, и разговор до истечения сроков:
    /// оператор вышел, а очередь продолжает считать его на линии и раздавать ему
    /// лиды. Отключение здесь принудительное — в разговоре обычная кнопка
    /// «Отключить» недоступна (M6b), и выход остаётся единственной дорогой,
    /// поэтому он спрашивает подтверждение, а не рвёт разговор молча.
    ///
    /// **Дальше решение исполняем сами, а не через AppKit.** Это третья попытка
    /// за 19 августа 2026, и предыдущие две записаны здесь, потому что обе
    /// выглядели правильно:
    ///
    /// 1. `.terminateLater` с ответом `reply(toApplicationShouldTerminate:)` из
    ///    `Task` — как написано у Apple. Не работает: `.terminateLater` уводит
    ///    AppKit во вложенный цикл событий внутри `_shouldTerminate` (`sample`
    ///    показал `ReceiveNextEventCommon`), а тот ждёт события и главную
    ///    очередь GCD не разбирает — ответ оттуда не приходит никогда. Полтора
    ///    месяца это скрывал посторонний шум: мышь под рукой у `⌘Q` и второй
    ///    экземпляр, который перезапуск поднимал рядом.
    /// 2. `.terminateCancel` и повторный `NSApp.terminate` после отключения.
    ///    Вложенного цикла больше нет — и на живой машине это сработало **один
    ///    раз из четырёх**: `sample` показывал обычный цикл, четыре ждущих
    ///    потомка от четырёх нажатий и продолжающиеся keep-alive, то есть
    ///    отключение не начиналось вовсе. Почему `terminate:` в этом состоянии
    ///    до делегата не доходит, выяснить не удалось.
    ///
    /// Общее у обеих попыток одно: выход зависел от того, что AppKit сделает с
    /// нашим намерением дальше. Поэтому теперь он не зависит. Делегат отвечает
    /// «отказ» — только чтобы вернуть управление, — а всё остальное делает
    /// `tearDownAndExit()`: снимает регистрацию и завершает процесс сам.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Второй заход, пока идёт первый: решение уже принято.
        if isTearingDown { return .terminateCancel }

        // Выключение, перезагрузка и выход из сеанса не спрашивают: модальный
        // вопрос держал бы выключение Mac, пока человек не подойдёт. Звонок
        // завершается, регистрация снимается, и процесс уходит не позже чем
        // через четыре секунды, даже если штатный выход завис, — как в Linux.
        let endsSession = Self.quitEndsSession()
        if endsSession {
            DispatchQueue.global().asyncAfter(deadline: .now() + 4) { exit(0) }
        }

        if model.isInCall, !endsSession {
            let dialog = GraphiteDialogWindow(
                icon: "phone-off",
                title: NSLocalizedString("Идёт разговор", comment: "вопрос при выходе во время разговора"),
                message: NSLocalizedString(
                    "Выход завершит его и снимет регистрацию.",
                    comment: "вопрос при выходе во время разговора"
                ),
                buttons: [
                    .init(title: NSLocalizedString("Завершить и выйти", comment: "кнопка выхода во время разговора"), role: .destructive),
                    .init(title: NSLocalizedString("Отмена", comment: "кнопка"), role: .cancel),
                ]
            )
            guard dialog.runModal() == .alertFirstButtonReturn else {
                // Признак не поднимаем: передумали — значит выхода не было
                // вовсе, и следующий `⌘Q` обязан спросить заново.
                return .terminateCancel
            }
        }

        isTearingDown = true
        Task { @MainActor in await tearDownAndExit() }
        return .terminateCancel
    }

    /// Снять регистрацию и завершить процесс.
    ///
    /// **Почему `exit`, а не `NSApp.terminate`.** Разбор — в
    /// `applicationShouldTerminate`: к этому месту решение уже принято, а
    /// довести его до конца средствами AppKit надёжно не выходит. Терять при
    /// этом нечего: настройки пишутся на диск самой правкой (`persistSettings`),
    /// журнал — построчно, а `applicationWillTerminate` в приложении нет вовсе.
    /// Кадры окон лежат в `UserDefaults` и дописываются лениво, поэтому
    /// сбрасываются здесь руками — тем же способом, что кадр мастера в
    /// `relaunchApplication`.
    ///
    /// **Ожидание ограничено.** Снятие регистрации — вежливость к серверу, а не
    /// условие выхода: не ответит он за две секунды, отпустит по сроку сам.
    /// Выход, который может не состояться из-за сети, — это ровно та поломка, от
    /// которой лечит весь этот метод.
    private func showLostProfileDialog() {
        let dialog = GraphiteDialogWindow(
            icon: "triangle-alert",
            title: NSLocalizedString("Профиль не удалось восстановить", comment: "окно восстановления профиля"),
            message: NSLocalizedString(
                "Файл настроек повреждён, резервной копии нет. Соберите архив для техподдержки — по нему привязку можно вернуть. Повреждённый файл сохранён рядом.",
                comment: "окно восстановления профиля"
            ),
            buttons: [
                .init(title: NSLocalizedString("Собрать архив", comment: "окно восстановления профиля"), role: .primary),
                .init(title: NSLocalizedString("Продолжить", comment: "окно восстановления профиля"), role: .cancel),
            ]
        )
        guard dialog.runModal() == .alertFirstButtonReturn else { return }
        Task { @MainActor [model] in
            if let url = try? await model.makeSupportArchive() {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    /// Пришёл ли выход от системы: выключение, перезагрузка или выход из
    /// сеанса. Причину несёт Apple Event выхода (`kAEQuitReason`).
    private static func quitEndsSession() -> Bool {
        guard let event = NSAppleEventManager.shared().currentAppleEvent,
              event.eventClass == kCoreEventClass, event.eventID == kAEQuitApplication,
              let reason = event.attributeDescriptor(forKeyword: kAEQuitReason)?.enumCodeValue
        else { return false }
        return [kAEShutDown, kAERestart, kAEReallyLogOut, kAELogOut].map { OSType($0) }.contains(reason)
    }

    @MainActor
    private func startSleepPolicyMonitoring() {
        // CombineLatest получает новые значения прямо из события (Published шлёт на willSet).
        sleepPolicyWatch = Publishers.CombineLatest3(
            model.$isOfflineByChoice,
            model.$registration,
            model.$settings.map { ($0.panel.mode, $0.panel.sleepPolicy) }
        ).sink { [weak self] offlineByChoice, registration, panel in
            self?.applySleepPolicy(offlineByChoice: offlineByChoice, registered: registration.isRegistered,
                                   mode: panel.0, policy: panel.1)
        }
        // Раз в 15 секунд перепроверяем границы `work_hours`.
        sleepPolicyTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.applySleepPolicy(offlineByChoice: self.model.isOfflineByChoice,
                                      registered: self.model.registration.isRegistered,
                                      mode: self.model.settings.panel.mode,
                                      policy: self.model.settings.panel.sleepPolicy)
            }
        }
    }

    private func applySleepPolicy(offlineByChoice: Bool, registered: Bool,
                                  mode: AppSettings.PanelSettings.Mode, policy: SleepPolicy?) {
        let active = mode == .managed ? policy : nil
        let hold = if let active, active.isValid {
            active.shouldHold(offlineByChoice: offlineByChoice, registered: registered)
        } else {
            !offlineByChoice
        }
        sleepGuard?.update(hold: hold)
    }

    private func tearDownAndExit() async {
        sleepPolicyTimer?.invalidate()
        sleepPolicyTimer = nil
        sleepPolicyWatch = nil
        sleepGuard?.stop()
        sleepGuard = nil
        model.append(level: .info, message: "выход: снимаем регистрацию")
        // не переводится: причина завершения для журнала Spark
        ClientEventLog.shared.noteShutdown("выход из приложения")

        await self.disconnectAtMost(seconds: 2)

        model.append(level: .info, message: "выход")
        await ClientEventLog.shared.finishSession()
        UserDefaults.standard.synchronize()
        SessionHealth.noteCleanExit()
        exit(0)
    }

    /// Двойной щелчок по файлу `.elitesip`.
    ///
    /// **Сам по себе файл ничего не меняет, и это главное здесь.** Конфигурация
    /// несёт добавочный и пароль, предустановка — настройки рабочего места
    /// целиком; применять такое по щелчку в Finder значило бы завести путь в
    /// закрытые настройки в обход административного пароля. Поэтому:
    ///
    /// - мастер открыт — файл едет в него, там пропуск и так спрашивают;
    /// - мастера нет — приложение говорит, что это за файл и где его принимают.
    ///   Дальше человек идёт обычной дорогой, через «Управление» с паролем.
    /// Двойной щелчок по файлу больше не открывает ничего.
    ///
    /// Документов EliteSIP не существует: файл конфигурации и файл
    /// предустановки убраны 25 августа 2026 вместе со всей дорогой «настройки
    /// в локальном артефакте». Обработчик оставлен пустым намеренно — система
    /// зовёт его по типу файла, зарегистрированному в Info.plist, и молчаливое
    /// ничего лучше отсутствующего метода, пока тип не вычищен из бандла.
    func application(_ application: NSApplication, open urls: [URL]) {}

    /// Короткое сообщение о файле. `NSAlert`, а не строка в окне: окна может не
    /// быть вовсе — приложение живёт в строке меню.
    private func report(_ message: String) {
        let alert = NSAlert()
        alert.messageText = NSLocalizedString("Файл EliteSIP", comment: "заголовок сообщения о файле")
        alert.informativeText = message
        alert.addButton(withTitle: NSLocalizedString("Понятно", comment: "кнопка"))
        alert.runModal()
    }

    /// Клик по иконке в доке возвращает панель — иначе закрытое окно уже ничем
    /// не открыть: пункт «Новый» из меню убран.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showPhoneWindow(nil) }
        return true
    }

    // MARK: - Меню телефона

    /// Что умеет меню телефона — одинаково для обоих его мест.
    private func phoneMenuActions() -> PhoneMenuController.Actions {
        PhoneMenuController.Actions(
            isPanelVisible: { [weak self] in self?.phoneWindow?.isVisible == true },
            togglePanel: { [weak self] in self?.togglePhoneWindow(nil) },
            showHistory: { [weak self] in self?.showCallHistoryWindow(nil) },
            showSettings: { [weak self] in self?.showSettingsWindow(nil) },
            toggleOffline: { [weak self] in self?.toggleOffline() }
        )
    }

    /// Меню телефона заводится дважды одним кодом: заголовком в строке меню и
    /// под правой кнопкой значка.
    ///
    /// Два экземпляра, а не один на два места: `NSMenu` нельзя показать в двух
    /// местах одновременно, и разница в составе всё равно есть — «Завершить»
    /// нужен только значку (в строке меню он стоит в меню приложения).
    private func makePhoneMenus() {
        phoneMenuInBar = PhoneMenuController(
            title: NSLocalizedString("Телефон", comment: "меню приложения"),
            model: model,
            actions: phoneMenuActions(),
            showsQuit: false
        )
        phoneMenuInStatusItem = PhoneMenuController(
            title: "EliteSIP",
            model: model,
            actions: phoneMenuActions(),
            showsQuit: true
        )
    }

    // MARK: - Значок в строке меню

    private func makeStatusItem() {
        guard let menu = phoneMenuInStatusItem?.menu else { return }

        statusItemController = StatusItemController(
            model: model,
            menu: menu,
            onLeftClick: { [weak self] in self?.togglePhoneWindow(nil) }
        )
    }

    /// Уход с линии и возврат — то же, что пункт в капсуле панели.
    ///
    /// Возврат идёт через активный профиль, а не через «просто подключиться»:
    /// `goOnline` отвечает на «под каким номером работать», и другого ответа у
    /// значка нет — списка профилей в его меню нет намеренно.
    private func toggleOffline() {
        Task { @MainActor in
            if model.isOfflineByChoice {
                await model.goOnline(profile: model.activeProfileID)
            } else {
                await model.goOffline()
            }
        }
    }

    // MARK: - Форма приложения

    /// Приложение **всегда обычное**: иконка в Dock и настоящая строка меню.
    ///
    /// До 17 августа 2026 форма зависела от окон: панель на экране — `.regular`,
    /// закрыли всё — `.accessory`, то есть приложение сворачивалось в значок в
    /// строке меню. Это решение этапа 6, и отменил его заказчик по причине,
    /// которую с одного монитора не увидеть: **значков в строке меню у него
    /// столько, что нашего там не найти.** Значок был единственной дорогой к
    /// закрытой панели — то есть дорога была невидимой, а телефон при этом
    /// оставался на линии и принимал звонки.
    ///
    /// Иконка в Dock решает это без выбора и без настройки: она видна всегда, и
    /// щелчок по ней возвращает панель (`applicationShouldHandleReopen`).
    ///
    /// Значок в строке меню при этом остаётся — он показывает состояние
    /// регистрации и разговора, и у кого строка меню посвободнее, тот им и
    /// пользуется. `LSUIElement` в `Info.plist` по-прежнему не ставится: он задал
    /// бы стартовую политику, а стартуем мы обычным приложением.
    ///
    /// Метод оставлен вызываемым из мест показа окон, хотя теперь только
    /// подтверждает форму: сокращать его до «сделать один раз при запуске»
    /// значило бы разложить одно решение по десятку мест.
    private func updateActivationPolicy() {
        guard NSApp.activationPolicy() != .regular else { return }
        NSApp.setActivationPolicy(.regular)
        // Переход в обычное приложение не выводит его вперёд сам: без этого окно
        // открывается за чужим, и человек, нажавший «Настройки», видит прежнюю
        // программу.
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Окна

    /// Левый щелчок по значку.
    ///
    /// Переключатель считает не «открыта ли панель», а «видно ли её»:
    /// заслонённая чужим окном панель сперва выходит вперёд и прячется только
    /// следующим щелчком. Иначе человек, у которого панель лежит под браузером,
    /// жмёт значок — и панель исчезает, то есть кнопка «показать» её спрятала.
    @objc private func togglePhoneWindow(_ sender: Any?) {
        guard let phoneWindow, phoneWindow.isVisible else {
            showPhoneWindow(nil)
            return
        }

        if NSApp.isActive, phoneWindow.isKeyWindow {
            phoneWindow.close()
        } else {
            NSApp.activate(ignoringOtherApps: true)
            phoneWindow.bringBack()
        }
    }

    @objc func showPhoneWindow(_ sender: Any?) {
        // Форма приложения пересчитывается на выходе, на всех путях сразу:
        // у методов показа есть ранние возвраты, и вызов в конце тела
        // пропустил бы как раз тот случай, когда окно уже заведено.
        defer { updateActivationPolicy() }

        if let phoneWindow {
            phoneWindow.bringBack()
            return
        }

        let window = NSWindow(
            contentRect: CGRect(
                origin: .zero,
                size: CGSize(width: Theme.Metrics.panelInitialWidth, height: Theme.Metrics.panelInitialHeight)
            ),
            // `.resizable` — с 14 сентября 2026: оператор растягивает панель
            // сам, и растут у неё клавиши и кнопки, а не пустое место. Меньше
            // содержимого окно не сделать: наименьшую высоту ставит вёрстка
            // (`PanelHeight` → `minSize`), наименьшая ширина — `panelWidth`.
            //
            // `.fullSizeContentView` обязателен вместе с прозрачным окном:
            // без него содержимое начинается под полосой заголовка, а сама
            // полоса остаётся без фона — светофор и название повисают над
            // рабочим столом, оторванные от панели. С ним поверхность панели
            // идёт под полосу, и стекло получается сплошным.
            // Без `.miniaturizable`: свёрнутая в Dock панель — всё ещё
            // открытое окно, то есть иконка из Dock не уходит. Рядом оказались
            // бы два похожих жеста с разным результатом — «свернуть» и
            // «закрыть, уйдя в строку меню», — и разницу человек узнавал бы
            // только опытом. Убрана жёлтая, а не красная: у панели остаётся
            // ровно один способ убраться с глаз, и он же сворачивает
            // приложение в строку меню.
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: Theme.Metrics.panelWidth, height: Theme.Metrics.panelInitialHeight)
        // Зелёная кнопка остаётся выключенной, как была до растягивания. С
        // `.resizable` она ожила бы и развернула телефон на весь экран поверх
        // CRM — жест, которого у панели быть не должно; нужный размер оператор
        // задаёт краем окна.
        window.standardWindowButton(.zoomButton)?.isEnabled = false
        // Название рисует окно. Своё, нарисованное вёрсткой, отсюда убрано:
        // системное никто не отключал, и два одинаковых заголовка лежали друг
        // на друге со сдвигом.
        //
        // «Экран вызова», а не «EliteSIP»: имя приложения и так стоит в меню, а
        // окон у него несколько, и заголовок должен отвечать на «какое это
        // окно», а не повторять, чьё оно.
        //
        // С Windows-клиентом 1.0.2 — «ВАШ НОМЕР …»: оператор с двумя профилями
        // или после смены номера в Spark первым делом спрашивает, под каким
        // номером он сейчас на линии. Без номера — прежнее название окна.
        numberTitleWatch = model.$settings
            .map(\.account.username)
            .removeDuplicates()
            .sink { [weak window] number in
                window?.title = number.isEmpty
                    ? NSLocalizedString("Экран вызова", comment: "заголовок окна панели")
                    : String(
                        format: NSLocalizedString("ВАШ НОМЕР %@", comment: "заголовок окна панели с номером"),
                        number
                    )
            }
        window.titlebarAppearsTransparent = true

        // Без этой пары никакая прозрачность не работает: под материалом
        // окажется непрозрачный фон самого окна, и размывать `.behindWindow`
        // будет нечего.
        window.isOpaque = false
        window.backgroundColor = .clear

        window.isReleasedWhenClosed = false
        let panelController = NSHostingController(rootView: withEnvironment(PhonePanelView()))
        if #available(macOS 13.0, *) {
            // Контроллер не подгоняет окно под содержимое, и это не мелочь.
            //
            // С `.preferredContentSize` (значение по умолчанию с macOS 13)
            // AppKit берёт идеальную высоту SwiftUI и считает по ней **рамку**
            // окна — то есть прибавляет полосу заголовка. Панель эту полосу уже
            // учла сама: `titleBar` держит под неё место, потому что содержимое
            // при `.fullSizeContentView` идёт под ней. В сумме окно выходило
            // ровно на высоту полосы больше содержимого, и под кнопкой звонка
            // оставалась пустая полоса — на macOS 26 её видно, на Big Sur нет,
            // потому что там `sizingOptions` не существует вовсе.
            //
            // Высоту окну задаёт `PanelHeight` — по замеру содержимого, одним
            // числом и без чужих прибавок.
            panelController.sizingOptions = []
        }
        window.contentViewController = panelController


        // Уровень окна задаёт вёрстка (`WindowLevel`): поверх чужих окон панель
        // нужна в разговоре, а в покое она обычное окно. Здесь только
        // поведение, которое от состояния не зависит: без
        // `.fullScreenAuxiliary` плавающее окно либо исчезает при переходе в
        // полный экран, либо выкидывает из него.
        window.collectionBehavior = [.fullScreenAuxiliary, .managed]

        // Размер задаётся до центрирования, а не после: `NSHostingController`
        // подгоняет окно под содержимое, и `center()` посчитал бы середину для
        // той, промежуточной величины. Панель после этого встаёт по своему
        // размеру (`WindowAccessor`), сохраняя верхний левый угол, — и уезжает
        // от центра ровно на разницу.
        window.setFrame(
            CGRect(
                origin: .zero,
                size: CGSize(width: Theme.Metrics.panelInitialWidth, height: Theme.Metrics.panelInitialHeight)
            ),
            display: false
        )
        let restored = restoreFrame(
            of: window,
            autosaveName: Self.phoneWindowAutosaveName,
            defaultContentSize: CGSize(
                width: Theme.Metrics.panelInitialWidth,
                height: Theme.Metrics.panelInitialHeight
            ),
            restoresHeight: false
        )
        // Высоту — ту, что держит панель, а не ту, что вернуло восстановление:
        // см. `PanelHeightView.settle`.
        PanelHeightView.settle(window)
        // Первый запуск — справа внизу экрана, как в Windows-клиенте: там
        // панель не закрывает CRM, которая занимает середину.
        if !restored { phoneCornerAnchor = CornerAnchor(window: window) }

        phoneWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    // MARK: - Первоначальная настройка

    /// Показывает мастер. Кадр не запоминается: окно одноразовое, и «там, где
    /// оставили» у него не бывает.
    /// - Parameter startingAt: с какого экрана открыть. Только для отладочного
    ///   ключа `--first-run`; в обычной работе экран выбирает признак в настройках.
    /// - Parameter isPreview: открыть, ничего не применяя. Только для отладочного
    ///   ключа: он открывает мастер на рабочей машине, где применять нечего и
    ///   опасно.
    private func showFirstRunWindow(
        startingAt debugStep: FirstRunFlow.Step? = nil,
        isPreview: Bool = false
    ) {
        defer { updateActivationPolicy() }

        if let firstRunWindow {
            firstRunWindow.makeKeyAndOrderFront(nil)
            return
        }

        let flow = FirstRunFlow(isPreview: isPreview)
        // Язык уже выбран и применён перезапуском — мастер продолжается со
        // второго экрана, на выбранном языке.
        if model.firstRun == .languageChosen { flow.step = .firstUser }
        if let debugStep { flow.step = debugStep }
        firstRunFlow = flow

        let window = NSWindow(
            contentRect: CGRect(
                origin: .zero,
                size: CGSize(
                    width: Theme.Metrics.firstRunWidth,
                    height: Theme.Metrics.firstRunHeight
                )
            ),
            // Ни `.resizable`, ни `.miniaturizable`: размер один на все пять
            // экранов, а свернуть мастер в Dock значило бы спрятать единственное
            // окно приложения, которое нельзя обойти.
            //
            // `.fullSizeContentView` обязателен вместе с прозрачным окном — та же
            // ловушка, что у панели, и живой снимок 17 августа 2026 в неё
            // угодил: без него содержимое начинается под полосой заголовка, сама
            // полоса остаётся без фона, и светофор повисает над рабочим столом,
            // оторванный от окна.
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = NSLocalizedString("Настройка EliteSIP", comment: "заголовок окна первого запуска")
        window.collectionBehavior.insert(.fullScreenNone)
        // Полоса заголовка без своего фона и без названия: у окна знакомства
        // содержимое начинается от самого верха, и подпись «Настройка EliteSIP»
        // над короной повторяла бы то, что корона и говорит. Название остаётся у
        // окна — оно нужно ⌘Tab и Mission Control.
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        // Пара обязательна вместе с материалом `.behindWindow`: иначе под ним
        // окажется непрозрачный фон окна, и размывать материалу будет нечего.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(
            rootView: withEnvironment(WallpaperHost { FirstRunWindowView(flow: flow) })
        )
        // Размер — **до** восстановления кадра, а не после.
        //
        // Тот же урок, что записан у панели, и повторённый здесь в обратном
        // порядке. `NSHostingController` подгоняет окно под содержимое не сразу, а
        // следующим проходом раскладки: в момент `setFrameUsingName` окно ещё
        // нулевого размера, и восстановление кадра ложится в никуда — замер
        // 17 августа 2026 дал `restored=true frame=(684, 5, 0, 0)`, а настоящий
        // размер приезжал асинхронно, уже на главном мониторе. Снаружи это
        // выглядело как «окно прыгает после переключения языка», и двух попыток
        // починить это сохранением кадра не хватило: сохранялся-то он верно.
        window.setContentSize(
            CGSize(width: Theme.Metrics.firstRunWidth, height: Theme.Metrics.firstRunHeight)
        )

        // Кадр запоминается, хотя окно одноразовое: мастер перезапускает
        // приложение сам — после выбора языка, — и без этого окно возвращалось не
        // туда, где стояло. На одном экране незаметно, на двух перепрыгивает на
        // другой монитор посреди настройки.
        restoreFrame(
            of: window,
            autosaveName: Self.firstRunWindowAutosaveName,
            defaultContentSize: CGSize(
                width: Theme.Metrics.firstRunWidth,
                height: Theme.Metrics.firstRunHeight
            )
        )
        window.delegate = self

        firstRunWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    /// Сброс машины: закрыть всё и позвать мастер.
    ///
    /// Не `private`: зовётся из `AppModel.resetMachine` через цепочку ответчиков —
    /// окнами владеет делегат, а модель о них не знает.
    ///
    /// Окна закрываются все, и это не уборка для красоты. «Управление», из
    /// которого сброс и запустили, осталось бы стоять над машиной без настроек;
    /// панель показывала бы пустой добавочный; история — только что стёртый
    /// список. Мастер при этом обязан быть единственным окном: он закрыт
    /// пропуском, и оставить рядом открытую дверь в настройки значит его обойти.
    @objc func showFirstRunAfterReset(_ sender: Any?) {
        // Черновик уже закрыт самим сбросом, поэтому вопросов о несохранённом
        // здесь не задаём: решение принято, и спрашивать о правках, которых
        // больше нет, — пугать без причины.
        for window in [administrationWindow, settingsWindow, callHistoryWindow, sipTraceWindow, phoneWindow] {
            guard let window else { continue }
            window.delegate = nil
            window.close()
        }
        administrationWindow = nil
        administrationRouter = nil
        settingsWindow = nil
        settingsRouter = nil
        callHistoryWindow = nil
        sipTraceWindow = nil
        phoneWindow = nil

        showFirstRunWindow()
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Финал мастера: закрыть окно и открыть панель.
    ///
    /// Не `private`: зовётся из SwiftUI через цепочку ответчиков, как открытие
    /// настроек и истории. Ссылка гасится **до** `close()` — иначе
    /// `windowWillClose` принял бы этот путь за закрытие крестиком и завершил
    /// приложение вместо того, чтобы показать панель.
    @objc func finishFirstRunWindow(_ sender: Any?) {
        // Куда встанет панель. Запоминается **до** закрытия мастера: панель
        // обязана появиться там, где человек только что смотрел на окно
        // настройки, а не в центре главного монитора. На одном экране разницы
        // нет; на трёх панель возникала на другом мониторе, и первое, что делал
        // человек после настройки, — искал телефон глазами.
        let wizardFrame = firstRunWindow?.frame

        if let firstRunWindow {
            self.firstRunWindow = nil
            firstRunWindow.delegate = nil
            firstRunWindow.close()
        }
        firstRunFlow = nil

        showPhoneWindow(nil)
        if let wizardFrame, let panel = phoneWindow {
            place(panel, atCenterOf: wizardFrame)
        }
        NSApp.activate(ignoringOtherApps: true)
        model.startAutoConnect()
    }

    /// Ставит окно по центру чужого кадра, не выпуская за пределы экрана.
    ///
    /// Панель узкая и высокая, мастер — почти квадратный, поэтому совпадает не
    /// угол, а центр: иначе панель уезжала бы вниз-вправо от того места, куда
    /// человек смотрел.
    private func place(_ window: NSWindow, atCenterOf frame: NSRect) {
        var origin = NSPoint(
            x: frame.midX - window.frame.width / 2,
            y: frame.midY - window.frame.height / 2
        )
        // Экран берётся тот, на котором стоял мастер, а не главный: в этом весь
        // смысл переноса.
        if let visible = NSScreen.screens.first(where: { $0.frame.intersects(frame) })?.visibleFrame {
            origin.x = min(max(origin.x, visible.minX), visible.maxX - window.frame.width)
            origin.y = min(max(origin.y, visible.minY), visible.maxY - window.frame.height)
        }
        window.setFrameOrigin(origin)
    }

    /// Имя, под которым AppKit хранит кадр панели между запусками.
    private static let phoneWindowAutosaveName = "EliteSIPPhonePanel"
    /// То же для окна «Управление».
    private static let administrationWindowAutosaveName = "EliteSIPAdministration"
    /// То же для окна настроек. Появилось вместе с боковым списком: до него
    /// окно было фиксированной ширины и высоты по содержимому — запоминать было
    /// нечего.
    private static let settingsWindowAutosaveName = "EliteSIPSettings"
    /// То же для окна мастера: он перезапускает приложение сам и обязан вернуться
    /// туда, где стоял.
    private static let firstRunWindowAutosaveName = "EliteSIPFirstRun"

    /// Возвращает окно туда, где его оставили.
    ///
    /// Место оператор выбирает один раз, а центр экрана — это место, выбранное
    /// за него. Хранит кадр AppKit сам, от нас нужно только имя, размер по
    /// умолчанию для первого запуска и проверка на исчезнувший монитор.
    ///
    /// Панели важна только позиция: высоту она считает сама из числа макросов и
    /// ставит окну через `PanelHeight`. «Управлению» важны обе величины —
    /// разделы просят от 245 до 730 точек высоты, угодить всем одним числом
    /// нельзя, и последнее слово остаётся за человеком.
    /// - Parameter restoresHeight: брать ли из сохранённого кадра высоту.
    ///   Панели — не брать: высоту она считает по содержимому и задаёт сама
    ///   (`PanelHeight`). Сохранённый кадр приезжает **после** этого расчёта, и
    ///   с ним панель наследовала высоту, посчитанную прошлой версией
    ///   приложения, — под кнопкой звонка оставалась пустая полоса, которую
    ///   ничем нельзя было убрать. Нашёл живой прогон 20 августа 2026.
    @discardableResult
    private func restoreFrame(
        of window: NSWindow,
        autosaveName: String,
        defaultContentSize: CGSize,
        restoresHeight: Bool = true
    ) -> Bool {
        let ownHeight = window.frame.height
        let restored = window.setFrameUsingName(autosaveName)
        window.setFrameAutosaveName(autosaveName)

        if restored, !restoresHeight, abs(window.frame.height - ownHeight) > 0.5 {
            // Верхний левый угол на месте: панель растёт вниз, и восстановленная
            // позиция обязана остаться той же, куда её поставил оператор.
            let frame = window.frame
            window.setFrame(
                CGRect(x: frame.minX, y: frame.maxY - ownHeight, width: frame.width, height: ownHeight),
                display: false
            )
        }

        // Сохранённый кадр мог остаться от внешнего монитора, которого сейчас
        // нет: ноутбук отключили от дока, и окно уехало за пределы
        // единственного экрана — то есть исчезло. Проверяем не «попало ли оно
        // на экран целиком», а «видно ли его вообще»: частично уехавшее окно
        // человек дотащит сам, а полностью пропавшее — нет.
        let isVisible = NSScreen.screens.contains { $0.visibleFrame.intersects(window.frame) }
        guard restored, isVisible else {
            window.setContentSize(defaultContentSize)
            window.center()
            return false
        }
        return true
    }

    /// Собирает окно с боковым списком разделов.
    ///
    /// Таких окна два — «Управление» и настройки менеджера, — и рецепт у них
    /// один. Он был выведен для «Управления» и стоил нескольких итераций на
    /// живом окне; когда тот же вид понадобился настройкам, копия означала бы,
    /// что половину этих итераций рано или поздно пройдут заново и придут к
    /// другому ответу.
    ///
    /// Оформления два, и выбирается оно один раз — вызывающей стороной:
    /// `Theme.Chrome.usesLiquidGlass`. Половинчатого стекла не бывает — см. тот
    /// же `Chrome`, там записано, из чего оно складывается и почему без одной
    /// части получается не «почти стекло», а сломанное окно.
    ///
    /// - Parameters:
    ///   - isGlass: собирать ли стеклянный корпус. Приходит снаружи и тем же
    ///     значением уходит половинам в окружение: настройку «Без стекла»
    ///     правят в самом окне, и вёрстка не должна перестраиваться под уже
    ///     собранной рамкой.
    ///   - toolbarIdentifier: имя пустой панели инструментов. Своё у каждого
    ///     окна — AppKit хранит по нему состояние панели.
    private func makeSidebarWindow<Sidebar: View, Content: View>(
        title: String,
        isGlass: Bool,
        toolbarIdentifier: String,
        contentMinSize: CGSize,
        sidebar sidebarView: Sidebar,
        content contentView: Content
    ) -> NSWindow {
        // Полоса под светофором — только без стекла.
        //
        // `titlebarSeparatorStyle = .line` эту черту обещает и не рисует: полоса
        // заголовка у окна прозрачная (иначе на стыке с содержимым остаётся
        // светлый волосок), а прозрачной полосе разделитель системой не рисуется
        // вовсе. Замечено на живом окне 17 августа 2026: верх окна расплывался, и
        // светофор висел над содержимым без границы.
        //
        // Под стеклом черты быть не должно: там содержимое уходит **под** полосу,
        // и линия резала бы его пополам.
        let sidebarController = NSHostingController(
            rootView: sidebarView.compatOverlay(alignment: .top) { TitlebarHairline(isGlass: isGlass) }
        )
        let contentController = NSHostingController(
            rootView: contentView.compatOverlay(alignment: .top) { TitlebarHairline(isGlass: isGlass) }
        )

        // Безопасная зона обеих половин — своя, не системная.
        //
        // Только в стеклянном варианте: там системная зона меряется по всей
        // полосе заголовка вместе с панелью инструментов и даёт 66 точек, а
        // панель пустая и стоит ради размытия. В обычном варианте окно под
        // полосу не заходит, системной зоны нет вовсе, и снимать нечего.
        if isGlass, #available(macOS 13.3, *) {
            sidebarController.safeAreaRegions = []
            contentController.safeAreaRegions = []
        }

        // Слева — сайдбар со стеклом или обычная половина с разделителем.
        //
        // `NSSplitViewItem.sidebar` даёт материал и плавающую вставку; без
        // стекла материал превращается в блёклую подложку без границы, и список
        // сливается с содержимым. Обычная половина вместо него отделена той же
        // чертой, что делит любое системное окно надвое.
        let sidebar = isGlass
            ? NSSplitViewItem(sidebarWithViewController: sidebarController)
            : NSSplitViewItem(viewController: sidebarController)
        // Ширина фиксированная: список не тянется вместе с окном, иначе на
        // широком мониторе короткие названия разъезжаются по полосе в треть
        // экрана. Схлопывание выключено — разделы обязаны быть видны все сразу.
        sidebar.minimumThickness = Theme.Metrics.sidebarWidth
        sidebar.maximumThickness = Theme.Metrics.sidebarWidth
        sidebar.canCollapse = false
        if #available(macOS 11.0, *) {
            // Черта под полосой заголовка есть, и только в обычном оформлении.
            //
            // Под стеклом её быть не может: содержимое уходит под полосу, и
            // линия резала бы его пополам. Без стекла — наоборот: полоса
            // прозрачная, своего фона у неё нет, и без черты верх окна
            // расплывается, а светофор повисает над содержимым.
            //
            // Ставится обеим половинам одинаково — иначе линия рисуется над
            // одной и обрывается на середине окна. Ровно это и было видно, пока
            // сайдбар был стеклянной вставкой, а содержимое обычным.
            sidebar.titlebarSeparatorStyle = isGlass ? .none : .line
        }
        if isGlass, #available(macOS 11.0, *) {
            // Сайдбар идёт от самого верха окна, а не от низа полосы заголовка:
            // светофор обязан стоять внутри него, а строки — уходить под
            // светофор, а не обрываться выше него.
            //
            // Значение стоит по умолчанию, но записано явно: от него зависит
            // всё остальное в этом окне, и молчаливое значение по умолчанию —
            // плохая опора для того, что при его смене развалится.
            //
            // Только под стекло, и это выяснилось попыткой сделать иначе.
            // 19 августа 2026 полная высота была включена и без стекла — чтобы
            // убрать пустую полосу над сайдбаром на Big Sur. Одной этой
            // настройки мало: полную высоту система даёт только вместе с
            // `.fullSizeContentView` и непустой панелью инструментов, а панель
            // сама по себе выше той полосы, от которой уходили. Полоса выросла
            // вдвое. Без стекла окно осталось обычным: полоса заголовка своя,
            // содержимое под ней.
            sidebar.allowsFullHeightLayout = true
        }

        let content = NSSplitViewItem(viewController: contentController)
        if #available(macOS 11.0, *) {
            content.titlebarSeparatorStyle = isGlass ? .none : .line
        }

        let split = NSSplitViewController()
        split.addSplitViewItem(sidebar)
        split.addSplitViewItem(content)

        // `.fullSizeContentView` — только под стекло: он и есть то, чем
        // содержимое заводится под полосу заголовка. Без стекла окно обычное —
        // полоса заголовка своя, содержимое под ней; полная высота сайдбара там
        // требует ещё и панели инструментов, которая выше самой полосы.
        var styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        if isGlass { styleMask.insert(.fullSizeContentView) }

        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: contentMinSize),
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        // Название у окна есть, но не показывается.
        //
        // Имя открытого раздела в полосе заголовка повторяло выбранную строку
        // сайдбара в полутора сантиметрах от неё и при этом занимало верх
        // содержимого целиком. Имя нужно там, где сайдбара не видно, —
        // в переключателе окон и в Mission Control, — и `title` его туда даёт
        // и без `titleVisibility`. Сам заголовок по-прежнему меняется вместе с
        // разделом (`WindowTitle` в содержимом).
        window.title = title
        window.titleVisibility = .hidden
        // Полноэкранного режима у окон приложения нет.
        //
        // Не вкусовщина, а починка: замер живого окна 14 августа 2026 показал,
        // что «Управление» на весь экран разваливается — содержимое прижимается
        // к нижнему краю, сверху остаётся около 360 точек пустоты, а низ
        // раздела уезжает за кромку и прокруткой не достаётся. Причина в том,
        // что верхний отступ содержимое считает само (`contentTopInset`), а
        // полосы заголовка, от которой он отсчитан, в полноэкранном режиме нет
        // вовсе.
        //
        // Чинить сам отступ смысла нет: софтфон на весь экран не разворачивают
        // ни разу за смену — он стоит поверх CRM, а не вместо неё. Зелёная
        // кнопка при этом не пропадает, а возвращается к обычному разворачиванию
        // по содержимому, где полоса заголовка остаётся на месте.
        window.collectionBehavior.insert(.fullScreenNone)
        // Прозрачная полоса в обоих оформлениях, но по разным причинам. Под
        // стеклом — чтобы содержимое ушло под неё. Без стекла — чтобы у полосы
        // не было своего фона: с непрозрачной оставался светлый волосок на
        // стыке с содержимым, и он тянулся только над правой половиной, потому
        // что левая своим фоном его перекрывала. Полоса без фона показывает фон
        // окна, стыка нет вовсе.
        window.titlebarAppearsTransparent = true
        // Без стекла окно обязано быть непрозрачным, и красить его надо самим.
        //
        // Прозрачная полоса заголовка показывает фон окна, а у окна с
        // вибрирующим сайдбаром своего фона над сайдбаром нет — там просто
        // дырка. На macOS 26 её закрывает стекло, и потому дырки никто не
        // видел; на живой Big Sur 18 августа 2026 над сайдбаром оказалась
        // полоса рабочего стола с обоями.
        if !isGlass {
            window.isOpaque = true
            window.backgroundColor = .windowBackgroundColor
        }
        window.isReleasedWhenClosed = false
        window.contentViewController = split
        window.contentMinSize = contentMinSize
        if #available(macOS 11.0, *) {
            window.titlebarSeparatorStyle = isGlass ? .none : .line
        }

        // Пустая панель инструментов — ради двух вещей, которых без неё нет.
        //
        // Своих кнопок в полосе заголовка у этих окон нет и не будет: и
        // сохранение с отменой, и дверь в «Управление» живут внизу, у
        // содержимого. Но полоса с панелью инструментов — это не только место
        // под кнопки:
        //
        // 1. **Размытие на кромке прокрутки.** Содержимое, уезжающее под
        //    светофор, macOS размывает не само по себе — размытие даёт полоса.
        //    Без панели прозрачная полоса остаётся дыркой, и строки проезжают
        //    под светофором резкими.
        // 2. **Полная высота сайдбара.** Замер живого окна: без панели сайдбар
        //    получает высоту окна за вычетом полосы, с `.unifiedCompact` —
        //    тоже, и только с `.unified` он идёт во всю высоту, как в Finder.
        //    То есть стиль здесь не про вид панели, а про то, где кончается
        //    сайдбар.
        //
        // Полоса при этом остаётся пустой и высокой, но её высоту содержимое не
        // отдаёт: безопасную зону обе половины считают сами (см.
        // `Theme.Metrics.sidebarTopInset`), а полоса им нужна как источник
        // размытия.
        //
        // В обычном оформлении панели нет вовсе, и это не потеря, а отказ от
        // вреда: оба довода выше существуют только под стекло, а без него пустая
        // `NSToolbar` даёт ровно то, чем и является, — пустую полосу поперёк
        // окна. Проверено 19 августа 2026: с панелью полоса над сайдбаром стала
        // вдвое выше той, из-за которой всё и затевалось.
        if isGlass, #available(macOS 11.0, *) {
            let toolbar = NSToolbar(identifier: toolbarIdentifier)
            toolbar.allowsUserCustomization = false
            toolbar.showsBaselineSeparator = false
            window.toolbar = toolbar
            window.toolbarStyle = .unified
        }

        // Ещё раз после показа, и это не суеверие: `NSSplitViewController`
        // выставляет стиль черты сам во время раскладки, по своим половинам, и
        // делает это уже после того, как окно собрано. Значение, проставленное
        // при сборке, он затирает — черта над содержимым возвращалась именно
        // так. Блок асинхронный, поэтому выполнится после того, как вызывающая
        // сторона окно покажет.
        if #available(macOS 11.0, *) {
            DispatchQueue.main.async {
                let style: NSTitlebarSeparatorStyle = isGlass ? .none : .line
                window.titlebarSeparatorStyle = style
                split.splitViewItems.forEach { $0.titlebarSeparatorStyle = style }
            }
        }

        return window
    }

    /// Не `private`: то же действие посылает кнопка на панели через
    /// `NSApp.sendAction(_:to:from:)` с пустой целью. Делегат приложения стоит в
    /// цепочке ответчиков, поэтому окно открывает один и тот же код — и пункт
    /// меню, и кнопка.
    @objc func showSettingsWindow(_ sender: Any?) {
        // Форма приложения пересчитывается на выходе, на всех путях сразу:
        // у методов показа есть ранние возвраты, и вызов в конце тела
        // пропустил бы как раз тот случай, когда окно уже заведено.
        defer { updateActivationPolicy() }

        // Пока открыто «Управление», менеджерских настроек нет (этап 5).
        //
        // Оба окна пишут в один `settings`, запись придержана для всего сразу, и
        // «Отменить» молча откатило бы выбор, сделанный в соседнем окне. Раньше
        // ловушку можно было обойти дублем менеджерских настроек внутри
        // «Управления»; после удаления дублей обойти нельзя.
        //
        // Молчать при этом нельзя: непонятно погасшее ⌘, читается как поломка.
        // Поэтому вместо тишины вперёд выходит то окно, которое и мешает.
        if let administrationWindow {
            administrationWindow.bringBack()
            return
        }

        if let settingsWindow {
            settingsWindow.bringBack()
            return
        }

        // С 14 августа 2026 окно собрано тем же рецептом, что «Управление»:
        // боковой список разделов, полоса низа под действием над всем окном и
        // те же два оформления. Прежняя раскладка — одна страница фиксированной
        // ширины с высотой по содержимому — держалась ровно до тех пор, пока
        // страница оставалась короткой; после самопроверки голоса и разбора
        // рингтона на три кнопки нижние разделы стали уходить за край экрана
        // ноутбука.
        //
        // Ушло вместе с ней и прозрачное окно с материалом под всей вёрсткой:
        // под стеклом материал даёт сайдбарная половина сплита, а рисовать
        // второй поверх — тот самый двойной материал, из-за которого стекло
        // выходит мутным. Ловушка с безопасной зоной, стоившая той раскладке
        // итерации, здесь не срабатывает: размер у окна свой и меняется мышью, а
        // не выводится из идеальной высоты содержимого.
        let router = ManagerRouter()
        settingsRouter = router

        let isGlass = Theme.Chrome.usesLiquidGlass

        let window = makeSidebarWindow(
            title: NSLocalizedString("Настройки EliteSIP", comment: "заголовок окна настроек"),
            isGlass: isGlass,
            toolbarIdentifier: "EliteSIPSettings",
            contentMinSize: CGSize(
                width: Theme.Metrics.settingsMinWidth,
                height: Theme.Metrics.settingsMinHeight
            ),
            sidebar: withEnvironment(ManagerSidebarView().environmentObject(router))
                .environment(\.windowUsesGlass, isGlass),
            content: withEnvironment(WallpaperHost { ManagerContentView().environmentObject(router) })
                .environment(\.windowUsesGlass, isGlass)
        )

        // Кадр помнит AppKit — по тем же доводам, что у «Управления»: окно
        // стало растяжимым, а разделы просят разной высоты.
        restoreFrame(
            of: window,
            autosaveName: Self.settingsWindowAutosaveName,
            defaultContentSize: CGSize(
                width: Theme.Metrics.settingsMinWidth,
                height: Theme.Metrics.settingsMinHeight
            )
        )
        // Ради одного: закрытие окна гасит административный режим (M7c).
        window.delegate = self

        settingsWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    /// Владелец выбранного раздела настроек.
    ///
    /// Живёт у делегата по той же причине, что и `administrationRouter`: окно
    /// собрано `NSSplitViewController`, и его половины — два разных
    /// `NSHostingController` с двумя деревьями SwiftUI.
    private var settingsRouter: ManagerRouter?

    /// Открывает историю звонков.
    ///
    /// Не `private` по той же причине, что и настройки: то же самое действие
    /// шлёт кнопка на панели через цепочку ответчиков, и второго кода,
    /// умеющего открывать это окно, в приложении нет.
    @objc func showCallHistoryWindow(_ sender: Any?) {
        // Форма приложения пересчитывается на выходе, на всех путях сразу:
        // у методов показа есть ранние возвраты, и вызов в конце тела
        // пропустил бы как раз тот случай, когда окно уже заведено.
        defer { updateActivationPolicy() }

        // Срез перечитывается до показа, и оба раза — и когда окно заводится, и
        // когда его открывают снова. Причина у первого случая не та же, что у
        // второго, и стоила она живого прогона: пока список обновлялся из
        // `onAppear`, первое открытие успевало разложить строки, получить новый
        // массив и уехать прокруткой в конец — то есть встречало оператора
        // самым старым звонком вместо самого свежего. Второй случай проще:
        // окно живёт между показами (`isReleasedWhenClosed = false`), а звонки
        // шли и пока оно было закрыто.
        model.reloadHistory()
        model.refreshHistoryDays()
        // Каждое открытие начинает список сверху: оператор пришёл смотреть
        // свежие звонки, а не то место, до которого долистал вчера.
        model.noteCallHistoryWindowOpened()

        if let callHistoryWindow {
            callHistoryWindow.bringBack()
            return
        }

        // Рецепт тот же, что у панели и настроек, но с развилкой по стеклу.
        //
        // Со стеклом: `.fullSizeContentView`, прозрачная полоса заголовка,
        // непрозрачность выключена. Содержимое заходит под полосу, материал её
        // накрывает, и окно не выглядит забытым рядом с двумя другими.
        //
        // Без стекла — обычное окно. Живая проверка на Big Sur 19 августа 2026:
        // с `.fullSizeContentView` ряд фильтров уезжал под полосу заголовка и
        // выглядел обрезанным сверху. Вёрстка отступает от верха на зазор
        // `titleToStatus`, считая, что высоту полосы ей уже отдала безопасная
        // зона; на Big Sur она её не отдаёт. Обычное окно ставит содержимое под
        // полосу само, и отступ снова означает то, что означает.
        //
        // Ловушка с безопасной зоной, которая стоила настройкам итерации, здесь
        // не срабатывает: у окна истории размер свой и меняется мышью, а не
        // выводится из идеальной высоты содержимого. Сходиться нечему.
        // Заводится шире своего минимума: на самом минимуме окно открывалось бы
        // впритык к ряду фильтров, а первое, что оператор делает в истории, —
        // читает строки, а не считает поля.
        let isGlass = Theme.Chrome.usesLiquidGlass
        var styleMask: NSWindow.StyleMask = [.titled, .closable, .miniaturizable, .resizable]
        if isGlass { styleMask.insert(.fullSizeContentView) }

        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: CGSize(width: 660, height: 460)),
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        window.title = NSLocalizedString("История звонков", comment: "заголовок окна истории")
        window.titleVisibility = .visible
        // Полноэкранного режима нет — по той же причине, что у «Управления»
        // и настроек, см. `makeSidebarWindow`.
        window.collectionBehavior.insert(.fullScreenNone)
        window.titlebarAppearsTransparent = isGlass
        window.isOpaque = !isGlass
        window.backgroundColor = isGlass ? .clear : .windowBackgroundColor
        window.isReleasedWhenClosed = false
        // Полоса заголовка — по самому окну, до того как в нём появится
        // SwiftUI: см. `CallHistoryWindowView.titlebarInset`.
        let titlebarInset = isGlass ? max(0, window.frame.height - window.contentLayoutRect.height) : 0
        let historyController = NSHostingController(
            rootView: withEnvironment(WallpaperHost { CallHistoryWindowView(titlebarInset: titlebarInset) })
        )
        if #available(macOS 13.0, *) {
            // Окно не подгоняется под содержимое: подгонка на каждую подгрузку
            // строк пересчитывала раскладку вместе с полосой заголовка.
            historyController.sizingOptions = []
        }
        window.contentViewController = historyController
        // Без подгонки контроллер отдаёт окну свой нулевой размер — ставим тот,
        // с которым окно создавалось.
        window.setContentSize(CGSize(width: 660, height: 460))
        window.contentMinSize = CGSize(width: Theme.Metrics.historyMinWidth, height: Theme.Metrics.historyMinHeight)
        // Слой у вью окна нужен снимку списка: он снимается отрисовкой слоя, а
        // не `cacheDisplay` — тот теряет весь текст SwiftUI.
        //
        // Включается один раз здесь, а не перед съёмкой. Включение на лету
        // пересобирает иерархию вью, и якорь области списка — слабая ссылка на
        // `NSView` — обнулялся: первый снимок проходил, второй отвечал «нет
        // области». На macOS 26 окно слоёное и без этой строки, на Big Sur — нет.
        window.contentView?.wantsLayer = true
        window.center()

        callHistoryWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    /// Владелец выбранного раздела «Управления».
    ///
    /// Живёт у делегата, а не во вью: окно собрано `NSSplitViewController`, и
    /// его половины — два разных `NSHostingController` с двумя деревьями
    /// SwiftUI. Общее состояние им негде держать, кроме как снаружи.
    private var administrationRouter: AdministrationRouter?

    #if DEBUG
    private func runPerfProbe() {
        func measure(_ name: String, _ open: () -> Void) {
            let start = CACurrentMediaTime()
            open()
            NSApp.windows.forEach { $0.displayIfNeeded() }
            FileHandle.standardError.write("perf open \(name): \(Int((CACurrentMediaTime() - start) * 1000)) ms\n".data(using: .utf8)!)
        }
        measure("history") { showCallHistoryWindow(nil) }
        measure("settings") { showSettingsWindow(nil) }
        let arguments = ProcessInfo.processInfo.arguments
        let target = arguments.firstIndex(of: "--perf-window").flatMap { arguments.indices.contains($0 + 1) ? arguments[$0 + 1] : nil }
        let window: NSWindow? = switch target {
        case "history": callHistoryWindow
        case "settings": settingsWindow
        default: phoneWindow
        }
        guard let window else { return }
        window.makeKeyAndOrderFront(nil)
        perfMover = PerfMover(window: window)
    }

    private var perfMover: PerfMover?

    /// Держит окно `--dialog`, пока оно на экране.
    private var debugDialog: GraphiteDialogWindow?
    #endif

    /// Открывает «Управление». Вызывается кнопкой уже после проверки пароля.
    @objc func showAdministrationWindow(_ sender: Any?) {
        // Форма приложения пересчитывается на выходе, на всех путях сразу:
        // у методов показа есть ранние возвраты, и вызов в конце тела
        // пропустил бы как раз тот случай, когда окно уже заведено.
        defer { updateActivationPolicy() }

        if let administrationWindow {
            administrationWindow.bringBack()
            return
        }

        model.beginAdministration()

        // Менеджерское окно на это время закрывается: с этапа 5 его настроек в
        // «Управлении» нет вовсе, и оставленное открытым соседнее окно правило
        // бы тот же придержанный `settings` — а «Отменить» откатывало бы и его
        // правки, ничего об этом не сказав.
        if let settingsWindow {
            self.settingsWindow = nil
            settingsWindow.delegate = nil
            settingsWindow.close()
        }

        let router = AdministrationRouter()
        administrationRouter = router

        let isGlass = Theme.Chrome.usesLiquidGlass

        let window = makeSidebarWindow(
            title: NSLocalizedString("Управление EliteSIP", comment: "заголовок окна «Управление»"),
            isGlass: isGlass,
            toolbarIdentifier: "EliteSIPAdministration",
            contentMinSize: CGSize(
                width: Theme.Metrics.adminMinWidth,
                height: Theme.Metrics.adminMinHeight
            ),
            sidebar: withEnvironment(AdministrationSidebarView().environmentObject(router))
                .environment(\.windowUsesGlass, isGlass),
            content: withEnvironment(WallpaperHost { AdministrationContentView().environmentObject(router) })
                .environment(\.windowUsesGlass, isGlass)
        )

        // Кадр помнит AppKit: разделы просят от 245 до 730 точек высоты, одним
        // числом всем не угодить, и последнее слово остаётся за тем, кто окно
        // тянул.
        restoreFrame(
            of: window,
            autosaveName: Self.administrationWindowAutosaveName,
            defaultContentSize: CGSize(
                width: Theme.Metrics.adminIdealWidth,
                height: Theme.Metrics.adminIdealHeight
            )
        )
        window.delegate = self

        administrationWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    /// Открывает живую трассу SIP.
    ///
    /// Своим окном, а не разделом «Диагностики» (этап 5): трассу растягивают
    /// под длинные строки и держат открытой во время звонка, а раздел настроек
    /// закрывается вместе со всем черновиком.
    @objc func showSIPTraceWindow(_ sender: Any?) {
        // Форма приложения пересчитывается на выходе, на всех путях сразу:
        // у методов показа есть ранние возвраты, и вызов в конце тела
        // пропустил бы как раз тот случай, когда окно уже заведено.
        defer { updateActivationPolicy() }

        if let sipTraceWindow {
            sipTraceWindow.bringBack()
            return
        }

        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: CGSize(width: 760, height: 420)),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = NSLocalizedString("Трасса SIP", comment: "заголовок окна трассировки")
        window.titleVisibility = .visible
        window.titlebarAppearsTransparent = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(
            rootView: withEnvironment(WallpaperHost { SIPTraceWindowView() })
        )
        window.center()
        window.delegate = self

        sipTraceWindow = window
        window.makeKeyAndOrderFront(nil)
    }

    /// Закрывает «Управление» изнутри — по «Сохранить» или «Отменить».
    ///
    /// Не `private`: вызывается из SwiftUI через цепочку ответчиков, как и
    /// открытие. Решение уже принято к этому моменту, поэтому вопрос о
    /// несохранённом не задаётся — его задаёт `windowShouldClose`.
    /// Перезапуск приложения — единственный способ сменить оформление целиком.
    ///
    /// Стекло выбирается при сборке каждого окна и при первой отрисовке каждой
    /// поверхности. Панель софтфона висит открытой весь рабочий день, окно
    /// входящего создаётся заранее, а корпус «Управления» задан рамкой окна —
    /// перекрасить это на лету значит пересобрать всё, что сейчас на экране,
    /// вместе с несохранёнными правками внутри. Перезапуск делает то же самое
    /// честно и за одну секунду.
    ///
    /// Согласие спрашивает вызывающая сторона, до того как позвать сюда: здесь
    /// решение уже принято. Настройки к этому моменту обязаны быть на диске —
    /// иначе перезапуск вернёт приложение к прежнему оформлению и потеряет
    /// правку, ради которой его и затеяли.
    ///
    /// **Новый экземпляр поднимается только после смерти старого.**
    ///
    /// Это заход второй, и первый — с тем же намерением — 19 августа 2026
    /// пришлось откатить: приложение переставало перезапускаться вовсе. Причина
    /// была не здесь, а в `applicationShouldTerminate`, и разобрана она там:
    /// `.terminateLater` ждал ответа во вложенном цикле, который просыпается
    /// только от событий, — а событий, пока рядом не поднимался второй
    /// экземпляр, не было. Перезапуск работал **за счёт** второго экземпляра, и
    /// убрать второй экземпляр, не починив выход, было нельзя.
    ///
    /// Выход починен, и порядок наконец стал честным. Прежний — `open -n` прямо
    /// перед `terminate` — означал, что новый экземпляр запускается раньше, чем
    /// заканчивается старый, а тот заканчивается не мгновенно: снимается
    /// регистрация на АТС, сетевой обмен, секунды. Всё это время в системе жили
    /// два EliteSIP разом: два значка в строке меню, две панели, два `AppModel`,
    /// пишущих один и тот же `settings.json`. Кто запишет последним, зависело от
    /// того, чей `didSet` сработает позже.
    ///
    /// Ждём мы завершения по-настоящему, а не паузой: дочерний `sh` крутится на
    /// `kill -0` по нашему собственному pid и зовёт `open` только тогда, когда
    /// pid перестал отвечать. Пауза фиксированной длины лечила бы то же самое на
    /// глазок и разъезжалась бы с медленным `de-REGISTER`. Потомок смерть
    /// родителя переживает — это проверено пробой на настоящем бандле, а не
    /// принято на веру: приложение, запущенное LaunchServices, свои дочерние
    /// процессы за собой не уносит.
    ///
    /// `-n` при этом больше не нужен и убран: старого экземпляра к моменту
    /// запуска нет, и `open` поднимает обычный единственный — без второго места
    /// в доке. Регистрация снимается и поднимается заново — цена перезапуска, о
    /// которой сказано в предупреждении.
    @objc func relaunchApplication(_ sender: Any?) {
        // Второе нажатие, пока идёт первое, не заводит второго потомка.
        //
        // Не педантизм: у каждого потомка свой `open`, и все они срабатывают в
        // один и тот же момент — когда наш pid перестанет отвечать. Четыре
        // нажатия дали бы четыре экземпляра сразу после выхода. Найдено на живой
        // машине 19 августа 2026: четыре ждущих `sh` на один процесс.
        guard !isRelaunching else { return }
        isRelaunching = true

        // Кадр мастера записывается руками и синхронно.
        //
        // `setFrameAutosaveName` сохраняет его сам, но лениво — в `UserDefaults`,
        // которые дописываются на диск когда придётся. Перезапуск мастера
        // происходит через секунду после того, как окно поставили: новый процесс
        // читал кадр, которого ещё нет, и центрировал окно на главном мониторе.
        // На одном экране незаметно, на двух окно перепрыгивало на другой — то
        // самое, что было замечено дважды.
        if let firstRunWindow {
            firstRunWindow.saveFrame(usingName: Self.firstRunWindowAutosaveName)
            UserDefaults.standard.synchronize()
        }

        // Путь бандла проходит через `sh` строкой, поэтому экранируется
        // одинарными кавычками: пробел в пути у этого проекта есть уже сейчас
        // («Swift EliteSIP»), а апостроф в имени папки — дело одного дня.
        let quotedBundlePath = "'" + Bundle.main.bundleURL.path.replacingOccurrences(
            of: "'", with: "'\\''"
        ) + "'"
        let pid = ProcessInfo.processInfo.processIdentifier

        // `open -n`, а не голый `open`, и это правка 3 сентября 2026.
        //
        // Голый `open` просит LaunchServices «поднять это приложение», а тот
        // сперва ищет уже запущенный экземпляр. Наш pid к этому моменту мёртв,
        // но запись о нём живёт ещё какое-то время после выхода — и попав в это
        // окно, `open` находит покойника, «активирует» его и завершается с
        // успехом, не запустив ничего. Приложение при этом закрылось и не
        // открылось заново; окно короткое, поэтому и ловилось не каждый раз.
        // Ключ `-n` вопрос о существующем экземпляре снимает целиком: он всегда
        // заводит новый процесс. Второго экземпляра из этого не выйдет — цикл
        // выше уже дождался смерти нашего.
        //
        // Вторая попытка через секунду — на случай, когда LaunchServices всё же
        // отказал: без неё «перезапуск» превращается в выход, а оператор
        // остаётся без софтфона на линии, и сказать ему об этом уже некому —
        // процесса нет.
        let launch = "/usr/bin/open -n \(quotedBundlePath)"
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = [
            "-c",
            "while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.1; done; "
                + "\(launch) || { /bin/sleep 1; exec \(launch); }",
        ]
        do {
            try task.run()
        } catch {
            // Не молчим: без нового процесса «перезапуск» превратился бы в
            // выход, а оператор остался бы без софтфона на линии.
            model.append(level: .error, message: "не удалось перезапустить приложение: \(error)")
            // Перезапуска не случилось — пусть следующее нажатие попробует снова.
            isRelaunching = false
            return
        }
        model.append(level: .info, message: "перезапуск: ждущий потомок заведён, выходим")

        // Не `NSApp.terminate(nil)`, и это последняя из трёх правок выхода за
        // 19 августа 2026 — та, что наконец нашла настоящего виновника.
        //
        // Журнал живой машины показал разницу прямо: тот же самый выход,
        // позванный Apple Event'ом (`⌘Q`, `NSRunningApplication.terminate()`),
        // проходит целиком — «выход: снимаем регистрацию», `REGISTER expires=0`,
        // «отключено», «выход». Позванный `NSApp.terminate(nil)` **отсюда** — не
        // доходит до `applicationShouldTerminate` вовсе: в журнале за ним не
        // следует ни строки, а приложение продолжает слать keep-alive.
        //
        // Место вызова и есть причина: сюда мы попадаем из действия кнопки
        // `.alert` через `NSApp.sendAction`, то есть изнутри разбора события, из
        // которого AppKit намерение выйти просто теряет. Обе прежние попытки
        // чинили не то: они правили, **как** ответить делегату, а делегата
        // никто не спрашивал.
        //
        // Поэтому AppKit из этого пути убран целиком. Решение уже принято —
        // человек нажал «Перезапустить», — и дальше `tearDownAndExit()` делает
        // ровно то же, что сделал бы обычный выход, но сам: снимает регистрацию
        // и завершает процесс. Признак поднимаем здесь же, чтобы `⌘Q`,
        // нажатый в ту же секунду, не завёл вторую разборку.
        isTearingDown = true
        Task { @MainActor in await tearDownAndExit() }
    }

    @objc func closeAdministrationWindow(_ sender: Any?) {
        guard let administrationWindow else { return }
        self.administrationWindow = nil
        administrationWindow.delegate = nil
        administrationWindow.close()
        administrationRouter = nil
        // Режим гасится здесь же, и это починка, а не порядок ради порядка.
        //
        // Гасил его `windowWillClose`, но этим путём он до нас не доходит:
        // делегат снят строкой выше, чтобы закрытие не приняли за крестик. То
        // есть «Управление», закрытое кнопкой «Сохранить» или «Отменить»,
        // оставляло административный режим открытым — и следующий вход не
        // спрашивал пароль вовсе, до конца смены. Нашлось на живой машине
        // 17 августа 2026.
        model.lockAdministration()
    }

    /// Крестик окна «Управление» с несохранёнными правками спрашивает.
    ///
    /// Три ответа, как принято в macOS. Молчаливый выброс правок отвергнут:
    /// цена случайного ⌘W — вся настройка чужого рабочего места, а запрет
    /// закрывать окно, пока не решишь, ломает привычку сильнее, чем помогает.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard sender === administrationWindow, model.hasUnsavedAdministrationChanges else {
            return true
        }

        let dialog = GraphiteDialogWindow(
            icon: "save",
            title: NSLocalizedString("Настройки изменены", comment: "вопрос при закрытии «Управления»"),
            message: NSLocalizedString(
                "Правка настроек Spark уведёт машину в оффлайн до «Вернуться в онлайн».",
                comment: "вопрос при закрытии «Управления»"
            ),
            buttons: [
                .init(title: NSLocalizedString("Сохранить", comment: "кнопка"), role: .primary),
                .init(title: NSLocalizedString("Не сохранять", comment: "кнопка"), role: .normal),
                .init(title: NSLocalizedString("Отмена", comment: "кнопка"), role: .cancel),
            ]
        )

        switch dialog.runModal() {
        case .alertFirstButtonReturn:
            model.commitAdministration()
            administrationWindow = nil
            return true
        case .alertSecondButtonReturn:
            model.cancelAdministration()
            administrationWindow = nil
            return true
        default:
            return false
        }
    }

    /// Закрытие окна настроек закрывает административный режим.
    ///
    /// Срок жизни сессии выбран именно таким: администратор настроил чужое
    /// рабочее место, закрыл окно и ушёл — и после этого закрытая часть снова
    /// закрыта, без таймеров и без надежды на то, что он нажмёт «Выйти».
    /// Окно живёт дальше (`isReleasedWhenClosed = false`), поэтому следующее
    /// открытие снова спросит пароль, а не покажет прошлую сессию.
    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow else { return }

        // Красная кнопка мастера завершает приложение.
        //
        // Иначе мастер, закрытый административным пропуском, обходится одним
        // щелчком — и весь смысл пропуска пропадает: машина остаётся с пустым
        // профилем и с «Управлением», открытым всякому. Путь «прошёл до конца»
        // сюда не попадает: `finishFirstRunWindow` гасит ссылку до `close()`.
        if closing === firstRunWindow {
            firstRunWindow = nil
            firstRunFlow = nil
            NSApp.terminate(nil)
            return
        }

        if closing === settingsWindow {
            // Раздел не сбрасывается: окно живёт между показами
            // (`isReleasedWhenClosed = false`), и открывший настройки застаёт
            // тот раздел, на котором закрыл, — как в любом окне с сайдбаром.
            // «Управление» закрывается вместе с настройками: держать открытым
            // окно с черновиком, к которому нет дороги, незачем.
            if administrationWindow != nil {
                _ = windowShouldClose(administrationWindow!)
                closeAdministrationWindow(nil)
            }
            model.lockAdministration()
            return
        }

        if closing === administrationWindow {
            administrationWindow = nil
            administrationRouter = nil
            // Черновик мог остаться открытым, если окно закрыли не через
            // `windowShouldClose` — например, вместе с приложением. Правки в
            // этом случае не применяются: несохранённое остаётся несохранённым.
            model.cancelAdministration()
            // Режим гасится здесь же: до этапа 5 его гасило закрытие
            // менеджерского окна, а оно теперь закрывается раньше — при входе
            // в «Управление». Без этого рабочее место оставалось бы открытым
            // после того, как администратор ушёл.
            model.lockAdministration()
        }

        // Трасса живёт сама по себе: её открывают ради звонка, а не ради
        // настроек, и закрывать её вместе с «Управлением» незачем.
        if closing === sipTraceWindow {
            sipTraceWindow = nil
        }
    }

    /// Общая для всех окон обвязка: модель и владелец окна входящего.
    private func withEnvironment<Content: View>(_ content: Content) -> some View {
        content
            .environmentObject(model)
            .environmentObject(model.incomingPreviewPanel)
    }

    // MARK: - Меню

    /// Меню собирается руками, потому что вместе с `App` уходит и `Commands`.
    ///
    /// Пунктов ровно столько, сколько нужно. «Правка» здесь не для галочки: без
    /// неё в полях настроек не работают ни ⌘V, ни ⌘Z.
    private func makeMainMenu() -> NSMenu {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        // Заголовок обязателен, хотя система рисует вместо него имя приложения:
        // меню без него получается безымянным и узким, и «Настройки…» в нём
        // никто не находит.
        let appMenu = NSMenu(title: "EliteSIP")
        appMenu.addItem(
            withTitle: NSLocalizedString("О программе EliteSIP", comment: "пункт меню приложения"),
            action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: NSLocalizedString("Настройки…", comment: "пункт меню приложения"),
            action: #selector(showSettingsWindow(_:)),
            keyEquivalent: ","
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: NSLocalizedString("Скрыть EliteSIP", comment: "пункт меню приложения"),
            action: #selector(NSApplication.hide(_:)),
            keyEquivalent: "h"
        )
        let hideOthers = appMenu.addItem(
            withTitle: NSLocalizedString("Скрыть остальные", comment: "пункт меню приложения"),
            action: #selector(NSApplication.hideOtherApplications(_:)),
            keyEquivalent: "h"
        )
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(
            withTitle: NSLocalizedString("Показать все", comment: "пункт меню приложения"),
            action: #selector(NSApplication.unhideAllApplications(_:)),
            keyEquivalent: ""
        )
        appMenu.addItem(.separator())
        appMenu.addItem(
            withTitle: NSLocalizedString("Завершить EliteSIP", comment: "пункт меню приложения"),
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: NSLocalizedString("Правка", comment: "меню"))
        editMenu.addItem(
            withTitle: NSLocalizedString("Отменить", comment: "пункт меню «Правка»"),
            action: Selector(("undo:")),
            keyEquivalent: "z"
        )
        let redo = editMenu.addItem(
            withTitle: NSLocalizedString("Повторить", comment: "пункт меню «Правка»"),
            action: Selector(("redo:")),
            keyEquivalent: "z"
        )
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(
            withTitle: NSLocalizedString("Вырезать", comment: "пункт меню «Правка»"),
            action: #selector(NSText.cut(_:)),
            keyEquivalent: "x"
        )
        editMenu.addItem(
            withTitle: NSLocalizedString("Скопировать", comment: "пункт меню «Правка»"),
            action: #selector(NSText.copy(_:)),
            keyEquivalent: "c"
        )
        editMenu.addItem(
            withTitle: NSLocalizedString("Вставить", comment: "пункт меню «Правка»"),
            action: #selector(NSText.paste(_:)),
            keyEquivalent: "v"
        )
        editMenu.addItem(
            withTitle: NSLocalizedString("Выбрать все", comment: "пункт меню «Правка»"),
            action: #selector(NSText.selectAll(_:)),
            keyEquivalent: "a"
        )
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        // «Телефон» — свой раздел между системными «Правкой» и «Окном». До него
        // история пряталась в «Окне», а настройки — в меню приложения: оба
        // места системные и правильные, но человек, ищущий их глазами, доходил
        // туда не с первого раза.
        if let phoneMenu = phoneMenuInBar?.menu {
            let phoneItem = NSMenuItem()
            phoneItem.submenu = phoneMenu
            mainMenu.addItem(phoneItem)
        }

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: NSLocalizedString("Окно", comment: "меню"))
        windowMenu.addItem(
            withTitle: NSLocalizedString("Свернуть", comment: "пункт меню «Окно»"),
            action: #selector(NSWindow.performMiniaturize(_:)),
            keyEquivalent: "m"
        )
        windowMenu.addItem(
            withTitle: NSLocalizedString("Закрыть", comment: "пункт меню «Окно»"),
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w"
        )
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)
        NSApp.windowsMenu = windowMenu

        return mainMenu
    }
}

#if DEBUG
/// Двигает окно по кругу 240 тактов и печатает разрывы между тактами — замер `--perf`.
@MainActor
private final class PerfMover: NSObject {
    private let window: NSWindow
    private let origin: NSPoint
    private let startSize: NSSize
    private var step = 0
    private var last = CACurrentMediaTime()
    private var gaps: [Double] = []
    private var timer: Timer?

    init(window: NSWindow) {
        self.window = window
        origin = window.frame.origin
        startSize = window.frame.size
        super.init()
        timer = Timer.scheduledTimer(timeInterval: 1.0 / 60, target: self, selector: #selector(tick), userInfo: nil, repeats: true)
    }

    @objc private func tick() {
        let now = CACurrentMediaTime()
        gaps.append(now - last)
        last = now
        step += 1
        let angle = Double(step) / 20
        if ProcessInfo.processInfo.arguments.contains("--perf-resize") {
            var frame = window.frame
            frame.size.height = startSize.height + 120 * (1 + sin(angle)) / 2
            frame.size.width = startSize.width + 80 * (1 + cos(angle)) / 2
            window.setFrame(frame, display: true)
        } else {
            window.setFrameOrigin(NSPoint(x: origin.x + 120 * cos(angle), y: origin.y + 80 * sin(angle)))
        }
        window.displayIfNeeded()
        guard step >= 240 else { return }
        timer?.invalidate()
        let sorted = gaps.dropFirst().sorted()
        let mean = sorted.reduce(0, +) / Double(sorted.count)
        let slow = sorted.filter { $0 > 1.0 / 30 }.count
        FileHandle.standardError.write(String(
            format: "perf move: mean %.1f ms, p95 %.1f ms, max %.1f ms, >33ms: %d/%d\n",
            mean * 1000, sorted[sorted.count * 95 / 100] * 1000, sorted.last! * 1000, slow, sorted.count
        ).data(using: .utf8)!)
        window.setFrameOrigin(origin)
    }
}
#endif

/// Правый нижний угол видимой области экрана для панели первого запуска.
///
/// Высота панели уточняется ещё несколько проходов раскладки, и растёт она вниз
/// от верхнего края (`PanelHeightView`). Поэтому угол держится на каждом
/// изменении размера, а отпускается, как только оператор сам сдвинул или
/// растянул окно: дальше место выбирает он, и его сохраняет автосохранение
/// кадра.
@MainActor
final class CornerAnchor: NSObject {

    private weak var window: NSWindow?
    private var expected: NSPoint?
    private var expectedSize: NSSize?

    init(window: NSWindow) {
        self.window = window
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(resized), name: NSWindow.didResizeNotification, object: window)
        center.addObserver(self, selector: #selector(moved), name: NSWindow.didMoveNotification, object: window)
        anchor()
    }

    private func anchor() {
        guard let window, let screen = window.screen ?? NSScreen.main else { return }
        let margin = Theme.Metrics.contentPadding
        let visible = screen.visibleFrame
        let origin = NSPoint(x: visible.maxX - margin - window.frame.width, y: visible.minY + margin)
        expected = origin
        expectedSize = window.frame.size
        if window.frame.origin != origin { window.setFrameOrigin(origin) }
    }

    @objc private func resized() {
        guard let window, !window.inLiveResize else { return release() }
        anchor()
    }

    /// Сдвиг вместе со сменой размера — это `PanelHeightView`, растущая от
    /// верхнего края, а не оператор: угол возвращается на место.
    @objc private func moved() {
        guard let window, let expected else { return }
        if window.frame.size != expectedSize {
            if !window.inLiveResize { anchor() }
        } else if window.frame.origin != expected {
            release()
        }
    }

    private func release() {
        NotificationCenter.default.removeObserver(self)
        expected = nil
        expectedSize = nil
    }
}


extension NSWindow {

    /// Вернуть уже заведённое окно: свёрнутое — развернуть, скрытое —
    /// показать, и вперёд. Окно и его состояние остаются прежними, как в
    /// Windows и Linux 1.0.8: кнопка панели и пункт меню значка раньше
    /// молчали на свёрнутом окне.
    func bringBack() {
        if isMiniaturized { deminiaturize(nil) }
        makeKeyAndOrderFront(nil)
    }
}
