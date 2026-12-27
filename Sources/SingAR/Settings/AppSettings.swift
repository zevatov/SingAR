import Foundation
import CoreGraphics
import Combine

/// Human-readable menu/segment title for an enum shown in the menu or settings.
protocol MenuTitled {
    var title: String { get }
}

/// All user-tunable options. Values persist in UserDefaults and drive subsystems.
enum DictationMode: String, CaseIterable, MenuTitled {
    case hold
    case toggle
    var title: String { self == .hold ? "Hold-to-talk (удержание)" : "Toggle (нажал-сказал-нажал)" }
}

/// Which key triggers dictation.
enum HotkeyChoice: String, CaseIterable, MenuTitled {
    case rightOption
    case fnOrGlobe
    var title: String {
        switch self {
        case .rightOption: return "Правый ⌥ Option (рекоменд.)"
        case .fnOrGlobe:  return "Fn / Globe (требует отключить Apple-диктовку)"
        }
    }
    /// CGKeyCode for this trigger.
    var keyCode: CGKeyCode {
        switch self {
        case .rightOption: return 61  // Right Option
        case .fnOrGlobe:  return 63   // Fn / Globe
        }
    }
}

/// Cloud speech recognition backend.
/// Google Gemini 3.5 Transcribe is the flagship model with 2.6% WER and native code/punctuation awareness.
enum CloudModel: String, CaseIterable, MenuTitled {
    case localWhisperTurbo  = "local/whisper-turbo"              // Offline, 0 keys, Metal GPU
    case gemini35Transcribe = "google/gemini-3.5-transcribe"      // Google Free Tier, 2.6% WER
    case gpt4oTranscribe    = "openai/gpt-4o-transcribe"         // OpenRouter / OpenAI
    case groqWhisper        = "groq/whisper-large-v3"            // Ultra-speed ~300ms
    case localOnly          = "local/apple-speech"               // Offline on-device Apple Speech

    var isTemporarilyDisabled: Bool {
        self != .localWhisperTurbo
    }

    static let temporaryDisableReason = "Отключено из-за нестабильности"

    var title: String {
        switch self {
        case .localWhisperTurbo:  return "Локальный Whisper Turbo (Metal, 0 ключей, офлайн)"
        case .gemini35Transcribe: return "Google Gemini 3.5 Transcribe (Бесплатно / Быстро)"
        case .gpt4oTranscribe:    return "GPT-4o Transcribe (OpenRouter)"
        case .groqWhisper:        return "Groq Whisper Large v3 (Ультра-скорость ~300мс)"
        case .localOnly:          return "Только Apple Speech (без сети)"
        }
    }
}

enum ASRLanguage: String, CaseIterable, MenuTitled {
    case auto
    case ru
    case en

    var title: String {
        switch self {
        case .auto: return "Авто (RU / EN)"
        case .ru:   return "Русский (RU)"
        case .en:   return "English (EN)"
        }
    }
}

enum LiveDraftDisplayMode: String, CaseIterable, MenuTitled {
    case hudOnly        // Режим без мусора: черновик в HUD, редактор чист, чистовик за 1 мс
    case inlineTyping   // Классический: посимвольный ввод в текстовое поле

    var title: String {
        switch self {
        case .hudOnly: return "Чистый ввод в HUD (рекоменд. — 0 задержек)"
        case .inlineTyping: return "Посимвольный ввод в текстовое поле"
        }
    }
}

/// Available local Whisper models for offline transcription and translation.
enum WhisperModelFlavor: String, CaseIterable, MenuTitled, Identifiable {
    case turbo      = "large-v3-turbo"
    case largeV3Q5  = "large-v3-q5_0"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .turbo:     return "Whisper Turbo Q5 (547 МБ)"
        case .largeV3Q5: return "Whisper Large v3 Q5 (1.1 ГБ)"
        }
    }

    var fileName: String {
        switch self {
        case .turbo:     return "ggml-large-v3-turbo-q5_0.bin"
        case .largeV3Q5: return "ggml-large-v3-q5_0.bin"
        }
    }

    var downloadURL: URL {
        switch self {
        case .turbo:
            return URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin")!
        case .largeV3Q5:
            return URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-q5_0.bin")!
        }
    }

    var expectedSHA256: String? {
        switch self {
        case .turbo:     return "394221709cd5ad1f40c46e6031ca61bce88931e6e088c188294c6d5a55ffa7e2"
        case .largeV3Q5: return "d75795ecff3f83b5faa89d1900604ad8c780abd5739fae406de19f23ecd98ad1"
        }
    }

    var subtitle: String {
        switch self {
        case .turbo:     return "Ультра-скорость (~1.0 с). Только транскрипция"
        case .largeV3Q5: return "AI-промптинг и перевод (~2.5 с). Высшая точность"
        }
    }

    var supportsTranslation: Bool {
        switch self {
        case .turbo:     return false
        case .largeV3Q5: return true
        }
    }

    var badgeText: String {
        switch self {
        case .turbo:     return "Быстрая"
        case .largeV3Q5: return "Перевод"
        }
    }

    var sizeFormatted: String {
        switch self {
        case .turbo:     return "547 МБ"
        case .largeV3Q5: return "1.1 ГБ"
        }
    }
}

/// Token optimization & prompt engineering modes.
enum AIPromptMode: String, CaseIterable, MenuTitled {
    case off            = "off"
    case thinkEnReplyRu = "think_en_reply_ru"
    case fullEn         = "full_en"

    var title: String {
        switch self {
        case .off:            return "Выключен (обычная диктовка)"
        case .thinkEnReplyRu: return "Рассуждения EN → Ответ RU (рекоменд.)"
        case .fullEn:         return "Всё на английском (Full EN)"
        }
    }

    var shortTitle: String {
        switch self {
        case .off:            return "Выкл"
        case .thinkEnReplyRu: return "EN → RU"
        case .fullEn:         return "Full EN"
        }
    }
}

final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private let defaults = UserDefaults.standard

    private enum Key {
        static let enabled         = "enabled"
        static let mode            = "mode"
        static let hotkey          = "hotkey"
        static let autoPunctuation = "autoPunctuation"
        static let voiceCommands   = "voiceCommands"
        static let livePartials    = "livePartials"
        static let liveDraftMode   = "liveDraftMode"
        static let playSoundEffects = "playSoundEffects"
        static let pauseMedia      = "pauseMedia"
        static let cloudCleanup    = "cloudCleanup"
        static let cloudModel      = "cloudModel"
        static let language        = "language"
        static let launchAtLogin   = "launchAtLogin"
        static let stopOnFocusLoss = "stopOnFocusLoss"
        static let hasCompletedOnboarding = "hasCompletedOnboarding"
        static let whisperModelFlavor = "whisperModelFlavor"
        static let aiPromptMode       = "aiPromptMode"
        static let customGlossary     = "customGlossary"
    }

    // MARK: Bool toggles

    @Published var enabled: Bool {
        didSet { defaults.set(enabled, forKey: Key.enabled) }
    }
    @Published var autoPunctuation: Bool {
        didSet { defaults.set(autoPunctuation, forKey: Key.autoPunctuation) }
    }
    @Published var voiceCommands: Bool {
        didSet { defaults.set(voiceCommands, forKey: Key.voiceCommands) }
    }
    @Published var livePartials: Bool {
        didSet { defaults.set(livePartials, forKey: Key.livePartials) }
    }
    @Published var playSoundEffects: Bool {
        didSet { defaults.set(playSoundEffects, forKey: Key.playSoundEffects) }
    }
    @Published var pauseMedia: Bool {
        didSet { defaults.set(pauseMedia, forKey: Key.pauseMedia) }
    }
    @Published var launchAtLogin: Bool {
        didSet { defaults.set(launchAtLogin, forKey: Key.launchAtLogin) }
    }
    @Published var stopOnFocusLoss: Bool {
        didSet { defaults.set(stopOnFocusLoss, forKey: Key.stopOnFocusLoss) }
    }
    @Published var cloudCleanup: Bool {
        didSet { defaults.set(cloudCleanup, forKey: Key.cloudCleanup) }
    }
    @Published var hasCompletedOnboarding: Bool {
        didSet { defaults.set(hasCompletedOnboarding, forKey: Key.hasCompletedOnboarding) }
    }

    // MARK: Enum options

    @Published var mode: DictationMode {
        didSet { defaults.set(mode.rawValue, forKey: Key.mode) }
    }
    @Published var hotkey: HotkeyChoice {
        didSet { defaults.set(hotkey.rawValue, forKey: Key.hotkey) }
    }
    @Published var cloudModel: CloudModel {
        didSet {
            if cloudModel.isTemporarilyDisabled {
                cloudModel = .localWhisperTurbo
                return
            }
            defaults.set(cloudModel.rawValue, forKey: Key.cloudModel)
        }
    }
    @Published var language: ASRLanguage {
        didSet { defaults.set(language.rawValue, forKey: Key.language) }
    }
    @Published var liveDraftMode: LiveDraftDisplayMode {
        didSet { defaults.set(liveDraftMode.rawValue, forKey: Key.liveDraftMode) }
    }
    @Published var whisperModelFlavor: WhisperModelFlavor {
        didSet { defaults.set(whisperModelFlavor.rawValue, forKey: Key.whisperModelFlavor) }
    }
    @Published var aiPromptMode: AIPromptMode {
        didSet { defaults.set(aiPromptMode.rawValue, forKey: Key.aiPromptMode) }
    }
    @Published var customGlossary: String {
        didSet { defaults.set(customGlossary, forKey: Key.customGlossary) }
    }

    var parsedGlossaryTerms: [String] {
        Self.parseGlossaryTerms(from: customGlossary)
    }

    static func parseGlossaryTerms(from raw: String, limit: Int = 50) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        let separators = CharacterSet(charactersIn: ",;\n\r")
        for piece in raw.components(separatedBy: separators) {
            let trimmed = piece.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2 else { continue }
            let key = trimmed.lowercased()
            guard !seen.contains(key) else { continue }
            seen.insert(key)
            result.append(trimmed)
            if result.count >= limit { break }
        }
        return result
    }

    static func defaultValuesDictionary() -> [String: Any] {
        [
            Key.enabled:         true,
            Key.mode:            DictationMode.toggle.rawValue,
            Key.hotkey:          HotkeyChoice.rightOption.rawValue,
            Key.autoPunctuation: true,
            Key.voiceCommands:   false,
            Key.livePartials:    false,
            Key.liveDraftMode:   LiveDraftDisplayMode.hudOnly.rawValue,
            Key.playSoundEffects: true,
            Key.pauseMedia:      true,
            Key.cloudCleanup:    false,
            Key.cloudModel:      CloudModel.localWhisperTurbo.rawValue,
            Key.language:        ASRLanguage.auto.rawValue,
            Key.launchAtLogin:   true,
            Key.stopOnFocusLoss: false,
            Key.hasCompletedOnboarding: false,
            Key.whisperModelFlavor: WhisperModelFlavor.turbo.rawValue,
            Key.aiPromptMode:       AIPromptMode.off.rawValue,
            Key.customGlossary:     "",
        ]
    }

    private init() {
        defaults.register(defaults: Self.defaultValuesDictionary())

        self.enabled = defaults.bool(forKey: Key.enabled)
        self.autoPunctuation = defaults.bool(forKey: Key.autoPunctuation)
        self.voiceCommands = defaults.bool(forKey: Key.voiceCommands)
        self.livePartials = defaults.bool(forKey: Key.livePartials)
        self.playSoundEffects = defaults.object(forKey: Key.playSoundEffects) as? Bool ?? true
        self.pauseMedia = defaults.bool(forKey: Key.pauseMedia)
        self.launchAtLogin = defaults.object(forKey: Key.launchAtLogin) as? Bool ?? true
        self.stopOnFocusLoss = defaults.object(forKey: Key.stopOnFocusLoss) as? Bool ?? false
        self.cloudCleanup = defaults.object(forKey: Key.cloudCleanup) as? Bool ?? false
        self.hasCompletedOnboarding = defaults.bool(forKey: Key.hasCompletedOnboarding)

        self.mode = DictationMode(rawValue: defaults.string(forKey: Key.mode) ?? "") ?? .toggle
        self.hotkey = HotkeyChoice(rawValue: defaults.string(forKey: Key.hotkey) ?? "") ?? .rightOption
        let loadedModel = CloudModel(rawValue: defaults.string(forKey: Key.cloudModel) ?? "") ?? .localWhisperTurbo
        if loadedModel.isTemporarilyDisabled {
            self.cloudModel = .localWhisperTurbo
            defaults.set(CloudModel.localWhisperTurbo.rawValue, forKey: Key.cloudModel)
        } else {
            self.cloudModel = loadedModel
        }
        self.language = ASRLanguage(rawValue: defaults.string(forKey: Key.language) ?? "") ?? .auto
        self.liveDraftMode = LiveDraftDisplayMode(rawValue: defaults.string(forKey: Key.liveDraftMode) ?? "") ?? .hudOnly
        self.whisperModelFlavor = WhisperModelFlavor(rawValue: defaults.string(forKey: Key.whisperModelFlavor) ?? "") ?? .turbo
        self.aiPromptMode = AIPromptMode(rawValue: defaults.string(forKey: Key.aiPromptMode) ?? "") ?? .off
        self.customGlossary = defaults.string(forKey: Key.customGlossary) ?? ""
    }

}
