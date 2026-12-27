import AppKit
@preconcurrency import AVFoundation
import ApplicationServices

// MARK: - Этап 3: SessionLifecycle
//
// Жизненный цикл сессии: старт (fail-closed захват цели, refusal-фидбек,
// media-pause, движки), Esc-отмена, фокус-мониторинг, resume media,
// общие хелперы (индикатор, пост-обработка, stage-логи). Код перенесён из
// `DictationController.swift` 1:1 без изменения поведения (Этап 2 сохранён).
extension DictationController {

    func showIndicatorNearStatusBar() {
        // Этап 2 (M6): унифицировано на `screens.first` как в
        // `DictationIndicator.calculateTargetFrame` — `NSScreen.main`
        // расходился на мультимониторе (main = окно с фокусом, first = экран
        // с меню-баром, куда якорится капсула).
        let point: NSPoint
        if let frame = statusBar.statusItemButtonFrame {
            point = NSPoint(x: frame.midX, y: frame.maxY)
        } else if let screen = NSScreen.screens.first {
            point = NSPoint(x: screen.visibleFrame.maxX - 120, y: screen.visibleFrame.maxY)
        } else {
            point = NSPoint(x: 200, y: 200)
        }
        indicator.show(near: point)
    }

    func showPausedFeedback() {
        guard !settings.enabled, !isDictating, finalizeTask == nil else { return }
        sessionGeneration &+= 1
        let gen = sessionGeneration
        AppLogger.shared.logPipeline(
            stage: "start",
            code: "paused",
            action: "show_paused_hint",
            reason: "settings_enabled_false"
        )
        statusBar.setStatus(.idle)
        indicator.setStatus(.failed, message: "SingAR на паузе — включите ▶ в меню")
        showIndicatorNearStatusBar()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            guard let self, self.sessionGeneration == gen, !self.isDictating else { return }
            self.indicator.hide()
            self.statusBar.setStatus(.idle)
        }
    }

    // MARK: Public (called by HotkeyManager)

    func startDictation() {
        guard settings.enabled, !isDictating else {
            NSLog("[SingAR] startDictation skipped: enabled=\(settings.enabled) isDictating=\(isDictating)")
            return
        }
        if finalizeTask != nil {
            AppLogger.shared.log("⏳ startDictation skipped: previous finalization still in progress")
            onFocusLost?()
            indicator.setStatus(.recognizing, message: "Завершаю предыдущую запись…")
            showIndicatorNearStatusBar()
            return
        }

        isDictating = true
        sessionGeneration &+= 1
        // PRE-DMG-FIX: fail-closed capture AFTER the generation bump — the
        // target is bound to this session's generation from the start. No
        // verified editable target ⇒ refuse to start (no session, no writes).
        // The bumped generation is KEPT: a failed start still invalidates any
        // prior session's stale finalize, which can then never pass its
        // generation guard against the current controller state.
        let captureSucceeded = focusTargetGate.captureSessionTarget(generation: sessionGeneration)
        guard captureSucceeded else {
            // FIX-B1: discriminate the refusal CAUSE (presentation + log
            // only). The gate verdict above stays authoritative — this is a
            // double-check of the accessibility status AFTER the refusal, so
            // an explicitly denied AX surfaces the Settings path instead of
            // the generic "focus the field" hint. Self-frontmost (empty
            // Settings/Onboarding chrome) gets a dedicated hint; no user
            // content is read from the frontmost app.
            let axStatus = PermissionChecker.shared.status(of: .accessibility)
            let selfIsFrontmost = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                == Bundle.main.bundleIdentifier
            let refusalMessage = Self.refusalMessage(
                axStatus: axStatus,
                selfIsFrontmost: selfIsFrontmost
            )
            NSLog("[SingAR] no AX-verifiable editable target — not starting dictation")
            // FIX-B1: the refusal cause goes to singar.log too (AppLogger
            // itself mirrors into NSLog). Content-free: status only.
            let refusal = Self.refusalReason(axStatus: axStatus, selfIsFrontmost: selfIsFrontmost)
            let refusalCode = Self.startRefusalErrorCode(
                reason: refusal,
                processTrusted: AXIsProcessTrusted(),
                secureInput: LiveAXFocusProbe().isSecureEventInput()
            )
            AppLogger.shared.logPipeline(
                stage: "start",
                code: refusalCode,
                action: "capture_refused",
                reason: refusalCode
            )
            // FIX-B2: second readFocusedFacts is log-only (not a capture).
            // Self-frontmost already returns nil from the live probe.
            // Never log value / window title / document text.
            if let facts = LiveAXFocusProbe().readFocusedFacts() {
                AppLogger.shared.log(
                    Self.refusalDiagnosticsLog(
                        role: facts.identity.role,
                        settable: facts.isValueSettable
                    )
                )
            } else {
                AppLogger.shared.log(Self.refusalDiagnosticsLog(role: nil, settable: nil))
            }
            focusTargetGate.invalidate(generation: sessionGeneration)
            cancelGate.cancel()
            finalizeTask?.cancel()
            finalizeTask = nil
            isDictating = false
            onFocusLost?()
            // FIX-A: the pre-fix path returned here with only a menu-bar flash
            // BEFORE the capsule was ever shown, so the hotkey press looked
            // dead. Surface the refusal through the existing failed-capsule
            // mechanism and auto-hide it like every other failure path.
            // Fail-closed behavior above is UNCHANGED (no fallback capture).
            if Self.showsRefusalFeedback(captureSucceeded: captureSucceeded) {
                let gen = sessionGeneration
                statusBar.setStatus(.failed)
                indicator.setStatus(.failed, message: refusalMessage)
                showIndicatorNearStatusBar()
                DispatchQueue.main.asyncAfter(deadline: .now() + Self.refusalFeedbackHideDelay) { [weak self] in
                    guard let self, self.sessionGeneration == gen, !self.isDictating else { return }
                    self.indicator.hide()
                    self.statusBar.setStatus(.idle)
                }
            }
            return
        }
        // Gate 2.6: new start drops any stale pending window for its own
        // generation and opens the fresh recording window.
        cancelGate.beginSession()
        // A previous session's finalization must never outlive into this one.
        finalizeTask?.cancel()
        finalizeTask = nil
        recordingStartedAt = Date()
        lastLiveText = ""
        hasLiveTyped = false
        liveTypingSuppressedDueToFocusShift = false
        let liveFlags = Self.resolveLiveFlags(livePartials: settings.livePartials)
        feedsEngines = liveFlags.feedsEngines
        showsLiveHints = liveFlags.showsLiveHints
        injector.cancelPendingRestore()
        logStage("recording", startedAt: recordingStartedAt)

        // Smart Media Pause: async off Main Thread so CoreAudio / AppleScript / Process Tap
        // never delay dictation startup; guarded by session generation against rapid cancel.
        if settings.pauseMedia {
            let pauseGen = sessionGeneration
            media.pauseBackgroundMediaAsync(sessionID: pauseGen) { [weak self] didPause in
                guard let self, didPause else { return }
                if self.isDictating && self.sessionGeneration == pauseGen {
                    self.pausedMediaGeneration = pauseGen
                } else {
                    self.media.resumeBackgroundMedia(sessionID: pauseGen)
                }
            }
        }

        // Pre-warm local Whisper Metal server while the user speaks so finalize latency drops <1s.
        LocalWhisperServerManager.shared.warmUpIfConfigured()

        vad.reset()
        statusBar.setStatus(.listening)
        indicator.setStatus(.listening)
        startFocusMonitoring()

        // PRE-DMG-FIX: a new generation invalidates any older captured target.
        focusTargetGate.invalidate(generation: sessionGeneration &- 1)
        showIndicatorNearStatusBar()
        // Wall-clock waveform throttling (~45 Hz -> smooth fluid animation across all sample rates).
        var lastLevelEmitUptime: TimeInterval = 0
        vad.onLevel = { [weak self] level in
            let now = ProcessInfo.processInfo.systemUptime
            guard Self.shouldEmitWaveformLevel(lastEmitUptime: lastLevelEmitUptime, nowUptime: now) else { return }
            lastLevelEmitUptime = now
            let clamped = max(0, min(1, level))
            DispatchQueue.main.async { [weak self] in
                self?.indicator.setLevel(clamped)
            }
        }

        // Initialize engines: Apple Speech runs ONLY when user explicitly chose localOnly
        if settings.cloudModel == .localOnly {
            localAsr = SpeechEngine()
        } else {
            localAsr = NoopASREngine()
        }
        if feedsEngines && settings.cloudModel == .gemini35Transcribe && cloud.available {
            geminiAsr = GeminiLiveEngine()
        } else {
            geminiAsr = nil
        }

        let gen = sessionGeneration
        SoundFeedback.start()
        if settings.playSoundEffects {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.beginAudioCapture(generation: gen)
            }
        } else {
            beginAudioCapture(generation: gen)
        }
    }

    private func beginAudioCapture(generation gen: Int) {
        guard isDictating, sessionGeneration == gen else { return }
        audio.clearCapturedBuffers()
        audio.onCaptureLimitReached = { [weak self] in
            guard let self, self.isDictating, self.sessionGeneration == gen else {
                AppLogger.shared.log("⏳ capture budget callback dropped: stale or inactive session (gen=\(gen))")
                return
            }
            AppLogger.shared.log("⏳ capture budget reached (local safety budget) — finalizing session")
            self.indicator.setStatus(.recognizing, message: "Достигнут предел записи — финализация")
            self.onFocusLost?()
            self.stopDictation()
        }
        let started = audio.start { [weak self] buffer in
            guard let self, self.isDictating else { return }
            self.vad.feed(buffer)

            // Этап 2: кормление движков (`feedsEngines`) отделено от показа
            // подсказок (`showsLiveHints`, проверяется в `handleLivePartial`).
            if self.feedsEngines {
                if let gemini = self.geminiAsr {
                    gemini.feed(buffer) { [weak self] partial in
                        guard let self, self.isDictating else { return }
                        DispatchQueue.main.async {
                            if !partial.isEmpty {
                                self.handleLivePartial(partial)
                            }
                        }
                    }
                } else {
                    self.localAsr.feed(buffer) { [weak self] partial in
                        guard let self, self.isDictating else { return }
                        DispatchQueue.main.async {
                            self.handleLivePartial(partial)
                        }
                    }
                }
            }
        }
        if !started {
            isDictating = false
            stopFocusMonitoring()
            focusTargetGate.invalidate(generation: gen)
            cancelGate.cancel()
            onFocusLost?()
            resumeMediaIfNeeded()
            statusBar.setStatus(.failed)
            indicator.setStatus(.failed, message: "Ошибка микрофона")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, self.sessionGeneration == gen, !self.isDictating else { return }
                self.indicator.hide()
                self.statusBar.setStatus(.idle)
            }
        }
    }

    func cancelDictation() {
        finalizeTask?.cancel()
        finalizeTask = nil
        // PRE-DMG-FIX: the generation whose target/draft is being cancelled —
        // captured before the bump below.
        let genBeforeCancel = sessionGeneration
        sessionGeneration &+= 1
        // Gate 2.6: close the Esc window synchronously and invalidate the
        // generation so a stale finalize/late cleanup cannot reset it.
        cancelGate.cancel()
        let wasDictating = isDictating
        let cancelledBuffers = wasDictating ? audio.capturedBuffers : []
        let cancelledDurationMs = wasDictating ? Int(Date().timeIntervalSince(recordingStartedAt) * 1_000) : 0
        let cancelledHadSignal = wasDictating && vad.hasAnySignal
        let cancelledModel = Self.recordedModelName(
            cloudModel: settings.cloudModel,
            whisperFlavor: settings.whisperModelFlavor
        )

        isDictating = false
        stopFocusMonitoring()
        audio.stop()
        if wasDictating {
            AppLogger.shared.logPipeline(
                stage: "cancel",
                action: "cancelled",
                reason: "duration_ms=\(cancelledDurationMs) had_signal=\(cancelledHadSignal) buffers=\(cancelledBuffers.count)"
            )
            // Preserve audio >= 2s with real signal into History so an accidental Esc
            // never destroys a long dictation permanently.
            if cancelledDurationMs >= 2_000 && cancelledHadSignal && !cancelledBuffers.isEmpty && !AppLogger.isRunningTests {
                let snapshot = DictationBufferSnapshot(buffers: cancelledBuffers)
                let entryID = UUID().uuidString
                let history = self.history
                Task.detached(priority: .utility) {
                    guard let wavData = WAVWriter.wavData(from: snapshot.buffers),
                          let fileName = RecordingStore.shared.saveWAV(wavData, id: entryID) else { return }
                    await MainActor.run {
                        history.append(DictationHistoryEntry(
                            id: entryID,
                            timestamp: Date(),
                            provider: "cancelled",
                            model: cancelledModel,
                            latencyMs: 0,
                            text: "",
                            audioFileName: fileName,
                            durationMs: cancelledDurationMs,
                            status: .cancelled
                        ))
                    }
                }
            }
        }
        if Self.shouldPlayCancelSound(wasDictating: wasDictating) {
            SoundFeedback.stop()
        }
        indicator.hide()
        injector.cancelPendingRestore()

        // Gate 0.3 + PRE-DMG-FIX: erase the session-owned live draft only when
        // the session's captured target is still verified AND the caret sits
        // at the end of a provable owned window. Esc-cancellation of the
        // PROCESSING still happens regardless (fail-closed erase ≠ fail-open
        // cancel); an unverifiable draft is left in place — honest gap.
        if wasDictating, hasLiveTyped, !lastLiveText.isEmpty {
            switch focusTargetGate.verifiedOwnedRange(generation: genBeforeCancel, ownedText: lastLiveText) {
            case .success(let ownedRange):
                injector.backspace(count: ownedRange.length)
            case .failure(let denial):
                if denial == .selectionUnavailable && focusTargetGate.canMutate(generation: genBeforeCancel) == nil {
                    injector.backspace(count: (lastLiveText as NSString).length)
                } else {
                    NSLog("[SingAR] cancel: owned-range not verifiable (\(denial.rawValue)) — draft left in place, no destructive erase")
                }
            }
        }
        focusTargetGate.invalidate(generation: genBeforeCancel)
        lastLiveText = ""
        hasLiveTyped = false
        liveTypingSuppressedDueToFocusShift = false
        feedsEngines = false
        showsLiveHints = false

        // Only cancel engines owned by the recording session; a stale
        // finalization cleanup must not touch a new session's engines.
        if wasDictating {
            localAsr.cancel()
            geminiAsr?.cancel()
        } else if sessionGeneration == lastStoppedGeneration + 1 {
            // Esc in the stop→finalize hand-off window (no finalizeTask yet):
            // the engines still belong to the stopped session, so abort their
            // in-flight work. A newer session installs fresh engines and bumps
            // the generation past lastStoppedGeneration, so this never touches it.
            localAsr.cancel()
            geminiAsr?.cancel()
        }
        resumeMediaIfNeeded()
        statusBar.setStatus(.idle)
    }

    // MARK: Focus Monitoring

    func startFocusMonitoring() {
        focusCheckTimer?.invalidate()
        if settings.stopOnFocusLoss {
            focusCheckTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isDictating else { return }
                    if let denial = self.focusTargetGate.canMutate(generation: self.sessionGeneration) {
                        NSLog("[SingAR] focused target lost (\(denial.rawValue)) — stopping dictation")
                        self.onFocusLost?()
                        self.stopDictation()
                    }
                }
            }
        } else {
            focusCheckTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.isDictating else { return }
                    if !self.liveTypingSuppressedDueToFocusShift {
                        if self.focusTargetGate.canMutate(generation: self.sessionGeneration) != nil {
                            self.suppressLiveTypingDueToFocusShift()
                        }
                    }
                }
            }
        }
    }

    func stopFocusMonitoring() {
        focusCheckTimer?.invalidate()
        focusCheckTimer = nil
    }

    // PRE-DMG-FIX: the legacy fail-open textEditorFocused()/frontmost-bundle
    // fallback was removed; all write gating goes through
    // DictationFocusTargetGate (fail-closed, session-scoped).

    // MARK: Post-processing (shared: LiveTyping + Finalize pipelines)

    func processed(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }
        if settings.voiceCommands {
            return commands.process(raw)
        }
        return raw
    }

    func resumeMediaIfNeeded() {
        guard let pausedGen = pausedMediaGeneration else { return }
        pausedMediaGeneration = nil
        media.resumeBackgroundMedia(sessionID: pausedGen)
    }

    func logStage(_ stage: String, startedAt: Date, completed: Bool = false, errorCode: String? = nil) {
        let duration = Int(Date().timeIntervalSince(startedAt) * 1_000)
        let statusStr = completed ? "completed" : "started"
        if let errorCode {
            AppLogger.shared.logPipeline(
                stage: stage,
                code: errorCode,
                reason: "status=\(statusStr) duration_ms=\(duration)"
            )
        } else {
            AppLogger.shared.log("stage=\(stage) status=\(statusStr) duration_ms=\(duration)")
        }
    }
}
