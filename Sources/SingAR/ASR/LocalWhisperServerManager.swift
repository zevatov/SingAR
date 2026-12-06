import Foundation
import AppKit
import Darwin

/// Manages a warm, loopback-only (`127.0.0.1`) `whisper-server` subprocess so
/// Apple Silicon Metal shaders and model weights stay resident between dictations
/// (cutting typical local ASR latency from ~4.6 s cold-start down to <1 s).
///
/// Safety & resource guarantees:
/// - Binds strictly to `127.0.0.1` on an ephemeral free local port.
/// - Automatically unloads after `idleTimeoutSeconds` (5 min) of inactivity,
///   on Mac sleep (`NSWorkspace.willSleepNotification`), and on app termination.
/// - Seamlessly falls back to `whisper-cli` if `whisper-server` is missing or unhealthy.
final class LocalWhisperServerManager {
    static let shared = LocalWhisperServerManager()

    private static let idleTimeoutSeconds: TimeInterval = 5 * 60
    private static let startupTimeoutSeconds: TimeInterval = 18.0
    private static let inferenceTimeoutSeconds: TimeInterval = 120.0

    private let lock = NSLock()
    private var process: Process?
    private var activeModelPath: String?
    private var activePort: UInt16 = 0
    private var inFlightStartup: (modelPath: String, task: Task<UInt16?, Never>)?
    private var idleWorkItem: DispatchWorkItem?
    private let session: URLSession
    private var lifecycleObservers: [NSObjectProtocol] = []

    private init() {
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

        Task.detached(priority: .utility) { [weak self] in
            _ = await self?.ensureRunning(modelPath: modelPath)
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
        guard !AppLogger.isRunningTests else { return nil }
        guard Self.findServerBinary() != nil else { return nil }
        guard let port = await ensureRunning(modelPath: modelPath) else { return nil }

        guard let url = URL(string: "http://127.0.0.1:\(port)/inference") else { return nil }

        let boundary = "SingARWhisper-\(UUID().uuidString)"
        let body = Self.buildMultipartBody(
            boundary: boundary,
            wavData: audio,
            language: language,
            prompt: prompt,
            translate: translate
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
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { line in
                    !line.isEmpty && !CodeLexiconNormalizer.isHallucinationLine(line)
                }
            let joined = lines.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if joined.isEmpty {
                AppLogger.shared.logPipeline(
                    stage: "whisper_server",
                    code: "empty_output",
                    action: "empty_result",
                    reason: "elapsed_ms=\(elapsed)"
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

            AppLogger.shared.log("✅ localWhisper(warm): ok (\(elapsed)ms, rawLen=\(joined.count), outLen=\(normalized.count))")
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

    func stop(reason: String = "manual") {
        lock.lock()
        idleWorkItem?.cancel()
        idleWorkItem = nil
        let startupTask = inFlightStartup?.task
        inFlightStartup = nil
        let proc = process
        process = nil
        activeModelPath = nil
        activePort = 0
        lock.unlock()

        startupTask?.cancel()
        guard let proc else { return }
        if proc.isRunning {
            proc.terminate()
            let deadline = Date().addingTimeInterval(1.0)
            while proc.isRunning && Date() < deadline {
                usleep(20_000)
            }
            if proc.isRunning {
                _ = kill(proc.processIdentifier, SIGKILL)
            }
        }
        AppLogger.shared.log("🛑 whisper-server stopped (reason=\(reason))")
    }

    // MARK: - Server Lifecycle

    private enum SnapshotState {
        case running(UInt16)
        case awaitingStartup(Task<UInt16?, Never>)
        case needsCleanupAndLaunch
        case needsLaunch
    }

    private func runningPortSnapshot(for modelPath: String) -> SnapshotState {
        lock.lock()
        defer { lock.unlock() }
        if let startup = inFlightStartup, startup.modelPath == modelPath {
            return .awaitingStartup(startup.task)
        }
        if let proc = process, proc.isRunning, activeModelPath == modelPath, activePort != 0 {
            return .running(activePort)
        }
        return (process != nil || inFlightStartup != nil) ? .needsCleanupAndLaunch : .needsLaunch
    }

    private func registerProcess(_ proc: Process, modelPath: String, port: UInt16) {
        lock.lock()
        process = proc
        activeModelPath = modelPath
        activePort = port
        lock.unlock()
    }

    private func ensureRunning(modelPath: String) async -> UInt16? {
        switch runningPortSnapshot(for: modelPath) {
        case .awaitingStartup(let existingTask):
            // Warm-up already loading weights/shaders for this model — wait for it
            // instead of treating a still-loading server as unhealthy and killing it.
            return await existingTask.value
        case .running(let port):
            scheduleIdleShutdown()
            if await isHealthy(port: port) {
                return port
            }
            stop(reason: "unhealthy")
        case .needsCleanupAndLaunch:
            stop(reason: "model_changed_or_exited")
        case .needsLaunch:
            break
        }

        let startupTask = Task<UInt16?, Never> { [weak self] in
            guard let self else { return nil }
            return await self.launchAndWaitUntilHealthy(modelPath: modelPath)
        }
        setInFlightStartup(modelPath: modelPath, task: startupTask)
        let port = await startupTask.value
        clearInFlightStartup(ifSameAs: startupTask)
        return port
    }

    private func setInFlightStartup(modelPath: String, task: Task<UInt16?, Never>) {
        lock.lock()
        inFlightStartup = (modelPath, task)
        lock.unlock()
    }

    private func clearInFlightStartup(ifSameAs task: Task<UInt16?, Never>) {
        lock.lock()
        if inFlightStartup?.task == task {
            inFlightStartup = nil
        }
        lock.unlock()
    }

    private func launchAndWaitUntilHealthy(modelPath: String) async -> UInt16? {
        guard let serverBin = Self.findServerBinary() else { return nil }
        guard let port = Self.allocateLoopbackPort() else { return nil }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: serverBin)
        let binDir = URL(fileURLWithPath: serverBin).deletingLastPathComponent()
        if let resourceURL = Bundle.main.resourceURL, binDir.path.hasPrefix(resourceURL.path) {
            var env = ProcessInfo.processInfo.environment
            env["GGML_BACKEND_PATH"] = binDir.path
            proc.environment = env
        }
        proc.arguments = Self.buildServerArguments(modelPath: modelPath, port: port)
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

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

        registerProcess(proc, modelPath: modelPath, port: port)

        let startTime = Date()
        let deadline = startTime.addingTimeInterval(Self.startupTimeoutSeconds)
        while Date() < deadline {
            if Task.isCancelled {
                return nil
            }
            if !proc.isRunning {
                stop(reason: "exited_during_startup")
                return nil
            }
            if await isHealthy(port: port) {
                let elapsedMs = Int(Date().timeIntervalSince(startTime) * 1000)
                AppLogger.shared.log("🔥 whisper-server warm on 127.0.0.1:\(port) (\(elapsedMs)ms)")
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

    static func buildServerArguments(modelPath: String, port: UInt16) -> [String] {
        [
            "-m", modelPath,
            "--host", "127.0.0.1",
            "--port", String(port),
            "-mc", "64",
            "-nt",
            "--suppress-nst",
            "-nth", "0.65"
        ]
    }

    static func buildMultipartBody(
        boundary: String,
        wavData: Data,
        language: String,
        prompt: String,
        translate: Bool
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
        appendField("language", language)
        appendField("temperature", "0.0")
        appendField("temperature_inc", "0.2")
        appendField("no_timestamps", "true")
        appendField("suppress_nst", "true")
        appendField("no_speech_thold", "0.65")
        if translate {
            appendField("translate", "true")
        }
        if !prompt.isEmpty {
            appendField("prompt", prompt)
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
}
