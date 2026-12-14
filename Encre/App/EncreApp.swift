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
        let access = LessonAccess()
        let learning = LearningEngine(
            parser: 2, geometry: Handwriting.geometry, read: Textbook.layout,
            lesson: DeviceProposal.lesson, access: access, propose: DeviceProposal.generate)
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
                    if phase == .background { library.access.stop() }
                    library.study.sceneChanged(phase)
                }
        }
    }
}
