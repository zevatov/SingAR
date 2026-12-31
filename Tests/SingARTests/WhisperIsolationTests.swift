import XCTest
import Darwin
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

    // MARK: - Orphan whisper-server PID File Protection

    private func makeTempPIDFileURL() throws -> (dir: URL, pidURL: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SingAR-WhisperPIDTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return (dir, dir.appendingPathComponent("whisper-server.pid"))
    }

    func testWhisperServerPIDRecordRoundTripPermissionsAndValidation() throws {
        let (dir, pidURL) = try makeTempPIDFileURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let record = LocalWhisperServerManager.ServerPIDRecord(
            pid: 42424,
            executablePath: "/Applications/SingAR.app/Contents/Resources/whisper/whisper-server",
            port: 54321,
            parentPID: 12345,
            startedAt: 1_767_180_000,
            marker: LocalWhisperServerManager.pidFileMarker
        )

        LocalWhisperServerManager.writePIDRecord(record, to: pidURL)
        let data = try Data(contentsOf: pidURL)
        XCTAssertEqual(LocalWhisperServerManager.parsePIDRecord(from: data), record)

        let attrs = try FileManager.default.attributesOfItem(atPath: pidURL.path)
        let perms = attrs[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)

        // Reject invalid PIDs (<= 1), wrong launch marker, empty path, and malformed JSON.
        for badPID: Int32 in [-1, 0, 1] {
            let bad = LocalWhisperServerManager.ServerPIDRecord(
                pid: badPID,
                executablePath: "/opt/homebrew/bin/whisper-server",
                port: 8080,
                parentPID: 100,
                startedAt: 10,
                marker: LocalWhisperServerManager.pidFileMarker
            )
            let encoded = try XCTUnwrap(LocalWhisperServerManager.encodePIDRecord(bad))
            XCTAssertNil(LocalWhisperServerManager.parsePIDRecord(from: encoded))
        }

        let wrongMarker = LocalWhisperServerManager.ServerPIDRecord(
            pid: 9999,
            executablePath: "/opt/homebrew/bin/whisper-server",
            port: 8080,
            parentPID: 100,
            startedAt: 10,
            marker: "foreign-marker"
        )
        XCTAssertNil(
            LocalWhisperServerManager.parsePIDRecord(
                from: try XCTUnwrap(LocalWhisperServerManager.encodePIDRecord(wrongMarker))
            )
        )
        XCTAssertNil(LocalWhisperServerManager.parsePIDRecord(from: Data("not-json".utf8)))
        XCTAssertNil(LocalWhisperServerManager.parsePIDRecord(from: Data()))

        // Path matching handles bundled .app, Homebrew Cellar symlinks, and replaced-app Trash paths.
        XCTAssertTrue(LocalWhisperServerManager.isWhisperServerExecutablePath("/Applications/SingAR.app/Contents/Resources/whisper/whisper-server"))
        XCTAssertTrue(LocalWhisperServerManager.isWhisperServerExecutablePath("/opt/homebrew/Cellar/whisper-cpp/1.8.0/bin/whisper-server"))
        XCTAssertTrue(LocalWhisperServerManager.isWhisperServerExecutablePath("/Users/test/.Trash/SingAR.app/Contents/Resources/whisper/whisper-server"))
        XCTAssertFalse(LocalWhisperServerManager.isWhisperServerExecutablePath("/Applications/Safari.app/Contents/MacOS/Safari"))
        XCTAssertFalse(LocalWhisperServerManager.isWhisperServerExecutablePath("/usr/local/bin/whisper-server-wrapper"))
        XCTAssertFalse(LocalWhisperServerManager.isWhisperServerExecutablePath(""))
    }

    func testRemovePIDFileRespectsExpectedPID() throws {
        let (dir, pidURL) = try makeTempPIDFileURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let record = LocalWhisperServerManager.ServerPIDRecord(
            pid: 22222,
            executablePath: "/opt/homebrew/bin/whisper-server",
            port: 51234,
            parentPID: 11111,
            startedAt: 1_767_180_000,
            marker: LocalWhisperServerManager.pidFileMarker
        )
        LocalWhisperServerManager.writePIDRecord(record, to: pidURL)

        // Different expectedPID must NOT delete a newer server's PID file.
        LocalWhisperServerManager.removePIDFile(at: pidURL, expectedPID: 11111)
        XCTAssertTrue(FileManager.default.fileExists(atPath: pidURL.path))

        // Matching expectedPID removes the file.
        LocalWhisperServerManager.removePIDFile(at: pidURL, expectedPID: 22222)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidURL.path))
    }

    func testCleanupOrphanedServerHandlesMissingAndCorruptPIDFiles() throws {
        let (dir, pidURL) = try makeTempPIDFileURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        var signals: [(Int32, Int32)] = []

        // 1. Missing PID file is a clean no-op.
        let missingResult = LocalWhisperServerManager.cleanupOrphanedServer(
            pidFileURL: pidURL,
            inspectProcess: { _ in XCTFail("Must not inspect when PID file is missing"); return nil },
            sendSignal: { pid, sig in signals.append((pid, sig)); return 0 }
        )
        XCTAssertEqual(missingResult, .noPIDFile)
        XCTAssertTrue(signals.isEmpty)

        // 2. Corrupt/garbage PID file is removed without signaling any process.
        try Data("{broken json".utf8).write(to: pidURL)
        let corruptResult = LocalWhisperServerManager.cleanupOrphanedServer(
            pidFileURL: pidURL,
            inspectProcess: { _ in XCTFail("Must not inspect corrupt PID file"); return nil },
            sendSignal: { pid, sig in signals.append((pid, sig)); return 0 }
        )
        XCTAssertEqual(corruptResult, .removedInvalidPIDFile)
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidURL.path))
        XCTAssertTrue(signals.isEmpty)
    }

    func testCleanupOrphanedServerRemovesStalePIDFilesWithoutSignaling() throws {
        let (dir, pidURL) = try makeTempPIDFileURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let staleRecord = LocalWhisperServerManager.ServerPIDRecord(
            pid: 33333,
            executablePath: "/Applications/SingAR.app/Contents/Resources/whisper/whisper-server",
            port: 55111,
            parentPID: 20000,
            startedAt: 1_767_180_000,
            marker: LocalWhisperServerManager.pidFileMarker
        )

        var signals: [(Int32, Int32)] = []
        let recordSignal: (Int32, Int32) -> Int32 = { pid, sig in
            signals.append((pid, sig))
            return 0
        }

        // 1. Process is no longer alive.
        LocalWhisperServerManager.writePIDRecord(staleRecord, to: pidURL)
        let deadResult = LocalWhisperServerManager.cleanupOrphanedServer(
            pidFileURL: pidURL,
            currentPID: 99999,
            inspectProcess: { _ in nil },
            sendSignal: recordSignal
        )
        XCTAssertEqual(deadResult, .removedStalePIDFile(pid: 33333, reason: "not_running"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidURL.path))
        XCTAssertTrue(signals.isEmpty)

        // 2. PID was recycled by an unrelated binary even if PPID == 1.
        LocalWhisperServerManager.writePIDRecord(staleRecord, to: pidURL)
        let recycledResult = LocalWhisperServerManager.cleanupOrphanedServer(
            pidFileURL: pidURL,
            currentPID: 99999,
            inspectProcess: { _ in
                .init(executablePath: "/Applications/Safari.app/Contents/MacOS/Safari", ppid: 1, isZombie: false)
            },
            sendSignal: recordSignal
        )
        XCTAssertEqual(recycledResult, .removedStalePIDFile(pid: 33333, reason: "not_whisper_server"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidURL.path))
        XCTAssertTrue(signals.isEmpty)

        // 3. Live whisper-server whose PPID != 1 (not orphaned, e.g. user-started in Terminal).
        LocalWhisperServerManager.writePIDRecord(staleRecord, to: pidURL)
        let nonOrphanResult = LocalWhisperServerManager.cleanupOrphanedServer(
            pidFileURL: pidURL,
            currentPID: 99999,
            inspectProcess: { _ in
                .init(executablePath: "/opt/homebrew/bin/whisper-server", ppid: 4242, isZombie: false)
            },
            sendSignal: recordSignal
        )
        XCTAssertEqual(nonOrphanResult, .removedStalePIDFile(pid: 33333, reason: "not_orphaned"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidURL.path))
        XCTAssertTrue(signals.isEmpty)
    }

    func testCleanupOrphanedServerTerminatesOrphanWithSIGTERMAndSIGKILLFallback() throws {
        let (dir, pidURL) = try makeTempPIDFileURL()
        defer { try? FileManager.default.removeItem(at: dir) }

        let orphanRecord = LocalWhisperServerManager.ServerPIDRecord(
            pid: 44444,
            executablePath: "/Applications/SingAR.app/Contents/Resources/whisper/whisper-server",
            port: 55222,
            parentPID: 20001,
            startedAt: 1_767_180_000,
            marker: LocalWhisperServerManager.pidFileMarker
        )

        // Case A: Orphaned whisper-server (PPID == 1) exits cleanly after SIGTERM.
        LocalWhisperServerManager.writePIDRecord(orphanRecord, to: pidURL)
        var aliveCaseA = true
        var signalsCaseA: [Int32] = []
        let termResult = LocalWhisperServerManager.cleanupOrphanedServer(
            pidFileURL: pidURL,
            gracePeriodSeconds: 0.2,
            pollIntervalMicroseconds: 5_000,
            currentPID: 99999,
            inspectProcess: { pid in
                guard pid == 44444, aliveCaseA else { return nil }
                return .init(
                    executablePath: "/Applications/SingAR.app/Contents/Resources/whisper/whisper-server",
                    ppid: 1,
                    isZombie: false
                )
            },
            sendSignal: { pid, sig in
                XCTAssertEqual(pid, 44444)
                signalsCaseA.append(sig)
                if sig == SIGTERM {
                    aliveCaseA = false
                }
                return 0
            }
        )
        XCTAssertEqual(termResult, .terminatedOrphan(pid: 44444, signal: SIGTERM))
        XCTAssertEqual(signalsCaseA, [SIGTERM])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidURL.path))

        // Case B: Unresponsive orphaned whisper-server ignores SIGTERM -> escalates to SIGKILL.
        LocalWhisperServerManager.writePIDRecord(orphanRecord, to: pidURL)
        var signalsCaseB: [Int32] = []
        let killResult = LocalWhisperServerManager.cleanupOrphanedServer(
            pidFileURL: pidURL,
            gracePeriodSeconds: 0.05,
            pollIntervalMicroseconds: 5_000,
            currentPID: 99999,
            inspectProcess: { pid in
                guard pid == 44444 else { return nil }
                return .init(
                    executablePath: "/opt/homebrew/Cellar/whisper-cpp/1.8.0/bin/whisper-server",
                    ppid: 1,
                    isZombie: false
                )
            },
            sendSignal: { pid, sig in
                XCTAssertEqual(pid, 44444)
                signalsCaseB.append(sig)
                return 0
            }
        )
        XCTAssertEqual(killResult, .terminatedOrphan(pid: 44444, signal: SIGKILL))
        XCTAssertEqual(signalsCaseB, [SIGTERM, SIGKILL])
        XCTAssertFalse(FileManager.default.fileExists(atPath: pidURL.path))
    }

    func testInspectProcessLiveDarwinLibprocSmoke() throws {
        let selfInfo = try XCTUnwrap(LocalWhisperServerManager.inspectProcess(pid: getpid()))
        XCTAssertFalse(selfInfo.executablePath.isEmpty)
        XCTAssertEqual(selfInfo.ppid, getppid())
        XCTAssertFalse(selfInfo.isZombie)
        XCTAssertFalse(LocalWhisperServerManager.isWhisperServerExecutablePath(selfInfo.executablePath))

        XCTAssertNil(LocalWhisperServerManager.inspectProcess(pid: 0))
        XCTAssertNil(LocalWhisperServerManager.inspectProcess(pid: -1))
    }
}
