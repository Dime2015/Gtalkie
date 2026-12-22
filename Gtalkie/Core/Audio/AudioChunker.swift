import Foundation

struct PendingTextChunk: Hashable, Sendable {
    let chunkIndex: Int
    let paragraphIndex: Int
    let spokenText: String
    /// Exact UTF-16 start offset in full `ChatMessage.content`.
    let charStart: Int
    /// Exact UTF-16 end offset in full `ChatMessage.content`.
    let charEnd: Int
    /// Estimated speech duration in seconds for full-article scrubbing prior to synthesis.
    let estimatedDuration: Double
}

/// Precision UTF-16-tracked speech chunker:
/// - In OpenRouter mode (`mergeShortParagraphs == false`), each natural paragraph maps 1-to-1 to a chunk
///   (oversized paragraphs > 360 chars split cleanly at sentence boundaries while preserving exact UTF-16 spans).
/// - In Gemini 10-RPM mode (`mergeShortParagraphs == true`), follow-up paragraphs merge up to ~560–680 chars
///   while still preserving exact `[charStart, charEnd)` UTF-16 spans for word-level click & highlight accuracy.
struct StreamingAudioChunker {
    let mergeShortParagraphs: Bool

    private var rawBuffer: String = ""
    private var bufferStartUTF16: Int = 0
    private var nextChunkIndex: Int = 0
    private var currentParagraphIndex: Int = 0

    // Pending merged buffer (used only when `mergeShortParagraphs == true`)
    private var pendingMergedText: String = ""
    private var pendingMergedParagraphIndex: Int = 0
    private var pendingMergedCharStart: Int = 0
    private var pendingMergedCharEnd: Int = 0

    private let firstChunkMinChars = 90
    private let firstChunkMaxChars = 220

    private let naturalParaMinSplitChars = 160
    private let naturalParaMaxChars = 360

    private let mergedTargetChars = 560
    private let mergedHardMaxChars = 680

    init(mergeShortParagraphs: Bool = false) {
        self.mergeShortParagraphs = mergeShortParagraphs
    }

    mutating func append(delta: String) -> [PendingTextChunk] {
        rawBuffer.append(delta)
        var emitted: [PendingTextChunk] = []

        while let newlineRange = rawBuffer.range(of: "\n") {
            let line = String(rawBuffer[..<newlineRange.lowerBound])
            let lineLenUTF16 = line.utf16.count
            let newlineLenUTF16 = rawBuffer[newlineRange].utf16.count
            let lineStartUTF16 = bufferStartUTF16

            rawBuffer = String(rawBuffer[newlineRange.upperBound...])
            bufferStartUTF16 += lineLenUTF16 + newlineLenUTF16

            if let (trimmed, trimStart, trimEnd) = Self.trimWithUTF16Offsets(line, baseUTF16: lineStartUTF16) {
                emitted.append(contentsOf: consumeParagraph(
                    rawParagraph: trimmed,
                    paragraphIndex: currentParagraphIndex,
                    utf16Start: trimStart,
                    utf16End: trimEnd
                ))
                currentParagraphIndex += 1
            }
        }

        // Flush oversized un-terminated paragraph during streaming at a sentence boundary
        let liveMax = nextChunkIndex == 0 ? firstChunkMaxChars : (mergeShortParagraphs ? mergedHardMaxChars : naturalParaMaxChars)
        let liveMin = nextChunkIndex == 0 ? firstChunkMinChars : naturalParaMinSplitChars
        if rawBuffer.count >= liveMax,
           let splitIdx = lastSentenceBoundary(in: rawBuffer, minOffset: liveMin, maxOffset: liveMax) {
            let rawHead = String(rawBuffer[..<splitIdx])
            let headLenUTF16 = rawHead.utf16.count
            let headStartUTF16 = bufferStartUTF16

            rawBuffer = String(rawBuffer[splitIdx...])
            bufferStartUTF16 += headLenUTF16

            if let (trimmed, trimStart, trimEnd) = Self.trimWithUTF16Offsets(rawHead, baseUTF16: headStartUTF16) {
                emitted.append(contentsOf: emitRawPiece(
                    rawPiece: trimmed,
                    paragraphIndex: currentParagraphIndex,
                    utf16Start: trimStart,
                    utf16End: trimEnd
                ))
            }
        }

        return emitted
    }

    mutating func finish() -> [PendingTextChunk] {
        var emitted: [PendingTextChunk] = []
        let remaining = rawBuffer
        let remStart = bufferStartUTF16
        rawBuffer = ""
        bufferStartUTF16 += remaining.utf16.count

        if let (trimmed, trimStart, trimEnd) = Self.trimWithUTF16Offsets(remaining, baseUTF16: remStart) {
            emitted.append(contentsOf: consumeParagraph(
                rawParagraph: trimmed,
                paragraphIndex: currentParagraphIndex,
                utf16Start: trimStart,
                utf16End: trimEnd
            ))
            currentParagraphIndex += 1
        }
        if let tail = flushPendingMerged() {
            emitted.append(tail)
        }
        return emitted
    }

    private mutating func consumeParagraph(
        rawParagraph: String,
        paragraphIndex: Int,
        utf16Start: Int,
        utf16End: Int
    ) -> [PendingTextChunk] {
        guard let cleaned = Self.cleanForSpeech(rawParagraph), !cleaned.isEmpty else { return [] }

        // Split oversized paragraph (or long chunk 0) directly on raw text so UTF-16 spans stay exact
        var emitted: [PendingTextChunk] = []
        var remainder = rawParagraph
        var remBaseUTF16 = utf16Start

        while !remainder.isEmpty {
            let maxLen = nextChunkIndex == 0 ? firstChunkMaxChars : (mergeShortParagraphs ? mergedHardMaxChars : naturalParaMaxChars)
            let minLen = nextChunkIndex == 0 ? firstChunkMinChars : naturalParaMinSplitChars

            if remainder.count <= maxLen {
                if let (trimmed, ts, te) = Self.trimWithUTF16Offsets(remainder, baseUTF16: remBaseUTF16) {
                    emitted.append(contentsOf: emitRawPiece(
                        rawPiece: trimmed,
                        paragraphIndex: paragraphIndex,
                        utf16Start: ts,
                        utf16End: te
                    ))
                }
                break
            }

            let splitIdx = lastSentenceBoundary(in: remainder, minOffset: minLen, maxOffset: maxLen)
                ?? remainder.index(remainder.startIndex, offsetBy: min(maxLen, remainder.count))
            let head = String(remainder[..<splitIdx])
            let headUTF16 = head.utf16.count
            let headBase = remBaseUTF16

            remainder = String(remainder[splitIdx...])
            remBaseUTF16 += headUTF16

            if let (trimmed, ts, te) = Self.trimWithUTF16Offsets(head, baseUTF16: headBase) {
                emitted.append(contentsOf: emitRawPiece(
                    rawPiece: trimmed,
                    paragraphIndex: paragraphIndex,
                    utf16Start: ts,
                    utf16End: te
                ))
            }
        }
        return emitted
    }

    private mutating func emitRawPiece(
        rawPiece: String,
        paragraphIndex: Int,
        utf16Start: Int,
        utf16End: Int
    ) -> [PendingTextChunk] {
        guard let cleaned = Self.cleanForSpeech(rawPiece), !cleaned.isEmpty else { return [] }

        // Fast-start chunk 0 or natural-paragraph mode: emit immediately without merging across paragraphs
        if nextChunkIndex == 0 || !mergeShortParagraphs {
            let chunk = PendingTextChunk(
                chunkIndex: nextChunkIndex,
                paragraphIndex: paragraphIndex,
                spokenText: cleaned,
                charStart: utf16Start,
                charEnd: utf16End,
                estimatedDuration: Self.estimateDuration(for: cleaned)
            )
            nextChunkIndex += 1
            return [chunk]
        }

        // Gemini 10-RPM merged mode
        var emitted: [PendingTextChunk] = []
        let sep = pendingMergedText.isEmpty ? "" : "\n"
        let combinedLen = pendingMergedText.count + sep.count + cleaned.count

        if !pendingMergedText.isEmpty && combinedLen > mergedHardMaxChars {
            if let flushed = flushPendingMerged() {
                emitted.append(flushed)
            }
        }

        if pendingMergedText.isEmpty {
            pendingMergedParagraphIndex = paragraphIndex
            pendingMergedCharStart = utf16Start
            pendingMergedCharEnd = utf16End
            pendingMergedText = cleaned
        } else {
            pendingMergedText += "\n" + cleaned
            pendingMergedCharEnd = utf16End
        }

        if pendingMergedText.count >= mergedTargetChars {
            if let flushed = flushPendingMerged() {
                emitted.append(flushed)
            }
        }
        return emitted
    }

    private mutating func flushPendingMerged() -> PendingTextChunk? {
        let trimmed = pendingMergedText.trimmingCharacters(in: .whitespacesAndNewlines)
        pendingMergedText = ""
        guard !trimmed.isEmpty else { return nil }
        let chunk = PendingTextChunk(
            chunkIndex: nextChunkIndex,
            paragraphIndex: pendingMergedParagraphIndex,
            spokenText: trimmed,
            charStart: pendingMergedCharStart,
            charEnd: pendingMergedCharEnd,
            estimatedDuration: Self.estimateDuration(for: trimmed)
        )
        nextChunkIndex += 1
        return chunk
    }

    private func lastSentenceBoundary(in text: String, minOffset: Int, maxOffset: Int) -> String.Index? {
        let terminators: Set<Character> = ["。", "！", "？", ".", "!", "?", "；", ";"]
        var best: String.Index?
        var offset = 0
        for idx in text.indices {
            offset += 1
            let ch = text[idx]
            if offset >= minOffset && terminators.contains(ch) {
                best = text.index(after: idx)
            }
            if offset >= maxOffset && best != nil {
                break
            }
        }
        return best
    }

    private static func trimWithUTF16Offsets(_ text: String, baseUTF16: Int) -> (String, Int, Int)? {
        let ns = text as NSString
        let len = ns.length
        var start = 0
        var end = len
        let ws = CharacterSet.whitespacesAndNewlines

        while start < end,
              let scalar = UnicodeScalar(ns.character(at: start)),
              ws.contains(scalar) {
            start += 1
        }
        while end > start,
              let scalar = UnicodeScalar(ns.character(at: end - 1)),
              ws.contains(scalar) {
            end -= 1
        }
        guard end > start else { return nil }
        let sub = ns.substring(with: NSRange(location: start, length: end - start))
        return (sub, baseUTF16 + start, baseUTF16 + end)
    }

    static func chunkFullText(_ text: String, mergeShortParagraphs: Bool = false) -> [PendingTextChunk] {
        var chunker = StreamingAudioChunker(mergeShortParagraphs: mergeShortParagraphs)
        var all = chunker.append(delta: text)
        all.append(contentsOf: chunker.finish())
        return all
    }

    /// Estimates spoken duration in seconds for Mandarin/English podcast pacing (~4.4 CJK chars/sec + punctuation pauses).
    static func estimateDuration(for spokenText: String) -> Double {
        var cjkCount = 0
        var latinWordCount = 0
        var digitCount = 0
        var majorPauses = 0
        var minorPauses = 0
        var inLatinWord = false

        for scalar in spokenText.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v) {
                cjkCount += 1
                inLatinWord = false
            } else if CharacterSet.letters.contains(scalar) {
                if !inLatinWord {
                    latinWordCount += 1
                    inLatinWord = true
                }
            } else if CharacterSet.decimalDigits.contains(scalar) {
                digitCount += 1
                inLatinWord = false
            } else {
                inLatinWord = false
                switch scalar {
                case "。", "！", "？", "!", "?", "\n":
                    majorPauses += 1
                case "，", "、", "；", "：", ",", ";", ":":
                    minorPauses += 1
                default:
                    break
                }
            }
        }

        let speechSec = Double(cjkCount) / 4.45
            + Double(latinWordCount) / 2.35
            + Double(digitCount) / 4.0
            + Double(majorPauses) * 0.36
            + Double(minorPauses) * 0.16
        return max(0.8, speechSec)
    }

    static func cleanForSpeech(_ raw: String) -> String? {
        var s = raw
        s = s.replacingOccurrences(of: #"\[([^\]]+)\]\([^\)]+\)"#, with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: #"https?://\S+"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"(?m)^\s{0,3}(#{1,6}|[-*+>])\s+"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"[*_`~]+"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty || s.allSatisfy({ $0 == "-" || $0 == "=" || $0 == "—" }) {
            return nil
        }
        return s
    }
}
