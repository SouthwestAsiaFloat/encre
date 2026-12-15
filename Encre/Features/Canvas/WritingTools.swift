import PencilKit
import SwiftUI

enum CanvasTool: String, Codable, CaseIterable {
    case ball = "圆珠笔"
    case pen = "钢笔"
    case marker = "荧光笔"
    case eraser = "橡皮"

    var kind: PKInkingTool.InkType {
        switch self {
        case .ball: .monoline
        case .pen: .fountainPen
        case .marker: .marker
        case .eraser: .pen
        }
    }

    var range: ClosedRange<CGFloat> {
        self == .eraser ? PKEraserTool.EraserType.fixedWidthBitmap.validWidthRange : kind.validWidthRange
    }
}

struct Ink: Equatable, Codable {
    struct Profile: Equatable, Codable {
        var color: UInt32
        var widths: [CGFloat]
        var selected = 1
    }

    static let palette: [UInt32] = [0x1f2936, 0x335cc9, 0xd44740, 0x0d7d66, 0xfab826]
    static let names = ["墨黑", "蓝色", "红色", "松绿", "金黄"]
    var tool: CanvasTool = .ball
    var previous: CanvasTool = .ball
    var profiles: [CanvasTool: Profile] = [
        .ball: Profile(color: palette[0], widths: [2, 4, 7]),
        .pen: Profile(color: palette[0], widths: [2, 4, 7]),
        .marker: Profile(color: palette[4], widths: [14, 26, 42]),
        .eraser: Profile(color: 0xe5989e, widths: [16, 32, 60]),
    ]
    var favorites = palette
    var recent: [UInt32] = []
    var opacity = 0.46
    var wholeStroke = false
    var autoReturn = true
    var profile: Profile {
        get { profiles[tool]! }
        set { profiles[tool] = newValue }
    }
    var width: CGFloat {
        get { min(tool.range.upperBound, max(tool.range.lowerBound, profile.widths[profile.selected])) }
        set { profile.widths[profile.selected] = newValue }
    }

    @MainActor static var storageKey: String {
        #if DEBUG && targetEnvironment(simulator)
            if let id = EncreApp.testID { return "writing.ink.\(id.uuidString)" }
        #endif
        return "writing.ink"
    }

    @MainActor static func restore() -> Ink {
        guard let data = UserDefaults.standard.data(forKey: storageKey),
            let ink = try? JSONDecoder().decode(Ink.self, from: data),
            ink.profiles.count == CanvasTool.allCases.count,
            ink.profiles.values.allSatisfy({ $0.widths.count == 3 && $0.widths.indices.contains($0.selected) }),
            ink.previous != .eraser
        else { return Ink() }
        return ink
    }

    mutating func choose(_ color: UInt32) {
        if tool == .eraser { tool = previous }
        profile.color = color
        recent.removeAll { $0 == color }
        recent = Array(([color] + recent).prefix(6))
    }

    func makeTool() -> PKTool {
        if tool == .eraser {
            return wholeStroke ? PKEraserTool(.vector) : PKEraserTool(.fixedWidthBitmap, width: width)
        }
        let color = UIColor(rgb: profile.color).withAlphaComponent(tool == .marker ? opacity : 1)
        return PKInkingTool(tool.kind, color: color, width: width)
    }
}

struct WritingTools: View {
    let page: CanvasPage
    @Binding var ink: Ink
    @State private var editing = false
    @State private var coloring = false

    var body: some View {
        ViewThatFits(in: .horizontal) {
            controls.fixedSize()
            ScrollView(.horizontal, showsIndicators: false) { controls }
        }
        .padding(.horizontal, 6).frame(maxWidth: .infinity).frame(height: 56)
        .buttonStyle(.plain)
    }

    private var controls: some View {
        HStack(spacing: 2) {
            Button {
                page.undo()
            } label: {
                icon("arrow.uturn.backward")
            }
            .disabled(!page.canUndo).accessibilityLabel("撤销").accessibilityIdentifier("undo")
            Button {
                page.redo()
            } label: {
                icon("arrow.uturn.forward")
            }
            .disabled(!page.canRedo).accessibilityLabel("重做").accessibilityIdentifier("redo")
            separator
            HStack(spacing: 1) {
                ForEach(CanvasTool.allCases, id: \.self) { tool in
                    let active = ink.tool == tool
                    Button {
                        if active {
                            editing = true
                        } else {
                            if tool == .eraser { ink.previous = ink.tool }
                            ink.tool = tool
                        }
                    } label: {
                        ToolTip(tool: tool, rgb: ink.profiles[tool]!.color)
                            .offset(y: active ? 2 : 7)
                            .frame(width: 46, height: 46)
                            .background(active ? Style.tint : .clear)
                            .clipShape(.rect(cornerRadius: 11))
                            .overlay(alignment: .bottom) {
                                if active { Capsule().fill(Style.accent).frame(width: 26, height: 3) }
                            }
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel(tool.rawValue)
                    .accessibilityAddTraits(active ? .isSelected : [])
                }
            }
            .popover(isPresented: $editing) { settings }
            separator
            ForEach(quickColors, id: \.self) { color in
                let selected = ink.tool != .eraser && ink.profile.color == color
                Button {
                    if selected { coloring = true } else { ink.choose(color) }
                } label: {
                    chip(color, selected)
                }
                .accessibilityLabel(
                    Ink.palette.firstIndex(of: color).map { Ink.names[$0] } ?? String(format: "#%06X", color)
                )
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Button {
                if ink.tool == .eraser { ink.tool = ink.previous }
                coloring = true
            } label: {
                icon("plus.circle").foregroundStyle(.secondary)
            }
            .accessibilityLabel("更多颜色").accessibilityIdentifier("ink.colors")
            .popover(isPresented: $coloring) {
                InkColors(ink: $ink, initial: ink.profile.color)
            }
            separator
            ForEach(0..<3, id: \.self) { index in
                let selected = ink.profile.selected == index
                Button {
                    if selected { editing = true } else { ink.profile.selected = index }
                } label: {
                    Capsule().fill(selected ? Style.accent : Style.ink)
                        .frame(
                            width: 22,
                            height: min(
                                10,
                                max(
                                    1,
                                    ink.profile.widths[index]
                                        / (ink.tool == .marker || ink.tool == .eraser ? 5 : 1.25)))
                        )
                        .frame(width: 38, height: 36)
                        .background(selected ? Style.tint : .clear, in: .rect(cornerRadius: 10))
                        .frame(height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(["细", "中", "粗"][index])
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(ink.tool == .eraser && ink.wholeStroke)
            }
        }
    }

    private var quickColors: [UInt32] {
        var result = ink.favorites
        for c in ink.recent + Ink.palette where result.count < 5 && !result.contains(c) { result.append(c) }
        if ink.tool != .eraser, !result.contains(ink.profile.color) { result[4] = ink.profile.color }
        return result
    }

    private var settings: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(ink.tool.rawValue).font(.headline)
                Spacer()
                Button("完成") { editing = false }.foregroundStyle(Style.accent)
            }
            if ink.tool == .eraser {
                Picker("橡皮类型", selection: $ink.wholeStroke) {
                    Text("局部擦除").tag(false)
                    Text("整笔擦除").tag(true)
                }.pickerStyle(.segmented)
                Toggle("擦完自动切回原笔", isOn: $ink.autoReturn)
            } else {
                Capsule().fill(Color(uiColor: UIColor(rgb: ink.profile.color)))
                    .opacity(ink.tool == .marker ? ink.opacity : 1)
                    .frame(height: min(50, ink.width)).frame(height: 50)
            }
            if ink.tool != .eraser || !ink.wholeStroke {
                HStack {
                    Text("当前粗细")
                    Spacer()
                    Text(String(format: "%.1f pt", ink.width)).monospacedDigit()
                }
                Slider(value: $ink.width, in: ink.tool.range)
            }
            if ink.tool == .marker {
                Text("不透明度　\(Int(ink.opacity*100))%")
                Slider(value: $ink.opacity, in: 0.05...1)
            }
        }.padding(20).frame(width: 304)
    }

    private func icon(_ name: String) -> some View {
        Image(systemName: name).font(.system(size: 20, weight: .medium))
            .frame(width: 42, height: 44).contentShape(Rectangle())
    }

    private var separator: some View { Divider().frame(height: 22).padding(.horizontal, 7) }
}

private struct ToolTip: View {
    let tool: CanvasTool
    let rgb: UInt32
    var body: some View {
        let color = Color(uiColor: UIColor(rgb: rgb))
        let metal = LinearGradient(colors: [.gray, .white, .gray], startPoint: .leading, endPoint: .trailing)
        VStack(spacing: 0) {
            switch tool {
            case .ball:
                Capsule().fill(color).frame(width: 4, height: 7)
                Trapezoid().fill(metal).frame(width: 16, height: 18)
            case .pen:
                Image(systemName: "pencil.tip").resizable().scaledToFit()
                    .foregroundStyle(Style.ink).frame(width: 21, height: 25)
            case .marker:
                Rectangle().fill(color).frame(width: 15, height: 12).transformEffect(
                    CGAffineTransform(a: 1, b: -0.22, c: 0, d: 1, tx: 0, ty: 2))
                Trapezoid().fill(metal).frame(width: 23, height: 9)
            case .eraser:
                RoundedRectangle(cornerRadius: 4).fill(color.gradient).frame(width: 21, height: 19)
            }
            Rectangle().fill(tool == .eraser ? AnyShapeStyle(metal) : AnyShapeStyle(color.gradient))
                .frame(width: tool == .marker || tool == .eraser ? 23 : 18, height: 25)
                .overlay(alignment: .top) { Rectangle().fill(metal).frame(height: 3) }
        }.frame(height: 46, alignment: .bottom)
    }
}

private struct Trapezoid: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.width * 0.35, y: 0))
            path.addLine(to: CGPoint(x: rect.width * 0.65, y: 0))
            path.addLine(to: CGPoint(x: rect.width, y: rect.height))
            path.addLine(to: CGPoint(x: 0, y: rect.height))
            path.closeSubpath()
        }
    }
}

private func chip(_ rgb: UInt32, _ selected: Bool) -> some View {
    let color = Color(uiColor: UIColor(rgb: rgb))
    return Circle().fill(color).frame(width: 22, height: 22)
        .overlay { Circle().stroke(.gray.opacity(0.25)) }
        .padding(4).overlay { Circle().stroke(selected ? color : .clear, lineWidth: 2) }
        .frame(width: 38, height: 44).contentShape(Rectangle())
}

private struct InkColors: View {
    @Binding var ink: Ink
    let initial: UInt32
    @State private var rgb: UInt32 = 0
    @State private var hex = ""
    @Environment(\.dismiss) private var dismiss

    private func select(_ value: UInt32) {
        rgb = value
        hex = String(format: "%06X", value)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("墨水颜色").font(.headline)
                Spacer()
                ColorPicker(
                    "色谱",
                    selection: Binding(
                        get: { Color(uiColor: UIColor(rgb: rgb)) },
                        set: { select(UIColor($0).rgb) }), supportsOpacity: false
                )
                .fixedSize()
            }
            HStack {
                Text("#")
                TextField("HEX", text: $hex).autocorrectionDisabled().textInputAutocapitalization(.characters)
                    .accessibilityIdentifier("ink.hex")
                    .onChange(of: hex) { _, value in
                        if let v = parse(value) { rgb = v }
                    }
                RoundedRectangle(cornerRadius: 8).fill(Color(uiColor: UIColor(rgb: rgb)))
                    .frame(width: 74, height: 34).overlay {
                        RoundedRectangle(cornerRadius: 8).stroke(.gray.opacity(0.25))
                    }
            }
            .textFieldStyle(.roundedBorder)
            ForEach(0..<3, id: \.self) { channel in
                let shift = (2 - channel) * 8
                let value = (rgb >> shift) & 255
                HStack {
                    Text(["R", "G", "B"][channel]).font(.caption.bold())
                    Slider(
                        value: Binding(
                            get: { Double((rgb >> shift) & 255) },
                            set: { n in
                                select((rgb & ~(UInt32(255) << shift)) | UInt32(n) << shift)
                            }), in: 0...255, step: 1
                    )
                    .tint([Color.red, .green, .blue][channel])
                    Text("\(value)").monospacedDigit().frame(width: 34)
                }
            }
            if !ink.recent.isEmpty { strip("最近使用", values: ink.recent) }
            strip("收藏颜色", values: ink.favorites)
            HStack {
                Button(ink.favorites.contains(rgb) ? "移除收藏" : "加入收藏") {
                    if ink.favorites.contains(rgb) {
                        ink.favorites.removeAll { $0 == rgb }
                    } else {
                        ink.favorites = Array(([rgb] + ink.favorites).prefix(5))
                    }
                }.buttonStyle(.bordered)
                Spacer()
                Button("使用颜色") {
                    ink.choose(rgb)
                    dismiss()
                }
                .buttonStyle(.borderedProminent).foregroundStyle(.white)
                .disabled(parse(hex) == nil).accessibilityIdentifier("ink.apply")
            }
        }.padding(20).frame(width: 316).onAppear { select(initial) }
    }

    private func parse(_ text: String) -> UInt32? {
        let digits = text.hasPrefix("#") ? String(text.dropFirst()) : text
        guard digits.count == 6, digits.allSatisfy(\.isHexDigit) else { return nil }
        return UInt32(digits, radix: 16)
    }

    private func strip(_ title: String, values: [UInt32]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 4) {
                ForEach(values, id: \.self) { value in
                    Button {
                        select(value)
                    } label: {
                        chip(value, rgb == value)
                    }
                    .accessibilityLabel(String(format: "#%06X", value))
                }
            }
        }
    }
}
