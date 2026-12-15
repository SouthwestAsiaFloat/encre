import EncreCore
import PencilKit
import SwiftUI

struct PencilCanvas: UIViewRepresentable {
    let library: Library
    @Binding var ink: Ink
    let pencilOnly: Bool
    let reading: Bool

    func makeUIView(context: Context) -> NotebookScroll {
        NotebookScroll(library: library)
    }

    func updateUIView(_ view: NotebookScroll, context: Context) {
        view.finishedErasing = {
            if ink.tool == .eraser && ink.autoReturn { ink.tool = ink.previous }
        }
        view.configure(
            pages: library.pages, navigation: library.navigation, selected: library.page,
            ink: ink, pencilOnly: pencilOnly, reading: reading)
    }
}

/// The scroll view owns only the viewport. Each sheet keeps separate drawing coordinates and undo history.
@MainActor
final class NotebookScroll: UIScrollView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    private let library: Library
    private var items = [Page]()
    private var sheets = [Int64: SheetView]()
    private var pending = [Int64: Task<Void, Never>]()
    private var navigation = -1
    private var lastSize = CGSize.zero
    private var laidOut: ClosedRange<Int>?
    private var target: Int64?
    private var tool = Ink()
    private var reading = false
    private var pencilOnly = false
    private var scale: CGFloat = 1
    private var drawing = false
    private var layingOut = false
    private var request = 0
    private var highlighted: Int64?
    private let gap: CGFloat = 20
    private var width: CGFloat { (bounds.width - 32) * scale }
    private var height: CGFloat { width * Paper.bounds.height / Paper.bounds.width }
    private var stride: CGFloat { height + gap }
    private var top: CGFloat { items.count == 1 ? max(12, (bounds.height - height) / 2) : 12 }
    var finishedErasing: (() -> Void)?

    init(library: Library) {
        self.library = library
        super.init(frame: .zero)
        delegate = self
        contentInsetAdjustmentBehavior = .never
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        delaysContentTouches = false
        panGestureRecognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinch(_:)))
        pinch.delegate = self
        addGestureRecognizer(pinch)
    }

    required init?(coder: NSCoder) { nil }

    func configure(
        pages: [Page], navigation: Int, selected: CanvasPage?, ink: Ink,
        pencilOnly: Bool, reading: Bool
    ) {
        laidOut = nil
        items = pages
        tool = ink
        self.pencilOnly = pencilOnly
        self.reading = reading
        panGestureRecognizer.minimumNumberOfTouches = pencilOnly || reading ? 1 : 2
        if navigation != self.navigation {
            self.navigation = navigation
            target = selected?.id
        }
        if let selected, selected.highlight != nil,
            highlighted != selected.id || request != selected.locationRequest
        {
            target = selected.id
            highlighted = selected.id
            request = selected.locationRequest
            scale = 1
        } else if selected?.highlight == nil {
            highlighted = nil
        }
        if let selected, sheets[selected.id]?.page !== selected, bounds.width > 100 {
            mount(selected)
        }
        setNeedsLayout()
    }

    private func mount(_ page: CanvasPage) {
        if sheets[page.id]?.page === page { return }
        sheets.removeValue(forKey: page.id)?.removeFromSuperview()
        laidOut = nil
        let sheet = SheetView(page: page)
        sheet.onStart = { [weak self, weak page] in
            guard let self, let page else { return }
            self.drawing = true
            self.library.didScroll(to: page)
        }
        sheet.onEnd = { [weak self] erased in
            self?.drawing = false
            if erased { self?.finishedErasing?() }
        }
        addSubview(sheet)
        sheets[page.id] = sheet
        page.viewport = self
    }

    private func frame(at index: Int) -> CGRect {
        CGRect(
            x: max(16, (bounds.width - width) / 2), y: top + CGFloat(index) * stride, width: width, height: height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !items.isEmpty, bounds.width > 100, bounds.height > 100, !layingOut else { return }
        layingOut = true
        defer { layingOut = false }
        let previous = lastSize
        let oldOffset = contentOffset
        lastSize = bounds.size
        let nextSize = CGSize(
            width: max(bounds.width, width + 32),
            height: top + stride * CGFloat(items.count) - gap + bounds.height * 0.38)
        if contentSize != nextSize { contentSize = nextSize }
        if let target, let i = items.firstIndex(where: { $0.id == target }) {
            self.target = nil
            let rect = frame(at: i)
            var y = rect.minY - 12
            if let source = library.page?.highlight {
                y = max(
                    y,
                    min(
                        rect.maxY - bounds.height + 12,
                        rect.minY + source.y * height + source.height * height / 2 - bounds.height / 2))
            }
            setPosition(x: rect.midX - bounds.width / 2, y: y)
        } else if previous != .zero, previous != bounds.size {
            let oldWidth = (previous.width - 32) * scale
            let oldHeight = oldWidth * Paper.bounds.height / Paper.bounds.width
            let oldTop = items.count == 1 ? max(12, (previous.height - oldHeight) / 2) : 12
            let fraction = (oldOffset.y - oldTop + 12) / (oldHeight + gap)
            setPosition(
                x: (oldOffset.x + previous.width / 2) * bounds.width / previous.width - bounds.width / 2,
                y: top - 12 + fraction * stride)
        }
        let first = max(0, Int((bounds.minY - top) / stride) - 1)
        let last = min(items.count - 1, Int((bounds.maxY - top) / stride) + 1)
        // During inertial scrolling most frames only translate already configured sheets.
        guard first <= last, previous != bounds.size || laidOut != first...last else { return }
        laidOut = first...last
        var keep = Set(items[first...last].map(\.id))
        if let active = library.page { keep.insert(active.id) }
        for id in sheets.keys where !keep.contains(id) {
            sheets.removeValue(forKey: id)?.removeFromSuperview()
        }
        for id in pending.keys where !keep.contains(id) { pending.removeValue(forKey: id)?.cancel() }
        library.trimPages(keeping: keep)
        for i in first...last {
            let item = items[i]
            if let selected = library.page, selected.id == item.id { mount(selected) }
            if let sheet = sheets[item.id] {
                sheet.frame = frame(at: i)
                sheet.configure(style: item.style, tool: tool, pencilOnly: pencilOnly, reading: reading)
            } else if pending[item.id] == nil, let book = library.currentID {
                pending[item.id] = Task { [weak self, library] in
                    do {
                        // Don't decode whole pages that have already passed during a fling.
                        if self?.isDecelerating == true { try await Task.sleep(for: .milliseconds(65)) }
                        let value = try await library.load(item, in: book)
                        guard let self, !Task.isCancelled, library.currentID == book else { return }
                        self.pending[item.id] = nil
                        self.mount(value)
                        self.setNeedsLayout()
                    } catch {
                        guard !Task.isCancelled else { return }
                        self?.pending[item.id] = nil
                        library.issue = error.localizedDescription
                    }
                }
            }
        }
    }

    private func setPosition(x: CGFloat, y: CGFloat) {
        contentOffset = CGPoint(
            x: min(max(0, x), max(0, contentSize.width - bounds.width)),
            y: min(max(0, y), max(0, contentSize.height - bounds.height)))
    }

    func zoom(to value: CGFloat, at point: CGPoint? = nil) {
        guard !drawing, !items.isEmpty else { return }
        let anchor = point ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let u = (anchor.x - frame(at: 0).minX) / width
        let index = max(0, min(items.count - 1, Int((anchor.y - top) / stride)))
        let v = (anchor.y - frame(at: index).minY) / height
        let dx = anchor.x - bounds.minX
        let dy = anchor.y - bounds.minY
        laidOut = nil
        scale = min(4, max(0.35, value))
        setNeedsLayout()
        layoutIfNeeded()
        setPosition(x: frame(at: 0).minX + u * width - dx, y: frame(at: index).minY + v * height - dy)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        otherGestureRecognizer === panGestureRecognizer
    }

    @objc private func pinch(_ gesture: UIPinchGestureRecognizer) {
        guard gesture.state == .changed else { return }
        zoom(to: scale * gesture.scale, at: gesture.location(in: self))
        gesture.scale = 1
    }

    func fitPage() {
        zoom(to: (bounds.height - 24) * Paper.bounds.width / (Paper.bounds.height * (bounds.width - 32)))
        target = library.page?.id
        setNeedsLayout()
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !layingOut, !drawing, isDragging || isDecelerating else { return }
        let index = Int((bounds.midY - top) / stride)
        if items.indices.contains(index), let sheet = sheets[items[index].id] {
            library.didScroll(to: sheet.page)
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settle() }
    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settle() }
    }
    private func settle() {
        let index = Int((bounds.midY - top) / stride)
        guard items.indices.contains(index) else { return }
        if let sheet = sheets[items[index].id] {
            library.didScroll(to: sheet.page)
        } else if let book = library.currentID {
            library.open(book, pageID: items[index].id)
        }
    }
}

final class InkCanvas: PKCanvasView {
    private let history = UndoManager()
    override var undoManager: UndoManager? { history }
}

final class SheetView: UIView, PKCanvasViewDelegate {
    let page: CanvasPage
    let canvas = InkCanvas()
    private let paper = PaperView(frame: Paper.bounds)
    private let highlight = UIView()
    private var tool: Ink?
    private var size = CGSize.zero
    var onStart: (() -> Void)?
    var onEnd: ((Bool) -> Void)?

    init(page: CanvasPage) {
        self.page = page
        super.init(frame: .zero)
        overrideUserInterfaceStyle = .light
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.12
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 2)
        paper.isUserInteractionEnabled = false
        if let image = page.background {
            let book = UIImageView(image: UIImage(cgImage: image))
            book.frame = Paper.bounds
            paper.addSubview(book)
        }
        highlight.backgroundColor = UIColor.systemYellow.withAlphaComponent(0.19)
        highlight.layer.borderWidth = 4
        highlight.layer.borderColor = UIColor.systemOrange.cgColor
        highlight.layer.cornerRadius = 22
        highlight.isAccessibilityElement = true
        highlight.accessibilityLabel = "原文位置"
        highlight.accessibilityIdentifier = "ink.region"
        paper.addSubview(highlight)
        addSubview(paper)
        canvas.backgroundColor = .clear
        canvas.isOpaque = false
        canvas.contentInsetAdjustmentBehavior = .never
        canvas.contentSize = Paper.bounds.size
        canvas.bounces = false
        canvas.panGestureRecognizer.isEnabled = false
        canvas.pinchGestureRecognizer?.isEnabled = false
        addSubview(canvas)
    }

    required init?(coder: NSCoder) { nil }

    func configure(style: PaperStyle, tool: Ink, pencilOnly: Bool, reading: Bool) {
        paper.style = style
        highlight.isHidden = page.highlight == nil
        if let region = page.highlight {
            let rect = Paper.bounds
            highlight.frame = CGRect(
                x: rect.width * region.x, y: rect.height * region.y,
                width: rect.width * region.width, height: rect.height * region.height)
        }
        canvas.isUserInteractionEnabled = !reading
        let policy: PKCanvasViewDrawingPolicy = pencilOnly ? .pencilOnly : .anyInput
        if canvas.drawingPolicy != policy { canvas.drawingPolicy = policy }
        if self.tool != tool {
            self.tool = tool
            canvas.tool = tool.makeTool()
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.width > 0, bounds.size != size else { return }
        size = bounds.size
        let scale = bounds.width / Paper.bounds.width
        layer.shadowPath = UIBezierPath(rect: bounds).cgPath
        paper.transform = CGAffineTransform(scaleX: scale, y: scale)
        paper.center = CGPoint(x: bounds.midX, y: bounds.midY)
        canvas.frame = bounds
        canvas.minimumZoomScale = min(canvas.minimumZoomScale, scale)
        canvas.maximumZoomScale = max(canvas.maximumZoomScale, scale)
        canvas.zoomScale = scale
        canvas.contentOffset = .zero
        if page.canvas !== canvas {
            canvas.layoutIfNeeded()
            canvas.drawing = page.drawing
            canvas.delegate = self
            canvas.undoManager?.removeAllActions()
            page.canvas = canvas
            Task { @MainActor in page.refreshHistory() }
        }
    }

    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        page.drawingChanged(canvasView.drawing)
        Task { @MainActor in page.refreshHistory() }
    }

    func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) { onStart?() }
    func canvasViewDidEndUsingTool(_ canvasView: PKCanvasView) {
        onEnd?(tool?.tool == .eraser)
    }
}
