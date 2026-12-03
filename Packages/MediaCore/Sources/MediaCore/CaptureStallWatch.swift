import Foundation

/// Слежение за зависанием захвата микрофона.
///
/// Отличает настоящий ступор драйвера/гарнитуры (CoreAudio не доставляет
/// ни одного буфера) от аппаратного mute на гарнитуре (буферы с нулевыми
/// отсчётами продолжают приходить в штатном темпе):
///
/// 1. Через 200 мс без кадров захвата включается подстановка тишины в RTP,
///    чтобы АТС и NAT не восприняли паузу как обрыв звонка.
/// 2. Через 2,5 с без кадров при активном захвате выдаётся событие
///    `VoiceAudioEngine.Event.inputStalled`.
public struct CaptureStallWatch: Sendable, Equatable {

    /// Пауза без кадров захвата, после которой в линию идёт тишина по часам.
    public static let fillSilenceAfterNanoseconds: UInt64 = 200_000_000
    /// Пауза без кадров захвата, после которой устройство признаётся зависшим.
    public static let stallReportNanoseconds: UInt64 = 2_500_000_000

    public struct Evaluation: Sendable, Equatable {
        /// Нужно ли прямо сейчас слать в линию тишину по часам.
        public var shouldPaceSilence: Bool = false
        /// Только что вошли в режим подстановки тишины (один раз на провал).
        public var didEnterSilenceFill: Bool = false
        /// Пора сообщить о зависшем микрофоне (один раз на зависание).
        public var shouldReportStall: Bool = false
    }

    private var lastCaptureAt: UInt64
    private var isFillingSilence = false
    private var reportedStall = false

    /// Уже было выдано событие о зависании захвата.
    public var isStalled: Bool { reportedStall }
    private let fillThreshold: UInt64
    private let stallThreshold: UInt64

    public init(
        now: UInt64,
        fillSilenceAfterNanoseconds: UInt64 = CaptureStallWatch.fillSilenceAfterNanoseconds,
        stallReportNanoseconds: UInt64 = CaptureStallWatch.stallReportNanoseconds
    ) {
        self.lastCaptureAt = now
        self.fillThreshold = fillSilenceAfterNanoseconds
        self.stallThreshold = stallReportNanoseconds
    }

    /// Сбрасывает отсчёт при запуске или пересборке захвата.
    public mutating func reset(at now: UInt64) {
        lastCaptureAt = now
        isFillingSilence = false
        reportedStall = false
    }

    /// Отмечает приход любых кадров от микрофона (включая цифровые нули).
    ///
    /// - Returns: `true`, если перед этим тракт уже шёл на подстановке тишины.
    @discardableResult
    public mutating func recordCapture(at now: UInt64) -> Bool {
        let recovered = isFillingSilence
        lastCaptureAt = now
        isFillingSilence = false
        reportedStall = false
        return recovered
    }

    /// Оценивает состояние захвата, когда новых кадров нет.
    public mutating func evaluate(at now: UInt64, captureActive: Bool) -> Evaluation {
        let gap = now >= lastCaptureAt ? now - lastCaptureAt : 0
        var result = Evaluation()

        if gap > fillThreshold {
            result.shouldPaceSilence = true
            if !isFillingSilence {
                isFillingSilence = true
                result.didEnterSilenceFill = true
            }
        }

        if captureActive, !reportedStall, gap >= stallThreshold {
            reportedStall = true
            result.shouldReportStall = true
        }

        return result
    }
}
