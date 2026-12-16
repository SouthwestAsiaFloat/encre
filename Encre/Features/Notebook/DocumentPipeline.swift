import EncreCore
import Foundation

/// Runs after the original commits. Import, navigation and ink saves do not await a model.
/// A previously saved key or a handwriting grant cannot authorize a PDF.
@MainActor @Observable
final class DocumentPipeline {
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var token = UUID()
    private struct Import {
        let book: Int64
        let grant: UUID?
        let pictures: Bool
    }
    @ObservationIgnored private var current: Import?
    @ObservationIgnored private var pending: [Import] = []
    @ObservationIgnored private var suspended = false
    private let preference = EncreApp.preference("pdf-import-consent")
    private let visualPreference = EncreApp.preference("pdf-import-images")
    private(set) var authorization: UUID?
    private(set) var allowsPictures = false

    init() {
        authorization = UserDefaults.standard.string(forKey: preference).flatMap(UUID.init(uuidString:))
        allowsPictures = authorization != nil && UserDefaults.standard.bool(forKey: visualPreference)
    }

    func decide(_ connection: UUID?, pictures: Bool, store: CanvasStore) async throws {
        stop()
        authorization = nil
        allowsPictures = false
        UserDefaults.standard.removeObject(forKey: preference)
        UserDefaults.standard.removeObject(forKey: visualPreference)
        try await store.revokeDocumentGrants()
        authorization = connection
        allowsPictures = pictures && connection != nil
        UserDefaults.standard.set(connection?.uuidString, forKey: preference)
        UserDefaults.standard.set(allowsPictures, forKey: visualPreference)
    }

    func stop() {
        pending.removeAll()
        cancelCurrent()
    }

    private func cancelCurrent() {
        token = UUID()
        task?.cancel()
        task = nil
        current = nil
    }

    func suspend() {
        suspended = true
        if let current { pending.insert(current, at: 0) }
        cancelCurrent()
    }

    func resume(library: Library) {
        suspended = false
        next(library)
    }

    func cancel(_ book: Int64, library: Library) {
        pending.removeAll { $0.book == book }
        if current?.book == book { cancelCurrent() }
        next(library)
    }

    private func authorized(_ connection: ModelConnection?) -> UUID? {
        connection?.service == .deepseek && connection?.id == authorization ? authorization : nil
    }

    /// A switch of the visible notebook is not a change in scope. Queue IDs only,
    /// hold at most one PDF during extraction, and never read through the visible canvas.
    func load(_ book: Int64, importing: Bool, library: Library) {
        guard current?.book != book, !pending.contains(where: { $0.book == book }) else { return }
        let grant = importing ? authorized(library.connection) : nil
        pending.append(Import(book: book, grant: grant, pictures: grant != nil && allowsPictures))
        next(library)
    }

    private func next(_ library: Library) {
        guard !suspended, task == nil, !pending.isEmpty else { return }
        let request = pending.removeFirst()
        let book = request.book
        current = request
        let epoch = UUID()
        token = epoch
        let connection = library.connection
        let allowed = authorized(connection)
        let images = allowsPictures
        task = Task(priority: .utility) { [weak self, weak library] in
            guard let self, let library else { return }
            defer {
                if token == epoch {
                    current = nil
                    task = nil
                    next(library)
                }
            }
            do {
                try Task.checkCancellation()
                let store = library.store
                let imported = request.grant == allowed ? allowed : nil
                let deviceAvailable = DeviceProposal.available
                guard let job = try await store.pendingDocument(in: book, importedWith: imported,
                          pictures: imported != nil && request.pictures && images, deviceAvailable: deviceAvailable),
                      let id = job.ticket.pages.first else { return }
                let bytes = try await store.pdfOriginal(page: id)
                try Task.checkCancellation()
                let marks = try await DocumentReader.navigation(bytes, count: job.ticket.pages.count)
                var grant = job.authorization == allowed ? allowed : nil
                #if DEBUG && targetEnvironment(simulator)
                    if EncreApp.testID != nil { grant = nil }
                #endif
                let canRead = grant != nil || deviceAvailable
                let prepared = canRead ? try? await DocumentReader.prepareForAgent(bytes,
                    pictures: grant != nil && job.pictures && images) : nil
                try Task.checkCancellation()
                guard token == epoch, library.connection == connection else { return }
                var key: String?
                if prepared != nil, let grant, let connection, grant == connection.id {
                    key = try await library.keychain.key(for: connection)
                }
                // Interrupted on-device work may resume. Only reserve a paid attempt
                // before reading, so suspension cannot cause a second charge.
                let local: DocumentIndex?
                if key == nil, let prepared {
                    local = try? await prepared.read(key: nil)
                } else {
                    local = nil
                }
                try Task.checkCancellation()
                guard token == epoch, library.connection == connection,
                      grant == nil || authorization == grant,
                      try await store.beginDocument(job, marks: marks, connection: key == nil ? nil : grant,
                                                    waitingForDevice: !canRead),
                      let prepared else { return }
                try Task.checkCancellation()
                let result: DocumentIndex
                if let key {
                    result = try await prepared.read(key: key)
                } else if let local {
                    result = local
                } else {
                    return
                }
                try Task.checkCancellation()
                guard token == epoch, library.connection == connection else { return }
                try await store.saveDocument(result, for: job.ticket)
                library.study.wake()
            } catch {
                // A failed or uncertain paid read leaves the original and its native
                // references intact. A started request is never automatically recharged.
            }
        }
    }
}

extension DocumentReader.Material {
    func read(key: String?) async throws -> DocumentIndex {
        switch self {
        case .pictures(let request):
            guard let key else { throw DocumentPlan.Failure.noEvidence }
            return try await request.send(apiKey: key)
        case .text(let request):
            if let key { return try await request.send(apiKey: key) }
            return try await request.interpretOnDevice(using: DeviceProposal.document)
        }
    }
}
