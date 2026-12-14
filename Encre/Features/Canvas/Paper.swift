import EncreCore
import UIKit

extension Paper {
    var name: String {
        switch self {
        case .plain: "空白"
        case .dots: "点阵"
        case .ruled: "横线"
        case .grid: "方格"
        }
    }

    var symbol: String {
        switch self {
        case .plain: "square"
        case .dots: "circle.grid.3x3.fill"
        case .ruled: "line.3.horizontal"
        case .grid: "square.grid.3x3"
        }
    }

    // Match the original prototype's coordinate system, including on smaller windows.
    static let bounds = CGRect(x: 0, y: 0, width: 1400, height: 1800)

    func draw(in context: CGContext) {
        let bounds = Self.bounds
        context.setFillColor(UIColor.white.cgColor)
        context.fill(bounds)
        guard self != .plain else { return }
        context.setStrokeColor(UIColor(red: 0.82, green: 0.86, blue: 0.89, alpha: 1).cgColor)
        context.setFillColor(UIColor(red: 0.78, green: 0.81, blue: 0.83, alpha: 1).cgColor)
        context.setLineWidth(1.2)
        let step: CGFloat = self == .ruled ? 60 : 40
        for y in stride(from: step, to: bounds.height, by: step) {
            if self == .dots {
                for x in stride(from: step, to: bounds.width, by: step) {
                    context.fillEllipse(in: CGRect(x: x - 1.6, y: y - 1.6, width: 3.2, height: 3.2))
                }
            } else {
                context.move(to: CGPoint(x: 0, y: y))
                context.addLine(to: CGPoint(x: bounds.width, y: y))
            }
        }
        if self == .grid {
            for x in stride(from: step, to: bounds.width, by: step) {
                context.move(to: CGPoint(x: x, y: 0))
                context.addLine(to: CGPoint(x: x, y: bounds.height))
            }
        }
        context.strokePath()
    }
}

final class PaperView: UIView {
    var paper: Paper = .plain {
        didSet { if paper != oldValue { setNeedsDisplay() } }
    }

    override func draw(_ rect: CGRect) {
        if let context = UIGraphicsGetCurrentContext() { paper.draw(in: context) }
    }
}
