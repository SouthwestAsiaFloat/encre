import EncreCore
import PencilKit
import SwiftUI

/// One writer and one undo history per open page. Its identifier never changes.
@MainActor @Observable
final class CanvasPage: Identifiable {
    enum Status: Equatable {
        case blank, saving, saved
        case failed(String)
    }

    let id: Int64
    let isSample: Bool
    let background: CGImage?
    var highlight: PageRegion? {
        didSet { if highlight != nil { locationRequest += 1 } }
    }
    private(set) var locationRequest = 0
    private let didSave: () -> Void
    private(set) var status: Status
    private(set) var canUndo = false
    private(set) var canRedo = false
    @ObservationIgnored weak var canvas: PKCanvasView?
    @ObservationIgnored private(set) var drawing: PKDrawing
    @ObservationIgnored private var revision: Int64
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var writer: Task<Void, Never>?
    @ObservationIgnored private var backgroundTask = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private var active = true
    private let store: CanvasStore

    init(
        page: Page, stored: StoredDrawing, store: CanvasStore, background: CGImage?,
        didSave: @escaping () -> Void
    ) throws {
        id = page.id
        self.background = background
        isSample = page.isSample
        self.didSave = didSave
        self.store = store
        revision = stored.revision
        drawing = try stored.data.map { try PKDrawing(data: $0) } ?? PKDrawing()
        status = stored.data == nil ? .blank : .saved
    }

    func refreshHistory() {
        canUndo = canvas?.undoManager?.canUndo == true
        canRedo = canvas?.undoManager?.canRedo == true
    }

    func undo() {
        canvas?.undoManager?.undo()
        refreshHistory()
    }
    func redo() {
        canvas?.undoManager?.redo()
        refreshHistory()
    }

    func zoom(to multiple: CGFloat) {
        guard let canvas else { return }
        let scale = canvas.minimumZoomScale * multiple
        let ratio = scale / canvas.zoomScale
        let offset = CGPoint(
            x: canvas.bounds.midX * ratio - canvas.bounds.width / 2,
            y: canvas.bounds.midY * ratio - canvas.bounds.height / 2)
        canvas.zoomScale = scale
        canvas.contentOffset = CGPoint(
            x: max(0, min(offset.x, canvas.contentSize.width - canvas.bounds.width)),
            y: max(0, min(offset.y, canvas.contentSize.height - canvas.bounds.height))
        )
    }

    func drawingChanged(_ updated: PKDrawing) {
        guard updated != drawing else { return }
        highlight = nil
        drawing = updated
        dirty = true
        saveIfNeeded()
    }

    func sceneActivityChanged(isActive: Bool) {
        active = isActive
        if !active, let canvas { drawingChanged(canvas.drawing) }
        saveIfNeeded()
    }

    func flush() async -> Bool {
        if let canvas { drawingChanged(canvas.drawing) }
        saveIfNeeded()
        while let writer { await writer.value }
        return !dirty
    }

    func saveIfNeeded() {
        guard dirty || writer != nil else { return }
        if !active, backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Save canvas") {
                [weak self] in
                self?.endBackgroundTask()
            }
        }
        guard writer == nil else { return }
        status = .saving
        writer = Task { await writeChanges() }
    }

    private func writeChanges() async {
        defer {
            writer = nil
            endBackgroundTask()
        }
        while dirty {
            dirty = false
            let snapshot = drawing
            let data = await Task.detached(priority: .userInitiated) { snapshot.dataRepresentation() }.value
            do {
                revision = try await store.save(data, for: id, expecting: revision)
                didSave()
            } catch {
                dirty = true
                status = .failed(error.localizedDescription)
                return
            }
        }
        status = .saved
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
