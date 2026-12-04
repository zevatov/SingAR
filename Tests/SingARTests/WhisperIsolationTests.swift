import XCTest
@testable import SingAR

final class WhisperIsolationTests: XCTestCase {

    func testMissingModelErrorProperties() {
        let err = CloudASRError.missingModel
        XCTAssertTrue(err.showsDedicatedMessage)
        XCTAssertEqual(err.userMessage, "Модель не загружена")
    }

    func testNoopASREngineContract() async {
        let noop = NoopASREngine()
        let result = await noop.finalize()
        XCTAssertEqual(result, "")
        noop.cancel()
    }

    func testLiveDraftDisplayModeDefaultsToHudOnly() {
        let settings = AppSettings.shared
        XCTAssertEqual(settings.liveDraftMode, .hudOnly)
    }

    func testWhisperModelFlavorsCapabilities() {
        XCTAssertFalse(WhisperModelFlavor.turbo.supportsTranslation)
        XCTAssertTrue(WhisperModelFlavor.largeV3Q5.supportsTranslation)
        XCTAssertEqual(WhisperModelFlavor.turbo.fileName, "ggml-large-v3-turbo-q5_0.bin")
        XCTAssertEqual(WhisperModelFlavor.largeV3Q5.fileName, "ggml-large-v3-q5_0.bin")
        XCTAssertEqual(WhisperModelFlavor.turbo.badgeText, "Быстрая")
        XCTAssertEqual(WhisperModelFlavor.largeV3Q5.badgeText, "Перевод")
    }

    func testAIPromptModeDirectives() {
        let directive = "[Think in English, reply in Russian]"
        XCTAssertTrue(directive.contains("Think in English"))
        XCTAssertTrue(directive.contains("reply in Russian"))
        XCTAssertEqual(AIPromptMode.thinkEnReplyRu.shortTitle, "EN → RU")
        XCTAssertEqual(AIPromptMode.fullEn.shortTitle, "Full EN")
        XCTAssertEqual(AIPromptMode.off.shortTitle, "Выкл")
    }

    func testModelDownloadManagerFlavorsPaths() {
        let manager = ModelDownloadManager.shared
        let turboPath = manager.modelPath(for: .turbo)
        let q5Path = manager.modelPath(for: .largeV3Q5)
        XCTAssertTrue(turboPath.path.hasSuffix("ggml-large-v3-turbo-q5_0.bin"))
        XCTAssertTrue(q5Path.path.hasSuffix("ggml-large-v3-q5_0.bin"))
    }
}
