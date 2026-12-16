import CleanTreeKit
import SwiftUI

/// One ring arc in the sunburst.
struct SunburstSegment: Identifiable {
    var id: String { node.path.isEmpty ? "root" : node.path }
    let node: DirNode
    let depth: Int
    let startAngle: Double
    let endAngle: Double
}

/// Angular layout for up to `maxDepth` rings; arcs narrower than `minSweep` are skipped.
struct SunburstLayout {
    let segments: [SunburstSegment]
    let center: CGPoint
    let holeRadius: CGFloat
    let ringWidth: CGFloat
    let maxDepth: Int

    init(root: DirNode, metric: SizeMetric, size: CGSize, maxDepth: Int = 4, minSweep: Double = 0.004) {
        self.maxDepth = maxDepth
        center = CGPoint(x: size.width / 2, y: size.height / 2)
        let radius = max(10, min(size.width, size.height) / 2 - 4)
        holeRadius = radius * 0.22
        ringWidth = (radius - holeRadius) / CGFloat(maxDepth)

        var result: [SunburstSegment] = []
        func walk(_ node: DirNode, depth: Int, start: Double, sweep: Double) {
            guard depth <= maxDepth else { return }
            let total = Double(max(1, metric.bytes(node)))
            var cursor = start
            let children = node.children.sorted { metric.bytes($0) > metric.bytes($1) }
            for child in children {
                let childSweep = sweep * Double(metric.bytes(child)) / total
                if childSweep < minSweep { break }
                result.append(SunburstSegment(node: child, depth: depth, startAngle: cursor, endAngle: cursor + childSweep))
                if child.isDir && !child.children.isEmpty {
                    walk(child, depth: depth + 1, start: cursor, sweep: childSweep)
                }
                cursor += childSweep
            }
        }
        walk(root, depth: 1, start: 0, sweep: 2 * .pi)
        segments = result
    }

    func innerRadius(depth: Int) -> CGFloat { holeRadius + CGFloat(depth - 1) * ringWidth }
    func outerRadius(depth: Int) -> CGFloat { holeRadius + CGFloat(depth) * ringWidth - 1 }

    /// Angles start at 12 o'clock and run clockwise.
    func path(for segment: SunburstSegment) -> Path {
        let inner = innerRadius(depth: segment.depth)
        let outer = outerRadius(depth: segment.depth)
        let start = Angle(radians: segment.startAngle - .pi / 2)
        let end = Angle(radians: segment.endAngle - .pi / 2)
        var path = Path()
        path.addArc(center: center, radius: outer, startAngle: start, endAngle: end, clockwise: false)
        path.addArc(center: center, radius: inner, startAngle: end, endAngle: start, clockwise: true)
        path.closeSubpath()
        return path
    }

    func isInHole(_ point: CGPoint) -> Bool {
        hypot(point.x - center.x, point.y - center.y) < holeRadius
    }

    func hitTest(_ point: CGPoint) -> SunburstSegment? {
        let dx = point.x - center.x
        let dy = point.y - center.y
        let distance = hypot(dx, dy)
        guard distance >= holeRadius else { return nil }
        let depth = Int((distance - holeRadius) / ringWidth) + 1
        guard depth <= maxDepth else { return nil }
        var angle = atan2(dy, dx) + .pi / 2
        if angle < 0 { angle += 2 * .pi }
        return segments.first { $0.depth == depth && angle >= $0.startAngle && angle < $0.endAngle }
    }
}

/// Canvas-rendered radial sunburst with hover tooltip and click-to-drill.
struct SunburstChartView: View {
    @Environment(ThemeManager.self) private var themeManager
    let root: DirNode
    let metric: SizeMetric
    let onDrill: (DirNode) -> Void
    let onSelect: (DirNode) -> Void
    let onDrillUp: () -> Void

    @State private var hoveredID: String?
    @State private var hoverPoint: CGPoint = .zero

    var body: some View {
        GeometryReader { proxy in
            let layout = SunburstLayout(root: root, metric: metric, size: proxy.size)
            let colors = categoryColors
            let surface = themeManager.color(\.surface)
            let hovered = hoveredID
            let total = metric.bytes(root)

            ZStack {
                Canvas { context, _ in
                    for segment in layout.segments {
                        let path = layout.path(for: segment)
                        let base = colors[segment.node.category] ?? .gray
                        let fade = 1.0 - Double(segment.depth - 1) * 0.14
                        let isHovered = segment.id == hovered
                        context.fill(path, with: .color(base.opacity(isHovered ? 1 : fade * (hovered == nil ? 1 : 0.85))))
                        context.stroke(path, with: .color(surface), lineWidth: isHovered ? 2 : 0.75)
                    }
                }
                .animation(.easeOut(duration: 0.15), value: hovered)

                VStack(spacing: 2) {
                    Text(root.name)
                        .font(.headline)
                        .lineLimit(1)
                        .frame(maxWidth: layout.holeRadius * 1.6)
                    Text(ByteText.format(total))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .position(layout.center)
                .allowsHitTesting(false)

                if let hovered, let segment = layout.segments.first(where: { $0.id == hovered }) {
                    ChartTooltip(node: segment.node, metric: metric, parentBytes: total)
                        .position(tooltipPosition(near: hoverPoint, in: proxy.size))
                        .allowsHitTesting(false)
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
                    if let segment = layout.hitTest(value.location) {
                        if segment.node.isDir && !segment.node.children.isEmpty {
                            onDrill(segment.node)
                        } else {
                            onSelect(segment.node)
                        }
                    } else if layout.isInHole(value.location) {
                        onDrillUp()
                    }
                }
            )
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Sunburst chart of \(root.name), \(ByteText.format(total))")
        }
    }

    private var categoryColors: [NodeCategory: Color] {
        Dictionary(uniqueKeysWithValues: NodeCategory.allCases.map { ($0, themeManager.categoryColor($0)) })
    }

    private func tooltipPosition(near point: CGPoint, in size: CGSize) -> CGPoint {
        let x = min(max(point.x + 110, 110), size.width - 110)
        let y = min(max(point.y - 40, 40), size.height - 40)
        return CGPoint(x: x, y: y)
    }
}

/// Hover tooltip shared by the sunburst and treemap.
struct ChartTooltip: View {
    @Environment(ThemeManager.self) private var themeManager
    let node: DirNode
    let metric: SizeMetric
    let parentBytes: UInt64

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle().fill(themeManager.categoryColor(node.category)).frame(width: 8, height: 8)
                Text(node.name).font(.callout.weight(.semibold)).lineLimit(1)
            }
            Text("\(ByteText.format(metric.bytes(node))) · \(percent)")
                .font(.caption.monospacedDigit())
            Text(node.category.displayName)
                .font(.caption2)
                .foregroundStyle(.secondary)
            if node.isDir {
                Text("\(node.fileCount) files · \(node.dirCount) folders")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(8)
        .frame(width: 200, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .shadow(radius: 4, y: 2)
    }

    private var percent: String {
        guard parentBytes > 0 else { return "—" }
        return String(format: "%.1f%%", Double(metric.bytes(node)) / Double(parentBytes) * 100)
    }
}
