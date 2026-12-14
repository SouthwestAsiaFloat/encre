import Foundation

@testable import EncreCore

/// Original, invented material. One string per page, "|" separates lines and "@" starts margin ink.
/// Starts exclude p1. Each cluster lists mutually relevant pages, all other pairs are negative.
/// Recurring topics can span several chapters. No labels are passed to the indexer.
struct OutlineBook {
    let name: String
    let starts: Set<Int>
    let clusters: [[Int]]
    let pages: [String]
    var header: String? = nil
    var scans: Set<Int> = []

    // Stable, one-based evidence order. Generated running headers have no line ID.
    func fragments(on n: Int) -> (body: [Fragment], margin: [Fragment]) {
        let parts = pages[n - 1].components(separatedBy: "@")
        let body = parts[0].split(separator: "|").enumerated().map { i, text in
            line(String(text), 0.1 + Double(i) * 0.08, i == 0 ? 0.04 : 0.024)
        }
        return (body, parts.dropFirst().map { line($0, 0.7, 0.03) })
    }

    private func line(_ text: String, _ y: Double, _ height: Double) -> Fragment {
        Fragment(text, at: PageRegion(x: 0.1, y: y, width: 0.75, height: height)!)
    }

    func indexed() async -> NotebookOutline {
        var result = [OutlinePage]()
        for n in 1...pages.count {
            let parts = fragments(on: n)
            var body = parts.body
            if let header, !body.isEmpty { body.insert(line("\(header) · \(n)", 0.012, 0.042), at: 0) }
            let printed = header != nil || scans.contains(n) || !parts.margin.isEmpty
            let ink = printed ? parts.margin : body
            let layout = printed ? PrintLayout(words: body, scanned: scans.contains(n)) : nil
            let digest = await PageIndexer().digest(ink: ink, printLayout: layout)
            let id = Int64(n * 5)
            let source = digest.map {
                SourceLocation(notebookID: 10, notebookTitle: name, pageID: id, pageNumber: n,
                               revision: 1, currentRevision: 1, region: $0.anchor.region)
            }
            result.append(OutlinePage(id: id, number: n, revision: 1,
                state: digest == nil ? .empty : .ready, digest: digest, isPDF: printed,
                boundary: .automatic, chapterName: nil, source: source))
        }
        return OutlineTopics.build(book: 10, pages: result, includesUnmarked: true)
    }

    static let development = [
        OutlineBook(name: "语法", starts: [4, 6, 7, 9], clusters: [[1,2,3,9], [4,5], [7,8]], pages: [
            "Passé composé 复合过去时|动作完成，用 avoir 加 participe passé",
            "Auxiliaire avoir|复合过去时搭配：j’ai fermé la fenêtre",
            "完成的动作|passé composé 对照过去的习惯",
            "Accord des adjectifs|形容词与名词的性数配合",
            "形容词变化|adjectif féminin：une route étroite",
            "",
            "Accord de guitare|手指按住和弦，听低音",
            "Accords mineurs|小调和弦，guitare 指法",
            "Passé composé 否定式|je n’ai jamais sauté",
        ]),
        OutlineBook(name: "野外课", starts: [3,6,8,9], clusters: [[1,2,9], [3,4,5], [6,7]], pages: [
            "Érosion du littoral|Les vagues attaquent la falaise.@海岸侵蚀",
            "Le recul des falaises|Érosion par les vagues et le vent.",
            "Lave et magma|La lave se refroidit en surface.",
            "Magma sous pression|Les gaz se séparent du magma.@地下是岩浆",
            "Refroidissement de la lave|Une lave fluide avance vite.@从岩浆到玄武岩",
            "La circulation de l'eau|Évaporation puis condensation en nuages.",
            "Précipitations|La condensation de l'eau forme des gouttes.",
            "",
            "Éros1on du littoral|Le ressac arrache la roche.@侵蚀",
        ], header: "Carnet des explorateurs", scans: [2,5,9]),
        OutlineBook(name: "计算机与音乐", starts: [3,5,7,9], clusters: [[1,2,9,10], [3,4], [5,6], [7,8]], pages: [
            "键盘输入|按键产生扫描码，传给驱动",
            "扫描码映射|键盘布局决定字符",
            "键盘演奏|钢琴练习从慢速音阶开始",
            "钢琴踏板|延音踏板让琴弦持续振动",
            "Tree traversal|A depth first walk uses a stack",
            "Depth first search|Traverse the tree without recursion",
            "Stack memory|Each function call creates a frame",
            "Call frames|Returning releases stack storage",
            "输入设备|机械键盘与薄膜键盘比较",
            "按键冲突|扫描矩阵影响键盘同时输入",
        ]),
        OutlineBook(name: "光与声", starts: [4,6,8,9], clusters: [[1,2,3,9], [4,5], [6,7]], pages: [
            "Refraction of light|The beam bends at the glass surface.",
            "Refract1on of light|The angle changes when entering water.",
            "折射率|Refraction varies with the medium.",
            "Sound waves|Frequency sets the perceived pitch.",
            "Pitch and vibration|Higher frequency raises the note.",
            "Light lunch|Soup with a slice of toast.",
            "冷汤食谱|把黄瓜打成泥，配烤面包片。",
            "",
            "Glass prism|Refraction splits white light.@折射实验",
        ], scans: [2]),
    ]

    // Keep entire books separate from development. Do not tune rules on these.
    static let heldOut = [
        OutlineBook(name: "法语出行", starts: [3,5,7,8,10], clusters: [[1,2,8,9], [3,4], [5,6]], pages: [
            "Réserver un billet|Aller simple pour le train de nuit.",
            "Billets de train|订票时选 aller simple 或往返",
            "Un billet de banque|小额纸币放在钱包里",
            "兑换现金|banque 收到的纸币先清点",
            "Le quai du port|船在码头靠岸",
            "Port maritime|港口有货轮卸货",
            "",
            "火车票退改|Rembourser un billet de train.",
            "Annuler son voyage|Le billet aller simple est échangeable.",
            "Port USB|连接线传输文件",
        ]),
        OutlineBook(name: "天文", starts: [4,6,8], clusters: [[1,2,3,8], [4,5], [6,7]], pages: [
            "Lunar phases|Sunlight illuminates half the moon.",
            "The crescent moon|Lunar phases change over a month.@月相",
            "Waxing and waning|The m00n grows brighter then fades.@月相变化",
            "Solar wind|Particles escape from the corona.",
            "Magnetic storms|Bursts of solar wind disturb the field.",
            "Tidal forces|Gravity pulls more strongly on the near side.",
            "Ocean tides|Gravity from the moon raises the water.@潮汐力",
            "Lunar phases revisited|Compare a full moon with a crescent.",
        ], header: "Sky Atlas Workshop", scans: [3,4]),
        OutlineBook(name: "数据课", starts: [3,5,6,8,10], clusters: [[1,2,10], [3,4], [6,7], [8,9]], pages: [
            "随机抽样|每个个体有相同的入选概率",
            "样本偏差|随机抽样可以减小选择偏差",
            "概率分布|连续变量的密度函数",
            "分布函数|对概率密度积分",
            "",
            "Jointure de tables|Relier deux tables par une clé commune.",
            "Clé étrangère|Une jointure conserve certaines lignes.",
            "Clé de sol|La portée commence par le signe.",
            "Lecture musicale|Repérer le sol sur la deuxième ligne de la portée.",
            "抽样检查|随机抽样后计算样本均值",
        ]),
        OutlineBook(name: "工坊", starts: [3,5,7,9], clusters: [[1,2,7,8], [3,4], [5,6], [9,10]], pages: [
            "纸张纤维|纸浆中的长纤维提高强度@造纸",
            "手工抄纸|用网筛滤出纸浆@纸张纤维的排列",
            "色彩调和|蓝颜料混合黄颜料得到绿色",
            "调色实验|绿色颜料加入白色后变浅",
            "木版雕刻|顺着木纹刻出轮廓",
            "凸版印刷|木版上留白的部分需要刻掉",
            "再生纸|旧纸打成纸浆再抄纸",
            "短纤维|多次回收影响纸张强度",
            "Binding thread|Fold and stitch the spine of a book.",
            "Book binding|Tie the thread in a knot.",
        ], header: "创作研修手册", scans: [2,5,7,10]),
    ]
}
