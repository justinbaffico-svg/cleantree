import CleanTreeKit
import SwiftUI

enum ExplorerVisualization: String, CaseIterable, Identifiable {
    case sunburst = "Sunburst"
    case treemap = "Treemap"
    case matrix = "Sortable Matrix"
    case breakdown = "Breakdown"

    var id: String { rawValue }

    var symbol: String {
        switch self {
        case .sunburst: return "chart.pie"
        case .treemap: return "square.grid.2x2"
        case .matrix: return "tablecells"
        case .breakdown: return "chart.bar.doc.horizontal"
        }
    }

    /// The breakdown companion pane fits next to the charts, not next to itself.
    var supportsBreakdownPane: Bool { self != .breakdown }
}

/// Size metric for charts.
enum SizeMetric: String, CaseIterable, Identifiable {
    case physical = "On Disk"
    case logical = "Logical"

    var id: String { rawValue }

    func bytes(_ node: DirNode) -> UInt64 {
        self == .physical ? node.physicalBytes : node.logicalBytes
    }
}

/// Explorer: Sunburst · Treemap · Sortable Matrix · Breakdown with drill-down breadcrumbs,
/// plus a Subfolder Size Breakdown companion pane (on by default).
struct ExplorerView: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @Environment(FileOpenHelper.self) private var fileOpener
    @AppStorage("CleanTree.explorer.visualization") private var visualization: ExplorerVisualization = .sunburst
    @AppStorage("CleanTree.explorer.metric") private var metric: SizeMetric = .physical
    @AppStorage("CleanTree.explorer.showBreakdownPane") private var showBreakdownPane = true
    @State private var drillStack: [DirNode] = []

    var body: some View {
        VStack(spacing: 0) {
            controls
            Divider()
            if let root = appState.chartRoot {
                let current = drillStack.last ?? root
                BreadcrumbBar(root: root, stack: drillStack) { depth in
                    drillStack = Array(drillStack.prefix(depth))
                }
                Divider()
                if visualization == .breakdown {
                    breakdown(for: current, root: root)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if showBreakdownPane {
                    HSplitView {
                        chart(for: current)
                            .frame(minWidth: 320, maxWidth: .infinity, maxHeight: .infinity)
                        breakdown(for: current, root: root)
                            .frame(minWidth: 300, idealWidth: 400, maxWidth: 560, maxHeight: .infinity)
                    }
                } else {
                    chart(for: current)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if let selected = appState.selectedNode {
                    Divider()
                    SelectedNodeBar(node: selected, metric: metric)
                }
            } else {
                ContentUnavailableView {
                    Label("Nothing scanned yet", systemImage: "square.grid.3x3.square")
                } description: {
                    Text("Run \(themeManager.copy.verbScan) to explore folders by size, date and category.")
                } actions: {
                    Button(themeManager.copy.verbScan) { Task { await appState.runScan() } }
                        .buttonStyle(.borderedProminent)
                        .disabled(appState.isScanning)
                    if !appState.pinnedRoots.isEmpty {
                        HStack(spacing: 6) {
                            ForEach(appState.pinnedRoots.prefix(4), id: \.self) { root in
                                Button {
                                    Task { await appState.focusAndScanRoot(root) }
                                } label: {
                                    Label((root as NSString).lastPathComponent, systemImage: "pin")
                                }
                                .disabled(appState.isScanning)
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: appState.activeScanSummary?.scanId) { _, _ in
            // Keep the user's place when a targeted scan grafts deeper results into the tree.
            drillStack = Self.stack(toPath: drillStack.last?.path, in: appState.chartRoot)
            applyRequestedPath()
        }
        .onChange(of: appState.requestedExplorerPath, initial: true) { _, _ in
            applyRequestedPath()
        }
    }

    /// Drills to `appState.requestedExplorerPath` (pinned roots, drives, Overview bars).
    private func applyRequestedPath() {
        guard let path = appState.requestedExplorerPath, let root = appState.chartRoot else { return }
        if path.isEmpty || path == root.path {
            drillStack = []
        } else if let chain = Self.chain(from: root, to: path) {
            drillStack = chain
            appState.selectedNode = chain.last
        } else {
            return
        }
        appState.requestedExplorerPath = nil
    }

    /// The drill stack (nodes below `root`) leading to `path`; empty when not found.
    nonisolated static func stack(toPath path: String?, in root: DirNode?) -> [DirNode] {
        guard let path, let root, !path.isEmpty, path != root.path else { return [] }
        return chain(from: root, to: path) ?? []
    }

    private func breakdown(for node: DirNode, root: DirNode) -> some View {
        FolderContainmentBreakdownView(
            node: node,
            root: root,
            metric: metric,
            onOpen: drill,
            onSelect: select
        )
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Picker("Visualization", selection: $visualization) {
                ForEach(ExplorerVisualization.allCases) { viz in
                    Label(viz.rawValue, systemImage: viz.symbol).tag(viz)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()

            Picker("Size", selection: $metric) {
                ForEach(SizeMetric.allCases) { metric in
                    Text(metric.rawValue).tag(metric)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            .help("On Disk counts allocated APFS blocks; Logical counts file lengths")

            if visualization.supportsBreakdownPane {
                Toggle(isOn: $showBreakdownPane) {
                    Label("Breakdown", systemImage: "sidebar.right")
                }
                .toggleStyle(.button)
                .help("Show the Subfolder Size Breakdown next to the chart")
            }

            Spacer()

            if appState.isScanning {
                ProgressView().controlSize(.small)
                Text("Scanning…").font(.caption).foregroundStyle(.secondary)
            }

            if !drillStack.isEmpty {
                Button {
                    drillStack.removeLast()
                } label: {
                    Label("Up", systemImage: "arrow.up")
                }
                .keyboardShortcut(.upArrow, modifiers: [.command])
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private func chart(for node: DirNode) -> some View {
        switch visualization {
        case .sunburst:
            SunburstChartView(
                root: node,
                metric: metric,
                onDrill: drill,
                onSelect: select,
                onDrillUp: drillUp
            )
            .padding(20)
        case .treemap:
            TreemapView(
                root: node,
                metric: metric,
                onDrill: drill,
                onSelect: select
            )
            .padding(12)
        case .matrix:
            SortableMatrixView(
                node: node,
                onDrill: drill,
                onSelect: select
            )
        case .breakdown:
            EmptyView()
        }
    }

    private func drill(_ node: DirNode) {
        if node.isTruncated {
            // Children were cut off at max depth: scan just this folder and drill in.
            select(node)
            Task { await appState.scanSubfolderForDrillDown(node.path) }
            return
        }
        guard node.isDir, !node.children.isEmpty else {
            select(node)
            return
        }
        // Re-root at the clicked node; ancestors between current and node are pushed too.
        let current = drillStack.last ?? appState.chartRoot
        if let current, let chain = Self.chain(from: current, to: node.path) {
            drillStack.append(contentsOf: chain)
        } else {
            drillStack.append(node)
        }
        select(node)
    }

    private func drillUp() {
        if !drillStack.isEmpty { drillStack.removeLast() }
    }

    private func select(_ node: DirNode) {
        appState.selectedNode = node
    }

    /// Nodes from (excluding) `start` down to (including) `path`.
    nonisolated static func chain(from start: DirNode, to path: String) -> [DirNode]? {
        for child in start.children {
            if child.path == path { return [child] }
            if path.hasPrefix(child.path + "/"), let rest = chain(from: child, to: path) {
                return [child] + rest
            }
        }
        return nil
    }
}

// MARK: - Breadcrumbs

private struct BreadcrumbBar: View {
    let root: DirNode
    let stack: [DirNode]
    let onSelectDepth: (Int) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                crumb(root.path.isEmpty ? root.name : (root.path as NSString).abbreviatingWithTildeInPath, depth: 0, isLast: stack.isEmpty)
                ForEach(Array(stack.enumerated()), id: \.element.path) { index, node in
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                    crumb(node.name, depth: index + 1, isLast: index == stack.count - 1)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 6)
        }
    }

    private func crumb(_ title: String, depth: Int, isLast: Bool) -> some View {
        Button(title) { onSelectDepth(depth) }
            .buttonStyle(.plain)
            .font(.callout.weight(isLast ? .semibold : .regular))
            .foregroundStyle(isLast ? .primary : .secondary)
            .disabled(isLast)
    }
}

// MARK: - Selection bar

private struct SelectedNodeBar: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @Environment(FileOpenHelper.self) private var fileOpener
    let node: DirNode
    let metric: SizeMetric

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(themeManager.categoryColor(node.category))
                .frame(width: 10, height: 10)
            Image(systemName: node.isDir ? "folder.fill" : "doc.fill")
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(node.name).font(.callout.weight(.semibold)).lineLimit(1)
                Text((node.path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Text("\(ByteText.format(metric.bytes(node))) · \(node.category.displayName)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            if !node.path.isEmpty {
                FileActionButtons(path: node.path, category: node.category, bytes: node.physicalBytes, label: node.name)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }
}

/// Reveal · Open · Open With… · Stage, shared by Explorer rows and the selection bar.
struct FileActionButtons: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @Environment(FileOpenHelper.self) private var fileOpener
    let path: String
    let category: NodeCategory
    let bytes: UInt64
    let label: String
    var compact = false

    var body: some View {
        HStack(spacing: compact ? 2 : 6) {
            Button {
                fileOpener.revealInFinder(path)
            } label: {
                Label("Reveal in Finder", systemImage: "folder")
            }
            .help("Reveal in Finder")

            Button {
                fileOpener.openWithDefaultApp(path, category: category)
            } label: {
                Label("Open", systemImage: "arrow.up.forward.app")
            }
            .help(openHelp)

            OpenWithMenu(path: path)

            Button {
                let result = appState.stageToCollector(path: path, bytes: bytes, label: label, category: category)
                appState.statusMessage = stagingMessage(result)
            } label: {
                Label(isStaged ? "Staged" : "Stage", systemImage: isStaged ? "checkmark.circle.fill" : "tray.and.arrow.down")
            }
            .disabled(isStaged)
            .help("Add to \(themeManager.copy.collectorTitle)")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .controlSize(compact ? .small : .regular)
    }

    private var isStaged: Bool { appState.isStaged(path: path) }

    private var openHelp: String {
        if let app = fileOpener.preferredApplication(for: path, category: category) {
            return "Open with \(FileOpenHelper.applicationName(app)) (your preference)"
        }
        return "Open with the default app"
    }

    private func stagingMessage(_ result: CollectorStagingResult) -> String {
        switch result {
        case .staged: return "Staged \(label)."
        case .alreadyStaged: return "\(label) is already staged."
        case .coveredByParent(let parent): return "\((parent as NSString).lastPathComponent) is already staged, which includes \(label)."
        case .replaced(let count): return "Staged \(label), replacing \(count) item\(count == 1 ? "" : "s") inside it."
        }
    }
}

/// "Open With…" submenu populated from `urlsForApplications(toOpen:)`.
struct OpenWithMenu: View {
    @Environment(FileOpenHelper.self) private var fileOpener
    let path: String

    var body: some View {
        Menu {
            let apps = fileOpener.availableApplications(for: path)
            if apps.isEmpty {
                Text("No applications found")
            }
            ForEach(apps, id: \.self) { app in
                Button(FileOpenHelper.applicationName(app)) {
                    fileOpener.open(path, withApplication: app)
                }
            }
        } label: {
            Label("Open With…", systemImage: "ellipsis.circle")
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Open With…")
    }
}
