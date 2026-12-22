import AVFoundation
import Foundation
import MediaPlayer
import Observation
import QuartzCore
import UIKit

@MainActor
@Observable
final class PodcastPlaybackEngine {
    static let shared = PodcastPlaybackEngine()

    // MARK: - Observable Playback State

    var activeMessageId: String?
    var activeConversationId: String?
    var activeTitle: String = "Gtalkie 播客"
    var activeVoiceName: String = "温柔知识女"
    var chunks: [AudioChunkRecord] = []
    var totalExpectedChunks: Int = 0
    var isStreamFinished: Bool = true

    var isPlaying: Bool = false
    var isWaitingForFirstAudio: Bool = false
    var isBufferingNextChunk: Bool = false
    var currentChunkIndex: Int = 0
    var currentParagraphIndex: Int = 0
    var activeWordUTF16Range: Range<Int>? = nil
    var currentTime: Double = 0
    /// Real synthesized audio duration (persisted to message metadata).
    var totalDuration: Double = 0
    /// Full-article virtual timeline duration (real duration for synthesized chunks + estimated for pending chunks).
    var virtualTotalDuration: Double = 0
    var playbackRate: Float = 1.0
    var lastError: String?

    var onDurationUpdated: ((String, Double) -> Void)?
    var onPlaybackRateChanged: ((Float) -> Void)?

    // MARK: - Audio Graph

    private let engine = AVAudioEngine()
    private let playerNode = AVAudioPlayerNode()
    private let timePitch = AVAudioUnitTimePitch()
    private var connectedFormat: AVAudioFormat?

    // Resilient AVAudioPlayer keepalive for lock-screen survival while Gemini is thinking
    private var keepalivePlayer: AVAudioPlayer?
    private var isKeepaliveRunning: Bool = false
    private var keepaliveShowsNowPlaying: Bool = false
    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid

    private enum PlaybackIntent {
        case idle
        case playing
        case paused
    }

    private struct PendingSeekTarget {
        let chunkIndex: Int
        let utf16Offset: Int?
        let localOffsetSeconds: Double?
        let autoPlay: Bool
    }

    var isEffectivelyPlaying: Bool {
        isPlaying || (playbackIntent == .playing && (isWaitingForFirstAudio || isBufferingNextChunk))
    }

    // Scheduling & Monotonic Clock Bookkeeping (drift-free across lock-screen timer throttling)
    private var playbackIntent: PlaybackIntent = .idle
    private var wasPlayingBeforeInterruption: Bool = false
    private var engineConfigInvalidated: Bool = true
    private var sessionToken: UUID = UUID()
    private var playGeneration: Int = 0
    private var anchorTimeSeconds: Double = 0
    private var anchorWallTime: CFTimeInterval = 0
    private var scheduledUpToIndex: Int = -1
    private var progressTimer: Timer?
    private var synthesisTasks: [Task<Void, Never>] = []
    private var alignmentTasks: [Task<Void, Never>] = []
    private var aligningChunkIndices: Set<Int> = []

    private var activeMessageContent: String = ""
    private var activeParagraphs: [MessageParagraph] = []
    private var plannedChunksByIndex: [Int: PendingTextChunk] = [:]
    private var pendingChunksByIndex: [Int: PendingTextChunk] = [:]
    private var failedChunksByIndex: [Int: PendingTextChunk] = [:]
    private var synthesizingIndices: Set<Int> = []
    private var failedIndices: Set<Int> = []
    private var retryCounts: [Int: Int] = [:]
    private var recentTTSRequestDates: [String: [Date]] = [:]
    private var pendingSeekTarget: PendingSeekTarget?

    var hasFailedChunks: Bool { !failedChunksByIndex.isEmpty }
    private var autoPlayOnFirstReady: Bool = true
    private var activeSettings: AppSettings = AppSettings()
    private weak var activeQuotaTracker: QuotaTracker?

    private init() {
        setupAudioGraph()
        setupRemoteCommands()
        observeAudioNotifications()
    }

    private func setupAudioGraph() {
        engine.attach(playerNode)
        engine.attach(timePitch)

        let defaultFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24000, channels: 1, interleaved: false)!
        connectGraph(format: defaultFormat)
    }

    private func connectGraph(format: AVAudioFormat) {
        let wasRunning = engine.isRunning
        if wasRunning {
            engine.stop()
        }
        engine.disconnectNodeOutput(playerNode)
        engine.disconnectNodeOutput(timePitch)

        engine.connect(playerNode, to: timePitch, format: format)
        engine.connect(timePitch, to: engine.mainMixerNode, format: format)
        timePitch.rate = playbackRate
        timePitch.pitch = 0
        connectedFormat = format

        engine.prepare()
        if wasRunning {
            try? engine.start()
        }
    }

    private var isAudioSessionActive: Bool = false
    private var isInBackground: Bool = false

    private func activatePlaybackAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
            try session.setActive(true)
            isAudioSessionActive = true
        } catch {
            print("[PodcastPlaybackEngine] AVAudioSession error: \(error)")
        }
    }

    /// Releases CoreAudio real-time render thread and AVAudioSession when nothing is actively playing or keeping alive,
    /// allowing iOS/iPadOS to immediately suspend the process in background (0% CPU, zero audio contention).
    private func deactivateAudioHardwareIfIdle(stopEngine: Bool, notifyOthers: Bool) {
        guard !isPlaying, !isKeepaliveRunning else { return }
        if engine.isRunning {
            if stopEngine {
                engine.stop()
                engineConfigInvalidated = true
                scheduledUpToIndex = -1
            } else {
                engine.pause()
            }
        }
        if isAudioSessionActive {
            do {
                try AVAudioSession.sharedInstance().setActive(
                    false,
                    options: notifyOthers ? .notifyOthersOnDeactivation : []
                )
                isAudioSessionActive = false
            } catch {
                isAudioSessionActive = false
            }
        }
    }

    func handleAppDidEnterBackground() {
        isInBackground = true
        // Stop foreground UI timer & on-device alignment tasks in background for zero wasted battery
        stopProgressTimer()
        cancelAlignmentTasks()

        if isKeepaliveRunning {
            ensureKeepaliveActiveIfNeeded()
        } else if !isPlaying {
            cancelBackgroundSynthesisTasksIfPaused()
            deactivateAudioHardwareIfIdle(stopEngine: true, notifyOthers: true)
        }
    }

    func handleAppWillEnterForeground() {
        isInBackground = false
        if isPlaying {
            currentTime = computeCurrentClockTime()
            updateActiveWordHighlight(at: currentTime)
            startProgressTimer()
        }
        // Resume exact word alignment for any unaligned synthesized chunks of the active message
        if activeMessageId != nil {
            scheduleExactAlignmentForUnalignedChunks()
        }
    }

    private func cancelBackgroundSynthesisTasksIfPaused() {
        guard playbackIntent != .playing, pendingSeekTarget == nil else { return }
        synthesisTasks.forEach { $0.cancel() }
        synthesisTasks.removeAll()
        synthesizingIndices.removeAll()
    }

    private func cancelAlignmentTasks() {
        alignmentTasks.forEach { $0.cancel() }
        alignmentTasks.removeAll()
        aligningChunkIndices.removeAll()
    }

    private func ensureEngineStarted() {
        activatePlaybackAudioSession()
        if !engine.isRunning {
            engine.prepare()
            do {
                try engine.start()
            } catch {
                print("[PodcastPlaybackEngine] engine start error: \(error)")
            }
        }
    }

    // MARK: - Monotonic Clock Helpers

    private func anchorClock(at playbackSeconds: Double) {
        anchorTimeSeconds = max(0, playbackSeconds)
        anchorWallTime = CACurrentMediaTime()
        currentTime = anchorTimeSeconds
    }

    private func computeCurrentClockTime() -> Double {
        guard isPlaying, !isBufferingNextChunk else { return currentTime }
        let elapsedWall = max(0, CACurrentMediaTime() - anchorWallTime)
        let advanced = anchorTimeSeconds + elapsedWall * Double(playbackRate)
        let upper = max(virtualTotalDuration, totalDuration)
        return min(upper, max(0, advanced))
    }

    // MARK: - Lock-Screen Keepalive During Long Thinking

    private static let silentKeepaliveWAV: Data = {
        let sampleRate: UInt32 = 24000
        let sampleCount = Int(sampleRate) * 2
        var pcm = Data(count: sampleCount * 2)
        pcm.withUnsafeMutableBytes { raw in
            let ptr = raw.bindMemory(to: Int16.self)
            for i in 0..<sampleCount {
                ptr[i] = (i & 1 == 0) ? Int16(1).littleEndian : Int16(-1).littleEndian
            }
        }
        return AudioDiskCache.wrapPCMAsWAV(pcmData: pcm, sampleRate: sampleRate, channels: 1, bitsPerSample: 16)
    }()

    func startThinkingKeepalive(title: String, showAsWaitingForAudio: Bool = true) {
        activeTitle = title
        if showAsWaitingForAudio {
            isWaitingForFirstAudio = true
            keepaliveShowsNowPlaying = true
        }
        beginBackgroundTaskIfNeeded()
        activatePlaybackAudioSession()

        if keepalivePlayer == nil {
            if let player = try? AVAudioPlayer(data: Self.silentKeepaliveWAV, fileTypeHint: AVFileType.wav.rawValue) {
                player.numberOfLoops = -1
                player.volume = 0.02
                player.prepareToPlay()
                keepalivePlayer = player
            }
        }

        if let kp = keepalivePlayer, !kp.isPlaying {
            kp.play()
        }
        isKeepaliveRunning = true

        if showAsWaitingForAudio {
            updateNowPlayingInfo(subtitleOverride: "深度思考中，马上开讲…", forceActiveRate: true)
        }
    }

    private func ensureKeepaliveActiveIfNeeded() {
        guard isKeepaliveRunning else { return }
        activatePlaybackAudioSession()
        if let kp = keepalivePlayer, !kp.isPlaying {
            kp.play()
        }
    }

    func stopThinkingKeepalive(forMessageId messageId: String? = nil) {
        if let messageId, activeMessageId != messageId {
            return
        }
        if isKeepaliveRunning {
            keepalivePlayer?.stop()
            isKeepaliveRunning = false
        }
        keepaliveShowsNowPlaying = false
        isWaitingForFirstAudio = false
        endBackgroundTaskIfNeeded()
        if !isPlaying {
            deactivateAudioHardwareIfIdle(stopEngine: isInBackground, notifyOthers: true)
        }
    }

    private nonisolated static func beginSystemBackgroundTask(
        onExpire: @escaping @Sendable () -> Void
    ) -> UIBackgroundTaskIdentifier {
        UIApplication.shared.beginBackgroundTask(withName: "GtalkieThinkingAndTTS") {
            onExpire()
        }
    }

    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTaskId == .invalid else { return }
        backgroundTaskId = Self.beginSystemBackgroundTask { [weak self] in
            Task { @MainActor in
                self?.endBackgroundTaskIfNeeded()
            }
        }
    }

    private func endBackgroundTaskIfNeeded() {
        guard backgroundTaskId != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskId)
        backgroundTaskId = .invalid
    }

    // MARK: - Streaming Session Lifecycle

    private func shouldUseOpenRouterTTS(settings: AppSettings) -> Bool {
        settings.ttsProvider == .openRouter && KeychainStore.hasOpenRouterAPIKey()
    }

    private func resolvedVoiceDisplayName(settings: AppSettings) -> String {
        if shouldUseOpenRouterTTS(settings: settings) {
            return VoiceOption.displayName(for: settings.openRouterVoiceName)
        }
        return VoiceOption.displayName(for: settings.voiceName)
    }

    /// True if the user is actively listening to OR paused partway through another real message.
    /// Prevents a newly submitted question from hijacking or contaminating an earlier answer!
    private func hasUnfinishedActiveSession(otherThan messageId: String) -> Bool {
        guard let curId = activeMessageId,
              curId != messageId,
              !curId.hasPrefix("_audition_") else {
            return false
        }
        if isPlaying || isBufferingNextChunk || pendingSeekTarget != nil {
            return true
        }
        let total = max(virtualTotalDuration, totalDuration)
        if playbackIntent == .paused && total > 1.0 && currentTime > 0.3 && currentTime < total - 1.0 {
            return true
        }
        return false
    }

    @discardableResult
    func beginStreamingSession(
        messageId: String,
        conversationId: String,
        title: String,
        settings: AppSettings,
        quotaTracker: QuotaTracker,
        respectActivePlayback: Bool = true
    ) -> Bool {
        // Never hijack or cross-contaminate an older message the user is listening to or paused partway through!
        if respectActivePlayback && hasUnfinishedActiveSession(otherThan: messageId) {
            beginBackgroundTaskIfNeeded()
            return false
        }

        stopPlaybackInternal(clearSession: true)
        sessionToken = UUID()
        activeMessageId = messageId
        activeConversationId = conversationId
        activeTitle = title
        activeVoiceName = resolvedVoiceDisplayName(settings: settings)
        activeSettings = settings
        activeQuotaTracker = quotaTracker
        playbackRate = settings.playbackRate
        timePitch.rate = playbackRate
        autoPlayOnFirstReady = settings.autoPlayResponses
        playbackIntent = settings.autoPlayResponses ? .playing : .paused
        isStreamFinished = false
        totalExpectedChunks = 0
        lastError = nil

        startThinkingKeepalive(title: title, showAsWaitingForAudio: settings.autoPlayResponses)
        return true
    }

    func updateStreamingContent(_ content: String, forMessageId messageId: String) {
        guard activeMessageId == messageId else { return }
        activeMessageContent = content
        activeParagraphs = Self.extractParagraphs(from: content)
    }

    func enqueueStreamingChunk(_ chunk: PendingTextChunk, forMessageId messageId: String) {
        guard activeMessageId == messageId else { return }
        plannedChunksByIndex[chunk.chunkIndex] = chunk
        pendingChunksByIndex[chunk.chunkIndex] = chunk
        totalExpectedChunks = max(totalExpectedChunks, chunk.chunkIndex + 1)
        recomputeTimeline()
        pumpSynthesisQueue()
    }

    func markTextStreamFinished(forMessageId messageId: String) {
        guard activeMessageId == messageId else { return }
        isStreamFinished = true
        recomputeTimeline()
        if totalExpectedChunks == 0 || (!autoPlayOnFirstReady && !isPlaying && playbackIntent != .playing) {
            stopThinkingKeepalive(forMessageId: messageId)
        } else {
            pumpSynthesisQueue()
        }
        let keepId = activeMessageId
        Task.detached(priority: .utility) {
            let evicted = AudioDiskCache.shared.enforceCacheLimit(excludingMessageId: keepId)
            for id in evicted {
                await SQLiteDB.shared.deleteAudioChunks(messageId: id)
            }
        }
    }

    // MARK: - Historical / Offline Message Replay & Precision Word Click

    func loadAndPlayMessage(
        message: ChatMessage,
        conversationTitle: String,
        settings: AppSettings,
        quotaTracker: QuotaTracker,
        targetUTF16Offset: Int? = nil,
        startParagraph: Int? = nil,
        forceResynthesize: Bool = false
    ) async {
        let resolvedOffset: Int? = {
            if let off = targetUTF16Offset { return off }
            if let p = startParagraph {
                let paras = message.indexedParagraphs
                if p >= 0 && p < paras.count {
                    return paras[p].utf16Start
                }
            }
            return nil
        }()

        // Fast path: message already loaded in player
        if !forceResynthesize, activeMessageId == message.id {
            if activeMessageContent != message.content {
                activeMessageContent = message.content
                activeParagraphs = message.indexedParagraphs
            }
            if let offset = resolvedOffset {
                jumpToUTF16Offset(offset, autoPlay: true)
            } else {
                togglePlayPause()
            }
            return
        }

        stopPlaybackInternal(clearSession: true)
        sessionToken = UUID()
        activeMessageId = message.id
        activeConversationId = message.conversationId
        activeTitle = conversationTitle
        activeVoiceName = resolvedVoiceDisplayName(settings: settings)
        activeSettings = settings
        activeQuotaTracker = quotaTracker
        activeMessageContent = message.content
        activeParagraphs = message.indexedParagraphs
        playbackRate = settings.playbackRate
        timePitch.rate = playbackRate
        autoPlayOnFirstReady = true
        playbackIntent = .playing
        isStreamFinished = true
        lastError = nil

        if forceResynthesize {
            AudioDiskCache.shared.deleteAudio(for: message.id)
            await SQLiteDB.shared.deleteAudioChunks(messageId: message.id)
            await SQLiteDB.shared.updateMessageAudioDuration(messageId: message.id, duration: 0)
            onDurationUpdated?(message.id, 0)
        }

        let cached = await SQLiteDB.shared.loadAudioChunks(messageId: message.id)
        let normalizedContent = (StreamingAudioChunker.cleanForSpeech(message.content) ?? message.content)
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: " ", with: "")
        var hadCorruptedCache = false
        var validCached = cached.filter { rec in
            let url = AudioDiskCache.shared.resolveURL(for: rec)
            guard FileManager.default.fileExists(atPath: url.path) else { return false }
            let cleanChunk = rec.text
                .replacingOccurrences(of: "\n", with: "")
                .replacingOccurrences(of: " ", with: "")
            let probe = String(cleanChunk.prefix(18))
            if !probe.isEmpty && !normalizedContent.contains(probe) {
                hadCorruptedCache = true
                return false
            }
            return true
        }
        if hadCorruptedCache {
            AudioDiskCache.shared.deleteAudio(for: message.id)
            await SQLiteDB.shared.deleteAudioChunks(messageId: message.id)
            await SQLiteDB.shared.updateMessageAudioDuration(messageId: message.id, duration: 0)
            onDurationUpdated?(message.id, 0)
            validCached = []
        }

        // Backfill exact UTF-16 spans and instant word timings for any legacy cached chunks (charEnd == 0)
        validCached.sort { $0.chunkIndex < $1.chunkIndex }
        var searchCursor = 0
        for i in validCached.indices {
            if validCached[i].charEnd <= validCached[i].charStart {
                if let span = WordAlignmentService.backfillLegacyChunkSpan(
                    chunkText: validCached[i].text,
                    in: message.content,
                    searchFromUTF16: searchCursor
                ) {
                    validCached[i].charStart = span.start
                    validCached[i].charEnd = span.end
                    searchCursor = span.end
                }
            } else {
                searchCursor = max(searchCursor, validCached[i].charEnd)
            }
            if validCached[i].wordTimings.isEmpty && validCached[i].charEnd > validCached[i].charStart {
                let rawSub = substringUTF16(of: message.content, start: validCached[i].charStart, end: validCached[i].charEnd)
                validCached[i].wordTimings = WordAlignmentService.buildEstimatedTimings(
                    rawText: rawSub,
                    baseUTF16Offset: validCached[i].charStart,
                    audioDuration: validCached[i].duration
                )
            }
        }

        let mergeForEngine = !shouldUseOpenRouterTTS(settings: settings)
        let allPending = StreamingAudioChunker.chunkFullText(message.content, mergeShortParagraphs: mergeForEngine)

        // If cached audio already covers the full message (including legacy merged chunks), play 100% offline with zero API calls!
        let cachedChars = validCached.reduce(0) { $0 + $1.text.count }
        let totalPendingChars = max(1, allPending.reduce(0) { $0 + $1.spokenText.count })
        if !validCached.isEmpty && (validCached.count >= allPending.count || Double(cachedChars) >= Double(totalPendingChars) * 0.88) {
            chunks = validCached
            if let firstVoice = chunks.first?.voiceName, !firstVoice.isEmpty {
                activeVoiceName = VoiceOption.displayName(for: firstVoice)
            }
            for rec in chunks {
                plannedChunksByIndex[rec.chunkIndex] = PendingTextChunk(
                    chunkIndex: rec.chunkIndex,
                    paragraphIndex: rec.paragraphIndex,
                    spokenText: rec.text,
                    charStart: rec.charStart,
                    charEnd: rec.charEnd,
                    estimatedDuration: rec.duration
                )
            }
            totalExpectedChunks = (chunks.map(\.chunkIndex).max() ?? -1) + 1
            recomputeTimeline()
            scheduleExactAlignmentForUnalignedChunks()

            if let offset = resolvedOffset {
                jumpToUTF16Offset(offset, autoPlay: true)
            } else if let first = chunks.first {
                playFromChunk(index: first.chunkIndex, offsetSeconds: 0, autoPlay: true)
            }
            return
        }

        // Partial or fresh synthesis: match cached chunks by UTF-16 overlap cleanly
        var matchedCached: [AudioChunkRecord] = []
        var existingIndices = Set<Int>()
        for pending in allPending {
            plannedChunksByIndex[pending.chunkIndex] = pending
            if let hit = validCached.first(where: { $0.chunkIndex == pending.chunkIndex }) {
                var rec = hit
                if rec.charEnd <= rec.charStart {
                    rec.charStart = pending.charStart
                    rec.charEnd = pending.charEnd
                    let rawSub = substringUTF16(of: message.content, start: pending.charStart, end: pending.charEnd)
                    rec.wordTimings = WordAlignmentService.buildEstimatedTimings(
                        rawText: rawSub,
                        baseUTF16Offset: pending.charStart,
                        audioDuration: rec.duration
                    )
                }
                matchedCached.append(rec)
                existingIndices.insert(pending.chunkIndex)
            } else {
                pendingChunksByIndex[pending.chunkIndex] = pending
            }
        }

        chunks = matchedCached.sorted { $0.chunkIndex < $1.chunkIndex }
        totalExpectedChunks = allPending.count
        recomputeTimeline()
        scheduleExactAlignmentForUnalignedChunks()

        if let offset = resolvedOffset {
            jumpToUTF16Offset(offset, autoPlay: true)
        } else if chunks.contains(where: { $0.chunkIndex == 0 }) {
            playFromChunk(index: 0, offsetSeconds: 0, autoPlay: true)
        } else {
            pendingSeekTarget = PendingSeekTarget(chunkIndex: 0, utf16Offset: nil, localOffsetSeconds: 0, autoPlay: true)
            startThinkingKeepalive(title: conversationTitle)
            pumpSynthesisQueue()
        }
    }

    // MARK: - Precision Word-Level Jump

    func jumpToUTF16Offset(_ rawUTF16Offset: Int, autoPlay: Bool = true) {
        guard activeMessageId != nil else { return }
        let totalLen = (activeMessageContent as NSString).length
        let clampedOffset = max(0, min(max(0, totalLen - 1), rawUTF16Offset))

        // Locate the exact chunk containing `clampedOffset`
        guard let targetChunkIdx = chunkIndex(containingUTF16Offset: clampedOffset) else {
            if let first = chunks.first {
                playFromChunk(index: first.chunkIndex, offsetSeconds: 0, autoPlay: autoPlay)
            }
            return
        }

        // Case 1: Target chunk is already synthesized -> exact millisecond seek immediately!
        if let rec = chunks.first(where: { $0.chunkIndex == targetChunkIdx }) {
            pendingSeekTarget = nil
            let localSec = localSeconds(forUTF16Offset: clampedOffset, in: rec)
            playFromChunk(index: rec.chunkIndex, offsetSeconds: localSec, autoPlay: autoPlay)
            return
        }

        // Case 2: Target chunk not yet synthesized -> immediately prioritize & jump on arrival!
        let estLocalSec = estimatedLocalSeconds(forUTF16Offset: clampedOffset, chunkIndex: targetChunkIdx)
        let targetGlobal = chunkStartTime(index: targetChunkIdx) + estLocalSec

        playGeneration += 1
        playerNode.stop()
        isPlaying = false
        stopProgressTimer()
        scheduledUpToIndex = -1

        currentChunkIndex = targetChunkIdx
        anchorClock(at: targetGlobal)
        updateHighlightFromUTF16Offset(clampedOffset)

        pendingSeekTarget = PendingSeekTarget(
            chunkIndex: targetChunkIdx,
            utf16Offset: clampedOffset,
            localOffsetSeconds: estLocalSec,
            autoPlay: autoPlay
        )
        playbackIntent = autoPlay ? .playing : .paused
        isBufferingNextChunk = autoPlay
        autoPlayOnFirstReady = autoPlay

        // If this chunk had previously failed, move it back to pending so clicking retries immediately
        if let failedItem = failedChunksByIndex.removeValue(forKey: targetChunkIdx) {
            failedIndices.remove(targetChunkIdx)
            retryCounts[targetChunkIdx] = 0
            pendingChunksByIndex[targetChunkIdx] = failedItem
        }

        if autoPlay {
            startThinkingKeepalive(title: activeTitle, showAsWaitingForAudio: false)
            updateNowPlayingInfo(subtitleOverride: "正在合成目标段落…")
        }
        pumpSynthesisQueue()
    }

    private func chunkIndex(containingUTF16Offset offset: Int) -> Int? {
        // 1. Exact span containment across synthesized + planned chunks
        var allSpans: [(idx: Int, start: Int, end: Int)] = []
        let maxIdx = max(totalExpectedChunks - 1, max(chunks.map(\.chunkIndex).max() ?? -1, plannedChunksByIndex.keys.max() ?? -1))
        guard maxIdx >= 0 else { return nil }

        for idx in 0...maxIdx {
            if let rec = chunks.first(where: { $0.chunkIndex == idx }), rec.charEnd > rec.charStart {
                allSpans.append((idx, rec.charStart, rec.charEnd))
            } else if let planned = plannedChunksByIndex[idx], planned.charEnd > planned.charStart {
                allSpans.append((idx, planned.charStart, planned.charEnd))
            }
        }

        if let exact = allSpans.first(where: { offset >= $0.start && offset < $0.end }) {
            return exact.idx
        }
        // 2. Fallback: nearest span (e.g. tapped on trailing punctuation or newline between chunks)
        if let nearest = allSpans.min(by: { a, b in
            let distA = offset < a.start ? (a.start - offset) : (offset >= a.end ? (offset - a.end + 1) : 0)
            let distB = offset < b.start ? (b.start - offset) : (offset >= b.end ? (offset - b.end + 1) : 0)
            return distA < distB
        }) {
            return nearest.idx
        }
        return chunks.first?.chunkIndex ?? plannedChunksByIndex.keys.min()
    }

    private func localSeconds(forUTF16Offset offset: Int, in record: AudioChunkRecord) -> Double {
        if !record.wordTimings.isEmpty {
            if let exact = record.wordTimings.first(where: { offset >= $0.charStart && offset < $0.charEnd }) {
                return max(0, min(max(0, record.duration - 0.05), exact.startTime))
            }
            if let after = record.wordTimings.first(where: { $0.charStart >= offset }) {
                return max(0, min(max(0, record.duration - 0.05), after.startTime))
            }
            if let last = record.wordTimings.last {
                return max(0, min(max(0, record.duration - 0.05), last.startTime))
            }
        }
        let span = max(1, record.charEnd - record.charStart)
        let ratio = min(1.0, max(0.0, Double(offset - record.charStart) / Double(span)))
        return max(0, min(max(0, record.duration - 0.05), record.duration * ratio))
    }

    private func estimatedLocalSeconds(forUTF16Offset offset: Int, chunkIndex: Int) -> Double {
        guard let planned = plannedChunksByIndex[chunkIndex] else { return 0 }
        let span = max(1, planned.charEnd - planned.charStart)
        let ratio = min(1.0, max(0.0, Double(offset - planned.charStart) / Double(span)))
        return planned.estimatedDuration * ratio
    }

    // MARK: - RPM-Safe Serial Sliding-Window TTS Pipeline (Priority Seek + Lookahead)

    func retryFailedSynthesis() {
        guard activeMessageId != nil, !failedChunksByIndex.isEmpty else { return }
        for (idx, item) in failedChunksByIndex {
            pendingChunksByIndex[idx] = item
            failedIndices.remove(idx)
            retryCounts[idx] = 0
        }
        failedChunksByIndex.removeAll()
        lastError = nil
        if playbackIntent != .playing {
            playbackIntent = .playing
        }
        pumpSynthesisQueue()
    }

    private func pruneRateLimitWindow(for modelId: String) {
        let cutoff = Date().addingTimeInterval(-62)
        recentTTSRequestDates[modelId] = (recentTTSRequestDates[modelId] ?? []).filter { $0 > cutoff }
    }

    private func spareTTSModel(otherThan modelId: String) -> String? {
        let alt: String
        if modelId == "gemini-3.8-flash-tts" {
            alt = "gemini-3.8-flash-lite-tts"
        } else if modelId == "gemini-3.8-flash-lite-tts" {
            alt = "gemini-3.8-flash-tts"
        } else {
            return nil
        }
        pruneRateLimitWindow(for: alt)
        return (recentTTSRequestDates[alt]?.count ?? 0) < 7 ? alt : nil
    }

    private func waitForTTSRateLimitSlot(modelId: String, token: UUID) async -> Bool {
        let maxCallsPerWindow = 8
        while !Task.isCancelled && sessionToken == token {
            pruneRateLimitWindow(for: modelId)
            let dates = recentTTSRequestDates[modelId] ?? []
            if dates.count < maxCallsPerWindow {
                var updated = dates
                updated.append(Date())
                recentTTSRequestDates[modelId] = updated
                return true
            }
            let oldest = dates[0]
            let waitSec = max(1.0, oldest.addingTimeInterval(62.5).timeIntervalSinceNow)
            try? await Task.sleep(for: .seconds(min(waitSec, 15.0)))
        }
        return false
    }

    private func pumpSynthesisQueue() {
        let useOpenRouter = shouldUseOpenRouterTTS(settings: activeSettings)
        let maxConcurrency = 1
        // Natural-paragraph OpenRouter chunks are shorter, so lookahead 2 keeps seamless playback; Gemini stays at 1
        let lookaheadWindow = useOpenRouter ? 2 : 1
        guard let messageId = activeMessageId else { return }
        if playbackIntent != .playing && pendingSeekTarget == nil {
            return
        }

        let token = sessionToken
        let settings = activeSettings
        let anchorIndex = pendingSeekTarget?.chunkIndex ?? max(currentChunkIndex, 0)
        let windowCeiling = anchorIndex + lookaheadWindow

        while synthesizingIndices.count < maxConcurrency {
            let readyIndices = Set(chunks.map(\.chunkIndex))
            var candidates = pendingChunksByIndex.keys
                .filter { idx in
                    !readyIndices.contains(idx) &&
                    !synthesizingIndices.contains(idx) &&
                    !failedIndices.contains(idx) &&
                    idx >= anchorIndex &&
                    idx <= windowCeiling
                }
                .sorted()

            if let seekIdx = pendingSeekTarget?.chunkIndex,
               pendingChunksByIndex[seekIdx] != nil,
               !readyIndices.contains(seekIdx),
               !synthesizingIndices.contains(seekIdx),
               !failedIndices.contains(seekIdx) {
                candidates.removeAll { $0 == seekIdx }
                candidates.insert(seekIdx, at: 0)
            }

            guard let nextIdx = candidates.first, let item = pendingChunksByIndex[nextIdx] else {
                break
            }

            synthesizingIndices.insert(nextIdx)
            let task = Task<Void, Never> { [weak self] in
                guard let self else { return }
                await self.synthesizeChunk(item: item, messageId: messageId, settings: settings, token: token)
            }
            synthesisTasks.append(task)
        }
    }

    private func synthesizeChunk(
        item: PendingTextChunk,
        messageId: String,
        settings: AppSettings,
        token: UUID,
        overrideModelId: String? = nil
    ) async {
        defer {
            synthesizingIndices.remove(item.chunkIndex)
            if sessionToken == token {
                pumpSynthesisQueue()
            }
        }

        let useOpenRouter = shouldUseOpenRouterTTS(settings: settings)
        let chosenModelId: String
        let chosenVoiceId: String

        if useOpenRouter {
            chosenModelId = settings.openRouterTTSModelId
            chosenVoiceId = settings.openRouterVoiceName
        } else {
            if let tracker = activeQuotaTracker, !tracker.canSendNewRequest(settings: settings) {
                if sessionToken == token {
                    pendingChunksByIndex.removeAll()
                    lastError = "已触发本月额度上限，停止合成新语音段（已缓存段落仍可收听）。"
                    stopThinkingKeepalive()
                }
                return
            }
            chosenModelId = overrideModelId ?? settings.ttsModelId
            chosenVoiceId = settings.voiceName
            guard await waitForTTSRateLimitSlot(modelId: chosenModelId, token: token) else { return }
        }

        do {
            let response: TTSAudioResponse
            if useOpenRouter {
                response = try await OpenRouterClient.shared.synthesizeSpeech(
                    text: item.spokenText,
                    modelId: chosenModelId,
                    voiceId: chosenVoiceId,
                    styleInstruction: settings.effectiveChineseDeliveryStyle
                )
            } else {
                response = try await GeminiClient.shared.synthesizeSpeech(
                    text: item.spokenText,
                    modelId: chosenModelId,
                    voiceName: chosenVoiceId,
                    styleInstruction: settings.effectiveDeliveryStyle
                )
            }

            let saved = try AudioDiskCache.shared.saveAudioData(
                response.audioData,
                mimeType: response.mimeType,
                messageId: messageId,
                chunkIndex: item.chunkIndex
            )

            // Instant 0ms punctuation-weighted word timings against exact raw message substring
            let rawSub: String = {
                if item.charEnd > item.charStart {
                    let sub = substringUTF16(of: activeMessageContent, start: item.charStart, end: item.charEnd)
                    if !sub.isEmpty { return sub }
                }
                return item.spokenText
            }()
            let instantTimings = WordAlignmentService.buildEstimatedTimings(
                rawText: rawSub,
                baseUTF16Offset: item.charStart,
                audioDuration: saved.duration
            )

            let record = AudioChunkRecord(
                messageId: messageId,
                chunkIndex: item.chunkIndex,
                text: item.spokenText,
                paragraphIndex: item.paragraphIndex,
                filePath: saved.relativePath,
                duration: saved.duration,
                voiceName: chosenVoiceId,
                ttsModelId: chosenModelId,
                createdAt: Date(),
                charStart: item.charStart,
                charEnd: item.charEnd,
                wordTimings: instantTimings,
                isExactAlignment: false
            )
            await SQLiteDB.shared.upsertAudioChunk(record)

            if !useOpenRouter, let usage = response.usage, let tracker = activeQuotaTracker {
                await tracker.record(
                    category: .tts,
                    modelId: chosenModelId,
                    promptTokens: usage.prompt,
                    cachedTokens: usage.cached,
                    outputTokens: usage.candidates,
                    thoughtTokens: usage.thoughts,
                    audioOutputTokens: max(usage.audioOutput, usage.candidates),
                    groundingCalls: 0
                )
            }

            guard sessionToken == token, activeMessageId == messageId else { return }

            pendingChunksByIndex.removeValue(forKey: record.chunkIndex)
            failedChunksByIndex.removeValue(forKey: record.chunkIndex)
            failedIndices.remove(record.chunkIndex)
            lastError = nil
            chunks.removeAll { $0.chunkIndex == record.chunkIndex }
            chunks.append(record)
            chunks.sort { $0.chunkIndex < $1.chunkIndex }
            recomputeTimeline()

            // Fire low-priority on-device SpeechAnalyzer forced alignment (foreground only)
            scheduleExactAlignment(for: record, rawSubstring: rawSub, fileURL: saved.url, token: token)

            await SQLiteDB.shared.updateMessageAudioDuration(messageId: messageId, duration: totalDuration)
            onDurationUpdated?(messageId, totalDuration)

            if let seek = pendingSeekTarget, seek.chunkIndex == record.chunkIndex {
                pendingSeekTarget = nil
                autoPlayOnFirstReady = false
                stopThinkingKeepalive()
                let localSec: Double
                if let offset = seek.utf16Offset {
                    localSec = localSeconds(forUTF16Offset: offset, in: record)
                } else {
                    localSec = min(max(0, record.duration - 0.05), seek.localOffsetSeconds ?? 0)
                }
                playFromChunk(index: record.chunkIndex, offsetSeconds: localSec, autoPlay: seek.autoPlay)
            } else if playbackIntent == .playing {
                if pendingSeekTarget == nil && record.chunkIndex == 0 && autoPlayOnFirstReady && !isPlaying {
                    autoPlayOnFirstReady = false
                    stopThinkingKeepalive()
                    playFromChunk(index: 0, offsetSeconds: 0, autoPlay: true)
                } else if isBufferingNextChunk && record.chunkIndex == currentChunkIndex {
                    isBufferingNextChunk = false
                    playFromChunk(index: record.chunkIndex, offsetSeconds: 0, autoPlay: true)
                } else if isPlaying {
                    scheduleContiguousFollowupChunks()
                }
            }
            updateNowPlayingInfo()
        } catch {
            guard sessionToken == token else { return }
            let attempts = (retryCounts[item.chunkIndex] ?? 0) + 1
            retryCounts[item.chunkIndex] = attempts

            if case GeminiError.rateLimited(let retrySec, _) = error {
                if !useOpenRouter {
                    if overrideModelId == nil, let altModel = spareTTSModel(otherThan: chosenModelId), !Task.isCancelled {
                        lastError = "主语音通道达 10 次/分上限，已自动切换备用通道继续合成…"
                        await synthesizeChunk(item: item, messageId: messageId, settings: settings, token: token, overrideModelId: altModel)
                        return
                    }
                    if attempts <= 4 && !Task.isCancelled {
                        let fallbackWaits = [12.0, 22.0, 35.0, 50.0]
                        let waitSeconds = max(retrySec ?? 0, fallbackWaits[min(attempts - 1, fallbackWaits.count - 1)]) + 1.0
                        lastError = "语音触发 Google 10 次/分限流，约 \(Int(ceil(waitSeconds))) 秒后自动重试（第 \(item.chunkIndex + 1) 段）…"
                        try? await Task.sleep(for: .seconds(waitSeconds))
                        return
                    }
                } else if attempts <= 3 && !Task.isCancelled {
                    let fallbackWaits = [5.0, 12.0, 25.0]
                    let waitSeconds = max(retrySec ?? 0, fallbackWaits[min(attempts - 1, fallbackWaits.count - 1)]) + 1.0
                    lastError = "OpenRouter 语音触发限流，约 \(Int(ceil(waitSeconds))) 秒后自动重试（第 \(item.chunkIndex + 1) 段）…"
                    try? await Task.sleep(for: .seconds(waitSeconds))
                    return
                }
            } else if attempts <= 2 && !Task.isCancelled {
                try? await Task.sleep(for: .seconds(Double(attempts) * 2.0))
                return
            }

            failedIndices.insert(item.chunkIndex)
            failedChunksByIndex[item.chunkIndex] = item
            pendingChunksByIndex.removeValue(forKey: item.chunkIndex)
            lastError = "第 \(item.chunkIndex + 1) 段语音合成失败：\n\(error.localizedDescription)"
            if item.chunkIndex == 0 || pendingSeekTarget?.chunkIndex == item.chunkIndex {
                pendingSeekTarget = nil
                isBufferingNextChunk = false
                stopThinkingKeepalive()
            }
        }
    }

    // MARK: - On-Device SpeechAnalyzer Exact Word Alignment (Background-Safe, Serialized)

    private func scheduleExactAlignmentForUnalignedChunks() {
        guard !isInBackground, let msgId = activeMessageId, !msgId.hasPrefix("_audition_") else { return }
        let token = sessionToken
        // Prioritize current chunk first, then forward chunks
        let ordered = chunks
            .filter { !$0.isExactAlignment && $0.charEnd > $0.charStart && !aligningChunkIndices.contains($0.chunkIndex) }
            .sorted { a, b in
                let da = abs(a.chunkIndex - currentChunkIndex)
                let db = abs(b.chunkIndex - currentChunkIndex)
                return da < db
            }
        for rec in ordered {
            let rawSub = substringUTF16(of: activeMessageContent, start: rec.charStart, end: rec.charEnd)
            guard !rawSub.isEmpty else { continue }
            let url = AudioDiskCache.shared.resolveURL(for: rec)
            scheduleExactAlignment(for: rec, rawSubstring: rawSub, fileURL: url, token: token)
        }
    }

    private func scheduleExactAlignment(
        for record: AudioChunkRecord,
        rawSubstring: String,
        fileURL: URL,
        token: UUID
    ) {
        guard !isInBackground,
              !record.isExactAlignment,
              !record.messageId.hasPrefix("_audition_"),
              !aligningChunkIndices.contains(record.chunkIndex) else {
            return
        }
        aligningChunkIndices.insert(record.chunkIndex)
        let msgId = record.messageId
        let cIdx = record.chunkIndex
        let charStart = record.charStart
        let charEnd = record.charEnd
        let dur = record.duration

        let task = Task<Void, Never>(priority: .utility) { [weak self] in
            let exactTimings = await WordAlignmentService.shared.alignAudioFile(
                url: fileURL,
                rawText: rawSubstring,
                baseUTF16Offset: charStart,
                audioDuration: dur
            )
            await MainActor.run {
                guard let self else { return }
                self.aligningChunkIndices.remove(cIdx)
                guard !Task.isCancelled,
                      self.sessionToken == token,
                      self.activeMessageId == msgId,
                      let exactTimings,
                      !exactTimings.isEmpty else {
                    return
                }
                if let idx = self.chunks.firstIndex(where: { $0.chunkIndex == cIdx }) {
                    self.chunks[idx].wordTimings = exactTimings
                    self.chunks[idx].isExactAlignment = true
                }
                if self.currentChunkIndex == cIdx {
                    self.updateActiveWordHighlight(at: self.computeCurrentClockTime())
                }
                Task {
                    await SQLiteDB.shared.updateAudioChunkAlignment(
                        messageId: msgId,
                        chunkIndex: cIdx,
                        charStart: charStart,
                        charEnd: charEnd,
                        wordTimings: exactTimings,
                        isExact: true
                    )
                }
            }
        }
        alignmentTasks.append(task)
    }

    // MARK: - Playback Controls

    func togglePlayPause() {
        if isPlaying || playbackIntent == .playing {
            pause()
        } else {
            resume()
        }
    }

    func pause(fromSystemInterruption: Bool = false) {
        if !fromSystemInterruption {
            wasPlayingBeforeInterruption = false
        }
        guard isPlaying || isWaitingForFirstAudio || isBufferingNextChunk || playbackIntent == .playing else {
            playbackIntent = .paused
            autoPlayOnFirstReady = false
            return
        }
        playbackIntent = .paused
        autoPlayOnFirstReady = false
        pendingSeekTarget = nil
        isBufferingNextChunk = false
        stopThinkingKeepalive()

        if isPlaying {
            currentTime = computeCurrentClockTime()
            anchorTimeSeconds = currentTime
            playerNode.pause()
            isPlaying = false
            stopProgressTimer()
        }
        cancelBackgroundSynthesisTasksIfPaused()
        deactivateAudioHardwareIfIdle(
            stopEngine: isInBackground || fromSystemInterruption,
            notifyOthers: !fromSystemInterruption
        )
        updateNowPlayingInfo()
    }

    func resume() {
        guard activeMessageId != nil else { return }
        playbackIntent = .playing
        wasPlayingBeforeInterruption = false

        let upper = max(virtualTotalDuration, totalDuration)
        if chunks.isEmpty && pendingChunksByIndex.isEmpty {
            autoPlayOnFirstReady = true
            startThinkingKeepalive(title: activeTitle)
            pumpSynthesisQueue()
            return
        }

        if upper > 0 && currentTime >= upper - 0.1 && isStreamFinished && pendingChunksByIndex.isEmpty {
            if let first = chunks.first {
                playFromChunk(index: first.chunkIndex, offsetSeconds: 0, autoPlay: true)
            }
            return
        }

        // If currentChunkIndex isn't synthesized yet, prioritize synthesizing it now
        if !chunks.contains(where: { $0.chunkIndex == currentChunkIndex }) {
            let localOff = max(0, currentTime - chunkStartTime(index: currentChunkIndex))
            pendingSeekTarget = PendingSeekTarget(
                chunkIndex: currentChunkIndex,
                utf16Offset: nil,
                localOffsetSeconds: localOff,
                autoPlay: true
            )
            isBufferingNextChunk = true
            pumpSynthesisQueue()
            return
        }

        ensureEngineStarted()
        if engineConfigInvalidated || scheduledUpToIndex < currentChunkIndex {
            let chunkStart = chunkStartTime(index: currentChunkIndex)
            let localOffset = max(0, currentTime - chunkStart)
            playFromChunk(index: currentChunkIndex, offsetSeconds: localOffset, autoPlay: true)
        } else {
            anchorClock(at: currentTime)
            playerNode.play()
            isPlaying = true
            startProgressTimer()
            updateNowPlayingInfo()
            pumpSynthesisQueue()
        }
    }

    func stop() {
        stopPlaybackInternal(clearSession: true)
    }

    func setPlaybackRate(_ rate: Float, notifyOwner: Bool = false) {
        let clamped = max(0.8, min(2.0, (rate * 10).rounded() / 10))
        if isPlaying {
            anchorClock(at: computeCurrentClockTime())
        }
        playbackRate = clamped
        timePitch.rate = clamped
        updateNowPlayingInfo()
        if notifyOwner {
            onPlaybackRateChanged?(clamped)
        }
    }

    func skip(by deltaSeconds: Double) {
        let upper = max(virtualTotalDuration, totalDuration)
        guard upper > 0 else { return }
        let nowPos = computeCurrentClockTime()
        let target = max(0, min(upper - 0.05, nowPos + deltaSeconds))
        seek(to: target)
    }

    /// Lightweight live preview while the user is dragging a scrubber bar (updates highlighted word without restarting audio).
    func previewScrub(to globalSeconds: Double) {
        let upper = max(virtualTotalDuration, totalDuration)
        guard upper > 0 else { return }
        let clamped = max(0, min(upper, globalSeconds))
        updateActiveWordHighlight(at: clamped)
    }

    /// Seeks cleanly to ANY timestamp along the full-article virtual timeline (including unsynthesized chunks!).
    func seek(to globalSeconds: Double, autoPlay: Bool? = nil) {
        let maxIdx = maxChunkIndex
        guard maxIdx >= 0 else { return }
        let upper = max(virtualTotalDuration, totalDuration)
        guard upper > 0 else { return }

        let clamped = max(0, min(upper, globalSeconds))
        let shouldPlay = autoPlay ?? (isPlaying || playbackIntent == .playing)

        var acc: Double = 0
        for idx in 0...maxIdx {
            let dur = chunkDuration(index: idx)
            if clamped <= acc + dur || idx == maxIdx {
                let localOffset = max(0, min(max(0, dur - 0.05), clamped - acc))

                if chunks.contains(where: { $0.chunkIndex == idx }) {
                    pendingSeekTarget = nil
                    playFromChunk(index: idx, offsetSeconds: localOffset, autoPlay: shouldPlay)
                    updateActiveWordHighlight(at: clamped)
                    return
                }

                // Target chunk not yet synthesized: immediately prioritize synthesizing it & jump to exact second!
                playGeneration += 1
                playerNode.stop()
                isPlaying = false
                stopProgressTimer()
                scheduledUpToIndex = -1

                currentChunkIndex = idx
                anchorClock(at: clamped)
                updateActiveWordHighlight(at: clamped)

                if let failedItem = failedChunksByIndex.removeValue(forKey: idx) {
                    failedIndices.remove(idx)
                    retryCounts[idx] = 0
                    pendingChunksByIndex[idx] = failedItem
                }

                pendingSeekTarget = PendingSeekTarget(
                    chunkIndex: idx,
                    utf16Offset: nil,
                    localOffsetSeconds: localOffset,
                    autoPlay: shouldPlay
                )
                playbackIntent = shouldPlay ? .playing : .paused
                isBufferingNextChunk = shouldPlay
                if shouldPlay {
                    startThinkingKeepalive(title: activeTitle, showAsWaitingForAudio: false)
                    updateNowPlayingInfo(subtitleOverride: "正在缓冲第 \(idx + 1) 段…")
                    pumpSynthesisQueue()
                } else {
                    updateNowPlayingInfo()
                }
                return
            }
            acc += dur
        }
    }

    func jumpToChunk(index: Int) {
        if chunks.contains(where: { $0.chunkIndex == index }) {
            pendingSeekTarget = nil
            playFromChunk(index: index, offsetSeconds: 0, autoPlay: true)
        } else {
            let startSec = chunkStartTime(index: index)
            seek(to: startSec, autoPlay: true)
        }
    }

    // MARK: - Core Chunk Scheduling (Gapless AVAudioPlayerNode)

    private func playFromChunk(index: Int, offsetSeconds: Double, autoPlay: Bool = true) {
        guard let record = chunks.first(where: { $0.chunkIndex == index }) else {
            if !isStreamFinished || pendingChunksByIndex[index] != nil {
                isBufferingNextChunk = autoPlay
                currentChunkIndex = index
                if autoPlay {
                    pendingSeekTarget = PendingSeekTarget(chunkIndex: index, utf16Offset: nil, localOffsetSeconds: offsetSeconds, autoPlay: true)
                    pumpSynthesisQueue()
                }
            }
            return
        }

        let fileURL = AudioDiskCache.shared.resolveURL(for: record)
        guard let file = try? AVAudioFile(forReading: fileURL), file.length > 0 else {
            if let next = chunks.first(where: { $0.chunkIndex > index }) {
                playFromChunk(index: next.chunkIndex, offsetSeconds: 0, autoPlay: autoPlay)
            }
            return
        }

        if connectedFormat == nil ||
            connectedFormat?.sampleRate != file.processingFormat.sampleRate ||
            connectedFormat?.channelCount != file.processingFormat.channelCount {
            connectGraph(format: file.processingFormat)
        }

        stopThinkingKeepalive()
        if autoPlay {
            ensureEngineStarted()
        }

        playGeneration += 1
        let gen = playGeneration
        playerNode.stop()
        scheduledUpToIndex = index - 1
        currentChunkIndex = index
        isBufferingNextChunk = false

        let safeOffset = max(0, min(max(0, record.duration - 0.05), offsetSeconds))
        let globalPos = chunkStartTime(index: index) + safeOffset
        anchorClock(at: globalPos)
        updateActiveWordHighlight(at: globalPos)

        if autoPlay {
            let scheduled = scheduleChunkFile(record: record, file: file, startSeconds: safeOffset, generation: gen)
            guard scheduled else {
                handleChunkCompleted(chunkIndex: index, generation: gen)
                return
            }
            scheduledUpToIndex = index
            engineConfigInvalidated = false
            scheduleContiguousFollowupChunks(generation: gen)

            playbackIntent = .playing
            autoPlayOnFirstReady = false
            playerNode.play()
            isPlaying = true
            startProgressTimer()
            pumpSynthesisQueue()
        } else {
            engineConfigInvalidated = true
            isPlaying = false
            stopProgressTimer()
        }
        updateNowPlayingInfo()
    }

    private func scheduleContiguousFollowupChunks(generation: Int? = nil) {
        let gen = generation ?? playGeneration
        var next = scheduledUpToIndex + 1
        while let rec = chunks.first(where: { $0.chunkIndex == next }) {
            let url = AudioDiskCache.shared.resolveURL(for: rec)
            guard let file = try? AVAudioFile(forReading: url), file.length > 0 else { break }
            if let cf = connectedFormat,
               (cf.sampleRate != file.processingFormat.sampleRate || cf.channelCount != file.processingFormat.channelCount) {
                break
            }
            guard scheduleChunkFile(record: rec, file: file, startSeconds: 0, generation: gen) else { break }
            scheduledUpToIndex = next
            next += 1
        }
    }

    @discardableResult
    private func scheduleChunkFile(record: AudioChunkRecord, file: AVAudioFile, startSeconds: Double, generation: Int) -> Bool {
        let sr = file.processingFormat.sampleRate
        let startFrame = AVAudioFramePosition(max(0, startSeconds * sr))
        let remainingFrames = max(0, file.length - startFrame)
        guard remainingFrames > 0 else { return false }

        let chunkIdx = record.chunkIndex
        let handler = Self.makeAudioCompletionHandler { [weak self] in
            Task { @MainActor in
                self?.handleChunkCompleted(chunkIndex: chunkIdx, generation: generation)
            }
        }
        playerNode.scheduleSegment(
            file,
            startingFrame: startFrame,
            frameCount: AVAudioFrameCount(remainingFrames),
            at: nil,
            completionCallbackType: .dataPlayedBack,
            completionHandler: handler
        )
        return true
    }

    private nonisolated static func makeAudioCompletionHandler(
        _ onComplete: @escaping @Sendable () -> Void
    ) -> @Sendable (AVAudioPlayerNodeCompletionCallbackType) -> Void {
        return { _ in
            onComplete()
        }
    }

    private func handleChunkCompleted(chunkIndex: Int, generation: Int) {
        guard generation == playGeneration else { return }
        let nextIndex = chunkIndex + 1

        if chunks.contains(where: { $0.chunkIndex == nextIndex }) {
            currentChunkIndex = nextIndex
            let nextStart = chunkStartTime(index: nextIndex)
            anchorClock(at: nextStart)
            updateActiveWordHighlight(at: nextStart)
            if scheduledUpToIndex < nextIndex {
                playFromChunk(index: nextIndex, offsetSeconds: 0, autoPlay: isPlaying)
            } else {
                scheduleContiguousFollowupChunks(generation: generation)
                pumpSynthesisQueue()
            }
            updateNowPlayingInfo()
        } else if !isStreamFinished || (pendingChunksByIndex[nextIndex] != nil && !failedIndices.contains(nextIndex)) {
            currentChunkIndex = nextIndex
            let nextStart = chunkStartTime(index: nextIndex)
            anchorClock(at: nextStart)
            if playbackIntent == .playing {
                isBufferingNextChunk = true
                pumpSynthesisQueue()
                updateNowPlayingInfo(subtitleOverride: "缓冲下一段语音…")
            }
        } else {
            isPlaying = false
            playbackIntent = .paused
            isBufferingNextChunk = false
            engineConfigInvalidated = true
            let endPos = max(virtualTotalDuration, totalDuration)
            anchorClock(at: endPos)
            activeWordUTF16Range = nil
            stopProgressTimer()
            if activeMessageId?.hasPrefix("_audition_") == true {
                stopPlaybackInternal(clearSession: true)
            } else {
                deactivateAudioHardwareIfIdle(stopEngine: true, notifyOthers: true)
                updateNowPlayingInfo()
            }
        }
    }

    // MARK: - Full-Article Timeline Math & Real-Time Word Highlighting

    private var maxChunkIndex: Int {
        max(
            totalExpectedChunks - 1,
            max(chunks.map(\.chunkIndex).max() ?? -1, plannedChunksByIndex.keys.max() ?? -1)
        )
    }

    private func chunkDuration(index: Int) -> Double {
        if let rec = chunks.first(where: { $0.chunkIndex == index }) {
            return rec.duration
        }
        if let planned = plannedChunksByIndex[index] {
            return planned.estimatedDuration
        }
        return 0
    }

    func chunkStartTime(index: Int) -> Double {
        guard index > 0 else { return 0 }
        var acc: Double = 0
        for i in 0..<index {
            acc += chunkDuration(index: i)
        }
        return acc
    }

    private func recomputeTimeline() {
        let oldChunkStart = chunkStartTime(index: currentChunkIndex)
        let localBefore = max(0, computeCurrentClockTime() - oldChunkStart)

        totalDuration = chunks.reduce(0) { $0 + $1.duration }
        let maxIdx = maxChunkIndex
        if maxIdx >= 0 {
            var vTotal = 0.0
            for i in 0...maxIdx {
                vTotal += chunkDuration(index: i)
            }
            virtualTotalDuration = max(totalDuration, vTotal)
        } else {
            virtualTotalDuration = totalDuration
        }

        // Preserve exact local position inside currentChunkIndex if an earlier chunk's real duration adjusted the timeline
        let newChunkStart = chunkStartTime(index: currentChunkIndex)
        if abs(newChunkStart - oldChunkStart) > 0.001 && activeMessageId != nil {
            anchorClock(at: newChunkStart + localBefore)
        }
    }

    private func updateActiveWordHighlight(at globalTime: Double) {
        let maxIdx = maxChunkIndex
        guard maxIdx >= 0 else { return }

        var acc: Double = 0
        for idx in 0...maxIdx {
            let dur = chunkDuration(index: idx)
            if globalTime <= acc + dur || idx == maxIdx {
                let localTime = max(0, globalTime - acc)

                if let rec = chunks.first(where: { $0.chunkIndex == idx }) {
                    if let timing = findWordTiming(at: localTime, in: rec.wordTimings) {
                        let newRange = timing.charStart..<timing.charEnd
                        if activeWordUTF16Range != newRange {
                            activeWordUTF16Range = newRange
                        }
                        updateParagraphIndex(forUTF16Offset: timing.charStart, fallback: rec.paragraphIndex)
                    } else if rec.charEnd > rec.charStart {
                        let span = rec.charEnd - rec.charStart
                        let ratio = dur > 0 ? min(0.999, max(0, localTime / dur)) : 0
                        let estOff = rec.charStart + Int(Double(span) * ratio)
                        updateHighlightFromUTF16Offset(estOff)
                    } else if currentParagraphIndex != rec.paragraphIndex {
                        currentParagraphIndex = rec.paragraphIndex
                    }
                    return
                }

                // Unsynthesized chunk (e.g. while scrubbing ahead): estimate word highlight cleanly
                if let planned = plannedChunksByIndex[idx], planned.charEnd > planned.charStart {
                    let span = planned.charEnd - planned.charStart
                    let ratio = dur > 0 ? min(0.999, max(0, localTime / dur)) : 0
                    let estOff = planned.charStart + Int(Double(span) * ratio)
                    updateHighlightFromUTF16Offset(estOff)
                }
                return
            }
            acc += dur
        }
    }

    private func updateHighlightFromUTF16Offset(_ utf16Offset: Int) {
        if let para = activeParagraphs.first(where: { utf16Offset >= $0.utf16Start && utf16Offset < $0.utf16End }) {
            if currentParagraphIndex != para.index {
                currentParagraphIndex = para.index
            }
            let local = utf16Offset - para.utf16Start
            let tokens = WordAlignmentService.tokenizeDisplayWords(para.text)
            if let hit = tokens.first(where: { local >= $0.location && local < $0.location + $0.length }) {
                let range = (para.utf16Start + hit.location)..<(para.utf16Start + hit.location + hit.length)
                if activeWordUTF16Range != range {
                    activeWordUTF16Range = range
                }
            }
        }
    }

    private func updateParagraphIndex(forUTF16Offset utf16Offset: Int, fallback: Int) {
        if let para = activeParagraphs.first(where: { utf16Offset >= $0.utf16Start && utf16Offset < $0.utf16End }) {
            if currentParagraphIndex != para.index {
                currentParagraphIndex = para.index
            }
        } else if currentParagraphIndex != fallback {
            currentParagraphIndex = fallback
        }
    }

    /// Binary search for the word active at `localTime` seconds within a chunk.
    private func findWordTiming(at localTime: Double, in timings: [WordTiming]) -> WordTiming? {
        guard !timings.isEmpty else { return nil }
        var lo = 0
        var hi = timings.count - 1
        var best = 0
        while lo <= hi {
            let mid = (lo + hi) >> 1
            if timings[mid].startTime <= localTime {
                best = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        return timings[best]
    }

    private func startProgressTimer() {
        stopProgressTimer()
        // Never run foreground UI timer in background (Lock Screen Now Playing runs in hardware)
        guard !isInBackground else { return }
        progressTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickProgress()
            }
        }
        progressTimer?.tolerance = 0.03
    }

    private func stopProgressTimer() {
        progressTimer?.invalidate()
        progressTimer = nil
    }

    private func tickProgress() {
        guard isPlaying, !isBufferingNextChunk else { return }
        let now = computeCurrentClockTime()
        currentTime = now

        let maxIdx = maxChunkIndex
        if maxIdx >= 0 {
            var acc: Double = 0
            for idx in 0...maxIdx {
                let dur = chunkDuration(index: idx)
                if now <= acc + dur || idx == maxIdx {
                    if currentChunkIndex != idx {
                        currentChunkIndex = idx
                    }
                    break
                }
                acc += dur
            }
        }
        updateActiveWordHighlight(at: now)
    }

    private func stopPlaybackInternal(clearSession: Bool) {
        playGeneration += 1
        playbackIntent = .idle
        wasPlayingBeforeInterruption = false
        engineConfigInvalidated = true
        autoPlayOnFirstReady = false
        stopThinkingKeepalive()
        stopProgressTimer()
        playerNode.stop()
        isPlaying = false
        isBufferingNextChunk = false
        scheduledUpToIndex = -1
        deactivateAudioHardwareIfIdle(stopEngine: true, notifyOthers: true)

        if clearSession {
            synthesisTasks.forEach { $0.cancel() }
            synthesisTasks.removeAll()
            cancelAlignmentTasks()
            plannedChunksByIndex.removeAll()
            pendingChunksByIndex.removeAll()
            failedChunksByIndex.removeAll()
            synthesizingIndices.removeAll()
            failedIndices.removeAll()
            retryCounts.removeAll()
            pendingSeekTarget = nil
            activeMessageId = nil
            activeConversationId = nil
            activeMessageContent = ""
            activeParagraphs = []
            activeWordUTF16Range = nil
            chunks = []
            currentChunkIndex = 0
            currentParagraphIndex = 0
            currentTime = 0
            anchorTimeSeconds = 0
            totalDuration = 0
            virtualTotalDuration = 0
            totalExpectedChunks = 0
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
    }

    // MARK: - Helpers

    private func substringUTF16(of text: String, start: Int, end: Int) -> String {
        let ns = text as NSString
        let len = ns.length
        let s = max(0, min(len, start))
        let e = max(s, min(len, end))
        guard e > s else { return "" }
        return ns.substring(with: NSRange(location: s, length: e - s))
    }

    private static func extractParagraphs(from content: String) -> [MessageParagraph] {
        let dummy = ChatMessage(
            id: "",
            conversationId: "",
            role: .assistant,
            content: content,
            thoughtSummary: "",
            searchQueries: [],
            groundingSources: [],
            retrievedSnippets: [],
            createdAt: .distantPast,
            modelId: "",
            totalAudioDuration: 0
        )
        return dummy.indexedParagraphs
    }

    // MARK: - Voice Sample Audition

    func auditionVoice(voiceName: String, settings: AppSettings, quotaTracker: QuotaTracker) async throws {
        let displayName = VoiceOption.displayName(for: voiceName)
        let sample = "你好，我是\(displayName)。散步的时候把手机锁屏放进口袋，我就像私人播客一样慢慢把深度话题讲给你听。"
        let resp: TTSAudioResponse
        let usedModelId: String

        if settings.ttsProvider == .openRouter {
            usedModelId = settings.openRouterTTSModelId
            resp = try await OpenRouterClient.shared.synthesizeSpeech(
                text: sample,
                modelId: usedModelId,
                voiceId: voiceName,
                styleInstruction: settings.effectiveChineseDeliveryStyle
            )
        } else {
            guard quotaTracker.canSendNewRequest(settings: settings) else {
                if case .hardStopped(let spent, let limit) = quotaTracker.state(for: settings) {
                    throw GeminiError.quotaExceeded(spent: spent, limit: limit)
                }
                throw GeminiError.quotaExceeded(spent: quotaTracker.totalMonthlyUSD, limit: settings.hardStopUSD)
            }
            usedModelId = settings.ttsModelId
            resp = try await GeminiClient.shared.synthesizeSpeech(
                text: sample,
                modelId: usedModelId,
                voiceName: voiceName,
                styleInstruction: settings.effectiveDeliveryStyle
            )
            if let usage = resp.usage {
                await quotaTracker.record(
                    category: .tts,
                    modelId: usedModelId,
                    promptTokens: usage.prompt,
                    cachedTokens: usage.cached,
                    outputTokens: usage.candidates,
                    thoughtTokens: usage.thoughts,
                    audioOutputTokens: max(usage.audioOutput, usage.candidates),
                    groundingCalls: 0
                )
            }
        }

        let auditionId = "_audition_\(voiceName)"
        let saved = try AudioDiskCache.shared.saveAudioData(
            resp.audioData,
            mimeType: resp.mimeType,
            messageId: auditionId,
            chunkIndex: 0
        )
        stopPlaybackInternal(clearSession: true)
        activeMessageId = auditionId
        activeTitle = "音色试听 · \(displayName)"
        activeVoiceName = displayName
        activeMessageContent = sample
        activeParagraphs = Self.extractParagraphs(from: sample)
        playbackRate = settings.playbackRate
        timePitch.rate = playbackRate
        let rec = AudioChunkRecord(
            messageId: auditionId,
            chunkIndex: 0,
            text: sample,
            paragraphIndex: 0,
            filePath: saved.relativePath,
            duration: saved.duration,
            voiceName: voiceName,
            ttsModelId: usedModelId,
            createdAt: Date(),
            charStart: 0,
            charEnd: (sample as NSString).length,
            wordTimings: WordAlignmentService.buildEstimatedTimings(rawText: sample, baseUTF16Offset: 0, audioDuration: saved.duration),
            isExactAlignment: false
        )
        chunks = [rec]
        plannedChunksByIndex[0] = PendingTextChunk(
            chunkIndex: 0,
            paragraphIndex: 0,
            spokenText: sample,
            charStart: 0,
            charEnd: rec.charEnd,
            estimatedDuration: saved.duration
        )
        totalExpectedChunks = 1
        isStreamFinished = true
        recomputeTimeline()
        playFromChunk(index: 0, offsetSeconds: 0, autoPlay: true)
    }

    // MARK: - Lock-Screen Now Playing & Remote Commands

    private nonisolated static func makeArtwork(_ image: UIImage) -> MPMediaItemArtwork {
        let size = image.size
        return MPMediaItemArtwork(boundsSize: size) { _ in image }
    }

    private func updateNowPlayingInfo(subtitleOverride: String? = nil, forceActiveRate: Bool = false) {
        guard activeMessageId != nil || isWaitingForFirstAudio else { return }
        let elapsed = computeCurrentClockTime()
        let displayDur = max(virtualTotalDuration, totalDuration)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: activeTitle,
            MPMediaItemPropertyArtist: subtitleOverride ?? "Gtalkie · \(activeVoiceName)",
            MPMediaItemPropertyPlaybackDuration: displayDur,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: (isPlaying || forceActiveRate) ? playbackRate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: playbackRate
        ]
        if let artwork = UIImage(named: "PodcastArtwork") {
            info[MPMediaItemPropertyArtwork] = Self.makeArtwork(artwork)
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private nonisolated static func bindRemoteCommand(
        _ command: MPRemoteCommand,
        handler: @escaping @Sendable (MPRemoteCommandEvent) -> Void
    ) {
        command.isEnabled = true
        command.addTarget { event in
            handler(event)
            return .success
        }
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        Self.bindRemoteCommand(center.playCommand) { [weak self] _ in
            Task { @MainActor in self?.resume() }
        }

        Self.bindRemoteCommand(center.pauseCommand) { [weak self] _ in
            Task { @MainActor in self?.pause() }
        }

        Self.bindRemoteCommand(center.togglePlayPauseCommand) { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
        }

        center.skipForwardCommand.preferredIntervals = [15]
        Self.bindRemoteCommand(center.skipForwardCommand) { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor in self?.skip(by: interval) }
        }

        center.skipBackwardCommand.preferredIntervals = [15]
        Self.bindRemoteCommand(center.skipBackwardCommand) { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor in self?.skip(by: -interval) }
        }

        Self.bindRemoteCommand(center.changePlaybackPositionCommand) { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return }
            let pos = posEvent.positionTime
            Task { @MainActor in self?.seek(to: pos) }
        }

        center.changePlaybackRateCommand.supportedPlaybackRates = [0.8, 1.0, 1.2, 1.4, 1.6, 1.8, 2.0]
        Self.bindRemoteCommand(center.changePlaybackRateCommand) { [weak self] event in
            guard let rateEvent = event as? MPChangePlaybackRateCommandEvent else { return }
            let rate = rateEvent.playbackRate
            Task { @MainActor in self?.setPlaybackRate(rate, notifyOwner: true) }
        }
    }

    private func observeAudioNotifications() {
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let wasPlaying = self.isPlaying && self.playbackIntent == .playing
                self.currentTime = self.computeCurrentClockTime()
                self.anchorTimeSeconds = self.currentTime
                self.scheduledUpToIndex = -1
                self.engineConfigInvalidated = true
                if wasPlaying && !self.chunks.isEmpty {
                    let offset = max(0, self.currentTime - self.chunkStartTime(index: self.currentChunkIndex))
                    self.playFromChunk(index: self.currentChunkIndex, offsetSeconds: offset, autoPlay: true)
                } else if self.isKeepaliveRunning {
                    self.ensureKeepaliveActiveIfNeeded()
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleAppDidEnterBackground()
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleAppWillEnterForeground()
            }
        }

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let userInfo = note.userInfo,
                  let typeVal = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeVal) else { return }
            let optVal = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt
            let shouldResume = optVal.map { AVAudioSession.InterruptionOptions(rawValue: $0).contains(.shouldResume) } ?? false
            Task { @MainActor in
                guard let self else { return }
                switch type {
                case .began:
                    let active = (self.playbackIntent == .playing)
                    self.wasPlayingBeforeInterruption = active
                    if active {
                        self.pause(fromSystemInterruption: true)
                    }
                case .ended:
                    let restore = shouldResume && self.wasPlayingBeforeInterruption && self.playbackIntent == .paused
                    self.wasPlayingBeforeInterruption = false
                    if restore {
                        self.resume()
                    } else if self.isKeepaliveRunning {
                        self.ensureKeepaliveActiveIfNeeded()
                    }
                @unknown default:
                    break
                }
            }
        }

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let userInfo = note.userInfo,
                  let reasonVal = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonVal) else { return }
            Task { @MainActor in
                guard let self else { return }
                if reason == .oldDeviceUnavailable {
                    if self.isPlaying {
                        self.pause()
                    } else if self.isKeepaliveRunning {
                        self.ensureKeepaliveActiveIfNeeded()
                    }
                } else if self.isKeepaliveRunning {
                    self.ensureKeepaliveActiveIfNeeded()
                }
            }
        }
    }
}
