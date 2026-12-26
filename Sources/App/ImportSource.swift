import Foundation
import PDFKit
import UniformTypeIdentifiers
import UIKit
import YIClassCore

struct ImportPayload: Sendable {
    let text: String
    var grid: PDFGridDocument? = nil
    var directPreview: ImportPreview? = nil
    var images: [ChatImage] = []
    var files: [ChatFile] = []
    var fallbackImages: [ChatImage] = []
    var autoDeliverToAI: Bool = false
    var fallbackReason: String? = nil
}

enum ImportSource {
    static let maxTextCharacters = 18_000
    private static let maxAuxiliaryTextCharacters = 12_000
    private static let maxDirectPDFPages = 10
    private static let maxDirectPDFImageTotalBytes = 18_000_000
    private static let imageOCRTimeoutSeconds = 4

    static func read(
        _ data: Data,
        type: UTType?,
        filename: String = "课表文件",
        template: Timetable = Timetable(),
        profile: TimeProfile = .standard,
        allowDirectAIFallback: Bool = false,
        preferRawFile: Bool = false
    ) async throws -> ImportPayload {
        try Task.checkCancellation()

        // 1. PDF documents
        if isPDF(data: data, type: type, filename: filename) {
            return try await readPDF(
                data,
                filename: filename,
                template: template,
                profile: profile,
                allowDirectAIFallback: allowDirectAIFallback,
                preferRawFile: preferRawFile
            )
        }

        // 2. Images
        if isImage(data: data, type: type, filename: filename) {
            async let attachmentTask = ImageAttachment.read(data)
            async let recognizedTextTask: String = {
                if allowDirectAIFallback {
                    return await recognizeImageWithShortTimeout(data) ?? ""
                } else {
                    return (try? await ImageTextRecognition.recognize(data)) ?? ""
                }
            }()
            let attachment = try await attachmentTask
            let recognizedText = await recognizedTextTask
            let plain = ImageAttachment.plainText(recognizedText)
            if allowDirectAIFallback && plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return ImportPayload(
                    text: "",
                    images: [attachment],
                    autoDeliverToAI: true,
                    fallbackReason: "本地图片文字识别为空或超时"
                )
            }
            return ImportPayload(text: plain, images: [attachment])
        }

        // 3. Valid YIClass JSON timetable file (direct lossless import)
        if isLikelyJSON(type: type, filename: filename, data: data),
           let preview = try? TimetableTransfer.decode(data) {
            return ImportPayload(text: "", directPreview: preview)
        }

        // 4. Spreadsheets (.xlsx, HTML/SpreadsheetML .xls, .csv, .tsv)
        if let extractedTable = SpreadsheetExtractor.extract(data, filename: filename) {
            let trimmed = extractedTable.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if trimmed.count <= maxTextCharacters {
                    // Hand extracted lossless table text directly to AI when fallback is enabled
                    // so tabular files don't require extra manual copy/paste or lossy PDF conversion.
                    return ImportPayload(
                        text: trimmed,
                        autoDeliverToAI: allowDirectAIFallback,
                        fallbackReason: allowDirectAIFallback ? "已无损提取表格行列内容" : nil
                    )
                }
                if allowDirectAIFallback {
                    return rawFilePayload(
                        data: data,
                        type: type,
                        filename: filename,
                        auxiliaryText: String(trimmed.prefix(maxAuxiliaryTextCharacters)),
                        reason: "表格内容较长，直接附原文件交由 AI 完整识别"
                    )
                }
                throw AppFailure("课表内容较长，请按页或分批导入，避免截断漏课。")
            }
        }

        // 5. Generic text / CSV / TSV / HTML / ICS (UTF-8, UTF-16, or GB18030)
        if let decodedText = SpreadsheetExtractor.decodeText(data) {
            let trimmed = decodedText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                if allowDirectAIFallback {
                    return rawFilePayload(data: data, type: type, filename: filename, auxiliaryText: "", reason: "本地未提取到有效文本")
                }
                throw AppFailure("文件中没有可识别的内容。")
            }
            if trimmed.count <= maxTextCharacters {
                return ImportPayload(text: decodedText)
            }
            if allowDirectAIFallback {
                return rawFilePayload(
                    data: data,
                    type: type,
                    filename: filename,
                    auxiliaryText: String(trimmed.prefix(maxAuxiliaryTextCharacters)),
                    reason: "文件内容超过本地文本上限，直接附原文件交由 AI 识别"
                )
            }
            throw AppFailure("课表内容较长，请按页或分批导入，避免截断漏课。")
        }

        // 6. Binary / unsupported local formats (e.g., legacy binary .xls, .numbers, .docx)
        if allowDirectAIFallback {
            return rawFilePayload(
                data: data,
                type: type,
                filename: filename,
                auxiliaryText: "",
                reason: "本地暂不支持直接解析此文件格式"
            )
        }
        throw AppFailure("无法读取文件内容，请使用表格（.xlsx/.csv）、PDF、图片或 UTF-8 文本，或在 AI 配置中开启“本地识别失败时直接交由 AI”。")
    }

    /// Builds an immediate direct-to-AI fallback payload from raw document bytes (e.g., when local parsing times out or throws).
    static func rawFallbackPayload(
        data: Data,
        type: UTType?,
        filename: String,
        preferRawFile: Bool,
        skipSpreadsheetExtraction: Bool = false
    ) throws -> ImportPayload {
        if isPDF(data: data, type: type, filename: filename) {
            return buildPDFDirectAIFallback(
                data: data,
                document: PDFDocument(data: data),
                filename: filename,
                preferRawFile: preferRawFile,
                reason: "本地 PDF 解析超时或未识别出完整结构"
            )
        }
        if isImage(data: data, type: type, filename: filename) {
            let sanitized = try ImageAttachment.readSynchronously(data)
            return ImportPayload(
                text: "",
                images: [sanitized],
                autoDeliverToAI: true,
                fallbackReason: "本地图片解析未完成"
            )
        }
        let maxAuxiliaryDecodeBytes = maxAuxiliaryTextCharacters * 4
        let auxiliaryText: String
        if skipSpreadsheetExtraction {
            auxiliaryText = SpreadsheetExtractor.decodeTextPrefix(data, maxBytes: maxAuxiliaryDecodeBytes)
                .map { String($0.prefix(maxAuxiliaryTextCharacters)) }
                ?? ""
        } else {
            auxiliaryText = SpreadsheetExtractor.extract(data, filename: filename)
                .map { String($0.prefix(maxAuxiliaryTextCharacters)) }
                ?? SpreadsheetExtractor.decodeTextPrefix(data, maxBytes: maxAuxiliaryDecodeBytes)
                    .map { String($0.prefix(maxAuxiliaryTextCharacters)) }
                ?? ""
        }
        return rawFilePayload(
            data: data,
            type: type,
            filename: filename,
            auxiliaryText: auxiliaryText,
            reason: "本地解析未完成，已直接交付原文件"
        )
    }

    static func isImage(data: Data, type: UTType?, filename: String) -> Bool {
        let pdf = isPDF(data: data, type: type, filename: filename)
        if pdf { return false }
        let conformsToImageType = type?.conforms(to: .image) == true
        let ext = (filename as NSString).pathExtension
        let hasImageFileExtension = !ext.isEmpty && UTType(filenameExtension: ext)?.conforms(to: .image) == true
        let recognizedAsImageData = (conformsToImageType || hasImageFileExtension)
            ? false
            : ImageAttachment.isRecognizedImageData(data)
        return !ImageAttachmentBounds.shouldAllowRawFileFallback(
            isPDF: false,
            conformsToImageType: conformsToImageType,
            hasImageFileExtension: hasImageFileExtension,
            recognizedAsImageData: recognizedAsImageData
        )
    }

    // MARK: - PDF Handling

    private static func readPDF(
        _ data: Data,
        filename: String,
        template: Timetable,
        profile: TimeProfile,
        allowDirectAIFallback: Bool,
        preferRawFile: Bool
    ) async throws -> ImportPayload {
        guard let document = PDFDocument(data: data) else {
            if allowDirectAIFallback {
                return buildPDFDirectAIFallback(
                    data: data,
                    document: nil,
                    filename: filename,
                    preferRawFile: true,
                    reason: "本地无法打开此 PDF"
                )
            }
            throw AppFailure("PDF 文件无法读取。")
        }
        guard document.pageCount <= 20 else {
            throw AppFailure("请选择 20 页以内的 PDF。")
        }

        if let grid = try PDFGridReader.read(document, maxCharacters: PDFTimetableImporter.maxSourceCharacters) {
            if let table = try? PDFTimetableImporter.parse(grid, template: template, profile: profile),
               !table.courses.isEmpty {
                return ImportPayload(
                    text: grid.source,
                    grid: grid,
                    directPreview: ImportPreview(table: table, suggestedProfile: nil)
                )
            }
            if allowDirectAIFallback {
                return buildPDFDirectAIFallback(
                    data: data,
                    document: document,
                    filename: filename,
                    preferRawFile: preferRawFile,
                    reason: "本地 PDF 表格解析未能识别完整课程"
                )
            }
            return ImportPayload(text: grid.source, grid: grid)
        }

        // Local structured grid reader did not recognize the layout.
        // When direct AI fallback is enabled, skip slow Vision OCR and deliver crisp page images or raw PDF directly to AI.
        if allowDirectAIFallback {
            return buildPDFDirectAIFallback(
                data: data,
                document: document,
                filename: filename,
                preferRawFile: preferRawFile,
                reason: "本地未能识别此 PDF 的课表排版"
            )
        }

        let text: String
        do {
            text = try await ImportConcurrency.extractPDFPages(
                pageCount: document.pageCount,
                maxConcurrentOCR: 3,
                maxCharacters: maxTextCharacters,
                inspectPage: { index in
                    guard let page = document.page(at: index) else { return .skip }
                    if let content = page.string,
                       content.count > maxTextCharacters || content.contains(where: { !$0.isWhitespace }) {
                        return .text(content)
                    }
                    return .needsOCR
                },
                renderPage: { index -> CGImage in
                    guard let page = document.page(at: index) else { throw AppFailure("PDF 页面无法读取。") }
                    let image = page.thumbnail(of: CGSize(width: 2200, height: 3000), for: .mediaBox)
                    guard let cgImage = image.cgImage else { throw AppFailure("PDF 页面无法读取。") }
                    return cgImage
                },
                recognize: { cgImage in
                    try await ImageTextRecognition.recognize(cgImage: cgImage)
                }
            )
        } catch PDFExtractionError.characterLimitExceeded {
            throw AppFailure("课表内容较长，请按页或分批导入，避免截断漏课。")
        }
        guard text.count <= maxTextCharacters else { throw AppFailure("课表内容较长，请按页或分批导入，避免截断漏课。") }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AppFailure("文件中没有可识别的内容。") }
        return ImportPayload(text: text)
    }

    static func hasPDFFile(in files: [ChatFile]) -> Bool {
        files.contains { isPDF($0) }
    }

    static func renderFallbackImages(for files: [ChatFile]) -> [ChatImage] {
        var images: [ChatImage] = []
        var totalBytes = 0
        for file in files {
            if Task.isCancelled { return [] }
            guard isPDF(file), !file.data.isEmpty, let document = PDFDocument(data: file.data) else { continue }
            for image in renderPDFPageImages(document) {
                if Task.isCancelled { return [] }
                if totalBytes + image.data.count > maxDirectPDFImageTotalBytes { return images }
                totalBytes += image.data.count
                images.append(image)
            }
        }
        return images
    }

    private static func buildPDFDirectAIFallback(
        data: Data,
        document: PDFDocument?,
        filename: String,
        preferRawFile: Bool,
        reason: String
    ) -> ImportPayload {
        let safeName = normalizedFilename(filename, defaultExtension: "pdf")
        let pdfFile = ChatFile(filename: safeName, mimeType: "application/pdf", data: data)
        let embeddedText = document.map { extractFastPDFEmbeddedText($0, maxCharacters: maxAuxiliaryTextCharacters) } ?? ""
        let attachments = PDFFallbackPolicy.resolveDirectAIFallbackAttachments(
            pdfFile: pdfFile,
            preferRawFile: preferRawFile,
            renderPageImages: {
                document.map { renderPDFPageImages($0) } ?? []
            }
        )
        return ImportPayload(
            text: embeddedText,
            images: attachments.images,
            files: attachments.files,
            fallbackImages: attachments.fallbackImages,
            autoDeliverToAI: true,
            fallbackReason: reason
        )
    }

    private static func extractFastPDFEmbeddedText(_ document: PDFDocument, maxCharacters: Int) -> String {
        var chunks: [String] = []
        var total = 0
        let pageLimit = min(document.pageCount, maxDirectPDFPages)
        for index in 0..<pageLimit {
            guard let page = document.page(at: index),
                  let raw = page.string?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else { continue }
            let header = "【第 \(index + 1) 页文本】\n"
            let remaining = maxCharacters - total
            guard remaining > header.count else { break }
            let slice = String(raw.prefix(remaining - header.count))
            chunks.append(header + slice)
            total += header.count + slice.count
        }
        return chunks.joined(separator: "\n\n")
    }

    private static func renderPDFPageImages(_ document: PDFDocument) -> [ChatImage] {
        guard document.pageCount > 0 else { return [] }
        let pageCount = min(document.pageCount, maxDirectPDFPages)
        let maxLongEdge: CGFloat = pageCount <= 4 ? 2200 : 1700
        let quality: CGFloat = pageCount <= 4 ? 0.88 : 0.78

        var images: [ChatImage] = []
        var totalBytes = 0
        for index in 0..<pageCount {
            if Task.isCancelled { break }
            guard let page = document.page(at: index) else { continue }
            let bounds = page.bounds(for: .mediaBox)
            let width = max(bounds.width, 1)
            let height = max(bounds.height, 1)
            let scale = maxLongEdge / max(width, height)
            let targetSize = CGSize(width: max(1, (width * scale).rounded()), height: max(1, (height * scale).rounded()))
            let uiImage = page.thumbnail(of: targetSize, for: .mediaBox)
            let jpeg = uiImage.jpegData(compressionQuality: quality) ?? uiImage.jpegData(compressionQuality: 0.7)
            guard let bytes = jpeg, !bytes.isEmpty else { continue }
            if totalBytes + bytes.count > maxDirectPDFImageTotalBytes { break }
            totalBytes += bytes.count
            images.append(ChatImage(data: bytes, mimeType: "image/jpeg"))
        }
        return images
    }

    // MARK: - Helpers

    private static func recognizeImageWithShortTimeout(_ data: Data) async -> String? {
        await withTaskGroup(of: String?.self) { group in
            group.addTask {
                try? await ImageTextRecognition.recognize(data)
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(imageOCRTimeoutSeconds))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private static func rawFilePayload(
        data: Data,
        type: UTType?,
        filename: String,
        auxiliaryText: String,
        reason: String
    ) -> ImportPayload {
        let mime = mimeType(for: type, filename: filename, defaultMIME: "application/octet-stream")
        let safeName = filename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "课表文件" : filename
        return ImportPayload(
            text: auxiliaryText,
            images: [],
            files: [ChatFile(filename: safeName, mimeType: mime, data: data)],
            fallbackImages: [],
            autoDeliverToAI: true,
            fallbackReason: reason
        )
    }

    private static func isPDF(_ file: ChatFile) -> Bool {
        let trimmedMIME = file.mimeType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let type = trimmedMIME.isEmpty ? nil : UTType(mimeType: trimmedMIME)
        return isPDF(data: file.data, type: type, filename: file.filename)
    }

    private static func isPDF(data: Data, type: UTType?, filename: String) -> Bool {
        type?.conforms(to: .pdf) == true
            || data.starts(with: Data("%PDF-".utf8))
            || (filename as NSString).pathExtension.lowercased() == "pdf"
    }

    private static func isLikelyJSON(type: UTType?, filename: String, data: Data) -> Bool {
        if type?.conforms(to: .json) == true || (filename as NSString).pathExtension.lowercased() == "json" {
            return true
        }
        let prefix = data.prefix(32).drop(while: { $0 == 0x20 || $0 == 0x09 || $0 == 0x0A || $0 == 0x0D })
        return prefix.first == UInt8(ascii: "{")
    }

    private static func normalizedFilename(_ filename: String, defaultExtension: String) -> String {
        let trimmed = filename.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "课表.\(defaultExtension)" }
        if (trimmed as NSString).pathExtension.isEmpty {
            return "\(trimmed).\(defaultExtension)"
        }
        return trimmed
    }

    private static func mimeType(for type: UTType?, filename: String, defaultMIME: String) -> String {
        if let mime = type?.preferredMIMEType, !mime.isEmpty {
            return mime
        }
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "application/pdf"
        case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "xls": return "application/vnd.ms-excel"
        case "csv": return "text/csv"
        case "tsv": return "text/tab-separated-values"
        case "json": return "application/json"
        case "html", "htm": return "text/html"
        case "xml": return "application/xml"
        case "txt": return "text/plain"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "gif": return "image/gif"
        default: return defaultMIME
        }
    }
}
