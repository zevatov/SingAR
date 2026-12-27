import AppKit
import AVFoundation
import SwiftUI

/// Lightweight audio preview player for listening back to saved dictation recordings
/// inside the History window (supports both uncompressed `.wav` and compressed `.m4a`).
@MainActor
final class AudioPreviewPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published private(set) var playingEntryID: String?
    private var player: AVAudioPlayer?

    func toggle(entryID: String, fileName: String?) {
        if playingEntryID == entryID {
            stop()
            return
        }
        stop()
        guard let url = RecordingStore.shared.fileURL(for: fileName) else { return }
        do {
            let avPlayer = try AVAudioPlayer(contentsOf: url)
            avPlayer.delegate = self
            avPlayer.prepareToPlay()
            if avPlayer.play() {
                player = avPlayer
                playingEntryID = entryID
            }
        } catch {
            AppLogger.shared.logPipeline(
                stage: "history_audio",
                code: "playback_failed",
                action: "ignore",
                reason: AppLogger.sanitizedError(error)
            )
        }
    }

    func stop() {
        player?.stop()
        player = nil
        playingEntryID = nil
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            self?.stop()
        }
    }
}

/// Native macOS window displaying up to 50 recent dictation history entries
/// with search, inline playback, copy, and Whisper re-transcription controls.
final class HistoryWindow: NSWindowController {

    private let previewPlayer = AudioPreviewPlayer()

    convenience init() {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 700, height: 500),
            styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false
        )
        window.title = "История диктовки"
        window.minSize = NSSize(width: 560, height: 380)
        window.isReleasedWhenClosed = false
        window.center()
        self.init(window: window)

        setupUI()
    }

    private func setupUI() {
        guard let window = window, let contentView = window.contentView else { return }

        let rootView = HistoryWindowView(
            previewPlayer: previewPlayer,
            onClose: { [weak self] in self?.closeWindow() }
        )
        let hostingView = NSHostingView(rootView: rootView)
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(hostingView)

        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: contentView.topAnchor),
            hostingView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            hostingView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor)
        ])

        window.setAccessibilityLabel("Окно истории диктовки")
    }

    func show() {
        DictationHistory.shared.reload()
        showWindow(nil)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func closeWindow() {
        Task { @MainActor [previewPlayer] in
            previewPlayer.stop()
        }
        window?.performClose(nil)
    }
}

// MARK: - SwiftUI History Content View

private struct HistoryWindowView: View {
    @ObservedObject private var history = DictationHistory.shared
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var retranscriber = RetranscriptionService.shared
    @ObservedObject var previewPlayer: AudioPreviewPlayer

    let onClose: () -> Void

    @State private var searchText = ""
    @State private var copiedID: String?
    @State private var expandedIDs: Set<String> = []
    @State private var storageSummaryText = RecordingStore.shared.formattedStorageSummary()

    private static let dateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateStyle = .short
        df.timeStyle = .medium
        return df
    }()

    private var filteredEntries: [DictationHistoryEntry] {
        let reversed = Array(history.items.reversed())
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return reversed }
        return reversed.filter { entry in
            entry.text.localizedCaseInsensitiveContains(query)
                || entry.model.localizedCaseInsensitiveContains(query)
                || entry.effectiveStatus.shortLabel.localizedCaseInsensitiveContains(query)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top bar: Title + Search
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("История диктовки")
                        .font(.system(size: 15, weight: .bold))
                    Text("Последние \(history.items.count) из \(DictationHistory.limit) • аудио: \(storageSummaryText)")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }

                Spacer()

                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    TextField("Поиск по тексту…", text: $searchText)
                        .textFieldStyle(.plain)
                        .font(.system(size: 12))
                        .frame(width: 190)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.primary.opacity(0.06))
                .cornerRadius(7)
            }
            .padding(.horizontal, 16)
            .padding(.top, 14)
            .padding(.bottom, 10)

            if let banner = retranscriber.lastBannerMessage {
                HStack(spacing: 6) {
                    Image(systemName: retranscriber.lastBannerIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 11))
                    Text(banner)
                        .font(.system(size: 11, weight: .medium))
                    Spacer()
                }
                .foregroundColor(retranscriber.lastBannerIsError ? .red : Color.brandGreen)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background((retranscriber.lastBannerIsError ? Color.red : Color.brandGreen).opacity(0.12))
                .cornerRadius(6)
                .padding(.horizontal, 16)
                .padding(.bottom, 8)
            }

            Divider()

            // Entries list
            if filteredEntries.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "waveform.slash")
                        .font(.system(size: 28))
                        .foregroundColor(.secondary.opacity(0.5))
                    Text(searchText.isEmpty ? "История пока пуста" : "Ничего не найдено")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(filteredEntries) { entry in
                            entryCard(entry)
                        }
                    }
                    .padding(16)
                }
            }

            Divider()

            // Footer bar
            HStack(spacing: 10) {
                Button {
                    let dir = RecordingStore.shared.directory
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(dir)
                } label: {
                    Label("Папка аудио", systemImage: "folder")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    previewPlayer.stop()
                    history.clearAudioRecordingsOnly()
                    refreshStorageSummary()
                } label: {
                    Label("Очистить аудио", systemImage: "waveform.badge.minus")
                        .font(.system(size: 11))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button("Закрыть") {
                    onClose()
                }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .onAppear {
            history.reload()
            refreshStorageSummary()
        }
        .onChange(of: history.items.count) { _, _ in
            refreshStorageSummary()
        }
    }

    // MARK: - Entry Card

    private func entryCard(_ entry: DictationHistoryEntry) -> some View {
        let hasAudio = RecordingStore.shared.hasAudio(fileName: entry.audioFileName)
        let isCompressed = hasAudio && RecordingStore.shared.isCompressed(fileName: entry.audioFileName)
        let isRetranscribing = retranscriber.activeEntryID == entry.id
        let isPlaying = previewPlayer.playingEntryID == entry.id
        let isExpanded = expandedIDs.contains(entry.id)

        return VStack(alignment: .leading, spacing: 8) {
            // Metadata header
            HStack(spacing: 6) {
                Text(Self.dateFormatter.string(from: entry.timestamp))
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundColor(.primary)

                if let dur = entry.durationMs, dur > 0 {
                    badge(text: formatDuration(dur), color: .secondary)
                }

                badge(text: shortModelName(entry.model), color: Color.brandAccent)

                statusBadge(entry.effectiveStatus)

                if hasAudio {
                    badge(text: isCompressed ? "M4A" : "WAV", color: isCompressed ? .secondary : Color.brandGreen)
                }

                if let count = entry.retranscribedCount, count > 0 {
                    badge(text: "↻ ×\(count)", color: Color.brandAccent)
                }

                Spacer()

                if entry.latencyMs > 0 {
                    Text("\(entry.latencyMs) мс")
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
            }

            // Text body
            if entry.text.isEmpty {
                Text(hasAudio
                     ? "Распознанный текст отсутствует — аудио сохранено, можно перегенерировать."
                     : "Текст отсутствует.")
                    .font(.system(size: 12))
                    .italic()
                    .foregroundColor(.secondary)
            } else {
                Text(entry.text)
                    .font(.system(size: 12))
                    .foregroundColor(.primary)
                    .textSelection(.enabled)
                    .lineLimit(isExpanded ? nil : 4)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if entry.text.count > 260 {
                    Button(isExpanded ? "Свернуть" : "Показать полностью (\(entry.text.count) симв.)") {
                        if isExpanded {
                            expandedIDs.remove(entry.id)
                        } else {
                            expandedIDs.insert(entry.id)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundColor(Color.brandAccent)
                }
            }

            // Actions row
            HStack(spacing: 8) {
                if hasAudio {
                    Button {
                        previewPlayer.toggle(entryID: entry.id, fileName: entry.audioFileName)
                    } label: {
                        Label(isPlaying ? "Стоп" : "Слушать", systemImage: isPlaying ? "stop.fill" : "play.fill")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)

                    Button {
                        retranscriber.retranscribe(entryID: entry.id, preset: .standard, autoCopy: true)
                    } label: {
                        HStack(spacing: 4) {
                            if isRetranscribing {
                                ProgressView()
                                    .controlSize(.mini)
                                    .scaleEffect(0.75)
                            } else {
                                Image(systemName: "arrow.clockwise")
                            }
                            Text(isRetranscribing ? "Расшифровка…" : "Перегенерировать")
                        }
                        .font(.system(size: 11, weight: .semibold))
                    }
                    .buttonStyle(.bordered)
                    .tint(Color.brandAccent)
                    .controlSize(.small)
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
                        Text("Варианты")
                            .font(.system(size: 11))
                    }
                    .menuStyle(.borderedButton)
                    .controlSize(.small)
                    .fixedSize()
                    .disabled(retranscriber.isBusy)
                }

                if !entry.text.isEmpty {
                    Button {
                        copyText(entry.text, id: entry.id)
                    } label: {
                        Label(copiedID == entry.id ? "Скопировано" : "Копировать",
                              systemImage: copiedID == entry.id ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Spacer()

                Button {
                    if isPlaying { previewPlayer.stop() }
                    history.delete(id: entry.id)
                    refreshStorageSummary()
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
                .help("Удалить запись и её аудиофайл")
            }
        }
        .padding(12)
        .background(Color.brandCard)
        .cornerRadius(9)
        .overlay(
            RoundedRectangle(cornerRadius: 9)
                .stroke(isRetranscribing ? Color.brandAccent : Color.brandBorder, lineWidth: 1)
        )
    }

    private func badge(text: String, color: Color) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .semibold))
            .foregroundColor(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(color.opacity(0.12))
            .cornerRadius(4)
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
        return badge(text: status.shortLabel, color: color)
    }

    private func copyText(_ text: String, id: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        copiedID = id
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedID == id {
                copiedID = nil
            }
        }
    }

    private func refreshStorageSummary() {
        storageSummaryText = RecordingStore.shared.formattedStorageSummary()
    }

    private func shortModelName(_ raw: String) -> String {
        raw.replacingOccurrences(of: "local/", with: "")
    }

    private func formatDuration(_ ms: Int) -> String {
        let totalSec = max(1, ms / 1_000)
        if totalSec < 60 { return "\(totalSec) с" }
        return "\(totalSec / 60) мин \(totalSec % 60) с"
    }
}
