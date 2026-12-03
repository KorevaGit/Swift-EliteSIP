import Foundation
import PanelLink

extension AppSettings {

    /// Что машина знает о панели EliteSIP (M9).
    ///
    /// Приезжает пакетом активации и живёт до сброса машины. Пустой блок
    /// означает «машину поднимали не ключом», и это обычное состояние: пути
    /// «Вручную» и «Загрузить конфигурацию» никуда не делись.
    ///
    /// **Обратной связи от машины к панели нет и не будет.** Панель узнаёт о
    /// рабочих местах только по следам, которые оставляет раздача файлов, — а
    /// приложение к ней не обращается вовсе. Поэтому здесь нет ни адреса
    /// панели, ни ключа доступа к ней: обращаться некуда и незачем.
    struct PanelSettings: Codable, Sendable, Equatable {

        /// Единственное, по чему панель вообще узнаёт эту машину.
        ///
        /// Приезжает в пакете активации и сообщается при каждом запросе за
        /// файлом предустановок. **Не теряется при сбросе профиля**: профиль —
        /// это учётная запись, а идентификатор — это машина.
        var installationID: String = ""

        /// Помашинный ключ доступа к каналу раздачи.
        ///
        /// Приезжает в пакете активации. Им машина берёт файл предустановок,
        /// свой административный пароль и проверяет отзыв; общая пара из
        /// бандла открывает теперь только выпуски.
        ///
        /// **Панель убирает его на своей стороне — и машина перестаёт получать
        /// что бы то ни было.** Это и есть отзыв доступа; до появления ключа он
        /// был только записью в базе панели.
        var channelKey: String = ""

        /// Закрытый ключ X25519 машины, base64. Под его открытую часть Spark
        /// шифрует конфигурацию машины (`config/<id>`).
        ///
        /// Создаётся самой машиной — в мастере, когда она показывает код, или
        /// при первом запуске 0.1.50 на машине, поднятой ещё ключом. Уходит
        /// только сбросом машины.
        var machineKey: String = ""

        /// Применённая ревизия конфигурации машины. Ноль — ещё ни одной.
        var appliedConfigRevision: Int = 0

        /// Ревизия применённых подписей раздач. Своя, отдельно от предустановки:
        /// правка подписи предустановку не переприменяет. Ноль — не применялись.
        var appliedQueuesRevision: Int = 0

        /// Предустановка, под которой машина живёт.
        ///
        /// Ищет она себя в файле по `id`, а **не по имени**: имя переименовывают,
        /// и поиск по нему разорвал бы связь у всех машин разом. Имя хранится
        /// рядом только затем, чтобы было что показать человеку.
        var presetID: String = ""
        var presetName: String = ""

        /// Применённая ревизия. Ноль означает «ни одной ещё не применяли».
        var appliedRevision: Int = 0
        var appliedAt: Date?

        /// Когда канал последний раз ответил.
        ///
        /// Не то же, что `appliedAt`: файл предустановок меняется раз в месяцы,
        /// а спрашивают его раз в два часа. «Настройки не приехали» перестало
        /// быть мгновенно очевидным вместе с переходом на двухчасовой такт —
        /// без этой отметки администратор узнавал бы о лежащем канале только
        /// тогда, когда правка не доехала.
        var lastContactAt: Date?

        /// Режим машины: слушать панель или жить своим умом.
        var mode: Mode = .manual

        /// Машина просит применить предустановку заново, даже если ревизия та
        /// же самая.
        ///
        /// Нужен потому, что обычное правило линии — «применяем только то, что
        /// новее применённого» (`PresetService`), — и оно верно ровно до того
        /// момента, когда машину возвращают под предустановку после жизни
        /// своим умом. Ревизия за это время не менялась, локальные правки
        /// накопились, и без этого признака возврат не возвращал **ничего**:
        /// кнопка обещала заменить правки серверными, проверка отвечала
        /// «настройки уже свежие», и машина оставалась разъехавшейся навсегда.
        /// Найдено аудитом 27 августа 2026.
        ///
        /// Живёт в настройках, а не в памяти: возврат нажимают в «Управлении»,
        /// а применяется он следующим заходом на канал — между ними умещается и
        /// «Сохранить», и перезапуск, и разговор.
        ///
        /// Снимается тем, кто применил, — и только им.
        var wantsResync: Bool = false

        /// Формат работы, закреплённый Spark: `office` или `remote`. Пусто —
        /// менеджер выбирает сам.
        ///
        /// Хранится сам формат, а не признак «запрещено»: возврат в онлайн
        /// обязан вернуть площадку туда, куда её поставил Spark, а ревизия
        /// конфигурации за время оффлайна могла не смениться — то есть приехать
        /// заново формату неоткуда.
        ///
        /// Действует только под панелью (`isWorkFormatLocked`): в оффлайне
        /// машиной управляет человек на месте, и запрет теряет смысл вместе
        /// с остальными управляемыми полями.
        var lockedWorkFormat: String = ""

        /// Формат работы, выбранный менеджером в «Работе» и ещё не принятый
        /// Spark: `office`, `remote` или пусто. Живёт в настройках — выбор,
        /// сделанный без связи, уходит при следующей синхронизации, а до тех пор
        /// конфигурация из Spark не возвращает прежнюю площадку.
        var pendingWorkFormat: String = ""

        /// Привязка, для которой Spark уже принял заявку на восстановление
        /// (`MachineRecovery`), и когда. Квитанция живёт сутки — см.
        /// `MachineRecovery.receiptLifetime`.
        var recoverySubmittedInstallationID: String = ""
        var recoverySubmittedAt: Date?

        /// Последний запрос архива для техподдержки, на который машина уже
        /// ответила, — чтобы не слать тот же архив каждый такт.
        var sentSupportRequest: String = ""

        /// Политика запрета автоматического сна из Spark (`sleep_policy`).
        /// Действует только в режиме `.managed`.
        var sleepPolicy: SleepPolicy? = nil

        /// Ставить ли активный разговор на удержание на время восстановления
        /// отказавшего аудиоустройства. Приезжает только из предустановки Spark.
        var autoHoldOnAudioFailure: Bool = false

        /// Режим машины — решение этапа 5 работ по панели.
        ///
        /// Действует на машину целиком, а не на отдельные настройки: половинчатый
        /// режим означал бы, что администратор не может ответить на вопрос
        /// «управляется ли это рабочее место», не перебрав два десятка полей.
        enum Mode: String, Codable, Sendable {

            /// Файл предустановок применяется. Управляемые поля показываются,
            /// но не редактируются локально.
            case managed

            /// Файл не применяется ни в чём. Это же — состояние машины, которую
            /// поднимали не ключом.
            case manual
        }

        /// Слушает ли машина панель.
        ///
        /// Отсюда выводится `CallGuardPolicy.isServerManaged`, и **только
        /// отсюда**: полем из файла он не приезжает, потому что это был бы
        /// второй источник одного факта. Поле заведено в M7c как «место под
        /// вариант 1» и до сих пор всегда было `false`; теперь оно наконец
        /// получает смысл.
        var isManaged: Bool { mode == .managed && !presetID.isEmpty }

        /// Запрещена ли смена формата работы прямо сейчас — без учёта
        /// административного режима, который снимает запрет.
        var isWorkFormatLocked: Bool { mode == .managed && !lockedWorkFormat.isEmpty }

        /// Знает ли панель об этой машине вообще.
        var isActivated: Bool { !installationID.isEmpty }

        /// Есть ли чем ходить на канал за своим.
        ///
        /// Отдельно от `isActivated`: машина, поднятая ключом старого образца,
        /// панель знает, а ключа канала у неё нет — и ходить ей нечем, пока не
        /// перепрошьют.
        var hasChannelKey: Bool { !installationID.isEmpty && !channelKey.isEmpty }

        /// Живёт ли машина по конфигурации из Spark (привязана по коду или
        /// уже зарегистрировала свой ключ).
        var hasMachineKey: Bool { hasChannelKey && !machineKey.isEmpty }

        init() {}

        /// Разбор по полю: отсутствующее поле — умолчание, а не отказ всего
        /// блока. Иначе поле, добавленное новой сборкой, стирало бы на старом
        /// файле installation_id и ключ канала — и машина молча отваливалась от
        /// панели.
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            installationID = try c.decodeIfPresent(String.self, forKey: .installationID) ?? ""
            channelKey = try c.decodeIfPresent(String.self, forKey: .channelKey) ?? ""
            machineKey = try c.decodeIfPresent(String.self, forKey: .machineKey) ?? ""
            appliedConfigRevision = try c.decodeIfPresent(Int.self, forKey: .appliedConfigRevision) ?? 0
            appliedQueuesRevision = try c.decodeIfPresent(Int.self, forKey: .appliedQueuesRevision) ?? 0
            presetID = try c.decodeIfPresent(String.self, forKey: .presetID) ?? ""
            presetName = try c.decodeIfPresent(String.self, forKey: .presetName) ?? ""
            appliedRevision = try c.decodeIfPresent(Int.self, forKey: .appliedRevision) ?? 0
            appliedAt = try c.decodeIfPresent(Date.self, forKey: .appliedAt)
            lastContactAt = try c.decodeIfPresent(Date.self, forKey: .lastContactAt)
            mode = (try? c.decodeIfPresent(Mode.self, forKey: .mode)) ?? .manual
            wantsResync = try c.decodeIfPresent(Bool.self, forKey: .wantsResync) ?? false
            lockedWorkFormat = try c.decodeIfPresent(String.self, forKey: .lockedWorkFormat) ?? ""
            pendingWorkFormat = try c.decodeIfPresent(String.self, forKey: .pendingWorkFormat) ?? ""
            recoverySubmittedInstallationID =
                try c.decodeIfPresent(String.self, forKey: .recoverySubmittedInstallationID) ?? ""
            recoverySubmittedAt = try c.decodeIfPresent(Date.self, forKey: .recoverySubmittedAt)
            sentSupportRequest = try c.decodeIfPresent(String.self, forKey: .sentSupportRequest) ?? ""
            sleepPolicy = (try? c.decodeIfPresent(SleepPolicy.self, forKey: .sleepPolicy)).flatMap { $0 }
            autoHoldOnAudioFailure = try c.decodeIfPresent(Bool.self, forKey: .autoHoldOnAudioFailure) ?? false
        }
    }
}
