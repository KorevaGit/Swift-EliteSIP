import Foundation
import Testing
@testable import MediaCore

@Suite("Слежение за зависанием захвата")
struct CaptureStallWatchTests {

    private let ms: UInt64 = 1_000_000

    @Test("До 200 мс тишина не подставляется и зависание не фиксируется")
    func silentBelowFillThreshold() {
        var watch = CaptureStallWatch(now: 1000 * ms)

        let evalAt199 = watch.evaluate(at: 1199 * ms, captureActive: true)
        #expect(!evalAt199.shouldPaceSilence)
        #expect(!evalAt199.didEnterSilenceFill)
        #expect(!evalAt199.shouldReportStall)

        let evalAt200 = watch.evaluate(at: 1200 * ms, captureActive: true)
        #expect(!evalAt200.shouldPaceSilence)
    }

    @Test("После 200 мс включает подстановку тишины, didEnterSilenceFill срабатывает один раз")
    func entersSilenceFillAfter200ms() {
        var watch = CaptureStallWatch(now: 0)

        let first = watch.evaluate(at: 201 * ms, captureActive: true)
        #expect(first.shouldPaceSilence)
        #expect(first.didEnterSilenceFill)
        #expect(!first.shouldReportStall)

        let second = watch.evaluate(at: 500 * ms, captureActive: true)
        #expect(second.shouldPaceSilence)
        #expect(!second.didEnterSilenceFill)
        #expect(!second.shouldReportStall)
    }

    @Test("Через 2,5 с при активном захвате один раз сообщает о зависании")
    func reportsStallOnceAt2500ms() {
        var watch = CaptureStallWatch(now: 0)

        _ = watch.evaluate(at: 2499 * ms, captureActive: true)
        let atStall = watch.evaluate(at: 2500 * ms, captureActive: true)
        #expect(atStall.shouldPaceSilence)
        #expect(atStall.shouldReportStall)

        let afterStall = watch.evaluate(at: 4000 * ms, captureActive: true)
        #expect(afterStall.shouldPaceSilence)
        #expect(!afterStall.shouldReportStall)
    }

    @Test("Без активного захвата тишина подставляется, но зависание не объявляется")
    func neverReportsStallWhenCaptureInactive() {
        var watch = CaptureStallWatch(now: 0)

        let eval = watch.evaluate(at: 5000 * ms, captureActive: false)
        #expect(eval.shouldPaceSilence)
        #expect(eval.didEnterSilenceFill)
        #expect(!eval.shouldReportStall)
    }

    @Test("Приход кадров сбрасывает таймер и сообщает о выходе из подстановки тишины")
    func captureResetsWatchAndReportsRecovery() {
        var watch = CaptureStallWatch(now: 0)

        // Обычный приход кадров (даже если это цифровые нули от hardware mute).
        let firstCaptureRecovered = watch.recordCapture(at: 20 * ms)
        #expect(!firstCaptureRecovered)
        let evalAt40 = watch.evaluate(at: 40 * ms, captureActive: true)
        #expect(!evalAt40.shouldPaceSilence)

        // Пауза > 200 мс -> подстановка тишины.
        _ = watch.evaluate(at: 300 * ms, captureActive: true)

        // Кадры вернулись -> recordCapture возвращает true (вышли из режима тишины).
        let recoveredFromSilence = watch.recordCapture(at: 320 * ms)
        #expect(recoveredFromSilence)
        let subsequentCaptureRecovered = watch.recordCapture(at: 340 * ms)
        #expect(!subsequentCaptureRecovered)

        // После сброса новое зависание снова отсчитывается с нуля.
        let later = watch.evaluate(at: 340 * ms + 2500 * ms, captureActive: true)
        #expect(later.shouldReportStall)
    }

    @Test("reset обнуляет состояние после пересборки тракта")
    func resetClearsState() {
        var watch = CaptureStallWatch(now: 0)
        _ = watch.evaluate(at: 3000 * ms, captureActive: true)

        watch.reset(at: 3100 * ms)
        let eval = watch.evaluate(at: 3200 * ms, captureActive: true)
        #expect(!eval.shouldPaceSilence)
        #expect(!eval.shouldReportStall)

        let nextStall = watch.evaluate(at: 3100 * ms + 2500 * ms, captureActive: true)
        #expect(nextStall.shouldReportStall)
    }
}
