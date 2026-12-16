import CleanTreeKit
import SwiftUI

/// Squarified treemap layout (Bruls, Huizing & van Wijk).
enum SquarifiedLayout {
    /// Returns one rect per value, in input order. Values must be non-negative.
    static func layout(values: [Double], in rect: CGRect) -> [CGRect] {
        var result = Array(repeating: CGRect.zero, count: values.count)
        let total = values.reduce(0, +)
        guard total > 0, rect.width > 0, rect.height > 0 else { return result }
        let scale = Double(rect.width * rect.height) / total
        let order = values.indices.filter { values[$0] > 0 }.sorted { values[$0] > values[$1] }
        var remaining = rect
        var row: [Int] = []
        var index = 0

        func worst(_ row: [Int], side: Double) -> Double {
            let areas = row.map { values[$0] * scale }
            let sum = areas.reduce(0, +)
            guard let maxArea = areas.max(), let minArea = areas.min(), sum > 0, minArea > 0 else { return .infinity }
            let s2 = side * side
            return max(s2 * maxArea / (sum * sum), (sum * sum) / (s2 * minArea))
        }

        func place(_ row: [Int]) {
            let areas = row.map { values[$0] * scale }
            let sum = areas.reduce(0, +)
            if remaining.width >= remaining.height {
                let width = CGFloat(sum) / max(remaining.height, 0.0001)
                var y = remaining.minY
                for (i, item) in row.enumerated() {
                    let height = CGFloat(areas[i]) / max(width, 0.0001)
                    result[item] = CGRect(x: remaining.minX, y: y, width: width, height: height)
                    y += height
                }
                remaining = CGRect(x: remaining.minX + width, y: remaining.minY, width: max(0, remaining.width - width), height: remaining.height)
            } else {
                let height = CGFloat(sum) / max(remaining.width, 0.0001)
                var x = remaining.minX
                for (i, item) in row.enumerated() {
                    let width = CGFloat(areas[i]) / max(height, 0.0001)
                    result[item] = CGRect(x: x, y: remaining.minY, width: width, height: height)
                    x += width
                }
                remaining = CGRect(x: remaining.minX, y: remaining.minY + height, width: remaining.width, height: max(0, remaining.height - height))
            }
        }

        while index < order.count {
            let item = order[index]
            let side = Double(min(remaining.width, remaining.height))
            if row.isEmpty || worst(row + [item], side: side) <= worst(row, side: side) {
                row.append(item)
                index += 1
            } else {
                place(row)
                row = []
            }
        }
        if !row.isEmpty { place(row) }
        return result
    }
}

struct TreemapTile: Identifiable {
    var id: String { node.path }
    let node: DirNode
    let rect: CGRect
    let depth: Int
    /// The top-level child this tile belongs to (drill target).
    let topLevel: DirNode
}

struct TreemapLayout {
    let tiles: [TreemapTile]
    static let headerHeight: CGFloat = 16

    /// Two levels: children of `root`, and their children nested inside large-enough tiles.
    init(root: DirNode, metric: SizeMetric, size: CGSize, maxChildren: Int = 300) {
        var result: [TreemapTile] = []
        let children = Array(root.children.filter { metric.bytes($0) > 0 }.sorted { metric.bytes($0) > metric.bytes($1) }.prefix(maxChildren))
        let rects = SquarifiedLayout.layout(values: children.map { Double(metric.bytes($0)) }, in: CGRect(origin: .zero, size: size))
        for (child, rect) in zip(children, rects) where rect.width >= 1 && rect.height >= 1 {
            let tileRect = rect.insetBy(dx: 1, dy: 1)
            result.append(TreemapTile(node: child, rect: tileRect, depth: 1, topLevel: child))
            let inner = CGRect(
                x: tileRect.minX + 2,
                y: tileRect.minY + Self.headerHeight,
                width: tileRect.width - 4,
                height: tileRect.height - Self.headerHeight - 2
            )
            guard child.isDir, !child.children.isEmpty, inner.width > 40, inner.height > 30 else { continue }
            let grandchildren = Array(child.children.filter { metric.bytes($0) > 0 }.sorted { metric.bytes($0) > metric.bytes($1) }.prefix(80))
            let innerRects = SquarifiedLayout.layout(values: grandchildren.map { Double(metric.bytes($0)) }, in: inner)
            for (grandchild, innerRect) in zip(grandchildren, innerRects) where innerRect.width >= 2 && innerRect.height >= 2 {
                result.append(TreemapTile(node: grandchild, rect: innerRect.insetBy(dx: 0.5, dy: 0.5), depth: 2, topLevel: child))
            }
        }
        tiles = result
    }

    /// Deepest tile under `point`.
    func hitTest(_ point: CGPoint) -> TreemapTile? {
        tiles.last { $0.rect.contains(point) }
    }
}

/// Squarified `Canvas` treemap with category colors, hover highlight and click-to-drill.
struct TreemapView: View {
    @Environment(ThemeManager.self) private var themeManager
    let root: DirNode
    let metric: SizeMetric
    let onDrill: (DirNode) -> Void
    let onSelect: (DirNode) -> Void

    @State private var hoveredID: String?
    @State private var hoverPoint: CGPoint = .zero

    var body: some View {
        GeometryReader { proxy in
            let layout = TreemapLayout(root: root, metric: metric, size: proxy.size)
            let colors = Dictionary(uniqueKeysWithValues: NodeCategory.allCases.map { ($0, themeManager.categoryColor($0)) })
            let surface = themeManager.color(\.surface)
            let hovered = hoveredID
            let hoveredTop = layout.tiles.first { $0.id == hovered }?.topLevel.path

            ZStack(alignment: .topLeading) {
                Canvas { context, _ in
                    for tile in layout.tiles {
                        let base = colors[tile.node.category] ?? .gray
                        let shape = Path(roundedRect: tile.rect, cornerRadius: tile.depth == 1 ? 4 : 2)
                        let isHovered = tile.id == hovered
                        let inHoveredGroup = tile.topLevel.path == hoveredTop
                        let opacity: Double
                        if tile.depth == 1 {
                            opacity = inHoveredGroup ? 0.55 : 0.4
                        } else {
                            opacity = isHovered ? 1 : (inHoveredGroup ? 0.9 : 0.75)
                        }
                        context.fill(shape, with: .color(base.opacity(opacity)))
                        context.stroke(shape, with: .color(isHovered ? Color.primary : surface), lineWidth: isHovered ? 2 : 0.75)

                        if tile.depth == 1 && tile.rect.width > 50 && tile.rect.height > TreemapLayout.headerHeight {
                            let label = Text("\(tile.node.name)  \(ByteText.format(metric.bytes(tile.node)))")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color.primary)
                            context.draw(
                                label,
                                in: CGRect(x: tile.rect.minX + 4, y: tile.rect.minY + 1, width: tile.rect.width - 8, height: TreemapLayout.headerHeight - 2)
                            )
                        } else if tile.depth == 2 && tile.rect.width > 60 && tile.rect.height > 22 {
                            let label = Text(tile.node.name)
                                .font(.system(size: 9))
                                .foregroundStyle(Color.white)
                            context.draw(label, in: tile.rect.insetBy(dx: 3, dy: 3))
                        }
                    }
                }

                if let hovered, let tile = layout.tiles.first(where: { $0.id == hovered }) {
                    ChartTooltip(node: tile.node, metric: metric, parentBytes: metric.bytes(root))
                        .position(tooltipPosition(near: hoverPoint, in: proxy.size))
                        .allowsHitTesting(false)
                }

                if layout.tiles.isEmpty {
                    ContentUnavailableView("Empty folder", systemImage: "folder", description: Text("\(root.name) has no sized children."))
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    hoverPoint = point
                    hoveredID = layout.hitTest(point)?.id
                case .ended:
                    hoveredID = nil
                }
            }
            .gesture(
                SpatialTapGesture().onEnded { value in
                    guard let tile = layout.hitTest(value.location) else { return }
                    let target = tile.node.isDir && !tile.node.children.isEmpty ? tile.node : tile.topLevel
                    if target.isDir && !target.children.isEmpty {
                        onDrill(target)
                    } else {
                        onSelect(tile.node)
                    }
                }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Treemap of \(root.name)")
        }
    }

    private func tooltipPosition(near point: CGPoint, in size: CGSize) -> CGPoint {
        let x = min(max(point.x + 110, 110), size.width - 110)
        let y = min(max(point.y - 40, 40), size.height - 40)
        return CGPoint(x: x, y: y)
    }
}
