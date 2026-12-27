import AVFoundation
import CoreAudio

/// Captures microphone audio via AVAudioEngine and delivers 16 kHz mono
/// Float32 PCM buffers to a callback — the format SFSpeechRecognizer and the
/// cloud WAV path both consume directly.
final class AudioRecorder {

    private var engine = AVAudioEngine()
    /// Этап 2: fail-closed без force-unwrap (было `!` на 16 кГц mono).
    /// Nil возможен только на битой аудиоподсистеме — старт тогда отказывает
    /// с логом вместо краша.
    private let targetFormat: AVAudioFormat? = AVAudioFormat(
        commonFormat: .pcmFormatFloat32,
        sampleRate: 16_000, channels: 1, interleaved: false
    )

    private var onBuffer: ((AVAudioPCMBuffer) -> Void)?

    /// PRE-DMG-FIX-CAP: one-shot handler fired on the MAIN queue the first
    /// time a session crosses the local capture budget (never on the realtime
    /// tap thread — the engine must not be controlled from audio callbacks).
    /// Generation-scoped by the controller; cleared in `stop()`.
    var onCaptureLimitReached: (() -> Void)?
    private var converter: AVAudioConverter?
    private var isRunning = false
    private var configChangeObserver: NSObjectProtocol?

    deinit {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
        // Этап 2: safety — tap не должен пережить рекордер (idempotent).
        engine.inputNode.removeTap(onBus: 0)
    }

    @discardableResult
    func start(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) -> Bool {
        guard !isRunning else { return true }
        // Этап 2: fail-closed без force-unwrap вместо краша на битой подсистеме.
        guard targetFormat != nil else {
            AppLogger.shared.log("❌ AudioRecorder.start refused: targetFormat nil (audio subsystem)")
            return false
        }
        // Reset captured audio for the cloud pass: without this, buffers from
        // every previous dictation accumulate across sessions, so the cloud
        // pass would transcribe a concatenation of all past dictations and
        // return stale text (the "erases and inserts past messages" bug).
        // Safe to clear on every fresh start: stopDictation snapshots
        // capturedBuffers synchronously BEFORE its async finalize, so the
        // stopped session's cloud pass already holds its own immutable copy
        // and is unaffected by this clear.
        clearCapturedBuffers()
        self.onBuffer = onBuffer
        return startEngineGraph()
    }

    private func startEngineGraph() -> Bool {
        guard let targetFormat else { return false }

        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }

        // Tear down any previous AVAudioEngine graph and allocate a clean instance
        // so CoreAudio device changes / ProcessTap / Firefox aggregates never leave
        // stale AUHAL units throwing -10877 or streaming silent frames.
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine.reset()
        engine = AVAudioEngine()

        let inputNode = engine.inputNode
        let inputFormat = inputNode.outputFormat(forBus: 0)
        guard inputFormat.channelCount > 0, inputFormat.sampleRate > 0 else {
            AppLogger.shared.log("❌ AudioRecorder.start refused: invalid inputFormat sr=\(inputFormat.sampleRate) ch=\(inputFormat.channelCount) device=\(Self.defaultInputDeviceName())")
            self.onBuffer = nil
            onCaptureLimitReached = nil
            return false
        }

        // Always downmix multi-channel inputs (e.g. 3-ch MacBook Pro mic array during
        // WebRTC/Telemost calls) to 1-ch Float32 before sample-rate conversion so
        // AVAudioConverter never outputs silent zero frames on exotic channel layouts.
        guard let monoInputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: inputFormat.sampleRate,
            channels: 1,
            interleaved: false
        ) else {
            AppLogger.shared.log("❌ AudioRecorder.start refused: monoInputFormat nil for sr=\(inputFormat.sampleRate)")
            self.onBuffer = nil
            onCaptureLimitReached = nil
            return false
        }

        guard let audioConverter = AVAudioConverter(from: monoInputFormat, to: targetFormat) else {
            AppLogger.shared.log("❌ AudioRecorder.start refused: AVAudioConverter nil for sr=\(inputFormat.sampleRate) ch=\(inputFormat.channelCount)")
            self.onBuffer = nil
            onCaptureLimitReached = nil
            return false
        }
        converter = audioConverter

        let deviceName = Self.defaultInputDeviceName()
        AppLogger.shared.log("🎤 Audio input: device=\(deviceName) sr=\(Int(inputFormat.sampleRate)) ch=\(inputFormat.channelCount)")

        // 1024 frames (~21 ms at 48 kHz -> ~46 buffers/sec) drives a fluid HUD waveform
        // without changing VAD/capture accounting (which are frame-accurate).
        inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] buffer, _ in
            self?.resample(buffer)
        }

        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isRunning else { return }
            AppLogger.shared.log("⚠️ AudioRecorder: AVAudioEngine configuration changed — recovering tap without losing buffer")
            self.isRunning = false
            _ = self.startEngineGraph()
        }

        engine.prepare()
        do {
            try engine.start()
            isRunning = true
            NSLog("[SingAR] 🎤 AVAudioEngine started — capturing mic")
            return true
        } catch {
            // Этап 2: ветка ошибки старта снимает tap и чистит колбэк —
            // иначе tap висит без running-движка и льёт в resample/onBuffer.
            AppLogger.shared.log("❌ AVAudioEngine start failed: \(AppLogger.sanitizedError(error))")
            if let obs = configChangeObserver {
                NotificationCenter.default.removeObserver(obs)
                configChangeObserver = nil
            }
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
            isRunning = false
            self.onBuffer = nil
            onCaptureLimitReached = nil
            converter = nil
            return false
        }
    }

    func stop() {
        guard isRunning else { return }
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        engine.reset()
        isRunning = false
        converter = nil
        onBuffer = nil
        onCaptureLimitReached = nil
    }

    private static func defaultInputDeviceName() -> String {
        var devID = AudioObjectID(kAudioObjectUnknown)
        var devSize = UInt32(MemoryLayout<AudioObjectID>.size)
        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &devAddr, 0, nil, &devSize, &devID) == noErr,
              devID != AudioObjectID(kAudioObjectUnknown) else {
            return "unknown"
        }
        var name: CFString = "" as CFString
        var nameSize = UInt32(MemoryLayout<CFString>.size)
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = withUnsafeMutablePointer(to: &name) { ptr in
            AudioObjectGetPropertyData(devID, &nameAddr, 0, nil, &nameSize, ptr)
        }
        return status == noErr ? (name as String) : "id=\(devID)"
    }

    /// All captured PCM since start, for the final ASR pass (thread-safe).
    /// Bounded to EXACTLY `maxCapturedFrames`: a boundary buffer is trimmed
    /// frame-wise, and the live feed stops at the same edge (the controller's
    /// one-shot auto-finalize takes over from there).
    private var _capturedBuffers: [AVAudioPCMBuffer] = []
    private let bufferLock = NSLock()

    // Local capture safety budget: 10 minutes of 16 kHz mono Float32 (the
    // known target format) ≈ 9.6M frames ≈ 38 MB. Exact in frames, no byte
    // estimation needed. This is a LOCAL memory-safety budget, NOT a confirmed
    // upstream/API limit. Internal for offline regression tests.
    static let maxCapturedFrames = 10 * 60 * 16_000
    private var _capturedFrames = 0
    private var _droppedFrames = 0
    private var _limitLogged = false

    /// Minimal non-breaking signal upward: true once the capture cap was hit
    /// and in-memory accumulation stopped (stays true until next `start`).
    var didReachCaptureLimit: Bool {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return _limitLogged
    }

    var capturedBuffers: [AVAudioPCMBuffer] {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        return _capturedBuffers
    }

    func clearCapturedBuffers() {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        _capturedBuffers.removeAll()
        _capturedFrames = 0
        _droppedFrames = 0
        _limitLogged = false
    }

    /// Downmixes multi-channel input (e.g. 3-ch MacBook Pro mic array when WebRTC/Telemost
    /// activates beamforming) into a clean 1-channel Float32 buffer by averaging only active
    /// non-zero channels. Passes already-mono Float32 non-interleaved buffers through untouched.
    static func extractMonoBuffer(from input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let frames = Int(input.frameLength)
        guard frames > 0 else { return nil }
        let chCount = Int(input.format.channelCount)
        guard chCount > 0 else { return nil }

        if chCount == 1,
           input.format.commonFormat == .pcmFormatFloat32,
           !input.format.isInterleaved {
            return input
        }

        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: input.format.sampleRate,
            channels: 1,
            interleaved: false
        ),
        let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: input.frameLength),
        let dst = mono.floatChannelData?[0] else {
            return nil
        }
        mono.frameLength = input.frameLength

        if input.format.commonFormat == .pcmFormatFloat32, !input.format.isInterleaved,
           let channels = input.floatChannelData {
            var activeChannels: [Int] = []
            activeChannels.reserveCapacity(chCount)
            for ch in 0..<chCount {
                let ptr = channels[ch]
                var peak: Float = 0
                for i in 0..<frames {
                    let v = abs(ptr[i])
                    if v > peak { peak = v }
                }
                if peak > 1e-6 {
                    activeChannels.append(ch)
                }
            }
            if activeChannels.isEmpty {
                memset(dst, 0, MemoryLayout<Float>.size * frames)
                return mono
            }
            let scale = 1.0 / Float(activeChannels.count)
            for i in 0..<frames {
                var sum: Float = 0
                for ch in activeChannels {
                    sum += channels[ch][i]
                }
                dst[i] = max(-1.0, min(1.0, sum * scale))
            }
            return mono
        }

        // Interleaved Float32 fallback
        if input.format.commonFormat == .pcmFormatFloat32, input.format.isInterleaved {
            let abl = input.audioBufferList.pointee
            guard abl.mNumberBuffers >= 1, let rawData = abl.mBuffers.mData else { return nil }
            let samples = rawData.assumingMemoryBound(to: Float.self)
            var activeChannels: [Int] = []
            for ch in 0..<chCount {
                var peak: Float = 0
                for i in 0..<frames {
                    let v = abs(samples[i * chCount + ch])
                    if v > peak { peak = v }
                }
                if peak > 1e-6 { activeChannels.append(ch) }
            }
            if activeChannels.isEmpty {
                memset(dst, 0, MemoryLayout<Float>.size * frames)
                return mono
            }
            let scale = 1.0 / Float(activeChannels.count)
            for i in 0..<frames {
                var sum: Float = 0
                for ch in activeChannels {
                    sum += samples[i * chCount + ch]
                }
                dst[i] = max(-1.0, min(1.0, sum * scale))
            }
            return mono
        }

        return input
    }

    private func resample(_ input: AVAudioPCMBuffer) {
        guard let converter else { return }
        guard let targetFormat = self.targetFormat else { return }
        guard let monoInput = Self.extractMonoBuffer(from: input) else { return }

        let ratio = targetFormat.sampleRate / monoInput.format.sampleRate
        let outFrameCapacity = AVAudioFrameCount(Double(monoInput.frameLength) * ratio)
        guard outFrameCapacity > 0,
              let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outFrameCapacity) else { return }

        var error: NSError?
        var fed = false
        let status: AVAudioConverterOutputStatus = converter.convert(to: out, error: &error) { _, outStatus in
            if fed {
                outStatus.pointee = .noDataNow
                return nil
            }
            fed = true
            outStatus.pointee = .haveData
            return monoInput
        }

        if status == .error || error != nil {
            NSLog("[SingAR] audio convert error: \(error?.localizedDescription ?? "unknown")")
            return
        }

        // PRE-DMG-FIX-CAP: the REAL production decision for this converted
        // buffer (shared with offline regression tests — no duplicated
        // formula). The boundary buffer is trimmed frame-exactly; past the
        // budget nothing is kept AND nothing is fed to the live path — the
        // controller's one-shot auto-finalize owns the session from the edge.
        let frames = Int(out.frameLength)
        var deliveredBuffer: AVAudioPCMBuffer? = out
        var fireLimitCallback = false
        bufferLock.lock()
        let plan = AudioRecorder.capturePlan(capturedFrames: _capturedFrames, incomingFrames: frames)
        if plan.keepFrames == frames {
            _capturedBuffers.append(out)
            _capturedFrames += frames
        } else if plan.keepFrames > 0, let trimmed = AudioRecorder.trimmedPrefixCopy(out, frames: plan.keepFrames) {
            _capturedBuffers.append(trimmed)
            _capturedFrames += plan.keepFrames
            deliveredBuffer = trimmed
        } else {
            deliveredBuffer = nil
        }
        if plan.limitEdgeCrossed {
            _droppedFrames += frames - plan.keepFrames
            fireLimitCallback = !_limitLogged
            if !_limitLogged {
                _limitLogged = true
                NSLog("[SingAR] AudioRecorder capture budget reached (10 min @ 16 kHz — LOCAL safety budget, not an API limit); snapshot bounded to exactly \(Self.maxCapturedFrames) frames, live feed stopped, dropped=\(_droppedFrames) frames so far")
            }
        }
        bufferLock.unlock()

        // Live feed receives only in-budget audio (the trimmed prefix at the
        // edge). No new live audio flows while auto-finalize waits on main.
        if let deliveredBuffer {
            onBuffer?(deliveredBuffer)
        }
        if fireLimitCallback, let handler = onCaptureLimitReached {
            // Never controller work on the realtime tap thread: hop to main.
            DispatchQueue.main.async(execute: handler)
        }
    }

    // MARK: PRE-DMG-FIX-CAP: local capture budget (internal for tests)

    /// The single production decision for one converted tap buffer against
    /// the local capture budget. The realtime tap and the regression tests
    /// both call exactly this.
    /// - `keepFrames`: frames admitted into the snapshot store.
    /// - `deliverFrames`: frames handed to the live path (0 ⇒ stop feeding).
    /// - `limitEdgeCrossed`: this buffer pushes the store past the budget
    ///   (one-shot callback dedupe is the caller's job).
    struct CapturePlan: Equatable {
        var keepFrames: Int
        var deliverFrames: Int
        var limitEdgeCrossed: Bool
    }

    static func capturePlan(
        capturedFrames: Int,
        incomingFrames: Int,
        cap: Int = AudioRecorder.maxCapturedFrames
    ) -> CapturePlan {
        let remaining = cap - capturedFrames
        if incomingFrames <= remaining {
            return CapturePlan(keepFrames: incomingFrames, deliverFrames: incomingFrames, limitEdgeCrossed: false)
        }
        let keep = max(0, remaining)
        return CapturePlan(keepFrames: keep, deliverFrames: keep, limitEdgeCrossed: true)
    }

    /// Frame-exact prefix copy owning its storage (never aliases `buffer`).
    /// Returns nil for a `frames` request outside `1...buffer.frameLength`.
    static func trimmedPrefixCopy(_ buffer: AVAudioPCMBuffer, frames: Int) -> AVAudioPCMBuffer? {
        guard frames > 0, frames <= Int(buffer.frameLength),
              let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: AVAudioFrameCount(frames)),
              let src = buffer.floatChannelData,
              let dst = copy.floatChannelData else { return nil }
        copy.frameLength = AVAudioFrameCount(frames)
        for ch in 0..<Int(buffer.format.channelCount) {
            memcpy(dst[ch], src[ch], MemoryLayout<Float>.size * frames)
        }
        return copy
    }
}
