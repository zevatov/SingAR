import AVFoundation
import Foundation

/// Tiered local audio archive for dictation recordings (`~/Library/Application Support/SingAR/recordings/`).
///
/// Storage strategy:
/// - Newest `uncompressedRecentCount` (5) recordings remain lossless 16 kHz mono `.wav`
///   for instant, zero-decode re-transcription.
/// - Older recordings (beyond the newest 5, up to `maxRecordings` = 50) are compressed in
///   the background to 16 kHz mono AAC `.m4a` (~10× smaller) while preserving original mtime.
/// - Recordings exceeding `maxRecordings` or `maxTotalBytes` (150 MB) are deleted oldest-first.
/// - `loadWAV(fileName:)` transparently reads `.wav` directly or decodes `.m4a` back into
///   16 kHz mono 16-bit PCM WAV bytes for Whisper.
final class RecordingStore: @unchecked Sendable {

    static let shared = RecordingStore()

    static let defaultUncompressedRecentCount = 5
    static let defaultMaxRecordings = 50
    static let defaultMaxTotalBytes: Int64 = 150 * 1024 * 1024

    let directory: URL
    let uncompressedRecentCount: Int
    let maxRecordings: Int
    let maxTotalBytes: Int64

    private let lock = NSLock()
    private let maintenanceQueue = DispatchQueue(label: "com.singar.recording-store.maintenance", qos: .utility)

    init(
        directory: URL? = nil,
        uncompressedRecentCount: Int = RecordingStore.defaultUncompressedRecentCount,
        maxRecordings: Int = RecordingStore.defaultMaxRecordings,
        maxTotalBytes: Int64 = RecordingStore.defaultMaxTotalBytes
    ) {
        if let directory {
            self.directory = directory
        } else if AppLogger.isRunningTests {
            self.directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("SingAR-Tests-Recordings", isDirectory: true)
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            self.directory = appSupport
                .appendingPathComponent("SingAR", isDirectory: true)
                .appendingPathComponent("recordings", isDirectory: true)
        }
        self.uncompressedRecentCount = max(1, uncompressedRecentCount)
        self.maxRecordings = max(1, maxRecordings)
        self.maxTotalBytes = max(1_024 * 1_024, maxTotalBytes)
    }

    // MARK: - Public API

    /// Saves raw 16 kHz mono WAV bytes atomically with owner-only permissions (`0600`)
    /// and schedules background tiered compression/pruning. Returns the single-segment file name.
    @discardableResult
    func saveWAV(_ wavData: Data, id: String, triggerMaintenance: Bool = true) -> String? {
        guard !wavData.isEmpty else { return nil }
        guard let safeStem = Self.sanitizedStem(from: id) else { return nil }
        let fileName = "\(safeStem).wav"

        lock.lock()
        let saved: Bool = {
            do {
                try ensureDirectoryExists()
                let url = directory.appendingPathComponent(fileName)
                try wavData.write(to: url, options: .atomic)
                Self.enforceOwnerOnlyPermissions(at: url)
                return true
            } catch {
                AppLogger.shared.logPipeline(
                    stage: "recording_store",
                    code: "save_failed",
                    action: "skip_audio_save",
                    reason: AppLogger.sanitizedError(error)
                )
                return false
            }
        }()
        lock.unlock()

        guard saved else { return nil }
        if triggerMaintenance {
            scheduleMaintenance()
        }
        return fileName
    }

    /// Resolves the actual on-disk URL for a stored recording (transparently following
    /// `.wav` → `.m4a` background compression). Rejects path traversal.
    func fileURL(for fileName: String?) -> URL? {
        guard let fileName, let stem = Self.safeStemFromFileName(fileName) else { return nil }
        let fm = FileManager.default
        let exact = directory.appendingPathComponent(fileName)
        if fm.fileExists(atPath: exact.path) {
            return exact
        }
        let wavURL = directory.appendingPathComponent("\(stem).wav")
        if fm.fileExists(atPath: wavURL.path) {
            return wavURL
        }
        let m4aURL = directory.appendingPathComponent("\(stem).m4a")
        if fm.fileExists(atPath: m4aURL.path) {
            return m4aURL
        }
        return nil
    }

    func hasAudio(fileName: String?) -> Bool {
        fileURL(for: fileName) != nil
    }

    func isCompressed(fileName: String?) -> Bool {
        guard let url = fileURL(for: fileName) else { return false }
        return url.pathExtension.lowercased() == "m4a"
    }

    /// Loads 16 kHz mono 16-bit PCM WAV bytes for Whisper inference.
    /// Reads `.wav` directly (0 ms overhead) or decodes compressed `.m4a` back to WAV.
    func loadWAV(fileName: String?) -> Data? {
        guard let url = fileURL(for: fileName) else { return nil }
        if url.pathExtension.lowercased() == "wav" {
            return try? Data(contentsOf: url)
        }
        return Self.decodeAudioFileToWAVData(at: url)
    }

    func delete(fileName: String?) {
        guard let fileName, let stem = Self.safeStemFromFileName(fileName) else { return }
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        for ext in ["wav", "m4a"] {
            let url = directory.appendingPathComponent("\(stem).\(ext)")
            if fm.fileExists(atPath: url.path) {
                try? fm.removeItem(at: url)
            }
        }
    }

    func clearAll() {
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for url in entries where Self.isRecordingExtension(url.pathExtension) {
            try? fm.removeItem(at: url)
        }
    }

    func storageSummary() -> (count: Int, totalBytes: Int64) {
        let items = listRecordingsNewestFirst()
        let bytes = items.reduce(Int64(0)) { $0 + $1.size }
        return (items.count, bytes)
    }

    func formattedStorageSummary() -> String {
        let summary = storageSummary()
        guard summary.count > 0 else { return "Нет сохранённых записей" }
        let mb = Double(summary.totalBytes) / (1024.0 * 1024.0)
        if mb < 1.0 {
            let kb = max(1, Int(Double(summary.totalBytes) / 1024.0))
            return "\(summary.count) зап. • \(kb) КБ"
        }
        return String(format: "%d зап. • %.1f МБ", summary.count, mb)
    }

    // MARK: - Tiered Compression & Retention Maintenance

    func scheduleMaintenance() {
        maintenanceQueue.async { [weak self] in
            self?.maintainStorageSync()
        }
    }

    /// Synchronously applies the tiered storage policy (exposed for deterministic unit tests):
    /// 1. Delete files beyond `maxRecordings` (oldest first).
    /// 2. Compress `.wav` recordings older than `uncompressedRecentCount` into `.m4a` (16 kHz mono AAC).
    /// 3. Delete oldest files if total size exceeds `maxTotalBytes` (protecting the newest `uncompressedRecentCount` if possible).
    func maintainStorageSync() {
        var items = listRecordingsNewestFirst()
        guard !items.isEmpty else { return }

        let fm = FileManager.default

        // Step 1: Hard count cap (oldest beyond maxRecordings are deleted immediately).
        if items.count > maxRecordings {
            let toDelete = items.dropFirst(maxRecordings)
            for item in toDelete {
                try? fm.removeItem(at: item.url)
            }
            items = Array(items.prefix(maxRecordings))
        }

        // Step 2: Compress older uncompressed WAVs beyond newest `uncompressedRecentCount`.
        if items.count > uncompressedRecentCount {
            for idx in uncompressedRecentCount..<items.count {
                let item = items[idx]
                guard item.url.pathExtension.lowercased() == "wav" else { continue }
                if let compressedURL = compressWAVToM4A(wavURL: item.url, preserveMTime: item.modifiedAt) {
                    let newSize = Self.fileSize(at: compressedURL)
                    items[idx] = RecordingFileInfo(
                        url: compressedURL,
                        modifiedAt: item.modifiedAt,
                        size: newSize
                    )
                }
            }
        }

        // Step 3: Hard byte cap (delete oldest files first; avoid deleting the newest uncompressed tier unless single-handedly over cap).
        var totalBytes = items.reduce(Int64(0)) { $0 + $1.size }
        if totalBytes > maxTotalBytes {
            var idx = items.count - 1
            while totalBytes > maxTotalBytes && idx >= uncompressedRecentCount {
                let victim = items[idx]
                try? fm.removeItem(at: victim.url)
                totalBytes -= victim.size
                idx -= 1
            }
            // If even the newest tier exceeds maxTotalBytes, trim oldest within it while keeping at least the very latest recording.
            while totalBytes > maxTotalBytes && idx >= 1 {
                let victim = items[idx]
                try? fm.removeItem(at: victim.url)
                totalBytes -= victim.size
                idx -= 1
            }
        }
    }

    // MARK: - Audio Compression / Decoding (Pure AVFoundation)

    /// Compresses a 16 kHz mono WAV file to 16 kHz mono AAC `.m4a` (~32 kbps) atomically.
    /// Returns the new `.m4a` URL and removes the source `.wav` on success.
    @discardableResult
    func compressWAVToM4A(wavURL: URL, preserveMTime: Date? = nil) -> URL? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: wavURL.path) else { return nil }
        let stem = wavURL.deletingPathExtension().lastPathComponent
        let dstURL = wavURL.deletingLastPathComponent().appendingPathComponent("\(stem).m4a")
        let tmpURL = wavURL.deletingLastPathComponent().appendingPathComponent(".\(stem)-\(UUID().uuidString).m4a")
        defer { try? fm.removeItem(at: tmpURL) }

        do {
            let inputFile = try AVAudioFile(forReading: wavURL)
            let inputFormat = inputFile.processingFormat
            let aacSettings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 16_000,
                AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 32_000,
                AVEncoderAudioQualityKey: AVAudioQuality.medium.rawValue
            ]
            let outputFile = try AVAudioFile(
                forWriting: tmpURL,
                settings: aacSettings,
                commonFormat: inputFormat.commonFormat,
                interleaved: inputFormat.isInterleaved
            )

            let chunkFrames: AVAudioFrameCount = 8_192
            guard let buffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: chunkFrames) else {
                return nil
            }
            while inputFile.framePosition < inputFile.length {
                buffer.frameLength = 0
                try inputFile.read(into: buffer, frameCount: chunkFrames)
                if buffer.frameLength == 0 { break }
                try outputFile.write(from: buffer)
            }
        } catch {
            AppLogger.shared.logPipeline(
                stage: "recording_store",
                code: "compress_failed",
                action: "keep_wav",
                reason: AppLogger.sanitizedError(error)
            )
            return nil
        }

        let newSize = Self.fileSize(at: tmpURL)
        let originalSize = Self.fileSize(at: wavURL)
        // Skip replacing ultra-short clips (<~1s) where M4A container header outweighs AAC savings.
        guard newSize > 0, newSize < originalSize else { return nil }

        lock.lock()
        defer { lock.unlock() }
        do {
            if fm.fileExists(atPath: dstURL.path) {
                try fm.removeItem(at: dstURL)
            }
            try fm.moveItem(at: tmpURL, to: dstURL)
            Self.enforceOwnerOnlyPermissions(at: dstURL)
            if let preserveMTime {
                try? fm.setAttributes([.modificationDate: preserveMTime], ofItemAtPath: dstURL.path)
            }
            try? fm.removeItem(at: wavURL)
            return dstURL
        } catch {
            return nil
        }
    }

    /// Decodes any AVAudioFile-supported recording (e.g. `.m4a` AAC) back into
    /// 16 kHz mono 16-bit PCM WAV bytes for Whisper.
    static func decodeAudioFileToWAVData(at url: URL) -> Data? {
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: 16_000,
            channels: 1,
            interleaved: false
        ) else { return nil }

        do {
            let inputFile = try AVAudioFile(forReading: url)
            let srcFormat = inputFile.processingFormat
            let needsConvert = (srcFormat.sampleRate != targetFormat.sampleRate)
                || (srcFormat.channelCount != targetFormat.channelCount)
                || (srcFormat.commonFormat != targetFormat.commonFormat)
                || (srcFormat.isInterleaved != targetFormat.isInterleaved)
            let converter = needsConvert ? AVAudioConverter(from: srcFormat, to: targetFormat) : nil
            if needsConvert && converter == nil { return nil }

            let chunkFrames: AVAudioFrameCount = 8_192
            var outBuffers: [AVAudioPCMBuffer] = []

            while inputFile.framePosition < inputFile.length {
                guard let readBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: chunkFrames) else { break }
                try inputFile.read(into: readBuf, frameCount: chunkFrames)
                if readBuf.frameLength == 0 { break }

                if let converter {
                    let ratio = targetFormat.sampleRate / srcFormat.sampleRate
                    let outCap = max(AVAudioFrameCount(1), AVAudioFrameCount(ceil(Double(readBuf.frameLength) * ratio)) + 32)
                    guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCap) else { continue }
                    var err: NSError?
                    var fed = false
                    let status = converter.convert(to: converted, error: &err) { _, outStatus in
                        if fed {
                            outStatus.pointee = .noDataNow
                            return nil
                        }
                        fed = true
                        outStatus.pointee = .haveData
                        return readBuf
                    }
                    if status != .error && err == nil && converted.frameLength > 0 {
                        outBuffers.append(converted)
                    }
                } else {
                    outBuffers.append(readBuf)
                }
            }
            return WAVWriter.wavData(from: outBuffers)
        } catch {
            AppLogger.shared.logPipeline(
                stage: "recording_store",
                code: "decode_failed",
                action: "return_nil",
                reason: AppLogger.sanitizedError(error)
            )
            return nil
        }
    }

    // MARK: - Helpers

    private struct RecordingFileInfo {
        let url: URL
        let modifiedAt: Date
        let size: Int64
    }

    private func listRecordingsNewestFirst() -> [RecordingFileInfo] {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        return urls
            .filter { Self.isRecordingExtension($0.pathExtension) }
            .map { url in
                let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
                let mtime = values?.contentModificationDate ?? .distantPast
                let size = Int64(values?.fileSize ?? 0)
                return RecordingFileInfo(url: url, modifiedAt: mtime, size: size)
            }
            .sorted { lhs, rhs in
                if lhs.modifiedAt != rhs.modifiedAt {
                    return lhs.modifiedAt > rhs.modifiedAt
                }
                return lhs.url.lastPathComponent > rhs.url.lastPathComponent
            }
    }

    private func ensureDirectoryExists() throws {
        let fm = FileManager.default
        if !fm.fileExists(atPath: directory.path) {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
    }

    static func enforceOwnerOnlyPermissions(at url: URL) {
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func isRecordingExtension(_ ext: String) -> Bool {
        let lower = ext.lowercased()
        return lower == "wav" || lower == "m4a"
    }

    /// Rejects path separators and traversal tokens, returning a clean filename stem.
    static func sanitizedStem(from raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("..") else {
            return nil
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = trimmed.unicodeScalars.filter { allowed.contains($0) }
        let stem = String(String.UnicodeScalarView(cleaned))
        return stem.isEmpty ? nil : stem
    }

    static func safeStemFromFileName(_ fileName: String) -> String? {
        let trimmed = fileName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("..") else {
            return nil
        }
        let url = URL(fileURLWithPath: trimmed)
        let ext = url.pathExtension.lowercased()
        guard ext.isEmpty || isRecordingExtension(ext) else { return nil }
        return sanitizedStem(from: url.deletingPathExtension().lastPathComponent)
    }

    private static func fileSize(at url: URL) -> Int64 {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let num = attrs[.size] as? NSNumber else {
            return 0
        }
        return num.int64Value
    }
}
