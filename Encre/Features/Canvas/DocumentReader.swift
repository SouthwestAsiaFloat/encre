import EncreCore
import PDFKit
import Vision
import ImageIO
import UniformTypeIdentifiers

/// Uses only the original PDF. Neither the PencilKit drawing nor PDF annotations are rendered.
enum DocumentReader {
    private static func bookmarks(_ pdf: PDFDocument) -> [DocumentIndex.Entry] {
        guard let root = pdf.outlineRoot else { return [] }
        var result = [DocumentIndex.Entry]()
        var budget = 32_768
        var seen = Set<ObjectIdentifier>()
        func visit(_ node: PDFOutline, depth: Int) {
            guard depth < 32, seen.insert(ObjectIdentifier(node)).inserted else { return }
            for i in 0..<node.numberOfChildren {
                guard budget > 0 else { break }
                budget -= 1
                guard let entry = node.child(at: i) else { continue }
                let target = entry.destination ?? (entry.action as? PDFActionGoTo)?.destination
                if let label = entry.label, let page = target?.page {
                    let index = pdf.index(for: page)
                    if (0..<pdf.pageCount).contains(index) {
                        result.append(.init(page: index + 1, title: label, depth: depth))
                    }
                }
                visit(entry, depth: depth + 1)
            }
        }
        visit(root, depth: 0)
        return result
    }

    static func raster(_ page: PDFPage) throws -> CGImage {
        guard let ref = page.pageRef else { throw DocumentPlan.Failure.noEvidence }
        let box = ref.getBoxRect(.cropBox).intersection(ref.getBoxRect(.mediaBox))
        guard box.width > 0, box.height > 0, !box.isInfinite else { throw DocumentPlan.Failure.noEvidence }
        let rotated = ref.rotationAngle % 180 != 0
        let scale = 1800 / max(box.width, box.height)
        let width = Int(((rotated ? box.height : box.width) * scale).rounded(.up))
        let height = Int(((rotated ? box.width : box.height) * scale).rounded(.up))
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw DocumentPlan.Failure.noEvidence }
        let area = CGRect(x: 0, y: 0, width: width, height: height)
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(area)
        ctx.concatenate(ref.getDrawingTransform(.cropBox, rect: area, rotate: 0, preserveAspectRatio: true))
        ctx.drawPDFPage(ref)
        guard let image = ctx.makeImage() else { throw DocumentPlan.Failure.noEvidence }
        return image
    }

    static func jpeg(_ image: CGImage) throws -> Data {
        let output = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw DocumentPlan.Failure.noEvidence }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(writer), output.length < 1_000_000 else { throw DocumentPlan.Failure.tooLong }
        return output as Data
    }

    private static func scan(_ page: PDFPage) throws -> DocumentPage {
        let image = try raster(page)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        let lines = (request.results ?? []).compactMap { row -> (String, CGFloat)? in
            guard let word = row.topCandidates(1).first else { return nil }
            return (word.string, row.boundingBox.height)
        }
        return DocumentPage(lines: lines.map(\.0), display: lines.max { $0.1 < $1.1 }?.0, scanned: true)
    }

    private static func prominent(_ page: PDFPage, lines: [String]) -> String? {
        guard let text = page.attributedString, text.length > 0 else { return nil }
        var size = CGFloat.zero, offset = 0
        text.enumerateAttribute(.font, in: NSRange(location: 0, length: text.length)) { value, range, _ in
            #if os(macOS)
            let point = (value as? NSFont)?.pointSize ?? 0
            #else
            let point = (value as? UIFont)?.pointSize ?? 0
            #endif
            if point > size {
                size = point
                offset = range.location
            }
        }
        let string = text.string as NSString
        let range = string.lineRange(for: NSRange(location: offset, length: 0))
        let line = string.substring(with: range).trimmingCharacters(in: .newlines)
        return lines.contains(line) ? line : nil
    }

    static func extract(_ data: Data, scanEmpty: Bool, layout: Bool) throws -> DocumentSource {
        guard let pdf = PDFDocument(data: data), !pdf.isLocked, pdf.pageCount > 0 else {
            throw DocumentPlan.Failure.noEvidence
        }
        let marks = bookmarks(pdf)
        var pages = [DocumentPage]()
        for i in 0..<pdf.pageCount {
            try Task.checkCancellation()
            try autoreleasepool {
                guard let page = pdf.page(at: i) else { throw DocumentPlan.Failure.noEvidence }
                let lines = (page.string ?? "").split(whereSeparator: \.isNewline).map(String.init)
                if scanEmpty && lines.allSatisfy({ $0.allSatisfy(\.isWhitespace) }) {
                    pages.append(try scan(page))
                } else {
                    pages.append(.init(lines: lines, display: layout ? prominent(page, lines: lines) : nil))
                }
            }
        }
        return DocumentSource(pages: pages, bookmarks: marks)
    }

    @concurrent static func prepare(_ data: Data, scope: DocumentPlan.Scope) async throws -> DocumentPlan {
        let pages = scope == .pages
        let source = try extract(data, scanEmpty: pages, layout: pages)
        return try DocumentPlanner.plan(source, scope: scope)
    }
}

extension DocumentReader {
    @concurrent private static func pictures(_ data: Data, source: DocumentSource) async throws -> DocumentPictures {
        guard let document = PDFDocument(data: data), !document.isLocked,
              document.pageCount == source.pages.count else {
            throw DocumentPlan.Failure.noEvidence
        }
        return try DocumentPictures(source: source) { offset in
            try autoreleasepool {
                guard let page = document.page(at: offset) else { throw DocumentPlan.Failure.noEvidence }
                return try jpeg(raster(page))
            }
        }
    }

    @concurrent static func navigation(_ data: Data, count: Int) async throws -> [DocumentIndex.Entry] {
        guard let pdf = PDFDocument(data: data), !pdf.isLocked else { throw DocumentPlan.Failure.noEvidence }
        guard pdf.pageCount == count else { throw StudyError.outdated }
        return bookmarks(pdf)
    }
}

extension DocumentReader {
    enum Material: Sendable {
        case text(DocumentPlan)
        case pictures(DocumentPictures)
    }

    @concurrent static func prepareForAgent(_ data: Data, pictures: Bool) async throws -> Material {
        let text = try extract(data, scanEmpty: false, layout: false)
        if let plan = try? DocumentPlanner.plan(text, scope: .directory), plan.maximumRequests > 0 {
            if plan.unresolvedScans.isEmpty { return .text(plan) }
            // A bookmark pointing to an image is a locator, not proof of a
            // heading. Recognize only those destination pages first.
            guard let pdf = PDFDocument(data: data), !pdf.isLocked, pdf.pageCount == text.pages.count
            else { throw DocumentPlan.Failure.noEvidence }
            var pages = text.pages
            for page in plan.unresolvedScans.sorted() {
                try Task.checkCancellation()
                guard let original = pdf.page(at: page - 1) else { throw DocumentPlan.Failure.noEvidence }
                pages[page - 1] = try scan(original)
            }
            let updated = DocumentSource(pages: pages, bookmarks: text.bookmarks)
            if let index = try? DocumentPlanner.plan(updated, scope: .directory),
               index.unresolvedScans.isEmpty, index.maximumRequests > 0 { return .text(index) }
        }
        try Task.checkCancellation()
        if pictures, text.pages.count <= DocumentPictures.limit, text.pages.contains(where: { !$0.hasText }),
           let mixed = try? await self.pictures(data, source: text) {
            return .pictures(mixed)
        }
        try Task.checkCancellation()
        let excerpts = try await prepare(data, scope: .pages)
        guard excerpts.maximumRequests > 0 else { throw DocumentPlan.Failure.tooLong }
        return .text(excerpts)
    }
}
