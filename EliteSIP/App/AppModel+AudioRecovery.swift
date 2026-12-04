import Foundation
import MediaCore
import SIPCore

/// Восстановление звука во время звонка без немедленного обрыва (`hangUp`).
///
/// Порядок шагов повторяет Windows 1.0.12 с учётом особенностей CoreAudio:
/// 1. Немедленно оставляем звонок и RTP-транспорт живыми.
/// 2. Если машина в управляемом режиме и Spark включил `autoHoldOnAudioFailure`,
///    переводим клиента на удержание (АТС играет музыку), пока чиним тракт.
/// 3. Пробуем повторно открыть выбранную гарнитуру каждые 3 секунды.
/// 4. После 2 неудачных попыток переводим разговор на встроенные микрофон и
///    динамики (`AudioFallback.find()`), снимаем удержание с подтверждением
///    200 OK от АТС (повторяя при отказе) и продолжаем следить за возвратом
///    гарнитуры по событиям CoreAudio и таймеру.
/// 5. Как только гарнитура вернулась и драйвер не висит, пробуем бесшовный
///    возврат через `trySwitchAudioRouteWithoutBlocking`: при отказе или
///    таймауте запасной встроенный звук продолжает вести разговор без разрыва.
extension AppModel {

    // MARK: - Подписи состояния восстановления

    static let audioRecoveringOnHoldStatus = NSLocalizedString(
        "Гарнитура не отвечает — клиент на удержании, восстанавливаем звук",
        comment: "состояние линии при автоудержании во время восстановления звука"
    )

    static let audioRecoveryReroutingStatus = NSLocalizedString(
        "Восстанавливаем звук… Новые звонки направляются коллегам",
        comment: "уведомление панели при ответе SIP 486 во время восстановления звука"
    )

    static let audioResumingCallStatus = NSLocalizedString(
        "Звук восстановлен. Снимаем звонок с удержания…",
        comment: "состояние линии при снятии автоудержания после восстановления звука"
    )

    static let audioRecoveryDoneStatus = NSLocalizedString(
        "Готово. Звук восстановлен",
        comment: "краткое состояние линии после успешного восстановления звука"
    )

    static let audioRecoveryFailedStatus = NSLocalizedString(
        "Не удалось восстановить звук. Переподключите гарнитуру",
        comment: "состояние линии после нескольких неудачных попыток восстановления звука"
    )

    static let audioFallbackStatus = NSLocalizedString(
        "Гарнитура не отвечает — звук идёт через колонки и микрофон компьютера",
        comment: "состояние линии при временном переводе на встроенный звук"
    )

    static let microphoneStalledStatus = NSLocalizedString(
        "Гарнитура не передаёт звук — переподключите её",
        comment: "состояние линии, когда микрофон перестал отдавать кадры"
    )

    // MARK: - События для Spark (`audio` / `audio_repair`)

    func recordHeadsetBack(_ message: String) {
        headsetAlertActive = false
        headsetHealthyReportedInSession = true
        ClientEventLog.shared.record(.audio, .info, message)
    }

    func recordHeadsetFailure(_ message: String) {
        headsetAlertActive = true
        ClientEventLog.shared.record(.audio, .warning, message)
    }

    /// Первый успешный запуск звука в сеансе и первый успешный запуск после сбоя
    /// снимают висящую тревогу `audio` в Spark (например, если прошлый звонок
    /// завершился до починки гарнитуры или приложение перезапускали).
    func noteHealthyHeadsetStart(deviceName: String) {
        guard headsetAlertActive || !headsetHealthyReportedInSession else { return }
        // не переводится: запись журнала Spark
        recordHeadsetBack("гарнитура отвечает: «\(deviceName)»")
    }

    func resetHeadsetTelemetryState() {
        headsetAlertActive = false
        headsetHealthyReportedInSession = false
    }

    func recordAudioRepair(stage: String, result: String, device: String? = nil) {
        let message: String
        if let device, !device.isEmpty {
            message = "\(stage): «\(device)» — \(result)"
        } else {
            message = "\(stage): \(result)"
        }
        ClientEventLog.shared.record(.audioRepair, .info, message)
    }

    // MARK: - Окно SIP 486 для новых входящих

    func shouldRejectIncomingForAudioRecovery(
        now: UInt64 = DispatchTime.now().uptimeNanoseconds
    ) -> Bool {
        var deadlines = Array(audioRecoveryDeadlines.values)
        if let hungDeadline = hungAudioRoutingDeadline {
            if sharedVoiceBus?.isDeviceHung == true {
                deadlines.append(hungDeadline)
            } else {
                hungAudioRoutingDeadline = nil
            }
        }
        return AudioRecoveryPolicy.shouldRejectIncoming(
            enabled: settings.audio.rejectIncomingDuringAudioRecovery,
            deadlines: deadlines,
            now: now
        )
    }

    // MARK: - Вход и отмена восстановления

    func beginAudioRecovery(on lineID: String, session: MediaSession, reason: String) {
        // не переводится: записи журнала приложения и Spark
        guard isLiveSession(session, on: lineID) else { return }
        guard audioRecoveryTasks[lineID] == nil else { return }

        let now = DispatchTime.now().uptimeNanoseconds
        audioRecoveryDeadlines[lineID] = now + AudioRecoveryPolicy.routingWindowNanoseconds
        audioRecoveryDoneTasks.removeValue(forKey: lineID)?.cancel()

        let primaryDevice = primaryInputDeviceLabel()
        let message = "звук линии \(lineID) не поднялся: \(reason); восстанавливаем звук"
        append(level: .error, message: message)
        recordAudioRepair(stage: "открытие тракта", result: reason, device: primaryDevice)
        setStatus(Self.audioRecoveringStatus, on: lineID)

        audioRecoveryTasks[lineID] = Task { @MainActor [weak self] in
            await self?.runAudioRecovery(lineID: lineID, session: session)
        }
    }

    func cancelAudioRecovery(on lineID: String) {
        audioRecoveryTasks.removeValue(forKey: lineID)?.cancel()
        audioRecoveryDoneTasks.removeValue(forKey: lineID)?.cancel()
        if let deadline = audioRecoveryDeadlines.removeValue(forKey: lineID),
           sharedVoiceBus?.isDeviceHung == true {
            hungAudioRoutingDeadline = max(hungAudioRoutingDeadline ?? 0, deadline)
        }
    }

    func cancelAllAudioRecoveries() {
        for task in audioRecoveryTasks.values { task.cancel() }
        audioRecoveryTasks.removeAll()
        for task in audioRecoveryDoneTasks.values { task.cancel() }
        audioRecoveryDoneTasks.removeAll()
        if sharedVoiceBus?.isDeviceHung == true,
           let maxDeadline = audioRecoveryDeadlines.values.max() {
            hungAudioRoutingDeadline = max(hungAudioRoutingDeadline ?? 0, maxDeadline)
        }
        audioRecoveryDeadlines.removeAll()
        wakeAudioCatalogWaiters()
    }

    /// Будит ожидание возврата гарнитуры, как только CoreAudio сообщил об изменении устройств.
    func notifyAudioCatalogChangedForRecovery() {
        if sharedVoiceBus?.isDeviceHung != true {
            hungAudioRoutingDeadline = nil
        }
        wakeAudioCatalogWaiters()
    }

    // MARK: - Основной цикл восстановления

    private func runAudioRecovery(lineID: String, session: MediaSession) async {
        // не переводится: записи журнала приложения и Spark
        let startedAt = DispatchTime.now().uptimeNanoseconds
        var recovered = false

        defer {
            audioRecoveryTasks.removeValue(forKey: lineID)
            if let deadline = audioRecoveryDeadlines.removeValue(forKey: lineID),
               !recovered,
               sharedVoiceBus?.isDeviceHung == true {
                hungAudioRoutingDeadline = max(hungAudioRoutingDeadline ?? 0, deadline)
            }
            if recovered, isLiveSession(session, on: lineID) {
                showRecoveryDoneBriefly(on: lineID)
            }
        }

        let wantsAutoHold = settings.panel.mode == .managed && settings.panel.autoHoldOnAudioFailure
        var held = false
        var holdAttempts = 0
        var failureShown = false

        func tryAutoHoldIfNeeded() async {
            guard wantsAutoHold, !held, holdAttempts < 3, isLiveSession(session, on: lineID) else { return }
            holdAttempts += 1
            held = await setHold(true, on: lineID)
            guard isLiveSession(session, on: lineID) else { return }
            if held {
                if !failureShown {
                    setStatus(Self.audioRecoveringOnHoldStatus, on: lineID)
                }
            } else {
                // `setHold` при отказе ставит «Разговор» — возвращаем статус ремонта,
                // чтобы оператор не видел ложного «всё в порядке» без звука.
                setStatus(failureShown ? Self.audioRecoveryFailedStatus : Self.audioRecoveringStatus, on: lineID)
            }
        }

        await tryAutoHoldIfNeeded()

        let originalInputUID = settings.audio.inputDeviceUID
        let originalOutputUID = settings.audio.outputDeviceUID
        let originalInputName = primaryInputDeviceLabel()

        var attempts = 0
        var fallbackTried = false
        var failureReported = false

        while !Task.isCancelled && isLiveSession(session, on: lineID) {
            try? await Task.sleep(nanoseconds: AudioRecoveryPolicy.retryIntervalNanoseconds)
            guard !Task.isCancelled, isLiveSession(session, on: lineID) else { break }
            guard activeLineID == lineID else { continue }

            await tryAutoHoldIfNeeded()
            guard !Task.isCancelled, isLiveSession(session, on: lineID) else { break }

            attempts += 1
            do {
                try await session.reopenAudioWithoutBlocking()
            } catch {
                guard !Task.isCancelled, isLiveSession(session, on: lineID) else { break }
                let reason = describe(error)
                if attempts <= 3 {
                    recordAudioRepair(
                        stage: "повторное открытие тракта",
                        result: "попытка \(attempts): \(reason)",
                        device: originalInputName
                    )
                }
                if !failureShown && attempts >= 3 {
                    failureShown = true
                    audioRecoveryDeadlines[lineID] = 0
                    setStatus(Self.audioRecoveryFailedStatus, on: lineID)
                }
                if failureShown && !failureReported {
                    failureReported = true
                    recordHeadsetFailure(
                        "звук линии \(lineID) не восстановился: \(reason); «\(originalInputName)»"
                    )
                }

                guard attempts >= AudioRecoveryPolicy.fallbackAfterAttempts, !fallbackTried else {
                    continue
                }
                fallbackTried = true

                guard let fallback = await tryFallbackAudio(
                    on: lineID,
                    session: session,
                    originalInputUID: originalInputUID,
                    originalOutputUID: originalOutputUID
                ) else {
                    continue
                }

                if held {
                    guard await resumeAfterRecovery(on: lineID, session: session) else { return }
                }
                audioRecoveryDeadlines[lineID] = 0
                setStatus(Self.audioFallbackStatus, on: lineID)
                recovered = await returnToHeadset(
                    on: lineID,
                    session: session,
                    originalInputUID: originalInputUID,
                    originalOutputUID: originalOutputUID,
                    originalInputName: originalInputName,
                    fallback: fallback
                )
                return
            }

            guard !Task.isCancelled, isLiveSession(session, on: lineID) else { break }
            syncRecoveredAudioState(session, on: lineID)
            let elapsed = elapsedSeconds(since: startedAt)
            append(level: .info, message: "звук линии \(lineID) восстановлен через \(elapsed) с")
            recordAudioRepair(
                stage: "повторное открытие тракта",
                result: "звук восстановлен",
                device: originalInputName
            )

            if held {
                guard await resumeAfterRecovery(on: lineID, session: session) else { return }
            }
            recordHeadsetBack("звук звонка восстановлен через \(elapsed) с")
            recovered = true
            return
        }

        let elapsed = elapsedSeconds(since: startedAt)
        append(level: .warning, message: "звук линии \(lineID) не восстановлен до конца звонка (\(elapsed) с)")
    }

    // MARK: - Снятие удержания с подтверждением АТС

    private func resumeAfterRecovery(on lineID: String, session: MediaSession) async -> Bool {
        audioRecoveryDeadlines[lineID] = 0
        setStatus(Self.audioResumingCallStatus, on: lineID)

        while !Task.isCancelled && isLiveSession(session, on: lineID) {
            if activeLineID == lineID {
                if line(lineID)?.isOnHold == false {
                    return true
                }
                if await setHold(false, on: lineID) {
                    return isLiveSession(session, on: lineID)
                }
            }
            try? await Task.sleep(nanoseconds: AudioRecoveryPolicy.retryIntervalNanoseconds)
        }
        return false
    }

    // MARK: - Переключение на встроенный запасной звук

    private func tryFallbackAudio(
        on lineID: String,
        session: MediaSession,
        originalInputUID: String?,
        originalOutputUID: String?
    ) async -> AudioFallback.Choice? {
        // не переводится: записи журнала приложения и Spark
        guard let choice = AudioFallback.find() else {
            append(
                level: .warning,
                message: "звук линии \(lineID): запасного звука нет — встроенной карты с микрофоном и выводом не найдено"
            )
            recordAudioRepair(
                stage: "запасной звук",
                result: "встроенная карта с микрофоном и выводом отсутствует"
            )
            return nil
        }

        // Если основными и так были эти же встроенные устройства,
        // переключение на них же не даст нового маршрута.
        if originalInputUID == choice.input.uid && originalOutputUID == choice.output.uid {
            return nil
        }

        do {
            try await session.switchAudioDevicesWithoutBlocking(
                inputDeviceUID: choice.input.uid,
                outputDeviceUID: choice.output.uid
            )
        } catch {
            let reason = describe(error)
            append(level: .warning, message: "звук линии \(lineID): запасной звук не поднялся — \(reason)")
            recordAudioRepair(stage: "запасной звук", result: reason, device: choice.input.name)
            return nil
        }

        guard isLiveSession(session, on: lineID) else { return nil }
        syncRecoveredAudioState(session, on: lineID)
        append(
            level: .info,
            message: "звук линии \(lineID): временно «\(choice.input.name)» и «\(choice.output.name)», пока гарнитура не ответит"
        )
        recordAudioRepair(stage: "запасной звук", result: "подключён", device: choice.input.name)
        return choice
    }

    // MARK: - Бесшовный возврат с запасного звука на гарнитуру

    private func returnToHeadset(
        on lineID: String,
        session: MediaSession,
        originalInputUID: String?,
        originalOutputUID: String?,
        originalInputName: String,
        fallback: AudioFallback.Choice
    ) async -> Bool {
        // не переводится: записи журнала приложения и Spark
        var failureReported = false

        while !Task.isCancelled && isLiveSession(session, on: lineID) {
            await waitForAudioCatalogChangeOrTimeout(AudioRecoveryPolicy.headsetReturnCheckNanoseconds)
            guard !Task.isCancelled, isLiveSession(session, on: lineID) else { return false }
            guard activeLineID == lineID else { continue }

            let availableInputs = Set(audioCatalog.inputs.map(\.uid))
            let availableOutputs = Set(audioCatalog.outputs.map(\.uid))
            let defaultInputUID = AudioDeviceCatalog.defaultInput?.uid
            let defaultOutputUID = AudioDeviceCatalog.defaultOutput?.uid

            let ready = AudioRecoveryPolicy.canAttemptHeadsetReturn(
                isDeviceHung: session.isAudioDeviceHung,
                originalInputUID: originalInputUID,
                originalOutputUID: originalOutputUID,
                fallbackInputUID: fallback.input.uid,
                fallbackOutputUID: fallback.output.uid,
                availableInputUIDs: availableInputs,
                availableOutputUIDs: availableOutputs,
                defaultInputUID: defaultInputUID,
                defaultOutputUID: defaultOutputUID
            )

            guard ready else {
                if !failureReported && !session.isAudioDeviceHung {
                    failureReported = true
                    recordHeadsetFailure(
                        "гарнитура не вернулась, звонок на запасном звуке: «\(originalInputName)»"
                    )
                }
                continue
            }

            do {
                let switched = try await session.trySwitchAudioRouteWithoutBlocking(
                    inputDeviceUID: originalInputUID,
                    outputDeviceUID: originalOutputUID
                )
                guard switched else { continue }
            } catch {
                recordAudioRepair(
                    stage: "возврат с запасного звука",
                    result: describe(error),
                    device: originalInputName
                )
                continue
            }

            guard isLiveSession(session, on: lineID) else { return false }
            syncRecoveredAudioState(session, on: lineID)
            let returnedName = session.route.input?.name ?? originalInputName
            append(level: .info, message: "звук линии \(lineID) вернулся на «\(returnedName)»")
            recordAudioRepair(
                stage: "возврат с запасного звука",
                result: "гарнитура отдаёт звук",
                device: returnedName
            )
            recordHeadsetBack("звонок вернулся на гарнитуру «\(returnedName)»")
            return true
        }
        return false
    }

    // MARK: - Вспомогательные

    private func isLiveSession(_ session: MediaSession, on lineID: String) -> Bool {
        line(lineID)?.media === session
    }

    func primaryInputDeviceLabel() -> String {
        // не переводится: запасная подпись для журнала Spark
        if !settings.audio.inputDeviceName.isEmpty {
            return settings.audio.inputDeviceName
        }
        if let uid = settings.audio.inputDeviceUID {
            return audioCatalog.inputs.first { $0.uid == uid }?.name ?? uid
        }
        return audioCatalog.defaultInputName ?? "системный вход"
    }

    private func elapsedSeconds(since startedAt: UInt64) -> Int {
        let now = DispatchTime.now().uptimeNanoseconds
        let elapsed = now >= startedAt ? now - startedAt : 0
        return Int((Double(elapsed) / 1_000_000_000.0).rounded())
    }

    private func syncRecoveredAudioState(_ session: MediaSession, on lineID: String) {
        mutate(lineID) {
            $0.isMediaStarting = false
            $0.audioRoute = session.route
            $0.echoCancellationActive = session.usesEchoCancellation
            $0.isMicrophoneMissing = session.isMicrophoneUnavailable
        }
        applyAudioState(on: lineID)
        startLevelPolling()
        startMediaSummaries()
    }

    private func showRecoveryDoneBriefly(on lineID: String) {
        setStatus(Self.audioRecoveryDoneStatus, on: lineID)
        audioRecoveryDoneTasks.removeValue(forKey: lineID)?.cancel()
        audioRecoveryDoneTasks[lineID] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard !Task.isCancelled, let self, let line = self.line(lineID) else { return }
            self.audioRecoveryDoneTasks.removeValue(forKey: lineID)
            if line.status == Self.audioRecoveryDoneStatus {
                self.setStatus(
                    line.isOnHold
                        ? NSLocalizedString("На удержании", comment: "состояние линии")
                        : NSLocalizedString("Разговор", comment: "состояние линии"),
                    on: lineID
                )
            }
        }
    }

    private func waitForAudioCatalogChangeOrTimeout(_ timeoutNanoseconds: UInt64) async {
        let waiterID = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let timeoutTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: timeoutNanoseconds)
                    self?.resumeAudioCatalogWaiter(id: waiterID)
                }
                audioCatalogWaiters[waiterID] = (continuation: continuation, timeout: timeoutTask)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.resumeAudioCatalogWaiter(id: waiterID)
            }
        }
    }

    private func resumeAudioCatalogWaiter(id: UUID) {
        guard let waiter = audioCatalogWaiters.removeValue(forKey: id) else { return }
        waiter.timeout.cancel()
        waiter.continuation.resume()
    }

    private func wakeAudioCatalogWaiters() {
        let waiters = audioCatalogWaiters
        audioCatalogWaiters.removeAll()
        for (_, waiter) in waiters {
            waiter.timeout.cancel()
            waiter.continuation.resume()
        }
    }
}
