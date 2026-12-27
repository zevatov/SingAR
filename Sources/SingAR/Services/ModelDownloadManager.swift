import Foundation
import Combine
import CryptoKit

/// Manages on-demand downloading and storage of the local Whisper model
/// (~1.5 GB ggml-large-v3-turbo.bin). Keeps the app bundle tiny (~1.6 MB).
final class ModelDownloadManager: NSObject, ObservableObject, URLSessionDownloadDelegate {

    static let shared = ModelDownloadManager()

    static let modelFileName = "ggml-large-v3-turbo.bin"
    static let downloadURL = URL(string: "https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo.bin")!

    /// G1-1: официальный SHA256 модели ggml-large-v3-turbo.bin от ggerganov/whisper.cpp (HuggingFace LFS).
    static let expectedSHA256: String? = "1fc70f774d38eb169993ac391eea357ef47c88757ef72ee5943879b7e8e2bc69"

    /// Silero VAD v6.2.0 GGML model (~885 KB) used by whisper-server/whisper-cli `--vad`
    /// to segment long dictations cleanly on natural speech pauses and eliminate 30s-window drops.
    static let vadModelFileName = "ggml-silero-v6.2.0.bin"
    static let vadDownloadURL = URL(string: "https://huggingface.co/ggml-org/whisper-vad/resolve/main/ggml-silero-v6.2.0.bin")!
    static let vadExpectedSHA256 = "2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987"

    enum ModelStatus: Equatable {
        case notDownloaded
        case downloading(progress: Double)
        case installed(path: String)
        case error(String)
    }

    /// Maximum parallel HTTP Range streams used to accelerate HuggingFace CDN downloads.
    static let maxConcurrentStreams = 6
    /// 4 MB segments balance low HTTP request overhead with fast chunk-level resume.
    static let defaultChunkSize: Int64 = 4 * 1024 * 1024

    struct SegmentRange: Equatable, Hashable, Codable, Sendable {
        let index: Int
        let start: Int64
        let end: Int64

        var length: Int64 { end - start + 1 }
    }

    struct PartDownloadMetadata: Codable, Equatable, Sendable {
        let totalBytes: Int64
        let chunkSize: Int64
        var completedIndices: Set<Int>
    }

    @Published private(set) var status: ModelStatus = .notDownloaded
    @Published private(set) var downloadingFlavor: WhisperModelFlavor?
    @Published private(set) var flavorErrors: [WhisperModelFlavor: String] = [:]
    @Published private(set) var isVADModelInstalled: Bool = false
    @Published private(set) var isDownloadingVAD: Bool = false
    @Published private(set) var vadError: String?

    private var downloadTask: URLSessionDownloadTask?
    private var segmentedTask: Task<Void, Never>?
    private var vadDownloadTask: Task<Void, Never>?
    private var activeDownloadSessionID: UUID?

    private lazy var urlSession: URLSession = {
        let config = URLSessionConfiguration.default
        return URLSession(configuration: config, delegate: self, delegateQueue: .main)
    }()

    private lazy var rangeDelegate = RangeTransferDelegate()
    private lazy var rangeSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = Self.maxConcurrentStreams + 2
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 1800
        return URLSession(configuration: config, delegate: rangeDelegate, delegateQueue: nil)
    }()

    // MARK: Resume support

    /// Resume data of interrupted single-stream downloads per flavor.
    private var pendingResumeDataByFlavor: [WhisperModelFlavor: Data] = [:]

    /// File where resumeData is persisted so an interrupted download survives app relaunch.
    func resumeDataURL(for flavor: WhisperModelFlavor) -> URL {
        modelsDirectory.appendingPathComponent("download-\(flavor.rawValue).resumeData")
    }

    /// Partial binary file populated concurrently by HTTP Range segments.
    func partFileURL(for flavor: WhisperModelFlavor) -> URL {
        modelsDirectory.appendingPathComponent("download-\(flavor.rawValue).part")
    }

    /// Metadata tracking completed segments for a `.part` file.
    func partMetadataURL(for flavor: WhisperModelFlavor) -> URL {
        modelsDirectory.appendingPathComponent("download-\(flavor.rawValue).part.json")
    }

    var resumeDataURL: URL {
        resumeDataURL(for: downloadingFlavor ?? AppSettings.shared.whisperModelFlavor)
    }

    /// Additive read-only flag: an interrupted download can be continued.
    func canResumeDownload(for flavor: WhisperModelFlavor) -> Bool {
        if let meta = Self.loadPartMetadata(from: partMetadataURL(for: flavor)),
           !meta.completedIndices.isEmpty,
           Self.fileSize(at: partFileURL(for: flavor)) == meta.totalBytes {
            return true
        }
        if pendingResumeDataByFlavor[flavor] != nil { return true }
        if let disk = try? Data(contentsOf: resumeDataURL(for: flavor)), !disk.isEmpty { return true }
        return false
    }

    var canResumeDownload: Bool {
        canResumeDownload(for: downloadingFlavor ?? AppSettings.shared.whisperModelFlavor)
    }

    var modelsDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return appSupport.appendingPathComponent("SingAR", isDirectory: true).appendingPathComponent("models", isDirectory: true)
    }

    var modelPath: URL {
        let flavor = downloadingFlavor ?? AppSettings.shared.whisperModelFlavor
        return modelsDirectory.appendingPathComponent(flavor.fileName)
    }

    override init() {
        super.init()
        refreshStatus()
    }

    func modelPath(for flavor: WhisperModelFlavor) -> URL {
        modelsDirectory.appendingPathComponent(flavor.fileName)
    }

    func isFlavorInstalled(_ flavor: WhisperModelFlavor) -> Bool {
        pathForFlavor(flavor) != nil
    }

    func pathForFlavor(_ flavor: WhisperModelFlavor) -> String? {
        // 1. Check Application Support
        let appSupportFile = modelsDirectory.appendingPathComponent(flavor.fileName)
        if FileManager.default.fileExists(atPath: appSupportFile.path) {
            return appSupportFile.path
        }
        if flavor == .turbo {
            let legacy = modelsDirectory.appendingPathComponent("ggml-large-v3-turbo.bin")
            if FileManager.default.fileExists(atPath: legacy.path) {
                return legacy.path
            }
        }

        // 2. Check bundled model in .app Resources / models
        let baseName = flavor.fileName.replacingOccurrences(of: ".bin", with: "")
        if let bundled = Bundle.main.url(forResource: baseName, withExtension: "bin") {
            return bundled.path
        }
        if flavor == .turbo, let legacyBundled = Bundle.main.url(forResource: "ggml-large-v3-turbo", withExtension: "bin") {
            return legacyBundled.path
        }

        // 3. Check development directory models/
        let devModel = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("models/\(flavor.fileName)")
        if FileManager.default.fileExists(atPath: devModel.path) {
            return devModel.path
        }
        if flavor == .turbo {
            let legacyDev = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("models/ggml-large-v3-turbo.bin")
            if FileManager.default.fileExists(atPath: legacyDev.path) {
                return legacyDev.path
            }
        }

        return nil
    }

    func status(for flavor: WhisperModelFlavor) -> ModelStatus {
        if let path = pathForFlavor(flavor) {
            return .installed(path: path)
        }
        if downloadingFlavor == flavor, case .downloading(let progress) = status {
            return .downloading(progress: progress)
        }
        if let err = flavorErrors[flavor] {
            return .error(err)
        }
        return .notDownloaded
    }

    func refreshStatus() {
        isVADModelInstalled = (vadModelPath != nil)
        if isVADModelInstalled {
            vadError = nil
        }

        for flavor in WhisperModelFlavor.allCases where pathForFlavor(flavor) != nil {
            flavorErrors[flavor] = nil
            clearResumeData(for: flavor)
        }

        let activeFlavor = AppSettings.shared.whisperModelFlavor
        if let path = pathForFlavor(activeFlavor) {
            status = .installed(path: path)
            return
        }

        if downloadingFlavor == activeFlavor, case .downloading = status {
            // keep current downloading state for active flavor
            return
        }

        if let err = flavorErrors[activeFlavor] {
            status = .error(err)
        } else {
            status = .notDownloaded
        }
    }

    /// Resolves the Silero VAD GGML model path across Application Support, app bundle Resources,
    /// and local dev directory. Returns `nil` when unavailable (graceful fallback without `--vad`).
    var vadModelPath: String? {
        let appSupportFile = modelsDirectory.appendingPathComponent(Self.vadModelFileName)
        if FileManager.default.fileExists(atPath: appSupportFile.path) {
            return appSupportFile.path
        }
        if let bundledInWhisper = Bundle.main.resourceURL?
            .appendingPathComponent("whisper/\(Self.vadModelFileName)"),
           FileManager.default.fileExists(atPath: bundledInWhisper.path) {
            return bundledInWhisper.path
        }
        let baseName = Self.vadModelFileName.replacingOccurrences(of: ".bin", with: "")
        if let bundled = Bundle.main.url(forResource: baseName, withExtension: "bin") {
            return bundled.path
        }
        let devModel = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("models/\(Self.vadModelFileName)")
        if FileManager.default.fileExists(atPath: devModel.path) {
            return devModel.path
        }
        return nil
    }

    /// Downloads Silero VAD v6.2.0 (~885 KB) in the background if not yet present,
    /// verifying SHA-256 before moving into place. Silent no-op during unit tests.
    func ensureVADModelInstalledIfNeeded() {
        guard !AppLogger.isRunningTests else { return }
        if vadModelPath != nil {
            DispatchQueue.main.async {
                self.isVADModelInstalled = true
                self.vadError = nil
            }
            return
        }
        guard vadDownloadTask == nil else { return }
        DispatchQueue.main.async {
            self.isDownloadingVAD = true
            self.vadError = nil
        }

        vadDownloadTask = Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            defer {
                DispatchQueue.main.async {
                    self.vadDownloadTask = nil
                    self.isDownloadingVAD = false
                }
            }

            do {
                var req = URLRequest(url: Self.vadDownloadURL)
                req.timeoutInterval = 30
                let (data, response) = try await URLSession.shared.data(for: req)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                    AppLogger.shared.logPipeline(
                        stage: "vad_model",
                        code: "http_\(status)",
                        action: "download_failed",
                        reason: "silero_vad_http_error"
                    )
                    DispatchQueue.main.async {
                        self.vadError = "HTTP \(status)"
                    }
                    return
                }
                guard Self.verifySHA256(data: data, expected: Self.vadExpectedSHA256) else {
                    AppLogger.shared.logPipeline(
                        stage: "vad_model",
                        code: "sha256_mismatch",
                        action: "download_rejected",
                        reason: "len=\(data.count)"
                    )
                    DispatchQueue.main.async {
                        self.vadError = "Ошибка целостности (SHA256)"
                    }
                    return
                }
                try FileManager.default.createDirectory(at: self.modelsDirectory, withIntermediateDirectories: true)
                let dst = self.modelsDirectory.appendingPathComponent(Self.vadModelFileName)
                try data.write(to: dst, options: .atomic)
                AppLogger.shared.log("✅ Silero VAD model installed (\(data.count) bytes)")
                DispatchQueue.main.async {
                    self.isVADModelInstalled = true
                    self.vadError = nil
                }
            } catch {
                AppLogger.shared.logPipeline(
                    stage: "vad_model",
                    code: "download_failed",
                    action: "fallback_no_vad",
                    reason: AppLogger.sanitizedError(error)
                )
                DispatchQueue.main.async {
                    self.vadError = "Не удалось скачать VAD"
                }
            }
        }
    }

    var isModelInstalled: Bool {
        activeModelPath != nil
    }

    var activeModelPath: String? {
        activeModelPath(for: AppSettings.shared.whisperModelFlavor)
    }

    /// Strictly resolves the selected flavor without silently substituting an
    /// incompatible model (e.g., Turbo lacks `-tr` translation support).
    func activeModelPath(for flavor: WhisperModelFlavor) -> String? {
        pathForFlavor(flavor)
    }

    // MARK: Actions

    func startDownload(flavor: WhisperModelFlavor? = nil) {
        guard downloadTask == nil, segmentedTask == nil else { return }
        if case .downloading = status { return }

        let targetFlavor = flavor ?? AppSettings.shared.whisperModelFlavor
        let sessionID = UUID()
        activeDownloadSessionID = sessionID
        downloadingFlavor = targetFlavor
        flavorErrors[targetFlavor] = nil

        try? FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)

        let existingProgress = initialPartProgress(for: targetFlavor)
        status = .downloading(progress: existingProgress)

        AppLogger.shared.log("⬇️ Model download (\(targetFlavor.rawValue)): probing multi-stream Range (\(Self.maxConcurrentStreams)x)")
        segmentedTask = Task { [weak self] in
            guard let self else { return }
            await self.runSegmentedDownload(for: targetFlavor, sessionID: sessionID)
        }
    }

    private func startSingleStreamFallback(for targetFlavor: WhisperModelFlavor, sessionID: UUID) {
        guard activeDownloadSessionID == sessionID else { return }
        if let resumeData = loadPersistedResumeData(for: targetFlavor) {
            AppLogger.shared.log("⬇️ Model download (\(targetFlavor.rawValue)): single-stream resume")
            status = .downloading(progress: 0.0)
            let task = urlSession.downloadTask(withResumeData: resumeData)
            downloadTask = task
            task.resume()
        } else {
            AppLogger.shared.log("⬇️ Model download (\(targetFlavor.rawValue)): single-stream fallback")
            status = .downloading(progress: 0.0)
            let task = urlSession.downloadTask(with: targetFlavor.downloadURL)
            downloadTask = task
            task.resume()
        }
    }

    func cancelDownload() {
        let activeFlavor = downloadingFlavor
        activeDownloadSessionID = nil
        segmentedTask?.cancel()
        segmentedTask = nil
        // Ask the session for resumeData if single-stream fallback was running.
        downloadTask?.cancel(byProducingResumeData: { [weak self] data in
            guard let self, let activeFlavor else { return }
            self.storeResumeData(data, for: activeFlavor)
        })
        downloadTask = nil
        downloadingFlavor = nil
        refreshStatus()
        // Cancel leaves a stale .downloading state behind; reflect the truth instead.
        if case .downloading = status {
            status = .notDownloaded
        }
    }

    func deleteModel(flavor: WhisperModelFlavor? = nil) {
        let targetFlavor = flavor ?? AppSettings.shared.whisperModelFlavor
        if downloadingFlavor == targetFlavor {
            cancelDownload()
        }
        let path = modelPath(for: targetFlavor)
        if FileManager.default.fileExists(atPath: path.path) {
            try? FileManager.default.removeItem(at: path)
        }
        if targetFlavor == .turbo {
            let legacy = modelsDirectory.appendingPathComponent(Self.modelFileName)
            if FileManager.default.fileExists(atPath: legacy.path) {
                try? FileManager.default.removeItem(at: legacy)
            }
        }
        flavorErrors[targetFlavor] = nil
        clearResumeData(for: targetFlavor)
        refreshStatus()
    }

    // MARK: Resume data storage

    /// Saves resumeData in memory and on disk for a specific flavor.
    private func storeResumeData(_ data: Data?, for flavor: WhisperModelFlavor) {
        pendingResumeDataByFlavor[flavor] = data
        guard let data = data, !data.isEmpty else { return }
        do {
            try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
            try data.write(to: resumeDataURL(for: flavor), options: .atomic)
        } catch {
            AppLogger.shared.log("⚠️ Model download: failed to persist resumeData (in-memory copy kept)")
        }
    }

    private func loadPersistedResumeData(for flavor: WhisperModelFlavor) -> Data? {
        if let data = pendingResumeDataByFlavor[flavor] { return data }
        guard let data = try? Data(contentsOf: resumeDataURL(for: flavor)), !data.isEmpty else { return nil }
        pendingResumeDataByFlavor[flavor] = data
        return data
    }

    /// Removes resume state after the download succeeded or the model was deleted.
    private func clearResumeData(for flavor: WhisperModelFlavor) {
        pendingResumeDataByFlavor[flavor] = nil
        let urls = [
            resumeDataURL(for: flavor),
            partFileURL(for: flavor),
            partMetadataURL(for: flavor)
        ]
        for url in urls where FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    private func initialPartProgress(for flavor: WhisperModelFlavor) -> Double {
        guard let meta = Self.loadPartMetadata(from: partMetadataURL(for: flavor)),
              Self.fileSize(at: partFileURL(for: flavor)) == meta.totalBytes else {
            return 0.0
        }
        let segments = Self.makeSegments(totalBytes: meta.totalBytes, chunkSize: meta.chunkSize)
        let doneBytes = segments.reduce(Int64(0)) { partial, seg in
            meta.completedIndices.contains(seg.index) ? partial + seg.length : partial
        }
        return Self.progressFraction(completedBytes: doneBytes, totalBytes: meta.totalBytes)
    }

    // MARK: URLSessionDownloadDelegate

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        self.status = .downloading(progress: progress)
    }

    // MARK: - Этап 1: SHA256 integrity (offline-testable pure seam)

    /// Потоковый SHA256 файла без загрузки целиком в память (модель ~1.6 ГБ).
    /// Возвращает hex (64 символа). Бросает при ошибке чтения.
    static func sha256HexOfFile(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 1_048_576)
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Pure offline-seam: hex-сравнение без I/O (для unit-тестов без сети).
    /// Сравнение case-insensitive, пробелы/переносы по краям игнорируются.
    static func verifySHA256Hex(_ actualHex: String, expected: String) -> Bool {
        actualHex.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            == expected.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// Pure offline-seam: SHA256 байтов в памяти (малые фикстуры тестов).
    static func verifySHA256(data: Data, expected: String) -> Bool {
        let actual = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return verifySHA256Hex(actual, expected: expected)
    }

    /// Fail-closed проверка скачанного файла ДО moveItem.
    /// - nil/пустой expected = хэш официально не зафиксирован → пропуск (совместимость с Этапом 0).
    /// - mismatch → temp удаляется вызывающей стороной, возвращается false.
    static func isDownloadedFileValid(at location: URL) -> Bool {
        guard let expected = expectedSHA256?
            .trimmingCharacters(in: .whitespacesAndNewlines),
              !expected.isEmpty else { return true }
        guard let actual = try? sha256HexOfFile(at: location) else { return false }
        return verifySHA256Hex(actual, expected: expected)
    }

    // MARK: - Multi-stream HTTP Range helpers (offline-testable pure seams)

    static func makeSegments(totalBytes: Int64, chunkSize: Int64 = defaultChunkSize) -> [SegmentRange] {
        guard totalBytes > 0, chunkSize > 0 else { return [] }
        var result: [SegmentRange] = []
        var start: Int64 = 0
        var index = 0
        while start < totalBytes {
            let end = min(start + chunkSize - 1, totalBytes - 1)
            result.append(SegmentRange(index: index, start: start, end: end))
            start = end + 1
            index += 1
        }
        return result
    }

    /// Parses total byte length from an HTTP `Content-Range` header (e.g. `bytes 0-0/574041195`).
    static func parseTotalBytes(fromContentRange header: String?) -> Int64? {
        guard let raw = header?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        let lower = raw.lowercased()
        guard lower.hasPrefix("bytes ") else { return nil }
        let parts = lower.split(separator: "/", maxSplits: 1)
        guard parts.count == 2,
              let total = Int64(parts[1].trimmingCharacters(in: .whitespaces)),
              total > 0 else {
            return nil
        }
        return total
    }

    static func progressFraction(completedBytes: Int64, totalBytes: Int64) -> Double {
        guard totalBytes > 0, completedBytes > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(completedBytes) / Double(totalBytes)))
    }

    static func writeSegment(_ data: Data, at offset: Int64, to fileURL: URL) throws {
        guard offset >= 0 else {
            throw NSError(domain: "SingAR.ModelDownload", code: -10, userInfo: [NSLocalizedDescriptionKey: "Negative segment offset"])
        }
        let handle = try FileHandle(forUpdating: fileURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        try handle.write(contentsOf: data)
    }

    static func persistPartMetadata(_ metadata: PartDownloadMetadata, to url: URL) throws {
        let data = try JSONEncoder().encode(metadata)
        try data.write(to: url, options: .atomic)
    }

    static func loadPartMetadata(from url: URL) -> PartDownloadMetadata? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(PartDownloadMetadata.self, from: data)
    }

    static func fileSize(at url: URL) -> Int64? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let size = attrs[.size] as? NSNumber else {
            return nil
        }
        return size.int64Value
    }

    // MARK: - Multi-stream orchestrator

    private struct RangeProbeResult {
        let resolvedURL: URL
        let totalBytes: Int64
    }

    private func probeRangeSupport(for sourceURL: URL) async throws -> RangeProbeResult? {
        var request = URLRequest(url: sourceURL)
        request.httpMethod = "GET"
        request.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        request.cachePolicy = .reloadIgnoringLocalCacheData

        let (response, _) = try await rangeDelegate.fetchRange(
            session: rangeSession,
            request: request,
            expectedBytes: 1,
            onBytesDelta: { _ in }
        )
        guard response.statusCode == 206,
              let totalBytes = Self.parseTotalBytes(fromContentRange: response.value(forHTTPHeaderField: "Content-Range")),
              let finalURL = response.url else {
            return nil
        }
        return RangeProbeResult(resolvedURL: finalURL, totalBytes: totalBytes)
    }

    private func runSegmentedDownload(for flavor: WhisperModelFlavor, sessionID: UUID) async {
        do {
            guard let probe = try await probeRangeSupport(for: flavor.downloadURL) else {
                await MainActor.run {
                    guard self.activeDownloadSessionID == sessionID else { return }
                    self.segmentedTask = nil
                    self.startSingleStreamFallback(for: flavor, sessionID: sessionID)
                }
                return
            }

            try Task.checkCancellation()
            let partURL = partFileURL(for: flavor)
            let metaURL = partMetadataURL(for: flavor)
            let storage = try PartFileStorage(
                partURL: partURL,
                metaURL: metaURL,
                totalBytes: probe.totalBytes,
                chunkSize: Self.defaultChunkSize
            )
            let metadata = await storage.currentMetadata()
            let segments = Self.makeSegments(totalBytes: probe.totalBytes, chunkSize: metadata.chunkSize)
            let remaining = segments.filter { !metadata.completedIndices.contains($0.index) }
            let alreadyDoneBytes = segments.reduce(Int64(0)) { partial, seg in
                metadata.completedIndices.contains(seg.index) ? partial + seg.length : partial
            }

            // Remove legacy single-stream resumeData once multi-stream .part is active.
            await MainActor.run {
                self.pendingResumeDataByFlavor[flavor] = nil
                let legacyURL = self.resumeDataURL(for: flavor)
                if FileManager.default.fileExists(atPath: legacyURL.path) {
                    try? FileManager.default.removeItem(at: legacyURL)
                }
            }

            AppLogger.shared.log(
                "⬇️ Model download (\(flavor.rawValue)): \(Self.maxConcurrentStreams)-stream Range total=\(probe.totalBytes) done=\(alreadyDoneBytes) remaining=\(remaining.count)/\(segments.count)"
            )

            let tracker = DownloadProgressTracker(
                totalBytes: probe.totalBytes,
                initialPersistedBytes: alreadyDoneBytes
            )
            let initialFraction = await tracker.currentFraction()
            await MainActor.run {
                guard self.activeDownloadSessionID == sessionID else { return }
                self.status = .downloading(progress: initialFraction)
            }

            let urlBox = ResolvedURLBox(url: probe.resolvedURL)
            try await withThrowingTaskGroup(of: Void.self) { group in
                var iterator = remaining.makeIterator()
                let workerCount = min(Self.maxConcurrentStreams, remaining.count)

                for _ in 0..<workerCount {
                    if let next = iterator.next() {
                        group.addTask {
                            try await self.downloadSegmentWithRetry(
                                segment: next,
                                sourceURL: flavor.downloadURL,
                                urlBox: urlBox,
                                storage: storage,
                                tracker: tracker,
                                sessionID: sessionID
                            )
                        }
                    }
                }

                while try await group.next() != nil {
                    if let next = iterator.next() {
                        group.addTask {
                            try await self.downloadSegmentWithRetry(
                                segment: next,
                                sourceURL: flavor.downloadURL,
                                urlBox: urlBox,
                                storage: storage,
                                tracker: tracker,
                                sessionID: sessionID
                            )
                        }
                    }
                }
            }

            await storage.close()
            try Task.checkCancellation()

            await MainActor.run {
                guard self.activeDownloadSessionID == sessionID else { return }
                self.segmentedTask = nil
                self.activeDownloadSessionID = nil
                self.finalizeDownloadedFile(at: partURL, for: flavor)
            }
        } catch is CancellationError {
            await MainActor.run {
                guard self.activeDownloadSessionID == sessionID else { return }
                self.segmentedTask = nil
                self.activeDownloadSessionID = nil
                self.downloadingFlavor = nil
                self.refreshStatus()
            }
        } catch {
            AppLogger.shared.log("⚠️ Model multi-stream download failed (\(flavor.rawValue)): \(error.localizedDescription)")
            await MainActor.run {
                guard self.activeDownloadSessionID == sessionID else { return }
                self.segmentedTask = nil
                self.activeDownloadSessionID = nil
                self.downloadingFlavor = nil
                let msg = self.canResumeDownload(for: flavor)
                    ? "Загрузка прервана — можно продолжить"
                    : "Ошибка скачивания: \(error.localizedDescription)"
                self.flavorErrors[flavor] = msg
                self.status = .error(msg)
            }
        }
    }

    private func downloadSegmentWithRetry(
        segment: SegmentRange,
        sourceURL: URL,
        urlBox: ResolvedURLBox,
        storage: PartFileStorage,
        tracker: DownloadProgressTracker,
        sessionID: UUID
    ) async throws {
        let maxAttempts = 4
        var lastError: Error?

        for attempt in 1...maxAttempts {
            try Task.checkCancellation()
            let targetURL = await urlBox.get()
            var request = URLRequest(url: targetURL)
            request.httpMethod = "GET"
            request.setValue("bytes=\(segment.start)-\(segment.end)", forHTTPHeaderField: "Range")
            request.cachePolicy = .reloadIgnoringLocalCacheData

            do {
                let (response, data) = try await rangeDelegate.fetchRange(
                    session: rangeSession,
                    request: request,
                    expectedBytes: Int(segment.length),
                    onBytesDelta: { [weak self] delta in
                        Task {
                            guard let self else { return }
                            if let fraction = await tracker.addInFlight(delta) {
                                await self.publishProgress(fraction, sessionID: sessionID)
                            }
                        }
                    }
                )

                // Signed CDN URL expired or rejected direct fetch: refresh redirect once.
                if response.statusCode == 401 || response.statusCode == 403 || response.statusCode == 410 {
                    if let refreshed = try await probeRangeSupport(for: sourceURL) {
                        await urlBox.set(refreshed.resolvedURL)
                    }
                    throw NSError(domain: "SingAR.ModelDownload", code: response.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(response.statusCode)"])
                }

                guard response.statusCode == 206, Int64(data.count) == segment.length else {
                    throw NSError(
                        domain: "SingAR.ModelDownload",
                        code: response.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "Unexpected range response \(response.statusCode) (\(data.count)/\(segment.length) bytes)"]
                    )
                }

                try await storage.writeAndRecord(segment: segment, data: data)
                if let fraction = await tracker.completeSegment(length: segment.length, bufferedBytes: Int64(data.count)) {
                    await publishProgress(fraction, sessionID: sessionID)
                }
                return
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                if attempt < maxAttempts {
                    let backoffNs = UInt64(attempt) * 750_000_000
                    try await Task.sleep(nanoseconds: backoffNs)
                }
            }
        }

        throw lastError ?? NSError(domain: "SingAR.ModelDownload", code: -1, userInfo: [NSLocalizedDescriptionKey: "Segment download failed"])
    }

    private func publishProgress(_ fraction: Double, sessionID: UUID) async {
        await MainActor.run {
            guard self.activeDownloadSessionID == sessionID else { return }
            self.status = .downloading(progress: fraction)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let flavor = downloadingFlavor ?? AppSettings.shared.whisperModelFlavor
        activeDownloadSessionID = nil
        finalizeDownloadedFile(at: location, for: flavor)
    }

    private func finalizeDownloadedFile(at location: URL, for flavor: WhisperModelFlavor) {
        let targetPath = modelPath(for: flavor)

        if let expected = flavor.expectedSHA256?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !expected.isEmpty {
            do {
                let attrs = try? FileManager.default.attributesOfItem(atPath: location.path)
                let byteCount = (attrs?[.size] as? NSNumber)?.uint64Value ?? 0
                let actual = try Self.sha256HexOfFile(at: location)
                guard Self.verifySHA256Hex(actual, expected: expected) else {
                    try? FileManager.default.removeItem(at: location)
                    clearResumeData(for: flavor)
                    AppLogger.shared.log("❌ Model SHA256 mismatch len=\(byteCount) hash=\(String(actual.prefix(8)))")
                    let msg = "Ошибка целостности модели (SHA256)"
                    self.downloadTask = nil
                    self.downloadingFlavor = nil
                    self.flavorErrors[flavor] = msg
                    self.status = .error(msg)
                    return
                }
            } catch {
                try? FileManager.default.removeItem(at: location)
                clearResumeData(for: flavor)
                AppLogger.shared.log("❌ Model SHA256 verify failed (unreadable temp)")
                let msg = "Ошибка проверки модели (SHA256)"
                self.downloadTask = nil
                self.downloadingFlavor = nil
                self.flavorErrors[flavor] = msg
                self.status = .error(msg)
                return
            }
        }
        do {
            try FileManager.default.createDirectory(at: modelsDirectory, withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: targetPath.path) {
                try FileManager.default.removeItem(at: targetPath)
            }
            try FileManager.default.moveItem(at: location, to: targetPath)
            clearResumeData(for: flavor) // download finished successfully; resume state is no longer needed
            self.downloadTask = nil
            self.downloadingFlavor = nil
            self.flavorErrors[flavor] = nil
            self.status = .installed(path: targetPath.path)
        } catch {
            let msg = "Ошибка сохранения модели: \(error.localizedDescription)"
            self.downloadTask = nil
            self.downloadingFlavor = nil
            self.flavorErrors[flavor] = msg
            self.status = .error(msg)
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error = error else {
            downloadTask = nil
            downloadingFlavor = nil
            return
        }
        let flavor = downloadingFlavor ?? AppSettings.shared.whisperModelFlavor
        let nsError = error as NSError
        downloadTask = nil
        downloadingFlavor = nil
        activeDownloadSessionID = nil
        if nsError.code == NSURLErrorCancelled {
            // Cancel: keep resumeData if the session produced one, then drop
            // the stale progress state instead of showing a fake percentage.
            if let data = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                storeResumeData(data, for: flavor)
            }
            refreshStatus()
            if case .downloading = status {
                status = .notDownloaded
            }
        } else {
            if let data = nsError.userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
                storeResumeData(data, for: flavor)
                AppLogger.shared.log("⚠️ Model download interrupted; resumeData saved (\(data.count) bytes), can be continued")
                let msg = "Загрузка прервана — можно продолжить"
                flavorErrors[flavor] = msg
                self.status = .error(msg)
            } else {
                AppLogger.shared.log("⚠️ Model download failed (code \(nsError.code)) without resumeData")
                let msg = "Ошибка скачивания: \(error.localizedDescription)"
                flavorErrors[flavor] = msg
                self.status = .error(msg)
            }
        }
    }
}

// MARK: - Supporting actors & Range delegate

private actor ResolvedURLBox {
    private var url: URL
    init(url: URL) { self.url = url }
    func get() -> URL { url }
    func set(_ newURL: URL) { url = newURL }
}

private actor DownloadProgressTracker {
    private let totalBytes: Int64
    private var persistedBytes: Int64
    private var inFlightBytes: Int64 = 0
    private var lastReportedFraction: Double = -1
    private var lastReportTime: ContinuousClock.Instant?

    init(totalBytes: Int64, initialPersistedBytes: Int64) {
        self.totalBytes = totalBytes
        self.persistedBytes = initialPersistedBytes
    }

    func currentFraction() -> Double {
        ModelDownloadManager.progressFraction(completedBytes: persistedBytes + inFlightBytes, totalBytes: totalBytes)
    }

    func addInFlight(_ delta: Int64) -> Double? {
        inFlightBytes = max(0, inFlightBytes + delta)
        return throttledFraction()
    }

    func completeSegment(length: Int64, bufferedBytes: Int64) -> Double? {
        inFlightBytes = max(0, inFlightBytes - bufferedBytes)
        persistedBytes = min(totalBytes, persistedBytes + length)
        return throttledFraction(forceIfComplete: persistedBytes >= totalBytes)
    }

    private func throttledFraction(forceIfComplete: Bool = false) -> Double? {
        let fraction = currentFraction()
        if forceIfComplete {
            lastReportedFraction = fraction
            lastReportTime = .now
            return fraction
        }
        let deltaFraction = abs(fraction - lastReportedFraction)
        let elapsedOk = lastReportTime.map { $0.duration(to: .now) >= .milliseconds(150) } ?? true
        guard deltaFraction >= 0.0015 || elapsedOk else { return nil }
        lastReportedFraction = fraction
        lastReportTime = .now
        return fraction
    }
}

private actor PartFileStorage {
    private let metaURL: URL
    private let handle: FileHandle
    private var metadata: ModelDownloadManager.PartDownloadMetadata
    private var closed = false

    init(partURL: URL, metaURL: URL, totalBytes: Int64, chunkSize: Int64) throws {
        self.metaURL = metaURL

        if FileManager.default.fileExists(atPath: partURL.path),
           let existing = ModelDownloadManager.loadPartMetadata(from: metaURL),
           existing.totalBytes == totalBytes,
           existing.chunkSize == chunkSize,
           ModelDownloadManager.fileSize(at: partURL) == totalBytes {
            self.metadata = existing
            self.handle = try FileHandle(forUpdating: partURL)
        } else {
            try? FileManager.default.removeItem(at: partURL)
            try? FileManager.default.removeItem(at: metaURL)
            FileManager.default.createFile(atPath: partURL.path, contents: nil)
            let fileHandle = try FileHandle(forUpdating: partURL)
            try fileHandle.truncate(atOffset: UInt64(totalBytes))
            let freshMeta = ModelDownloadManager.PartDownloadMetadata(
                totalBytes: totalBytes,
                chunkSize: chunkSize,
                completedIndices: []
            )
            try ModelDownloadManager.persistPartMetadata(freshMeta, to: metaURL)
            self.handle = fileHandle
            self.metadata = freshMeta
        }
    }

    func currentMetadata() -> ModelDownloadManager.PartDownloadMetadata {
        metadata
    }

    func writeAndRecord(segment: ModelDownloadManager.SegmentRange, data: Data) throws {
        guard Int64(data.count) == segment.length else {
            throw NSError(domain: "SingAR.ModelDownload", code: -11, userInfo: [NSLocalizedDescriptionKey: "Segment size mismatch"])
        }
        try handle.seek(toOffset: UInt64(segment.start))
        try handle.write(contentsOf: data)
        metadata.completedIndices.insert(segment.index)
        try ModelDownloadManager.persistPartMetadata(metadata, to: metaURL)
    }

    func close() {
        guard !closed else { return }
        closed = true
        try? handle.synchronize()
        try? handle.close()
    }

    deinit {
        if !closed {
            try? handle.close()
        }
    }
}

private final class RangeTransferDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct TransferState {
        var response: HTTPURLResponse?
        var data: Data
        var reportedBytes: Int64 = 0
        var onBytesDelta: @Sendable (Int64) -> Void
        var continuation: CheckedContinuation<(HTTPURLResponse, Data), Error>
    }

    private let lock = NSLock()
    private var states: [Int: TransferState] = [:]
    private var preCancelledTaskIDs: Set<Int> = []

    func fetchRange(
        session: URLSession,
        request: URLRequest,
        expectedBytes: Int,
        onBytesDelta: @escaping @Sendable (Int64) -> Void
    ) async throws -> (HTTPURLResponse, Data) {
        let task = session.dataTask(with: request)
        let taskID = task.taskIdentifier

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                var buffer = Data()
                if expectedBytes > 0 { buffer.reserveCapacity(expectedBytes) }

                lock.lock()
                if Task.isCancelled || preCancelledTaskIDs.remove(taskID) != nil {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                states[taskID] = TransferState(
                    response: nil,
                    data: buffer,
                    onBytesDelta: onBytesDelta,
                    continuation: continuation
                )
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            lock.lock()
            if states[taskID] == nil {
                preCancelledTaskIDs.insert(taskID)
            }
            lock.unlock()
            task.cancel()
        }
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        lock.lock()
        if var state = states[dataTask.taskIdentifier] {
            state.response = response as? HTTPURLResponse
            states[dataTask.taskIdentifier] = state
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        var deltaCallback: (@Sendable (Int64) -> Void)?
        let count = Int64(data.count)
        lock.lock()
        if var state = states[dataTask.taskIdentifier] {
            state.data.append(data)
            state.reportedBytes += count
            states[dataTask.taskIdentifier] = state
            deltaCallback = state.onBytesDelta
        }
        lock.unlock()
        deltaCallback?(count)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        preCancelledTaskIDs.remove(task.taskIdentifier)
        let state = states.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        guard let state else { return }

        if let error {
            if state.reportedBytes > 0 {
                state.onBytesDelta(-state.reportedBytes)
            }
            let nsError = error as NSError
            if nsError.code == NSURLErrorCancelled || Task.isCancelled {
                state.continuation.resume(throwing: CancellationError())
            } else {
                state.continuation.resume(throwing: error)
            }
            return
        }

        guard let http = state.response else {
            if state.reportedBytes > 0 {
                state.onBytesDelta(-state.reportedBytes)
            }
            state.continuation.resume(throwing: NSError(domain: "SingAR.ModelDownload", code: -12, userInfo: [NSLocalizedDescriptionKey: "Missing HTTP response"]))
            return
        }
        state.continuation.resume(returning: (http, state.data))
    }
}
