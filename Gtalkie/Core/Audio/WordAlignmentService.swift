import AVFoundation
import Foundation
import NaturalLanguage
import Speech

/// Provides instant punctuation-weighted word timings (0ms) and upgrades them asynchronously
/// using Apple Silicon on-device `SpeechAnalyzer` forced alignment (~30x real-time, $0, offline).
actor WordAlignmentService {
    static let shared = WordAlignmentService()

    private init() {}

    private struct RefAtom {
        let normalized: String
        let utf16Start: Int
        let utf16End: Int
        let weight: Double
    }

    private struct HypAtom {
        let normalized: String
        let start: Double
        let end: Double
    }

    // MARK: - Instant Punctuation-Weighted Word Timing Estimate (0 ms)

    nonisolated static func buildEstimatedTimings(
        rawText: String,
        baseUTF16Offset: Int,
        audioDuration: Double
    ) -> [WordTiming] {
        guard !rawText.isEmpty, audioDuration > 0 else { return [] }
        let ns = rawText as NSString
        let totalUTF16 = ns.length
        let tokens = tokenizeDisplayWords(rawText)
        guard !tokens.isEmpty else {
            return [WordTiming(
                charStart: baseUTF16Offset,
                charEnd: baseUTF16Offset + totalUTF16,
                startTime: 0,
                endTime: audioDuration
            )]
        }

        // Calculate speech weight for each word + trailing gap/punctuation pause weight
        var weights: [Double] = []
        weights.reserveCapacity(tokens.count)
        for i in 0..<tokens.count {
            let tok = tokens[i]
            let sub = ns.substring(with: tok)
            var w = wordSpeechWeight(sub)

            let nextLoc = (i + 1 < tokens.count) ? tokens[i + 1].location : totalUTF16
            let gapStart = tok.location + tok.length
            if nextLoc > gapStart {
                let gap = ns.substring(with: NSRange(location: gapStart, length: nextLoc - gapStart))
                w += pauseWeight(in: gap)
            }
            weights.append(max(0.25, w))
        }

        let sumW = max(0.001, weights.reduce(0, +))
        var cursor: Double = 0
        var result: [WordTiming] = []
        result.reserveCapacity(tokens.count)

        for i in 0..<tokens.count {
            let tok = tokens[i]
            let sliceDur = audioDuration * (weights[i] / sumW)
            let start = cursor
            let end = (i == tokens.count - 1) ? audioDuration : min(audioDuration, cursor + sliceDur)
            result.append(WordTiming(
                charStart: baseUTF16Offset + tok.location,
                charEnd: baseUTF16Offset + tok.location + tok.length,
                startTime: start,
                endTime: max(start + 0.02, end)
            ))
            cursor = end
        }
        return result
    }

    // MARK: - On-Device SpeechAnalyzer Forced Alignment (iOS 26+)

    func alignAudioFile(
        url: URL,
        rawText: String,
        baseUTF16Offset: Int,
        audioDuration: Double
    ) async -> [WordTiming]? {
        guard !Task.isCancelled,
              !rawText.isEmpty,
              audioDuration > 0,
              FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }

        guard #available(iOS 26.0, *) else {
            return nil
        }

        do {
            let audioFile = try AVAudioFile(forReading: url)
            let hypAtoms = try await extractHypAtoms(audioFile: audioFile)
            guard !Task.isCancelled, !hypAtoms.isEmpty else { return nil }

            let refAtoms = Self.extractRefAtoms(from: rawText)
            guard !refAtoms.isEmpty else { return nil }

            let alignedAtomTimes = Self.forcedAlign(
                ref: refAtoms,
                hyp: hypAtoms,
                audioDuration: audioDuration
            )

            return Self.groupAtomsIntoDisplayWords(
                rawText: rawText,
                baseUTF16Offset: baseUTF16Offset,
                refAtoms: refAtoms,
                atomTimes: alignedAtomTimes,
                audioDuration: audioDuration
            )
        } catch {
            return nil
        }
    }

    @available(iOS 26.0, *)
    private func extractHypAtoms(audioFile: AVAudioFile) async throws -> [HypAtom] {
        let locale = Locale(identifier: "zh-CN")
        let transcriber = SpeechTranscriber(
            locale: locale,
            transcriptionOptions: [],
            reportingOptions: [],
            attributeOptions: [.audioTimeRange]
        )
        _ = try await SpeechAnalyzer(
            inputAudioFile: audioFile,
            modules: [transcriber],
            finishAfterFile: true
        )

        var atoms: [HypAtom] = []
        for try await result in transcriber.results {
            if Task.isCancelled { break }
            for run in result.text.runs {
                guard let tr = run.audioTimeRange else { continue }
                let s = tr.start.seconds
                let e = tr.end.seconds
                guard s.isFinite, e.isFinite, e >= s else { continue }
                let tokenStr = String(result.text[run.range].characters)
                atoms.append(contentsOf: Self.splitRunIntoHypAtoms(tokenStr, start: s, end: e))
            }
        }
        return atoms
    }

    // MARK: - Monotonic Needleman-Wunsch Forced Alignment

    private nonisolated static func forcedAlign(
        ref: [RefAtom],
        hyp: [HypAtom],
        audioDuration: Double
    ) -> [(start: Double, end: Double)] {
        let n = ref.count
        let m = hyp.count
        guard n > 0 else { return [] }
        guard m > 0 else {
            return interpolateSpan(ref: ref, startIdx: 0, endIdx: n, tStart: 0, tEnd: audioDuration)
        }

        // Flat DP matrix for speed & low memory: (n + 1) x (m + 1)
        let cols = m + 1
        var dp = [Int16](repeating: 0, count: (n + 1) * cols)
        var trace = [UInt8](repeating: 0, count: (n + 1) * cols) // 1 = diag, 2 = up (skip ref), 3 = left (skip hyp)

        for i in 1...n {
            dp[i * cols] = Int16(-i)
            trace[i * cols] = 2
        }
        for j in 1...m {
            dp[j] = Int16(-j)
            trace[j] = 3
        }

        for i in 1...n {
            let rNorm = ref[i - 1].normalized
            let rowOff = i * cols
            let prevOff = (i - 1) * cols
            for j in 1...m {
                let hNorm = hyp[j - 1].normalized
                let matchScore: Int16
                if rNorm == hNorm {
                    matchScore = 4
                } else if rNorm.count >= 2 && hNorm.count >= 2 && (rNorm.hasPrefix(hNorm) || hNorm.hasPrefix(rNorm)) {
                    matchScore = 2
                } else {
                    matchScore = -2
                }

                let diag = dp[prevOff + j - 1] &+ matchScore
                let up = dp[prevOff + j] &- 1
                let left = dp[rowOff + j - 1] &- 1

                if diag >= up && diag >= left {
                    dp[rowOff + j] = diag
                    trace[rowOff + j] = 1
                } else if up >= left {
                    dp[rowOff + j] = up
                    trace[rowOff + j] = 2
                } else {
                    dp[rowOff + j] = left
                    trace[rowOff + j] = 3
                }
            }
        }

        // Traceback matched anchors
        var anchors = [(start: Double, end: Double)?](repeating: nil, count: n)
        var i = n
        var j = m
        while i > 0 && j > 0 {
            let dir = trace[i * cols + j]
            if dir == 1 {
                let rNorm = ref[i - 1].normalized
                let h = hyp[j - 1]
                if rNorm == h.normalized || (rNorm.count >= 2 && h.normalized.count >= 2 && (rNorm.hasPrefix(h.normalized) || h.normalized.hasPrefix(rNorm))) {
                    anchors[i - 1] = (max(0, h.start), min(audioDuration, max(h.start, h.end)))
                }
                i -= 1
                j -= 1
            } else if dir == 2 {
                i -= 1
            } else {
                j -= 1
            }
        }

        // Interpolate unmatched spans smoothly between consecutive anchors
        var out = [(start: Double, end: Double)](repeating: (0, 0), count: n)
        var idx = 0
        while idx < n {
            if let anchor = anchors[idx] {
                out[idx] = anchor
                idx += 1
            } else {
                let gapStart = idx
                while idx < n && anchors[idx] == nil {
                    idx += 1
                }
                let gapEnd = idx
                let tStart = (gapStart > 0) ? out[gapStart - 1].end : 0.0
                let tEnd = (gapEnd < n) ? (anchors[gapEnd]?.start ?? audioDuration) : audioDuration
                let safeEnd = max(tStart, tEnd)
                let filled = interpolateSpan(ref: ref, startIdx: gapStart, endIdx: gapEnd, tStart: tStart, tEnd: safeEnd)
                for k in 0..<filled.count {
                    out[gapStart + k] = filled[k]
                }
            }
        }

        // Enforce strict monotonicity
        var prevStart = 0.0
        for k in 0..<n {
            let s = min(audioDuration, max(prevStart, out[k].start))
            let e = min(audioDuration, max(s + 0.02, out[k].end))
            out[k] = (s, e)
            prevStart = s
        }
        return out
    }

    private nonisolated static func interpolateSpan(
        ref: [RefAtom],
        startIdx: Int,
        endIdx: Int,
        tStart: Double,
        tEnd: Double
    ) -> [(start: Double, end: Double)] {
        let count = endIdx - startIdx
        guard count > 0 else { return [] }
        let spanDur = max(0, tEnd - tStart)
        var totalW = 0.0
        for i in startIdx..<endIdx { totalW += ref[i].weight }
        let safeW = max(0.001, totalW)

        var cursor = tStart
        var res: [(Double, Double)] = []
        res.reserveCapacity(count)
        for i in startIdx..<endIdx {
            let d = spanDur * (ref[i].weight / safeW)
            let s = cursor
            let e = (i == endIdx - 1) ? tEnd : (cursor + d)
            res.append((s, max(s, e)))
            cursor = e
        }
        return res
    }

    // MARK: - Group Atoms Back into Natural Display Words

    private nonisolated static func groupAtomsIntoDisplayWords(
        rawText: String,
        baseUTF16Offset: Int,
        refAtoms: [RefAtom],
        atomTimes: [(start: Double, end: Double)],
        audioDuration: Double
    ) -> [WordTiming] {
        let tokens = tokenizeDisplayWords(rawText)
        guard !tokens.isEmpty else {
            return buildEstimatedTimings(rawText: rawText, baseUTF16Offset: baseUTF16Offset, audioDuration: audioDuration)
        }

        var result: [WordTiming] = []
        result.reserveCapacity(tokens.count)
        var atomCursor = 0
        var lastEnd = 0.0

        for tok in tokens {
            let tokStart = tok.location
            let tokEnd = tok.location + tok.length

            while atomCursor < refAtoms.count && refAtoms[atomCursor].utf16End <= tokStart {
                atomCursor += 1
            }

            var minStart: Double?
            var maxEnd: Double?
            var scan = atomCursor
            while scan < refAtoms.count && refAtoms[scan].utf16Start < tokEnd {
                let t = atomTimes[scan]
                minStart = minStart.map { min($0, t.start) } ?? t.start
                maxEnd = maxEnd.map { max($0, t.end) } ?? t.end
                scan += 1
            }

            if let s = minStart, let e = maxEnd {
                let clampedS = min(audioDuration, max(0, s))
                let clampedE = min(audioDuration, max(clampedS + 0.04, e))
                result.append(WordTiming(
                    charStart: baseUTF16Offset + tokStart,
                    charEnd: baseUTF16Offset + tokEnd,
                    startTime: clampedS,
                    endTime: clampedE
                ))
                lastEnd = clampedE
            } else {
                // Token had no spoken atoms (e.g. stray symbol): bind to current cursor
                let s = min(audioDuration, lastEnd)
                result.append(WordTiming(
                    charStart: baseUTF16Offset + tokStart,
                    charEnd: baseUTF16Offset + tokEnd,
                    startTime: s,
                    endTime: min(audioDuration, s + 0.04)
                ))
            }
        }
        return result
    }

    // MARK: - Tokenization & Helpers

    nonisolated static func tokenizeDisplayWords(_ rawText: String) -> [NSRange] {
        let tokenizer = NLTokenizer(unit: .word)
        tokenizer.string = rawText
        var ranges: [NSRange] = []
        tokenizer.enumerateTokens(in: rawText.startIndex..<rawText.endIndex) { range, _ in
            let nsRange = NSRange(range, in: rawText)
            if nsRange.length > 0 {
                ranges.append(nsRange)
            }
            return true
        }
        return ranges
    }

    /// Snaps an arbitrary tapped UTF-16 offset inside `paragraphText` to the start UTF-16 offset of its containing word.
    nonisolated static func snapToWordStart(localUTF16: Int, in paragraphText: String) -> Int {
        let ns = paragraphText as NSString
        let len = ns.length
        guard len > 0 else { return 0 }
        let clamped = max(0, min(len - 1, localUTF16))
        let tokens = tokenizeDisplayWords(paragraphText)
        if let hit = tokens.first(where: { clamped >= $0.location && clamped < ($0.location + $0.length) }) {
            return hit.location
        }
        if let nearest = tokens.min(by: { abs($0.location - clamped) < abs($1.location - clamped) }) {
            return nearest.location
        }
        return clamped
    }

    /// Locates a legacy chunk's UTF-16 span inside `fullContent` when `charEnd == 0`.
    nonisolated static func backfillLegacyChunkSpan(
        chunkText: String,
        in fullContent: String,
        searchFromUTF16: Int
    ) -> (start: Int, end: Int)? {
        let ns = fullContent as NSString
        let total = ns.length
        guard total > 0, searchFromUTF16 < total else { return nil }

        let cleanedLines = chunkText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let firstLine = cleanedLines.first, let lastLine = cleanedLines.last else { return nil }

        let searchRange = NSRange(location: max(0, searchFromUTF16), length: total - max(0, searchFromUTF16))
        let headProbe = String(firstLine.prefix(16))
        let headHit = ns.range(of: headProbe, options: [], range: searchRange)
        guard headHit.location != NSNotFound else { return nil }

        let startLoc = headHit.location
        let tailProbe = String(lastLine.suffix(16))
        let tailSearch = NSRange(location: startLoc, length: total - startLoc)
        let tailHit = ns.range(of: tailProbe, options: [], range: tailSearch)
        if tailHit.location != NSNotFound {
            return (startLoc, min(total, tailHit.location + tailHit.length))
        }
        return (startLoc, min(total, startLoc + (chunkText as NSString).length))
    }

    private nonisolated static func extractRefAtoms(from rawText: String) -> [RefAtom] {
        var atoms: [RefAtom] = []
        var idx = rawText.startIndex
        var utf16Offset = 0

        while idx < rawText.endIndex {
            let ch = rawText[idx]
            let chUTF16 = ch.utf16.count
            guard let firstScalar = ch.unicodeScalars.first else {
                idx = rawText.index(after: idx)
                utf16Offset += chUTF16
                continue
            }

            if isCJK(firstScalar) {
                atoms.append(RefAtom(
                    normalized: String(ch),
                    utf16Start: utf16Offset,
                    utf16End: utf16Offset + chUTF16,
                    weight: 1.0
                ))
                idx = rawText.index(after: idx)
                utf16Offset += chUTF16
            } else if isASCIIAlphaNum(firstScalar) {
                let startOff = utf16Offset
                var word = ""
                var cur = idx
                var curOff = utf16Offset
                while cur < rawText.endIndex {
                    let c = rawText[cur]
                    if let sc = c.unicodeScalars.first, isASCIIAlphaNum(sc) || c == "'" || c == "-" {
                        word.append(c)
                        curOff += c.utf16.count
                        cur = rawText.index(after: cur)
                    } else {
                        break
                    }
                }
                let norm = word.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "'-"))
                if !norm.isEmpty {
                    atoms.append(RefAtom(
                        normalized: norm,
                        utf16Start: startOff,
                        utf16End: curOff,
                        weight: max(1.1, Double(norm.count) * 0.42)
                    ))
                }
                idx = cur
                utf16Offset = curOff
            } else {
                idx = rawText.index(after: idx)
                utf16Offset += chUTF16
            }
        }
        return atoms
    }

    private nonisolated static func splitRunIntoHypAtoms(_ runText: String, start: Double, end: Double) -> [HypAtom] {
        let trimmed = runText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var rawUnits: [String] = []
        var idx = trimmed.startIndex
        while idx < trimmed.endIndex {
            let ch = trimmed[idx]
            guard let sc = ch.unicodeScalars.first else {
                idx = trimmed.index(after: idx)
                continue
            }
            if isCJK(sc) {
                rawUnits.append(String(ch))
                idx = trimmed.index(after: idx)
            } else if isASCIIAlphaNum(sc) {
                var w = ""
                while idx < trimmed.endIndex {
                    let c = trimmed[idx]
                    if let s2 = c.unicodeScalars.first, isASCIIAlphaNum(s2) || c == "'" || c == "-" {
                        w.append(c)
                        idx = trimmed.index(after: idx)
                    } else {
                        break
                    }
                }
                let norm = w.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "'-"))
                if !norm.isEmpty { rawUnits.append(norm) }
            } else {
                idx = trimmed.index(after: idx)
            }
        }

        guard !rawUnits.isEmpty else { return [] }
        if rawUnits.count == 1 {
            return [HypAtom(normalized: rawUnits[0], start: start, end: end)]
        }
        let step = max(0, end - start) / Double(rawUnits.count)
        return rawUnits.enumerated().map { k, u in
            let s = start + Double(k) * step
            let e = (k == rawUnits.count - 1) ? end : (s + step)
            return HypAtom(normalized: u, start: s, end: e)
        }
    }

    private nonisolated static func isCJK(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v)
    }

    private nonisolated static func isASCIIAlphaNum(_ s: UnicodeScalar) -> Bool {
        let v = s.value
        return (0x30...0x39).contains(v) || (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v)
    }

    private nonisolated static func wordSpeechWeight(_ word: String) -> Double {
        var w = 0.0
        var latinChars = 0
        for sc in word.unicodeScalars {
            if isCJK(sc) {
                w += 1.0
            } else if CharacterSet.decimalDigits.contains(sc) {
                w += 0.85
            } else if CharacterSet.letters.contains(sc) {
                latinChars += 1
            }
        }
        if latinChars > 0 {
            w += max(1.1, Double(latinChars) * 0.42)
        }
        return max(0.35, w)
    }

    private nonisolated static func pauseWeight(in gap: String) -> Double {
        var p = 0.0
        for sc in gap.unicodeScalars {
            switch sc {
            case "。", "！", "？", "!", "?", "\n":
                p += 1.65
            case "，", "、", "；", "：", ",", ";", ":":
                p += 0.8
            default:
                break
            }
        }
        return p
    }
}
