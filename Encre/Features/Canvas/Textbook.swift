import EncreCore
import PDFKit
import Vision

/// Geometry in the PDF's own coordinates → upright, bottom-left paper points. Only the last step flips y.
struct Textbook {
    enum Failure: LocalizedError {
        case unreadable, locked, noPage
        var errorDescription: String? {
            switch self {
            case .unreadable: "无法读取 PDF。请确认文件已下载且完整。"
            case .locked: "请先在本机解锁 PDF，再导入未加密的副本。"
            case .noPage: "PDF 页面无效，无法显示。"
            }
        }
    }

    private let document: PDFDocument
    private let page: PDFPage
    private let ref: CGPDFPage
    private let crop: CGRect
    private let transform: CGAffineTransform

    static func importFile(_ url: URL, to store: CanvasStore) async throws -> Int64 {
        let (bytes, count) = try await read(url)
        return try await store.importPDF(
            title: url.deletingPathExtension().lastPathComponent,
            original: bytes, pageCount: count)
    }

    @concurrent static func read(_ url: URL) async throws -> (Data, Int) {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        guard let pdf = PDFDocument(data: data) else { throw Failure.unreadable }
        guard !pdf.isLocked else { throw Failure.locked }
        guard pdf.pageCount > 0 else { throw Failure.noPage }
        _ = try Textbook(data, index: 0)
        return (data, pdf.pageCount)
    }

    @concurrent static func photo(_ data: Data) async throws -> Data {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let image = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 3000,
                ] as CFDictionary)
        else { throw Failure.noPage }
        let size = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        return UIGraphicsPDFRenderer(bounds: size).pdfData { renderer in
            renderer.beginPage()
            UIImage(cgImage: image).draw(in: size)
        }
    }

    @concurrent static func validate(_ bytes: Data, range: Range<Int>) async throws {
        guard let pdf = PDFDocument(data: bytes), !range.isEmpty, range.lowerBound >= 0,
            range.upperBound <= pdf.pageCount
        else { throw Failure.noPage }
        for i in range {
            guard let ref = pdf.page(at: i)?.pageRef,
                !ref.getBoxRect(.cropBox).intersection(ref.getBoxRect(.mediaBox)).isEmpty
            else { throw Failure.noPage }
        }
    }

    init(_ data: Data, index: Int) throws {
        guard let pdf = PDFDocument(data: data), index >= 0, index < pdf.pageCount,
            let page = pdf.page(at: index), let ref = page.pageRef
        else { throw Failure.noPage }
        document = pdf
        self.page = page
        self.ref = ref
        crop = ref.getBoxRect(.cropBox).intersection(ref.getBoxRect(.mediaBox))
        let paper = Paper.bounds
        let base = ref.getDrawingTransform(.cropBox, rect: paper, rotate: 0, preserveAspectRatio: true)
        let rect = crop.applying(base)
        guard !rect.isEmpty, !rect.isInfinite else { throw Failure.noPage }
        let scale = min(paper.width / rect.width, paper.height / rect.height)
        transform = base.concatenating(
            CGAffineTransform(
                a: scale, b: 0, c: 0, d: scale,
                tx: paper.midX - rect.midX * scale, ty: paper.midY - rect.midY * scale))
    }

    /// Caller supplies a top-left paper context, the same as the drawing.
    func draw(in context: CGContext) {
        context.saveGState()
        context.translateBy(x: 0, y: Paper.bounds.height)
        context.scaleBy(x: 1, y: -1)
        context.concatenate(transform)
        context.clip(to: crop)
        context.drawPDFPage(ref)
        context.restoreGState()
    }

    func raster() throws -> CGImage {
        let paper = Paper.bounds
        let scale = 1.5
        guard
            let context = CGContext(
                data: nil, width: Int(paper.width * scale), height: Int(paper.height * scale),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw Failure.noPage }
        context.scaleBy(x: scale, y: scale)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(paper)
        context.translateBy(x: 0, y: paper.height)
        context.scaleBy(x: 1, y: -1)
        draw(in: context)
        guard let image = context.makeImage() else { throw Failure.noPage }
        return image
    }

    @concurrent static func background(_ data: Data, index: Int) async throws -> CGImage {
        try autoreleasepool { try Textbook(data, index: index).raster() }
    }

    @concurrent static func layout(_ data: Data, index: Int) async throws -> PrintLayout {
        let page: (words: [Fragment], image: CGImage?) = try autoreleasepool {
            let book = try Textbook(data, index: index)
            let words = book.textLayer()
            return (words, words.isEmpty ? try book.raster() : nil)
        }
        guard let image = page.image else { return PrintLayout(words: page.words, scanned: false) }
        // Vision synchronously waits on user-initiated work. Match its QoS for this single scan,
        // keeping PDF rendering, indexing and the rest of the book at utility priority.
        return try await Task(priority: .userInitiated) {
            try autoreleasepool { PrintLayout(words: try ocr(image), scanned: true) }
        }.value
    }

    private static func normalized(_ rect: CGRect, in area: CGRect) -> PageRegion? {
        let r = rect.intersection(area)
        guard !r.isEmpty else { return nil }
        let x = max(0, r.minX / area.width)
        let y = max(0, 1 - r.maxY / area.height)
        return PageRegion(
            x: x, y: y, width: min(1 - x, r.width / area.width), height: min(1 - y, r.height / area.height))
    }

    private func textLayer() -> [Fragment] {
        guard let string = page.string else { return [] }
        var words = [Fragment]()
        let count = page.numberOfCharacters
        for token in string.split(whereSeparator: \.isWhitespace) {
            let range = NSRange(token.startIndex..<token.endIndex, in: string)
            guard NSMaxRange(range) <= count else { continue }
            var rect = CGRect.null
            for i in range.location..<NSMaxRange(range) {
                let glyph = page.characterBounds(at: i).intersection(crop)
                if !glyph.isEmpty { rect = rect.union(glyph) }
            }
            if !rect.isNull, let region = Self.normalized(rect.applying(transform), in: Paper.bounds) {
                words.append(Fragment(String(token), at: region))
            }
        }
        return words
    }

    private static func ocr(_ image: CGImage) throws -> [Fragment] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = true
        let supported = try request.supportedRecognitionLanguages()
        let preferred = ["zh-Hans", "fr-FR", "en-US"] + Locale.preferredLanguages
        var languages = [String]()
        for language in preferred where supported.contains(language) && !languages.contains(language) {
            languages.append(language)
        }
        if !languages.isEmpty { request.recognitionLanguages = languages }
        try VNImageRequestHandler(cgImage: image).perform([request])
        let unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        var words = [Fragment]()
        for result in request.results ?? [] {
            guard let best = result.topCandidates(1).first else { continue }
            let text = best.string
            for token in text.split(whereSeparator: \.isWhitespace) {
                let rect = try? best.boundingBox(for: token.startIndex..<token.endIndex)
                if let region = Self.normalized(rect?.boundingBox ?? result.boundingBox, in: unit) {
                    words.append(Fragment(String(token), at: region))
                }
            }
        }
        return words
    }
}
