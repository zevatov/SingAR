import AppKit
import Foundation

/// Presets for re-transcribing a stored dictation recording with alternative
/// local Whisper parameters without mutating the user's global `AppSettings`.
enum RetranscribePreset: String, CaseIterable, Identifiable, Sendable {
    case standard
    case alternateModel
    case forceRussian
    case forceEnglish
    case deepNoVAD

    var id: String { rawValue }

    func title(currentFlavor: WhisperModelFlavor) -> String {
        switch self {
        case .standard:
            return "Заново (текущие настройки)"
        case .alternateModel:
            let alt: WhisperModelFlavor = (currentFlavor == .largeV3Q5) ? .turbo : .largeV3Q5
            return "Другая модель (\(alt == .turbo ? "Turbo Q5" : "Large v3 Q5"))"
        case .forceRussian:
            return "Принудительно Русский (RU, глубоко)"
        case .forceEnglish:
            return "Принудительно English (EN, глубоко)"
        case .deepNoVAD:
            return "Без VAD (глубокий проход)"
        }
    }
}

struct RetranscribeRunConfig: Equatable, Sendable {
    let flavor: WhisperModelFlavor
    let language: ASRLanguage
    let useVAD: Bool
    let beamSize: Int
    let bestOf: Int
    let noSpeechThreshold: Double
}

/// Coordinates on-demand re-transcription of saved dictation recordings from
/// the MenuBar dropdown or the History window.
@MainActor
final class RetranscriptionService: ObservableObject {

    static let shared = RetranscriptionService()

    @Published private(set) var activeEntryID: String?
    @Published private(set) var lastBannerMessage: String?
    @Published private(set) var lastBannerIsError: Bool = false

    var isBusy: Bool { activeEntryID != nil }

    private let cloud = CloudASR()
    private let commands = VoiceCommandParser()
    private var bannerClearWorkItem: DispatchWorkItem?

    private init() {}

    /// Pure unit-testable preset resolver. Never mutates `AppSettings`.
    nonisolated static func resolveConfig(
        preset: RetranscribePreset,
        currentFlavor: WhisperModelFlavor,
        currentLanguage: ASRLanguage,
        isAlternateModelInstalled: Bool
    ) -> RetranscribeRunConfig {
        switch preset {
        case .standard:
            return RetranscribeRunConfig(
                flavor: currentFlavor,
                language: currentLanguage,
                useVAD: true,
                beamSize: 3,
                bestOf: 3,
                noSpeechThreshold: 0.60
            )
        case .alternateModel:
            let alt: WhisperModelFlavor = (currentFlavor == .largeV3Q5) ? .turbo : .largeV3Q5
            let chosen = isAlternateModelInstalled ? alt : currentFlavor
            return RetranscribeRunConfig(
                flavor: chosen,
                language: currentLanguage,
                useVAD: true,
                beamSize: 3,
                bestOf: 3,
                noSpeechThreshold: 0.60
            )
        case .forceRussian:
            return RetranscribeRunConfig(
                flavor: currentFlavor,
                language: .ru,
                useVAD: true,
                beamSize: 5,
                bestOf: 5,
                noSpeechThreshold: 0.55
            )
        case .forceEnglish:
            return RetranscribeRunConfig(
                flavor: currentFlavor,
                language: .en,
                useVAD: true,
                beamSize: 5,
                bestOf: 5,
                noSpeechThreshold: 0.55
            )
        case .deepNoVAD:
            return RetranscribeRunConfig(
                flavor: currentFlavor,
                language: currentLanguage,
                useVAD: false,
                beamSize: 5,
                bestOf: 5,
                noSpeechThreshold: 0.40
            )
        }
    }

    func canUseAlternateModel(currentFlavor: WhisperModelFlavor = AppSettings.shared.whisperModelFlavor) -> Bool {
        let alt: WhisperModelFlavor = (currentFlavor == .largeV3Q5) ? .turbo : .largeV3Q5
        return ModelDownloadManager.shared.isFlavorInstalled(alt)
    }

    func retranscribeLatest(preset: RetranscribePreset = .standard, autoCopy: Bool = true) {
        guard let latest = DictationHistory.shared.latestEntryWithAudio else {
            showBanner("Нет сохранённого аудио для перегенерации", isError: true)
            return
        }
        retranscribe(entryID: latest.id, preset: preset, autoCopy: autoCopy)
    }

    func retranscribe(entryID: String, preset: RetranscribePreset = .standard, autoCopy: Bool = true) {
        guard !isBusy else { return }
        guard let entry = DictationHistory.shared.entry(withID: entryID),
              let audioFileName = entry.audioFileName else {
            showBanner("Аудиофайл записи не найден", isError: true)
            return
        }

        let settings = AppSettings.shared
        let currentFlavor = settings.whisperModelFlavor
        let currentLanguage = settings.language
        let aiPromptMode = settings.aiPromptMode
        let cloudCleanup = settings.cloudCleanup
        let voiceCommandsEnabled = settings.voiceCommands
        let altInstalled = canUseAlternateModel(currentFlavor: currentFlavor)
        let config = Self.resolveConfig(
            preset: preset,
            currentFlavor: currentFlavor,
            currentLanguage: currentLanguage,
            isAlternateModelInstalled: altInstalled
        )

        activeEntryID = entryID
        lastBannerMessage = nil
        lastBannerIsError = false

        let cloud = self.cloud
        let commands = self.commands
        let startedAt = Date()

        AppLogger.shared.logPipeline(
            stage: "retranscribe",
            action: "started",
            reason: "preset=\(preset.rawValue) flavor=\(config.flavor.rawValue) lang=\(config.language.rawValue) vad=\(config.useVAD) bs=\(config.beamSize)"
        )

        Task { [weak self] in
            let wavData: Data? = await Task.detached(priority: .userInitiated) {
                RecordingStore.shared.loadWAV(fileName: audioFileName)
            }.value

            guard let wavData, !wavData.isEmpty else {
                await MainActor.run { [weak self] in
                    self?.activeEntryID = nil
                    self?.showBanner("Не удалось прочитать аудиофайл", isError: true)
                }
                AppLogger.shared.logPipeline(
                    stage: "retranscribe",
                    code: "audio_unreadable",
                    action: "failed",
                    reason: "load_wav_nil"
                )
                return
            }

            let asrOutcome = await cloud.transcribeLocalWhisper(
                audio: wavData,
                flavor: config.flavor,
                language: config.language,
                aiPromptMode: aiPromptMode,
                useVAD: config.useVAD,
                beamSize: config.beamSize,
                bestOf: config.bestOf,
                noSpeechThreshold: config.noSpeechThreshold,
                maxContext: 0
            )

            switch asrOutcome {
            case .success(let transcribed):
                var finalText = transcribed
                var provider = CloudModel.localWhisperTurbo.rawValue
                if cloudCleanup {
                    if case .success(let polished) = await cloud.polishResult(text: transcribed),
                       !polished.isEmpty {
                        finalText = polished
                        provider += "+polish"
                    }
                }
                if voiceCommandsEnabled {
                    finalText = commands.process(finalText)
                }
                if !finalText.isEmpty,
                   DictationController.shouldAppendThinkEnReplyRuDirective(
                       aiPromptMode: aiPromptMode,
                       cloudModel: .localWhisperTurbo,
                       whisperFlavor: config.flavor
                   ) {
                    finalText = "\(finalText)\n\n[Think in English, reply in Russian]"
                }

                let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1_000)
                let recordedModel = DictationController.recordedModelName(
                    cloudModel: .localWhisperTurbo,
                    whisperFlavor: config.flavor
                )
                let newStatus: DictationEntryStatus = entry.effectiveStatus == .inserted ? .inserted : .copiedNotInserted

                await MainActor.run { [weak self] in
                    guard let self else { return }
                    _ = DictationHistory.shared.update(
                        id: entryID,
                        text: finalText,
                        provider: provider,
                        model: recordedModel,
                        latencyMs: elapsedMs,
                        status: newStatus,
                        incrementRetranscribed: true
                    )
                    if autoCopy && !finalText.isEmpty {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(finalText, forType: .string)
                    }
                    self.activeEntryID = nil
                    let msg = autoCopy ? "Перерасшифровано и скопировано (⌘V)" : "Перерасшифровано"
                    self.showBanner(msg, isError: false)
                    AppLogger.shared.log("✅ retranscribe: ok (\(elapsedMs)ms, preset=\(preset.rawValue), text=\(AppLogger.redactedPreview(finalText)))")
                }

            case .failure(let err):
                let elapsedMs = Int(Date().timeIntervalSince(startedAt) * 1_000)
                AppLogger.shared.logPipeline(
                    stage: "retranscribe",
                    code: err.logCode,
                    action: "failed",
                    reason: "\(err.logReason) elapsed_ms=\(elapsedMs)"
                )
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.activeEntryID = nil
                    let userMsg = (err == .emptySpeech)
                        ? "Ничего не распознано — попробуйте «Без VAD»"
                        : err.userMessage
                    self.showBanner(userMsg, isError: true)
                }
            }
        }
    }

    private func showBanner(_ message: String, isError: Bool) {
        bannerClearWorkItem?.cancel()
        lastBannerMessage = message
        lastBannerIsError = isError
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.lastBannerMessage = nil
            }
        }
        bannerClearWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.5, execute: work)
    }
}
