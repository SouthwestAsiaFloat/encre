import EncreCore
import SwiftUI

@main
struct EncreApp: App {
    @Environment(\.scenePhase) private var phase
    @State private var library = makeLibrary()

    private static func makeLibrary() -> Library {
        let store = CanvasStore(databaseURL: databaseURL)
        let handwriting = Handwriting.makeIndexer()
        let notes = handwriting ?? Handwriting.visionStudyIndexer()
        #if DEBUG && targetEnvironment(simulator)
            let access = testID == nil ? LessonAccess() : LessonAccess.offlineForUITesting()
        #else
            let access = LessonAccess()
        #endif
        let learning = LearningEngine(
            parser: Textbook.layoutVersion, geometry: Handwriting.geometry, read: Textbook.layout,
            lesson: DeviceProposal.lesson, access: access, composite: Textbook.annotatedPage, propose: DeviceProposal.generate)
        let runtime = AgentRuntime(
            store: store, render: SnapshotRenderer.render, handwriting: notes, learning: learning,
            outline: PageIndexer(version: "reading-1", suggest: DeviceProposal.describe))
        return Library(store: store, runtime: runtime, access: access, handwritingRule: handwriting?.rule, canReadNotes: notes != nil)
    }

    #if DEBUG && targetEnvironment(simulator)
        static var testID: UUID? {
            ProcessInfo.processInfo.environment["ENCRE_TEST_DATABASE"].flatMap(UUID.init(uuidString:))
        }
    #endif

    static func preference(_ name: String) -> String {
        #if DEBUG && targetEnvironment(simulator)
            if let id = testID { return name + "." + id.uuidString }
        #endif
        return name
    }

    private static var databaseURL: URL {
        #if DEBUG && targetEnvironment(simulator)
            if let id = testID {
                return URL.temporaryDirectory.appending(path: "Tests/\(id.uuidString)/canvas.sqlite3")
            }
        #endif
        return URL.applicationSupportDirectory.appending(path: "Encre/canvas.sqlite3")
    }

    var body: some Scene {
        WindowGroup {
            CanvasScreen(library: library)
                .tint(Style.accent)
                .preferredColorScheme(.light)
                .task { await library.observe() }
                .onChange(of: phase, initial: true) { _, phase in
                    if phase == .background {
                        library.endSession()
                        library.documents.suspend()
                    }
                    if phase == .active { library.documents.resume(library: library) }
                    if phase == .active, let book = library.currentID,
                       library.pages.contains(where: { $0.pdfIndex != nil && $0.attachmentID == nil }) {
                        library.documents.load(book, importing: false, library: library)
                    }
                    if phase == .active, library.keychainIssue != nil {
                        Task { await library.restoreConnection() }
                    }
                    library.study.sceneChanged(phase)
                }
        }
    }
}
