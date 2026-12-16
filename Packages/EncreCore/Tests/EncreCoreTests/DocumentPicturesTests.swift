import Foundation
import Testing
@testable import EncreCore

@Test func mixedOriginalOnlyRendersMissingTextAndKeepsPhysicalAddresses() async throws {
    let source = DocumentSource(pages: [
        .init(lines: ["Lumière"]), .init(lines: ["  ", "\t"]),
        .init(lines: ["表头与例子"]), .init(lines: []), .init(lines: ["图示的推演"])
    ])
    var rendered = [Int]()
    let request = try DocumentPictures(source: source) { i in
        rendered.append(i)
        return Data([255, 216, 255, UInt8(i)])
    }
    #expect(rendered == [1, 3])
    var turns = [TeachingTurn]()
    let index = try await request.read { call in
        turns.append(call)
        if let photo = call.view {
            let label = try JSONDecoder().decode([String: Int].self, from: Data(call.prompt.utf8))
            #expect(label["pageCount"] == 5)
            #expect(label["physicalPage"] == Int(photo.page))
            #expect(photo.jpeg.last == UInt8(photo.page - 1))
            #expect(!call.prompt.contains("Lumière"))
            return photo.page == 2 ? #"{"evidence":"","blank":true}"# : #"{"evidence":"图中关系","blank":false}"#
        }
        return #"{"boundaries":[{"page":1,"kind":"topic","title":"Lumière"},{"page":3,"kind":"topic","title":"图表"}]}"#
    }
    #expect(turns.compactMap { $0.view?.page } == [2, 4])
    #expect(turns.map(\.purpose) == [.readInk, .readInk, .chapters, .chapters])
    let last = try #require(turns.last)
    struct Page: Decodable { let page: Int; let text: String }
    struct Reading: Decodable { let items: [Page] }
    let text = try JSONDecoder().decode(Reading.self, from: Data(last.prompt.utf8))
    #expect(text.items.map(\.page) == [1, 3, 4, 5])
    #expect(text.items.map(\.text) == ["Lumière", "表头与例子", "图中关系", "图示的推演"])
    #expect(index.count == 5)
    #expect(index.chapter(at: 4)?.start == 3)
    #expect(index.chapter(at: 5)?.title == "图表")
}

@Test func textOnlyAndLongBooksAreNeverRasterizedForTheImageChannel() throws {
    for source in [
        DocumentSource(pages: [.init(lines: ["△"]), .init(lines: ["語彙"])]),
        DocumentSource(pages: []),
        DocumentSource(pages: Array(repeating: .init(lines: []), count: DocumentPictures.limit + 1))
    ] {
        var calls = 0
        #expect(throws: DocumentPlan.Failure.self) {
            try DocumentPictures(source: source) { _ in
                calls += 1
                return Data([255, 216, 255, 1])
            }
        }
        #expect(calls == 0)
    }
}

@Test func aFullyScannedShortBookCannotExceedTheImportRequestBudget() async throws {
    let request = try DocumentPictures(images: Array(repeating: Data([255,216,255,1]), count: DocumentPictures.limit))
    var turns = [TeachingTurn]()
    let index = try await request.read { turn in
        turns.append(turn)
        if let image = turn.view {
            return #"{"evidence":"Plantes \#(image.page)","blank":false}"#
        }
        return #"{"boundaries":[{"page":1,"kind":"topic","title":"Plantes"}]}"#
    }
    #expect(index.count == 18)
    #expect(index.chapter(at: 18)?.title == "Plantes")
    #expect(turns.count == 20)
    #expect(turns.compactMap { $0.view?.page } == (1...18).map { Int64($0) })
}
