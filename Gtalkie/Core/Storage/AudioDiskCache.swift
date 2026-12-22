import AVFoundation
import Foundation

final class AudioDiskCache: @unchecked Sendable {
    static let shared = AudioDiskCache()

    /// 32 kbps mono AAC (.m4a): ~0.24 MB/min (~14 MB/hour), ~12x smaller than 24kHz 16-bit WAV.
    static let targetAACBitRate: Int = 32_000
    /// Automatic LRU cache cap: 300 MB (~20 hours of 32 kbps speech).
    static let maxCacheBytes: Int64 = 300 * 1024 * 1024

    private let baseURL: URL
    private let fm = FileManager.default

    private init() {
        let caches = fm.urls(for: .cachesDirectory, in: .userDomainMask).first!
        baseURL = caches.appendingPathComponent("GtalkieAudio", isDirectory: true)
        try? fm.createDirectory(at: baseURL, withIntermediateDirectories: true)
    }

    func relativePath(messageId: String, chunkIndex: Int, ext: String = "m4a") -> String {
        "\(messageId)/" + String(format: "chunk_%04d.%@", chunkIndex, ext)
    }

    func fileURL(messageId: String, chunkIndex: Int, ext: String = "m4a") -> URL {
        baseURL.appendingPathComponent(relativePath(messageId: messageId, chunkIndex: chunkIndex, ext: ext))
    }

    /// Resolves either a portable relative path or legacy absolute path cleanly across container UUID rotations.
    func resolveURL(for record: AudioChunkRecord) -> URL {
        if !record.filePath.hasPrefix("/") {
            let direct = baseURL.appendingPathComponent(record.filePath)
            if fm.fileExists(atPath: direct.path) {
                return direct
            }
        } else if fm.fileExists(atPath: record.filePath) {
            return URL(fileURLWithPath: record.filePath)
        }
        // Fallback across container UUID rotation or .wav -> .m4a / .mp3 migration
        let m4a = fileURL(messageId: record.messageId, chunkIndex: record.chunkIndex, ext: "m4a")
        if fm.fileExists(atPath: m4a.path) {
            return m4a
        }
        let mp3 = fileURL(messageId: record.messageId, chunkIndex: record.chunkIndex, ext: "mp3")
        if fm.fileExists(atPath: mp3.path) {
            return mp3
        }
        return fileURL(messageId: record.messageId, chunkIndex: record.chunkIndex, ext: "wav")
    }

    func saveAudioData(_ data: Data, mimeType: String, messageId: String, chunkIndex: Int) throws -> (relativePath: String, url: URL, duration: Double) {
        let dir = baseURL.appendingPathComponent(messageId, isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let mt = mimeType.lowercased()

        // Already compressed formats: store directly
        if mt.contains("mpeg") || mt.contains("mp3") {
            let rel = relativePath(messageId: messageId, chunkIndex: chunkIndex, ext: "mp3")
            let url = baseURL.appendingPathComponent(rel)
            try data.write(to: url, options: .atomic)
            try? fm.removeItem(at: fileURL(messageId: messageId, chunkIndex: chunkIndex, ext: "m4a"))
            try? fm.removeItem(at: fileURL(messageId: messageId, chunkIndex: chunkIndex, ext: "wav"))
            return (rel, url, Self.measureDuration(url: url))
        }
        if mt.contains("aac") || mt.contains("mp4") || mt.contains("m4a") {
            let rel = relativePath(messageId: messageId, chunkIndex: chunkIndex, ext: "m4a")
            let url = baseURL.appendingPathComponent(rel)
            try data.write(to: url, options: .atomic)
            return (rel, url, Self.measureDuration(url: url))
        }

        // Uncompressed WAV or raw L16 PCM -> Hardware AAC 32 kbps (.m4a)
        let m4aRel = relativePath(messageId: messageId, chunkIndex: chunkIndex, ext: "m4a")
        let m4aURL = baseURL.appendingPathComponent(m4aRel)

        if mt.contains("wav") && data.prefix(4) == Data("RIFF".utf8) {
            let tmpWav = dir.appendingPathComponent(UUID().uuidString + ".wav")
            try data.write(to: tmpWav, options: .atomic)
            defer { try? fm.removeItem(at: tmpWav) }
            if let duration = transcodeWavFileToM4A(wavURL: tmpWav, targetM4AURL: m4aURL, removeSource: false) {
                return (m4aRel, m4aURL, duration)
            }
            // Fallback to WAV if AAC encoder unavailable
            let wavRel = relativePath(messageId: messageId, chunkIndex: chunkIndex, ext: "wav")
            let wavURL = baseURL.appendingPathComponent(wavRel)
            try data.write(to: wavURL, options: .atomic)
            return (wavRel, wavURL, Self.measureDuration(url: wavURL))
        }

        let sampleRate = Self.parseSampleRate(from: mt)
        if let duration = encodeInt16PCMToM4A(pcmData: data, sampleRate: Double(sampleRate), targetM4AURL: m4aURL) {
            // Remove any leftover legacy .wav for the same chunk index
            let legacyWav = fileURL(messageId: messageId, chunkIndex: chunkIndex, ext: "wav")
            try? fm.removeItem(at: legacyWav)
            return (m4aRel, m4aURL, duration)
        }

        // Graceful fallback to WAV if hardware AAC encode ever fails
        let wavData = Self.wrapPCMAsWAV(pcmData: data, sampleRate: sampleRate, channels: 1, bitsPerSample: 16)
        let wavRel = relativePath(messageId: messageId, chunkIndex: chunkIndex, ext: "wav")
        let wavURL = baseURL.appendingPathComponent(wavRel)
        try wavData.write(to: wavURL, options: .atomic)
        return (wavRel, wavURL, Self.measureDuration(url: wavURL))
    }

    /// Compresses raw 16-bit signed little-endian mono PCM directly to 32 kbps mono AAC (.m4a).
    private func encodeInt16PCMToM4A(pcmData: Data, sampleRate: Double, targetM4AURL: URL) -> Double? {
        let sampleCount = pcmData.count / 2
        guard sampleCount > 0, sampleRate > 0 else { return nil }
        guard let pcmFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ),
        let buffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: AVAudioFrameCount(sampleCount)),
        let dst = buffer.floatChannelData?[0] else {
            return nil
        }

        buffer.frameLength = AVAudioFrameCount(sampleCount)
        pcmData.withUnsafeBytes { raw in
            let int16Ptr = raw.bindMemory(to: Int16.self)
            let scale: Float = 1.0 / 32768.0
            for i in 0..<sampleCount {
                dst[i] = Float(Int16(littleEndian: int16Ptr[i])) * scale
            }
        }

        let tmpM4A = targetM4AURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? fm.removeItem(at: tmpM4A) }

        do {
            try writeBufferAsAAC(buffer: buffer, sampleRate: sampleRate, channels: 1, to: tmpM4A)
            let dur = Self.measureDuration(url: tmpM4A)
            guard dur > 0 else { return nil }
            if fm.fileExists(atPath: targetM4AURL.path) {
                try? fm.removeItem(at: targetM4AURL)
            }
            try fm.moveItem(at: tmpM4A, to: targetM4AURL)
            return dur
        } catch {
            return nil
        }
    }

    /// Transcodes an existing .wav file on disk into 32 kbps AAC .m4a.
    @discardableResult
    func transcodeWavFileToM4A(wavURL: URL, targetM4AURL: URL, removeSource: Bool = true) -> Double? {
        guard fm.fileExists(atPath: wavURL.path) else { return nil }
        let tmpM4A = targetM4AURL.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".m4a")
        defer { try? fm.removeItem(at: tmpM4A) }

        do {
            let inputFile = try AVAudioFile(forReading: wavURL)
            let format = inputFile.processingFormat
            let totalFrames = AVAudioFrameCount(inputFile.length)
            guard totalFrames > 0, format.sampleRate > 0 else { return nil }

            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: format.sampleRate,
                AVNumberOfChannelsKey: Int(format.channelCount),
                AVEncoderBitRateKey: Self.targetAACBitRate
            ]

            do {
                let outputFile = try AVAudioFile(
                    forWriting: tmpM4A,
                    settings: settings,
                    commonFormat: format.commonFormat,
                    interleaved: format.isInterleaved
                )
                let chunkFrames: AVAudioFrameCount = 32_768
                guard let readBuf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunkFrames) else {
                    return nil
                }
                while inputFile.framePosition < inputFile.length {
                    let remaining = AVAudioFrameCount(inputFile.length - inputFile.framePosition)
                    let toRead = min(chunkFrames, remaining)
                    readBuf.frameLength = 0
                    try inputFile.read(into: readBuf, frameCount: toRead)
                    if readBuf.frameLength == 0 { break }
                    try outputFile.write(from: readBuf)
                }
            } // outputFile deallocates here, finalizing the .m4a moov atom

            let dur = Self.measureDuration(url: tmpM4A)
            guard dur > 0 else { return nil }
            if fm.fileExists(atPath: targetM4AURL.path) {
                try? fm.removeItem(at: targetM4AURL)
            }
            try fm.moveItem(at: tmpM4A, to: targetM4AURL)
            if removeSource {
                try? fm.removeItem(at: wavURL)
            }
            return dur
        } catch {
            return nil
        }
    }

    private func writeBufferAsAAC(buffer: AVAudioPCMBuffer, sampleRate: Double, channels: Int, to url: URL) throws {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: Self.targetAACBitRate
        ]
        // Scoped block ensures AVAudioFile closes and flushes the MP4 moov header before returning
        do {
            let outputFile = try AVAudioFile(
                forWriting: url,
                settings: settings,
                commonFormat: .pcmFormatFloat32,
                interleaved: false
            )
            try outputFile.write(from: buffer)
        }
    }

    /// Removes any orphan .wav files left behind (e.g. from auditions) by transcoding or cleaning them.
    func cleanupOrphanAuditionWavs() {
        guard let dirs = try? fm.contentsOfDirectory(at: baseURL, includingPropertiesForKeys: nil) else { return }
        for dir in dirs where dir.lastPathComponent.hasPrefix("_audition_") {
            try? fm.removeItem(at: dir)
        }
    }

    /// Enforces `maxCacheBytes` by evicting oldest message audio directories (never touching `excludingMessageId`).
    /// Returns the evicted message IDs so SQLite `audio_chunks` can be pruned cleanly.
    func enforceCacheLimit(excludingMessageId: String? = nil) -> [String] {
        var total = totalCacheSizeBytes()
        guard total > Self.maxCacheBytes else { return [] }
        let targetBytes = Int64(Double(Self.maxCacheBytes) * 0.82)

        guard let dirs = try? fm.contentsOfDirectory(
            at: baseURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        let entries: [(url: URL, id: String, date: Date, size: Int64)] = dirs.compactMap { dir in
            let id = dir.lastPathComponent
            if id == excludingMessageId { return nil }
            let vals = try? dir.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
            guard vals?.isDirectory == true else { return nil }
            let modDate = vals?.contentModificationDate ?? .distantPast
            let sz = directorySizeBytes(dir)
            return (dir, id, modDate, sz)
        }.sorted { $0.date < $1.date }

        var evicted: [String] = []
        for entry in entries {
            guard total > targetBytes else { break }
            try? fm.removeItem(at: entry.url)
            total -= entry.size
            evicted.append(entry.id)
        }
        return evicted
    }

    private func directorySizeBytes(_ dir: URL) -> Int64 {
        guard let enumerator = fm.enumerator(at: dir, includingPropertiesForKeys: [.fileSizeKey]) else {
            return 0
        }
        var sum: Int64 = 0
        for case let url as URL in enumerator {
            if let vals = try? url.resourceValues(forKeys: [.fileSizeKey]), let s = vals.fileSize {
                sum += Int64(s)
            }
        }
        return sum
    }

    func deleteAudio(for messageId: String) {
        let dir = baseURL.appendingPathComponent(messageId, isDirectory: true)
        try? fm.removeItem(at: dir)
    }

    func totalCacheSizeBytes() -> Int64 {
        directorySizeBytes(baseURL)
    }

    func clearAllCache() {
        try? fm.removeItem(at: baseURL)
        try? fm.createDirectory(at: baseURL, withIntermediateDirectories: true)
    }

    static func measureDuration(url: URL) -> Double {
        guard let file = try? AVAudioFile(forReading: url) else { return 0 }
        let sr = file.processingFormat.sampleRate
        guard sr > 0 else { return 0 }
        return Double(file.length) / sr
    }

    static func parseSampleRate(from mimeType: String) -> UInt32 {
        let pattern = #"rate=(\d+)"#
        if let range = mimeType.range(of: pattern, options: .regularExpression) {
            let numStr = mimeType[range].replacingOccurrences(of: "rate=", with: "")
            if let rate = UInt32(numStr) {
                return rate
            }
        }
        return 24000
    }

    static func wrapPCMAsWAV(pcmData: Data, sampleRate: UInt32, channels: UInt16, bitsPerSample: UInt16) -> Data {
        let byteRate = sampleRate * UInt32(channels) * UInt32(bitsPerSample / 8)
        let blockAlign = channels * (bitsPerSample / 8)
        let dataSize = UInt32(pcmData.count)
        let chunkSize = 36 + dataSize

        var header = Data()
        header.append(contentsOf: "RIFF".utf8)
        header.append(littleEndian: chunkSize)
        header.append(contentsOf: "WAVE".utf8)
        header.append(contentsOf: "fmt ".utf8)
        header.append(littleEndian: UInt32(16))
        header.append(littleEndian: UInt16(1))
        header.append(littleEndian: channels)
        header.append(littleEndian: sampleRate)
        header.append(littleEndian: byteRate)
        header.append(littleEndian: blockAlign)
        header.append(littleEndian: bitsPerSample)
        header.append(contentsOf: "data".utf8)
        header.append(littleEndian: dataSize)
        header.append(pcmData)
        return header
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var le = value.littleEndian
        Swift.withUnsafeBytes(of: &le) { append(contentsOf: $0) }
    }
}
