import CallHistory
import SwiftUI

/// Окно «История звонков».
///
/// Отдельным окном, а не вкладкой панели (решение 3 августа 2026). Панель
/// шириной 270 точек и фиксированной высоты — это согласованное свойство
/// продукта, а не текущее состояние вёрстки: она висит поверх CRM весь рабочий
/// день. Список с фильтром и длительностями туда влезает только ценой
/// нечитаемых строк.
///
/// Кнопок удаления здесь нет, и это решение, а не недоделка. История нужна в
/// том числе как свидетельство при разборе жалобы, а свидетельство, которое
/// может убрать заинтересованная сторона, свидетельством не является. Записи
/// уходят по сроку хранения либо вместе с профилем, и то и другое — за паролем
/// администратора.
///
/// **Окно ограничено активным профилем жёстко** (решение 6 августа 2026).
/// «Все профили» здесь нет: если профили — это разные люди за одной машиной, то
/// граница между их звонками не удобство, а граница персональных данных.
/// Профиль назван в заголовке окна и меняется вместе с ним.
///
/// **Не `List`** — по той же причине, по которой в настройках нет `Form`:
/// системный список рисует непрозрачную подложку, и материал под ней не виден.
/// Терять нечего: выбор строки здесь не значит ничего — повтор набора живёт в
/// своей кнопке.
struct CallHistoryWindowView: View {

    @EnvironmentObject private var model: AppModel

    /// Высота полосы заголовка стеклянного окна — снятая с окна при создании.
    ///
    /// Своим числом, а не безопасной зоной SwiftUI: та на открытии окна
    /// приходит не сразу и успевает побыть нулём, и полоса заголовка на кадр
    /// ложилась на ряд фильтров, а потом список возвращался на место.
    var titlebarInset: CGFloat = 0

    /// Область, которую снимает кнопка снимка. Ссылочный тип в `@State`, а не
    /// `@StateObject`: тот появился в macOS 11, а публиковать здесь нечего —
    /// якорь только держит вьюху и в перерисовках не участвует.
    @State private var snapshot = HistorySnapshotAnchor()

    /// Флаг маски мобильных, прочитанный при открытии окна, а не на каждой
    /// перерисовке. Предустановка, переключившая его под открытым окном,
    /// перерисовала бы часть строк иначе прочих — это читалось бы как ошибка.
    @State private var masksMobileNumbers: Bool?

    /// Что сказать после снимка и сколько раз его уже делали.
    ///
    /// Счётчик нужен, чтобы отложенное скрытие гасило **своё** сообщение:
    /// без него второй снимок подряд гасился бы таймером первого — то есть
    /// через мгновение после нажатия.
    @State private var notice: String?
    @State private var noticeToken = 0

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Metrics.sectionSpacing) {
            filterBar
            content
        }
        // Поля те же, что в панели и настройках: `contentPadding` по краям, а
        // сверху — `Gap.titleToStatus`, потому что сверху не край окна, а
        // полоса заголовка.
        .padding(.horizontal, Theme.Metrics.contentPadding)
        .padding(.bottom, Theme.Metrics.contentPadding)
        // Сверху — полное поле, а не зазор до полосы заголовка.
        //
        // Зазор был выведен для стеклянного окна, где содержимое заходит под
        // полосу и отступает от светофора. Без стекла окно обычное, полоса
        // своя, и четыре точки под ней прижимали ряд кнопок к самому краю —
        // кнопки читались обрезанными даже там, где они целы.
        .padding(.top, Theme.Chrome.usesLiquidGlass
            ? Theme.Gap.titleToStatus + titlebarInset
            : Theme.Metrics.contentPadding)
        .frame(
            minWidth: Theme.Metrics.historyMinWidth,
            minHeight: Theme.Metrics.historyMinHeight
        )
        // Безопасную зону стеклянное окно не слушает: отступ под полосой
        // заголовка задан числом сверху (`titlebarInset`).
        .compatIgnoreSafeArea(Theme.Chrome.usesLiquidGlass ? .top : [])
        // Безопасную зону игнорирует только фон, а не раскладка: материал
        // обязан накрыть полосу заголовка, иначе светофор с названием повиснут
        // над чужим окном, — а содержимое должно встать под полосой само.
        .compatBackground {
            // Под обоями своего фона нет — их рисует `WallpaperHost`.
            if !WallpaperStore.shared.settings.isEnabled {
                Color.clear
                    .themedPanelSurface(cornerRadius: 0)
                    .compatIgnoreSafeArea()
            }
        }
        .compatBackground { WindowTitle(title: windowTitle) }
        // Тот же уровень, что у экрана вызова, — см. `AppModel.windowLevel`.
        .compatBackground { WindowLevel(level: model.windowLevel) }
        // Флаг маски — при открытии и до закрытия; список это не трогает.
        .onAppear { masksMobileNumbers = model.settings.masksMobileNumbers }
        .onDisappear { masksMobileNumbers = nil }
        // `onAppear` для перечитывания списка здесь нет намеренно: срез
        // перечитывает тот, кто открывает окно (`showCallHistoryWindow`), до
        // показа. Обновление после того, как строки уже разложены, уводило
        // прокрутку в конец — окно встречало оператора самым старым звонком.
    }

    /// Профиль в заголовке, потому что в строках его больше нет: список и так
    /// целиком принадлежит одному профилю, и повторять метку двести раз незачем.
    ///
    /// **Номер вместе с пометкой**, а не одна пометка: у двух профилей одного
    /// добавочного пометка — единственное различие, но у двух разных добавочных
    /// различие как раз номер, а пометки может не быть вовсе. Строится тем же
    /// `profileMenuTitle`, что и пункты списка в капсуле панели: заголовок окна
    /// обязан совпадать с тем, что оператор выбрал, слово в слово.
    private var windowTitle: String {
        let profile = model.profileMenuTitle(model.settings.profiles.active)
        return profile.isEmpty
            ? NSLocalizedString("История звонков", comment: "заголовок окна истории")
            : String(
                format: NSLocalizedString("История звонков — %@", comment: "заголовок окна истории с профилем"),
                profile
            )
    }

    // MARK: - Верх

    /// Кнопка ряда фильтров: своя капсула вместо системного бордюра.
    ///
    /// Системный `bordered` рисует бордюр по своим метрикам, а подпись внутри —
    /// по нашим, и на живой Big Sur они разошлись: текст вылезал за края
    /// капсулы, а сама она выглядела мелкой. Ужимать подпись нельзя —
    /// «Пропущенн…» это уже не название фильтра, — а править чужие метрики
    /// нечем: они меняются от версии к версии, и три захода на них это
    /// доказали.
    ///
    /// Своя капсула считает размер по содержимому и совпадает с ним на любой
    /// системе. Заодно она наконец одинакова с остальным приложением: те же
    /// радиус, акцент и поля, что у ряда управления на панели.
    struct FilterChipStyle: ButtonStyle {

        let isSelected: Bool

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .padding(.horizontal, Theme.Metrics.elementSpacing)
                // Высота у всех кнопок ряда одна, независимо от того, подпись
                // внутри или один значок: иначе значковые сидят ниже соседей.
                // Квадратные значковые кнопки вровень с фильтрами: ширина не
                // меньше высоты.
                .frame(minWidth: Theme.Metrics.filterChipHeight, minHeight: Theme.Metrics.filterChipHeight)
                .compatForeground(Color.primary)
                // Мягкие фильтры графита Windows 1.0.4: выбранный — серым
                // «включённым», а не цветной плашкой.
                .graphiteSurface(isSelected ? .selected : .control, cornerRadius: Theme.Radius.control, shadow: !isSelected)
                .opacity(configuration.isPressed ? 0.7 : 1)
                .contentShape(Rectangle())
        }
    }

    /// Фильтры и календарь одним центрированным рядом.
    ///
    /// Не `Picker(.segmented)`: сегментированный стиль рисует непрозрачную
    /// подложку и на стекле выглядит вырезанным из другого окна. Выбранное
    /// отмечено акцентом там, где он есть, и обычной рамкой на Catalina —
    /// `compatProminentButtonStyle` разбирает это одним местом на всё
    /// приложение.
    private var filterBar: some View {
        // Раскладка Windows 1.0.4: фильтры слева одной группой, календарь и
        // снимок — справа.
        HStack(spacing: Theme.Metrics.elementSpacing) {
            // Фильтры — нативным сегментированным переключателем macOS, со
            // значками исхода, по высоте вровень с календарём и снимком.
            HistoryFilterSegments(selection: Binding(
                get: { model.historyFilter },
                set: { model.historyFilter = $0 }
            ))
            // Высота задана явно, а не взята у AppKit: собственный размер
            // переключателя менялся посреди раскладки, и ряд временами вставал
            // ниже нужного — список наезжал на фильтры.
            .fixedSize(horizontal: true, vertical: false)
            .frame(height: Theme.Metrics.filterChipHeight)
            Spacer()
            HistoryDayButton()
            HistorySnapshotButton(
                anchor: snapshot,
                // Тот же `profileMenuTitle`, что в заголовке окна и в капсуле
                // панели: снимок обязан быть подписан тем же именем, которое
                // оператор видел, когда его делал.
                profile: model.profileMenuTitle(model.settings.profiles.active),
                isEnabled: !model.historyRecords.isEmpty,
                onResult: show(notice:)
            )
        }
        .font(.callout)
        // Ряд не сжимается по вертикали ни при каких обстоятельствах.
        //
        // На живой Big Sur кнопки фильтров выглядели срезанными сверху и снизу.
        // Первая догадка — что ряд уехал под полосу заголовка — не подтвердилась
        // (окно там уже обычное). Остаётся вторая: стиль кнопки на той версии
        // просит больше высоты, чем ряд ей даёт, и содержимое режется по краю
        // своей же рамки. `fixedSize` по вертикали запрещает такое сжатие —
        // ряд занимает столько, сколько кнопкам нужно.
        .fixedSize(horizontal: false, vertical: true)
        // Мелкие кнопки, как на странице настроек. На обычном размере пять
        // кнопок в ряд оказывались самым заметным, что есть в окне, — заметнее
        // самих звонков, ради которых его открыли. Капсулы фильтров теперь
        // свои и на `controlSize` не смотрят, но календарь и снимок внутри
        // ряда — системные, и им это по-прежнему адресовано.
        .controlSize(.small)
        // При выключенной истории фильтровать нечего и никогда не будет:
        // работающие кнопки над пустым окном обещают, что где-то за ними записи
        // всё-таки есть.
        .disabled(!model.settings.history.isEnabled)
    }

    // MARK: - Список

    /// Список или пустое состояние — на одном и том же слабом слое.
    ///
    /// Слой один на оба случая намеренно: появляйся плашка только под
    /// строками, переключение фильтра на пустой набор меняло бы не содержимое
    /// окна, а его форму, — и это читается как поломка, а не как «здесь ничего
    /// нет».
    private var content: some View {
        Group {
            if model.historyRecords.isEmpty {
                emptyState
            } else {
                list
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .graphiteSurface(.macro, cornerRadius: Theme.Radius.surface)
        // Якорь снимка — фоном плашки, потому что снимается ровно она.
        .compatBackground { HistorySnapshotArea(anchor: snapshot) }
        // Сообщение о снимке — поверх списка и снизу, где его не закроет рука с
        // мышью, идущая к кнопке наверху. В кадр оно не попадает: снимок
        // собирается в момент нажатия, до того как сообщение появилось.
        .compatOverlay {
            if let notice {
                VStack {
                    Spacer()
                    Text(notice)
                        .font(.footnote)
                        .padding(.horizontal, Theme.Metrics.contentPadding)
                        .padding(.vertical, Theme.Metrics.elementSpacing)
                        .themedControlSurface(
                            cornerRadius: Theme.Radius.capsule(height: 28)
                        )
                        .padding(.bottom, Theme.Metrics.contentPadding)
                }
                .allowsHitTesting(false)
            }
        }
        .compatAnimation(.easeOut(duration: 0.15), value: notice)
    }

    /// Показывает сообщение и убирает его само.
    ///
    /// Своим сообщением в окне, а не системным уведомлением: последнее просит
    /// разрешения, живёт в «Центре уведомлений» и приходит туда же, куда
    /// приходят чужие письма, — для подтверждения нажатия, которое человек
    /// только что сделал и видит, это несоразмерно.
    private func show(notice text: String) {
        noticeToken += 1
        let token = noticeToken
        notice = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
            guard noticeToken == token else { return }
            notice = nil
        }
    }

    private var list: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(days.enumerated()), id: \.element.id) { position, day in
                    // Кеглем и цветом заголовка раздела, как в настройках, а не
                    // мелкой серой подписью. День — это то, по чему в списке
                    // ориентируются: он единственная точка опоры при прокрутке
                    // на три недели назад, и вторым планом ей стоять нельзя.
                    //
                    // Воздух сверху — только между группами. У первой его нет:
                    // расстояние от края плашки задаёт сама плашка, и оно
                    // должно совпадать с разделами настроек, а не складываться
                    // с ним в двойное.
                    // Заголовок дня — 17 полужирным, как в Windows 1.0.4.
                    Text(day.title)
                        .font(.system(size: 17, weight: .semibold))
                        .padding(.horizontal, 14)
                        .padding(.top, position == 0 ? Theme.Metrics.sectionSpacing : 18)
                        .padding(.bottom, Theme.Metrics.tightSpacing)

                    // Разделительных линий между звонками нет.
                    //
                    // Они появились, когда строки было нечем отделить друг от
                    // друга, и решали задачу, которой больше нет: строка стала
                    // двухъярусной, значок исхода задал ей чёткое начало, а дни
                    // разделены заголовками. Линия поверх этого делит уже
                    // разделённое и превращает список в таблицу — а таблицу
                    // читают по колонкам, тогда как историю читают по строкам.
                    ForEach(day.records) { record in
                        CallHistoryRow(
                            record: record,
                            masksMobileNumbers: masksMobileNumbers ?? model.settings.masksMobileNumbers
                        )
                    }
                }

                // Догрузка вешается на появление последней строки, а не на
                // положение прокрутки: `LazyVStack` и `ScrollViewReader`
                // появились в macOS 11, а срез x86_64 обязан работать на
                // Catalina. Строка, доехавшая до глаз, — тот же сигнал, и он
                // работает везде одинаково.
                if model.historyHasMore {
                    HStack {
                        Spacer()
                        CompatSpinner()
                            .compatAccessibilityLabel("Загружаются более старые звонки")
                        Spacer()
                    }
                    .padding(Theme.Metrics.sectionSpacing)
                    .onAppear { model.loadMoreHistory() }
                }
            }
            // Поле у края плашки — `sectionSpacing`, ровно как внутри разделов
            // менеджерской страницы. Было `tightSpacing` плюс отступ первого
            // заголовка, и вместе они давали шестнадцать точек против восьми в
            // настройках: список начинался заметно ниже, чем всё остальное в
            // приложении.
            .padding(.vertical, Theme.Metrics.sectionSpacing)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        // Новый отбор — новый список, и он обязан начинаться сверху.
        //
        // Смена личности заставляет SwiftUI собрать `ScrollView` заново, а
        // собранный заново начинается с начала. Прокрутить его руками нечем:
        // `ScrollViewReader` появился в macOS 11, а срез x86_64 обязан работать
        // на Catalina. Без этого переключение профиля оставляло прокрутку от
        // прежнего списка — тот же промах, что уже случился с первым открытием
        // окна, только теперь в середине.
        //
        // В личность входит только отбор, но не число показанных строк: иначе
        // догрузка следующей страницы пересобирала бы список и швыряла бы
        // оператора обратно наверх ровно в тот момент, когда он долистал вниз.
        .id(scrollIdentity)
    }

    private var scrollIdentity: String {
        let profile = model.settings.profiles.activeID.uuidString
        let day = model.historySelectedDay.map { "\($0.timeIntervalSince1970)" } ?? "-"
        return "\(profile)/\(model.historyFilter.rawValue)/\(day)/\(model.historyOpenCount)"
    }

    // MARK: - Пусто

    /// Пустое состояние: чего нет и почему именно нет.
    ///
    /// Второе — не вежливость. «Пропущенных нет» на пустом окне неотличимо от
    /// сломанной истории, и оператор, включивший фильтр десять секунд назад,
    /// успевает об этом забыть. Поэтому когда записи есть, а под фильтр не
    /// попала ни одна, окно говорит об этом прямо и предлагает выход одним
    /// нажатием.
    private var emptyState: some View {
        VStack(spacing: Theme.Metrics.elementSpacing) {
            CompatSymbol(name: "clock", size: 24)
                .compatForeground(Theme.Palette.textTertiary)

            Text(emptyTitle)
                .font(.callout)

            if let explanation = emptyExplanation {
                Text(explanation)
                    .font(.footnote)
                    .compatForeground(Theme.Palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if isFilteredOut {
                Button("Показать все") {
                    model.historyFilter = .all
                    model.historySelectedDay = nil
                }
                .font(.callout)
            }
        }
        .padding(Theme.Metrics.contentPadding)
        .frame(maxWidth: Theme.Metrics.historyMinWidth / 2)
    }

    /// Записи у профиля есть, но текущий отбор их не пропускает.
    private var isFilteredOut: Bool {
        (model.historyFilter != .all || model.historySelectedDay != nil)
            && model.historyTotalCountUnfiltered > 0
    }

    private var emptyTitle: String {
        guard model.settings.history.isEnabled else {
            return NSLocalizedString("История звонков выключена", comment: "пустой список истории")
        }
        guard isFilteredOut else {
            return NSLocalizedString("Звонков пока не было", comment: "пустой список истории")
        }
        if model.historySelectedDay != nil {
            return NSLocalizedString("В этот день звонков не было", comment: "пустой список истории")
        }
        switch model.historyFilter {
        case .all: return NSLocalizedString("Звонков пока не было", comment: "пустой список истории")
        case .incoming: return NSLocalizedString("Входящих в истории нет", comment: "пустой список истории")
        case .outgoing: return NSLocalizedString("Исходящих в истории нет", comment: "пустой список истории")
        case .spam: return NSLocalizedString("Спама нет", comment: "история")
        case .missed: return NSLocalizedString("Пропущенных нет", comment: "пустой список истории")
        }
    }

    private var emptyExplanation: String? {
        guard model.settings.history.isEnabled else {
            // Куда идти, а не только что случилось: выключатель закрытый, и
            // менеджер до него не дойдёт сам.
            return NSLocalizedString("Включается в «Управлении». Пока она выключена, звонки нигде не записываются.", comment: "пустой список истории")
        }
        guard isFilteredOut else {
            return NSLocalizedString("Здесь появятся входящие и исходящие — вместе с тем, чем они кончились.", comment: "пустой список истории")
        }
        return String.localizedStringWithFormat(
            NSLocalizedString("Под этот отбор не попал ни один звонок из %lld.", comment: "пустой список истории после отбора"),
            model.historyTotalCountUnfiltered
        )
    }

    // Подвала у окна нет.
    //
    // Он говорил две вещи — «Записей: 24» и «Хранится 30 дн., дальше
    // удаляется», — и обе к этому моменту потеряли повод.
    //
    // Счёт был нужен, пока список обрывался на двухсотой записи: подпись
    // «Показаны 200 из 2847» была единственным признаком, что дальше что-то
    // есть. Теперь список догружается прокруткой, и «дальше» видно самим
    // списком.
    //
    // Срок хранения объяснял, почему звонка полугодовой давности не найти, —
    // ровно то, ради чего подпись и заводилась (M7d). Теперь то же самое
    // говорит календарь, и говорит сильнее: дни за сроком в нём просто не
    // нажимаются. Правило, которое нельзя нарушить, объясняет себя лучше
    // предложения о нём.
    //
    // Взамен полоса в 25 точек отдана списку — это ещё одна строка звонка на
    // каждом экране, а окно открывают ради строк.

    // MARK: - Дни

    /// Записи одного дня. День — ключ группы, он же её порядок: выборка
    /// приходит от новых к старым, и группировка этого порядка не меняет.
    private struct HistoryDay: Identifiable {
        let id: Date
        let title: String
        let records: [CallRecord]
    }

    private var days: [HistoryDay] {
        let calendar = Calendar.current
        var order: [Date] = []
        var grouped: [Date: [CallRecord]] = [:]

        for record in model.historyRecords {
            let day = calendar.startOfDay(for: record.startedAt)
            if grouped[day] == nil { order.append(day) }
            grouped[day, default: []].append(record)
        }

        return order.map { day in
            HistoryDay(id: day, title: HistoryDate.dayTitle(day), records: grouped[day] ?? [])
        }
    }
}

// MARK: - Даты

/// Форматы дат окна истории — одним местом на всё окно.
///
/// Заголовок группы и строка говорят об одном и том же дне, и разойтись эти два
/// ответа не имеют права: «Вчера» над строкой с сегодняшней датой — это ошибка,
/// которую заметят не сразу.
enum HistoryDate {

    /// «Сегодня» и «Вчера» словами, остальное датой.
    ///
    /// Два дня, а не больше: «позавчера» человек уже переводит в дату сам, а
    /// «в среду» на третьей неделе истории означает четыре разных среды.
    static func dayTitle(_ day: Date, now: Date = Date()) -> String {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        if day == today { return NSLocalizedString("Сегодня", comment: "заголовок дня в истории") }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: today), day == yesterday {
            return NSLocalizedString("Вчера", comment: "заголовок дня в истории")
        }
        return dayFormatter.string(from: day)
    }

    /// Время и дата в строке: `15:57 06.08.2026`.
    ///
    /// Полная дата в каждой строке — при том, что день написан и в заголовке
    /// группы. Повтор принят сознательно: строку показывают коллеге и
    /// пересказывают в поддержку, и она обязана быть полной сама по себе.
    static func stamp(_ date: Date) -> String {
        stampFormatter.string(from: date)
    }

    /// Подпись на кнопке календаря — та же дата, что в строках.
    static func shortDay(_ date: Date) -> String {
        shortDayFormatter.string(from: date)
    }

    /// Время и дата строки — порознь, как в столбце Windows 1.0.4.
    static func time(_ date: Date) -> String {
        DateFormatter.localizedString(from: date, dateStyle: .none, timeStyle: .short)
    }

    static func date(_ date: Date) -> String {
        stampDayFormatter.string(from: date)
    }

    private static let stampDayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "dd.MM.yyyy"
        return formatter
    }()

    static func monthTitle(_ date: Date) -> String {
        monthFormatter.string(from: date)
    }

    private static let dayFormatter = make("d MMMM")
    private static let stampFormatter = make("HH:mm dd.MM.yyyy")
    private static let shortDayFormatter = make("dd.MM.yyyy")
    private static let monthFormatter = make("LLLL yyyy")

    private static func make(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        // Язык приложения, а не зашитый русский.
        formatter.locale = .autoupdatingCurrent
        formatter.dateFormat = format
        return formatter
    }
}

// MARK: - Значок исхода

/// Четыре состояния звонка одним значком.
///
/// **Форма несёт то же, что цвет.** Залитый кружок — разговор состоялся, кольцо
/// — не состоялся; стрелка внутрь — входящий, наружу — исходящий. Поэтому при
/// дальтонизме и на чёрно-белом снимке значок читается целиком, а цвет остаётся
/// ускорителем, а не единственным носителем смысла.
///
/// Стрелка рисуется формой, а не берётся из комплекта иконок, — тем же приёмом,
/// что `ChevronDown`: три отрезка проще задать, чем нарисовать, и они остаются
/// резкими на любом размере. Комплект для Catalina от этого не растёт.
struct CallOutcomeBadge: View {

    let isIncoming: Bool
    let isCompleted: Bool
    let color: Color
    var spam = false
    var size: CGFloat = Theme.Metrics.outcomeBadgeSize
    var label: LocalizedStringKey?

    init(record: CallRecord, size: CGFloat = Theme.Metrics.outcomeBadgeSize) {
        self.size = size
        isIncoming = record.direction == .incoming
        isCompleted = record.isAnswered
        spam = record.outcome == .filtered
        color = Self.color(for: record)
        label = spam ? "Спам" : Self.label(for: record)
    }

    /// Тот же значок вне списка — на кнопках фильтров.
    ///
    /// Отдельный инициализатор, а не поддельная `CallRecord`: подсказка на
    /// кнопке не про конкретный звонок, и собирать под неё запись значило бы
    /// заводить звонок, которого не было.
    init(isIncoming: Bool, isCompleted: Bool, color: Color, size: CGFloat, label: LocalizedStringKey? = nil) {
        self.isIncoming = isIncoming
        self.isCompleted = isCompleted
        self.color = color
        self.size = size
        self.label = label
    }

    private static let completedArrow = Color(NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(red: 0x19 / 255.0, green: 0x19 / 255.0, blue: 0x19 / 255.0, alpha: 1)
            : NSColor(red: 0xf1 / 255.0, green: 0xf1 / 255.0, blue: 0xf1 / 255.0, alpha: 1)
    })

    var body: some View {
        ZStack {
            if isCompleted {
                Circle().fill(color)
            } else {
                Circle().strokeBorder(color, lineWidth: size / 14)
            }

            if spam {
                Text("×").font(.system(size: size * 0.75, weight: .medium)).foregroundColor(.red)
            } else {
            CallDirectionArrow(isIncoming: isIncoming)
                .stroke(
                    style: StrokeStyle(
                        lineWidth: size / 14, lineCap: .round, lineJoin: .round
                    )
                )
                // Внутри залитого кружка стрелка — сплошным цветом против
                // темы, а не белым: в тёмной теме белая стрелка на светло-сером
                // кружке «дозвонился» почти пропадает. И не фоном окна: на
                // обоях фон полупрозрачен, и картинка просвечивала сквозь
                // стрелку (Linux 1.0.8, те же #f1f1f1 / #191919).
                .compatForeground(isCompleted ? Self.completedArrow : color)
                .frame(width: size / 2, height: size / 2)
            }
        }
        .frame(width: size, height: size)
        .compatAccessibilityLabel(label ?? "")
    }

    private static func color(for record: CallRecord) -> Color {
        switch record.outcome {
        case .completed:
            return record.direction == .incoming
                ? Theme.Palette.outcomeAnswered
                : Theme.Palette.outcomeCompleted
        case .filtered: return .red
        case .missed:
            return Theme.Palette.outcomeMissed
        case .busy, .noAnswer, .unknownNumber, .declined, .failed:
            return Theme.Palette.outcomeUnreachable
        }
    }

    /// Для VoiceOver значок обязан говорить то же, что видно глазом: цвет и
    /// форму он не читает, а состояний четыре.
    private static func label(for record: CallRecord) -> LocalizedStringKey {
        switch (record.direction, record.isAnswered) {
        case (.incoming, true): return "Принял"
        case (.incoming, false): return "Пропустил"
        case (.outgoing, true): return "Дозвонился"
        case (.outgoing, false): return "Не дозвонился"
        }
    }
}

/// Подсказка на кнопке фильтра — тот же значок, что в строках списка.
///
/// **Именно тот же, а не похожий.** Кнопка учит читать список: человек нажимает
/// «Пропущенные», видит на кнопке красное кольцо со стрелкой внутрь — и то же
/// самое находит потом в строках. Прежде здесь стояла одна голая стрелка без
/// кольца, различавшая исход только цветом; за это была названа причина —
/// на одиннадцати точках кольцо вырождалось в точку, — но лечили ею следствие,
/// а не причину. Причина в размере, и с 19 августа 2026 размер поправлен
/// (`historyFilterGlyph`), а фигура вернулась к общей.
///
/// У «Всех» значка нет: подсказывать нечего, а четвёртая фигура ради симметрии
/// сообщала бы, что и «Все» чем-то отбирают.
private struct FilterGlyph: View {

    let filter: CallHistoryStore.Filter

    var body: some View {
        if filter == .spam {
            Text("⊗").foregroundColor(.red)
        } else if let sample {
            CallOutcomeBadge(
                isIncoming: sample.isIncoming,
                isCompleted: sample.isCompleted,
                color: sample.color,
                size: Theme.Metrics.historyFilterGlyph
            )
        }
    }

    /// Тот звонок, который этот отбор и показывает: направление, исход и цвет
    /// берутся у него, а не выбираются для кнопки отдельно.
    private var sample: (isIncoming: Bool, isCompleted: Bool, color: Color)? {
        switch filter {
        case .all: return nil
        case .incoming: return (true, true, Theme.Palette.outcomeAnswered)
        case .spam: return (true, false, .red)
        case .missed: return (true, false, Theme.Palette.outcomeMissed)
        case .outgoing: return (false, true, Theme.Palette.outcomeCompleted)
        }
    }
}

/// Снимок открытой части списка — в буфер обмена.
///
/// **Зачем.** Оператор пересказывает историю в переписке: «вот эти три звонка».
/// Системный снимок экрана это умеет, но требует прицелиться мышью по краям
/// списка, а промахнувшись — захватывает соседнюю CRM с чужими данными. Кнопка
/// берёт ровно ту область, которую видно, и ничего сверх неё.
///
/// **Снимается плашка списка, а не окно целиком.** В кадр не попадают ни
/// заголовок с номером профиля, ни кнопки фильтров. Это осознанное сужение:
/// просили снимок «открытой части истории», и всё, что не строки, — контекст,
/// который человек и так допишет словами.
/// `@MainActor` целиком: класс живёт только внутри AppKit — держит `NSView` и
/// рисует в графический контекст, а и то и другое существует только на главном
/// потоке.
@MainActor
final class HistorySnapshotAnchor {

    /// Слабо: держать вьюху здесь означало бы пережить окно, которое её
    /// закрыло.
    weak var view: NSView?

    /// Собирает снимок области, которую занимает якорь.
    ///
    /// **Через `cacheDisplay` окна, а не через снимок экрана.**
    /// `CGWindowListCreateImage` дал бы то же изображение вместе со стеклом, но
    /// с macOS 10.15 требует разрешения на запись экрана — системный запрос,
    /// который на рабочем месте колл-центра выглядит как «программа смотрит,
    /// что я делаю». Ради кнопки, копирующей собственный список, такую цену
    /// платить нельзя.
    ///
    /// Цена своего пути: стекло `.behindWindow` рисует не приложение, а
    /// оконный сервер, и в `cacheDisplay` оно не попадает вовсе. Поэтому под
    /// снимок подкладывается непрозрачный фон окна — и это к лучшему:
    /// полупрозрачный PNG в переписке показал бы чужой рабочий стол сквозь
    /// собственные строки.
    ///
    /// **Снимок подписывается, а не отдаётся голым.** Он уходит в переписку, то
    /// есть человеку, у которого нет ни окна, ни его заголовка: он видит столбец
    /// времён и не может их прочитать. Поэтому над рамкой стоят две вещи — чей
    /// это список и который час на той машине, вместе с поясом. Без пояса
    /// «21:07» в строке означает разное в Москве и в Новосибирске, а разбирают
    /// по таким снимкам как раз опоздания и пропущенные.
    /// Почему снимок не собрался.
    ///
    /// Шаг называется в самой ошибке, и это не педантизм. На живой Big Sur
    /// кнопка дважды отвечала «Снимок не получился», и обе догадки о причине
    /// оказались мимо: сначала чинили отсутствующий слой, потом рецепт окна.
    /// Отказ, который не говорит, где он случился, стоит одного круга сборки и
    /// одной поездки к машине за каждую догадку.
    enum Failure: LocalizedError {
        case noAnchor
        case noWindow
        case noLayer
        case emptyArea
        case renderFailed
        case cropFailed
        case composeFailed
        case encodeFailed
        case pasteboardFailed

        var errorDescription: String? {
            switch self {
            case .noAnchor: NSLocalizedString("нет области списка", comment: "отказ снимка истории")
            case .noWindow: NSLocalizedString("нет окна", comment: "отказ снимка истории")
            case .noLayer: NSLocalizedString("нет слоя у окна", comment: "отказ снимка истории")
            case .emptyArea: NSLocalizedString("область пустая", comment: "отказ снимка истории")
            case .renderFailed: NSLocalizedString("слой не отрисовался", comment: "отказ снимка истории")
            case .cropFailed: NSLocalizedString("не вышла обрезка", comment: "отказ снимка истории")
            case .composeFailed: NSLocalizedString("не собрался холст", comment: "отказ снимка истории")
            case .encodeFailed: NSLocalizedString("картинка не закодировалась", comment: "отказ снимка истории")
            case .pasteboardFailed: NSLocalizedString("буфер обмена не принял снимок", comment: "отказ снимка истории")
            }
        }
    }

    /// Ищет область списка в дереве окна.
    ///
    /// Сперва по сохранённой ссылке, потом обходом всех окон приложения. Второе
    /// нужно не как перестраховка: ссылка слабая и обнуляется на сворачивании
    /// окна и на переезде между мониторами — то есть на действиях, после
    /// которых снимок как раз и делают.
    private static func locateArea(preferring view: NSView?) -> NSView? {
        if let view, view.window != nil { return view }
        for window in NSApp.windows {
            if let content = window.contentView, let found = search(in: content) {
                return found
            }
        }
        return nil
    }

    private static func search(in view: NSView) -> HistorySnapshotAreaView? {
        if let area = view as? HistorySnapshotAreaView { return area }
        for subview in view.subviews {
            if let found = search(in: subview) { return found }
        }
        return nil
    }

    func image(profile: String) throws -> NSImage {
        guard var view = Self.locateArea(preferring: view) else { throw Failure.noAnchor }
        // Найденная область — она же и запомненная: следующий снимок начнётся
        // с готовой ссылки, а обход останется на случай очередной пересборки.
        self.view = view
        guard let content = view.window?.contentView else { throw Failure.noWindow }

        // Слой включается при сборке окна (`showCallHistoryWindow`), а не здесь.
        //
        // Здесь он включался ровно один день. На macOS 26 всё окно слоёное само,
        // на Big Sur — нет, и `wantsLayer` ставился по требованию, перед
        // съёмкой. Живой прогон 20 августа 2026 показал цену: включение слоя
        // пересобирает иерархию вью, вместе с ней пропадает та `NSView`, за
        // которую держится якорь области, и **второй** снимок подряд отвечал
        // «нет области». Первый при этом проходил.
        // Слой обычно уже есть: его включает `showCallHistoryWindow` при
        // сборке окна. Здесь — на случай, когда система его сняла (перезод на
        // монитор с другим масштабом делает и не такое). Включение пересобирает
        // иерархию вью, поэтому область после него ищется заново.
        if content.layer == nil {
            content.wantsLayer = true
            guard let again = Self.locateArea(preferring: nil) else { throw Failure.noAnchor }
            view = again
            self.view = again
        }
        content.displayIfNeeded()

        guard let layer = content.layer else { throw Failure.noLayer }

        let area = view.convert(view.bounds, to: content)
        let whole = content.bounds
        guard area.width > 1, area.height > 1, whole.width > 1, whole.height > 1 else {
            throw Failure.emptyArea
        }

        let scale = view.window?.backingScaleFactor ?? 2

        // **Слой, а не `cacheDisplay`.** Первый заход снимал через
        // `cacheDisplay(in:to:)`, и живая проверка показала, чем это кончается:
        // в снимок попали только фигуры, нарисованные путями, — значки исхода,
        // — а весь текст пропал. SwiftUI держит надписи в содержимом слоёв, и
        // через путь рисования AppKit они не проходят вовсе. Отрисовка слоя
        // забирает и то и другое.
        guard let rendered = Self.render(
            layer: layer, size: whole.size, scale: scale, isFlipped: content.isFlipped
        ) else { throw Failure.renderFailed }

        // Обрезка в пикселях. У `CGImage` начало координат сверху слева, а у
        // вьюхи — снизу слева, если она не перевёрнута; `NSHostingView`
        // перевёрнута, но полагаться на это нельзя, поэтому считаются оба
        // случая.
        let topInset = content.isFlipped ? area.minY : whole.height - area.maxY
        let crop = CGRect(
            x: (area.minX * scale).rounded(),
            y: (topInset * scale).rounded(),
            width: (area.width * scale).rounded(),
            height: (area.height * scale).rounded()
        )
        guard let cropped = rendered.cropping(to: crop) else { throw Failure.cropFailed }

        guard let composed = Self.compose(
            cropped,
            size: area.size,
            profile: profile,
            appearanceOf: view
        ) else { throw Failure.composeFailed }
        return composed
    }

    /// Подпись справа: который час на этой машине и в каком поясе.
    ///
    /// Пояс — числом от UTC, а не сокращением. «MSK» знают не все, а на
    /// половине машин `abbreviation()` и так возвращает «GMT+3»; смещение
    /// читается однозначно и переводится в чужой пояс вычитанием.
    static func systemTime(now: Date = Date()) -> String {
        let offset = TimeZone.current.secondsFromGMT(for: now)
        let sign = offset < 0 ? "-" : "+"
        let hours = abs(offset) / 3600
        let minutes = (abs(offset) % 3600) / 60
        let zone = minutes == 0
            ? "UTC\(sign)\(hours)"
            : String(format: "UTC%@%d:%02d", sign, hours, minutes)
        return "\(HistoryDate.stamp(now)) · \(zone)"
    }

    /// Рисует слой целиком в свой контекст.
    /// Рисует слой целиком в свой контекст.
    ///
    /// **Переворот обязателен для перевёрнутой вьюхи.** У `CGContext` начало
    /// координат внизу слева, у `NSHostingView` — вверху слева, и `render(in:)`
    /// эту разницу не сглаживает: без переворота снимок выходит вверх ногами.
    /// Живая проверка показала это вдвойне — перевёрнутое изображение потом
    /// резалось по координатам, отсчитанным сверху, и в кадр попадала зеркальная
    /// область, то есть ряд кнопок вместо конца списка.
    private static func render(
        layer: CALayer,
        size: CGSize,
        scale: CGFloat,
        isFlipped: Bool
    ) -> CGImage? {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                data: nil,
                width: Int((size.width * scale).rounded()),
                height: Int((size.height * scale).rounded()),
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              )
        else { return nil }

        context.scaleBy(x: scale, y: scale)
        if isFlipped {
            context.translateBy(x: 0, y: size.height)
            context.scaleBy(x: 1, y: -1)
        }
        layer.render(in: context)
        return context.makeImage()
    }

    /// Собирает готовый снимок: поля, шапка, рамка и сам список внутри неё.
    ///
    /// Непрозрачный фон здесь не украшение. Стекло `.behindWindow` рисует не
    /// приложение, а оконный сервер, и в отрисовку слоя оно не попадает; без
    /// подложки снимок вышел бы полупрозрачным — то есть в переписке показал бы
    /// чужой рабочий стол сквозь собственные строки.
    private static func compose(
        _ image: CGImage,
        size: CGSize,
        profile: String,
        appearanceOf view: NSView
    ) -> NSImage? {
        let pad = Theme.Metrics.contentPadding
        let gap = Theme.Metrics.elementSpacing
        let captionHeight: CGFloat = 16

        let total = CGSize(
            width: size.width + pad * 2,
            height: size.height + captionHeight + gap + pad * 2
        )
        let scale = CGFloat(image.width) / size.width

        guard let canvas = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int((total.width * scale).rounded()),
            pixelsHigh: Int((total.height * scale).rounded()),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return nil }
        canvas.size = total

        guard let context = NSGraphicsContext(bitmapImageRep: canvas) else { return nil }

        // Начало координат внизу слева: список стоит на нижнем поле, шапка над
        // ним.
        let listRect = CGRect(x: pad, y: pad, width: size.width, height: size.height)
        let captionRect = CGRect(
            x: pad,
            y: listRect.maxY + gap,
            width: size.width,
            height: captionHeight
        )

        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context

        // Всё рисование — под оформлением окна, а не под текущим: тёмное окно
        // на светлой системе иначе получило бы светлую подложку под светлым же
        // текстом.
        withAppearance(of: view) {
            NSColor.windowBackgroundColor.setFill()
            NSBezierPath.fill(CGRect(origin: .zero, size: total))

            context.cgContext.draw(image, in: listRect)

            // Рамка по краю списка, радиусом плашки: снимок кладут в переписку
            // на чужой фон, и без рамки строки на тёмной подложке сливаются с
            // тёмным фоном мессенджера — список перестаёт читаться как
            // отдельная вещь.
            let border = NSBezierPath(
                roundedRect: listRect.insetBy(dx: -0.5, dy: -0.5),
                xRadius: Theme.Radius.surface,
                yRadius: Theme.Radius.surface
            )
            border.lineWidth = 1
            // Третий уровень текста, а не `separatorColor`: тот рассчитан на
            // линию внутри окна и в светлой теме на светлом поле почти
            // пропадает, а рамке положено быть видной в обеих.
            NSColor.tertiaryLabelColor.setStroke()
            border.stroke()

            draw(profile, in: captionRect, alignment: .left)
            draw(systemTime(), in: captionRect, alignment: .right)
        }
        NSGraphicsContext.restoreGraphicsState()

        let result = NSImage(size: total)
        result.addRepresentation(canvas)
        return result
    }

    /// Надпись шапки. Мелкая и вторым планом: она объясняет снимок, а не
    /// соперничает с ним.
    private static func draw(
        _ text: String,
        in rect: CGRect,
        alignment: NSTextAlignment
    ) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = alignment
        paragraph.lineBreakMode = .byTruncatingTail

        (text as NSString).draw(
            in: rect,
            withAttributes: [
                .font: NSFont.systemFont(ofSize: 11, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
                .paragraphStyle: paragraph,
            ]
        )
    }

    private static func withAppearance(of view: NSView, _ body: () -> Void) {
        if #available(macOS 11.0, *) {
            view.effectiveAppearance.performAsCurrentDrawingAppearance(body)
        } else {
            let saved = NSAppearance.current
            NSAppearance.current = view.effectiveAppearance
            body()
            NSAppearance.current = saved
        }
    }
}

/// Пустая вьюха, которая сообщает якорю свои границы.
///
/// Свой класс, а не голая `NSView`, — чтобы её можно было **найти** в дереве
/// окна. Ссылка в якоре слабая и теряется чаще, чем хотелось бы: сворачивание
/// окна, разворачивание, переезд на другой монитор — каждый из этих случаев
/// пересобирает вью, а обновлять якорь SwiftUI зовёт не всегда. Живой прогон
/// 20 августа 2026: после сворачивания и после переезда снимок отвечал «нет
/// области». Поиск по классу снимает вопрос целиком — область находится там,
/// где она нарисована, а не там, где мы её запомнили.
final class HistorySnapshotAreaView: NSView {

    /// Вьюха невидима для мыши целиком.
    ///
    /// Она существует ради одного — сообщить якорю свои границы, — и рисует
    /// ровно ничего. А вот в разборе нажатий она участвовала, и на Big Sur это
    /// стоило кнопок: `NSViewRepresentable`, поставленный фоном, попадает в
    /// обычный AppKit hit-testing и имеет там преимущество перед тем, что
    /// SwiftUI рисует поверх. Кадр у фона разрешается не всегда там, где
    /// ожидаешь — плашка стоит с `maxHeight: .infinity`, — и накрытый ряд
    /// кнопок переставал нажиматься весь разом. На macOS 26 путь другой, и
    /// потому воспроизводилось это только на Big Sur и только иногда.
    ///
    /// `nil` снимает вопрос целиком, не отнимая ничего: границы читаются из
    /// `bounds`, а не из нажатий. Найдено аудитом 27 августа 2026.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

private struct HistorySnapshotArea: NSViewRepresentable {

    let anchor: HistorySnapshotAnchor

    func makeNSView(context: Context) -> HistorySnapshotAreaView {
        let view = HistorySnapshotAreaView()
        anchor.view = view
        return view
    }

    func updateNSView(_ nsView: HistorySnapshotAreaView, context: Context) {
        anchor.view = nsView
    }
}

/// Кнопка снимка.
private struct HistorySnapshotButton: View {

    let anchor: HistorySnapshotAnchor
    /// Чей это список — тем же словом, что в заголовке окна.
    let profile: String
    let isEnabled: Bool
    let onResult: (String) -> Void

    var body: some View {
        Button {
            copy()
        } label: {
            CameraGlyph()
                .stroke(style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                .frame(width: Theme.Icon.medium, height: Theme.Icon.medium)
        }
        // Тот же стиль, что у фильтров и календаря. Пока он был системным, а
        // соседи переехали на свои капсулы, кнопка стояла в ряду заметно
        // меньше остальных — живой прогон 20 августа 2026.
        .buttonStyle(CallHistoryWindowView.FilterChipStyle(isSelected: false))
        .disabled(!isEnabled)
        // Выключенная кнопка гасится явно: своя капсула системного затемнения
        // не получает, и без этого «нечего снимать» выглядело бы как «нажми».
        .opacity(isEnabled ? 1 : Theme.Metrics.disabledOpacity)
        .compatHelp("Скопировать снимок списка в буфер обмена")
        .compatAccessibilityLabel("Снимок списка")
    }

    private func copy() {
        let image: NSImage
        do {
            image = try anchor.image(profile: profile)
        } catch {
            // Причина — в самой надписи. Отказ без причины уже дважды стоил
            // круга «догадка → сборка → поездка к машине».
            onResult(
                String(
                    format: NSLocalizedString("Снимок не получился: %@", comment: "снимок списка истории"),
                    error.localizedDescription
                )
            )
            return
        }
        // В буфер идут **байты PNG**, а не только объект `NSImage`.
        //
        // Живая проверка на Big Sur 20 августа 2026: кнопка отвечала «скопирован»,
        // а вставить снимок не удавалось никуда. `writeObjects([NSImage])` кладёт
        // картинку в собственном представлении AppKit, и берут его не все — а
        // тот, кому снимок нужен (мессенджер, письмо, заметка), почти всегда
        // ждёт готовый PNG. Кладём и то и другое: объект — для тех, кто умеет,
        // байты — для всех остальных.
        guard let tiff = image.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let png = bitmap.representation(using: .png, properties: [:])
        else {
            onResult(
                String(
                    format: NSLocalizedString("Снимок не получился: %@", comment: "снимок списка истории"),
                    HistorySnapshotAnchor.Failure.encodeFailed.localizedDescription
                )
            )
            return
        }

        // Одна запись с двумя представлениями, а не несколько записей подряд:
        // `setData` и `writeObjects` кладут в буфер разные элементы, и часть
        // приложений берёт из него первый попавшийся.
        //
        // **Ссылки на файл здесь больше нет, и её убрали намеренно.** Она
        // появилась 24 августа 2026 по догадке «мессенджеры разбирают вставку
        // как вложение и ищут в буфере файл». Догадка была неверна дважды.
        // Во-первых, ссылка на файл, положенная в буфер обмена, **не несёт
        // sandbox-расширения** — в отличие от перетаскивания, — и получатель
        // из песочницы (Telegram из App Store) до файла во временном каталоге
        // не дотягивается вовсе. Во-вторых, увидев ссылку, он перестаёт
        // смотреть на картинку: вставка разбирается как вложение, вложение не
        // читается, и не вставляется ничего. То есть правка не лечила отказ, а
        // создавала его. Разобрано аудитом 27 августа 2026.
        //
        // Порядок представлений — тот же, что кладёт системный снимок экрана:
        // TIFF первым, PNG вторым. Не из почтения к системе, а потому что этот
        // порядок на этой же машине заведомо вставляется в переписку, а наш —
        // нет.
        let item = NSPasteboardItem()
        item.setData(tiff, forType: .tiff)
        item.setData(png, forType: .png)
        NSPasteboard.general.clearContents()
        let written = NSPasteboard.general.writeObjects([item])

        // Результат записи проверяется, а не отбрасывается.
        //
        // Живая проверка на Big Sur 24 августа 2026: кнопка снова отвечала
        // «скопирован», а вставить не удавалось никуда — притом что предыдущая
        // правка (PNG-байты вместо голого `NSImage`) уже стояла. Причина в
        // самой этой строке: `writeObjects` возвращает `Bool`, а он никуда не
        // шёл, и любой отказ системного буфера — например, его в тот же миг
        // перехватила другая программа — молча выдавался за успех. Чтение
        // данных обратно тем же вызовом, каким их достанет получатель,
        // ловит и этот случай, и любой другой, при котором `writeObjects`
        // соврал бы, что справился.
        guard written, NSPasteboard.general.data(forType: .png) != nil else {
            onResult(
                String(
                    format: NSLocalizedString("Снимок не получился: %@", comment: "снимок списка истории"),
                    HistorySnapshotAnchor.Failure.pasteboardFailed.localizedDescription
                )
            )
            return
        }
        onResult(NSLocalizedString("Снимок скопирован — вставьте в переписку", comment: "снимок списка истории"))
    }

}

/// Фотоаппарат: корпус, видоискатель и объектив.
struct CameraGlyph: Shape {

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        var path = Path()

        path.addRoundedRect(
            in: CGRect(x: 0, y: side * 0.24, width: side, height: side * 0.64),
            cornerSize: CGSize(width: side * 0.14, height: side * 0.14)
        )

        // Видоискатель: трапеция на крышке. Без неё корпус с кружком читается
        // как что угодно круглое в рамке.
        path.move(to: CGPoint(x: side * 0.28, y: side * 0.24))
        path.addLine(to: CGPoint(x: side * 0.37, y: side * 0.09))
        path.addLine(to: CGPoint(x: side * 0.63, y: side * 0.09))
        path.addLine(to: CGPoint(x: side * 0.72, y: side * 0.24))

        path.addEllipse(
            in: CGRect(x: side * 0.34, y: side * 0.4, width: side * 0.32, height: side * 0.32)
        )
        return path
    }
}

/// Календарь: рамка, отрывной верх и два крепления.
///
/// Формой, а не значком из комплекта, — тем же приёмом, что стрелка исхода и
/// `ChevronDown`. Часы на этой кнопке стояли ровно одну итерацию и были
/// неверны: часы отвечают на «во сколько», а кнопка выбирает день. В комплекте
/// для Catalina календаря нет, и рисовать растр ради пяти отрезков незачем.
struct CalendarGlyph: Shape {

    func path(in rect: CGRect) -> Path {
        let side = min(rect.width, rect.height)
        var path = Path()

        // Рамка месяца. Верхняя четверть — «шапка», отделённая линией.
        let body = CGRect(x: 0, y: side * 0.12, width: side, height: side * 0.88)
        path.addRoundedRect(in: body, cornerSize: CGSize(width: side * 0.14, height: side * 0.14))

        let headline = body.minY + side * 0.28
        path.move(to: CGPoint(x: body.minX, y: headline))
        path.addLine(to: CGPoint(x: body.maxX, y: headline))

        // Два крепления сверху: без них рамка читается как обычный
        // прямоугольник, а с ними — как календарь, даже на 12 точках.
        for x in [side * 0.3, side * 0.7] {
            path.move(to: CGPoint(x: x, y: 0))
            path.addLine(to: CGPoint(x: x, y: side * 0.24))
        }
        return path
    }
}

/// Диагональная стрелка: линия и две черты наконечника.
private struct CallDirectionArrow: Shape {

    let isIncoming: Bool

    func path(in rect: CGRect) -> Path {
        let size = min(rect.width, rect.height)
        // Начало и конец: входящая приходит сверху справа вниз налево,
        // исходящая уходит снизу слева вверх направо.
        let tail = isIncoming
            ? CGPoint(x: size, y: 0)
            : CGPoint(x: 0, y: size)
        let head = isIncoming
            ? CGPoint(x: 0, y: size)
            : CGPoint(x: size, y: 0)

        var path = Path()
        path.move(to: tail)
        path.addLine(to: head)

        // Наконечник — две черты в половину длины, обе от острия.
        let wing = size * 0.55
        if isIncoming {
            path.move(to: head)
            path.addLine(to: CGPoint(x: head.x + wing, y: head.y))
            path.move(to: head)
            path.addLine(to: CGPoint(x: head.x, y: head.y - wing))
        } else {
            path.move(to: head)
            path.addLine(to: CGPoint(x: head.x - wing, y: head.y))
            path.move(to: head)
            path.addLine(to: CGPoint(x: head.x, y: head.y + wing))
        }
        return path
    }
}

// MARK: - Строка

/// Строка истории.
///
/// Две линии. Сверху — с кем говорили и чем это кончилось, снизу — чем это
/// подтверждается и когда было.
///
/// **Звонка из истории нет вовсе.** Кнопка повторного набора стояла здесь в
/// каждой строке и убрана по решению 19 августа 2026: окно истории отвечает на
/// «что было», а не «позвони ещё раз», и кнопка, которая звонит по-настоящему,
/// в списке для чтения — это звонок, которого не хотели. Набрать тот же номер
/// по-прежнему можно из панели: стрелка у поля набора помнит последние номера
/// (`recentDialedNumbers`), и там это действие стоит там, где звонят, а не там,
/// где читают.
private struct CallHistoryRow: View {

    @EnvironmentObject private var model: AppModel

    let record: CallRecord
    let masksMobileNumbers: Bool

    var body: some View {
        // Раскладка строки Windows 1.0.4: значок 40, имя 18 и номер 13,
        // время 18 и дата 14 отдельным столбцом, исход справа.
        HStack(spacing: 12) {
            CallOutcomeBadge(record: record, size: 40)

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.system(size: 18, weight: .semibold))
                    .compatMonospacedDigit()
                    .lineLimit(1)

                Text(subtitle)
                    .font(.system(size: 13))
                    .compatForeground(Theme.Palette.textSecondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            VStack(spacing: 4) {
                Text(HistoryDate.time(record.startedAt))
                    .font(.system(size: 18, weight: .semibold))
                    .compatMonospacedDigit()
                Text(HistoryDate.date(record.startedAt))
                    .font(.system(size: 14))
                    .compatMonospacedDigit()
                    .compatForeground(Theme.Palette.textSecondary)
            }
            .frame(width: 150)

            Text(outcome)
                .font(.system(size: 15, weight: .medium))
                .compatMonospacedDigit()
                .compatForeground(
                    record.outcome == .filtered ? .red : record.isMissed ? Theme.Palette.outcomeMissed : Theme.Palette.textPrimary
                )
                .lineLimit(1)
                .frame(width: 112, alignment: .trailing)
        }
        .frame(minHeight: 48)
        .padding(.vertical, 9)
        .padding(.horizontal, 14)
        .compatOverlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.primary.opacity(0.09))
                .frame(height: 1)
                .padding(.horizontal, 14)
        }
    }

    /// Что стоит главной строкой.
    ///
    /// Обычно это `record.title` — имя, а нет имени, номер. Два исключения, и
    /// оба берут правило у `IncomingCallSubject`, а не переписывают его здесь:
    /// сравнение по цифрам и сами заголовки обязаны совпадать с окном входящего
    /// слово в слово, иначе один и тот же звонок называется по-разному в двух
    /// местах приложения.
    ///
    /// **Свой добавочный** — звонок по сделке: Битрикс поднимает менеджера с
    /// его номера и только потом набирает клиента. В окне входящего он давно
    /// подписан словами; в истории оставался номер — строка «176» в списке
    /// своих звонков ничего не объясняла. Живая проверка 19 августа 2026.
    ///
    /// **Раздача** — подписью из Spark или своим именем, как в окне входящего:
    /// история показывала бы иначе цифры, которые оператору ничего не
    /// говорят. Номер при этом не теряется — он остаётся ниже, в `subtitle`.
    ///
    /// Свой номер — из активного профиля; у записей чужого профиля его не
    /// бывает, потому что список профилем и так отобран.
    private var title: String {
        switch subject {
        case .none: return record.title
        case .selfCall: return IncomingCallSubject.dealTitle
        case .queue(let queueTitle, _, _): return queueTitle
        // Не `record.title`: у записи без имени заголовком стоит номер, и
        // мобильный обязан приехать сюда под маской, как и везде.
        case .caller(let number, let name, let masks):
            guard let name, !name.isEmpty else {
                return IncomingCallSubject.shown(number: number, masks: masks)
            }
            return name
        }
    }

    /// Разбор входящего — один на заголовок и на нижнюю строку.
    ///
    /// `nil` у исходящих: там про что вызов, знает сам оператор, он его и
    /// набрал.
    private var subject: IncomingCallSubject? {
        guard record.direction == .incoming else { return nil }
        return IncomingCallSubject(
            callerNumber: record.number,
            callerName: record.displayName,
            requestsAutoAnswer: record.wasDistribution,
            ownNumber: model.settings.account.username,
            queueRules: model.settings.queues.rules,
            masksMobileNumbers: masksMobileNumbers
        )
    }

    /// Под именем — то, чем оно подтверждается: сам номер, если наверху стоит
    /// не он, и пометки перевода и конференции.
    ///
    /// **Причины отказа здесь нет.** Она хранится в записи и попадает в журнал,
    /// но в окно не выходит: полностью она не помещается, а обрезанная («отказ
    /// 503 service…») не отвечает ни на один вопрос. Вместо неё справа стоит
    /// слово исхода, и шести слов оператору хватает, чтобы решить, что делать
    /// дальше.
    private var subtitle: String {
        var parts: [String] = []
        // Номер стоит внизу всегда, даже когда он же написан наверху.
        //
        // Повтор выбран сознательно: до M9 имён почти нет, и без него нижняя
        // строка у большинства звонков пустая — строка выглядит наполовину
        // отвалившейся, а высоту всё равно занимает, потому что справа под ней
        // стоит дата. Пустое место, которое нельзя убрать, хуже повтора.
        // Мобильный уходит вниз под маской — как и в окне входящего, и в
        // шапке панели.
        //
        // Решение от 20 августа 2026 («номер не теряется — он остаётся ниже»)
        // при этом устояло, но по другому доводу: тогда считалось, что внизу
        // номер очереди, показывать который не жалко. Живые INVITE 27 августа
        // показали обратное — очередь оставляет в `From` номер клиента, — и
        // нижняя строка оказалась ровно тем местом, где скрытый в окне
        // мобильный лежал открытым списком за весь день. Маска чинит это, не
        // оставляя строку пустой.
        //
        // Исходящие маски не получают: туда номер набрал сам оператор.
        if case .selfCall? = subject {
            // Единственный случай, где номера внизу нет вовсе, — и до
            // 3 сентября 2026 строка тут была пустой. Заглушка ставится
            // вместо номера, а не рядом с ним: номер здесь свой же
            // добавочный, и показывать его нельзя по той же причине, по
            // которой он не показан наверху.
            parts.append(IncomingCallSubject.dealSource)
        } else if !record.number.isEmpty, subject?.hidesNumber != true {
            parts.append(
                record.direction == .incoming
                    ? IncomingCallSubject.shown(number: record.number, masks: masksMobileNumbers)
                    : record.number
            )
        }
        if record.role == .consultation {
            parts.append(NSLocalizedString("консультация", comment: "пометка звонка в истории"))
        }
        if record.wasTransferred {
            parts.append(NSLocalizedString("перевод", comment: "пометка звонка в истории"))
        }
        if record.wasConference {
            parts.append(NSLocalizedString("конференция", comment: "пометка звонка в истории"))
        }
        return parts.joined(separator: " · ")
    }

    /// Длительность, если разговор был; иначе слово исхода.
    private var outcome: String {
        if let duration = record.duration {
            return Self.duration(duration)
        }
        if record.endedAt == nil {
            return NSLocalizedString("идёт", comment: "звонок ещё не кончился")
        }
        // Раздача без ответа — не «пропущен»: её отменили или принял другой
        // менеджер, и вины оператора в этой строке нет.
        if record.direction == .incoming, record.wasDistribution, record.outcome == .missed {
            return NSLocalizedString("отменён или принят другим", comment: "исход раздачи в истории")
        }
        return record.outcome.title ?? ""
    }

    private static func duration(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Календарь

/// Кнопка выбора дня и всплывающий календарь за ней.
///
/// Свой календарь, а не `DatePicker`: точки под днями, в которые были звонки,
/// системный не рисует, а именно они отвечают на «в какой день это было» —
/// без них человек тыкает в пустые дни и решает, что история сломана. Заодно
/// снимается вопрос о том, как графический стиль `DatePicker` выглядит на
/// Catalina: своя сетка везде одинакова.
private struct HistoryDayButton: View {

    @EnvironmentObject private var model: AppModel

    @State private var isCalendarShown = false

    var body: some View {
        HStack(spacing: 0) {
            Button {
                isCalendarShown = true
            } label: {
                HStack(spacing: Theme.Metrics.tightSpacing) {
                    CalendarGlyph()
                        .stroke(style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))
                        .frame(width: Theme.Icon.medium, height: Theme.Icon.medium)
                    if let day = model.historySelectedDay {
                        Text(HistoryDate.shortDay(day))
                            .compatMonospacedDigit()
                            // Дата не ужимается: «04.08.20…» — это дата, по
                            // которой нельзя сказать, какой год выбран, а
                            // ужимал её ряд, который и так стоит по центру и
                            // места не считает.
                            .fixedSize()
                    }
                }
            }
            .buttonStyle(CallHistoryWindowView.FilterChipStyle(isSelected: model.historySelectedDay != nil))
            .compatHelp("Показать звонки за один день")

            // Крестик снимает отбор, не открывая того, что его поставило.
            if model.historySelectedDay != nil {
                Button {
                    model.historySelectedDay = nil
                } label: {
                    CompatSymbol(name: "xmark.circle.fill", size: Theme.Icon.medium)
                        .compatForeground(Theme.Palette.textSecondary)
                        .padding(.leading, Theme.Metrics.tightSpacing)
                }
                .buttonStyle(.plain)
                .compatHelp("Показать все дни")
                .compatAccessibilityLabel("Снять отбор по дню")
            }
        }
        .popover(isPresented: $isCalendarShown, arrowEdge: .bottom) {
            HistoryCalendar(isPresented: $isCalendarShown)
                .environmentObject(model)
        }
    }
}

/// Месяц сеткой семь на шесть.
///
/// Границы — не «тридцать дней», а срок хранения: тридцать всего лишь
/// умолчание, и администратор ставит своё. Календарь, предлагающий день, записи
/// за который уже удалены, обещает то, чего нет.
private struct HistoryCalendar: View {

    @EnvironmentObject private var model: AppModel
    @Binding var isPresented: Bool

    /// Какой месяц показан. Начинается с месяца выбранного дня, а нет
    /// выбранного — с текущего.
    @State private var month: Date = Date()

    /// Стрелки месяца. Числом, а не `.title3`: тот появился в macOS 11, а
    /// срез x86_64 обязан работать на Catalina. Это ровно тот класс промахов,
    /// который Debug не ловит — он собирает только arm64 с планкой 11.0.
    private static let monthArrow = Font.system(size: 16, weight: .medium)

    /// Календарь окна — **один на сетку и на шапку**.
    ///
    /// Разделять их нельзя: неделя начинается там, где решит этот объект, и
    /// второй ответ на тот же вопрос немедленно даёт сдвиг подписей (см.
    /// `weekdayTitles`).
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        // Локаль — ради названий: от неё зависят сокращения дней и имя месяца.
        // Первый день недели она тоже приносит, но он тут же переопределяется
        // ниже, и это осознанно.
        calendar.locale = .autoupdatingCurrent
        // Неделя с понедельника — независимо от региона системы. Рабочая
        // неделя колл-центра идёт с понедельника по пятницу, и в сетке,
        // начатой с воскресенья, она разорвана пополам: суббота с
        // воскресеньем оказываются по разным краям строки.
        //
        // Цена названа прямо: у человека с регионом США календарь начнётся не
        // там, где он привык. Принято ради того, ради чего календарь и
        // открывают, — найти рабочий день.
        calendar.firstWeekday = 2
        return calendar
    }

    var body: some View {
        VStack(spacing: Theme.Metrics.elementSpacing) {
            header
            weekdays
            grid
        }
        .padding(Theme.Metrics.contentPadding)
        // Каждое открытие возвращает календарь к выбранному дню: пролистав до
        // прошлого месяца и закрыв окно, оператор ожидает открыть его там же,
        // где стоит отбор, а не там, где случайно остановился.
        .onAppear { month = model.historySelectedDay ?? Date() }
    }

    private var header: some View {
        HStack {
            Button {
                shiftMonth(-1)
            } label: {
                Text("‹").font(Self.monthArrow)
            }
            .buttonStyle(.plain)
            .disabled(!canShow(month: shifted(by: -1)))
            .compatAccessibilityLabel("Предыдущий месяц")

            Spacer()
            Text(HistoryDate.monthTitle(month))
                .font(Font.subheadline.weight(.semibold))
            Spacer()

            Button {
                shiftMonth(1)
            } label: {
                Text("›").font(Self.monthArrow)
            }
            .buttonStyle(.plain)
            .disabled(!canShow(month: shifted(by: 1)))
            .compatAccessibilityLabel("Следующий месяц")
        }
    }

    /// Сокращения дней в том порядке, в каком стоят колонки сетки.
    ///
    /// **Тем же `calendar`, что и сетка, а не `Calendar.current`.** Разными они
    /// были до 18 августа 2026, и это давало сдвиг на клетку везде, где регион
    /// системы начинает неделю не с понедельника: сетка строится от
    /// `firstWeekday = 2` жёстко, а шапка поворачивалась по системному значению.
    /// При регионе США (`firstWeekday == 1`) подписи уезжали на воскресенье, и
    /// все семь чисел вставали под чужими днями недели — на полностью русском
    /// окне тоже, потому что регион и язык интерфейса это разные настройки.
    ///
    /// Свойство осталось вычисляемым от `calendar`, а не статическим: статику
    /// нельзя связать с экземпляром, а связь здесь и есть весь смысл правки.
    private var weekdayTitles: [String] {
        let symbols = calendar.veryShortWeekdaySymbols
        let first = calendar.firstWeekday - 1
        return Array(symbols[first...] + symbols[..<first])
    }

    private var weekdays: some View {
        HStack(spacing: 0) {
            // Сами сокращения берутся у календаря, а не переводом: они зависят
            // от языка, и список из семи строк пришлось бы переводить руками.
            // Порядок при этом наш — см. `weekdayTitles`.
            ForEach(weekdayTitles, id: \.self) { title in
                Text(title)
                    .font(.footnote)
                    .compatForeground(Theme.Palette.textSecondary)
                    .frame(width: Theme.Metrics.historyDayCell)
            }
        }
    }

    private var grid: some View {
        // `VStack` из `HStack`, а не `Grid`: тот появился в macOS 13, а срез
        // x86_64 обязан работать на Catalina.
        VStack(spacing: Theme.Metrics.hairSpacing) {
            ForEach(weeks, id: \.first) { week in
                HStack(spacing: 0) {
                    ForEach(week, id: \.self) { day in
                        cell(day)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func cell(_ day: Date) -> some View {
        let isInMonth = calendar.isDate(day, equalTo: month, toGranularity: .month)
        let isSelected = model.historySelectedDay == day
        let isAvailable = isInMonth && isWithinRetention(day)

        Button {
            model.historySelectedDay = day
            isPresented = false
        } label: {
            VStack(spacing: 1) {
                Text("\(calendar.component(.day, from: day))")
                    .font(.callout)
                    .compatMonospacedDigit()
                // Точка отвечает на «работал ли я в этот день», а не «были ли
                // в этот день пропущенные»: считается без фильтра, иначе
                // календарь пустел бы при его переключении.
                Circle()
                    .fill(model.historyDaysWithCalls.contains(day)
                          ? Theme.Palette.textSecondary
                          : Color.clear)
                    .frame(width: Theme.Metrics.historyDayDot, height: Theme.Metrics.historyDayDot)
            }
            .frame(width: Theme.Metrics.historyDayCell, height: Theme.Metrics.historyDayCell)
            .compatBackground {
                RoundedRectangle(cornerRadius: Theme.Radius.control)
                    .fill(isSelected ? Color.accentColor.opacity(0.25) : Color.clear)
            }
            .hoverHighlight(isEnabled: isAvailable)
        }
        .buttonStyle(.plain)
        .disabled(!isAvailable)
        // Дни соседних месяцев и дни за сроком хранения показываются
        // погашенными, а не прячутся: пустая клетка ломает сетку недели, и
        // считать по ней даты становится нельзя.
        .opacity(isAvailable ? 1 : Theme.Metrics.disabledOpacity * 0.6)
    }

    // MARK: - Счёт дней

    /// Шесть недель по семь дней, начиная с понедельника недели, в которую
    /// попадает первое число. Шесть, а не пять: месяц из 31 дня, начавшийся в
    /// воскресенье, занимает именно шесть строк, и сетка не должна прыгать в
    /// высоте от месяца к месяцу.
    private var weeks: [[Date]] {
        guard
            let first = calendar.date(from: calendar.dateComponents([.year, .month], from: month)),
            let start = calendar.dateInterval(of: .weekOfYear, for: first)?.start
        else { return [] }

        return (0..<6).map { week in
            (0..<7).compactMap { day in
                calendar.date(byAdding: .day, value: week * 7 + day, to: start)
                    .map { calendar.startOfDay(for: $0) }
            }
        }
    }

    private var horizon: Date {
        let days = min(max(model.settings.history.maximumAgeInDays, 1), 3650)
        return calendar.startOfDay(
            for: Date().addingTimeInterval(-Double(days) * 24 * 60 * 60)
        )
    }

    private func isWithinRetention(_ day: Date) -> Bool {
        day >= horizon && day <= calendar.startOfDay(for: Date())
    }

    private func shifted(by months: Int) -> Date {
        calendar.date(byAdding: .month, value: months, to: month) ?? month
    }

    private func shiftMonth(_ months: Int) {
        month = shifted(by: months)
    }

    /// Месяц показывается, если в него попадает хоть один день срока хранения.
    private func canShow(month candidate: Date) -> Bool {
        guard let interval = calendar.dateInterval(of: .month, for: candidate) else { return false }
        return interval.end > horizon && interval.start <= Date()
    }
}


/// Нативный `NSSegmentedControl` фильтров истории — со значками исхода.
///
/// AppKit, а не `Picker(.segmented)`: тот на macOS отбрасывает картинки у
/// сегментов, а значок здесь важнее подписи.
private struct HistoryFilterSegments: NSViewRepresentable {

    @Binding var selection: CallHistoryStore.Filter

    private let filters = CallHistoryStore.Filter.allCases

    func makeNSView(context: Context) -> NSSegmentedControl {
        let control = FixedSizeSegmentedControl(
            labels: filters.map(\.title),
            trackingMode: .selectOne,
            target: context.coordinator,
            action: #selector(Coordinator.changed(_:))
        )
        control.font = .systemFont(ofSize: NSFont.systemFontSize)
        // Выбранный сегмент — графитом интерфейса, а не системным синим.
        control.selectedSegmentBezelColor = Graphite.dynamic(light: 0xc6c6c6, dark: 0x505050)
        for (index, filter) in filters.enumerated() {
            control.setImage(Self.badge(for: filter), forSegment: index)
            control.setImageScaling(.scaleNone, forSegment: index)
        }
        return control
    }

    /// Здесь только выбор. Размер, шрифт и цвет задаются один раз при
    /// создании: их повторная установка на каждом обновлении меняла
    /// собственный размер переключателя посреди раскладки SwiftUI.
    func updateNSView(_ control: NSSegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        let index = filters.firstIndex(of: selection) ?? 0
        if control.selectedSegment != index { control.selectedSegment = index }
    }

    func makeCoordinator() -> Coordinator { Coordinator(selection: $selection) }

    /// Размер сегментов не уступает окружению: `controlSize(.small)` у ряда
    /// иначе ужимает их ниже кнопок календаря и снимка.
    final class FixedSizeSegmentedControl: NSSegmentedControl {
        private static var fixedSize: NSControl.ControlSize {
            if #available(macOS 11.0, *) { return .large }
            return .regular
        }

        override var controlSize: NSControl.ControlSize {
            get { super.controlSize }
            set { if super.controlSize != Self.fixedSize { super.controlSize = Self.fixedSize } }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            controlSize = Self.fixedSize
        }
    }

    final class Coordinator: NSObject {
        var selection: Binding<CallHistoryStore.Filter>
        init(selection: Binding<CallHistoryStore.Filter>) { self.selection = selection }

        @MainActor @objc func changed(_ sender: NSSegmentedControl) {
            let filters = CallHistoryStore.Filter.allCases
            guard filters.indices.contains(sender.selectedSegment) else { return }
            selection.wrappedValue = filters[sender.selectedSegment]
        }
    }

    /// Значок исхода тем же языком, что в строках: залитый круг со стрелкой —
    /// состоялся, кольцо — пропущен; внутрь — входящий, наружу — исходящий.
    private static func badge(for filter: CallHistoryStore.Filter) -> NSImage? {
        guard filter != .all else { return nil }
        let side: CGFloat = 14
        let image = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
            let circle = NSBezierPath(ovalIn: rect.insetBy(dx: 0.75, dy: 0.75))
            let color: NSColor
            switch filter {
            case .incoming: color = .systemGreen
            case .outgoing: color = .systemGray
            default: color = .systemRed
            }
            let arrow = NSBezierPath()
            let inset: CGFloat = 4
            if filter == .spam {
                arrow.move(to: NSPoint(x: inset, y: inset))
                arrow.line(to: NSPoint(x: side - inset, y: side - inset))
                arrow.move(to: NSPoint(x: inset, y: side - inset))
                arrow.line(to: NSPoint(x: side - inset, y: inset))
            } else if filter == .outgoing {
                arrow.move(to: NSPoint(x: inset, y: inset))
                arrow.line(to: NSPoint(x: side - inset, y: side - inset))
                arrow.move(to: NSPoint(x: side - inset - 3.5, y: side - inset))
                arrow.line(to: NSPoint(x: side - inset, y: side - inset))
                arrow.line(to: NSPoint(x: side - inset, y: side - inset - 3.5))
            } else {
                arrow.move(to: NSPoint(x: side - inset, y: side - inset))
                arrow.line(to: NSPoint(x: inset, y: inset))
                arrow.move(to: NSPoint(x: inset + 3.5, y: inset))
                arrow.line(to: NSPoint(x: inset, y: inset))
                arrow.line(to: NSPoint(x: inset, y: inset + 3.5))
            }
            arrow.lineWidth = 1.5
            arrow.lineCapStyle = .round
            arrow.lineJoinStyle = .round
            if filter == .missed || filter == .spam {
                color.setStroke()
                circle.lineWidth = 1.3
                circle.stroke()
                arrow.stroke()
            } else {
                color.setFill()
                circle.fill()
                NSColor.white.setStroke()
                arrow.stroke()
            }
            return true
        }
        image.isTemplate = false
        return image
    }
}
