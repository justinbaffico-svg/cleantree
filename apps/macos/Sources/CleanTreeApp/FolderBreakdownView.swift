import CleanTreeKit
import SwiftUI

// MARK: - Pure logic

/// Containment math for the folder breakdown. Pure and unit-tested.
enum FolderBreakdownLogic {
    struct Row: Identifiable, Hashable {
        var id: String { node.path }
        let node: DirNode
        let bytes: UInt64
        /// Share of the parent folder, `0...1`.
        let fraction: Double
    }

    /// Children sorted largest first with their share of `parent` (by `metric`).
    static func rows(for parent: DirNode, metric: SizeMetric, limit: Int? = nil) -> [Row] {
        let parentBytes = metric.bytes(parent)
        let sorted = parent.children
            .map { ($0, metric.bytes($0)) }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.name.localizedStandardCompare($1.0.name) == .orderedAscending }
        let limited = limit.map { Array(sorted.prefix($0)) } ?? sorted
        return limited.map { node, bytes in
            Row(node: node, bytes: bytes, fraction: fraction(bytes, of: parentBytes))
        }
    }

    static func fraction(_ bytes: UInt64, of total: UInt64) -> Double {
        guard total > 0 else { return 0 }
        return min(1, Double(bytes) / Double(total))
    }

    static func percentText(_ fraction: Double) -> String {
        if fraction > 0 && fraction < 0.001 { return "<0.1%" }
        return String(format: fraction >= 0.1 ? "%.0f%%" : "%.1f%%", fraction * 100)
    }

    /// Bytes not represented by the listed rows (files below the cutoff, truncated entries).
    static func remainderBytes(parent: DirNode, rows: [Row], metric: SizeMetric) -> UInt64 {
        let listed = rows.reduce(UInt64(0)) { $0 &+ $1.bytes }
        let total = metric.bytes(parent)
        return total > listed ? total - listed : 0
    }
}

// MARK: - View

/// "See a folder's contained size, then its subfolders' contained sizes" in one glance:
/// a header for the current folder and proportional bars for every child, each expandable
/// into its own top children.
struct FolderContainmentBreakdownView: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @Environment(FileOpenHelper.self) private var fileOpener

    let node: DirNode
    /// The scan root (for "% of scan root").
    let root: DirNode
    let metric: SizeMetric
    let onOpen: (DirNode) -> Void
    let onSelect: (DirNode) -> Void

    @State private var expanded: Set<String> = []
    @State private var scanningPath: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    let rows = FolderBreakdownLogic.rows(for: node, metric: metric)
                    if rows.isEmpty {
                        emptyState
                    }
                    ForEach(rows) { row in
                        BreakdownRow(
                            row: row,
                            metric: metric,
                            isExpanded: expanded.contains(row.node.path),
                            isScanning: scanningPath == row.node.path,
                            onToggle: { toggle(row.node) },
                            onOpen: { open(row.node) },
                            onSelect: { onSelect(row.node) },
                            onOpenChild: { open($0) }
                        )
                    }
                    let remainder = FolderBreakdownLogic.remainderBytes(parent: node, rows: rows, metric: metric)
                    if !rows.isEmpty && remainder > 0 {
                        Text("+ \(ByteText.format(remainder)) in items not listed")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 14)
                            .padding(.top, 6)
                    }
                }
                .padding(.vertical, 8)
            }
        }
        .onChange(of: node.path) { _, _ in expanded = [] }
    }

    // MARK: Header

    private var header: some View {
        let bytes = metric.bytes(node)
        let rootShare = FolderBreakdownLogic.fraction(bytes, of: metric.bytes(root))
        let physicalShare = FolderBreakdownLogic.fraction(node.physicalBytes, of: max(node.physicalBytes, node.logicalBytes))
        let logicalShare = FolderBreakdownLogic.fraction(node.logicalBytes, of: max(node.physicalBytes, node.logicalBytes))
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: node.path.isEmpty ? "square.stack.3d.up.fill" : "folder.fill")
                    .font(.title2)
                    .foregroundStyle(themeManager.categoryColor(node.category))
                VStack(alignment: .leading, spacing: 2) {
                    Text(node.name).font(.headline).lineLimit(1)
                    if !node.path.isEmpty {
                        Text((node.path as NSString).abbreviatingWithTildeInPath)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                }
                Spacer(minLength: 6)
                VStack(alignment: .trailing, spacing: 2) {
                    Text(ByteText.format(bytes))
                        .font(.system(.title3, design: .rounded).weight(.semibold))
                        .monospacedDigit()
                    Text(node.path == root.path ? "scan root" : "\(FolderBreakdownLogic.percentText(rootShare)) of scan root")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                MetricBar(label: "On Disk", bytes: node.physicalBytes, fraction: physicalShare, tint: themeManager.accentColor)
                MetricBar(label: "Logical", bytes: node.logicalBytes, fraction: logicalShare, tint: themeManager.accentColor.opacity(0.55))
            }

            HStack(spacing: 10) {
                Label("\(node.fileCount) files", systemImage: "doc")
                Label("\(node.dirCount) folders", systemImage: "folder")
                if let modified = node.modifiedDate {
                    Label(modified.formatted(.relative(presentation: .named)), systemImage: "clock")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .labelStyle(.titleAndIcon)

            if !node.path.isEmpty {
                actionStrip
            }
        }
        .padding(14)
    }

    private var actionStrip: some View {
        let pinned = appState.isRootPinned(node.path)
        return HStack(spacing: 6) {
            Button {
                pinned ? appState.unpinRoot(node.path) : appState.pinRoot(node.path)
            } label: {
                Label(pinned ? "Unpin Root" : "Pin Root", systemImage: pinned ? "pin.slash" : "pin")
            }
            .help(pinned ? "Remove from the sidebar Roots" : "Add to the sidebar Roots for 1-click access")

            Button {
                let path = node.path
                appState.selectedSection = .duplicates
                Task { await appState.refreshDuplicates(roots: [path]) }
            } label: {
                Label("Find Dupes Here", systemImage: "doc.on.doc")
            }
            .help("Analyze duplicates and regenerable bloat inside this folder")

            Button {
                let path = node.path
                appState.selectedSection = .gitCommand
                Task { await appState.refreshGit(roots: [path]) }
            } label: {
                Label("Git Here", systemImage: "arrow.triangle.branch")
            }
            .help("Discover Git repos and worktrees inside this folder")

            Button {
                fileOpener.revealInFinder(node.path)
            } label: {
                Label("Reveal", systemImage: "folder")
            }
            .help("Reveal in Finder")
        }
        .controlSize(.small)
        .buttonStyle(.bordered)
        .labelStyle(.titleAndIcon)
    }

    private var emptyState: some View {
        VStack(alignment: .leading, spacing: 8) {
            if node.isTruncated {
                Text("This folder's contents were beyond the scan depth.")
                    .font(.callout)
                Button {
                    open(node)
                } label: {
                    Label("Scan Deeper & Open", systemImage: "arrow.down.right.circle")
                }
                .buttonStyle(.borderedProminent)
                .disabled(appState.isScanning)
            } else {
                Text(node.isDir ? "This folder is empty." : "This is a file.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
    }

    // MARK: Actions

    private func toggle(_ child: DirNode) {
        if expanded.contains(child.path) {
            expanded.remove(child.path)
        } else {
            expanded.insert(child.path)
        }
    }

    private func open(_ child: DirNode) {
        if child.isTruncated {
            scanningPath = child.path
            Task {
                await appState.scanSubfolderForDrillDown(child.path)
                scanningPath = nil
            }
        } else if child.isDir {
            onOpen(child)
        } else {
            onSelect(child)
        }
    }
}

// MARK: - Rows

private struct MetricBar: View {
    let label: String
    let bytes: UInt64
    let fraction: Double
    let tint: Color

    var body: some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 48, alignment: .leading)
            ProportionBar(fraction: fraction, tint: tint, height: 6)
            Text(ByteText.format(bytes))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 70, alignment: .trailing)
        }
    }
}

/// A track with a proportional fill.
struct ProportionBar: View {
    let fraction: Double
    let tint: Color
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.14))
                Capsule()
                    .fill(tint)
                    .frame(width: fraction > 0 ? max(3, proxy.size.width * CGFloat(fraction)) : 0)
            }
        }
        .frame(height: height)
    }
}

private struct BreakdownRow: View {
    @Environment(ThemeManager.self) private var themeManager
    let row: FolderBreakdownLogic.Row
    let metric: SizeMetric
    let isExpanded: Bool
    let isScanning: Bool
    let onToggle: () -> Void
    let onOpen: () -> Void
    let onSelect: () -> Void
    let onOpenChild: (DirNode) -> Void

    private var node: DirNode { row.node }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button(action: onToggle) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption.weight(.semibold))
                        .frame(width: 14)
                }
                .buttonStyle(.plain)
                .opacity(node.isDir && !node.children.isEmpty ? 1 : 0)
                .disabled(!(node.isDir && !node.children.isEmpty))
                .help(isExpanded ? "Collapse" : "Show this folder's largest items")

                RoundedRectangle(cornerRadius: 3)
                    .fill(themeManager.categoryColor(node.category))
                    .frame(width: 10, height: 10)
                Image(systemName: node.isDir ? "folder.fill" : "doc.fill")
                    .foregroundStyle(themeManager.categoryColor(node.category).opacity(0.85))
                    .frame(width: 16)

                Button(action: onOpen) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(node.name).lineLimit(1).truncationMode(.middle)
                            if node.isTruncated {
                                Text("not yet scanned deeper")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Spacer(minLength: 4)
                            Text(FolderBreakdownLogic.percentText(row.fraction))
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Text(ByteText.format(row.bytes))
                                .font(.callout.monospacedDigit().weight(.medium))
                                .frame(minWidth: 74, alignment: .trailing)
                        }
                        ProportionBar(fraction: row.fraction, tint: themeManager.categoryColor(node.category))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(openHelp)

                if isScanning {
                    ProgressView().controlSize(.small)
                } else if node.isDir {
                    Button(action: onOpen) {
                        Image(systemName: node.isTruncated ? "arrow.down.right.circle" : "arrow.right.circle")
                    }
                    .buttonStyle(.borderless)
                    .help(node.isTruncated ? "Scan Deeper & Open" : "Open")
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(isExpanded ? 0.06 : 0)))
            .contextMenu {
                Button(node.isTruncated ? "Scan Deeper & Open" : "Open", action: onOpen)
                Button("Select", action: onSelect)
            }

            if isExpanded {
                let nested = FolderBreakdownLogic.rows(for: node, metric: metric, limit: 8)
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(nested) { child in
                        Button {
                            onOpenChild(child.node)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: child.node.isDir ? "folder" : "doc")
                                    .font(.caption)
                                    .foregroundStyle(themeManager.categoryColor(child.node.category))
                                    .frame(width: 14)
                                Text(child.node.name)
                                    .font(.caption)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(width: 150, alignment: .leading)
                                ProportionBar(fraction: child.fraction, tint: themeManager.categoryColor(child.node.category).opacity(0.75), height: 6)
                                Text(FolderBreakdownLogic.percentText(child.fraction))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .frame(width: 42, alignment: .trailing)
                                Text(ByteText.format(child.bytes))
                                    .font(.caption2.monospacedDigit())
                                    .frame(width: 66, alignment: .trailing)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help("\(child.node.name): \(FolderBreakdownLogic.percentText(child.fraction)) of \(node.name)")
                    }
                    if node.children.count > nested.count {
                        Text("+ \(node.children.count - nested.count) more")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .padding(.leading, 52)
                .padding(.trailing, 12)
                .padding(.bottom, 6)
            }
        }
    }

    private var openHelp: String {
        if node.isTruncated { return "Scan \(node.name) deeper and open it" }
        return node.isDir ? "Open \(node.name)" : "Select \(node.name)"
    }
}
