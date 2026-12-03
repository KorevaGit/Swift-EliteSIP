import Foundation

/// Правила восстановления звука во время звонка: окно SIP 486 для новых
/// вызовов и условия бесшовного возврата с запасного звука на гарнитуру.
public enum AudioRecoveryPolicy {

    /// Первые 12 с восстановления: при включённой настройке новые входящие
    /// могут получать SIP 486, чтобы АТС передала лид другому оператору.
    public static let routingWindowNanoseconds: UInt64 = 12_000_000_000

    /// Пауза между попытками повторного открытия тракта и снятия с удержания.
    public static let retryIntervalNanoseconds: UInt64 = 3_000_000_000

    /// Периодическая проверка возврата гарнитуры поверх событий CoreAudio.
    public static let headsetReturnCheckNanoseconds: UInt64 = 5_000_000_000

    /// После скольких неудачных попыток открыть основную гарнитуру пробовать запасной звук.
    public static let fallbackAfterAttempts: Int = 2

    /// Нужно ли ответить 486 новому входящему во время восстановления звука.
    public static func shouldRejectIncoming<S: Sequence>(
        enabled: Bool,
        deadlines: S,
        now: UInt64
    ) -> Bool where S.Element == UInt64 {
        guard enabled else { return false }
        return deadlines.contains { $0 > now }
    }

    /// Готова ли исходная гарнитура к попытке бесшовного возврата с запасного звука.
    ///
    /// - Если в шине ещё висит незавершённое открытие драйвера (`isDeviceHung`),
    ///   попытку пропускаем.
    /// - Если в настройках задан явный UID входа или выхода, ждём, пока эти
    ///   устройства снова появятся в каталоге CoreAudio.
    /// - Если выбрано «системное по умолчанию» (`nil`), ждём, пока системный
    ///   вход или выход перестанет указывать на сам запасной встроенный звук —
    ///   иначе возврат переключил бы встроенный тракт обратно на него же.
    public static func canAttemptHeadsetReturn(
        isDeviceHung: Bool,
        originalInputUID: String?,
        originalOutputUID: String?,
        fallbackInputUID: String,
        fallbackOutputUID: String,
        availableInputUIDs: Set<String>,
        availableOutputUIDs: Set<String>,
        defaultInputUID: String?,
        defaultOutputUID: String?
    ) -> Bool {
        guard !isDeviceHung else { return false }

        if let originalInputUID {
            guard availableInputUIDs.contains(originalInputUID) else { return false }
        }
        if let originalOutputUID {
            guard availableOutputUIDs.contains(originalOutputUID) else { return false }
        }

        let targetInputUID = originalInputUID ?? defaultInputUID
        let targetOutputUID = originalOutputUID ?? defaultOutputUID

        // Если обе стороны в итоге указывают на тот же запасной встроенный звук,
        // гарнитура ещё не вернулась — переключать некуда.
        if targetInputUID == fallbackInputUID && targetOutputUID == fallbackOutputUID {
            return false
        }
        if originalInputUID == nil && targetInputUID == nil {
            return false
        }
        if originalOutputUID == nil && targetOutputUID == nil {
            return false
        }
        return true
    }
}
