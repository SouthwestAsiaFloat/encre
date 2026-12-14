import CryptoKit
import EncreCore
import PencilKit
import Vision

enum Handwriting {
    static func makeIndexer() -> HandwritingIndexer? {
        guard #available(iOS 27, *) else { return nil }
        let available = PKStrokeRecognizer.supportedLanguages.sorted {
            $0.maximalIdentifier < $1.maximalIdentifier
        }
        guard !available.isEmpty else { return nil }
        var preferred = [Locale.Language]()
        for name in ["fr"] + Locale.preferredLanguages + ["zh-Hans"] {
            let language = Locale.Language(identifier: name)
            let match =
                available.first { $0.maximalIdentifier == language.maximalIdentifier }
                ?? available.first { $0.languageCode == language.languageCode }
            if let match, !preferred.contains(match) { preferred.append(match) }
        }
        let languages = preferred.isEmpty ? nil : preferred
        let key = preferred.map(\.maximalIdentifier).joined(separator: ",")
        return HandwritingIndexer(version: "pk-gloss-2-\(PKStrokeRecognizer.recognitionVersion)/\(key)") {
            data in
            try prepare(data) { line in
                let recognizer = PKStrokeRecognizer(preferredLanguages: languages)
                await recognizer.updateDrawing(line)
                let text = await recognizer.recognizedText()
                guard let pair = Self.chineseGloss(in: line) else {
                    if text?.contains(where: \.isLetter) != true, let han = chineseReading(line) {
                        return han
                    }
                    return await separated(text, in: line, using: recognizer)
                }
                // The recognizer may omit the connector entirely when it cannot read the gloss.
                let term = PKStrokeRecognizer(preferredLanguages: languages)
                await term.updateDrawing(pair.term)
                guard let left = await term.recognizedText(), left.contains(where: \.isLetter) else {
                    return text
                }
                return left + " = " + pair.gloss
            }
        }
    }

    /// A full-line reading can collapse word boundaries. Honor a large physical gap only
    /// when the recognizer independently returns exactly the same letters on both sides.
    @available(iOS 27, *)
    private static func separated(
        _ text: String?, in line: PKDrawing, using recognizer: PKStrokeRecognizer
    ) async -> String? {
        guard let text, (8...96).contains(text.count),
            text.allSatisfy({ $0.isLetter && $0 < "\u{0250}" }) else { return text }
        let sorted = line.strokes.sorted { $0.renderBounds.minX < $1.renderBounds.minX }
        var parts = [Set<UUID>]()
        var right = -CGFloat.infinity
        let threshold = max(5, line.bounds.height * 0.31)
        for stroke in sorted {
            if stroke.renderBounds.minX - right > threshold { parts.append([]) }
            parts[parts.count - 1].insert(stroke.id)
            right = max(right, stroke.renderBounds.maxX)
        }
        guard (2...8).contains(parts.count) else { return text }
        var remaining = text[...]
        var words = [String]()
        for ids in parts {
            guard let word = await recognizer.recognizedText(strokeIDs: ids),
                !word.isEmpty, word.lowercased() == remaining.prefix(word.count).lowercased()
            else { return text }
            words.append(String(remaining.prefix(word.count)))
            remaining = remaining.dropFirst(word.count)
        }
        return remaining.isEmpty ? words.joined(separator: " ") : text
    }

    /// A Latin-only stroke recognizer can turn a handwritten Han translation into punctuation.
    /// Only consider an isolated equals sign between two visible groups of strokes.
    private static func chineseGloss(in line: PKDrawing) -> (term: PKDrawing, gloss: String)? {
        guard line.strokes.count >= 9 else { return nil }
        let bars = line.strokes.map(\.renderBounds).filter { $0.width > 2.8 * $0.height }
        let pairs = bars.flatMap { top in
            bars.filter { bottom in
                bottom.minY > top.maxY && bottom.midY - top.midY < top.width * 0.75
                    && abs(top.midX - bottom.midX) < top.width * 0.15
                    && abs(top.width - bottom.width) < top.width * 0.25
            }
        }.filter { sign in
            !line.strokes.contains { other in
                let box = other.renderBounds
                return box.height > sign.height * 1.5 && box.minX < sign.maxX && box.maxX > sign.minX
            }
        }
        guard pairs.count == 1, let sign = pairs.first else { return nil }
        let left = line.strokes.filter { $0.renderBounds.maxX < sign.minX }
        let strokes = line.strokes.filter { $0.renderBounds.minX > sign.maxX }
        guard !left.isEmpty, strokes.count >= 6, left.count + strokes.count + 2 == line.strokes.count
        else { return nil }
        let drawing = PKDrawing(strokes: strokes)
        guard let gloss = chineseReading(drawing) else { return nil }
        return (PKDrawing(strokes: left), gloss)
    }

    private static func chineseReading(_ drawing: PKDrawing) -> String? {
        guard drawing.strokes.count >= 6,
            let best = read(drawing, languages: ["zh-Hans"]), best.confidence >= 0.5,
            best.string.count >= 2, best.string.allSatisfy({ ("\u{3400}"..."\u{9fff}").contains($0) }),
            read(drawing, languages: ["zh-Hans"], scale: 2, correction: false)?.string == best.string
        else { return nil }
        return best.string
    }

    /// Vision can supply local transcripts independently of Foundation Models.
    /// Keep the raster adapter scoped to study and reuse the same per-line signature cache.
    static func visionStudyIndexer() -> HandwritingIndexer? {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        guard let supported = try? request.supportedRecognitionLanguages() else { return nil }
        let languages = ["fr-FR", "en-US", "zh-Hans"].filter(supported.contains)
        guard !languages.isEmpty else { return nil }
        return HandwritingIndexer(version: "vision-notes-2/\(languages.joined(separator: ","))", studyOnly: true) { bytes in
            try prepare(bytes) { line in
                if let pair = chineseGloss(in: line),
                    let left = read(pair.term, languages: languages), left.confidence >= 0.6 {
                    return left.string + " = " + pair.gloss
                }
                if let han = chineseReading(line) { return han }
                guard let result = read(line, languages: languages), result.confidence >= 0.6 else { return nil }
                return result.string
            }
        }
    }

    private static func read(
        _ drawing: PKDrawing, languages: [String], scale: CGFloat = 1, correction: Bool = true
    ) -> VNRecognizedText? {
        let rect = drawing.bounds.insetBy(dx: -20, dy: -20)
        guard !rect.isEmpty, rect.width <= Paper.bounds.width + 40, rect.height <= Paper.bounds.height + 40 else {
            return nil
        }
        let raster = drawing.image(from: rect, scale: 1)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        let image = UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: rect.size))
            raster.draw(in: CGRect(origin: .zero, size: rect.size))
        }
        guard let cg = image.cgImage else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages
        request.usesLanguageCorrection = correction
        try? VNImageRequestHandler(cgImage: cg).perform([request])
        guard request.results?.count == 1 else { return nil }
        return request.results?.first?.topCandidates(1).first
    }

    static func geometry(_ data: Data) throws -> HandwritingPage {
        try prepare(data) { _ in nil }
    }

    private static func prepare(
        _ data: Data, recognize: @escaping @Sendable (PKDrawing) async -> String?
    )
        throws -> HandwritingPage
    {
        let drawing = try PKDrawing(data: data)
        let visible = drawing.strokes.compactMap { stroke -> (PKStroke, InkStroke)? in
            let paper = Paper.bounds
            let box = stroke.renderBounds.intersection(paper)
            guard !box.isEmpty else { return nil }
            let x = box.minX / paper.width
            let y = box.minY / paper.height
            guard
                let region = PageRegion(
                    x: x, y: y, width: min(1 - x, box.width / paper.width),
                    height: min(1 - y, box.height / paper.height))
            else { return nil }
            let digest = fingerprint(stroke)
            let id: UUID
            if #available(iOS 27, *) {
                id = stroke.id
            } else {
                id = digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }
            }
            return (stroke, InkStroke(id: id, region: region, geometry: digest, mark: mark(stroke)))
        }
        let strokes = visible.map(\.0)
        return HandwritingPage(strokes: visible.map(\.1)) { indices in
            await recognize(PKDrawing(strokes: indices.map { strokes[$0] }))
        }
    }

    private static func mark(_ stroke: PKStroke) -> InkStroke.Mark? {
        guard stroke.path.count > 1 else { return nil }
        if stroke.ink.inkType == .marker { return .highlight }
        // Bitmap erasing can split one path into masked fragments, each retaining the original points.
        guard
            let range = stroke.maskedPathRanges.max(by: {
                $0.upperBound - $0.lowerBound < $1.upperBound - $1.lowerBound
            })
        else { return nil }
        let points = stroke.path.indices.compactMap { index -> CGPoint? in
            guard range.contains(CGFloat(index)) else { return nil }
            return stroke.path[index].location.applying(stroke.transform)
        }
        guard let first = points.first, let last = points.last else { return nil }
        var bounds = CGRect(origin: first, size: .zero)
        for p in points { bounds = bounds.union(CGRect(origin: p, size: .zero)) }
        let width = bounds.width
        let height = bounds.height
        let span = hypot(first.x - last.x, first.y - last.y)
        if width > 25, height < max(8, width * 0.2), abs(first.x - last.x) > width * 0.8 {
            return .underline
        }
        if width > 21, height > 14, points.count > 5, span < 0.36 * max(width, height),
            stroke.maskedPathRanges.count <= 1
        {
            let area = zip(points, points.dropFirst() + [first]).reduce(0.0) { total, edge in
                total + edge.0.x * edge.1.y - edge.0.y * edge.1.x
            }
            if abs(area) > width * height * 0.72 { return .circle }
        }
        return nil
    }

    /// A lasso transform may preserve identity. A partial erase may preserve even the outer bounds.
    /// Hash the path and cutouts independently of serialization metadata and session-randomized hashes.
    private static func fingerprint(_ stroke: PKStroke) -> Data {
        let t = stroke.transform
        var values = [t.a, t.b, t.c, t.d, t.tx, t.ty, CGFloat(stroke.path.count)]
        values.reserveCapacity(8 + stroke.path.count * 4)
        for point in stroke.path {
            values.append(point.location.x)
            values.append(point.location.y)
            values.append(point.size.width)
            values.append(point.size.height)
        }
        let ranges = stroke.maskedPathRanges
        values.append(CGFloat(ranges.count))
        for range in ranges {
            values.append(range.lowerBound)
            values.append(range.upperBound)
        }
        stroke.mask?.cgPath.applyWithBlock { pointer in
            let element = pointer.pointee
            values.append(CGFloat(element.type.rawValue))
            let count: Int
            switch element.type {
            case .moveToPoint, .addLineToPoint: count = 1
            case .addQuadCurveToPoint: count = 2
            case .addCurveToPoint: count = 3
            case .closeSubpath: count = 0
            @unknown default: count = 0
            }
            for i in 0..<count {
                values.append(element.points[i].x)
                values.append(element.points[i].y)
            }
        }
        return values.withUnsafeBytes { Data(SHA256.hash(data: $0)) }
    }
}

extension Handwriting {
    /// No window, background layer, toolbar, page beyond the paper or unsaved strokes.
    static func renderEvidence(_ bytes: Data, _ region: PageRegion) async throws -> Data {
        try Task.checkCancellation()
        return try autoreleasepool {
            let drawing = try PKDrawing(data: bytes)
            let paper = Paper.bounds
            let box = CGRect(x: region.x * paper.width, y: region.y * paper.height,
                             width: region.width * paper.width, height: region.height * paper.height).intersection(paper)
            guard !box.isEmpty else { throw StudyError.outdated }
            let full = box == paper
            let scale = min(full ? 0.85 : 2.5, 1920 / max(box.width, box.height))
            let image = drawing.image(from: box, scale: scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = scale
            format.opaque = true
            let renderer = UIGraphicsImageRenderer(size: box.size, format: format)
            let bounds = CGRect(origin: .zero, size: box.size)
            return renderer.jpegData(withCompressionQuality: 0.9) { context in
                UIColor.white.setFill()
                context.fill(bounds)
                context.cgContext.clip(to: bounds)
                image.draw(in: bounds)
            }
        }
    }
}
