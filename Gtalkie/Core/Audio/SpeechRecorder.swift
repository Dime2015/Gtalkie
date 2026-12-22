import AVFoundation
import Foundation
import Observation
import Speech

/// Tap-to-speak recorder with real-time on-screen streaming preview via Apple SFSpeechRecognizer
/// while simultaneously capturing clean audio for cloud Gemini transcription & polishing.
@MainActor
@Observable
final class SpeechRecorder: NSObject {
    var isRecording: Bool = false
    var duration: TimeInterval = 0
    var normalizedLevel: Float = 0
    var liveTranscript: String = ""
    var permissionDenied: Bool = false

    private var audioEngine: AVAudioEngine?
    private var audioFile: AVAudioFile?
    private var tempURL: URL?
    private var startDate: Date?
    private var durationTimer: Timer?

    private var speechRecognizer: SFSpeechRecognizer?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?

    func requestMicPermissionIfNeeded() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            permissionDenied = false
            return true
        case .denied:
            permissionDenied = true
            return false
        case .undetermined:
            let granted = await AVAudioApplication.requestRecordPermission()
            permissionDenied = !granted
            return granted
        @unknown default:
            return false
        }
    }

    private nonisolated static func requestSpeechAuthorizationAsync() async -> Bool {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current == .authorized { return true }
        if current == .denied || current == .restricted { return false }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private nonisolated static func startRecognitionTask(
        recognizer: SFSpeechRecognizer,
        request: SFSpeechAudioBufferRecognitionRequest,
        onText: @escaping @Sendable (String) -> Void
    ) -> SFSpeechRecognitionTask {
        recognizer.recognitionTask(with: request) { result, _ in
            if let text = result?.bestTranscription.formattedString {
                onText(text)
            }
        }
    }

    func startListening() async -> Bool {
        if isRecording { return true }

        let micOK = await requestMicPermissionIfNeeded()
        guard micOK else { return false }
        let speechOK = await Self.requestSpeechAuthorizationAsync()

        do {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
            } catch {
                try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothHFP])
            }
            try session.setActive(true)

            let engine = AVAudioEngine()
            let inputNode = engine.inputNode
            let inputFormat = inputNode.outputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0 && inputFormat.channelCount > 0 else {
                restorePlaybackAudioSession()
                return false
            }

            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("gtalkie_tap_\(UUID().uuidString).caf")
            let recordSettings: [String: Any] = [
                AVFormatIDKey: Int(kAudioFormatLinearPCM),
                AVSampleRateKey: inputFormat.sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false
            ]
            let file = try AVAudioFile(forWriting: url, settings: recordSettings)

            // Optional real-time streaming caption preview via SFSpeechRecognizer
            var liveReq: SFSpeechAudioBufferRecognitionRequest?
            if speechOK, let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN")), recognizer.isAvailable {
                let req = SFSpeechAudioBufferRecognitionRequest()
                req.shouldReportPartialResults = true
                req.addsPunctuation = true
                speechRecognizer = recognizer
                recognitionRequest = req
                liveReq = req
                recognitionTask = Self.startRecognitionTask(recognizer: recognizer, request: req) { [weak self] text in
                    Task { @MainActor in
                        if self?.isRecording == true {
                            self?.liveTranscript = text
                        }
                    }
                }
            }

            let tapHandler = Self.makeInputTapHandler(
                file: file,
                recognitionRequest: liveReq,
                onLevel: { [weak self] level in
                    Task { @MainActor in
                        self?.normalizedLevel = level
                    }
                }
            )
            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: inputFormat, block: tapHandler)

            engine.prepare()
            try engine.start()

            audioEngine = engine
            audioFile = file
            tempURL = url
            startDate = Date()
            duration = 0
            normalizedLevel = 0
            liveTranscript = ""
            isRecording = true

            durationTimer?.invalidate()
            durationTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let start = self.startDate else { return }
                    self.duration = Date().timeIntervalSince(start)
                }
            }
            return true
        } catch {
            print("[SpeechRecorder] startListening error: \(error)")
            cleanupEngine()
            restorePlaybackAudioSession()
            return false
        }
    }

    func stopListening() -> (wavData: Data, mimeType: String, liveTranscript: String, duration: TimeInterval)? {
        guard isRecording else { return nil }
        let elapsed = startDate.map { Date().timeIntervalSince($0) } ?? duration
        let capturedTranscript = liveTranscript.trimmingCharacters(in: .whitespacesAndNewlines)

        cleanupEngine()
        isRecording = false
        normalizedLevel = 0
        restorePlaybackAudioSession()

        guard let url = tempURL else { return nil }
        defer {
            try? FileManager.default.removeItem(at: url)
            tempURL = nil
        }

        guard elapsed >= 0.35 else { return nil }
        guard let wavData = Self.convertCAFToCompactWAV(sourceURL: url), !wavData.isEmpty else {
            return nil
        }
        return (wavData, "audio/wav", capturedTranscript, elapsed)
    }

    func cancelListening() {
        cleanupEngine()
        isRecording = false
        normalizedLevel = 0
        liveTranscript = ""
        restorePlaybackAudioSession()
        if let url = tempURL {
            try? FileManager.default.removeItem(at: url)
            tempURL = nil
        }
    }

    private func cleanupEngine() {
        durationTimer?.invalidate()
        durationTimer = nil
        recognitionRequest?.endAudio()
        recognitionTask?.cancel()
        recognitionRequest = nil
        recognitionTask = nil
        speechRecognizer = nil

        if let engine = audioEngine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        audioEngine = nil
        audioFile = nil
    }

    private func restorePlaybackAudioSession() {
        let session = AVAudioSession.sharedInstance()
        // Release the audio session instead of holding .playback active while idle so iOS can suspend the app cleanly
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    private nonisolated static func makeInputTapHandler(
        file: AVAudioFile,
        recognitionRequest: SFSpeechAudioBufferRecognitionRequest?,
        onLevel: @escaping @Sendable (Float) -> Void
    ) -> AVAudioNodeTapBlock {
        return { buffer, _ in
            try? file.write(from: buffer)
            recognitionRequest?.append(buffer)

            guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
            let count = Int(buffer.frameLength)
            var sum: Float = 0
            for i in 0..<count {
                let s = channel[i]
                sum += s * s
            }
            let rms = sqrt(sum / Float(count))
            let db = rms > 0 ? 20 * log10(rms) : -60
            let clamped = max(-55, min(0, db))
            let normalized = (clamped + 55) / 55
            onLevel(normalized)
        }
    }

    /// Downsamples captured PCM cleanly to 16kHz 16-bit mono WAV so cloud uploads are tiny and crystal clear.
    private static func convertCAFToCompactWAV(sourceURL: URL) -> Data? {
        guard let srcFile = try? AVAudioFile(forReading: sourceURL), srcFile.length > 0 else { return nil }
        guard let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16000, channels: 1, interleaved: true),
              let converter = AVAudioConverter(from: srcFile.processingFormat, to: targetFormat) else {
            return nil
        }

        let ratio = 16000.0 / srcFile.processingFormat.sampleRate
        let estimatedFrames = AVAudioFrameCount(Double(srcFile.length) * ratio) + 2048
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: estimatedFrames) else { return nil }

        var finishedReading = false
        let inputBlock: AVAudioConverterInputBlock = { inNumPackets, outStatus in
            if finishedReading {
                outStatus.pointee = .endOfStream
                return nil
            }
            guard let readBuf = AVAudioPCMBuffer(pcmFormat: srcFile.processingFormat, frameCapacity: inNumPackets) else {
                outStatus.pointee = .noDataNow
                return nil
            }
            do {
                try srcFile.read(into: readBuf, frameCount: inNumPackets)
                if readBuf.frameLength == 0 {
                    finishedReading = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return readBuf
            } catch {
                finishedReading = true
                outStatus.pointee = .endOfStream
                return nil
            }
        }

        var error: NSError?
        converter.convert(to: outBuf, error: &error, withInputFrom: inputBlock)
        guard error == nil, outBuf.frameLength > 0, let int16Ptr = outBuf.int16ChannelData?[0] else { return nil }
        let pcmBytes = Data(bytes: int16Ptr, count: Int(outBuf.frameLength) * 2)
        return AudioDiskCache.wrapPCMAsWAV(pcmData: pcmBytes, sampleRate: 16000, channels: 1, bitsPerSample: 16)
    }
}
