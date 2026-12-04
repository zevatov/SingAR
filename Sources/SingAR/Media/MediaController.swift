import Foundation
import AppKit
import CoreAudio
import IOKit.pwr_mgt

/// Pauses background media while dictating and intelligently resumes/unmutes only if it was actually playing.
/// Supports:
///   1. Dedicated native players (Apple Music, Spotify) via process-guarded AppleScript (never launches Music.app).
///   2. Universal macOS 14.2+ CoreAudio Process Tap muting for Electron/Chromium/WebKit/player processes
///      (Yandex Music, YouTube in Chrome/Safari/Firefox/Arc, VLC, Telegram) without touching MediaRemote
///      or hardware media keys (`rcd`).
///   3. Legacy MediaRemote.framework fallback where permitted by OS.
final class MediaController {

    struct CoreAudioOutputProcess: Equatable {
        let objectID: AudioObjectID
        let pid: pid_t
        let bundleID: String
    }

    /// Encapsulates a macOS 14.2+ CoreAudio Process Tap + private Aggregate Device
    /// with `CATapMuteBehavior.mutedWhenTapped`. Mutes only the target audio process(es)
    /// while `AudioDeviceStart` is active, and restores audio cleanly on `stop()`.
    @available(macOS 14.2, *)
    private final class ProcessTapMuteSession {
        private var tapID = AudioObjectID(kAudioObjectUnknown)
        private var aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        private var ioProcID: AudioDeviceIOProcID?
        private var isRunning = false

        func start(processObjectIDs: [AudioObjectID]) -> OSStatus {
            stop()
            guard !processObjectIDs.isEmpty else {
                return OSStatus(kAudioHardwareUnspecifiedError)
            }

            let desc = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
            desc.name = "SingAR Media Mute Tap"
            desc.muteBehavior = .mutedWhenTapped
            desc.isPrivate = true

            var createdTapID = AudioObjectID(kAudioObjectUnknown)
            let tapStatus = AudioHardwareCreateProcessTap(desc, &createdTapID)
            guard tapStatus == noErr, createdTapID != AudioObjectID(kAudioObjectUnknown) else {
                return tapStatus
            }
            self.tapID = createdTapID

            let aggDesc: [String: Any] = [
                kAudioAggregateDeviceNameKey: "SingAR Media Mute Aggregate",
                kAudioAggregateDeviceUIDKey: "com.singar.app.mediamute.\(UUID().uuidString)",
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceIsStackedKey: false,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceTapListKey: [
                    [
                        kAudioSubTapUIDKey: desc.uuid.uuidString,
                        kAudioSubTapDriftCompensationKey: true
                    ]
                ]
            ]

            var createdAggID = AudioObjectID(kAudioObjectUnknown)
            let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &createdAggID)
            guard aggStatus == noErr, createdAggID != AudioObjectID(kAudioObjectUnknown) else {
                stop()
                return aggStatus
            }
            self.aggregateDeviceID = createdAggID

            var createdProcID: AudioDeviceIOProcID?
            let procStatus = AudioDeviceCreateIOProcIDWithBlock(&createdProcID, createdAggID, nil) { _, _, _, _, _ in
                // Deliberate no-op pull IOProc: reading the tap activates `.mutedWhenTapped`
                // with zero allocations on the real-time CoreAudio thread.
            }
            guard procStatus == noErr, let createdProcID else {
                stop()
                return procStatus
            }
            self.ioProcID = createdProcID

            let startStatus = AudioDeviceStart(createdAggID, createdProcID)
            guard startStatus == noErr else {
                stop()
                return startStatus
            }
            self.isRunning = true
            return noErr
        }

        func stop() {
            if isRunning,
               aggregateDeviceID != AudioObjectID(kAudioObjectUnknown),
               let ioProcID {
                _ = AudioDeviceStop(aggregateDeviceID, ioProcID)
            }
            isRunning = false

            if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown),
               let ioProcID {
                _ = AudioDeviceDestroyIOProcID(aggregateDeviceID, ioProcID)
            }
            ioProcID = nil

            if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
                _ = AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
                aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
            }

            if tapID != AudioObjectID(kAudioObjectUnknown) {
                _ = AudioHardwareDestroyProcessTap(tapID)
                tapID = AudioObjectID(kAudioObjectUnknown)
            }
        }

        deinit {
            stop()
        }
    }

    private let handle: UnsafeMutableRawPointer?

    private static let commands: [String: Int32] = [
        "kMRMediaRemoteCommandPlay": 0,
        "kMRMediaRemoteCommandPause": 1,
        "kMRMediaRemoteCommandTogglePlayPause": 2,
    ]

    /// Serializes CoreAudio / AppleScript media probes & taps completely off the Main Thread.
    private let mediaQueue = DispatchQueue(label: "com.singar.media-controller", qos: .userInitiated)
    private let stateLock = NSLock()
    private var pausedPlan: MediaPlaybackRouting.PausePlan?
    private var resumeEpoch = 0
    private var activeSessionID = 0
    private var processTapSession: AnyObject?

    init() {
        handle = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW)
    }

    deinit {
        if #available(macOS 14.2, *), let session = processTapSession as? ProcessTapMuteSession {
            session.stop()
        }
        processTapSession = nil
        if let handle { dlclose(handle) }
    }

    // MARK: - Playback Detection

    /// Which probe reported playback. Names only — never a track title.
    enum PlaybackDetector: String {
        case coreAudio = "CoreAudio"
        case mediaRemote = "MediaRemote"
        case music = "Music"
        case spotify = "Spotify"
        case iokitVideo = "IOKitVideo"
        case none = "none"
    }

    /// Synchronous multi-layer check if ANY media (Spotify, Yandex Music, YouTube/Browser, Music.app)
    /// is actively outputting sound or video right now.
    func isAnyMediaPlaying() -> Bool {
        playingDetector() != .none
    }

    /// First probe that reports playback, in the same order as the pause decision.
    func playingDetector() -> PlaybackDetector {
        if isCoreAudioOutputPlaying() {
            return .coreAudio
        }
        if isAppleMusicPlaying() {
            return .music
        }
        if isSpotifyPlaying() {
            return .spotify
        }
        if isMediaRemotePlaying() {
            return .mediaRemote
        }
        if isIOKitVideoPlaying() {
            return .iokitVideo
        }
        return .none
    }

    /// Asynchronous check for backward compatibility with existing callers.
    func isMediaPlaying(completion: @escaping (Bool) -> Void) {
        mediaQueue.async { [weak self] in
            let playing = self?.isAnyMediaPlaying() ?? false
            DispatchQueue.main.async {
                completion(playing)
            }
        }
    }

    // MARK: - Media Actions

    /// Non-blocking entry point used by `DictationController.startDictation()`.
    /// Probes CoreAudio / Music / Spotify and arms Process Tap on `mediaQueue`
    /// so the Main Thread is never blocked by AppleScript or CoreAudio calls.
    func pauseBackgroundMediaAsync(sessionID: Int, completion: @escaping (Bool) -> Void) {
        mediaQueue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion(false) }
                return
            }
            let paused = self.performPauseBackgroundMedia(sessionID: sessionID)
            DispatchQueue.main.async {
                completion(paused)
            }
        }
    }

    /// Synchronous helper preserved for unit tests and direct callers.
    @discardableResult
    func pauseBackgroundMedia() -> Bool {
        mediaQueue.sync {
            performPauseBackgroundMedia(sessionID: 0)
        }
    }

    private func performPauseBackgroundMedia(sessionID: Int) -> Bool {
        let activeOutputs = coreAudioRunningOutputProcesses()
        let primaryProcess = activeOutputs.first

        let musicPlaying = isAppleMusicPlaying()
        let spotifyPlaying = isSpotifyPlaying()
        // Only spend time probing legacy MediaRemote when CoreAudio or Video exists on pre-15.4
        // or neither native player responded; modern macOS 14.2+ uses Process Tap instead.
        let supportsProcessTap: Bool = {
            if #available(macOS 14.2, *) { return true }
            return false
        }()

        let nonNativeOutputs = activeOutputs.filter { proc in
            if musicPlaying && proc.bundleID == "com.apple.Music" { return false }
            if spotifyPlaying && proc.bundleID == "com.spotify.client" { return false }
            return true
        }

        let mediaRemotePlaying: Bool
        if musicPlaying || spotifyPlaying || (supportsProcessTap && !nonNativeOutputs.isEmpty) {
            mediaRemotePlaying = false
        } else {
            mediaRemotePlaying = isMediaRemotePlaying()
        }

        let snapshot = MediaPlaybackRouting.Snapshot(
            musicPlaying: musicPlaying,
            spotifyPlaying: spotifyPlaying,
            mediaRemotePlaying: mediaRemotePlaying,
            coreAudioPlaying: !activeOutputs.isEmpty,
            iokitVideoPlaying: isIOKitVideoPlaying(),
            processTapAvailable: supportsProcessTap && !nonNativeOutputs.isEmpty
        )
        var plan = MediaPlaybackRouting.pausePlan(from: snapshot, pausedPID: primaryProcess?.pid)

        var musicPaused = false
        var spotifyPaused = false
        var mediaRemotePaused = false
        var processTapMuted = false

        if plan.music {
            musicPaused = runPlayerScript("tell application \"Music\" to pause")
            logMediaCommand(action: "pause", command: "Music", sent: musicPaused)
        }
        if plan.spotify {
            spotifyPaused = runPlayerScript("tell application \"Spotify\" to pause")
            logMediaCommand(action: "pause", command: "Spotify", sent: spotifyPaused)
        }
        if plan.mediaRemote {
            mediaRemotePaused = sendCommand("kMRMediaRemoteCommandPause")
            logMediaCommand(action: "pause", command: "MediaRemote", sent: mediaRemotePaused)
        }
        if plan.processTap {
            if #available(macOS 14.2, *) {
                let objectIDs = nonNativeOutputs.map(\.objectID)
                let tapSession = ProcessTapMuteSession()
                let status = tapSession.start(processObjectIDs: objectIDs)
                if status == noErr {
                    stateLock.lock()
                    if let prev = self.processTapSession as? ProcessTapMuteSession {
                        prev.stop()
                    }
                    self.processTapSession = tapSession
                    stateLock.unlock()
                    processTapMuted = true
                    AppLogger.shared.logPipeline(
                        stage: "media",
                        action: "pause",
                        reason: "command=ProcessTap sent=true targets=\(objectIDs.count)"
                    )
                } else {
                    tapSession.stop()
                    AppLogger.shared.logPipeline(
                        stage: "media",
                        code: "process_tap_failed",
                        action: "pause",
                        reason: "status=\(status) targets=\(objectIDs.count)"
                    )
                }
            }
        }

        plan.music = musicPaused
        plan.spotify = spotifyPaused
        plan.mediaRemote = mediaRemotePaused
        plan.processTap = processTapMuted

        let detector = Self.detector(from: snapshot)
        let pidText = plan.pausedPID.map { String($0) } ?? "nil"
        if plan.touchesAnything || detector != .none {
            AppLogger.shared.logPipeline(
                stage: "media",
                action: "pause",
                reason: "detector=\(detector.rawValue) paused_source=\(plan.pausedSource.rawValue) pid=\(pidText)"
            )
        }

        guard plan.touchesAnything else { return false }

        stateLock.lock()
        resumeEpoch &+= 1
        activeSessionID = sessionID
        pausedPlan = plan
        stateLock.unlock()
        return true
    }

    private static func detector(from snapshot: MediaPlaybackRouting.Snapshot) -> PlaybackDetector {
        if snapshot.coreAudioPlaying { return .coreAudio }
        if snapshot.mediaRemotePlaying { return .mediaRemote }
        if snapshot.musicPlaying { return .music }
        if snapshot.spotifyPlaying { return .spotify }
        if snapshot.iokitVideoPlaying { return .iokitVideo }
        return .none
    }

    /// Resumes / unmutes ONLY the sources stored by the matching pause.
    func resumeBackgroundMedia(sessionID: Int? = nil) {
        mediaQueue.async { [weak self] in
            self?.performResumeBackgroundMedia(sessionID: sessionID)
        }
    }

    private func performResumeBackgroundMedia(sessionID: Int?) {
        stateLock.lock()
        if let sessionID, sessionID != activeSessionID {
            stateLock.unlock()
            return
        }
        let stored = pausedPlan
        let plan = MediaPlaybackRouting.resumePlan(paused: stored)
        resumeEpoch &+= 1
        let epoch = resumeEpoch
        pausedPlan = nil
        let tapSession = processTapSession
        processTapSession = nil
        stateLock.unlock()

        if #available(macOS 14.2, *), let session = tapSession as? ProcessTapMuteSession {
            session.stop()
            AppLogger.shared.logPipeline(
                stage: "media",
                action: "resume",
                reason: "command=ProcessTap unmuted=true"
            )
        }

        let detector = isCoreAudioOutputPlaying() ? PlaybackDetector.coreAudio : .none
        AppLogger.shared.logPipeline(
            stage: "media",
            action: "resume",
            reason: "detector=\(detector.rawValue) resume_source=\(plan.resumeSource.rawValue) sent=\(plan.sendsPlay)"
        )
        guard plan.sendsPlay else { return }
        let pausedPID = stored?.pausedPID

        if plan.music {
            sendResume(source: .music, epoch: epoch, pausedPID: pausedPID) {
                self.runPlayerScript("tell application \"Music\" to play")
            }
        }
        if plan.spotify {
            sendResume(source: .spotify, epoch: epoch, pausedPID: pausedPID) {
                self.runPlayerScript("tell application \"Spotify\" to play")
            }
        }
        if plan.mediaRemote {
            sendResume(source: .mediaRemote, epoch: epoch, pausedPID: pausedPID) {
                self.sendCommand("kMRMediaRemoteCommandPlay")
            }
        }
    }

    /// One Play, then a single repeat into the SAME source if it is still not
    /// playing after ~0.4s. A stale epoch (newer pause, or this resume already
    /// finished) drops the repeat. Does not start Music.app.
    private func sendResume(
        source: MediaPlaybackRouting.Source,
        epoch: Int,
        pausedPID: pid_t?,
        play: @escaping () -> Bool
    ) {
        let command = source.rawValue
        let running = source == .mediaRemote || isAppRunning(bundleIdentifier(for: source))
        guard running else {
            logMediaCommand(action: "resume", command: command, sent: false, failure: "app_not_running")
            logResumeConfirmation(source: source, sent: false, confirmed: false)
            return
        }
        let sent = play()
        logMediaCommand(action: "resume", command: command, sent: sent)
        guard sent else {
            logResumeConfirmation(source: source, sent: false, confirmed: false)
            return
        }
        confirmResume(source: source, attempt: 1, sent: true, epoch: epoch, pausedPID: pausedPID, play: play)
    }

    private func confirmResume(
        source: MediaPlaybackRouting.Source,
        attempt: Int,
        sent: Bool,
        epoch: Int,
        pausedPID: pid_t?,
        play: @escaping () -> Bool
    ) {
        mediaQueue.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let currentEpoch = self.resumeEpoch
            self.stateLock.unlock()
            guard currentEpoch == epoch else { return }
            // PID mismatch is telemetry only. Success stays `isSourcePlaying`
            // of this same source; a repeat uses `shouldRepeatPlay` and the
            // same `play` closure. Never Play Music, Spotify, or Now Playing
            // because some other CoreAudio client is running.
            if let pausedPID,
               let currentPID = self.coreAudioRunningOutputPID(),
               MediaPlaybackRouting.coreAudioPIDMismatch(pausedPID: pausedPID, currentPID: currentPID) {
                AppLogger.shared.logPipeline(
                    stage: "media",
                    code: "pid_mismatch",
                    action: "resume",
                    reason: "paused_pid=\(pausedPID) current_pid=\(currentPID)"
                )
            }
            let confirmed = MediaPlaybackRouting.isSourcePlaying(source, snapshot: self.currentSnapshot())
            if confirmed {
                self.logResumeConfirmation(source: source, sent: sent, confirmed: true)
                return
            }
            guard MediaPlaybackRouting.shouldRepeatPlay(attempt: attempt, confirmed: confirmed) else {
                self.logResumeConfirmation(source: source, sent: sent, confirmed: false)
                return
            }
            let repeated = play()
            self.logMediaCommand(action: "resume", command: source.rawValue, sent: repeated)
            self.confirmResume(
                source: source,
                attempt: attempt + 1,
                sent: repeated,
                epoch: epoch,
                pausedPID: pausedPID,
                play: play
            )
        }
    }

    private func bundleIdentifier(for source: MediaPlaybackRouting.Source) -> String {
        switch source {
        case .music: return "com.apple.Music"
        case .spotify: return "com.spotify.client"
        case .mediaRemote, .processTap, .none: return ""
        }
    }

    private func logResumeConfirmation(source: MediaPlaybackRouting.Source, sent: Bool, confirmed: Bool) {
        if confirmed {
            AppLogger.shared.logPipeline(
                stage: "media",
                action: "resume",
                reason: "resume_source=\(source.rawValue) sent=\(sent) confirmed=true"
            )
        } else {
            AppLogger.shared.logPipeline(
                stage: "media",
                code: "resume_not_confirmed",
                action: "resume",
                reason: "source=\(source.rawValue) resume_source=\(source.rawValue) sent=\(sent) confirmed=false"
            )
        }
    }

    private func isAppRunning(_ bundleIdentifier: String) -> Bool {
        NSWorkspace.shared.runningApplications.contains { $0.bundleIdentifier == bundleIdentifier }
    }

    private func currentSnapshot(coreAudioPlaying: Bool? = nil) -> MediaPlaybackRouting.Snapshot {
        MediaPlaybackRouting.Snapshot(
            musicPlaying: isAppleMusicPlaying(),
            spotifyPlaying: isSpotifyPlaying(),
            mediaRemotePlaying: isMediaRemotePlaying(),
            coreAudioPlaying: coreAudioPlaying ?? isCoreAudioOutputPlaying(),
            iokitVideoPlaying: isIOKitVideoPlaying()
        )
    }

    // MARK: - Private Probes

    /// Checks if any non-system process is currently outputting audio via CoreAudio hardware IO.
    /// Accurately detects Electron apps (Yandex Music), web browsers (YouTube/video in Firefox/Chrome/Safari), VLC, etc.
    func isCoreAudioOutputPlaying() -> Bool {
        coreAudioRunningOutputPID() != nil
    }

    /// First non-system PID with a running CoreAudio output, or nil.
    func coreAudioRunningOutputPID() -> pid_t? {
        coreAudioRunningOutputProcesses().first?.pid
    }

    /// All active non-system CoreAudio output processes (excluding SingAR itself).
    func coreAudioRunningOutputProcesses() -> [CoreAudioOutputProcess] {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize) == noErr else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        var processIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &propertyAddress, 0, nil, &dataSize, &processIDs) == noErr else {
            return []
        }

        let myPid = getpid()
        let ignoredBundlePrefixes = [
            "com.apple.audiomxd",
            "systemsoundserverd",
            "com.apple.mediaremoted",
            "com.apple.cmio",
            "com.apple.audio",
            "com.apple.soundanalysisd"
        ]

        var matched: [CoreAudioOutputProcess] = []
        for pidObj in processIDs {
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            var pidAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectGetPropertyData(pidObj, &pidAddr, 0, nil, &pidSize, &pid)
            guard pid != myPid && pid > 0 else { continue }

            var isRunningOut: UInt32 = 0
            var outSize = UInt32(MemoryLayout<UInt32>.size)
            var outAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyIsRunningOutput,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectGetPropertyData(pidObj, &outAddr, 0, nil, &outSize, &isRunningOut)
            guard isRunningOut != 0 else { continue }

            var bundleID: CFString = "" as CFString
            var strSize = UInt32(MemoryLayout<CFString>.size)
            var strAddr = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyBundleID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            withUnsafeMutablePointer(to: &bundleID) { ptr in
                _ = AudioObjectGetPropertyData(pidObj, &strAddr, 0, nil, &strSize, ptr)
            }
            let bId = bundleID as String
            if !ignoredBundlePrefixes.contains(where: { bId.hasPrefix($0) }) {
                AppLogger.shared.log("🎵 MediaController: active audio player found via CoreAudio: PID=\(pid), bundle=\(bId)")
                matched.append(CoreAudioOutputProcess(objectID: pidObj, pid: pid, bundleID: bId))
            }
        }
        return matched
    }

    /// Checks if MediaRemote reports active playback using canonical MRMediaRemoteGetNowPlayingApplicationIsPlaying.
    private func isMediaRemotePlaying() -> Bool {
        // Primary check: MRMediaRemoteGetNowPlayingApplicationIsPlaying (returns Bool directly)
        if let isPlayingSym = symbol("MRMediaRemoteGetNowPlayingApplicationIsPlaying") {
            typealias FnIsPlaying = @convention(c) (DispatchQueue, @convention(block) @escaping (Bool) -> Void) -> Void
            let fn = unsafeBitCast(isPlayingSym, to: FnIsPlaying.self)
            var isPlaying = false
            let sema = DispatchSemaphore(value: 0)
            fn(DispatchQueue.global(qos: .userInitiated)) { playing in
                isPlaying = playing
                sema.signal()
            }
            _ = sema.wait(timeout: .now() + 0.06) // 60ms timeout
            if isPlaying {
                return true
            }
        }

        // Secondary check: NowPlaying Info playback rate (some web/electron players update rate > 0)
        if let getNowPlayingInfo = symbol("MRMediaRemoteGetNowPlayingInfo") {
            typealias FnInfo = @convention(c) (DispatchQueue, @convention(block) @escaping (CFDictionary?) -> Void) -> Void
            let fn = unsafeBitCast(getNowPlayingInfo, to: FnInfo.self)
            var isRatePositive = false
            let sema = DispatchSemaphore(value: 0)
            fn(DispatchQueue.global(qos: .userInitiated)) { dict in
                if let dict = dict as? [String: Any],
                   let rate = (dict["kMRMediaRemoteNowPlayingInfoPlaybackRate"] as? NSNumber)?.doubleValue,
                   rate > 0.0 {
                    isRatePositive = true
                }
                sema.signal()
            }
            _ = sema.wait(timeout: .now() + 0.06)
            if isRatePositive {
                return true
            }
        }

        return false
    }

    /// Checks Apple Music state ONLY if process is actively running in NSWorkspace.
    /// Guarantees Music.app will never be launched if closed.
    private func isAppleMusicPlaying() -> Bool {
        guard NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == "com.apple.Music" }) else {
            return false
        }
        let script = "tell application \"Music\" to get player state"
        if let state = NSAppleScript(source: script)?.executeAndReturnError(nil).stringValue {
            return state.lowercased() == "playing"
        }
        return false
    }

    /// Checks Spotify state ONLY if process is actively running in NSWorkspace.
    private func isSpotifyPlaying() -> Bool {
        guard NSWorkspace.shared.runningApplications.contains(where: { $0.bundleIdentifier == "com.spotify.client" }) else {
            return false
        }
        let script = "tell application \"Spotify\" to get player state"
        if let state = NSAppleScript(source: script)?.executeAndReturnError(nil).stringValue {
            return state.lowercased() == "playing"
        }
        return false
    }

    /// Checks if any application currently holds a display-sleep video assertion (HTML5 video playback).
    /// Ignores generic headphone / audio-out system sleep assertions.
    private func isIOKitVideoPlaying() -> Bool {
        var assertionsByProcess: Unmanaged<CFDictionary>?
        let status = IOPMCopyAssertionsByProcess(&assertionsByProcess)
        guard status == kIOReturnSuccess, let unmanaged = assertionsByProcess else { return false }
        guard let dict = unmanaged.takeRetainedValue() as? [NSNumber: [NSDictionary]] else { return false }
        for (_, assertions) in dict {
            for a in assertions {
                let type = a["AssertType"] as? String ?? ""
                let name = a["AssertName"] as? String ?? ""
                if type == "PreventUserIdleDisplaySleep" && name.contains("video-playing") {
                    return true
                }
            }
        }
        return false
    }

    // MARK: - Media Remote Dispatch

    private func symbol(_ name: String) -> UnsafeMutableRawPointer? {
        guard let handle else { return nil }
        return dlsym(handle, name)
    }

    /// Runs a player AppleScript. Returns false when the script object or the
    /// execution reports an error. The error dictionary is not logged (it can
    /// contain the player UI string).
    @discardableResult
    private func runPlayerScript(_ source: String) -> Bool {
        var error: NSDictionary?
        guard let script = NSAppleScript(source: source) else { return false }
        _ = script.executeAndReturnError(&error)
        return error == nil
    }

    /// `true` only when the private command symbol exists and reports success.
    @discardableResult
    private func sendCommand(_ commandKey: String) -> Bool {
        guard let commandValue = Self.commands[commandKey] else { return false }
        guard let send = symbol("MRMediaRemoteSendCommand") else { return false }
        typealias FnSend = @convention(c) (Int32, AnyObject?) -> Bool
        let fn = unsafeBitCast(send, to: FnSend.self)
        return fn(commandValue, nil)
    }

    private func logMediaCommand(action: String, command: String, sent: Bool, failure: String? = nil) {
        if sent {
            AppLogger.shared.logPipeline(
                stage: "media",
                action: action,
                reason: "command=\(command) sent=true"
            )
        } else {
            let why = failure ?? (command == "MediaRemote" ? "symbol_missing_or_rejected" : "applescript_error")
            AppLogger.shared.logPipeline(
                stage: "media",
                code: "command_not_sent",
                action: action,
                reason: "command=\(command) \(why)"
            )
        }
    }
}
