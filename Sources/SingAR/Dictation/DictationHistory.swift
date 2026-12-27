import Foundation
import SwiftUI

enum DictationEntryStatus: String, Codable, Equatable, Sendable {
    case inserted
    case copiedNotInserted
    case emptyResult
    case failed
    case cancelled

    var shortLabel: String {
        switch self {
        case .inserted:          return "Вставлено"
        case .copiedNotInserted: return "В буфере"
        case .emptyResult:       return "Пусто"
        case .failed:            return "Ошибка"
        case .cancelled:         return "Отменено"
        }
    }
}

struct DictationHistoryEntry: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let timestamp: Date
    var provider: String
    var model: String
    var latencyMs: Int
    var text: String
    var audioFileName: String?
    var durationMs: Int?
    var status: DictationEntryStatus?
    var retranscribedCount: Int?

    var effectiveStatus: DictationEntryStatus {
        if let status { return status }
        return text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .emptyResult : .inserted
    }

    var countsTowardSuccessStats: Bool {
        switch effectiveStatus {
        case .inserted, .copiedNotInserted:
            return !text.isEmpty
        case .emptyResult, .failed, .cancelled:
            return false
        }
    }

    init(
        id: String? = nil,
        timestamp: Date,
        provider: String,
        model: String,
        latencyMs: Int,
        text: String,
        audioFileName: String? = nil,
        durationMs: Int? = nil,
        status: DictationEntryStatus? = nil,
        retranscribedCount: Int? = nil
    ) {
        self.id = id ?? UUID().uuidString
        self.timestamp = timestamp
        self.provider = provider
        self.model = model
        self.latencyMs = latencyMs
        self.text = text
        self.audioFileName = audioFileName
        self.durationMs = durationMs
        self.status = status
        self.retranscribedCount = retranscribedCount
    }

    private enum CodingKeys: String, CodingKey {
        case id, timestamp, provider, model, latencyMs, text
        case audioFileName, durationMs, status, retranscribedCount
    }

    /// Backward-compatible decoder: legacy v2.5.x `history.json` entries without
    /// `id`, `audioFileName`, `durationMs`, `status`, or `retranscribedCount`
    /// decode cleanly with deterministic IDs.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let ts = try c.decode(Date.self, forKey: .timestamp)
        let lat = try c.decode(Int.self, forKey: .latencyMs)
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? "\(ts.timeIntervalSince1970)-\(lat)"
        self.timestamp = ts
        self.provider = try c.decode(String.self, forKey: .provider)
        self.model = try c.decode(String.self, forKey: .model)
        self.latencyMs = lat
        self.text = try c.decode(String.self, forKey: .text)
        self.audioFileName = try c.decodeIfPresent(String.self, forKey: .audioFileName)
        self.durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        self.status = try c.decodeIfPresent(DictationEntryStatus.self, forKey: .status)
        self.retranscribedCount = try c.decodeIfPresent(Int.self, forKey: .retranscribedCount)
    }
}

final class DictationHistory: ObservableObject {
    static let shared = DictationHistory()
    static let limit = 50

    // Injectable for testability: tests pass an isolated UserDefaults suite
    // so user statistics (totalDictations/totalCharacters) are never touched.
    private let defaults: UserDefaults
    private let totalDictationsKey = "totalDictations"
    private let totalCharactersKey = "totalCharacters"

    @Published var totalDictations: Int = 0
    @Published var totalCharacters: Int = 0
    @Published var items: [DictationHistoryEntry] = []

    private let fileURL: URL
    private let recordingStore: RecordingStore?
    private let lock = NSLock()

    init(
        fileURL: URL? = nil,
        defaults: UserDefaults = .standard,
        recordingStore: RecordingStore? = nil
    ) {
        self.defaults = defaults
        if let fileURL {
            self.fileURL = fileURL
            // Isolated test instances never touch production RecordingStore unless injected.
            self.recordingStore = recordingStore
        } else {
            let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("SingAR", isDirectory: true)
            self.fileURL = directory.appendingPathComponent("history.json")
            self.recordingStore = recordingStore ?? RecordingStore.shared
        }
        self.totalDictations = defaults.integer(forKey: totalDictationsKey)
        self.totalCharacters = defaults.integer(forKey: totalCharactersKey)
        self.items = load()
    }

    var averageLatencyMs: Int {
        let valid = items.filter { $0.latencyMs > 0 }
        guard !valid.isEmpty else { return 0 }
        let total = valid.reduce(0) { $0 + $1.latencyMs }
        return total / valid.count
    }

    /// Most recent history entry that still has an on-disk audio file available for re-transcription.
    var latestEntryWithAudio: DictationHistoryEntry? {
        let store = recordingStore ?? RecordingStore.shared
        return items.reversed().first { entry in
            store.hasAudio(fileName: entry.audioFileName)
        }
    }

    func entry(withID id: String) -> DictationHistoryEntry? {
        lock.lock()
        defer { lock.unlock() }
        return load().first(where: { $0.id == id })
    }

    func append(_ entry: DictationHistoryEntry) {
        lock.lock()
        var entries = load()
        entries.append(entry)

        var evictedAudioFiles: [String] = []
        if entries.count > Self.limit {
            let overflowCount = entries.count - Self.limit
            evictedAudioFiles = entries.prefix(overflowCount).compactMap(\.audioFileName)
            entries = Array(entries.suffix(Self.limit))
        }

        var newDictations = totalDictations
        var newCharacters = totalCharacters
        if entry.countsTowardSuccessStats {
            newDictations += 1
            newCharacters += entry.text.count
            defaults.set(newDictations, forKey: totalDictationsKey)
            defaults.set(newCharacters, forKey: totalCharactersKey)
        }

        // Gate 2.1: published-состояние — синхронный источник истины. Обновляется
        // под lock до возврата из append, поэтому следующий append читает
        // актуальные счётчики даже без вращения main run loop.
        totalDictations = newDictations
        totalCharacters = newCharacters
        items = entries

        persistLocked(entries)
        lock.unlock()

        if let store = recordingStore {
            for audio in evictedAudioFiles {
                store.delete(fileName: audio)
            }
        }
    }

    /// Updates an existing entry in-place (used after re-transcribing stored audio).
    @discardableResult
    func update(
        id: String,
        text: String,
        provider: String,
        model: String,
        latencyMs: Int,
        status: DictationEntryStatus? = nil,
        incrementRetranscribed: Bool = true
    ) -> DictationHistoryEntry? {
        lock.lock()
        var entries = load()
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return nil
        }

        let previous = entries[index]
        var updated = previous
        updated.text = text
        updated.provider = provider
        updated.model = model
        updated.latencyMs = latencyMs
        if let status {
            updated.status = status
        } else if !text.isEmpty && !previous.countsTowardSuccessStats {
            updated.status = .copiedNotInserted
        }
        if incrementRetranscribed {
            updated.retranscribedCount = (previous.retranscribedCount ?? 0) + 1
        }
        entries[index] = updated

        var newDictations = totalDictations
        var newCharacters = totalCharacters
        if !previous.countsTowardSuccessStats && updated.countsTowardSuccessStats {
            newDictations += 1
            newCharacters += updated.text.count
        } else if previous.countsTowardSuccessStats && updated.countsTowardSuccessStats {
            newCharacters = max(0, newCharacters - previous.text.count + updated.text.count)
        }
        defaults.set(newDictations, forKey: totalDictationsKey)
        defaults.set(newCharacters, forKey: totalCharactersKey)

        totalDictations = newDictations
        totalCharacters = newCharacters
        items = entries

        persistLocked(entries)
        lock.unlock()
        return updated
    }

    func delete(id: String) {
        lock.lock()
        var entries = load()
        guard let index = entries.firstIndex(where: { $0.id == id }) else {
            lock.unlock()
            return
        }
        let removed = entries.remove(at: index)
        items = entries
        persistLocked(entries)
        lock.unlock()

        if let audioFileName = removed.audioFileName {
            recordingStore?.delete(fileName: audioFileName)
        }
    }

    /// Removes all stored audio files on disk while keeping text history intact.
    func clearAudioRecordingsOnly() {
        recordingStore?.clearAll()
        lock.lock()
        var entries = load()
        for idx in entries.indices {
            entries[idx].audioFileName = nil
        }
        items = entries
        persistLocked(entries)
        lock.unlock()
    }

    func reload() {
        lock.lock()
        let entries = load()
        let dictations = defaults.integer(forKey: totalDictationsKey)
        let characters = defaults.integer(forKey: totalCharactersKey)
        lock.unlock()

        DispatchQueue.main.async {
            self.totalDictations = dictations
            self.totalCharacters = characters
            self.items = entries
        }
    }

    func clear() {
        lock.lock()
        defaults.set(0, forKey: totalDictationsKey)
        defaults.set(0, forKey: totalCharactersKey)
        try? FileManager.default.removeItem(at: fileURL)
        lock.unlock()

        recordingStore?.clearAll()

        DispatchQueue.main.async {
            self.totalDictations = 0
            self.totalCharacters = 0
            self.items = []
        }
    }

    func entries() -> [DictationHistoryEntry] {
        lock.lock()
        defer { lock.unlock() }
        return load()
    }

    private func persistLocked(_ entries: [DictationHistoryEntry]) {
        do {
            try FileManager.default.createDirectory(
                at: fileURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try JSONEncoder().encode(entries)
            try data.write(to: fileURL, options: .atomic)
        } catch {
            NSLog("[SingAR] history write failed code=history_write_failed error=%@", String(describing: error))
        }
    }

    private func load() -> [DictationHistoryEntry] {
        guard let data = try? Data(contentsOf: fileURL),
              let entries = try? JSONDecoder().decode([DictationHistoryEntry].self, from: data) else {
            return []
        }
        return Array(entries.suffix(Self.limit))
    }
}
