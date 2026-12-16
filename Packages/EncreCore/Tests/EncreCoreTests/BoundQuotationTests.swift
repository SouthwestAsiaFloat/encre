import Foundation
import Testing
@testable import EncreCore

@Test func citationsKeepTheMarkedCellAndHeaderSeparate() throws {
    let box = try #require(PageRegion(x: 0.4, y: 0.5, width: 0.1, height: 0.05))
    let focus = Fragment("84", at: box)
    let input = StudyInput(key: "known", evidence: Evidence(origin: .pdf, focus: focus, line: [focus],
        context: "", note: nil))
    let guide = DocumentGuide(physical: 7, title: nil, section: nil, bookmark: "unverified",
        previous: 1, next: nil)
    let oriented = guide.orient(input.evidence, on: [focus], before: [Fragment("kPa", at: .whole)], after: [])
    let support = try #require(oriented.printedSupport)
    let text = try oriented.readingInput()
    #expect(!text.contains("unverified") && !text.contains("trace"))
    let packet = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    let rows = try #require(packet["rows"] as? [[Any]])
    #expect(rows.count == 1 && rows[0][0] as? Int == 1 && rows[0][1] as? Int == 6)
    #expect(rows[0][4] as? String == "kPa")
    let valid = try #require(oriented.anchored(question: "Pressure in kPa?", answer: "84", rows: [1]))
    let draft = input.draft(valid, available: support)
    #expect(valid.quote == "84" && draft.method == .device)
    #expect(draft.input.evidence.printedSupport == support)
    #expect(oriented.anchored(question: "", answer: "", rows: [])?.declined == true)
    #expect(oriented.anchored(question: "", answer: "", rows: [1]) == nil)
    #expect(oriented.anchored(question: "Text?", answer: "字", rows: []) == nil)
    for refs in [[1,1],[0],[2]] {
        #expect(oriented.anchored(question: "Pressure?", answer: "84", rows: refs) == nil)
    }
    #expect(oriented.anchored(question: "Pressure?", answer: "84", rows: [])?.refs.isEmpty == true)
}

@Test func citedLinesCannotAccidentallyPullInAnotherPage() throws {
    let mark = Fragment("glyph", at: .whole)
    var printed = Evidence(origin: .pdf, focus: mark, line: [mark], context: "", note: Fragment("字", at: .whole))
    printed.printedSupport = [1,1,1,1,2,2,3,3].map { .init(page: $0, cells: [mark]) }
    let first = try #require(printed.anchored(question: "Word?", answer: "字", rows: [4,7]))
    #expect(first.refs == [2,3,4,7,8] && first.answer == "字")
    #expect(printed.anchored(question: "Which?", answer: "glyph", rows: [-1]) == nil)
    #expect(printed.anchored(question: "Question", answer: "", rows: []) == nil)
}

@Test func ocrMayOnlyRecheckUnresolvedRealBookmarkDestinations() throws {
    let plan = try DocumentPlanner.plan(.init(
        pages: [.init(lines: ["Entry"]), .init(lines: []), .init(lines: ["Other"])],
        bookmarks: [.init(page: 1, title: "Entry", depth: 0),
                    .init(page: 2, title: "Scan", depth: 0),
                    .init(page: 2, title: "Detail", depth: 1),
                    .init(page: 3, title: "Unknown", depth: 0)]), scope: .directory)
    #expect(plan.unresolvedScans == [2])
}

@Test func aMarkCanBeOnlyPartOfAnAnswerButNeighboursCannotReplaceIt() throws {
    let value = Evidence(origin: .pdf, focus: Fragment("b +", at: .whole),
        line: [Fragment("v = b + 3", at: .whole)], context: "", note: nil)
    let proposal = try #require(value.anchored(question: "Compute v given b", answer: "b + 3", rows: []))
    #expect(proposal.answer == "b + 3" && proposal.quote == "v = b + 3")
    #expect(value.anchored(question: "Compute v given b", answer: "b + 4", rows: []) == nil)
    #expect(value.anchored(question: "", answer: "3", rows: []) == nil)
    #expect(value.anchored(question: "What?", answer: "  ", rows: []) == nil)
}
