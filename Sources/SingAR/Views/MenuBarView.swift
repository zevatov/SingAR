import SwiftUI
import AppKit

struct MenuBarView: View {
    var onClosePopover: (() -> Void)? = nil
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var history = DictationHistory.shared
    @ObservedObject private var retranscriber = RetranscriptionService.shared
    @State private var isHistoryExpanded = false
    @State private var copiedID: String?
    @State private var allPermissionsGranted = PermissionChecker.shared.allGranted

    // Status Dot Color & Text
    private var statusDotColor: Color {
        if !settings.enabled {
            return Color.red // Paused / Disabled
        } else if !allPermissionsGranted {
            return Color.brandAmber // Missing permissions
        } else {
            return Color.brandGreen // Active & Ready
        }
    }

    private var statusSubtitle: String {
        if !settings.enabled {
            return "На паузе"
        } else if !allPermissionsGranted {
            return "Требуются разрешения"
        } else {
            return "Готов к диктовке"
        }
    }

    var body: some View {
        VStack(spacing: 11) {
            // Header: Status glyph + App name + Play/Pause & Power buttons
            HStack(spacing: 10) {
                ZStack(alignment: .bottomTrailing) {
                    ZStack {
                        Circle()
                            .fill(settings.enabled ? Color.brandAccent.opacity(0.15) : Color.secondary.opacity(0.1))
                            .frame(width: 32, height: 32)
                        Image(systemName: settings.enabled ? "waveform.badge.mic" : "mic.slash")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundColor(settings.enabled ? Color.brandAccent : Color.secondary)
                    }

                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 9, height: 9)
                        .overlay(
                            Circle()
                                .stroke(Color(red: 0.12, green: 0.12, blue: 0.15), lineWidth: 1.5)
                        )
                        .offset(x: 1, y: 1)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text("SingAR")
                            .font(.system(size: 14, weight: .bold))
                        Text("v\(AppVersion.current)")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    Text(statusSubtitle)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }

                Spacer()

                HStack(spacing: 6) {
                    Button {
                        settings.playSoundEffects.toggle()
                    } label: {
                        Image(systemName: settings.playSoundEffects ? "speaker.wave.2.fill" : "speaker.slash.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(settings.playSoundEffects ? Color.brandAccent : Color.secondary)
                            .frame(width: 26, height: 26)
                            .background(Color.brandCard)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(settings.playSoundEffects ? "Звуковые сигналы включены (клик чтобы отключить)" : "Звуковые сигналы отключены (клик чтобы включить)")

                    Button {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            settings.enabled.toggle()
                        }
                    } label: {
                        Image(systemName: settings.enabled ? "pause.fill" : "play.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(settings.enabled ? Color.secondary : Color.brandGreen)
                            .frame(width: 26, height: 26)
                            .background(settings.enabled ? Color.brandCard : Color.brandGreen.opacity(0.15))
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help(settings.enabled ? "Поставить на паузу (не реагировать на хоткей)" : "Возобновить работу")

                    Button {
                        NSApp.terminate(nil)
                    } label: {
                        Image(systemName: "power")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(Color.secondary)
                            .frame(width: 26, height: 26)
                            .background(Color.brandCard)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .help("Завершить SingAR")
                }
            }

            Divider()

            // Interactive Hotkey & Mode Configuration
            VStack(spacing: 8) {
                HStack {
                    Label("Хоткей", systemImage: "keyboard")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Spacer()
                    Menu {
                        Button("Правый ⌥ Option (рекоменд.)") { settings.hotkey = .rightOption }
                        Button("Fn / Globe") { settings.hotkey = .fnOrGlobe }
                    } label: {
                        Text(settings.hotkey == .rightOption ? "Правый ⌥ Option" : "Fn / Globe")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06))
                            .cornerRadius(5)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

                HStack {
                    Label("Режим", systemImage: "hand.tap")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Spacer()
                    Menu {
                        Button("Hold (удержание)") { settings.mode = .hold }
                        Button("Toggle (нажал-сказал)") { settings.mode = .toggle }
                    } label: {
                        Text(settings.mode == .toggle ? "Toggle (нажал-сказал)" : "Hold (удержание)")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06))
                            .cornerRadius(5)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

                Divider()

                HStack {
                    Label("Движок", systemImage: "cpu")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Spacer()
                    Menu {
                        ForEach(CloudModel.allCases, id: \.self) { m in
                            if m.isTemporarilyDisabled {
                                Button("\(m.title) — \(CloudModel.temporaryDisableReason)") {}
                                    .disabled(true)
                            } else {
                                Button(m.title) { settings.cloudModel = m }
                            }
                        }
                    } label: {
                        Text(shortEngineTitle(settings.cloudModel))
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(Color.primary.opacity(0.06))
                            .cornerRadius(5)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                }

                let aiPromptSupported = (settings.cloudModel == .gemini35Transcribe)
                    || (settings.cloudModel == .localWhisperTurbo && settings.whisperModelFlavor.supportsTranslation)
                HStack {
                    Label("AI-промпты", systemImage: "sparkles")
                        .font(.system(size: 12))
                        .foregroundColor(.secondary)
                    Spacer()
                    Menu {
                        ForEach(AIPromptMode.allCases, id: \.self) { mode in
                            Button(mode.title) { settings.aiPromptMode = mode }
                        }
                    } label: {
                        Text(aiPromptSupported ? settings.aiPromptMode.shortTitle : "Недоступно")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(aiPromptSupported && settings.aiPromptMode != .off ? Color.brandAccent.opacity(0.15) : Color.primary.opacity(0.06))
                            .foregroundColor(aiPromptSupported && settings.aiPromptMode != .off ? Color.brandAccent : .secondary)
                            .cornerRadius(5)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .disabled(!aiPromptSupported)
                }
            }
            .padding(10)
            .background(Color.brandCard)
            .cornerRadius(8)

            // Last Recording Quick Re-Transcribe Card
            if let latest = history.latestEntryWithAudio {
                lastRecordingCard(latest)
            }

            // Retranscription status banner
            if let banner = retranscriber.lastBannerMessage {
                HStack(spacing: 6) {
                    Image(systemName: retranscriber.lastBannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 10))
                    Text(banner)
                        .font(.system(size: 10, weight: .medium))
                        .lineLimit(2)
                }
                .foregroundColor(retranscriber.lastBannerIsError ? .red : Color.brandGreen)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background((retranscriber.lastBannerIsError ? Color.red : Color.brandGreen).opacity(0.12))
                .cornerRadius(6)
            }

            // Collapsible History View
            if isHistoryExpanded {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Недавние записи")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.secondary)
                        Spacer()
                        Text("Клик — копировать")
                            .font(.system(size: 9))
                            .foregroundColor(.secondary.opacity(0.7))

                        Button {
                            history.clear()
                        } label: {
                            Image(systemName: "trash")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Очистить историю")

                        Button {
                            DispatchQueue.main.async {
                                if let onClosePopover {
                                    onClosePopover()
                                } else {
                                    NSApp.sendAction(#selector(NSPopover.performClose(_:)), to: nil, from: nil)
                                }
                                WindowManager.shared.showHistory()
                            }
                        } label: {
                            Image(systemName: "macwindow")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Открыть историю в отдельном окне")
                    }

                    let entries = Array(history.items.reversed().prefix(8))
                    if entries.isEmpty {
                        Text("История пуста")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 12)
                    } else {
                        ScrollView {
                            VStack(spacing: 5) {
                                ForEach(entries) { item in
                                    recentHistoryRow(item)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                        .frame(minHeight: 90, maxHeight: 175)
                    }
                }
                .transition(.opacity)
            }

            Divider()

            // Footer action buttons
            HStack(spacing: 8) {
                Button {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        isHistoryExpanded.toggle()
                    }
                } label: {
                    Label(isHistoryExpanded ? "Скрыть" : "История", systemImage: "clock.arrow.circlepath")
                        .font(.system(size: 11, weight: .medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .padding(6)
                .background(Color.primary.opacity(isHistoryExpanded ? 0.08 : 0.04))
                .cornerRadius(6)

                Button {
                    DispatchQueue.main.async {
                        if let onClosePopover {
                            onClosePopover()
                        } else {
                            NSApp.sendAction(#selector(NSPopover.performClose(_:)), to: nil, from: nil)
                        }
                        WindowManager.shared.showSettings()
                    }
                } label: {
                    Label("Настройки (⌘,)", systemImage: "gearshape")
                        .font(.system(size: 11, weight: .medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.plain)
                .padding(6)
                .background(Color.primary.opacity(0.04))
                .cornerRadius(6)
            }
        }
        .padding(14)
        .frame(width: 310)
        .onAppear {
            history.reload()
            allPermissionsGranted = PermissionChecker.shared.allGranted
        }
    }

    // MARK: - Last Recording Card

    private func lastRecordingCard(_ entry: DictationHistoryEntry) -> some View {
        let isRunning = retranscriber.activeEntryID == entry.id
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "waveform")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(Color.brandAccent)
                Text("Последняя запись")
                    .font(.system(size: 11, weight: .semibold))
                if let dur = entry.durationMs, dur > 0 {
                    Text(formatDuration(dur))
                        .font(.system(size: 9, weight: .medium))
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(Color.primary.opacity(0.06))
                        .cornerRadius(3)
                }
                if entry.effectiveStatus != .inserted {
                    statusBadge(entry.effectiveStatus)
                }
                Spacer()
                if let count = entry.retranscribedCount, count > 0 {
                    Text("↻×\(count)")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(Color.brandAccent)
                }
            }

            if entry.text.isEmpty {
                Text("Аудио сохранено — нажмите «Перерасшифровать»")
                    .font(.system(size: 10))
                    .italic()
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            } else {
                Text(entry.text)
                    .font(.system(size: 11))
                    .foregroundColor(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
            }

            HStack(spacing: 6) {
                Button {
                    retranscriber.retranscribe(entryID: entry.id, preset: .standard, autoCopy: true)
                } label: {
                    HStack(spacing: 4) {
                        if isRunning {
                            ProgressView()
                                .controlSize(.mini)
                                .scaleEffect(0.75)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        Text(isRunning ? "Расшифровка…" : "Перерасшифровать")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 5)
                    .padding(.horizontal, 8)
                    .background(Color.brandAccent.opacity(0.16))
                    .foregroundColor(Color.brandAccent)
                    .cornerRadius(6)
                }
                .buttonStyle(.plain)
                .disabled(retranscriber.isBusy)

                Menu {
                    ForEach(RetranscribePreset.allCases) { preset in
                        let disabledAlt = (preset == .alternateModel && !retranscriber.canUseAlternateModel())
                        Button(preset.title(currentFlavor: settings.whisperModelFlavor)) {
                            retranscriber.retranscribe(entryID: entry.id, preset: preset, autoCopy: true)
                        }
                        .disabled(disabledAlt)
                    }
                } label: {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 26, height: 24)
                        .background(Color.primary.opacity(0.06))
                        .cornerRadius(6)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(retranscriber.isBusy)
                .help("Варианты перегенерации (модель / язык / без VAD)")

                if !entry.text.isEmpty {
                    Button {
                        copyToClipboard(entry.text, id: entry.id)
                    } label: {
                        Image(systemName: copiedID == entry.id ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(copiedID == entry.id ? Color.brandGreen : .secondary)
                            .frame(width: 26, height: 24)
                            .background(Color.primary.opacity(0.06))
                            .cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                    .help("Копировать текст")
                }
            }
        }
        .padding(9)
        .background(Color.brandCard)
        .cornerRadius(8)
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.brandAccent.opacity(0.22), lineWidth: 1)
        )
    }

    // MARK: - Recent History Row

    private func recentHistoryRow(_ item: DictationHistoryEntry) -> some View {
        let hasAudio = RecordingStore.shared.hasAudio(fileName: item.audioFileName)
        let isRunning = retranscriber.activeEntryID == item.id

        return HStack(alignment: .center, spacing: 6) {
            Button {
                if !item.text.isEmpty {
                    copyToClipboard(item.text, id: item.id)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Text(formatTime(item.timestamp))
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                        if let dur = item.durationMs, dur > 0 {
                            Text("· \(formatDuration(dur))")
                                .font(.system(size: 9))
                                .foregroundColor(.secondary.opacity(0.75))
                        }
                        if item.effectiveStatus != .inserted {
                            statusBadge(item.effectiveStatus)
                        }
                        Spacer()
                        if copiedID == item.id {
                            Text("Скопировано!")
                                .font(.system(size: 9, weight: .bold))
                                .foregroundColor(Color.brandGreen)
                        } else if item.latencyMs > 0 {
                            Text("\(item.latencyMs)мс")
                                .font(.system(size: 9))
                                .foregroundColor(.secondary.opacity(0.6))
                        }
                    }

                    if item.text.isEmpty {
                        Text("Нет текста — можно перерасшифровать")
                            .font(.system(size: 10))
                            .italic()
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    } else {
                        Text(item.text)
                            .font(.system(size: 11))
                            .foregroundColor(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)

            if hasAudio {
                Button {
                    retranscriber.retranscribe(entryID: item.id, preset: .standard, autoCopy: true)
                } label: {
                    if isRunning {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.7)
                            .frame(width: 22, height: 22)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(Color.brandAccent)
                            .frame(width: 22, height: 22)
                            .background(Color.brandAccent.opacity(0.12))
                            .cornerRadius(5)
                    }
                }
                .buttonStyle(.plain)
                .disabled(retranscriber.isBusy)
                .help("Перерасшифровать эту запись заново")
            }
        }
        .padding(6)
        .background(copiedID == item.id ? Color.brandGreen.opacity(0.12) : Color.brandCard)
        .cornerRadius(6)
    }

    private func statusBadge(_ status: DictationEntryStatus) -> some View {
        let color: Color = {
            switch status {
            case .inserted:          return Color.brandGreen
            case .copiedNotInserted: return Color.brandAmber
            case .emptyResult, .failed: return .red
            case .cancelled:         return .secondary
            }
        }()
        return Text(status.shortLabel)
            .font(.system(size: 8, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 4)
            .padding(.vertical, 1)
            .background(color.opacity(0.14))
            .cornerRadius(3)
    }

    private func copyToClipboard(_ text: String, id: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        withAnimation {
            copiedID = id
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedID == id {
                withAnimation {
                    copiedID = nil
                }
            }
        }
    }

    private func formatDuration(_ ms: Int) -> String {
        let totalSec = max(1, ms / 1_000)
        if totalSec < 60 {
            return "\(totalSec)с"
        }
        return "\(totalSec / 60)м \(totalSec % 60)с"
    }

    private func formatTime(_ date: Date) -> String {
        let diff = Date().timeIntervalSince(date)
        if diff < 60 {
            return "только что"
        } else if diff < 3600 {
            return "\(Int(diff / 60)) мин назад"
        } else if Calendar.current.isDateInToday(date) {
            let formatter = DateFormatter()
            formatter.timeStyle = .short
            return formatter.string(from: date)
        } else {
            let formatter = DateFormatter()
            formatter.dateStyle = .short
            formatter.timeStyle = .short
            return formatter.string(from: date)
        }
    }

    private func shortEngineTitle(_ model: CloudModel) -> String {
        switch model {
        case .localWhisperTurbo:  return "Whisper Turbo"
        case .gemini35Transcribe: return "Gemini 3.5"
        case .gpt4oTranscribe:    return "GPT-4o"
        case .groqWhisper:        return "Groq Whisper"
        case .localOnly:          return "Apple Speech"
        }
    }
}
