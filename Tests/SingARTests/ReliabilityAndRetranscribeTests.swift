import AVFoundation
import XCTest
@testable import SingAR

/// Offline unit tests for v2.6.0 reliability, tiered RecordingStore compression,
/// History migration/update/delete, RetranscriptionService presets, 3-ch mic downmix,
/// multitasking FocusTargetGate, SingleInstanceGuard, and Whisper/Normalizer fixes.
final class ReliabilityAndRetranscribeTests: XCTestCase {

    // MARK: - Helpers

    private func makeTestWAVData(durationSec: Double = 0.5, frequency: Float = 440) -> Data {
        let sr: Double = 16_000
        let frameCount = AVAudioFrameCount(sr * durationSec)
        let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sr, channels: 1, interleaved: false)!
        let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)!
        buf.frameLength = frameCount
        let ch = buf.floatChannelData![0]
        for i in 0..<Int(frameCount) {
            ch[i] = sin(Float(i) * 2.0 * .pi * frequency / Float(sr)) * 0.25
        }
        return WAVWriter.wavData(from: [buf])!
    }

    // MARK: - 1. Tiered RecordingStore (Uncompressed Recent WAV + Compressed M4A + Limit Pruning)

    func testRecordingStoreSaveLoadPermissionsAndTraversalRejection() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("singar-recstore-basic-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = RecordingStore(directory: dir, uncompressedRecentCount: 5, maxRecordings: 10, maxTotalBytes: 20_000_000)
        let wav = makeTestWAVData(durationSec: 0.3)

        // Path traversal must be rejected
        XCTAssertNil(store.saveWAV(wav, id: "../escape", triggerMaintenance: false))
        XCTAssertNil(store.saveWAV(wav, id: "a/b", triggerMaintenance: false))
        XCTAssertNil(store.fileURL(for: "../escape.wav"))

        guard let fileName = store.saveWAV(wav, id: "rec-001", triggerMaintenance: false) else {
            return XCTFail("Expected WAV to save")
        }
        XCTAssertEqual(fileName, "rec-001.wav")
        XCTAssertTrue(store.hasAudio(fileName: fileName))
        XCTAssertFalse(store.isCompressed(fileName: fileName))

        let savedURL = try XCTUnwrap(store.fileURL(for: fileName))
        let attrs = try FileManager.default.attributesOfItem(atPath: savedURL.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600, "Recordings must have owner-only 0600 permissions")

        let loaded = try XCTUnwrap(store.loadWAV(fileName: fileName))
        XCTAssertEqual(loaded, wav)

        store.delete(fileName: fileName)
        XCTAssertFalse(store.hasAudio(fileName: fileName))
    }

    func testRecordingStoreTieredCompressionKeepsNewestWAVCompressesOlderAndPrunesLimit() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("singar-recstore-tier-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Keep newest 2 uncompressed WAV, compress older up to limit 4, prune beyond 4
        let store = RecordingStore(
            directory: dir,
            uncompressedRecentCount: 2,
            maxRecordings: 4,
            maxTotalBytes: 50_000_000
        )
        let wav = makeTestWAVData(durationSec: 5.0)
        var savedNames: [String] = []
        let baseDate = Date().addingTimeInterval(-100)

        for i in 0..<6 {
            let id = String(format: "rec-%02d", i)
            let name = try XCTUnwrap(store.saveWAV(wav, id: id, triggerMaintenance: false))
            let url = try XCTUnwrap(store.fileURL(for: name))
            // Deterministic ascending mtimes so rec-05 is newest and rec-00 is oldest
            try FileManager.default.setAttributes(
                [.modificationDate: baseDate.addingTimeInterval(Double(i) * 10)],
                ofItemAtPath: url.path
            )
            savedNames.append(name)
        }

        store.maintainStorageSync()

        // Oldest 2 (rec-00, rec-01) exceed maxRecordings=4 -> deleted
        XCTAssertFalse(store.hasAudio(fileName: savedNames[0]), "Oldest beyond maxRecordings must be pruned")
        XCTAssertFalse(store.hasAudio(fileName: savedNames[1]), "Second oldest beyond maxRecordings must be pruned")

        // Middle 2 (rec-02, rec-03) are older than newest 2 -> compressed to M4A
        XCTAssertTrue(store.hasAudio(fileName: savedNames[2]), "rec-02 must still resolve transparently via stem")
        XCTAssertTrue(store.isCompressed(fileName: savedNames[2]), "rec-02 must be compressed to .m4a")
        XCTAssertTrue(store.hasAudio(fileName: savedNames[3]))
        XCTAssertTrue(store.isCompressed(fileName: savedNames[3]), "rec-03 must be compressed to .m4a")

        // Compressed M4A must be noticeably smaller than raw WAV (~32 KB vs ~4 KB)
        let compressedURL = try XCTUnwrap(store.fileURL(for: savedNames[2]))
        let compressedSize = (try FileManager.default.attributesOfItem(atPath: compressedURL.path)[.size] as? NSNumber)?.intValue ?? 0
        XCTAssertGreaterThan(compressedSize, 0)
        XCTAssertLessThan(compressedSize, wav.count / 2, "M4A compression must significantly shrink older WAV files")

        // Transparent decode of compressed M4A back to 16 kHz mono WAV must succeed for Whisper
        let decodedWAV = try XCTUnwrap(store.loadWAV(fileName: savedNames[2]))
        XCTAssertGreaterThan(decodedWAV.count, 44)
        XCTAssertEqual(String(data: decodedWAV.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: decodedWAV.subdata(in: 8..<12), encoding: .ascii), "WAVE")

        // Newest 2 (rec-04, rec-05) remain uncompressed WAV for 0ms re-transcription
        XCTAssertTrue(store.hasAudio(fileName: savedNames[4]))
        XCTAssertFalse(store.isCompressed(fileName: savedNames[4]), "Newest tier must stay uncompressed WAV")
        XCTAssertTrue(store.hasAudio(fileName: savedNames[5]))
        XCTAssertFalse(store.isCompressed(fileName: savedNames[5]), "Newest tier must stay uncompressed WAV")
    }

    // MARK: - 2. DictationHistory Backward Compatibility, Update & Delete

    func testHistoryDecodesLegacyV25JSONAndSupportsUpdateAndDelete() throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("singar-hist-v26-\(UUID().uuidString)", isDirectory: true)
        let histURL = tempRoot.appendingPathComponent("history.json")
        let recDir = tempRoot.appendingPathComponent("recordings", isDirectory: true)
        let suiteName = "test.singar.v26.hist." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer {
            try? FileManager.default.removeItem(at: tempRoot)
            UserDefaults.standard.removePersistentDomain(forName: suiteName)
        }

        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        // Legacy v2.5.2 JSON format (no id, audioFileName, durationMs, status, retranscribedCount)
        let legacyJSON = """
        [
          {
            "timestamp": 819863582.5,
            "provider": "local/whisper-turbo",
            "model": "local/large-v3-q5_0",
            "latencyMs": 3200,
            "text": "Старая запись из версии 2.5.2"
          }
        ]
        """
        try Data(legacyJSON.utf8).write(to: histURL)

        let store = RecordingStore(directory: recDir)
        let history = DictationHistory(fileURL: histURL, defaults: defaults, recordingStore: store)
        XCTAssertEqual(history.items.count, 1)
        XCTAssertEqual(history.items.first?.text, "Старая запись из версии 2.5.2")
        XCTAssertEqual(history.items.first?.effectiveStatus, .inserted)

        // Append an emptyResult entry with audio -> must NOT inflate totalDictations
        let wavName = try XCTUnwrap(store.saveWAV(makeTestWAVData(durationSec: 0.2), id: "empty-1", triggerMaintenance: false))
        let emptyEntry = DictationHistoryEntry(
            id: "empty-1",
            timestamp: Date(),
            provider: "local/whisper-turbo",
            model: "local/large-v3-q5_0",
            latencyMs: 1500,
            text: "",
            audioFileName: wavName,
            durationMs: 12_000,
            status: .emptyResult
        )
        history.append(emptyEntry)
        XCTAssertEqual(history.items.count, 2)
        XCTAssertEqual(history.totalDictations, 0, "emptyResult must not count as successful dictation")
        XCTAssertEqual(history.latestEntryWithAudio?.id, "empty-1")

        // Re-transcribing emptyEntry updates text, status, retranscribedCount and increments stats
        let updated = try XCTUnwrap(history.update(
            id: "empty-1",
            text: "Восстановленный текст",
            provider: "local/whisper-turbo",
            model: "local/large-v3-turbo",
            latencyMs: 900,
            status: .copiedNotInserted,
            incrementRetranscribed: true
        ))
        XCTAssertEqual(updated.text, "Восстановленный текст")
        XCTAssertEqual(updated.retranscribedCount, 1)
        XCTAssertEqual(updated.effectiveStatus, .copiedNotInserted)
        XCTAssertEqual(history.totalDictations, 1)
        XCTAssertEqual(history.totalCharacters, "Восстановленный текст".count)

        // Delete removes both history row and backing WAV
        history.delete(id: "empty-1")
        XCTAssertEqual(history.items.count, 1)
        XCTAssertFalse(store.hasAudio(fileName: wavName))
    }

    // MARK: - 3. AudioRecorder 3-Channel Mic Downmix Regression (Dec 10 ch=3 Bug)

    func testExtractMonoBufferRecoversSignalFrom3ChannelInputWithSilentChannels() throws {
        // Simulates MacBook Pro 3-ch mic array (DiscreteInOrder | 3) where channels 0 and 2 are zero and speech is on channel 1
        let layout3 = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3))
        let format3ch = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: layout3)
        let frames: AVAudioFrameCount = 1024
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format3ch, frameCapacity: frames))
        input.frameLength = frames
        let chData = try XCTUnwrap(input.floatChannelData)
        for i in 0..<Int(frames) {
            chData[0][i] = 0
            chData[1][i] = sin(Float(i) * 2.0 * .pi * 440.0 / 48_000.0) * 0.4
            chData[2][i] = 0
        }

        let mono = try XCTUnwrap(AudioRecorder.extractMonoBuffer(from: input))
        XCTAssertEqual(mono.format.channelCount, 1)
        XCTAssertEqual(mono.frameLength, frames)

        let outPtr = try XCTUnwrap(mono.floatChannelData?[0])
        var peak: Float = 0
        for i in 0..<Int(frames) {
            peak = max(peak, abs(outPtr[i]))
        }
        XCTAssertGreaterThan(peak, 0.35, "Active channel signal must be preserved without dilution by dead channels")
    }

    func testExtractMonoBufferReturnsSilenceWhenAllChannelsSilent() throws {
        let layout3 = try XCTUnwrap(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | 3))
        let format3ch = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, interleaved: false, channelLayout: layout3)
        let input = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format3ch, frameCapacity: 512))
        input.frameLength = 512
        let mono = try XCTUnwrap(AudioRecorder.extractMonoBuffer(from: input))
        XCTAssertEqual(mono.format.channelCount, 1)
        let outPtr = try XCTUnwrap(mono.floatChannelData?[0])
        for i in 0..<512 {
            XCTAssertEqual(outPtr[i], 0)
        }
    }

    // MARK: - 4. FocusTargetGate Multitasking Insertion (Tolerates Title/Geometry Drift, Still Fail-Closed)

    private final class MockProbe: AXFocusProbing {
        var trusted = true
        var secureInput = false
        var facts: FocusedElementFacts?
        func isProcessTrusted() -> Bool { trusted }
        func isSecureEventInput() -> Bool { secureInput }
        func readFocusedFacts() -> FocusedElementFacts? { facts }
    }

    func testCanInsertInMultitaskingToleratesTitleAndGeometryDriftWithinSamePID() {
        let probe = MockProbe()
        let initialIdentity = FocusedElementIdentity(
            role: "AXWebArea",
            title: "Chat",
            descriptionValue: "web",
            windowTitle: "Antigravity — Chat",
            position: CGPoint(x: 100, y: 100),
            size: CGSize(width: 800, height: 600)
        )
        probe.facts = FocusedElementFacts(pid: 777, identity: initialIdentity, isValueSettable: true, value: nil, selectedRange: nil)

        let gate = DictationFocusTargetGate(probe: probe)
        XCTAssertTrue(gate.captureSessionTarget(generation: 1))

        // Window title changes & element resizes in the SAME PID + editable role
        let driftedIdentity = FocusedElementIdentity(
            role: "AXTextArea",
            title: "Prompt",
            descriptionValue: "web",
            windowTitle: "Antigravity — (1) Chat",
            position: CGPoint(x: 102, y: 110),
            size: CGSize(width: 820, height: 590)
        )
        probe.facts = FocusedElementFacts(pid: 777, identity: driftedIdentity, isValueSettable: true, value: nil, selectedRange: nil)

        // Strict canMutate rejects drift (unchanged Stage 0–3 security contract)
        XCTAssertEqual(gate.canMutate(generation: 1), .foreignTarget)
        // Multitasking insert allows benign drift in same PID + editable role
        XCTAssertNil(gate.canInsertInMultitasking(generation: 1))

        // Still strictly FAIL-CLOSED for foreign PID, non-editable role, or secure input!
        probe.facts = FocusedElementFacts(pid: 888, identity: driftedIdentity, isValueSettable: true, value: nil, selectedRange: nil)
        XCTAssertEqual(gate.canInsertInMultitasking(generation: 1), .foreignTarget)

        probe.facts = FocusedElementFacts(
            pid: 777,
            identity: FocusedElementIdentity(role: "AXButton", title: "OK", descriptionValue: nil, windowTitle: nil, position: nil, size: nil),
            isValueSettable: true,
            value: nil,
            selectedRange: nil
        )
        XCTAssertEqual(gate.canInsertInMultitasking(generation: 1), .foreignTarget)

        probe.facts = FocusedElementFacts(pid: 777, identity: driftedIdentity, isValueSettable: true, value: nil, selectedRange: nil)
        probe.secureInput = true
        XCTAssertEqual(gate.canInsertInMultitasking(generation: 1), .secureInput)
    }

    // MARK: - 5. RetranscriptionService Presets, Normalizer & Prompts

    func testRetranscribePresetResolution() {
        let altInstalled = RetranscriptionService.resolveConfig(
            preset: .alternateModel,
            currentFlavor: .largeV3Q5,
            currentLanguage: .auto,
            isAlternateModelInstalled: true
        )
        XCTAssertEqual(altInstalled.flavor, .turbo)
        XCTAssertTrue(altInstalled.useVAD)

        let noVAD = RetranscriptionService.resolveConfig(
            preset: .deepNoVAD,
            currentFlavor: .largeV3Q5,
            currentLanguage: .auto,
            isAlternateModelInstalled: true
        )
        XCTAssertFalse(noVAD.useVAD)
        XCTAssertEqual(noVAD.beamSize, 5)
        XCTAssertEqual(noVAD.noSpeechThreshold, 0.40, accuracy: 0.001)

        let forceRU = RetranscriptionService.resolveConfig(
            preset: .forceRussian,
            currentFlavor: .turbo,
            currentLanguage: .auto,
            isAlternateModelInstalled: false
        )
        XCTAssertEqual(forceRU.language, .ru)
        XCTAssertEqual(forceRU.beamSize, 5)
    }

    func testNormalizerStripsYouTubeLinkJunkTimestampsAndPreservesMidSentenceSubtitles() {
        XCTAssertEqual(
            CodeLexiconNormalizer.normalize("объясни подробно как это работает. Ссылка в описании."),
            "объясни подробно как это работает."
        )
        XCTAssertEqual(
            CodeLexiconNormalizer.normalize("Сделай задачу. Подписывайтесь на канал!"),
            "Сделай задачу."
        )
        XCTAssertEqual(
            CodeLexiconNormalizer.normalize("Ссылка в описании."),
            ""
        )
        XCTAssertEqual(
            CodeLexiconNormalizer.stripWhisperTimestamps("[00:00:00.000 --> 00:00:04.200]   Привет мир"),
            "Привет мир"
        )
        // Bounded trailing regex must NOT wipe real mid-sentence speech mentioning "субтитры"
        XCTAssertEqual(
            CodeLexiconNormalizer.normalize("Я добавил субтитры в видео и залил на сервер"),
            "Я добавил субтитры в видео и залил на сервер"
        )
    }

    func testBilingualBasePromptForRussianAndAuto() {
        let autoPrompt = CloudASR.localWhisperBasePrompt(for: .auto)
        let ruPrompt = CloudASR.localWhisperBasePrompt(for: .ru)
        let enPrompt = CloudASR.localWhisperBasePrompt(for: .en)
        XCTAssertTrue(autoPrompt.contains("русская речь"))
        XCTAssertEqual(autoPrompt, ruPrompt)
        XCTAssertFalse(enPrompt.contains("русская речь"))
    }

    func testVoiceCommandsDefaultIsOff() {
        let defaults = AppSettings.defaultValuesDictionary()
        XCTAssertEqual(defaults["voiceCommands"] as? Bool, false)
    }

    // MARK: - 6. SingleInstanceGuard

    func testSingleInstanceGuardBlocksSecondAcquisitionUntilReleased() {
        let lockURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("singar-lock-\(UUID().uuidString).lock")
        defer { try? FileManager.default.removeItem(at: lockURL) }

        let first = SingleInstanceGuard(lockFileURL: lockURL)
        let second = SingleInstanceGuard(lockFileURL: lockURL)

        XCTAssertTrue(first.acquire())
        XCTAssertFalse(second.acquire(), "Second guard on same lock file must fail while first holds flock")

        first.release()
        XCTAssertTrue(second.acquire(), "After first releases, second must succeed")
        second.release()
    }
}
