import Foundation
import AppKit
import Darwin

/// Per-request decoding options for local `whisper-server` / `whisper-cli`.
struct WhisperInferenceOptions: Equatable, Sendable {
    var language: String
    var prompt: String
    var translate: Bool
    var useVAD: Bool = true
    var beamSize: Int = 3
    var bestOf: Int = 3
    var noSpeechThreshold: Double = 0.60
    var maxContext: Int = 0
}

/// Manages a warm, loopback-only (`127.0.0.1`) `whisper-server` subprocess so
/// Apple Silicon Metal shaders and model weights stay resident between dictations
/// (cutting typical local ASR latency from ~4.6 s cold-start down to <1 s).
///
/// Safety & resource guarantees:
/// - Binds strictly to `127.0.0.1` on an ephemeral free local port.
/// - Automatically unloads after `idleTimeoutSeconds` (5 min) of inactivity,
///   on Mac sleep (`NSWorkspace.willSleepNotification`), and on app termination.
/// - Persists the managed process metadata in `~/Library/Application Support/SingAR/whisper-server.pid`
///   (`0600`) and cleans up orphaned (`PPID == 1`) `whisper-server` instances on next launch
///   after force-quit, crash, or `.app` replacement.
/// - Seamlessly falls back to `whisper-cli` if `whisper-server` is missing or unhealthy.
final class LocalWhisperServerManager: @unchecked Sendable {
    static let shared = LocalWhisperServerManager()

    static let pidFileMarker = "singar-whisper-server"

    /// Default path for the managed `whisper-server` PID/metadata file
    /// (`~/Library/Application Support/SingAR/whisper-server.pid`).
    static var defaultPIDFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return appSupport
            .appendingPathComponent("SingAR", isDirectory: true)
            .appendingPathComponent("whisper-server.pid")
    }

    /// Metadata persisted while a managed `whisper-server` subprocess is running so a
    /// subsequent launch can safely identify and reclaim an orphaned (`PPID == 1`) process.
    struct ServerPIDRecord: Codable, Equatable, Sendable {
        let pid: Int32
        let executablePath: String
        let port: UInt16
        let parentPID: Int32
        let startedAt: TimeInterval
        let marker: String
    }

    /// Live process attributes fetched via Darwin `libproc` (`proc_pidinfo` + `proc_pidpath`).
    struct ProcessInspection: Equatable, Sendable {
        let executablePath: String
        let ppid: Int32
        let isZombie: Bool
    }

    /// Outcome returned by `cleanupOrphanedServer` (exposed for diagnostics and unit tests).
    enum OrphanCleanupResult: Equatable, Sendable {
        case noPIDFile
        case removedInvalidPIDFile
        case removedStalePIDFile(pid: Int32, reason: String)
        case terminatedOrphan(pid: Int32, signal: Int32)
    }

    private static let idleTimeoutSeconds: TimeInterval = 5 * 60
    private static let startupTimeoutSeconds: TimeInterval = 18.0
    private static let inferenceTimeoutSeconds: TimeInterval = 120.0
    private static let orphanGracePeriodSeconds: TimeInterval = 1.0

    private struct ServerConfig: Equatable, Sendable {
        let modelPath: String
        let vadModelPath: String?
    }

    private let lock = NSLock()
    private let pidFileLock = NSLock()
    private let pidFileURL: URL
    private var process: Process?
    private var activeConfig: ServerConfig?
    private var activePort: UInt16 = 0
    private var inFlightStartup: (config: ServerConfig, task: Task<UInt16?, Never>)?
    private var idleWorkItem: DispatchWorkItem?
    private let session: URLSession
    private var lifecycleObservers: [NSObjectProtocol] = []

    private init(pidFileURL: URL = LocalWhisperServerManager.defaultPIDFileURL) {
        self.pidFileURL = pidFileURL
        let config = URLSessionConfiguration.ephemeral
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForRequest = Self.inferenceTimeoutSeconds
        config.timeoutIntervalForResource = Self.inferenceTimeoutSeconds
        self.session = URLSession(configuration: config)

        let wsCenter = NSWorkspace.shared.notificationCenter
        lifecycleObservers.append(
            wsCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: nil) { [weak self] _ in
                self?.stop(reason: "system_sleep")
            }
        )
        lifecycleObservers.append(
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in
                self?.stop(reason: "app_terminate")
            }
        )
    }

    deinit {
        stop(reason: "deinit")
        for obs in lifecycleObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            NotificationCenter.default.removeObserver(obs)
        }
    }

    /// Finds the bundled or Homebrew `whisper-server` executable if available.
    static func findServerBinary() -> String? {
        let resourceURL = Bundle.main.resourceURL
        let candidates = [
            resourceURL?.appendingPathComponent("whisper/whisper-server").path,
            resourceURL?.appendingPathComponent("whisper-server").path,
            "/opt/homebrew/bin/whisper-server",
            "/usr/local/bin/whisper-server"
        ].compactMap { $0 }
        return candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) })
    }

    /// Fire-and-forget warm-up called when dictation starts in local Whisper mode,
    /// so model weights finish loading while the user is still speaking.
    func warmUpIfConfigured() {
        guard !AppLogger.isRunningTests else { return }
        guard AppSettings.shared.cloudModel == .localWhisperTurbo else { return }
        guard let modelPath = ModelDownloadManager.shared.activeModelPath else { return }
        guard Self.findServerBinary() != nil else { return }
        let vadPath = ModelDownloadManager.shared.vadModelPath
        let config = ServerConfig(modelPath: modelPath, vadModelPath: vadPath)

        Task.detached(priority: .utility) { [weak self] in
            _ = await self?.ensureRunning(config: config)
        }
    }

    /// Transcribes WAV bytes via the warm local `whisper-server`.
    /// Returns `nil` when `whisper-server` is unavailable or fails so the caller
    /// can transparently fall back to `whisper-cli`.
    func transcribe(
        audio: Data,
        modelPath: String,
        language: String,
        prompt: String,
        translate: Bool
    ) async -> Result<String, CloudASRError>? {
        await transcribe(
            audio: audio,
            modelPath: modelPath,
            options: WhisperInferenceOptions(language: language, prompt: prompt, translate: translate)
        )
    }

    /// Extended transcription entry point supporting per-request Silero VAD toggling,
    /// beam size, no-speech threshold, and context window control (used by both live
    /// finalization and History re-transcription).
    func transcribe(
        audio: Data,
        modelPath: String,
        options: WhisperInferenceOptions,
        vadModelPathOverride: String? = nil
    ) async -> Result<String, CloudASRError>? {
        guard !AppLogger.isRunningTests else { return nil }
        guard Self.findServerBinary() != nil else { return nil }
        let effectiveVADPath: String? = options.useVAD
            ? (vadModelPathOverride ?? ModelDownloadManager.shared.vadModelPath)
            : nil
        let config = ServerConfig(modelPath: modelPath, vadModelPath: effectiveVADPath)
        guard let port = await ensureRunning(config: config) else { return nil }

        guard let url = URL(string: "http://127.0.0.1:\(port)/inference") else { return nil }

        let boundary = "SingARWhisper-\(UUID().uuidString)"
        let body = Self.buildMultipartBody(
            boundary: boundary,
            wavData: audio,
            options: options
        )

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = Self.inferenceTimeoutSeconds
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = body

        let t0 = Date()
        do {
            try Task.checkCancellation()
            let (data, response) = try await session.data(for: req)
            try Task.checkCancellation()

            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                AppLogger.shared.logPipeline(
                    stage: "whisper_server",
                    code: "http_\(status)",
                    action: "fallback_cli",
                    reason: "unexpected_status"
                )
                stop(reason: "http_error_\(status)")
                return nil
            }

            scheduleIdleShutdown()
            let elapsed = Int(Date().timeIntervalSince(t0) * 1000)

            let rawText = Self.extractText(from: data) ?? ""
            let lines = rawText.split(separator: "\n")
                .map { CodeLexiconNormalizer.stripWhisperTimestamps(String($0)) }
                .filter { line in
                    !line.isEmpty && !CodeLexiconNormalizer.isHallucinationLine(line)
                }
            let joined = lines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if joined.isEmpty {
                AppLogger.shared.logPipeline(
                    stage: "whisper_server",
                    code: "empty_output",
                    action: "empty_result",
                    reason: "vad=\(effectiveVADPath != nil) elapsed_ms=\(elapsed)"
                )
                return .failure(.emptySpeech)
            }

            let customTerms = AppSettings.shared.parsedGlossaryTerms
            let normalized = CodeLexiconNormalizer.normalize(joined, customTerms: customTerms)
            if normalized.isEmpty {
                AppLogger.shared.logPipeline(
                    stage: "whisper_server",
                    code: "hallucination_only",
                    action: "empty_result",
                    reason: "normalized_empty raw_len=\(joined.count) elapsed_ms=\(elapsed)"
                )
                return .failure(.emptySpeech)
            }

            AppLogger.shared.log("✅ localWhisper(warm): ok (\(elapsed)ms, vad=\(effectiveVADPath != nil), bs=\(options.beamSize), rawLen=\(joined.count), outLen=\(normalized.count))")
            return .success(normalized)
        } catch is CancellationError {
            return .failure(.cancelled)
        } catch let urlErr as URLError where urlErr.code == .cancelled {
            return .failure(.cancelled)
        } catch {
            AppLogger.shared.logPipeline(
                stage: "whisper_server",
                code: "request_failed",
                action: "fallback_cli",
                reason: AppLogger.sanitizedError(error)
            )
            stop(reason: "request_failed")
            return nil
        }
    }

    /// Checks `whisper-server.pid` on launch and gracefully terminates any orphaned
    /// (`PPID == 1`) `whisper-server` left behind by a force-quit, crash, or `.app` update.
    /// Must be invoked after `SingleInstanceGuard.shared.acquire()` succeeds.
    @discardableResult
    func cleanupOrphanedServerOnLaunch() -> OrphanCleanupResult {
        guard !AppLogger.isRunningTests else { return .noPIDFile }
        pidFileLock.lock()
        defer { pidFileLock.unlock() }
        return Self.cleanupOrphanedServer(pidFileURL: pidFileURL)
    }

    func stop(reason: String = "manual") {
        lock.lock()
        idleWorkItem?.cancel()
        idleWorkItem = nil
        let startupTask = inFlightStartup?.task
        inFlightStartup = nil
        let proc = process
        process = nil
        activeConfig = nil
        activePort = 0
        lock.unlock()

        startupTask?.cancel()
        guard let proc else { return }
        let pid = proc.processIdentifier
        if proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(1.0)
            while proc.isRunning && Date() < deadline {
                usleep(20_000)
            }
            if proc.isRunning {
                _ = kill(pid, SIGKILL)
            }
        }
        pidFileLock.lock()
        Self.removePIDFile(at: pidFileURL, expectedPID: pid)
        pidFileLock.unlock()
        AppLogger.shared.log("🛑 whisper-server stopped (reason=\(reason))")
    }

    // MARK: - Server Lifecycle

    private enum SnapshotState {
        case running(UInt16)
        case awaitingStartup(Task<UInt16?, Never>)
        case needsCleanupAndLaunch
        case needsLaunch
    }

    private func runningPortSnapshot(for config: ServerConfig) -> SnapshotState {
        lock.lock()
        defer { lock.unlock() }
        if let startup = inFlightStartup, startup.config == config {
            return .awaitingStartup(startup.task)
        }
        if let proc = process, proc.isRunning, activeConfig == config, activePort != 0 {
            return .running(activePort)
        }
        return (process != nil || inFlightStartup != nil) ? .needsCleanupAndLaunch : .needsLaunch
    }

    private func registerProcess(
        _ proc: Process,
        config: ServerConfig,
        port: UInt16,
        pidRecord: ServerPIDRecord
    ) {
        lock.lock()
        process = proc
        activeConfig = config
        activePort = port
        pidFileLock.lock()
        Self.writePIDRecord(pidRecord, to: pidFileURL)
        pidFileLock.unlock()
        lock.unlock()
    }

    private func ensureRunning(config: ServerConfig) async -> UInt16? {
        switch runningPortSnapshot(for: config) {
        case .awaitingStartup(let existingTask):
            // Warm-up already loading weights/shaders for this config — wait for it
            // instead of treating a still-loading server as unhealthy and killing it.
            return await existingTask.value
        case .running(let port):
            scheduleIdleShutdown()
            if await isHealthy(port: port) {
                return port
            }
            stop(reason: "unhealthy")
        case .needsCleanupAndLaunch:
            stop(reason: "config_changed_or_exited")
        case .needsLaunch:
            break
        }

        let startupTask = Task<UInt16?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.launchAndWaitUntilHealthy(config: config)
        }
        setInFlightStartup(config: config, task: startupTask)
        let port = await startupTask.value
        clearInFlightStartup(ifSameAs: startupTask)
        return port
    }

    private func setInFlightStartup(config: ServerConfig, task: Task<UInt16?, Never>) {
        lock.lock()
        inFlightStartup = (config, task)
        lock.unlock()
    }

    private func clearInFlightStartup(ifSameAs task: Task<UInt16?, Never>) {
        lock.lock()
        if inFlightStartup?.task == task {
            inFlightStartup = nil
        }
        lock.unlock()
    }

    private func launchAndWaitUntilHealthy(config: ServerConfig) async -> UInt16? {
        guard let serverBin = Self.findServerBinary() else { return nil }
        guard let port = Self.allocateLoopbackPort() else { return nil }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        let binDir = URL(fileURLWithPath: serverBin).deletingLastPathComponent()
        if let resourceURL = Bundle.main.resourceURL, binDir.path.hasPrefix(resourceURL.path) {
            // Bundled libggml loads backend plugins from @executable_path (binDir).
            // Clear GGML_BACKEND_PATH (which expects a single .so file, not a directory)
            // so external environment overrides cannot inject a conflicting backend/libomp.
            var env = ProcessInfo.processInfo.environment
            env.removeValue(forKey: "GGML_BACKEND_PATH")
            proc.environment = env
        }
        proc.arguments = Self.buildServerArguments(
            modelPath: config.modelPath,
            port: port,
            vadModelPath: config.vadModelPath
        )
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        let pidURL = self.pidFileURL
        let fileLock = self.pidFileLock
        proc.terminationHandler = { terminated in
            fileLock.lock()
            Self.removePIDFile(at: pidURL, expectedPID: terminated.processIdentifier)
            fileLock.unlock()
        }

        if Task.isCancelled {
            return nil
        }

        do {
            try proc.run()
        } catch {
            AppLogger.shared.logPipeline(
                stage: "whisper_server",
                code: "launch_failed",
                action: "fallback_cli",
                reason: AppLogger.sanitizedError(error)
            )
            return nil
        }

        let pidRecord = ServerPIDRecord(
            pid: proc.processIdentifier,
            executablePath: serverBin,
            port: port,
            parentPID: getpid(),
            startedAt: Date().timeIntervalSince1970,
            marker: Self.pidFileMarker
        )
        registerProcess(proc, config: config, port: port, pidRecord: pidRecord)

        let startTime = Date()
        let deadline = startTime.addingTimeInterval(Self.startupTimeoutSeconds)
        while Date() < deadline {
            if Task.isCancelled {
                stop(reason: "startup_cancelled")
                return nil
            }
            if !proc.isRunning {
                stop(reason: "exited_during_startup")
                return nil
            }
            if await isHealthy(port: port) {
                let elapsedMs = Int(Date().timeIntervalSince(startTime) * 1000)
                AppLogger.shared.log("🔥 whisper-server warm on 127.0.0.1:\(port) (vad=\(config.vadModelPath != nil), \(elapsedMs)ms)")
                scheduleIdleShutdown()
                return port
            }
            try? await Task.sleep(nanoseconds: 120_000_000)
        }

        AppLogger.shared.logPipeline(
            stage: "whisper_server",
            code: "startup_timeout",
            action: "fallback_cli",
            reason: "port=\(port)"
        )
        stop(reason: "startup_timeout")
        return nil
    }

    private func isHealthy(port: UInt16) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/health") else { return false }
        var req = URLRequest(url: url)
        req.timeoutInterval = 1.0
        do {
            let (_, resp) = try await session.data(for: req)
            return (resp as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }

    private func scheduleIdleShutdown() {
        lock.lock()
        idleWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.stop(reason: "idle_timeout")
        }
        idleWorkItem = item
        lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + Self.idleTimeoutSeconds,
            execute: item
        )
    }

    // MARK: - Pure Helpers (Unit-Testable)

    static func buildServerArguments(
        modelPath: String,
        port: UInt16,
        vadModelPath: String? = nil
    ) -> [String] {
        var args = [
            "-m", modelPath,
            "--host", "127.0.0.1",
            "--port", String(port),
            "-mc", "0",
            "-bs", "3",
            "-bo", "3",
            "--suppress-nst",
            "-nth", "0.60"
        ]
        if let vadModelPath, !vadModelPath.isEmpty {
            args.append(contentsOf: [
                "--vad",
                "--vad-model", vadModelPath,
                "-vt", "0.45",
                "-vspd", "200",
                "-vsd", "300",
                "-vmsd", "25",
                "-vp", "150"
            ])
        }
        return args
    }

    static func buildMultipartBody(
        boundary: String,
        wavData: Data,
        language: String,
        prompt: String,
        translate: Bool
    ) -> Data {
        buildMultipartBody(
            boundary: boundary,
            wavData: wavData,
            options: WhisperInferenceOptions(language: language, prompt: prompt, translate: translate)
        )
    }

    static func buildMultipartBody(
        boundary: String,
        wavData: Data,
        options: WhisperInferenceOptions
    ) -> Data {
        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }

        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(wavData)
        body.append(Data("\r\n".utf8))

        appendField("response_format", "json")
        appendField("language", options.language)
        appendField("temperature", "0.0")
        appendField("temperature_inc", "0.2")
        appendField("no_timestamps", "false")
        appendField("suppress_nst", "true")
        appendField("max_context", String(options.maxContext))
        appendField("beam_size", String(options.beamSize))
        appendField("best_of", String(options.bestOf))
        appendField("no_speech_thold", String(format: "%.2f", options.noSpeechThreshold))
        appendField("entropy_thold", "2.40")
        appendField("logprob_thold", "-1.00")
        if options.translate {
            appendField("translate", "true")
        }
        if !options.prompt.isEmpty {
            appendField("prompt", options.prompt)
        }

        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }

    static func extractText(from data: Data) -> String? {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let text = json["text"] as? String {
            return text
        }
        return String(data: data, encoding: .utf8)
    }

    private static func allocateLoopbackPort() -> UInt16? {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        defer { close(sock) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                bind(sock, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else { return nil }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                getsockname(sock, sockPtr, &len)
            }
        }
        guard nameResult == 0 else { return nil }
        return UInt16(bigEndian: boundAddr.sin_port)
    }

    // MARK: - Orphan Process Protection & PID File (Unit-Testable)

    static func encodePIDRecord(_ record: ServerPIDRecord) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(record)
    }

    static func parsePIDRecord(from data: Data) -> ServerPIDRecord? {
        guard let record = try? JSONDecoder().decode(ServerPIDRecord.self, from: data),
              record.pid > 1,
              record.marker == Self.pidFileMarker,
              !record.executablePath.isEmpty else {
            return nil
        }
        return record
    }

    static func writePIDRecord(_ record: ServerPIDRecord, to url: URL) {
        guard let data = encodePIDRecord(record) else { return }
        let dir = url.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        do {
            try data.write(to: url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            AppLogger.shared.logPipeline(
                stage: "whisper_server",
                code: "pid_write_failed",
                action: "continue",
                reason: AppLogger.sanitizedError(error)
            )
        }
    }

    static func removePIDFile(at url: URL, expectedPID: Int32? = nil) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return }
        if let expectedPID,
           let data = try? Data(contentsOf: url),
           let record = parsePIDRecord(from: data),
           record.pid != expectedPID {
            return
        }
        try? fm.removeItem(at: url)
    }

    static func isWhisperServerExecutablePath(_ path: String) -> Bool {
        guard !path.isEmpty else { return false }
        return URL(fileURLWithPath: path).lastPathComponent == "whisper-server"
    }

    /// Queries Darwin `libproc` for executable path (`proc_pidpath`) and parent PID (`PROC_PIDTBSDINFO`).
    static func inspectProcess(pid: Int32) -> ProcessInspection? {
        guard pid > 1 else { return nil }

        var bsdInfo = proc_bsdinfo()
        let expectedSize = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let infoResult = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, expectedSize)
        guard infoResult == expectedSize else { return nil }

        var pathBuffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let pathLen = proc_pidpath(pid, &pathBuffer, UInt32(pathBuffer.count))
        guard pathLen > 0 else { return nil }
        let pathBytes = pathBuffer.prefix(Int(pathLen)).map { UInt8(bitPattern: $0) }
        let executablePath = String(decoding: pathBytes, as: UTF8.self)

        return ProcessInspection(
            executablePath: executablePath,
            ppid: Int32(bsdInfo.pbi_ppid),
            isZombie: Int32(bsdInfo.pbi_status) == SZOMB
        )
    }

    @discardableResult
    static func cleanupOrphanedServer(
        pidFileURL: URL,
        gracePeriodSeconds: TimeInterval = LocalWhisperServerManager.orphanGracePeriodSeconds,
        pollIntervalMicroseconds: useconds_t = 20_000,
        currentPID: Int32 = getpid(),
        inspectProcess: (Int32) -> ProcessInspection? = LocalWhisperServerManager.inspectProcess(pid:),
        sendSignal: (Int32, Int32) -> Int32 = { pid, sig in kill(pid, sig) }
    ) -> OrphanCleanupResult {
        guard FileManager.default.fileExists(atPath: pidFileURL.path) else {
            return .noPIDFile
        }

        guard let data = try? Data(contentsOf: pidFileURL),
              let record = parsePIDRecord(from: data) else {
            removePIDFile(at: pidFileURL)
            AppLogger.shared.logPipeline(
                stage: "whisper_server",
                action: "stale_pid_removed",
                reason: "invalid_or_corrupt_pid_file"
            )
            return .removedInvalidPIDFile
        }

        if record.pid == currentPID {
            removePIDFile(at: pidFileURL, expectedPID: record.pid)
            AppLogger.shared.logPipeline(
                stage: "whisper_server",
                action: "stale_pid_removed",
                reason: "pid=\(record.pid) detail=matches_current_pid"
            )
            return .removedStalePIDFile(pid: record.pid, reason: "matches_current_pid")
        }

        guard let inspection = inspectProcess(record.pid), !inspection.isZombie else {
            removePIDFile(at: pidFileURL, expectedPID: record.pid)
            AppLogger.shared.logPipeline(
                stage: "whisper_server",
                action: "stale_pid_removed",
                reason: "pid=\(record.pid) detail=not_running"
            )
            return .removedStalePIDFile(pid: record.pid, reason: "not_running")
        }

        guard isWhisperServerExecutablePath(inspection.executablePath) else {
            removePIDFile(at: pidFileURL, expectedPID: record.pid)
            AppLogger.shared.logPipeline(
                stage: "whisper_server",
                action: "stale_pid_removed",
                reason: "pid=\(record.pid) detail=not_whisper_server"
            )
            return .removedStalePIDFile(pid: record.pid, reason: "not_whisper_server")
        }

        guard inspection.ppid == 1 else {
            removePIDFile(at: pidFileURL, expectedPID: record.pid)
            AppLogger.shared.logPipeline(
                stage: "whisper_server",
                action: "stale_pid_removed",
                reason: "pid=\(record.pid) detail=not_orphaned ppid=\(inspection.ppid)"
            )
            return .removedStalePIDFile(pid: record.pid, reason: "not_orphaned")
        }

        AppLogger.shared.log("🧹 Orphaned whisper-server detected on launch (pid=\(record.pid), ppid=1, port=\(record.port)) — sending SIGTERM")
        let t0 = Date()
        let termResult = sendSignal(record.pid, SIGTERM)
        if termResult != 0 {
            let err = errno
            removePIDFile(at: pidFileURL, expectedPID: record.pid)
            let detail = (err == ESRCH) ? "exited_before_sigterm" : "sigterm_failed_errno_\(err)"
            AppLogger.shared.logPipeline(
                stage: "whisper_server",
                code: err == ESRCH ? nil : "orphan_signal_failed",
                action: "stale_pid_removed",
                reason: "pid=\(record.pid) detail=\(detail)"
            )
            return .removedStalePIDFile(pid: record.pid, reason: detail)
        }

        func isStillOrphanedWhisperServer(_ pid: Int32) -> Bool {
            guard let current = inspectProcess(pid),
                  !current.isZombie,
                  isWhisperServerExecutablePath(current.executablePath),
                  current.ppid == 1 else {
                return false
            }
            return true
        }

        let deadline = Date().addingTimeInterval(max(0, gracePeriodSeconds))
        var stillAlive = true
        while Date() < deadline {
            if !isStillOrphanedWhisperServer(record.pid) {
                stillAlive = false
                break
            }
            usleep(pollIntervalMicroseconds)
        }
        if stillAlive {
            stillAlive = isStillOrphanedWhisperServer(record.pid)
        }

        let elapsedMs = Int(Date().timeIntervalSince(t0) * 1000)
        if stillAlive {
            _ = sendSignal(record.pid, SIGKILL)
            removePIDFile(at: pidFileURL, expectedPID: record.pid)
            AppLogger.shared.log("⚠️ Orphaned whisper-server did not exit within \(Int(gracePeriodSeconds * 1000))ms — sent SIGKILL (pid=\(record.pid), \(elapsedMs)ms)")
            AppLogger.shared.logPipeline(
                stage: "whisper_server",
                code: "orphan_sigkill",
                action: "orphan_killed",
                reason: "pid=\(record.pid) signal=SIGKILL elapsed_ms=\(elapsedMs)"
            )
            return .terminatedOrphan(pid: record.pid, signal: SIGKILL)
        } else {
            removePIDFile(at: pidFileURL, expectedPID: record.pid)
            AppLogger.shared.log("✅ Orphaned whisper-server terminated cleanly via SIGTERM (pid=\(record.pid), \(elapsedMs)ms)")
            AppLogger.shared.logPipeline(
                stage: "whisper_server",
                action: "orphan_killed",
                reason: "pid=\(record.pid) signal=SIGTERM elapsed_ms=\(elapsedMs)"
            )
            return .terminatedOrphan(pid: record.pid, signal: SIGTERM)
        }
    }
}
