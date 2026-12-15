import EncreCore
import PencilKit
import SwiftUI

/// The PDF is a read-only copy. Each page is rendered from its original drawing.
struct PDFExport: Identifiable {
    let id = UUID()
    let url: URL

    @MainActor
    static func make(title: String, pages: [Page], store: CanvasStore) async throws -> PDFExport {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let cleaned = title.components(
            separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters)
        )
        .joined(separator: "-").trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        let name = cleaned.isEmpty ? "Encre" : String(cleaned.prefix(40))
        let url = directory.appending(path: name + ".pdf")
        var success = false
        defer { if !success { try? FileManager.default.removeItem(at: directory) } }
        var box = CGRect(x: 0, y: 0, width: 700, height: 900)
        guard let document = CGContext(url as CFURL, mediaBox: &box, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        var original: Data?
        var attachment: Int64?
        for page in pages {
            if page.pdfIndex != nil, original == nil || attachment != page.attachmentID {
                original = try await store.pdfOriginal(page: page.id)
                attachment = page.attachmentID
            }
            let stored = try await store.drawing(for: page.id)
            try autoreleasepool {
                let drawing = try stored.data.map { try PKDrawing(data: $0) }
                document.beginPDFPage(nil)
                document.translateBy(x: 0, y: box.height)
                document.scaleBy(x: 0.5, y: -0.5)
                page.style.draw(in: document)
                if let index = page.pdfIndex, let original {
                    try Textbook(original, index: index).draw(in: document)
                }
                if let drawing {
                    UIGraphicsPushContext(document)
                    UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
                        drawing.image(from: Paper.bounds, scale: 1.5).draw(in: Paper.bounds)
                    }
                    UIGraphicsPopContext()
                }
                document.endPDFPage()
            }
            await Task.yield()
        }
        document.closePDF()
        guard CGPDFDocument(url as CFURL)?.numberOfPages == pages.count else {
            throw CocoaError(.fileWriteUnknown)
        }
        success = true
        return PDFExport(url: url)
    }
}

struct PDFShareSheet: UIViewControllerRepresentable {
    let export: PDFExport
    func makeUIViewController(context: Context) -> UIActivityViewController {
        let controller = UIActivityViewController(activityItems: [export.url], applicationActivities: nil)
        let directory = export.url.deletingLastPathComponent()
        controller.completionWithItemsHandler = { _, _, _, _ in
            try? FileManager.default.removeItem(at: directory)
        }
        return controller
    }
    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}
