import Compat
import SIPCore
import SwiftUI

/// Панель софтфона.
///
/// Главное правило, из которого выведено всё остальное: **нижняя полоса
/// неподвижна**. Кнопка завершения обязана оказываться под курсором в одном и
/// том же месте независимо от того, появилась ли вторая линия, потеряна ли
/// регистрация, открыт ли вопрос о переводе и сколько у сотрудника макросов.
/// Поэтому панель собрана в три яруса:
///
///   строка состояния → изменчивая середина → неподвижный низ
///
/// Середина заперта в рамку, которая не может отдать свою высоту содержимому, —
/// иначе стопка сообщала бы наверх идеальную высоту и утаскивала низ вниз.
///
/// **Окно растягивается** — с 14 сентября 2026, по просьбе заказчика. По ширине
/// тянется всё; по высоте — клавиши макросов, а без них фреймы громкости — см.
/// `stretch(forLowerHeight:)` (правило ноября 2026, как в Windows и Linux).
/// Строка состояния, шапка, клавиши-значки и нижняя полоса остаются своей
/// высоты — крупнее они не станут читаться лучше, а место отнимут. Меньше,
/// чем нужно содержимому, окно сделать нельзя: это его `minSize`, и
/// считается он так же, как прежде считалась вся высота панели.
///
/// Дайлпада здесь нет. Почти все звонки входящие и приходят в отдельное окно, а
/// номер для исходящего вводится с клавиатуры; освободившееся место занимает
/// сетка DTMF-макросов, ради которых панель и открывают в разговоре.
struct PhonePanelView: View {

    @EnvironmentObject private var model: AppModel
    @EnvironmentObject private var incomingCall: IncomingCallPanel

    /// Тикает таймер разговора. Ровно раз в секунду и только пока панель на
    /// экране.
    private let clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    @State private var now = Date()

    /// Вид, из-под которого раскрывается список профилей.
    @State private var anchor = MenuAnchor()

    /// Высота полосы заголовка — та, что сообщило окно.
    ///
    /// Умолчание нужно только на первый кадр, до того как окно ответит: 28 —
    /// величина полосы на macOS до 26. Ошибиться на ней не страшно, потому что
    /// ответ приходит в том же проходе раскладки.
    @State private var titleBarInset: CGFloat = 28

    /// Высота верхней, нерастяжимой части панели, замеренная у неё самой:
    /// полоса заголовка, строка состояния и шапка вместе с воздухом вокруг.
    ///
    /// **Почему замер, а не расчёт.** Высота панели складывалась из констант, и
    /// на macOS 26 сумма сходилась точно. На живой Big Sur — нет, и ни одна из
    /// двух попыток угадать причину не помогла: сперва клавиши обрезались, потом
    /// окно вырастало с запасом. Причина в том, что «жёсткая» высота у
    /// SwiftUI — пожелание: строка с капсулой профиля или кнопка с подписью
    /// займут больше, если их содержимому меньше нельзя, а кегли и поля
    /// системных элементов по версиям разные.
    ///
    /// Меряется ровно та часть, где такие элементы есть. Всё, что ниже шапки,
    /// — кнопки с высотой, пришпиленной снаружи (см. клавишу макроса), и их
    /// высоту панель знает точно: она сама её задаёт, вместе с прибавкой от
    /// растянутого окна. Мерить растяжимую часть и нельзя: в растянутом окне
    /// её высота — это высота окна, и замер подтверждал бы сам себя.
    ///
    /// До первого замера в сумму идут прежние константы: окну нужна высота уже
    /// на первом кадре, а ответ приходит в том же проходе раскладки.
    @State private var measuredTopHeight: CGFloat?

    /// Самая высокая подпись макроса — по ней клавиши считают свою высоту в
    /// режиме «авто». Живёт здесь, а не в сетке: высота клавиши входит в
    /// наименьшую высоту окна, а её считает панель.
    @State private var tallestMacroLabel: CGFloat = 0

    /// По чему считался прошлый замер подписей — см. `MacroGrid.measurementKey`.
    @State private var macroLabelsMeasuredFor = ""

    var body: some View {
        VStack(spacing: 0) {
            // Верх — своей высоты, и она замеряется целиком одним числом.
            VStack(spacing: 0) {
                titleBar

                statusBar

                header
                    .padding(.top, Theme.Gap.statusToHeader)
                    .padding(.bottom, Theme.Gap.headerToControls)
            }
            .compatBackground { HeightReader { measuredTopHeight = $0 } }

            // Низ получает всё, что осталось от окна, и сам решает, сколько
            // из этого отдать каждому растяжимому ряду. `GeometryReader`, а не
            // гибкие рамки у кнопок: стопка SwiftUI делит свободное место между
            // гибкими детьми так, что ряды выравниваются по высоте, а вложенные
            // стопки (ряд управления, сетка) получают долю на всю стопку, а не
            // на ряд.
            GeometryReader { geometry in
                lower(in: geometry.size)
            }
        }
        .padding(.horizontal, Theme.Metrics.contentPadding)
        .padding(.bottom, Theme.Metrics.contentPadding)
        .frame(
            minWidth: Theme.Metrics.panelWidth,
            maxWidth: .infinity,
            maxHeight: .infinity,
            alignment: .top
        )
        // Окно прямоугольное, поэтому и подкраска без скругления: своего
        // скругления у содержимого быть не должно, иначе по углам проступят
        // углы окна.
        .panelBackground(model.settings.background)
        // Нижние углы скругляем сами — там, где система этого не делает.
        //
        // На macOS 26 окно скругляет своё содержимое само. На Big Sur система
        // скругляет только верх, у полосы заголовка, а низ отдаёт содержимому:
        // непрозрачная подложка честно заполняла его до прямого угла, и панель
        // выглядела обрезанной снизу. Первый заход правил это маской слоя у вью
        // окна и не сработал вовсе — режем в самой вёрстке, где отрезать точно
        // есть что.
        //
        // Верхние углы не трогаем: там полоса заголовка, и своё скругление
        // поверх системного дало бы двойную кромку.
        .clipShape(bottomRoundedShape)
        .compatIgnoreSafeArea()
        .onReceive(clock) { now = $0 }
        .compatBackground {
            WindowAccessor { window in
                // Полоса заголовка появилась, но таскать за фон всё равно
                // удобнее: панель узкая, и целиться в 28 точек сверху ради
                // передвижения — лишняя работа.
                window.isMovableByWindowBackground = true
            }
        }
        .compatBackground {
            TitleBarInsetReader { titleBarInset = $0 }
        }
        // Поверх чужих окон — в разговоре всегда: там до «Завершить» тянутся не
        // глядя. В покое — по выбору «Поверх всех окон» в «Работе».
        .compatBackground { WindowLevel(level: model.windowLevel) }
        // Наименьшая высота — вместе с полосой заголовка: при
        // `.fullSizeContentView` содержимое и рамка окна это одно и то же.
        .compatBackground { PanelHeight(minimumHeight: minimumPanelHeight) }
        .onAppear {
            #if DEBUG
            // Позволяет проверить плавающую панель без ручного клика:
            // `EliteSIP.app/Contents/MacOS/EliteSIP --demo-incoming`.
            if ProcessInfo.processInfo.arguments.contains("--demo-incoming") {
                showIncomingCallDemo()
            }
            // Позволяет проверить регистрацию в собранном приложении без
            // ручного клика — например снимком экрана из скрипта.
            if ProcessInfo.processInfo.arguments.contains("--connect-on-launch") {
                Task { await model.connect() }
            }

            // Открывает настройки сразу: снимок этого окна нужен для сверки
            // раскладки и контраста, а дотянуться до него скриптом иначе
            // нечем — ⌘, до приложения не доходит, пока оно не в фокусе.
            if ProcessInfo.processInfo.arguments.contains("--open-settings") {
                NSApp.sendAction(#selector(AppDelegate.showSettingsWindow(_:)), to: nil, from: nil)
            }

            // То же для истории: её окно живёт по своему рецепту (полоса
            // заголовка, снимок списка), и сверять его раскладку снимком экрана
            // надо отдельно от настроек.
            if ProcessInfo.processInfo.arguments.contains("--open-history") {
                NSApp.sendAction(#selector(AppDelegate.showCallHistoryWindow(_:)), to: nil, from: nil)
            }

            // Проверка звука одной командой: подключиться и сразу позвонить.
            // Автоматизировать «слышно себя» нельзя, а вот дойти до разговора
            // без десятка кликов — можно.
            //   EliteSIP.app/Contents/MacOS/EliteSIP --call-on-launch 600
            if let index = ProcessInfo.processInfo.arguments.firstIndex(of: "--call-on-launch"),
               index + 1 < ProcessInfo.processInfo.arguments.count {
                let number = ProcessInfo.processInfo.arguments[index + 1]
                Task {
                    await model.connect()
                    _ = await waitForRegistration()
                    model.dialedNumber = number
                    await model.placeCall()
                }
            }
            #endif
        }
    }

    /// Наименьшая высота окна — та, при которой ничему не приходится
    /// растягиваться.
    ///
    /// Верх замерен (`measuredTopHeight`), низ посчитан (`lowerHeight`), плюс
    /// поле снизу. Пока верх не ответил, за него идёт прежний расчёт по
    /// константам: окну нужна высота на первом кадре, и разойтись они могут
    /// только на первом проходе.
    ///
    /// Номер перевода набирается во всплывающем окне над клавишами и высоты
    /// окна не просит.
    private var minimumPanelHeight: CGFloat {
        (measuredTopHeight ?? fallbackTopHeight)
            + lowerHeight
            + Theme.Metrics.contentPadding
    }

    /// Чем считается верх до первого замера. Верен на той системе, на которой
    /// его выводили, и нужен ровно один кадр.
    private var fallbackTopHeight: CGFloat {
        titleBarInset
            + Theme.Gap.titleToStatus
            + Theme.Metrics.statusBarHeight
            + Theme.Gap.statusToHeader
            + Theme.Metrics.headerHeight
            + Theme.Gap.headerToControls
    }

    /// Сколько рядов сетки макросов на экране.
    private var macroRowCount: Int {
        let columns = model.settings.dtmf.macroColumns
        return (model.usableMacros.count + columns - 1) / columns
    }

    /// Высота клавиши макроса без прибавки от растянутого окна.
    ///
    /// Не выше той, при которой окно помещается на экран: фреймы громкости
    /// добавили панели высоты, и на 13-дюймовом экране с пятью-шестью рядами
    /// клавиш низ уходил за край. Ужимаются клавиши, а не громкость и не
    /// «Завершить», — как в Windows и Linux (`FitMacroHeight`). Ниже
    /// `minimumMacroKeyHeight` не ужимаются: в клавишу целятся мышью.
    private var macroKeyHeight: CGFloat {
        let natural = MacroGrid.keyHeight(settings: model.settings.dtmf, tallestLabel: tallestMacroLabel)
        guard macroRowCount > 0, let screen = NSScreen.main?.visibleFrame.height else { return natural }
        let rows = CGFloat(macroRowCount)
        let others = (measuredTopHeight ?? fallbackTopHeight) + lowerHeight(keyHeight: 0)
            + Theme.Metrics.contentPadding
        let fitting = ((screen - others) / rows).rounded(.down)
        return max(min(natural, fitting), Theme.Metrics.minimumMacroKeyHeight)
    }

    /// Высота нижней части без прибавок: громкость, ряд клавиш, сетка
    /// макросов, нижняя полоса и воздух между ними.
    ///
    /// Всё здесь — высоты, которые панель задаёт сама, снаружи кнопок, поэтому
    /// сумма точна. Именно поэтому нижнюю часть и можно считать, а не мерить.
    private var lowerHeight: CGFloat { lowerHeight(keyHeight: macroKeyHeight) }

    private func lowerHeight(keyHeight: CGFloat) -> CGFloat {
        let macros: CGFloat = macroRowCount > 0
            ? Theme.Gap.controlsToMacros
                + CGFloat(macroRowCount) * keyHeight
                + CGFloat(macroRowCount - 1) * Theme.Metrics.elementSpacing
            : 0
        return CallControls.height(showsVolume: model.settings.showsPanelVolume)
            + macros
            + Theme.Gap.macrosToAction
            + Theme.Metrics.actionHeight
    }

    /// Прибавки к высоте в растянутом окне: каждому фрейму громкости и каждому
    /// ряду клавиш макросов.
    struct Stretch {
        var volume: CGFloat = 0
        var keys: CGFloat = 0
    }

    /// Как делится лишняя высота — как в Windows и Linux с ноября 2026.
    ///
    /// Растягивание — макросам; без них поровну фреймам громкости. Поле
    /// номера, клавиши-значки и «Позвонить»/«Завершить» — постоянной высоты.
    ///
    /// Целыми точками: дробная прибавка ставит кромки кнопок между пикселями,
    /// и они размываются. Остаток уходит в воздух над нижней полосой.
    private func stretch(forLowerHeight available: CGFloat) -> Stretch {
        var result = Stretch()
        let spare = available - lowerHeight
        guard spare > 0 else { return result }
        if macroRowCount > 0 {
            result.keys = (spare / CGFloat(macroRowCount)).rounded(.down)
        } else if model.settings.showsPanelVolume {
            result.volume = (spare / 2).rounded(.down)
        }
        return result
    }

    /// Чем обрезается панель снизу. Со стеклом — ничем: прямоугольник во всю
    /// величину, то есть обрезка без последствий.
    private var bottomRoundedShape: BottomRoundedRectangle {
        BottomRoundedRectangle(
            radius: Theme.Chrome.usesLiquidGlass ? 0 : Theme.Radius.systemWindow
        )
    }

    // MARK: - Ярус 1: голова

    /// Место под полосу заголовка.
    ///
    /// Пусто, и это правка от 6 августа 2026: раньше здесь стояла своя надпись
    /// «EliteSIP», а системную никто не отключал — `titleVisibility` осталась
    /// видимой, и два одинаковых названия лежали друг на друге со сдвигом.
    ///
    /// Теперь название рисует окно, а вёрстка только держит под него высоту:
    /// содержимое идёт под полосой целиком (`.fullSizeContentView`), и без
    /// этого места строка состояния уехала бы под светофор.
    private var titleBar: some View {
        Color.clear.frame(height: titleBarInset)
    }

    /// Капсула профиля, слот беды и вход в настройки.
    ///
    /// Стоит под полосой заголовка, а не на одной линии со светофором. Раньше
    /// она делила линию с кнопками окна ради экономии 28 точек, и это стоило
    /// двух вещей: у окна не было имени, а номер стоял так близко к светофору,
    /// что читался как четвёртая кнопка.
    ///
    /// Три слота с жёсткими ролями: капсула слева, шестерёнка справа, беда
    /// между ними. Средний тянется и обрезается, крайние не меняют размер
    /// никогда — иначе капсула ездила бы влево-вправо от длины чужой надписи, и
    /// попасть в неё с одного движения стало бы нельзя.
    private var statusBar: some View {
        HStack(spacing: Theme.Metrics.elementSpacing) {
            // Капсула получает свой размер первой: иначе жадный средний слот
            // забирает всю ширину, и пометка профиля обрезается даже когда
            // строка пустая и место есть.
            profilePicker
                .layoutPriority(1)

            // Тот же приём, что и у середины панели: место занимает пустой
            // прямоугольник, а надпись кладётся накладкой и на размер не влияет
            // вовсе.
            //
            // `minWidth` — то, что капсуле забирать нельзя. Иначе длинная
            // пометка съедала бы слот беды целиком, а беда важнее пометки:
            // пометку оператор и так знает, он сам за этой машиной сидит.
            Color.clear
                .frame(
                    minWidth: Theme.Metrics.troubleSlotMinWidth,
                    maxWidth: .infinity,
                    maxHeight: .infinity
                )
                .compatOverlay(alignment: .leading) { troubleLabel }
                .clipped()

            iconButton("Lucide/sliders-horizontal", label: "Настройки") {
                NSApp.sendAction(#selector(AppDelegate.showSettingsWindow(_:)), to: nil, from: nil)
            }
        }
        .frame(height: Theme.Metrics.statusBarHeight)
        // Место под полосу заголовка занимает `titleBar` сверху, здесь остаётся
        // только воздух до неё.
        .padding(.top, Theme.Gap.titleToStatus)
    }

    /// Кнопка выбора профиля: точка состояния, номер, шеврон.
    ///
    /// Состояние и профиль в одном контроле намеренно. Это один вопрос, а не
    /// два — «кто я и на линии ли я», — и разводить его по разным углам панели
    /// значит заставлять глаз собирать ответ из двух мест.
    ///
    /// В разговоре капсула не нажимается: смена профиля и отключение снимают
    /// регистрацию и закрывают диалоги (M6b). Гаснет при этом только шеврон —
    /// номер и точка остаются в полную силу, потому что читать их надо и в
    /// разговоре.
    private var profilePicker: some View {
        Button {
            anchor.popUp(menu: makeProfileMenu())
        } label: {
            HStack(spacing: Theme.Metrics.tightSpacing) {
                Circle()
                    .fill(model.isOfflineByChoice ? Theme.Palette.offline : statusColor)
                    .frame(
                        width: Theme.Metrics.statusDotDiameter,
                        height: Theme.Metrics.statusDotDiameter
                    )

                Text(model.panelStatusTitle)
                    .font(Theme.Text.statusNumber)
                    .lineLimit(1)

                if let label = model.panelStatusLabel {
                    EmojiText(text: label, font: Theme.Text.statusDetail, size: 11)
                        .compatForeground(Theme.Palette.textTertiary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        // Уступает место всему остальному: номер и шеврон
                        // обязаны остаться целыми, пометка — нет.
                        .layoutPriority(-1)
                }

                if model.canOpenProfileMenu {
                    // Шеврон — единственное, чем капсула сообщает, что она
                    // кнопка со списком, а не подпись. Иконки в комплекте нет,
                    // и рисовать её незачем: `ChevronDown` — форма.
                    ChevronDown()
                        .compatForeground(Theme.Palette.textTertiary)
                }
            }
            .padding(.horizontal, Theme.Metrics.sectionSpacing)
            .frame(height: Theme.Metrics.profilePickerHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .graphiteSurface(.profile, cornerRadius: pickerRadius, shadow: false)
        .hoverHighlight(cornerRadius: pickerRadius, isEnabled: model.canOpenProfileMenu)
        .disabled(!model.canOpenProfileMenu)
        .compatBackground { MenuAnchorView(anchor: anchor) }
        .compatAccessibilityLabel("Профиль \(model.panelStatusTitle)")
    }

    private var pickerRadius: CGFloat {
        Theme.Radius.capsule(height: Theme.Metrics.profilePickerHeight)
    }

    private func makeProfileMenu() -> NSMenu {
        let menu = NSMenu()

        for profile in model.profiles {
            let item = NSMenuItem(
                // Номер и пометка одной строкой: пометка — единственное, чем
                // два профиля одного добавочного различаются.
                title: model.profileMenuTitle(profile),
                action: nil,
                keyEquivalent: ""
            )
            item.state = (!model.isOfflineByChoice && profile.id == model.activeProfileID)
                ? .on
                : .off
            item.onSelect = { Task { await model.goOnline(profile: profile.id) } }
            menu.addItem(item)
        }

        menu.addItem(.separator())

        let offline = NSMenuItem(
            title: NSLocalizedString("Отключён", comment: "пункт меню профиля"),
            action: nil,
            keyEquivalent: ""
        )
        offline.state = model.isOfflineByChoice ? .on : .off
        offline.onSelect = { Task { await model.goOffline() } }
        menu.addItem(offline)

        return menu
    }

    /// Слот беды между капсулой и шестерёнкой.
    ///
    /// Пустует почти весь день, и это правильно: место здесь занято не текстом,
    /// а его возможностью — появление надписи не должно ничего двигать.
    /// Обычное состояние сюда не пишется вовсе, его несёт цвет точки слева.
    @ViewBuilder
    private var troubleLabel: some View {
        if model.trouble == nil, let version = model.updateReadyVersion {
            // Слот один, и беда важнее обновления: сломанная машина — это
            // сейчас, а обновление подождёт до следующего предложения.
            // Поэтому обновление показывается только когда беды нет.
            updateLabel(version)
        } else if let trouble = model.trouble {
            if trouble.opensSettings {
                // Чинит человек — значит, надпись обязана вести туда, где чинят.
                // Ведёт в «Настройки», а оттуда в «Управление» по
                // административному паролю: и учётку, и пароль профиля заводит
                // администратор, а оператор пароля от добавочного не знает.
                Button {
                    NSApp.sendAction(#selector(AppDelegate.showSettingsWindow(_:)), to: nil, from: nil)
                } label: {
                    troubleContent(trouble)
                }
                .buttonStyle(.plain)
            } else {
                // Чинится само: сеть вернётся, сервер ответит. Нажимать не на
                // что, и делать вид, что есть, — обман.
                //
                // Подсказки с подробностями здесь тоже нет: на Catalina её не
                // существует, а вторая правда в двух местах хуже одной.
                // Подробности живут в журнале.
                troubleContent(trouble)
            }
        } else if let notice = model.panelNotice {
            // Самое тихое: беда и обновление важнее. Гаснет само.
            HStack(spacing: Theme.Metrics.tightSpacing) {
                CompatSymbol(name: "bell", size: Theme.Icon.small)
                Text(verbatim: notice)
                    .font(Theme.Text.statusDetail)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .truncationMode(.tail)
            }
        }
    }

    /// «Обновить» — состояние и действие в одном месте (M7h).
    ///
    /// Без неё «обновление скачано и ждёт» существовало бы только в момент
    /// показа окна: между предложениями раз в полчаса панель выглядела бы так,
    /// будто ничего не происходит. Нажатие ведёт туда же, куда кнопка в
    /// предложении, и так же не сработает в разговоре.
    private func updateLabel(_ version: String) -> some View {
        Button {
            NSApp.sendAction(#selector(AppDelegate.installUpdate(_:)), to: nil, from: nil)
        } label: {
            HStack(spacing: Theme.Metrics.tightSpacing) {
                CompatSymbol(name: "arrow.down.circle", size: Theme.Icon.small)
                Text("Обновить до \(version)")
                    .font(Theme.Text.statusDetail)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                    .truncationMode(.tail)
            }
        }
        .buttonStyle(.plain)
        // В разговоре не нажимается по той же причине, по которой не
        // нажимается капсула профиля: установка снимает регистрацию.
        .disabled(model.isInCall)
    }

    private func troubleContent(_ trouble: AppModel.Trouble) -> some View {
        HStack(spacing: Theme.Metrics.tightSpacing) {
            if let symbol = trouble.symbol {
                CompatSymbol(name: symbol, size: Theme.Icon.small)
            }

            Text(trouble.text)
                .font(Theme.Text.statusDetail)
                .lineLimit(1)
                // Сжимается, но до предела: ниже 0.85 надпись перестаёт
                // читаться, и честнее обрезать хвост, чем показать нечитаемое.
                .minimumScaleFactor(0.85)
                .truncationMode(.tail)

            if trouble.opensSettings {
                CompatSymbol(name: "exclamationmark.circle", size: Theme.Icon.small)
            }
        }
        .compatForeground(
            trouble.isFailure ? Theme.Palette.failure : Theme.Palette.textSecondary
        )
        .contentShape(Rectangle())
    }

    private var statusColor: Color {
        switch model.registration {
        case .idle: Theme.Palette.offline
        case .registering, .unregistering: Theme.Palette.connecting
        case .registered: Theme.Palette.registered
        case .failed: Theme.Palette.failure
        }
    }

    private func iconButton(
        _ symbol: String,
        label: LocalizedStringKey,
        action: @escaping () -> Void
    ) -> some View {
        // Квадрат нажатия — **внутри** подписи кнопки, а не рамкой снаружи.
        //
        // Снаружи он был декорацией: подсветка под курсором занимала все
        // 22 точки, а щёлкать приходилось по самому значку в 12 — кнопка
        // подсвечивалась и не нажималась, и промах читался как «шестерёнка
        // сломалась». `contentShape` очерчивает область только у того, к чему
        // приложен, и приложен он был к значку.
        Button(action: action) {
            CompatSymbol(name: symbol, size: Theme.Icon.medium)
                .compatForeground(Theme.Palette.textSecondary)
                .frame(
                    width: Theme.Metrics.statusIconHitSize,
                    height: Theme.Metrics.statusIconHitSize
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverHighlight(cornerRadius: 6)
        .compatAccessibilityLabel(label)
    }

    // MARK: - Ярус 2: изменчивая середина и неподвижный низ

    /// Всё, что ниже шапки: ряд управления, сетка или поле перевода, нижняя
    /// полоса. Получает остаток окна целиком.
    ///
    /// Нижняя полоса прижата к низу окна, а не к сетке: между ними стоит
    /// распорка. Пока окно наименьшей высоты, распорка нулевая и всё как
    /// прежде; когда растянуто — прибавки забирают почти всё, и распорке
    /// остаются доли точки от округления.
    private func lower(in size: CGSize) -> some View {
        let extra = stretch(forLowerHeight: size.height)

        // Промежутки заданы поштучно, поэтому у стопки собственного шага нет.
        return VStack(spacing: 0) {
            // Громкость и клавиши видны и в покое: прятать их значит менять
            // геометрию панели ровно в момент ответа на вызов.
            CallControls(volumeExtra: extra.volume)

            if !model.usableMacros.isEmpty {
                Color.clear.frame(height: Theme.Gap.controlsToMacros)
                MacroGrid(
                    keyHeight: macroKeyHeight + extra.keys,
                    tallestLabel: $tallestMacroLabel,
                    measuredFor: $macroLabelsMeasuredFor
                )
            }

            Spacer(minLength: 0)

            bottomBar()
                .padding(.top, Theme.Gap.macrosToAction)
        }
        // Рамка — явная и с выравниванием по верху. `GeometryReader` на
        // Catalina ставит содержимое по центру, а не в угол, как с Big Sur.
        .frame(width: size.width, height: size.height, alignment: .top)
    }

    /// Шапка: поле набора в покое, собеседник с таймером в разговоре, два поля
    /// при двух линиях. Высота у всех трёх одна и та же.
    @ViewBuilder
    private var header: some View {
        if model.lines.count > 1 {
            // Две линии — два поля вместо одного, в том же слоте.
            //
            // Отдельной полосы линий нет: линия и есть собеседник, и показывать
            // их порознь значит дважды писать одно и то же.
            VStack(spacing: Theme.Metrics.tightSpacing) {
                ForEach(model.lines.prefix(2)) { line in
                    LineField(line: line, now: now)
                }
            }
            .frame(height: Theme.Metrics.headerHeight)
        } else {
            CallHeader(now: now)
        }
    }

    // MARK: - Ярус 3: неподвижный низ

    /// Две кнопки, обе всегда на своём месте и в обоих видах панели.
    ///
    /// «История» стоит здесь, а не в полосе заголовка, потому что нужна
    /// постоянно: перезвонить по пропущенному — основной способ исходящего
    /// звонка. Её ширина задана жёстко, чтобы кнопка звонка не меняла размер
    /// от подписи; в растянутом окне она растёт вместе с окном, в той же доле.
    private func bottomBar() -> some View {
        HStack(spacing: Theme.Metrics.elementSpacing) {
            callButton(height: Theme.Metrics.actionHeight)

            Button {
                NSApp.sendAction(#selector(AppDelegate.showCallHistoryWindow(_:)), to: nil, from: nil)
            } label: {
                VStack(spacing: Theme.Metrics.hairSpacing) {
                    LucideIcon(name: "history", size: Theme.Icon.large + 2)
                    Text("История")
                        .font(Theme.Text.actionCaption)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .frame(
                width: Theme.Metrics.historyWidth,
                height: Theme.Metrics.actionHeight
            )
            .graphiteSurface(.control)
            .hoverHighlight(cornerRadius: Graphite.cornerRadius)
            .compatAccessibilityLabel("История звонков")
        }
    }

    private var isCallButtonEnabled: Bool {
        model.isInCall || (model.canPlaceCall && model.hasDialedNumber)
    }

    private func callButton(height: CGFloat) -> some View {
        Button {
            Task {
                if model.isInCall {
                    await model.hangUp()
                } else {
                    await model.placeCall()
                }
            }
        } label: {
            HStack(spacing: Theme.Metrics.sectionSpacing) {
                if model.isInCall {
                    LucideIcon(name: "phone-off", size: Theme.Icon.large + 2)
                } else {
                    LucideIcon(name: "phone", size: Theme.Icon.large + 2)
                }
                Text(model.isInCall ? "Завершить" : "Позвонить")
            }
            .font(Theme.Text.controlLabel)
            .compatForeground(.white)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .graphiteSurface(model.isInCall ? .decline : .answer)
            .contentShape(Rectangle())
        }
        // Высота — кнопке, а не подписи: см. клавишу макроса.
        .frame(height: height)
        // Заливка задана явно, а не через .borderedProminent с tint: у того
        // радиус меньше макетного, а в неактивном окне акцент выцветает в
        // серый — панель висит поверх CRM и активной бывает редко.
        .buttonStyle(.plain)
        .hoverHighlight(cornerRadius: Graphite.cornerRadius, isEnabled: isCallButtonEnabled)
        .disabled(!isCallButtonEnabled)
        // Системное затемнение выключенной кнопки на стеклянном фоне почти не
        // видно, и ярко-зелёная «Позвонить» выглядит рабочей, хотя ещё нет.
        .opacity(isCallButtonEnabled ? 1 : 0.4)
    }

    #if DEBUG
    /// Ждёт регистрации перед отладочным звонком: без неё Asterisk ответит 401
    /// и звонок не состоится.
    private func waitForRegistration(timeout: Interval = .seconds(15)) async -> Bool {
        let deadline = MonotonicClock.now + timeout
        while MonotonicClock.now < deadline {
            if model.isConnected { return true }
            try? await Task.sleep(.milliseconds(200))
        }
        return model.isConnected
    }
    #endif

    private func showIncomingCallDemo() {
        guard model.lines.isEmpty else { return }
        incomingCall.show(
            subject: IncomingCallSubject(
                // Боевая форма раздачи: добавочный колл-центра и просьба
                // автоответа, по которой она и опознаётся.
                callerNumber: "712",
                callerName: "Call_Center",
                requestsAutoAnswer: true,
                ownNumber: model.settings.account.username,
                queueRules: model.settings.queues.rules
            ),
            policy: model.settings.incomingCall,
            onAnswer: {},
            onDecline: {}
        )
    }
}

/// Шапка одной линии: поле набора в покое, собеседник и таймер в разговоре.
///
/// Высота одна на оба состояния — внутри меняется только содержимое. Иначе при
/// ответе на вызов шапка вырастала бы и сдвигала вниз всё, что под ней.
struct CallHeader: View {

    @EnvironmentObject private var model: AppModel

    let now: Date

    var body: some View {
        content
            .frame(height: Theme.Metrics.headerHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Поле 14 по бокам, как `Padding="14,0"` у поля набора Windows.
            .padding(.horizontal, 14)
            .graphiteSurface(.call)
    }

    @ViewBuilder
    private var content: some View {
        if model.isInCall {
            // Имя крупно, под ним номер и состояние одной строкой: нет номера —
            // состояние у левого края. Время разговора — всегда на одном
            // месте: крупными жирными цифрами справа внизу.
            VStack(alignment: .leading, spacing: Theme.Metrics.hairSpacing) {
                Text(title)
                    .font(Theme.Text.callerName)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)

                HStack(alignment: .lastTextBaseline, spacing: Theme.Metrics.tightSpacing) {
                    // Номер показывается только когда крупным идёт имя, иначе
                    // он повторил бы сам себя. На раздаче и на звонке по сделке
                    // решает `IncomingCallSubject`, тот же, что и в окне входящего.
                    if let number = secondaryNumber {
                        Text(number)
                            .font(Theme.Text.callerNumber)
                            .compatForeground(Theme.Palette.textSecondary)
                            .lineLimit(1)
                            .layoutPriority(-1)

                        Text("·")
                            .font(Theme.Text.callerNumber)
                            .compatForeground(Theme.Palette.textTertiary)
                    }

                    // Пока звуковая карта открывается, разговор уже идёт и
                    // показан, а подпись говорит, почему кнопки ещё серые.
                    // Без микрофона — красным: клиент слышит тишину.
                    Text(status)
                        .font(Theme.Text.callerNumber)
                        // Золотистым всегда — тем же, что «Гудки…»: состояние
                        // должно читаться с одного взгляда.
                        .compatForeground(
                            model.activeLine?.isMicrophoneMissing == true
                                ? Theme.Palette.failure
                                : Theme.Palette.connecting
                        )
                        .lineLimit(1)

                    Spacer(minLength: 0)

                    if model.callPhase == .active, !model.isActiveMediaStarting, model.activeLine?.media != nil {
                        CallMicrophoneMeter(levels: model.audioLevels)
                            .padding(.horizontal, 6)
                            .alignmentGuide(.lastTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    }

                    if let duration {
                        // Ниже, но шире: разрядка вместо кегля — `width` у шрифта
                        // только с macOS 13, `kerning` есть с 10.15.
                        Text(duration)
                            .font(Theme.Text.callTimerLarge)
                            .kerning(1.5)
                            .compatMonospacedDigit()
                    }
                }
                // Высота строки — под крупное время с самого начала: иначе в
                // момент ответа имя подскакивало бы вверх ради цифр.
                .frame(height: Theme.Metrics.callTimerRowHeight, alignment: .bottom)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            DialedNumberField()
        }
    }

    /// Состояние линии рядом с номером: «Набор…», «Разговор», удержание.
    private var status: String {
        model.isActiveMediaStarting
            ? NSLocalizedString("Звук подключается…", comment: "состояние линии, пока открывается звуковая карта")
            : model.callStatus
    }

    /// Номер мелкой строкой — или ничего.
    ///
    /// У входящего решение принимает разбор вызова: он же прячет мобильный
    /// клиента на раздаче. У исходящего разбора нет и быть не может — номер
    /// набрал сам оператор, — поэтому там правило прежнее: номер под именем,
    /// если имя есть.
    private var secondaryNumber: String? {
        guard let line = model.activeLine else { return nil }
        if let subject = line.subject { return subject.secondaryNumber }
        let name = line.displayName ?? ""
        return name.isEmpty || line.peer.isEmpty ? nil : line.peer
    }


    /// Крупная строка: про что вызов, а не откуда он пришёл.
    ///
    /// До 27 августа 2026 здесь стояло `displayName ?? peer` — то есть шапка
    /// печатала то, что приехало в `From`, и знать не знала про разбор,
    /// которым живёт окно входящего. Оператор видел «Вызов по сделке» на
    /// входящем и собственный добавочный «172» через секунду после ответа, а
    /// на раздаче — скрытый в окне мобильный клиента, показанный крупно в
    /// панели.
    private var title: String {
        guard let line = model.activeLine else { return "" }
        if let subject = line.subject { return subject.headline }
        let name = line.displayName ?? ""
        return name.isEmpty ? line.peer : name
    }

    private var duration: String? {
        guard let connectedAt = model.activeLine?.connectedAt else { return nil }
        let seconds = max(Int(now.timeIntervalSince(connectedAt)), 0)
        return String(format: "%02d:%02d", seconds / 60, seconds % 60)
    }
}

/// Компактный индикатор уровня микрофона в строке активного разговора.
///
/// Подписан на общий `AudioLevels` отдельно от `CallHeader` и `PhonePanelView`,
/// чтобы обновление двадцать раз в секунду перерисовывало только эту полосу и
/// не сбрасывало показания шкалы в настройках «Звук».
private struct CallMicrophoneMeter: View {

    @ObservedObject var levels: AudioLevels

    private static let segments = 11

    var body: some View {
        HStack(spacing: 2) {
            ForEach(0..<Self.segments, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(fill(for: index))
            }
        }
        .frame(width: 44, height: 6)
        .compatAnimation(.linear(duration: 0.05), value: litSegments)
        .compatHelp("Микрофон")
        .compatAccessibilityLabel("Микрофон")
    }

    private var displayLevel: Float { sqrt(max(levels.input, 0)) }

    private var litSegments: Int {
        Int((displayLevel * Float(Self.segments)).rounded())
    }

    private var peakSegment: Int {
        Int((sqrt(max(levels.inputPeak, 0)) * Float(Self.segments)).rounded()) - 1
    }

    private func fill(for index: Int) -> Color {
        if index < litSegments { return Color.green }
        if index == peakSegment, peakSegment >= litSegments { return Color.green.opacity(0.7) }
        return Theme.Palette.textTertiary.opacity(0.35)
    }
}

/// Поле одной линии, когда линий две. Нажатие переводит звук на неё.
struct LineField: View {

    @EnvironmentObject private var model: AppModel

    let line: AppModel.CallLine
    let now: Date

    private var isActive: Bool { line.id == model.activeLineID }

    private var isSwitchable: Bool {
        !isActive && !model.isSwitchingLines && !model.isTransferring
    }

    var body: some View {
        Button {
            Task { await model.switchLine(to: line.id) }
        } label: {
            HStack(spacing: Theme.Metrics.elementSpacing) {
                // Точка стоит в колонке шириной с точку капсулы, а не по своему
                // размеру: она мельче (6 против 8), и выровненные по краю
                // кружки разошлись бы центрами. Колонка выравнивает именно
                // центры — глаз считывает их, а не края.
                Circle()
                    .fill(isActive ? Theme.Palette.registered : Theme.Palette.textTertiary)
                    .frame(
                        width: Theme.Metrics.lineDotDiameter,
                        height: Theme.Metrics.lineDotDiameter
                    )
                    .frame(width: Theme.Metrics.statusDotDiameter)

                // То же правило, что в шапке: линия на удержании не имеет
                // права показывать номер, скрытый на входящем.
                Text(line.subject?.headline ?? (
                    line.displayName?.isEmpty == false ? line.displayName! : line.title
                ))
                    .font(Theme.Text.lineTitle)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(status)
                    .font(Theme.Text.callerNumber)
                    .compatMonospacedDigit()
                    .compatForeground(isActive ? Theme.Palette.textSecondary : Theme.Palette.textTertiary)
                    .lineLimit(1)
            }
            // Столько же, сколько внутри капсулы профиля: тогда обе точки
            // встают на одну вертикаль — в 20 точках от края окна.
            .padding(.horizontal, Theme.Metrics.sectionSpacing)
            .frame(maxWidth: .infinity)
            .frame(height: Theme.Metrics.lineFieldHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Звучащая линия выделена заливкой, ждущая приглушена: перепутать их
        // значит говорить в тишину.
        .compatBackground {
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.primary.opacity(isActive ? 0.10 : 0.05))
        }
        .hoverHighlight(cornerRadius: 6, isEnabled: isSwitchable)
        .disabled(!isSwitchable)
    }

    private var status: String {
        guard let connectedAt = line.connectedAt else { return line.status }
        let seconds = max(Int(now.timeIntervalSince(connectedAt)), 0)
        let timer = String(format: "%02d:%02d", seconds / 60, seconds % 60)
        return line.isOnHold
            ? String(format: NSLocalizedString("%@ · удержание", comment: "линия на удержании"), timer)
            : String(format: NSLocalizedString("%@ · разговор", comment: "линия в разговоре"), timer)
    }
}

/// Поле набора номера.
///
/// Настоящее текстовое поле, а не текст: дайлпада больше нет, номер вводится с
/// клавиатуры — значит поле обязано быть полем. Отсюда бесплатно берутся
/// backspace, выделение, ⌘C и ⌘V, которых в панели не было.
struct DialedNumberField: View {

    @EnvironmentObject private var model: AppModel

    var body: some View {
        HStack(spacing: Theme.Metrics.elementSpacing) {
            NumberField(
                text: Binding(
                    get: { model.dialedNumber },
                    set: { number in
                        // Правка руками выводит поле из истории: после неё оно
                        // уже не «пункт списка», и следующая стрелка вверх
                        // обязана начать сначала.
                        if number != model.dialedNumber { model.resetDialHistoryPosition() }
                        // Тон — одной набранной цифре, а не вставке и не
                        // стиранию: вставленный из CRM номер, прозвеневший
                        // одиннадцатью тонами разом, — это шум, а не отклик.
                        if let key = Self.typedKey(old: model.dialedNumber, new: number) {
                            model.playKeyTone(key)
                        }
                        model.dialedNumber = number
                    }
                ),
                // `NSTextField` из AppKit: подсказке нужна готовая строка,
                // ключом литерал здесь не станет.
                placeholder: NSLocalizedString("Номер", comment: "подсказка в поле набора"),
                fontSize: Theme.Metrics.dialedNumberSize,
                isEnabled: model.canPlaceCall,
                onSubmit: { Task { await model.placeCall() } },
                onCancel: { model.clearDialedNumber() },
                onHistoryStep: { model.stepDialHistory($0) }
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            // Гаснет вместе с рядом управления и макросами: без регистрации
            // набирать некуда, и поле должно выглядеть так же, как остальное
            // недоступное, а не как единственное живое место в панели.
            .opacity(model.canPlaceCall ? 1 : Theme.Metrics.disabledOpacity)

            if model.hasDialedNumber {
                Button {
                    model.clearDialedNumber()
                } label: {
                    CompatSymbol(name: "xmark.circle.fill", size: Theme.Icon.medium)
                        .compatForeground(Theme.Palette.textTertiary)
                }
                .buttonStyle(.borderless)
                .compatAccessibilityLabel("Очистить номер")
            }
        }
    }

    /// Какую клавишу набрали, если правка — ровно одна добавленная клавиша
    /// набора. Место не важно: цифру вписывают и в середину номера.
    static func typedKey(old: String, new: String) -> Character? {
        guard new.count == old.count + 1 else { return nil }
        let prefix = zip(old, new).prefix { $0 == $1 }.count
        let key = new[new.index(new.startIndex, offsetBy: prefix)]
        guard key.isASCII, key.isNumber || "*#+".contains(key) else { return nil }
        return key
    }
}

/// Громкость собеседника и микрофона, под ними клавиши-значки разговора.
///
/// **С ноября 2026, как в Windows и Linux.** КЦ постоянно подстраивает
/// громкость собеседника и свою, а «Удержать», «Перевести» и «Конференция»
/// нужны редко. Поэтому громкость — два широких фрейма высотой с поле номера,
/// а действия — три маленькие клавиши-значки в один ряд. Без ползунков
/// («Оформление → Ползунки громкости на главном окне») в ряду появляется
/// четвёртая клавиша — микрофон.
///
/// От случайных щелчков «Удержать» и «Конференция» спрашивают подтверждение;
/// пока вопрос открыт, клавиша подсвечена, а в вопросе стоит её значок. Номер
/// перевода — всплывающим окном над клавишей, а не на месте макросов.
///
/// Видно и в покое, но выключенным — иначе появление сдвигало бы сетку
/// макросов в момент ответа на вызов.
struct CallControls: View {

    @EnvironmentObject private var model: AppModel

    /// Прибавка к высоте каждого фрейма громкости в растянутом окне.
    var volumeExtra: CGFloat = 0

    /// Какой вопрос сейчас открыт.
    enum Confirmation { case hold, conference }
    @State private var confirming: Confirmation?

    /// Громкость собеседника до «Собеседник» — к ней вернёт повторное нажатие.
    @State private var peerVolumeBeforeMute: Double?

    /// Высота блока. Нужна расчёту высоты окна, поэтому объявлена здесь, рядом с
    /// вёрсткой, а не повторена числом в панели.
    static func height(showsVolume: Bool, volumeExtra: CGFloat = 0) -> CGFloat {
        let volume = showsVolume
            ? (Theme.Metrics.volumeFrameHeight + volumeExtra + Theme.Metrics.panelGap) * 2
            : 0
        return volume + Theme.Metrics.callKeyHeight
    }

    private var showsVolume: Bool { model.settings.showsPanelVolume }

    var body: some View {
        VStack(spacing: Theme.Metrics.panelGap) {
            if showsVolume {
                peerVolume
                microphoneVolume
            }
            keys
        }
        .frame(height: Self.height(showsVolume: showsVolume, volumeExtra: volumeExtra))
        // Щелчок мимо открытого вопроса или поля перевода закрывает его и
        // срабатывает дальше — «Завершить» с первого нажатия, как в Linux
        // 1.0.6. Системное всплывающее окно закрывается само, но щелчок, его
        // закрывший, до кнопки под ним не доходит.
        .compatBackground {
            ClickThroughMonitor(isActive: confirming != nil || model.isTransferEntryVisible) {
                confirming = nil
                model.cancelTransferEntry()
            }
        }
    }

    // MARK: Громкость

    private var peerVolume: some View {
        let volume = model.settings.audio.playbackVolume
        return VolumeFrame(
            title: "Собеседник",
            symbol: "Lucide/headphones",
            isMuted: volume == 0,
            value: Binding(
                get: { model.settings.audio.playbackVolume },
                set: { model.settings.audio.playbackVolume = $0 }
            ),
            range: AppSettings.AudioSettings.playbackVolumeRange,
            extra: volumeExtra
        ) {
            if volume == 0 {
                model.settings.audio.playbackVolume = peerVolumeBeforeMute ?? 1
                peerVolumeBeforeMute = nil
            } else {
                peerVolumeBeforeMute = volume
                model.settings.audio.playbackVolume = 0
            }
        }
    }

    /// Ползунок микрофона при выключенном микрофоне стоит в нуле, но усиление
    /// в настройках не трогает: выключение — состояние разговора, а не выбор
    /// громкости, и пережить перезапуск оно не должно. Потянули ползунок —
    /// микрофон включается.
    private var microphoneVolume: some View {
        VolumeFrame(
            title: "Микрофон",
            symbol: model.isMicrophoneMuted ? "Lucide/mic-off" : "Lucide/mic",
            isMuted: model.isMicrophoneMuted,
            value: Binding(
                get: { model.isMicrophoneMuted ? 0 : model.settings.audio.microphoneGain },
                set: { new in
                    if model.isMicrophoneMuted { model.toggleMicrophone() }
                    model.settings.audio.microphoneGain = new
                }
            ),
            range: AppSettings.AudioSettings.microphoneGainRange,
            extra: volumeExtra,
            // Как в настройках: при автоусилении ручка ничего не меняет.
            isSliderEnabled: !model.settings.audio.automaticGainControl
        ) {
            model.toggleMicrophone()
        }
    }

    // MARK: Клавиши

    private var keys: some View {
        HStack(spacing: Theme.Metrics.panelGap) {
            key(
                symbol: model.isOnHold ? "Lucide/play" : "Lucide/pause",
                label: model.isOnHold ? "Вернуть" : "Удержать",
                isOn: model.isOnHold || (confirming == .hold && model.canHold),
                isEnabled: model.canHold
            ) {
                // Снять удержание — сразу; поставить — с вопросом.
                if model.isOnHold {
                    Task { await model.toggleHold() }
                } else {
                    confirming = .hold
                }
            }
            .popover(isPresented: confirmationBinding(.hold, while: model.canHold && !model.isOnHold), arrowEdge: .top) {
                ConfirmationPopover(
                    symbol: "Lucide/pause",
                    question: "Поставить на удержание?",
                    action: "Удержать"
                ) { confirmed in
                    confirming = nil
                    // Пока вопрос висел, разговор мог кончиться или уйти на
                    // удержание с той стороны: тогда ответ уже ни о чём.
                    if confirmed, model.canHold, !model.isOnHold { Task { await model.toggleHold() } }
                }
            }

            key(
                symbol: "Lucide/users-round",
                label: "Конференция",
                isOn: (model.activeLine?.isConferenceCommandSent ?? false)
                    || (confirming == .conference && model.canStartConference),
                isEnabled: model.canStartConference
            ) {
                confirming = .conference
            }
            .popover(isPresented: confirmationBinding(.conference, while: model.canStartConference), arrowEdge: .top) {
                ConfirmationPopover(
                    symbol: "Lucide/users-round",
                    question: "Создать конференцию?",
                    action: "Создать"
                ) { confirmed in
                    confirming = nil
                    if confirmed { model.startConference() }
                }
            }

            key(
                symbol: "Lucide/phone-forwarded",
                label: "Перевести",
                isOn: model.isTransferEntryVisible,
                isEnabled: model.canTransfer && !model.isTransferEntryVisible
            ) {
                model.showTransferEntry()
            }
            .popover(
                isPresented: Binding(
                    get: { model.isTransferEntryVisible },
                    set: { if !$0 { model.cancelTransferEntry() } }
                ).deferred(),
                arrowEdge: .top
            ) {
                // Всплывающее окно — своя иерархия: модель передаётся явно, как
                // у листов в настройках. Без неё `@EnvironmentObject` роняет
                // приложение на системах, где окружение не наследуется.
                TransferEntry()
                    .environmentObject(model)
                    .frame(width: 240)
                    .padding(Theme.Metrics.contentPadding)
            }

            if !showsVolume {
                key(
                    symbol: model.isMicrophoneMuted ? "Lucide/mic-off" : "Lucide/mic",
                    label: model.isMicrophoneMuted ? "Микрофон выкл." : "Микрофон",
                    isOn: model.isMicrophoneMuted,
                    isWarning: true,
                    // И в покое: заглушённым микрофон и поднимется на звонке.
                    isEnabled: true
                ) {
                    model.toggleMicrophone()
                }
            }
        }
        .frame(height: Theme.Metrics.callKeyHeight)
    }

    /// Вопрос открыт, только пока само действие ещё возможно: разговор
    /// кончился — вопрос закрывается сам.
    private func confirmationBinding(_ kind: Confirmation, while isPossible: Bool) -> Binding<Bool> {
        Binding(
            get: { confirming == kind && isPossible },
            set: { if !$0, confirming == kind { confirming = nil } }
        ).deferred()
    }

    private func key(
        symbol: String,
        label: LocalizedStringKey,
        isOn: Bool,
        isWarning: Bool = false,
        isEnabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            CompatSymbol(name: symbol, size: Theme.Icon.medium + 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(height: Theme.Metrics.callKeyHeight)
        // Включённая клавиша — серым, как в Windows; выключенный микрофон —
        // насыщенным красным с белым значком: его нельзя не заметить.
        .compatForeground(isOn && isWarning ? Color.white : Color.primary)
        .graphiteSurface(isOn ? (isWarning ? .decline : .selected) : .control)
        .hoverHighlight(cornerRadius: Graphite.cornerRadius, isEnabled: isEnabled)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1 : Theme.Metrics.disabledOpacity)
        .compatAccessibilityLabel(label)
    }
}

/// Фрейм громкости: заголовок-кнопка и проценты сверху, ползунок во всю
/// ширину снизу.
///
/// Заголовок — кнопка: «Собеседник» уводит звук собеседника в ноль,
/// «Микрофон» выключает микрофон; выключенное краснеет.
private struct VolumeFrame: View {

    let title: LocalizedStringKey
    let symbol: String
    let isMuted: Bool
    @Binding var value: Double
    let range: ClosedRange<Double>
    let extra: CGFloat
    var isSliderEnabled = true
    let onToggle: () -> Void

    var body: some View {
        VStack(spacing: Theme.Metrics.tightSpacing) {
            Spacer(minLength: 0)
            HStack(spacing: Theme.Metrics.elementSpacing) {
                Button(action: onToggle) {
                    HStack(spacing: Theme.Metrics.tightSpacing + 2) {
                        CompatSymbol(name: symbol, size: Theme.Icon.medium)
                        Text(title)
                            .font(Theme.Text.statusDetail.weight(isMuted ? .semibold : .regular))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, Theme.Metrics.sectionSpacing)
                    .frame(height: 24)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .compatForeground(isMuted ? Color.white : Color.primary)
                .graphiteSurface(isMuted ? .decline : .control, cornerRadius: 6, shadow: false)
                .hoverHighlight(cornerRadius: 6)

                Spacer(minLength: 0)

                Text(String(format: "%.0f %%", value * 100))
                    .font(Theme.Text.statusDetail.weight(.semibold))
                    .compatMonospacedDigit()
            }

            VolumeSlider(value: $value, range: range)
                .disabled(!isSliderEnabled)
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
        .frame(height: Theme.Metrics.volumeFrameHeight + extra)
        .graphiteSurface(.call)
    }
}

/// Вопрос перед действием, которое легко нажать случайно.
private struct ConfirmationPopover: View {

    let symbol: String
    let question: LocalizedStringKey
    let action: LocalizedStringKey
    let onAnswer: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Metrics.sectionSpacing) {
            HStack(spacing: Theme.Metrics.sectionSpacing) {
                CompatSymbol(name: symbol, size: Theme.Icon.medium + 2)
                    .frame(width: 28, height: 28)
                    .graphiteSurface(.selected, cornerRadius: 14, shadow: false)
                Text(question)
                    .font(Theme.Text.controlLabel)
                    .fixedSize()
            }
            HStack(spacing: Theme.Metrics.sectionSpacing) {
                Spacer(minLength: 0)
                Button("Отмена") { onAnswer(false) }
                    .compatCancelShortcut()
                Button(action: { onAnswer(true) }) { Text(action) }
                    .compatProminentButtonStyle()
                    .compatDefaultShortcut()
            }
        }
        .padding(Theme.Metrics.contentPadding + 2)
    }
}

/// Сетка DTMF-макросов на месте бывшего дайлпада.
///
/// Крупная подпись, три в ряд, порядок постоянный: оператор целится в место, а
/// не читает каждый раз. Вне разговора макросы видны, но выключены — набор у
/// сотрудника постоянный, и его раскладка должна запоминаться глазами до того,
/// как начнётся звонок.
struct MacroGrid: View {

    @EnvironmentObject private var model: AppModel

    /// Сколько клавиш в ряду и какой они высоты — задаёт администратор.
    ///
    /// Прежде и то и другое было константой темы. Константа верна для коротких
    /// подписей вроде «Юрист» и неверна для названий отдела: живой прогон
    /// 19 августа 2026 показал, что три в ряд ужимают их до нечитаемого.
    private var columns: Int { model.settings.dtmf.macroColumns }

    /// Высота клавиши вместе с прибавкой от растянутого окна. Считает панель:
    /// ей эта высота нужна для наименьшей высоты окна (`keyHeight(settings:…)`).
    let keyHeight: CGFloat

    /// Самая высокая подпись из всех — столько ей нужно при нынешней ширине
    /// клавиши. Меряется, а не считается по числу знаков: перенос по пробелам
    /// зависит от кегля, языка и самих слов. Хранит панель — см. `keyHeight`.
    @Binding var tallestLabel: CGFloat

    /// По чему считался прошлый замер подписей.
    @Binding var measuredFor: String

    /// Высота клавиши без прибавки: заданная человеком или посчитанная по
    /// подписям.
    ///
    /// В «авто» берётся самая длинная подпись плюс поля, но не ниже нижней
    /// границы: клавиша в одно слово не должна становиться полоской, в неё
    /// целятся мышью. Верхняя граница та же, что у ползунка, — панель стоит
    /// поверх CRM, и расти ей вниз не бесконечно. Растянутое окно эту границу
    /// превышает намеренно: там высоту выбрал человек, а не подпись.
    static func keyHeight(settings: AppSettings.DTMFSettings, tallestLabel: CGFloat) -> CGFloat {
        guard !settings.macroHeightIsManual else { return CGFloat(settings.macroHeight) }
        let needed = tallestLabel + Theme.Metrics.elementSpacing * 2
        let floor = AppSettings.DTMFSettings.defaultMacroHeight
        let range = AppSettings.DTMFSettings.heightRange
        return CGFloat(max(Int(needed.rounded(.up)), floor).clamped(to: range))
    }

    private var rows: [[AppSettings.DTMFSettings.Macro]] {
        let macros = model.usableMacros
        return stride(from: 0, to: macros.count, by: columns).map { start in
            Array(macros[start..<min(start + columns, macros.count)])
        }
    }

    /// По чему считался прошлый замер. Смена подписей или числа колонок
    /// меняет и нужную высоту: без сброса клавиша осталась бы высотой под
    /// подпись, которую уже стёрли.
    private var measurementKey: String {
        "\(columns)|" + model.usableMacros.map(\.title).joined(separator: "|")
    }

    var body: some View {
        VStack(spacing: Theme.Metrics.elementSpacing) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: Theme.Metrics.elementSpacing) {
                    ForEach(row) { macro in
                        macroButton(macro)
                    }
                    // Хвост неполного ряда: пустые места, чтобы кнопки не
                    // расползались по ширине и раскладка не менялась.
                    if row.count < columns {
                        ForEach(0..<(columns - row.count), id: \.self) { _ in
                            Color.clear.frame(maxWidth: .infinity)
                        }
                    }
                }
                // Высота ряда — своя, и это не повтор высоты клавиши.
                //
                // Пустое место в неполном ряду — `Color`, а он тянется по обеим
                // осям без предела. Ряд с таким соседом становится растяжимым, и
                // вся свободная вертикаль панели уходит в него: на живой Big Sur
                // 19 августа 2026 ряды клавиш разъехались тем сильнее, чем
                // больше клавиш добавляли, — потому что каждая новая клавиша
                // рано или поздно оставляет неполный ряд. Три клавиши ровно в
                // ряд не разъезжались никогда, и это сбивало со следа.
                //
                // Хуже того, растяжимый ряд делал замер середины бессмысленным:
                // она сообщала наверх не свою высоту, а высоту окна, и окно
                // подтверждало само себя.
                .frame(height: keyHeight)
            }
        }
        .compatBackground {
            HeightReader { _ in
                if measuredFor != measurementKey {
                    measuredFor = measurementKey
                    tallestLabel = 0
                }
            }
        }
    }

    /// Принимает ли клавиша нажатие прямо сейчас.
    ///
    /// Две причины отказа, и различать их в вёрстке незачем: пока команда идёт
    /// в RTP, молчит вся сетка (тоны уходят очередью, и вторая команда поверх
    /// первой перемешала бы их), а после успеха молчит только нажатая — на
    /// время остывания. Ответ на нажатие при этом даёт строка состояния в
    /// шапке, а не сама клавиша: подпись на ней короткая и меняться не должна.
    private func isEnabled(_ macro: AppSettings.DTMFSettings.Macro) -> Bool {
        model.canSendDTMF && !model.isMacroBusy(macro)
    }

    private func macroButton(_ macro: AppSettings.DTMFSettings.Macro) -> some View {
        Button {
            model.send(macro: macro)
        } label: {
            Text(macro.title)
                .font(Theme.Text.macro)
                // Подпись из одного слова переносить некуда: перенос разорвал бы
                // «Конференция» посреди слова, оставив висячую букву. Такие
                // подписи держим в строку и ужимаем кеглем, из нескольких слов —
                // переносим по пробелам, до трёх строк.
                //
                // Три, а не две: названия отделов у заказчика длиннее наших
                // примеров, и на двух строках хвост уходил в многоточие. Больше
                // трёх бессмысленно — при высоте клавиши по умолчанию четвёртая
                // строка уже не помещается, а высоту задаёт администратор.
                .lineLimit(macro.title.contains(" ") ? 3 : 1)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity)
                // Подпись сообщает свою естественную высоту: по самой длинной
                // из них панель и считает высоту клавиши в режиме «авто».
                // Максимум берётся по всем клавишам — ряды обязаны быть
                // одинаковыми, иначе сетка перестаёт быть сеткой.
                .compatBackground {
                    HeightReader { height in
                        if height > tallestLabel { tallestLabel = height }
                    }
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Высота задаётся кнопке, а не подписи внутри неё.
        //
        // Разница не косметическая. Стиль кнопки добавляет к содержимому своё
        // поле, и оно по версиям системы разное: подпись, ужатая в 58 точек,
        // вместе с полем даёт кнопку выше — на живой Big Sur 19 августа 2026
        // ряды клавиш разъехались, и на глаз это читалось как разные отступы
        // между ними. Пришпиленная снаружи высота — это высота всей кнопки,
        // сколько бы стиль ни хотел добавить.
        .frame(height: keyHeight)
        .graphiteSurface(.macro)
        .hoverHighlight(cornerRadius: Graphite.cornerRadius, isEnabled: isEnabled(macro))
        .disabled(!isEnabled(macro))
        .opacity(isEnabled(macro) ? 1 : Theme.Metrics.disabledOpacity)
    }
}

/// Номер перевода и его подтверждение.
///
/// Собрано на тех же токенах, что и вся панель: системные `roundedBorder` и
/// `bordered` выпадали из окна другим радиусом, рамкой и высотой.
struct TransferEntry: View {

    @EnvironmentObject private var model: AppModel

    /// Высота блока: поле, промежуток и ряд кнопок.
    ///
    /// Объявлена здесь, а не повторена числом в расчёте высоты окна: разъехавшись,
    /// эти два места дают обрезанную кнопку «Перевести» — ровно то, что случилось
    /// до 17 августа 2026, когда высоту окна поле не просило вовсе.
    static var height: CGFloat {
        Theme.Metrics.transferFieldHeight
            + Theme.Metrics.elementSpacing
            + Theme.Metrics.transferButtonHeight
    }

    private func submit() {
        guard model.hasTransferNumber, !model.isTransferring else { return }
        Task { await model.blindTransfer() }
    }

    var body: some View {
        VStack(spacing: Theme.Metrics.elementSpacing) {
            CompatTextField(
                title: "Номер перевода",
                text: Binding(
                    get: { model.transferNumber },
                    set: { model.transferNumber = $0 }
                ),
                onSubmit: submit
            )
            .textFieldStyle(.plain)
            .font(Theme.Text.callerName)
            .lineLimit(1)
            .padding(.horizontal, Theme.Metrics.contentPadding)
            .frame(height: Theme.Metrics.transferFieldHeight)
            .frame(maxWidth: .infinity, alignment: .leading)
            .themedControlSurface()
            .disabled(model.isTransferring)

            HStack(spacing: Theme.Metrics.elementSpacing) {
                button("Отмена", isProminent: false) {
                    model.cancelTransferEntry()
                }
                .disabled(model.isTransferring)

                if model.isTransferring {
                    CompatSpinner()
                        .frame(height: Theme.Icon.medium)
                        .frame(maxWidth: .infinity)
                        .frame(height: Theme.Metrics.transferButtonHeight)
                } else {
                    button("Перевести", isProminent: true, action: submit)
                        .disabled(!model.hasTransferNumber)
                        .opacity(model.hasTransferNumber ? 1 : 0.4)
                }
            }
        }
    }

    private func button(
        _ title: LocalizedStringKey,
        isProminent: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(Theme.Text.controlLabel)
                .compatForeground(isProminent ? Color.white : Color.primary)
                .frame(maxWidth: .infinity)
                .frame(height: Theme.Metrics.transferButtonHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .compatBackground {
            if isProminent {
                RoundedRectangle(cornerRadius: Theme.Radius.control)
                    .fill(Theme.Palette.answer)
            }
        }
        .themedControlSurface()
        .hoverHighlight()
    }
}


/// Прямоугольник со скруглёнными нижними углами.
///
/// Готового такого в SwiftUI нет до macOS 13 (`UnevenRoundedRectangle`), а
/// нижняя планка выпуска — 10.15. Путь строится руками и на всех версиях
/// одинаков.
struct BottomRoundedRectangle: Shape {

    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let r = min(radius, min(rect.width, rect.height) / 2)
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - r, y: rect.maxY),
            control: CGPoint(x: rect.maxX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - r),
            control: CGPoint(x: rect.minX, y: rect.maxY)
        )
        path.closeSubpath()
        return path
    }
}

private extension View {

    /// Обои, если выбраны; иначе прежний фон панели — стекло или графит.
    @ViewBuilder
    func panelBackground(_ background: BackgroundSettings) -> some View {
        if background.isEnabled {
            wallpaperBackground(background)
        } else {
            themedPanelSurface(cornerRadius: 0)
        }
    }
}

/// Щелчок в окне панели при открытом всплывающем окне: закрыть его заранее,
/// чтобы сам щелчок дошёл до того, во что целились.
///
/// Монитор событий, а не жест: щелчок обязан пройти дальше нетронутым.
/// Щелчки внутри самого всплывающего окна (у него своё окно) не трогаются.
private struct ClickThroughMonitor: NSViewRepresentable {

    let isActive: Bool
    let onOutsideClick: () -> Void

    func makeNSView(context: Context) -> MonitorView { MonitorView() }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.onOutsideClick = onOutsideClick
        view.setActive(isActive)
    }

    static func dismantleNSView(_ view: MonitorView, coordinator: ()) {
        view.setActive(false)
    }

    final class MonitorView: NSView {
        var onOutsideClick: () -> Void = {}
        private var monitor: Any?

        func setActive(_ active: Bool) {
            if active, monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
                    if let self, let window = self.window, event.window === window {
                        self.onOutsideClick()
                    }
                    return event
                }
            } else if !active, let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}
