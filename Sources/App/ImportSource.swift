import Foundation
import PDFKit
import UniformTypeIdentifiers
import UIKit
import YIClassCore

struct ImportPayload: Sendable { let text: String; var grid: PDFGridDocument? = nil; var images: [ChatImage] = [] }

enum ImportSource {
    static let maxTextCharacters = PDFTimetableImporter.maxSourceCharacters
    private static let maxConcurrentPDFOCR = 3

    static func read(_ data: Data, type: UTType?) async throws -> ImportPayload {
        let text: String
        if type?.conforms(to: .pdf) == true {
            try Task.checkCancellation()
            guard let document = PDFDocument(data: data), document.pageCount <= 20 else { throw AppFailure("请选择 20 页以内的 PDF。") }
            if let grid = try PDFGridReader.read(document, maxCharacters: maxTextCharacters) {
                guard grid.source.count <= maxTextCharacters else { throw AppFailure("课表内容较长，请按页或分批导入，避免截断漏课。") }
                return ImportPayload(text: grid.source, grid: grid)
            }
            text = try await ImportConcurrency.extractPDFPages(
                pageCount: document.pageCount,
                maxConcurrentOCR: maxConcurrentPDFOCR,
                inspectPage: { index in
                    guard let page = document.page(at: index) else { return .skip }
                    if let content = page.string, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        return .text(content)
                    }
                    return .needsOCR
                },
                renderPage: { index in
                    guard let page = document.page(at: index),
                          let cgImage = page.thumbnail(of: CGSize(width: 2200, height: 3000), for: .mediaBox).cgImage else {
                        throw AppFailure("PDF 页面无法读取。")
                    }
                    return cgImage
                },
                recognize: { cgImage in
                    try await ImageTextRecognition.recognize(cgImage: cgImage)
                }
            )
        } else if type?.conforms(to: .image) == true {
            async let image = ImageAttachment.read(data)
            async let recognized = ImageTextRecognition.recognize(data)
            let attachment = try await image
            let recognizedText = (try? await recognized) ?? ""
            return ImportPayload(text: ImageAttachment.plainText(recognizedText), images: [attachment])
        } else {
            guard let value = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
                throw AppFailure("无法读取文本编码，请使用 UTF-8 文本或 CSV。")
            }
            text = value
        }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw AppFailure("文件中没有可识别的内容。") }
        guard text.count <= maxTextCharacters else { throw AppFailure("课表内容较长，请按页或分批导入，避免截断漏课。") }
        return ImportPayload(text: text)
    }
}
