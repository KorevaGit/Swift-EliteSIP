import Foundation

/// Не даёт macOS усыпить систему по бездействию, пока действует политика сна,
/// и постоянно отключает App Nap на всё время работы приложения.
///
/// Отказ от App Nap (`.userInitiatedAllowingIdleSystemSleep`) держится всегда:
/// иначе macOS склеивает таймеры и задерживает входящие вызовы у скрытого
/// приложения. Запрет автоматического сна (`.idleSystemSleepDisabled`)
/// включается и снимается поверх него по политике `SleepPolicy` из Spark:
/// экран гаснет как обычно, ручной сон и закрытие крышки не блокируются.
@MainActor
final class SleepGuard {

    private var appNapActivity: NSObjectProtocol?
    private var sleepActivity: NSObjectProtocol?
    private let log: (String) -> Void
    private(set) var isHeld = false

    // не переводится: системные причины ProcessInfo и строки журнала
    init(log: @escaping (String) -> Void) {
        self.log = log
        self.appNapActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
            reason: "SIP-регистрация и входящие вызовы"
        )
    }

    /// Обновляет запрет автоматического сна системы.
    // не переводится: системные причины ProcessInfo и строки журнала
    func update(hold: Bool) {
        guard hold != isHeld else { return }
        if hold {
            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .latencyCritical],
                reason: "Запрет автоматического сна по настройке EliteSIP"
            )
            isHeld = true
            log("сон: автоматический запрещён текущей настройкой")
        } else {
            if let sleepActivity {
                ProcessInfo.processInfo.endActivity(sleepActivity)
                self.sleepActivity = nil
            }
            isHeld = false
            log("сон: автоматический снова разрешён")
        }
    }

    /// Снимает все удержания перед завершением процесса.
    func stop() {
        update(hold: false)
        if let appNapActivity {
            ProcessInfo.processInfo.endActivity(appNapActivity)
            self.appNapActivity = nil
        }
    }
}
