import EncreCore
import UIKit

extension Paper {
    var name: String {
        switch self {
        case .plain: "空白"
        case .dots: "点阵"
        case .ruled: "横线"
        case .grid: "方格"
        case .cornell: "康奈尔"
        case .handwriting: "四线格"
        }
    }

    var symbol: String {
        switch self {
        case .plain: "square"
        case .dots: "circle.grid.3x3.fill"
        case .ruled: "line.3.horizontal"
        case .grid: "square.grid.3x3"
        case .cornell: "rectangle.split.2x1"
        case .handwriting: "text.line.first.and.arrowtriangle.forward"
        }
    }

    // Match the original prototype's coordinate system, including on smaller windows.
    static let bounds = CGRect(x: 0, y: 0, width: 1400, height: 1800)

}

extension UIColor {
    convenience init(rgb: UInt32) {
        self.init(
            red: CGFloat((rgb >> 16) & 255) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
            blue: CGFloat(rgb & 255) / 255, alpha: 1)
    }

    var rgb: UInt32 {
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: &a)
        func byte(_ component: CGFloat) -> UInt32 { UInt32((min(1, max(0, component)) * 255).rounded()) }
        return byte(r) << 16 | byte(g) << 8 | byte(b)
    }
}

extension PaperStyle {
    func draw(in context: CGContext) {
        let bounds = Paper.bounds
        context.saveGState()
        defer { context.restoreGState() }
        context.setFillColor(UIColor(rgb: rgb).cgColor)
        context.fill(bounds)
        guard paper != .plain else { return }
        let gray =
            (CGFloat((rgb >> 16) & 255) * 0.3 + CGFloat((rgb >> 8) & 255) * 0.59 + CGFloat(rgb & 255) * 0.11)
        let rule =
            gray > 140
            ? UIColor(red: 0.4, green: 0.55, blue: 0.7, alpha: 0.33) : UIColor.white.withAlphaComponent(0.4)
        context.setStrokeColor(rule.cgColor)
        context.setFillColor(rule.cgColor)
        context.setLineWidth(1.2)
        let factor: CGFloat = spacing == .standard ? 1 : (spacing == .tight ? 0.75 : 1.3)
        let step: CGFloat = (paper == .grid || paper == .dots ? 40 : 60) * factor
        func line(_ x: CGFloat, _ y: CGFloat, _ right: CGFloat, _ bottom: CGFloat) {
            context.move(to: CGPoint(x: x, y: y))
            context.addLine(to: CGPoint(x: right, y: bottom))
        }
        for y in stride(from: step, to: bounds.height, by: paper == .handwriting ? 2 * step : step) {
            switch paper {
            case .dots:
                for x in stride(from: step, to: bounds.width, by: step) {
                    context.fillEllipse(in: CGRect(x: x - 1.8, y: y - 1.8, width: 3.6, height: 3.6))
                }
            case .handwriting:
                for i in 0...3 {
                    let position = y + CGFloat(i) * step / 3
                    line(0, position, bounds.width, position)
                }
            default: line(0, y, bounds.width, y)
            }
        }
        if paper == .grid {
            for x in stride(from: step, to: bounds.width, by: step) { line(x, 0, x, bounds.height) }
        }
        context.strokePath()
        if paper == .cornell {
            context.setLineWidth(2.4)
            context.setStrokeColor(UIColor.systemRed.withAlphaComponent(0.38).cgColor)
            line(380, 0, 380, 1440)
            line(0, 1440, bounds.width, 1440)
            context.strokePath()
        }
    }
}

final class PaperView: UIView {
    var style = PaperStyle(.plain) {
        didSet { if style != oldValue { setNeedsDisplay() } }
    }

    override func draw(_ rect: CGRect) {
        if let context = UIGraphicsGetCurrentContext() { style.draw(in: context) }
    }
}
