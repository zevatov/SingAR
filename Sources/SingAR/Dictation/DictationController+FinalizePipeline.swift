import AppKit
@preconcurrency import AVFoundation

// MARK: - FinalizePipeline
//
// stop→snapshot→persist WAV→ASR/polish→commit/clipboard-fallback→history→HUD.
// Preserves fail-closed focus ownership, generation guards, and cancelGate phases,
// while guaranteeing no recorded dictation is ever lost (WAV persisted before Whisper
// and failed/empty/rejected sessions are saved into History for one-click re-transcription).
extension DictationController {

    func stopDictation() {
        guard isDictating else { return }
        isDictating = false
        stopFocusMonitoring()

        let gen = sessionGeneration
        lastStoppedGeneration = gen
        // Gate 2.6: open the pending-finalization window SYNCHRONOUSLY, before
        // the 120ms hand-off, so Esc in that window still reaches cancel.
        cancelGate.markPendingFinalization(gen: gen)
        let transcribingStartedAt = Date()
        let recordingDurationMs = Int(Date().timeIntervalSince(recordingStartedAt) * 1000)
        logStage("recording", startedAt: recordingStartedAt, completed: true)
        SoundFeedback.stop()
        resumeMediaIfNeeded()

        // Silence / Noise Hallucination Gate:
        // If no speech/signal was detected during the recording session, skip ASR
        // so pure silence never produces phantoms. Quiet non-zero speech in local
        // Whisper mode still passes through to Whisper (Silero VAD + `-nth 0.60` + hallucination filter).
        vad.logSessionDiagnostic()
        if !Self.shouldRunASR(
            hasSpoken: vad.hasSpoken,
            hasAnySignal: vad.hasAnySignal,
            cloudModel: settings.cloudModel
        ) {
            let noSignalReason = vad.hasAnySignal ? "vad_has_spoken_false" : "mic_silence_or_zeroes"
            AppLogger.shared.logPipeline(
                stage: "vad",
                code: "no_speech",
                action: "skip_asr",
                reason: noSignalReason
            )
            audio.stop()
            localAsr.cancel()
            geminiAsr?.cancel()
            if hasLiveTyped && !lastLiveText.isEmpty {
                let range = NSRange(location: 0, length: (lastLiveText as NSString).length)
                if !focusTargetGate.replaceText(generation: gen, range: range, with: "") {
                    injector.backspace(count: range.length)
                }
                lastLiveText = ""
                hasLiveTyped = false
            }
            statusBar.setStatus(.failed)
            let emptyMsg = vad.hasAnySignal ? "Речь не обнаружена" : "Микрофон не передаёт звук"
            indicator.setStatus(.failed, message: emptyMsg)
            cancelGate.finalizeFinished(gen: gen)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                guard let self, self.sessionGeneration == gen else { return }
                self.indicator.hide()
                self.statusBar.setStatus(.idle)
            }
            return
        }

        logStage("transcribing", startedAt: transcribingStartedAt)

        // Transition to Processing state in both capsule indicator and status bar
        statusBar.setStatus(.recognizing)
        indicator.setStatus(.recognizing)

        // Immutable snapshot of THIS session's audio, taken synchronously and
        // bound to `gen` before any async work starts.
        let bufferSnapshot = DictationBufferSnapshot(buffers: audio.capturedBuffers)
        let snapshotTruncated = audio.didReachCaptureLimit
        let entryID = UUID().uuidString
        // Stop the tap synchronously so post-stop frames can never cross the
        // session boundary into the next dictation's buffer store.
        audio.stop()

        let task = Task { @MainActor [weak self] in
            // Short delay before finalize keeps prior timing parity while keeping
            // the task immediately cancellable via Esc during the hand-off window.
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard let self, self.sessionGeneration == gen, !Task.isCancelled else { return }

            let (localAsr, geminiAsr) = (self.localAsr, self.geminiAsr)
            let cloudModel = self.settings.cloudModel
            let whisperFlavor = self.settings.whisperModelFlavor
            let cloudCleanup = self.settings.cloudCleanup
            let aiPromptMode = self.settings.aiPromptMode
            let cloudAvailable = self.cloud.available

            var provider = "live"
            var model = Self.recordedModelName(
                cloudModel: cloudModel,
                whisperFlavor: whisperFlavor
            )

            // 1. Gather live text from engines
            async let localFinal = localAsr.finalize()
            async let geminiFinal = geminiAsr?.finalize() ?? ""

            let l = await localFinal
            let g = await geminiFinal

            var transcript = !g.isEmpty ? g : l
            if transcript.isEmpty {
                transcript = self.lastLiveText
            }

            var finalText = self.processed(transcript)
            AppLogger.shared.log("📝 stopDictation: audioRecorded=\(recordingDurationMs)ms, buffers=\(bufferSnapshot.buffers.count), liveText=\(AppLogger.redactedPreview(finalText)), cloudModel=\(model), cloudCleanup=\(cloudCleanup)")

            // 2. Encode WAV and persist to local RecordingStore BEFORE Whisper runs,
            // so even empty/failed/focus-rejected sessions can be re-transcribed later.
            guard self.sessionGeneration == gen, !Task.isCancelled else { return }
            self.cancelGate.finalizeTaskInstalled(gen: gen)

            let shouldPersistAudio = !AppLogger.isRunningTests
            let encoded = await Task.detached(priority: .userInitiated) { () -> (Data?, String?) in
                guard let wavData = WAVWriter.wavData(from: bufferSnapshot.buffers) else {
                    return (nil, nil)
                }
                let fileName = shouldPersistAudio ? RecordingStore.shared.saveWAV(wavData, id: entryID) : nil
                return (wavData, fileName)
            }.value
            let audioData = encoded.0
            let savedAudioFileName = encoded.1

            guard self.sessionGeneration == gen, !Task.isCancelled else { return }

            var cloudError: CloudASRError?
            var polishError: CloudASRError?
            var captureBudgetTruncatedCommit = false
            var captureBudgetAudioClipped = false

            if Self.shouldSkipCloudForTruncatedSnapshot(snapshotTruncated: snapshotTruncated, liveOrLocalText: finalText) {
                AppLogger.shared.log("⛔️ stopDictation: snapshot bounded at local capture budget — skipping cloud passes to keep the FULL live text (no truncated replacement)")
                captureBudgetTruncatedCommit = true
            } else if cloudAvailable, let audioData {
                if snapshotTruncated {
                    captureBudgetAudioClipped = true
                    AppLogger.shared.log("⚠️ stopDictation: snapshot bounded at 10-min capture budget with empty live text — transcribing captured audio buffer")
                }
                AppLogger.shared.log("🎧 stopDictation: WAV generated OK, size=\(audioData.count) bytes, running \(model)...")
                let asrStart = Date()
                let asrOutcome = await self.cloud.cloudTranscribeResult(audio: audioData)
                guard self.sessionGeneration == gen, !Task.isCancelled else { return }

                if case .success(let transcribed) = asrOutcome {
                    let asrElapsed = Int(Date().timeIntervalSince(asrStart) * 1000)
                    AppLogger.shared.log("✅ stopDictation: ASR finished in \(asrElapsed)ms: transcribed=\(AppLogger.redactedPreview(transcribed))")

                    var polishedText: String?
                    // 3. Optional Vibe-Coder polish pass
                    if cloudCleanup {
                        let polishStart = Date()
                        switch await self.cloud.polishResult(text: transcribed) {
                        case .success(let p):
                            polishedText = p
                            AppLogger.shared.log("✨ stopDictation: Polish finished in \(Int(Date().timeIntervalSince(polishStart) * 1000))ms: polished=\(AppLogger.redactedPreview(p))")
                        case .failure(let pe):
                            polishError = pe
                            AppLogger.shared.logPipeline(
                                stage: "polish",
                                code: pe.logCode,
                                action: "fallback_unpolished",
                                reason: "\(pe.logReason) elapsed_ms=\(Int(Date().timeIntervalSince(polishStart) * 1000))"
                            )
                        }
                    }

                    guard self.sessionGeneration == gen, !Task.isCancelled else { return }

                    if let polished = polishedText, !polished.isEmpty {
                        finalText = self.processed(polished)
                        provider = cloudModel.rawValue + "+polish"
                    } else if cloudModel == .localWhisperTurbo {
                        let kept = Self.whisperFallbackText(liveOrLocal: finalText, cloudText: transcribed)
                        if kept.isEmpty {
                            cloudError = .emptySpeech
                            AppLogger.shared.logPipeline(
                                stage: "asr",
                                code: "empty_result",
                                action: "skip_insert",
                                reason: "whisper_and_fallback_empty"
                            )
                            finalText = ""
                        } else if transcribed.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            finalText = kept
                        } else {
                            finalText = self.processed(kept)
                        }
                        provider = cloudModel.rawValue
                    } else {
                        finalText = self.processed(transcribed)
                        provider = cloudModel.rawValue
                    }
                    model = Self.recordedModelName(
                        cloudModel: cloudModel,
                        whisperFlavor: whisperFlavor
                    )
                } else {
                    if case .failure(let e) = asrOutcome { cloudError = e }
                    let asrFailure = cloudError ?? .emptySpeech
                    AppLogger.shared.logPipeline(
                        stage: "asr",
                        code: asrFailure.logCode,
                        action: "fallback_live",
                        reason: asrFailure.logReason
                    )
                    if cloudModel == .localWhisperTurbo {
                        let kept = Self.whisperFallbackText(liveOrLocal: finalText, cloudText: "")
                        if kept.isEmpty {
                            AppLogger.shared.logPipeline(
                                stage: "asr",
                                code: "empty_result",
                                action: "skip_insert",
                                reason: "whisper_and_fallback_empty"
                            )
                        }
                        finalText = kept
                    }
                }
            } else {
                let wavMissing = cloudAvailable
                AppLogger.shared.logPipeline(
                    stage: "asr",
                    code: wavMissing ? "wav_encode_failed" : "cloud_unavailable",
                    action: "skip_cloud",
                    reason: "available=\(cloudAvailable) buffers=\(bufferSnapshot.buffers.count)"
                )
                if cloudModel == .localWhisperTurbo {
                    if !wavMissing {
                        cloudError = .missingModel
                    }
                    let kept = Self.whisperFallbackText(liveOrLocal: finalText, cloudText: "")
                    if kept.isEmpty {
                        AppLogger.shared.logPipeline(
                            stage: "asr",
                            code: "empty_result",
                            action: "skip_insert",
                            reason: wavMissing ? "wav_encode_failed" : "cloud_unavailable"
                        )
                    }
                    finalText = kept
                }
            }

            let appendDirective = Self.shouldAppendThinkEnReplyRuDirective(
                aiPromptMode: aiPromptMode,
                cloudModel: cloudModel,
                whisperFlavor: whisperFlavor
            )
            if !finalText.isEmpty, appendDirective {
                finalText = "\(finalText)\n\n[Think in English, reply in Russian]"
            }

            guard self.sessionGeneration == gen, !Task.isCancelled else { return }
            self.finalizeTask = nil
            self.logStage("transcribing", startedAt: transcribingStartedAt, completed: true)

            // Re-activate original target app when multitasking mode is active (`stopOnFocusLoss == false`),
            // polling briefly (up to 400 ms) until AppKit confirms activation instead of a fixed 100 ms guess.
            if !self.settings.stopOnFocusLoss, let targetPID = self.focusTargetGate.capturedPID {
                if let targetApp = NSRunningApplication(processIdentifier: targetPID), !targetApp.isActive {
                    AppLogger.shared.log("🪟 focus guard disabled: re-activating original target app (PID=\(targetPID))")
                    targetApp.activate()
                    for _ in 0..<8 {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                        guard self.sessionGeneration == gen, !Task.isCancelled else { return }
                        if targetApp.isActive {
                            try? await Task.sleep(nanoseconds: 50_000_000)
                            break
                        }
                    }
                    guard self.sessionGeneration == gen, !Task.isCancelled else { return }
                }
            }

            self.continueFinalizeAfterActivation(
                gen: gen,
                entryID: entryID,
                recordingDurationMs: recordingDurationMs,
                savedAudioFileName: savedAudioFileName,
                textToCommit: finalText,
                recordedProvider: provider,
                recordedModel: model,
                truncationWarning: captureBudgetTruncatedCommit,
                audioClippedWarning: captureBudgetAudioClipped,
                finalCloudError: cloudError,
                finalPolishError: polishError
            )
        }

        self.finalizeTask = task
    }

    /// Final commit step after optional target-app re-activation.
    /// Runs strictly on `@MainActor`.
    private func continueFinalizeAfterActivation(
        gen: Int,
        entryID: String,
        recordingDurationMs: Int,
        savedAudioFileName: String?,
        textToCommit: String,
        recordedProvider: String,
        recordedModel: String,
        truncationWarning: Bool,
        audioClippedWarning: Bool,
        finalCloudError: CloudASRError?,
        finalPolishError: CloudASRError?
    ) {
        let totalLatencyMs = Int(Date().timeIntervalSince(self.recordingStartedAt) * 1_000)

        // When Whisper returned nothing usable, still save the audio entry in History so
        // the user can re-transcribe it with a different model/language or without VAD.
        if textToCommit.isEmpty {
            if let savedAudioFileName {
                let failStatus: DictationEntryStatus = (finalCloudError == nil || finalCloudError == .emptySpeech) ? .emptyResult : .failed
                self.history.append(DictationHistoryEntry(
                    id: entryID,
                    timestamp: Date(),
                    provider: recordedProvider,
                    model: recordedModel,
                    latencyMs: totalLatencyMs,
                    text: "",
                    audioFileName: savedAudioFileName,
                    durationMs: recordingDurationMs,
                    status: failStatus
                ))
            }
            self.statusBar.setStatus(.failed)
            if let ce = finalCloudError, ce.showsDedicatedMessage {
                self.indicator.setStatus(.failed, message: ce.userMessage)
            } else if self.settings.cloudModel == .localWhisperTurbo {
                let msg = savedAudioFileName != nil
                    ? "Ничего не распознано — можно перегенерировать"
                    : Self.emptyRecognitionStatus
                self.indicator.setStatus(.failed, message: msg)
            } else {
                self.indicator.setStatus(.failed)
            }
            self.cancelGate.finalizeFinished(gen: gen)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                guard let self, self.sessionGeneration == gen else { return }
                self.indicator.hide()
                self.statusBar.setStatus(.idle)
            }
            return
        }

        // Fail-closed insertion gate:
        // - In multitasking mode without a live draft, tolerate benign window-title/geometry
        //   drift inside the SAME captured PID + whitelisted editable role.
        // - In strict mode or with a live draft, require exact semantic identity match.
        let focusAllowed: Bool
        if !self.settings.stopOnFocusLoss && !self.hasLiveTyped {
            focusAllowed = (self.focusTargetGate.canInsertInMultitasking(generation: gen) == nil)
        } else {
            focusAllowed = (self.focusTargetGate.canMutate(generation: gen) == nil)
        }

        switch Self.insertionDecision(focusAllowed: focusAllowed) {
        case .insertAndRecord:
            break
        case .focusRejectedNoHistory:
            // Never inject into a foreign/unverified target (fail-closed preserved),
            // but NEVER throw away the user's finished transcript or audio: save to
            // History and copy to clipboard (unless Secure Event Input is active).
            let secureActive = self.focusTargetGate.isSecureInputActive
            if !secureActive {
                self.injector.cancelPendingRestore()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(textToCommit, forType: .string)
            }
            self.history.append(DictationHistoryEntry(
                id: entryID,
                timestamp: Date(),
                provider: recordedProvider,
                model: recordedModel,
                latencyMs: totalLatencyMs,
                text: textToCommit,
                audioFileName: savedAudioFileName,
                durationMs: recordingDurationMs,
                status: .copiedNotInserted
            ))
            AppLogger.shared.log("📋 stopDictation: target focus unverifiable — skipped auto-paste, saved to History\(secureActive ? " (secure input: clipboard skipped)" : " + copied to clipboard") \(AppLogger.redactedPreview(textToCommit))")
            self.statusBar.setStatus(secureActive ? .failed : .inserting)
            let capsuleMsg = secureActive
                ? "Защищённое поле — сохранено в Истории"
                : "Скопировано (⌘V) • сохранено в Истории"
            self.indicator.setStatus(secureActive ? .failed : .inserting, message: capsuleMsg)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
                guard let self, self.sessionGeneration == gen else { return }
                self.indicator.hide()
                self.statusBar.setStatus(.idle)
            }
            self.cancelGate.finalizeFinished(gen: gen)
            return
        }

        AppLogger.shared.log("⌨️ INJECTING FINAL TEXT \(AppLogger.redactedPreview(textToCommit)) (provider: \(recordedProvider), model: \(recordedModel), totalLatency: \(totalLatencyMs)ms)")

        self.statusBar.setStatus(.inserting)
        self.indicator.setStatus(.inserting)

        if self.hasLiveTyped && !self.lastLiveText.isEmpty {
            switch self.focusTargetGate.verifiedOwnedRange(generation: gen, ownedText: self.lastLiveText) {
            case .success(let ownedRange):
                self.applyPolishedText(textToCommit, ownedRange: ownedRange)
                self.history.append(DictationHistoryEntry(
                    id: entryID,
                    timestamp: Date(),
                    provider: recordedProvider,
                    model: recordedModel,
                    latencyMs: totalLatencyMs,
                    text: textToCommit,
                    audioFileName: savedAudioFileName,
                    durationMs: recordingDurationMs,
                    status: .inserted
                ))
            case .failure(let denial):
                if denial == .selectionUnavailable && self.focusTargetGate.canMutate(generation: gen) == nil {
                    AppLogger.shared.log("ℹ️ final replace: editor without AX selection — applying draft replacement directly")
                    self.applyPolishedText(textToCommit, ownedRange: NSRange(location: 0, length: (self.lastLiveText as NSString).length))
                    self.history.append(DictationHistoryEntry(
                        id: entryID,
                        timestamp: Date(),
                        provider: recordedProvider,
                        model: recordedModel,
                        latencyMs: totalLatencyMs,
                        text: textToCommit,
                        audioFileName: savedAudioFileName,
                        durationMs: recordingDurationMs,
                        status: .inserted
                    ))
                } else {
                    AppLogger.shared.log("⏹ final replace: owned-range not verifiable (\(denial.rawValue)) — draft preserved, saving final text to clipboard & History")
                    if !self.focusTargetGate.isSecureInputActive {
                        self.injector.cancelPendingRestore()
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(textToCommit, forType: .string)
                    }
                    self.history.append(DictationHistoryEntry(
                        id: entryID,
                        timestamp: Date(),
                        provider: recordedProvider,
                        model: recordedModel,
                        latencyMs: totalLatencyMs,
                        text: textToCommit,
                        audioFileName: savedAudioFileName,
                        durationMs: recordingDurationMs,
                        status: .copiedNotInserted
                    ))
                    self.statusBar.setStatus(.failed)
                    self.indicator.setStatus(.failed, message: "Скопировано (⌘V) • черновик не тронут")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
                        guard let self, self.sessionGeneration == gen else { return }
                        self.indicator.hide()
                        self.statusBar.setStatus(.idle)
                    }
                    self.cancelGate.finalizeFinished(gen: gen)
                    return
                }
            }
        } else {
            self.injector.insert(textToCommit)
            self.history.append(DictationHistoryEntry(
                id: entryID,
                timestamp: Date(),
                provider: recordedProvider,
                model: recordedModel,
                latencyMs: totalLatencyMs,
                text: textToCommit,
                audioFileName: savedAudioFileName,
                durationMs: recordingDurationMs,
                status: .inserted
            ))
        }

        self.cancelGate.finalizeFinished(gen: gen)

        let polishSurfaced = finalPolishError?.showsDedicatedMessage ?? false
        let unpolishedStatus = Self.polishNeedsUnpolishedStatus(finalPolishError)
        let budgetSurfaced = truncationWarning || audioClippedWarning
        if truncationWarning {
            self.statusBar.setStatus(.failed)
            self.indicator.setStatus(.failed, message: "Запись остановлена на лимите — вставлен полный текст")
        } else if audioClippedWarning {
            self.statusBar.setStatus(.failed)
            self.indicator.setStatus(.failed, message: "Запись обрезана на 10 мин — распознана доступная часть")
        } else if polishSurfaced, let pe = finalPolishError {
            self.statusBar.setStatus(.failed)
            self.indicator.setStatus(.failed, message: pe.userMessage)
        } else if unpolishedStatus {
            self.indicator.setStatus(.inserting, message: Self.unpolishedInsertStatus)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + ((polishSurfaced || budgetSurfaced || unpolishedStatus) ? 1.2 : 0.35)) { [weak self] in
            guard let self, self.sessionGeneration == gen else { return }
            self.indicator.hide()
            self.statusBar.setStatus(.idle)
        }
    }
}
