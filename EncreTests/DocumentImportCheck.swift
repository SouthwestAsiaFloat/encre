// Host-only integration check. Uses synthetic PDF pages and a disposable database.
import CoreText
import Foundation
import PDFKit
@testable import EncreCore

@main enum DocumentImportCheck {
    private enum Failure: Error { case pdf, channel, mapping, photo, lease }

    /// The printed pages have selectable text, the intervening plates are graphics only.
    private static func book(plates: Set<Int>) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 360, height: 480)
        guard let consumer = CGDataConsumer(data: data),
              let page = CGContext(consumer: consumer, mediaBox: &box, nil) else { throw Failure.pdf }
        let font = CTFontCreateWithName("Helvetica" as CFString, 20, nil)
        for number in 1...5 {
            page.beginPDFPage(nil)
            if plates.contains(number) {
                page.setFillColor(red: CGFloat(number) / 5, green: 0.25, blue: 0.33, alpha: 1)
                page.fillEllipse(in: CGRect(x: 36, y: 120, width: 60 * number, height: 160))
            } else {
                page.textPosition = CGPoint(x: 24, y: 385)
                let text = NSAttributedString(string: "Sheet \(number) optics",
                    attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font])
                CTLineDraw(CTLineCreateWithAttributedString(text), page)
            }
            page.endPDFPage()
        }
        page.closePDF()
        return data as Data
    }

    /// Go through the ordinary worker, including renewal of its database lease.
    /// An isolated direct call to learn() does not run the worker's renewal task.
    private static func slowPage(_ data: Data) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appending(path: "slow.sqlite3")
        let store = CanvasStore(databaseURL: url)
        let id = try await store.importPDF(title: "Delay", original: data, pageCount: 5)
        let page = try await store.pages(in: id)[1].id
        let box = PageRegion(x: 0.20, y: 0.40, width: 0.08, height: 0.02)!
        let before = PageRegion(x: 0.11, y: 0.40, width: 0.08, height: 0.02)!
        let delay = CanvasStore.leaseDuration + 2
        let engine = LearningEngine(parser: 1, geometry: { _ in
            let mark = InkStroke(id: UUID(), region: box, geometry: Data([4]), mark: .highlight)
            return HandwritingPage(strokes: [mark]) { _ in nil }
        }, read: { _, position in
            guard position == 1 else { throw Failure.mapping }
            try await Task.sleep(for: .seconds(delay))
            return PrintLayout(words: [Fragment("Bright", at: before), Fragment("light", at: box)], scanned: true)
        }, propose: { _ in nil })
        try await store.save(Data([1]), for: page, expecting: 0)
        let worker = AgentRuntime(store: store, render: { _ in throw Failure.channel }, learning: engine)
        let deadline = ContinuousClock.now.advanced(by: .seconds(delay + 12))
        await worker.resume()
        while ContinuousClock.now < deadline {
            if let step = try await store.studyOverview().analyses.first, step.state == .completed { break }
            try await Task.sleep(for: .milliseconds(100))
        }
        await worker.suspend()
        let check = try await CanvasStore(databaseURL: url).studyOverview()
        guard let step = check.analyses.first, step.pageID == page, step.revision == 1,
              step.state == .completed, step.attempts == 1, check.suggestions.count == 1,
              check.suggestions.first?.answer == "light" else { throw Failure.lease }
        print("Worker · simulated page delay \(delay)s · completed in one attempt · one stored suggestion")
    }

    static func main() async throws {
        let data = try book(plates: [2, 4])
        guard case .pictures(let request) = try await DocumentReader.prepareForAgent(data, pictures: true),
              request.images.count == 2, let pdf = PDFDocument(data: data) else { throw Failure.channel }
        for (i, original) in [2, 4].enumerated() {
            let turn = try request.turn(i)
            guard let sheet = pdf.page(at: original - 1), let photo = turn.view,
                  photo.page == Int64(original),
                  try photo.jpeg == DocumentReader.jpeg(DocumentReader.raster(sheet))
            else { throw Failure.photo }
        }
        guard case .text(let local) = try await DocumentReader.prepareForAgent(data, pictures: false),
              local.pageCount == 5, Set([1, 3, 5]).isSubset(of: local.clues.flatMap(\.pages)),
              case .text(let digital) = try await DocumentReader.prepareForAgent(book(plates: []), pictures: true),
              digital.clues.flatMap(\.pages) == [1, 2, 3, 4, 5] else { throw Failure.mapping }
        print("PDFKit · mixed images at 2,4 · no images without consent or on text-only PDF · no model")
        try await slowPage(data)
    }
}
