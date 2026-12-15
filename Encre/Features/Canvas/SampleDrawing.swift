import EncreCore
import PencilKit

#if DEBUG && targetEnvironment(simulator)
    import PDFKit
#endif

/// Render only the saved PKDrawing. UIKit view state, zoom, and stationery are deliberately absent.
enum SnapshotRenderer {
    enum Failure: LocalizedError {
        case unavailable
        var errorDescription: String? { "无法生成笔迹快照" }
    }

    static func render(_ data: Data) async throws -> InkSnapshot {
        try autoreleasepool {
            let drawing = try PKDrawing(data: data)
            let width = Int(Paper.bounds.width / 2)
            let height = Int(Paper.bounds.height / 2)
            var alpha = Data(count: width * height)
            if !drawing.strokes.isEmpty {
                guard let image = drawing.image(from: Paper.bounds, scale: 0.5).cgImage else {
                    throw Failure.unavailable
                }
                try alpha.withUnsafeMutableBytes { pixels in
                    guard
                        let context = CGContext(
                            data: pixels.baseAddress, width: width, height: height,
                            bitsPerComponent: 8, bytesPerRow: width,
                            space: CGColorSpaceCreateDeviceGray(),
                            bitmapInfo: CGImageAlphaInfo.none.rawValue)
                    else {
                        throw Failure.unavailable
                    }
                    let area = CGRect(x: 0, y: 0, width: width, height: height)
                    context.clip(to: area, mask: image)
                    context.setFillColor(gray: 1, alpha: 1)
                    context.fill(area)
                }
            }
            guard let mask = InkSnapshot(width: width, height: height, alpha: alpha) else {
                throw Failure.unavailable
            }
            return mask
        }
    }
}

/// Original editable strokes for the two fixed rows. The matching regions live in LocalSample.
enum SampleDrawing {
    private typealias Path = [(CGFloat, CGFloat)]
    private static let navy = UIColor(red: 0.09, green: 0.19, blue: 0.29, alpha: 1)
    private static let teal = UIColor(red: 0.01, green: 0.43, blue: 0.37, alpha: 1)
    private static let gold = UIColor(red: 0.90, green: 0.52, blue: 0.08, alpha: 1)
    private static let blue = UIColor(red: 0.16, green: 0.35, blue: 0.73, alpha: 1)

    static let drawing = makeDrawing()

    private static func makeDrawing(prose: String? = nil) -> PKDrawing {
        var strokes = [PKStroke]()
        func stroke(
            _ path: Path, x: CGFloat = 0, y: CGFloat = 0, scale: CGFloat = 1,
            color: UIColor = navy, weight: CGFloat = 8
        ) {
            var points = [PKStrokePoint]()
            func point(_ dx: CGFloat, _ dy: CGFloat) {
                let size = weight * (0.95 + 0.05 * sin(CGFloat(points.count) / 5))
                points.append(
                    PKStrokePoint(
                        location: CGPoint(x: x + dx * scale, y: y + dy * scale),
                        timeOffset: Double(points.count) / 120, size: CGSize(width: size, height: size),
                        opacity: 1, force: 0.7, azimuth: 0, altitude: .pi / 2))
            }
            guard let start = path.first else { return }
            point(start.0, start.1)
            for (from, to) in zip(path, path.dropFirst()) {
                let dx = to.0 - from.0
                let dy = to.1 - from.1
                let count = max(1, Int(ceil(hypot(dx, dy) * scale / 5)))
                for i in 1...count {
                    let t = CGFloat(i) / CGFloat(count)
                    point(from.0 + t * dx, from.1 + t * dy)
                }
            }
            let ink = PKInk(.pen, color: color)
            let path = PKStrokePath(
                controlPoints: points, creationDate: Date(timeIntervalSince1970: Double(strokes.count)))
            strokes.append(PKStroke(ink: ink, path: path, randomSeed: UInt32(strokes.count)))
        }
        func word(_ text: String, x: CGFloat, y: CGFloat, scale: CGFloat, color: UIColor, weight: CGFloat) {
            var cursor = x
            for letter in text {
                guard let glyph = alphabet[letter] else {
                    cursor += 32 * scale
                    continue
                }
                for path in glyph.paths {
                    stroke(path, x: cursor, y: y, scale: scale, color: color, weight: weight)
                }
                cursor += glyph.width * scale
            }
        }
        #if DEBUG && targetEnvironment(simulator)
            if let prose {
                word(prose, x: 150, y: 335, scale: 1.12, color: navy, weight: 6)
                return PKDrawing(strokes: strokes)
            }
        #endif
        word("Les saisons", x: 154, y: 91, scale: 1.34, color: teal, weight: 8)
        stroke([(155, 228), (323, 222), (490, 221), (710, 224), (786, 230)], color: teal, weight: 5)

        // Summer
        let sun: Path = (0...32).map { i in
            let angle = CGFloat(i) * .pi / 16
            return (31 * cos(angle), 31 * sin(angle))
        }
        stroke(sun, x: 217, y: 416, color: gold, weight: 7)
        for i in 0..<8 {
            let a = CGFloat(i) * .pi / 4
            stroke(
                [(50 * cos(a), 50 * sin(a)), (68 * cos(a), 68 * sin(a))],
                x: 217, y: 416, color: gold, weight: 7)
        }
        word("été", x: 352, y: 339, scale: 1.6, color: blue, weight: 9)
        // Winter
        for i in 0..<6 {
            let a = CGFloat(i) * .pi / 3 + .pi / 2
            func rotated(_ x: CGFloat, _ y: CGFloat) -> (CGFloat, CGFloat) {
                (x * cos(a) - y * sin(a), x * sin(a) + y * cos(a))
            }
            stroke([(0, 0), rotated(65, 0)], x: 217, y: 743, color: blue, weight: 7)
            stroke(
                [rotated(47, -15), rotated(33, 0), rotated(47, 15)], x: 217, y: 743, color: blue, weight: 6)
        }
        word("hiver", x: 321, y: 669, scale: 1.34, color: blue, weight: 9)
        for y: CGFloat in [416, 743] {
            stroke([(695, y - 14), (773, y - 17)], color: teal)
            stroke([(694, y + 16), (774, y + 13)], color: teal)
        }
        for path in summer { stroke(path, x: 862, y: 338, scale: 1.5) }
        for path in winter { stroke(path, x: 862, y: 665, scale: 1.5) }
        for y: CGFloat in [344, 671] {
            for path in sky { stroke(path, x: 1050, y: y, scale: 1.5) }
        }
        return PKDrawing(strokes: strokes)
    }

    private static let alphabet: [Character: (width: CGFloat, paths: [Path])] = {
        let e: Path = [
            (7, 58), (26, 55), (41, 46), (43, 36), (37, 30), (26, 31), (16, 39), (8, 53),
            (6, 68), (11, 78), (22, 82), (36, 79), (49, 70),
        ]
        return [
            "L": (60, [[(20, 3), (15, 28), (7, 80), (28, 77), (53, 76)]]),
            "d": (58, [[(42, 36), (30, 31), (17, 36), (6, 56), (5, 72), (13, 82), (27, 76),
                         (39, 55), (51, 0), (41, 56), (39, 74), (43, 80), (52, 77)]]),
            "l": (28, [[(20, 0), (6, 66), (6, 78), (13, 82), (24, 76)]]),
            "u": (57, [[(14, 31), (5, 67), (8, 78), (18, 81), (31, 72), (43, 51), (49, 30),
                        (40, 75), (45, 81), (52, 78)]]),
            "e": (54, [e]), "é": (54, [e, [(28, 17), (46, 0)]]),
            "t": (40, [[(26, 6), (17, 38), (10, 68), (12, 78), (20, 81), (34, 73)], [(2, 32), (38, 29)]]),
            "s": (
                48,
                [
                    [
                        (44, 36), (38, 30), (24, 30), (12, 37), (11, 45), (16, 51), (34, 59),
                        (38, 67), (33, 76), (21, 81), (10, 80), (4, 74),
                    ]
                ]
            ),
            "a": (
                56,
                [
                    [
                        (43, 39), (35, 32), (23, 32), (13, 41), (6, 59), (7, 74), (14, 80), (24, 78),
                        (37, 65), (45, 34), (36, 70), (38, 80), (49, 78),
                    ]
                ]
            ),
            "i": (27, [[(16, 31), (7, 68), (8, 78), (17, 80), (23, 75)], [(20, 9), (21, 6)]]),
            "o": (
                54,
                [
                    [
                        (34, 32), (20, 34), (9, 49), (6, 65), (10, 77), (21, 82), (36, 75),
                        (44, 59), (45, 41), (39, 33), (29, 32),
                    ]
                ]
            ),
            "n": (
                58,
                [
                    [
                        (15, 31), (5, 81), (14, 54), (24, 39), (36, 31), (44, 32), (46, 43),
                        (39, 69), (41, 79), (50, 78),
                    ]
                ]
            ),
            "h": (
                56,
                [
                    [
                        (24, 0), (15, 36), (5, 81), (14, 54), (25, 38), (38, 32), (45, 37), (44, 48),
                        (38, 72), (42, 79), (50, 77),
                    ]
                ]
            ),
            "v": (54, [[(8, 30), (12, 58), (20, 80), (29, 70), (43, 47), (47, 30)]]),
            "r": (50, [[(14, 31), (4, 81), (15, 50), (26, 36), (36, 31), (45, 35)]]),
        ]
    }()

    private static let summer: [Path] = [
        [(8, 4), (92, 1)], [(51, 4), (43, 16)], [(22, 16), (23, 56)],
        [(23, 16), (78, 14), (76, 55)], [(25, 29), (75, 27)], [(24, 42), (74, 40)], [(24, 55), (76, 53)],
        [(39, 56), (26, 69), (10, 77)], [(32, 65), (78, 62), (60, 80), (39, 92), (6, 103)],
        [(27, 70), (49, 83), (74, 94), (96, 98)],
    ]
    private static let winter: [Path] = [
        [(39, 0), (26, 18), (10, 31)], [(31, 14), (75, 10), (58, 32), (37, 49), (6, 60)],
        [(25, 23), (45, 39), (69, 51), (96, 57)], [(41, 58), (58, 68)], [(31, 82), (49, 88), (68, 99)],
    ]
    private static let sky: [Path] = [
        [(16, 10), (84, 6)], [(5, 43), (95, 38)], [(51, 9), (49, 37), (43, 58), (32, 77), (7, 96)],
        [(49, 43), (62, 65), (79, 83), (96, 91)],
    ]
}

#if DEBUG && targetEnvironment(simulator)
    extension SampleDrawing {
        /// Only editable French strokes on an ordinary page. No text or reference image enters the index.
        static func prepareTestInk(in store: CanvasStore) async throws {
            guard let action = ProcessInfo.processInfo.environment["ENCRE_TEST_INK"] else { return }
            let books = try await store.notebooks()
            if action == "prose", books.count == 1, let first = books.first?.lastPageID {
                let data = makeDrawing(prose: "La terre est ronde").dataRepresentation()
                try await store.save(data, for: first, expecting: 0)
            } else if action == "appendProse", books.count == 1, let first = books.first?.lastPageID {
                let saved = try await store.drawing(for: first)
                guard saved.revision == 1, let bytes = saved.data else { return }
                var current = try PKDrawing(data: bytes)
                var more = makeDrawing(prose: "Le soleil est une étoile")
                more.transform(using: CGAffineTransform(translationX: 0, y: 530))
                current.append(more)
                try await store.save(current.dataRepresentation(), for: first, expecting: saved.revision)
            } else if (action == "pair" || action == "gap"), books.count == 1, let first = books.first?.lastPageID {
                let words = drawing.strokes.filter {
                    (310...1220).contains($0.renderBounds.midX) && (290...520).contains($0.renderBounds.midY)
                        && (action == "pair" || !(670...800).contains($0.renderBounds.midX))
                }
                try await store.save(PKDrawing(strokes: words).dataRepresentation(), for: first, expecting: 0)
            } else if action == "seed", books.count == 1, let home = books.first, let first = home.lastPageID {
                let words = drawing.strokes.filter {
                    let box = $0.renderBounds
                    return (310...650).contains(box.midX) && (290...820).contains(box.midY)
                }
                let book = try await store.createNotebook(title: "Carnet", paper: .plain)
                let page = try await store.appendPage(to: book, paper: .plain)
                try await store.save(PKDrawing(strokes: words).dataRepresentation(), for: page, expecting: 0)
                try await store.remember(page: first, in: home.id)
            } else if action == "move", let book = books.first(where: { $0.title == "Carnet" }),
                let page = book.lastPageID
            {
                let saved = try await store.drawing(for: page)
                guard let data = saved.data else { return }
                let strokes = try PKDrawing(data: data).strokes.map { stroke in
                    var moved = stroke
                    if stroke.renderBounds.midY < 550 {
                        moved.transform = stroke.transform.translatedBy(x: 480, y: 920)
                    }
                    return moved
                }
                try await store.save(
                    PKDrawing(strokes: strokes).dataRepresentation(), for: page, expecting: saved.revision)
            }
        }
    }
#endif

#if DEBUG && targetEnvironment(simulator)
    extension SampleDrawing {
        /// Generates original pages and editable ink only in a UUID-scoped UI test database.
        @MainActor static func textbookFixture(in store: CanvasStore) async throws {
            let env = ProcessInfo.processInfo.environment
            if let mode = env["ENCRE_TEST_PDF"], try await store.notebooks().count == 1 {
                let bounds = CGRect(x: 0, y: 0, width: 700, height: 900)
                func printText() {
                    let style: [NSAttributedString.Key: Any] = [
                        .font: UIFont.systemFont(ofSize: 24), .foregroundColor: UIColor.black,
                    ]
                    ("Blue lake" as NSString).draw(at: CGPoint(x: 172, y: 345), withAttributes: style)
                    ("Green forest" as NSString).draw(at: CGPoint(x: 420, y: 345), withAttributes: style)
                }
                var pdf = UIGraphicsPDFRenderer(bounds: bounds).pdfData { context in
                    if mode == "outline" {
                        let chapters = [
                            ("Photosynthèse et lumière", "Les feuilles absorbent la lumière du soleil."),
                            ("Photosynthèse et énergie", "Les plantes produisent du glucose."),
                            ("Roches volcaniques", "Le basalte provient du refroidissement de la lave."),
                            ("Photosynthèse sous-marine", "Les algues transforment aussi la lumière."),
                        ]
                        for (title, text) in chapters {
                            context.beginPage()
                            (title as NSString).draw(
                                at: CGPoint(x: 68, y: 108),
                                withAttributes: [.font: UIFont.boldSystemFont(ofSize: 32)])
                            (text as NSString).draw(
                                at: CGPoint(x: 68, y: 180),
                                withAttributes: [.font: UIFont.systemFont(ofSize: 21)])
                        }
                        return
                    }
                    context.beginPage()
                    printText()
                    context.beginPage()
                    let image = UIGraphicsImageRenderer(bounds: bounds).image { _ in printText() }
                    image.draw(in: bounds)
                }
                if mode == "rotate", let doc = PDFDocument(data: pdf), let page = doc.page(at: 0) {
                    page.setBounds(CGRect(x: 50, y: 100, width: 600, height: 700), for: .cropBox)
                    page.rotation = 90
                    guard let bytes = doc.dataRepresentation() else { throw Textbook.Failure.noPage }
                    pdf = bytes
                }
                let url = URL.temporaryDirectory.appending(path: "Field Notes.pdf")
                try pdf.write(to: url, options: .atomic)
                defer { try? FileManager.default.removeItem(at: url) }
                let notebook = try await Textbook.importFile(url, to: store)
                if mode == "mixed" {
                    try await Textbook.validate(pdf, range: 1..<2)
                    _ = try await store.insertPDF(pdf, pages: 1..<2, in: notebook, at: 2)
                    let image = UIGraphicsImageRenderer(bounds: bounds).pngData { _ in printText() }
                    let photo = try await Textbook.photo(image)
                    _ = try await store.insertPDF(photo, pages: 0..<1, in: notebook, at: 1, photo: true)
                }
            }
            guard let marks = env["ENCRE_TEST_MARKS"], let book = try await store.notebooks().first else {
                return
            }
            let pages = try await store.pages(in: book.id)
            for mark in marks.split(separator: ";") {
                let values = mark.split(separator: ",").compactMap { Double($0) }
                guard values.count == 6, let index = Int(exactly: values[0]), pages.indices.contains(index),
                    pages[index].pdfIndex != nil
                else { continue }
                let target = pages[index].id
                let center = CGPoint(x: 1400 * values[1], y: 1800 * values[2])
                let points = (0...64).map { i in
                    let angle = Double(i) * .pi / 32
                    let p = CGPoint(
                        x: center.x + values[3] * cos(angle), y: center.y + values[4] * sin(angle))
                    return PKStrokePoint(
                        location: p, timeOffset: Double(i) / 120, size: CGSize(width: 4, height: 4),
                        opacity: 1, force: 0.7, azimuth: 0, altitude: .pi / 2)
                }
                let path = PKStrokePath(controlPoints: points, creationDate: Date())
                var strokes = [PKStroke(ink: PKInk(.pen, color: .systemRed), path: path)]
                if values[5] > 0 {
                    for var stroke in drawing.strokes
                    where (310...650).contains(stroke.renderBounds.midX)
                        && (290...520).contains(stroke.renderBounds.midY)
                    {
                        stroke.transform = CGAffineTransform(
                            a: 0.4, b: 0, c: 0, d: 0.4,
                            tx: 1400 * values[5] - 140, ty: center.y - 162)
                        strokes.append(stroke)
                    }
                }
                let saved = try await store.drawing(for: target)
                if saved.revision == 0 {
                    try await store.save(
                        PKDrawing(strokes: strokes).dataRepresentation(), for: target, expecting: 0)
                }
            }
        }
    }
#endif
