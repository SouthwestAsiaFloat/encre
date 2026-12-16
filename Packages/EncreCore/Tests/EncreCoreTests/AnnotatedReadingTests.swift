import CryptoKit
import Foundation
import Testing
@testable import EncreCore

@Test func inkDeltaHandlesSplitStrokesAndErasures() throws {
    let id = UUID()
    let before = InkStroke(id: id, region: .whole, geometry: Data([1]))
    let left = InkStroke(id: id, region: PageRegion(x: 0, y: 0, width: 0.1, height: 0.1)!, geometry: Data([2]))
    let right = InkStroke(id: id, region: PageRegion(x: 0.7, y: 0, width: 0.1, height: 0.1)!, geometry: Data([3]))
    let delta = InkDelta(before: [before], now: [left, right])
    #expect(delta.former == [PageRegion.whole.grid])
    #expect(delta.modified == [left.region.grid, right.region.grid])
    #expect(delta.added.isEmpty)
    #expect(!InkDelta(before: [left,right], now: [left]).hasNewInk)
}

@Test(arguments: [false, true])
func visualLearningChecksRevisionBeforeSendAndReloadsOnlySupportedDrafts(photo: Bool) async throws {
    try await withStudyStore { store, url in
        let book = try await store.createNotebook(title: "hidden", paper: .plain)
        let page = try await store.insertPDF(Data([1]), pages: 0..<1, in: book, at: 0, photo: photo)
        let raw = Data([1, 2, 3])
        let revision = try await store.save(raw, for: page, expecting: 0)
        guard case .run(let job) = try await store.nextAnalysis(at: .now, settle: 0, queue: .learning("test")) else {
            Issue.record("Missing job")
            return
        }
        let version = OutlineVersion(indexer: PageIndexer(), parser: 3, handwriting: "lines-1/sensor")
        let reader = UnifiedReading { turn in
            #expect(turn.view?.jpeg == Data([255,216,255,1]))
            #expect(turn.prompt.contains("morning"))
            #expect(!turn.prompt.contains("hidden"))
            return """
                {"intent":"learn","cards":[
                 {"row":1,"focus":"morning","answer":"morning","question":"When?","refs":[1]},
                 {"row":1,"focus":"morning","answer":"afternoon","question":"When?","refs":[1]},
                 {"row":2,"focus":"morning","answer":"morning","question":"When?","refs":[2]}]}
                """
        }
        let delta = InkDelta(before: [], now: [InkStroke(id: UUID(), region: .whole, geometry: raw)])
        let image = UnifiedReading.AnnotatedPage(page: page, revision: revision, jpeg: Data([255,216,255,1]),
                                                 drawingHash: Data(SHA256.hash(data: raw)), delta: delta)
        let allowed = [page: UnifiedReading.Sheet(revision: revision, rows: [Fragment("morning", at: .whole)])]
        do {
            _ = try await reader.readEdits(job, store: store, version: version, page: image,
                                           authorized: [:], notes: [], scanned: photo)
            Issue.record("Missing consent accepted")
        } catch StudyError.outdated {}
        let result = try await reader.readEdits(job, store: store, version: version, page: image,
                                                authorized: allowed, notes: [], scanned: photo)
        #expect(result.rejected == ["quote-1","source-2"])
        let items = try await CanvasStore(databaseURL: url).studyOverview().suggestions
        #expect(items.map(\.answer) == ["morning"])
        _ = try await store.save(Data([4]), for: page, expecting: revision)
        do {
            _ = try await reader.readEdits(job, store: store, version: version, page: image,
                                           authorized: allowed, notes: [], scanned: photo)
            Issue.record("Stale ink accepted")
        } catch StudyError.outdated {}
    }
}

@Test(arguments: [UnifiedReading.AnswerPolicy.grounded, .preferVerbatim])
func freeAnswerKeepsLocalEvidenceRejectsBrokenReferencesAndDuplicates(policy: UnifiedReading.AnswerPolicy) async throws {
    try await withStudyStore { store,url in
        let book = try await store.createNotebook(title: "local", paper: .plain)
        let page = try await store.insertPDF(Data([1]), pages: 0..<1, in: book, at: 0, photo: false)
        let raw = Data([2, 3])
        let revision = try await store.save(raw, for:page, expecting:0)
        guard case .run(let job) = try await store.nextAnalysis(at:.now, settle:0, queue:.learning("test"))
        else { Issue.record("Missing job"); return }
        let region = PageRegion(x:0, y:0.2, width:0.3, height:0.1)!
        let delta = InkDelta(before:[], now:[InkStroke(id:UUID(),region:region,geometry:raw)])
        let image = UnifiedReading.AnnotatedPage(page:page, revision:revision, jpeg:Data([255,216,255]),
            drawingHash:Data(SHA256.hash(data:raw)), delta:delta)
        let lines = [Fragment("sable",at:.whole), Fragment("sund",at:region)]
        let reader = UnifiedReading { turn in
            #expect(turn.instructions.contains("逐字连续") == (policy == .preferVerbatim))
            return """
            {"intent":"translate","cards":[
             {"row":2,"focus":"sand","answer":"沙子","question":"Que signifie sable ?","refs":[1,2]},
             {"row":2,"focus":"sand","answer":"沙子","question":"Duplicate?","refs":[2]},
             {"row":1,"focus":"sable","answer":"x","question":"Broken?","refs":[1,3]},
             {"row":1,"focus":"sable","answer":"x","question":"Missing?","refs":[2]},
             {"row":1,"focus":"sable","answer":"","question":"Empty?","refs":[1]},
             {"row":0,"focus":"sable","answer":"x","question":"Bad row?","refs":[1]}]}
            """
        }
        let version = OutlineVersion(indexer:PageIndexer(), parser:3, handwriting:"lines-1/sensor")
        let result = try await reader.readEdits(job,store:store,version:version,page:image,
            authorized:[page:.init(revision:revision,rows:lines)],notes:[],scanned:true,policy:policy)
        #expect(result.rejected == ["duplicate-1","quote-2","quote-3","quote-4","source-5"])
        let saved = try await CanvasStore(databaseURL:url).studyOverview().suggestions
        #expect(saved.map(\.answer) == ["沙子"])
        #expect(saved.first?.evidence?.focus == lines[1])
        #expect(saved.first?.evidence?.printedSupport?.count == 2)
        #expect(saved.first?.evidence?.anchored(question:"Test?",answer:"沙子",rows:[1,2]) == nil)
    }
}
