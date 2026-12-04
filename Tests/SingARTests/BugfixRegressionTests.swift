import XCTest
import AppKit
@testable import SingAR

final class BugfixRegressionTests: XCTestCase {

    func testAppLoggerUsesTestDirectoryDuringTests() {
        XCTAssertTrue(AppLogger.isRunningTests)
        XCTAssertFalse(
            AppLogger.logFileURL.path.contains("/Library/Application Support/SingAR/singar.log"),
            "Unit tests must not write into production singar.log"
        )
    }

    func testAppLoggerReopensFileHandleAfterRotation() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("singar-log-rot-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let logURL = dir.appendingPathComponent("test.log")
        let logger = AppLogger(logFileURL: logURL, logStartup: false, maxLogBytes: 180)

        for i in 0..<8 {
            logger.log("line-\(i)-abcdefghijklmnopqrstuvwxyz")
        }
        logger.flushForTesting()

        let archiveURL = dir.appendingPathComponent("test.log.1")
        XCTAssertTrue(FileManager.default.fileExists(atPath: archiveURL.path), "Rotated archive must exist")
        XCTAssertTrue(FileManager.default.fileExists(atPath: logURL.path), "Fresh active log must exist")

        logger.log("post-rotation-sentinel")
        logger.flushForTesting()

        let activeContents = try String(contentsOf: logURL, encoding: .utf8)
        XCTAssertTrue(
            activeContents.contains("post-rotation-sentinel"),
            "AppLogger must continue writing to reopened handle after rotation"
        )
    }

    func testTruncatedSnapshotOnlySkipsCloudWhenLiveDraftIsNonEmpty() {
        XCTAssertFalse(
            DictationController.shouldSkipCloudForTruncatedSnapshot(snapshotTruncated: true, liveOrLocalText: ""),
            "Whisper/empty-live mode must still transcribe the 10-min buffer instead of dropping all audio"
        )
        XCTAssertFalse(
            DictationController.shouldSkipCloudForTruncatedSnapshot(snapshotTruncated: true, liveOrLocalText: "  \n ")
        )
        XCTAssertTrue(
            DictationController.shouldSkipCloudForTruncatedSnapshot(snapshotTruncated: true, liveOrLocalText: "полный черновик")
        )
        XCTAssertFalse(
            DictationController.shouldSkipCloudForTruncatedSnapshot(snapshotTruncated: false, liveOrLocalText: "полный черновик")
        )
    }

    func testThinkEnReplyRuDirectiveOnlyAttachedWhenTranslationApplies() {
        XCTAssertTrue(
            DictationController.shouldAppendThinkEnReplyRuDirective(
                aiPromptMode: .thinkEnReplyRu,
                cloudModel: .localWhisperTurbo,
                whisperFlavor: .largeV3Q5
            )
        )
        XCTAssertFalse(
            DictationController.shouldAppendThinkEnReplyRuDirective(
                aiPromptMode: .thinkEnReplyRu,
                cloudModel: .localWhisperTurbo,
                whisperFlavor: .turbo
            )
        )
        XCTAssertTrue(
            DictationController.shouldAppendThinkEnReplyRuDirective(
                aiPromptMode: .thinkEnReplyRu,
                cloudModel: .gemini35Transcribe,
                whisperFlavor: .turbo
            )
        )
        XCTAssertFalse(
            DictationController.shouldAppendThinkEnReplyRuDirective(
                aiPromptMode: .thinkEnReplyRu,
                cloudModel: .groqWhisper,
                whisperFlavor: .largeV3Q5
            )
        )
        XCTAssertFalse(
            DictationController.shouldAppendThinkEnReplyRuDirective(
                aiPromptMode: .thinkEnReplyRu,
                cloudModel: .gpt4oTranscribe,
                whisperFlavor: .largeV3Q5
            )
        )
        XCTAssertFalse(
            DictationController.shouldAppendThinkEnReplyRuDirective(
                aiPromptMode: .thinkEnReplyRu,
                cloudModel: .localOnly,
                whisperFlavor: .largeV3Q5
            )
        )
        XCTAssertFalse(
            DictationController.shouldAppendThinkEnReplyRuDirective(
                aiPromptMode: .fullEn,
                cloudModel: .localWhisperTurbo,
                whisperFlavor: .largeV3Q5
            )
        )
    }

    func testRecordedModelNameDistinguishesWhisperFlavors() {
        XCTAssertEqual(
            DictationController.recordedModelName(cloudModel: .localWhisperTurbo, whisperFlavor: .turbo),
            "local/large-v3-turbo"
        )
        XCTAssertEqual(
            DictationController.recordedModelName(cloudModel: .localWhisperTurbo, whisperFlavor: .largeV3Q5),
            "local/large-v3-q5_0"
        )
        XCTAssertEqual(
            DictationController.recordedModelName(cloudModel: .groqWhisper, whisperFlavor: .largeV3Q5),
            "groq/whisper-large-v3"
        )
    }

    func testMissingBinaryErrorProperties() {
        let err = CloudASRError.missingBinary
        XCTAssertTrue(err.showsDedicatedMessage)
        XCTAssertEqual(err.logCode, "binary_missing")
        XCTAssertEqual(err.logReason, "whisper_cli_not_found")
        XCTAssertFalse(err.userMessage.isEmpty)
    }

    func testExtractGeminiErrorStatus() {
        let json = #"{"error":{"code":400,"message":"bad input","status":"INVALID_ARGUMENT"}}"#
        XCTAssertEqual(CloudASR.extractGeminiErrorStatus(from: Data(json.utf8)), "INVALID_ARGUMENT")
        XCTAssertNil(CloudASR.extractGeminiErrorStatus(from: Data("{}".utf8)))
    }

    func testModelDownloadManagerResumeURLIsDistinctPerFlavor() {
        let manager = ModelDownloadManager.shared
        let turboResume = manager.resumeDataURL(for: .turbo)
        let q5Resume = manager.resumeDataURL(for: .largeV3Q5)
        XCTAssertNotEqual(turboResume, q5Resume)
        XCTAssertTrue(turboResume.lastPathComponent.contains("large-v3-turbo"))
        XCTAssertTrue(q5Resume.lastPathComponent.contains("large-v3-q5_0"))
    }

    func testHistoryWindowVerticalLayoutStaysInsideContentBounds() {
        let controller = HistoryWindow()
        guard let window = controller.window, let contentView = window.contentView else {
            return XCTFail("HistoryWindow missing contentView")
        }
        contentView.layoutSubtreeIfNeeded()
        for subview in contentView.subviews {
            XCTAssertGreaterThanOrEqual(subview.frame.minY, 0, "Subview \(subview) clipped below contentView")
            XCTAssertLessThanOrEqual(subview.frame.maxY, contentView.bounds.height, "Subview \(subview) clipped above contentView")
        }
    }

    func testSegmentedRangeCreationCoversExactByteRanges() {
        XCTAssertTrue(ModelDownloadManager.makeSegments(totalBytes: 0, chunkSize: 1024).isEmpty)
        XCTAssertTrue(ModelDownloadManager.makeSegments(totalBytes: 100, chunkSize: 0).isEmpty)

        let segments = ModelDownloadManager.makeSegments(totalBytes: 10_005, chunkSize: 4_096)
        XCTAssertEqual(segments.count, 3)
        XCTAssertEqual(segments[0], ModelDownloadManager.SegmentRange(index: 0, start: 0, end: 4095))
        XCTAssertEqual(segments[1], ModelDownloadManager.SegmentRange(index: 1, start: 4096, end: 8191))
        XCTAssertEqual(segments[2], ModelDownloadManager.SegmentRange(index: 2, start: 8192, end: 10004))
        XCTAssertEqual(segments.reduce(Int64(0)) { $0 + $1.length }, 10_005)
    }

    func testParseTotalBytesFromContentRangeHeader() {
        XCTAssertEqual(ModelDownloadManager.parseTotalBytes(fromContentRange: "bytes 0-0/574041195"), 574_041_195)
        XCTAssertEqual(ModelDownloadManager.parseTotalBytes(fromContentRange: "BYTES 1024-2047/4096"), 4_096)
        XCTAssertNil(ModelDownloadManager.parseTotalBytes(fromContentRange: "bytes 0-0/*"))
        XCTAssertNil(ModelDownloadManager.parseTotalBytes(fromContentRange: "bytes 0-0/0"))
        XCTAssertNil(ModelDownloadManager.parseTotalBytes(fromContentRange: "invalid"))
        XCTAssertNil(ModelDownloadManager.parseTotalBytes(fromContentRange: nil))
    }

    func testProgressFractionIsBounded() {
        XCTAssertEqual(ModelDownloadManager.progressFraction(completedBytes: -10, totalBytes: 100), 0.0, accuracy: 0.0001)
        XCTAssertEqual(ModelDownloadManager.progressFraction(completedBytes: 50, totalBytes: 0), 0.0, accuracy: 0.0001)
        XCTAssertEqual(ModelDownloadManager.progressFraction(completedBytes: 50, totalBytes: 200), 0.25, accuracy: 0.0001)
        XCTAssertEqual(ModelDownloadManager.progressFraction(completedBytes: 500, totalBytes: 200), 1.0, accuracy: 0.0001)
    }

    func testOutOfOrderSegmentWritesAndMetadataResumeIntegrity() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("singar-range-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let payload = Data((0..<10_000).map { UInt8($0 & 0xFF) })
        let segments = ModelDownloadManager.makeSegments(totalBytes: Int64(payload.count), chunkSize: 3_000)

        let partURL = tempDir.appendingPathComponent("model.part")
        let metaURL = tempDir.appendingPathComponent("model.part.json")
        FileManager.default.createFile(atPath: partURL.path, contents: nil)
        let preHandle = try FileHandle(forUpdating: partURL)
        try preHandle.truncate(atOffset: UInt64(payload.count))
        try preHandle.close()

        // Write segments in reverse order (simulating parallel Range workers finishing out-of-order).
        var completed: Set<Int> = []
        for seg in segments.reversed() {
            let slice = payload.subdata(in: Int(seg.start)..<Int(seg.end + 1))
            try ModelDownloadManager.writeSegment(slice, at: seg.start, to: partURL)
            completed.insert(seg.index)
            let meta = ModelDownloadManager.PartDownloadMetadata(
                totalBytes: Int64(payload.count),
                chunkSize: 3_000,
                completedIndices: completed
            )
            try ModelDownloadManager.persistPartMetadata(meta, to: metaURL)
        }

        let loadedMeta = ModelDownloadManager.loadPartMetadata(from: metaURL)
        XCTAssertEqual(loadedMeta?.completedIndices, Set(segments.map(\.index)))
        let actualSHA = try ModelDownloadManager.sha256HexOfFile(at: partURL)
        XCTAssertTrue(ModelDownloadManager.verifySHA256(data: payload, expected: actualSHA))
    }

    func testCancelSoundAndWaveformThrottleSeams() {
        XCTAssertFalse(DictationController.shouldPlayCancelSound(wasDictating: false))
        XCTAssertTrue(DictationController.shouldPlayCancelSound(wasDictating: true))

        XCTAssertFalse(DictationController.shouldEmitWaveformLevel(lastEmitUptime: 10.0, nowUptime: 10.010))
        XCTAssertTrue(DictationController.shouldEmitWaveformLevel(lastEmitUptime: 10.0, nowUptime: 10.025))
    }

    func testLocalWhisperServerMultipartBodyAndExtractText() {
        let wav = Data("RIFFtest".utf8)
        let body = LocalWhisperServerManager.buildMultipartBody(
            boundary: "B123",
            wavData: wav,
            language: "auto",
            prompt: "SingAR, ReTypeR",
            translate: true
        )
        let text = String(decoding: body, as: UTF8.self)
        XCTAssertTrue(text.contains("name=\"language\"\r\n\r\nauto\r\n"))
        XCTAssertTrue(text.contains("name=\"prompt\"\r\n\r\nSingAR, ReTypeR\r\n"))
        XCTAssertTrue(text.contains("name=\"translate\"\r\n\r\ntrue\r\n"))
        XCTAssertTrue(text.contains("filename=\"audio.wav\""))

        let json = Data(#"{"text":" hello world "}"#.utf8)
        XCTAssertEqual(LocalWhisperServerManager.extractText(from: json), " hello world ")
    }

    func testDefaultSettingsMatchLocalWhisperOfflineProfile() {
        let defaults = AppSettings.defaultValuesDictionary()
        XCTAssertEqual(defaults["cloudModel"] as? String, CloudModel.localWhisperTurbo.rawValue)
        XCTAssertEqual(defaults["cloudCleanup"] as? Bool, false)
        XCTAssertEqual(defaults["stopOnFocusLoss"] as? Bool, false)
        XCTAssertEqual(defaults["launchAtLogin"] as? Bool, true)
        XCTAssertEqual(defaults["liveDraftMode"] as? String, LiveDraftDisplayMode.hudOnly.rawValue)
        XCTAssertEqual(defaults["whisperModelFlavor"] as? String, WhisperModelFlavor.turbo.rawValue)
        XCTAssertEqual(defaults["language"] as? String, ASRLanguage.auto.rawValue)
    }
}
