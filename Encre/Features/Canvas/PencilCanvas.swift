import EncreCore
import PencilKit
import SwiftUI

enum CanvasTool: String, CaseIterable {
    case pen = "钢笔"
    case marker = "荧光笔"
    case eraser = "橡皮"
    case lasso = "套索"

    var icon: String {
        switch self {
        case .pen: "pencil.tip"
        case .marker: "highlighter"
        case .eraser: "eraser"
        case .lasso: "lasso"
        }
    }
}

struct Ink: Equatable {
    static let colors: [(String, UIColor)] = [
        ("墨黑", UIColor(red: 0.12, green: 0.16, blue: 0.21, alpha: 1)),
        ("蓝色", UIColor(red: 0.20, green: 0.36, blue: 0.79, alpha: 1)),
        ("红色", UIColor(red: 0.83, green: 0.28, blue: 0.25, alpha: 1)),
        ("松绿", UIColor(red: 0.05, green: 0.49, blue: 0.40, alpha: 1)),
        ("金黄", UIColor(red: 0.98, green: 0.72, blue: 0.15, alpha: 1)),
    ]
    var tool: CanvasTool = .pen
    var penColor = 0
    var markerColor = 4
    var weight = 1
    var colorIndex: Int { tool == .marker ? markerColor : penColor }
    mutating func selectColor(_ index: Int) {
        if tool == .marker {
            markerColor = index
        } else {
            penColor = index
            tool = .pen
        }
    }

    func makeTool() -> PKTool {
        let color = Self.colors[colorIndex].1
        switch tool {
        case .pen: return PKInkingTool(.pen, color: color, width: [2, 4, 7][weight])
        case .marker:
            return PKInkingTool(.marker, color: color.withAlphaComponent(0.46), width: [14, 26, 42][weight])
        case .eraser: return PKEraserTool(.bitmap)
        case .lasso: return PKLassoTool()
        }
    }
}

struct PencilCanvas: UIViewRepresentable {
    let page: CanvasPage
    let paper: Paper
    let ink: Ink
    let pencilOnly: Bool

    func makeCoordinator() -> Coordinator { Coordinator(page: page) }

    func makeUIView(context: Context) -> SheetView {
        let view = SheetView()
        if let image = page.background {
            let book = UIImageView(image: UIImage(cgImage: image))
            book.frame = Paper.bounds
            view.paper.insertSubview(book, at: 0)
        }
        view.restore = { [page, coordinator = context.coordinator] canvas in
            canvas.drawing = page.drawing
            canvas.delegate = coordinator
            canvas.undoManager?.removeAllActions()
            page.canvas = canvas
        }
        return view
    }

    func updateUIView(_ view: SheetView, context: Context) {
        view.paper.paper = paper
        view.showSource(page.highlight, request: page.locationRequest)
        let policy: PKCanvasViewDrawingPolicy = pencilOnly ? .pencilOnly : .anyInput
        if view.canvas.drawingPolicy != policy { view.canvas.drawingPolicy = policy }
        guard context.coordinator.ink != ink else { return }
        context.coordinator.ink = ink
        view.canvas.tool = ink.makeTool()
    }

    @MainActor
    final class Coordinator: NSObject, PKCanvasViewDelegate {
        let page: CanvasPage
        var ink: Ink?
        init(page: CanvasPage) { self.page = page }

        func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
            page.drawingChanged(canvasView.drawing)
            Task { @MainActor in self.page.refreshHistory() }
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            (scrollView.superview as? SheetView)?.positionPaper()
        }

        func scrollViewDidZoom(_ scrollView: UIScrollView) {
            (scrollView.superview as? SheetView)?.positionPaper()
        }
    }
}

final class InkCanvas: PKCanvasView {
    private let history = UndoManager()
    override var undoManager: UndoManager? { history }
}

final class SheetView: UIView {
    let canvas = InkCanvas()
    var restore: ((InkCanvas) -> Void)?
    let paper = PaperView(frame: Paper.bounds)
    private let background = UIView()
    private let highlight = UIView()
    private var source: PageRegion?
    private var lastRequest = 0
    private var lastSize = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = true
        overrideUserInterfaceStyle = .light
        background.clipsToBounds = true
        background.isUserInteractionEnabled = false
        background.addSubview(paper)
        highlight.isUserInteractionEnabled = false
        highlight.backgroundColor = UIColor.systemYellow.withAlphaComponent(0.19)
        highlight.layer.borderWidth = 4
        highlight.layer.borderColor = UIColor.systemOrange.cgColor
        highlight.layer.cornerRadius = 22
        highlight.isHidden = true
        highlight.isAccessibilityElement = true
        highlight.accessibilityLabel = "原文位置"
        highlight.accessibilityIdentifier = "ink.region"
        paper.addSubview(highlight)
        addSubview(background)
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.11
        layer.shadowRadius = 5
        layer.shadowOffset = CGSize(width: 0, height: 2)
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.contentSize = Paper.bounds.size
        canvas.showsHorizontalScrollIndicator = false
        canvas.showsVerticalScrollIndicator = false
        canvas.bounces = false
        addSubview(canvas)
    }

    required init?(coder: NSCoder) { nil }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 100, bounds.height > 100, lastSize != bounds.size else { return }
        lastSize = bounds.size
        let scale = (bounds.width - 32) / Paper.bounds.width
        let height = min(bounds.height - 24, Paper.bounds.height * scale)
        canvas.frame = CGRect(
            x: 16, y: (bounds.height - height) / 2, width: bounds.width - 32, height: height)
        background.frame = canvas.frame
        layer.shadowPath = UIBezierPath(rect: canvas.frame).cgPath
        canvas.minimumZoomScale = scale
        canvas.maximumZoomScale = max(scale * 4, 2)
        canvas.zoomScale = scale
        canvas.contentOffset = .zero
        // Give PencilKit its final viewport before installing the drawing. Loading it into a zero-sized
        // view can leave only the first tile visible until the user changes zoom.
        if let restore {
            self.restore = nil
            canvas.layoutIfNeeded()
            restore(canvas)
        }
        if source != nil { revealSource() }
        positionPaper()
    }

    func showSource(_ region: PageRegion?, request: Int) {
        guard region != source || request != lastRequest else { return }
        lastRequest = request
        source = region
        highlight.isHidden = region == nil
        guard let region else { return }
        let bounds = Paper.bounds
        highlight.frame = CGRect(
            x: bounds.width * region.x, y: bounds.height * region.y,
            width: bounds.width * region.width, height: bounds.height * region.height)
        if lastSize != .zero { revealSource() }
    }

    private func revealSource() {
        canvas.zoomScale = canvas.minimumZoomScale
        let y = highlight.frame.midY * canvas.zoomScale - canvas.bounds.height / 2
        let limit = max(0, canvas.contentSize.height - canvas.bounds.height)
        canvas.contentOffset = CGPoint(x: 0, y: min(max(0, y), limit))
        positionPaper()
    }

    func positionPaper() {
        let scale = canvas.zoomScale
        paper.transform = CGAffineTransform(scaleX: scale, y: scale)
        paper.center = CGPoint(
            x: Paper.bounds.midX * scale - canvas.contentOffset.x,
            y: Paper.bounds.midY * scale - canvas.contentOffset.y)
    }
}
