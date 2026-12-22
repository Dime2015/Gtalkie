import Compression
import Foundation
import PDFKit
import UIKit
import UniformTypeIdentifiers

struct IngestedMaterial: Identifiable, Hashable, Sendable {
    let id: UUID
    let title: String
    let fileExtension: String
    let mimeType: String
    let extractedText: String?
    let binaryData: Data?
    let fileSizeBytes: Int

    init(
        id: UUID = UUID(),
        title: String,
        fileExtension: String,
        mimeType: String,
        extractedText: String?,
        binaryData: Data?,
        fileSizeBytes: Int
    ) {
        self.id = id
        self.title = title
        self.fileExtension = fileExtension
        self.mimeType = mimeType
        self.extractedText = extractedText
        self.binaryData = binaryData
        self.fileSizeBytes = fileSizeBytes
    }

    var isMultimodalBinary: Bool {
        extractedText == nil && binaryData != nil
    }

    var badgeLabel: String {
        let ext = fileExtension.uppercased()
        if let text = extractedText {
            return "\(ext.isEmpty ? "TEXT" : ext) · \(text.count) 字"
        }
        let sizeStr = ByteCountFormatter.string(fromByteCount: Int64(fileSizeBytes), countStyle: .file)
        return "\(ext.isEmpty ? "FILE" : ext) · 原生多模态 · \(sizeStr)"
    }
}

enum DocumentIngestionError: LocalizedError {
    case fileTooLarge(maxMB: Int)
    case emptyOrUnreadable(String)

    var errorDescription: String? {
        switch self {
        case .fileTooLarge(let maxMB):
            return "单个二进制文件超过 \(maxMB) MB 限制，请先压缩或拆分后再上传。"
        case .emptyOrUnreadable(let name):
            return "无法读取「\(name)」，文件为空或格式不受支持。"
        }
    }
}

enum DocumentIngestionService {
    /// Broad UTType list covering PDF, Word (.docx/.doc), Markdown, TXT, RTF, HTML, CSV, JSON, Images, Audio & general files.
    static var supportedContentTypes: [UTType] {
        var types: [UTType] = [
            .pdf,
            .plainText,
            .utf8PlainText,
            .rtf,
            .html,
            .commaSeparatedText,
            .json,
            .xml,
            .sourceCode,
            .image,
            .audio,
            .item
        ]
        for ext in ["md", "markdown", "docx", "doc", "yaml", "yml", "org", "tex"] {
            if let t = UTType(filenameExtension: ext), !types.contains(t) {
                types.append(t)
            }
        }
        return types
    }

    static func ingestFile(at url: URL) throws -> IngestedMaterial {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }

        let data = try Data(contentsOf: url)
        let title = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.lowercased()
        let mime = mimeType(forExtension: ext)

        guard !data.isEmpty else {
            throw DocumentIngestionError.emptyOrUnreadable(url.lastPathComponent)
        }

        // 1. PDF: try lossless PDFKit text extraction first; if scanned/image-heavy, pass raw PDF natively to Gemini!
        if ext == "pdf" {
            if let pdfText = extractPDFText(from: data), pdfText.count >= 80 {
                return IngestedMaterial(
                    title: title,
                    fileExtension: ext,
                    mimeType: "text/plain",
                    extractedText: pdfText,
                    binaryData: nil,
                    fileSizeBytes: data.count
                )
            }
            guard data.count <= 18 * 1024 * 1024 else {
                throw DocumentIngestionError.fileTooLarge(maxMB: 18)
            }
            return IngestedMaterial(
                title: title,
                fileExtension: ext,
                mimeType: "application/pdf",
                extractedText: nil,
                binaryData: data,
                fileSizeBytes: data.count
            )
        }

        // 2. Word (.docx): native pure-Swift ZIP + word/document.xml text extractor
        if ext == "docx" {
            if let docxText = extractDocxText(from: data), !docxText.isEmpty {
                return IngestedMaterial(
                    title: title,
                    fileExtension: ext,
                    mimeType: "text/plain",
                    extractedText: docxText,
                    binaryData: nil,
                    fileSizeBytes: data.count
                )
            }
            throw DocumentIngestionError.emptyOrUnreadable(url.lastPathComponent)
        }

        // 3. RTF / HTML via Apple NSAttributedString
        if ext == "rtf" || ext == "html" || ext == "htm" {
            let docType: NSAttributedString.DocumentType = (ext == "rtf") ? .rtf : .html
            if let attr = try? NSAttributedString(data: data, options: [.documentType: docType], documentAttributes: nil) {
                let text = attr.string.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    return IngestedMaterial(
                        title: title,
                        fileExtension: ext,
                        mimeType: "text/plain",
                        extractedText: text,
                        binaryData: nil,
                        fileSizeBytes: data.count
                    )
                }
            }
        }

        // 4. Images (PNG, JPG, HEIC, WebP): normalize HEIC/large images to clean JPEG for Gemini multimodal
        if ["png", "jpg", "jpeg", "heic", "heif", "webp", "gif"].contains(ext) {
            let (normData, normMime) = normalizeImageForGemini(data: data, ext: ext)
            guard normData.count <= 18 * 1024 * 1024 else {
                throw DocumentIngestionError.fileTooLarge(maxMB: 18)
            }
            return IngestedMaterial(
                title: title,
                fileExtension: ext,
                mimeType: normMime,
                extractedText: nil,
                binaryData: normData,
                fileSizeBytes: normData.count
            )
        }

        // 5. Audio (M4A, MP3, WAV, AAC, OGG, FLAC): native Gemini audio multimodal
        if ["m4a", "mp3", "wav", "aac", "ogg", "flac", "mp4", "mov"].contains(ext) {
            guard data.count <= 18 * 1024 * 1024 else {
                throw DocumentIngestionError.fileTooLarge(maxMB: 18)
            }
            return IngestedMaterial(
                title: title,
                fileExtension: ext,
                mimeType: mime,
                extractedText: nil,
                binaryData: data,
                fileSizeBytes: data.count
            )
        }

        // 6. Text / Markdown / Code / CSV / JSON / YAML / Legacy text fallback
        if let decoded = decodeTextData(data), isMostlyReadableText(decoded) {
            return IngestedMaterial(
                title: title,
                fileExtension: ext.isEmpty ? "txt" : ext,
                mimeType: "text/plain",
                extractedText: decoded,
                binaryData: nil,
                fileSizeBytes: data.count
            )
        }

        // 7. Generic Gemini-supported binary pass-through if under 18MB
        guard data.count <= 18 * 1024 * 1024 else {
            throw DocumentIngestionError.fileTooLarge(maxMB: 18)
        }
        return IngestedMaterial(
            title: title,
            fileExtension: ext,
            mimeType: mime,
            extractedText: nil,
            binaryData: data,
            fileSizeBytes: data.count
        )
    }

    // MARK: - PDF Extraction via PDFKit

    private static func extractPDFText(from data: Data) -> String? {
        guard let doc = PDFDocument(data: data) else { return nil }
        var pages: [String] = []
        for idx in 0..<doc.pageCount {
            if let text = doc.page(at: idx)?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
               !text.isEmpty {
                pages.append(text)
            }
        }
        let joined = pages.joined(separator: "\n\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return joined.isEmpty ? nil : joined
    }

    // MARK: - Pure-Swift DOCX (ZIP + word/document.xml) Extractor

    private static func extractDocxText(from zipData: Data) -> String? {
        guard let xmlData = extractZipEntry(from: zipData, matching: "word/document.xml") else {
            return nil
        }
        let parser = DocxXMLTextExtractor()
        return parser.parse(xmlData)
    }

    /// Minimal ZIP reader (Central Directory / Local File Header) supporting Stored (0) & Deflate (8) via Apple Compression.
    private static func extractZipEntry(from data: Data, matching targetPath: String) -> Data? {
        let bytes = [UInt8](data)
        let count = bytes.count
        guard count >= 22 else { return nil }

        // Locate End of Central Directory (0x06054b50)
        let searchStart = max(0, count - 65557)
        var eocdOffset: Int?
        for i in stride(from: count - 22, through: searchStart, by: -1) {
            if bytes[i] == 0x50 && bytes[i + 1] == 0x4B && bytes[i + 2] == 0x05 && bytes[i + 3] == 0x06 {
                eocdOffset = i
                break
            }
        }
        guard let eocd = eocdOffset else { return nil }

        func u16(_ offset: Int) -> Int {
            Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8)
        }
        func u32(_ offset: Int) -> Int {
            Int(bytes[offset]) | (Int(bytes[offset + 1]) << 8) | (Int(bytes[offset + 2]) << 16) | (Int(bytes[offset + 3]) << 24)
        }

        let cdOffset = u32(eocd + 16)
        let cdSize = u32(eocd + 12)
        guard cdOffset >= 0, cdOffset + cdSize <= count else { return nil }

        var cursor = cdOffset
        let cdEnd = cdOffset + cdSize
        while cursor + 46 <= cdEnd {
            guard bytes[cursor] == 0x50 && bytes[cursor + 1] == 0x4B && bytes[cursor + 2] == 0x01 && bytes[cursor + 3] == 0x02 else {
                break
            }
            let method = u16(cursor + 10)
            let compSize = u32(cursor + 20)
            let uncompSize = u32(cursor + 24)
            let nameLen = u16(cursor + 28)
            let extraLen = u16(cursor + 30)
            let commentLen = u16(cursor + 32)
            let localHeaderOffset = u32(cursor + 42)

            guard cursor + 46 + nameLen <= cdEnd else { break }
            let name = String(bytes: bytes[(cursor + 46)..<(cursor + 46 + nameLen)], encoding: .utf8) ?? ""
            cursor += 46 + nameLen + extraLen + commentLen

            if name == targetPath {
                guard localHeaderOffset + 30 <= count else { return nil }
                let lNameLen = u16(localHeaderOffset + 26)
                let lExtraLen = u16(localHeaderOffset + 28)
                let dataStart = localHeaderOffset + 30 + lNameLen + lExtraLen
                guard dataStart + compSize <= count else { return nil }
                let slice = Data(bytes[dataStart..<(dataStart + compSize)])

                if method == 0 {
                    return slice
                } else if method == 8 {
                    return inflateRawDeflate(slice, expectedSize: max(uncompSize, compSize * 4))
                }
                return nil
            }
        }
        return nil
    }

    private static func inflateRawDeflate(_ compressed: Data, expectedSize: Int) -> Data? {
        let cap = max(expectedSize + 1024, 65536)
        var output = Data(count: cap)
        let decodedSize = output.withUnsafeMutableBytes { dstPtr in
            compressed.withUnsafeBytes { srcPtr in
                guard let dst = dstPtr.bindMemory(to: UInt8.self).baseAddress,
                      let src = srcPtr.bindMemory(to: UInt8.self).baseAddress else {
                    return 0
                }
                return compression_decode_buffer(dst, cap, src, compressed.count, nil, COMPRESSION_ZLIB)
            }
        }
        guard decodedSize > 0 else { return nil }
        output.count = decodedSize
        return output
    }

    // MARK: - Image & Text Helpers

    private static func normalizeImageForGemini(data: Data, ext: String) -> (Data, String) {
        guard let image = UIImage(data: data) else {
            return (data, mimeType(forExtension: ext))
        }
        // Resize very large photos (> 2048px) and convert HEIC to JPEG for universal Gemini compatibility
        let maxDim: CGFloat = 2048
        let size = image.size
        let needsResize = max(size.width, size.height) > maxDim
        let needsJPEG = (ext == "heic" || ext == "heif" || needsResize || data.count > 4 * 1024 * 1024)
        guard needsJPEG else {
            return (data, mimeType(forExtension: ext))
        }

        let targetImage: UIImage
        if needsResize {
            let scale = maxDim / max(size.width, size.height)
            let newSize = CGSize(width: size.width * scale, height: size.height * scale)
            let renderer = UIGraphicsImageRenderer(size: newSize)
            targetImage = renderer.image { _ in
                image.draw(in: CGRect(origin: .zero, size: newSize))
            }
        } else {
            targetImage = image
        }

        if let jpeg = targetImage.jpegData(compressionQuality: 0.82) {
            return (jpeg, "image/jpeg")
        }
        return (data, mimeType(forExtension: ext))
    }

    static func decodeTextData(_ data: Data) -> String? {
        if let s = String(data: data, encoding: .utf8) { return s }
        if let s = String(data: data, encoding: .utf16) { return s }
        let gb18030 = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let s = String(data: data, encoding: String.Encoding(rawValue: gb18030)) { return s }
        return nil
    }

    private static func isMostlyReadableText(_ str: String) -> Bool {
        let sample = str.prefix(512)
        guard !sample.isEmpty else { return false }
        let controlCount = sample.unicodeScalars.filter { scalar in
            scalar.value < 0x20 && scalar.value != 0x09 && scalar.value != 0x0A && scalar.value != 0x0D
        }.count
        return Double(controlCount) / Double(sample.count) < 0.05
    }

    private static func mimeType(forExtension ext: String) -> String {
        switch ext {
        case "pdf": return "application/pdf"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        case "heic", "heif": return "image/jpeg"
        case "m4a", "aac": return "audio/mp4"
        case "mp3": return "audio/mpeg"
        case "wav": return "audio/wav"
        case "ogg": return "audio/ogg"
        case "flac": return "audio/flac"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "md", "markdown": return "text/markdown"
        case "csv": return "text/csv"
        case "html", "htm": return "text/html"
        case "json": return "application/json"
        case "xml": return "application/xml"
        default:
            if let ut = UTType(filenameExtension: ext), let m = ut.preferredMIMEType {
                return m
            }
            return "text/plain"
        }
    }
}

private final class DocxXMLTextExtractor: NSObject, XMLParserDelegate {
    private var paragraphs: [String] = []
    private var currentParagraph = ""
    private var insideTextTag = false

    func parse(_ data: Data) -> String? {
        let parser = XMLParser(data: data)
        parser.delegate = self
        guard parser.parse() else { return nil }
        let result = paragraphs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
        return result.isEmpty ? nil : result
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        if elementName == "w:p" || elementName.hasSuffix(":p") {
            currentParagraph = ""
        } else if elementName == "w:t" || elementName.hasSuffix(":t") {
            insideTextTag = true
        } else if elementName == "w:tab" || elementName.hasSuffix(":tab") {
            currentParagraph.append(" ")
        } else if elementName == "w:br" || elementName.hasSuffix(":br") {
            currentParagraph.append("\n")
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if insideTextTag {
            currentParagraph.append(string)
        }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        if elementName == "w:t" || elementName.hasSuffix(":t") {
            insideTextTag = false
        } else if elementName == "w:p" || elementName.hasSuffix(":p") {
            if !currentParagraph.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                paragraphs.append(currentParagraph)
            }
            currentParagraph = ""
        }
    }
}
