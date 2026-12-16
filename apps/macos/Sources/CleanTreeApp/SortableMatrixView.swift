import AppKit
import CleanTreeKit
import SwiftUI

/// Flat, sortable row for the matrix. Identity and equality use the path only.
struct MatrixRow: Identifiable, Hashable {
    let id: String
    let name: String
    let categoryName: String
    let category: NodeCategory
    let logicalBytes: UInt64
    let physicalBytes: UInt64
    let modified: Date
    let created: Date
    let isDir: Bool
    let node: DirNode

    init(node: DirNode) {
        id = node.path
        name = node.name
        category = node.category
        categoryName = node.category.displayName
        logicalBytes = node.logicalBytes
        physicalBytes = node.physicalBytes
        modified = node.modifiedDate ?? .distantPast
        created = node.createdDate ?? .distantPast
        isDir = node.isDir
        self.node = node
    }

    static func == (lhs: MatrixRow, rhs: MatrixRow) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// Color-coded sortable table: size, dates, category, name; search and category filter;
/// Spacebar Quick Look; Reveal / Open / Open With… / Stage per row.
struct SortableMatrixView: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @Environment(FileOpenHelper.self) private var fileOpener
    let node: DirNode
    let onDrill: (DirNode) -> Void
    let onSelect: (DirNode) -> Void

    @State private var sortOrder: [KeyPathComparator<MatrixRow>] = [KeyPathComparator(\MatrixRow.physicalBytes, order: .reverse)]
    @State private var selection: Set<MatrixRow.ID> = []
    @State private var searchText = ""
    @State private var categoryFilter: NodeCategory?
    @State private var includeDescendants = false

    var body: some View {
        let rows = filteredRows
        VStack(spacing: 0) {
            filterBar(count: rows.count)
            Divider()
            Table(rows, selection: $selection, sortOrder: $sortOrder) {
                TableColumn("Name", value: \.name) { row in
                    HStack(spacing: 6) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(themeManager.categoryColor(row.category))
                            .frame(width: 4, height: 16)
                        Image(systemName: row.isDir ? "folder.fill" : "doc")
                            .foregroundStyle(row.isDir ? themeManager.categoryColor(row.category) : .secondary)
                        Text(row.name).lineLimit(1)
                        if row.node.isSymlink {
                            Image(systemName: "arrow.turn.up.right").foregroundStyle(.secondary).help("Symbolic link")
                        }
                    }
                    .help(row.id)
                }
                .width(min: 180, ideal: 280)

                TableColumn("Category", value: \.categoryName) { row in
                    Text(row.categoryName)
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(themeManager.categoryColor(row.category).opacity(0.18)))
                }
                .width(min: 90, ideal: 120)

                TableColumn("Logical Size", value: \.logicalBytes) { row in
                    Text(ByteText.format(row.logicalBytes)).monospacedDigit()
                }
                .width(min: 80, ideal: 95)

                TableColumn("Physical Size", value: \.physicalBytes) { row in
                    SizeCell(row: row, parentBytes: max(1, node.physicalBytes))
                }
                .width(min: 110, ideal: 140)

                TableColumn("Last Modified", value: \.modified) { row in
                    DateCell(date: row.modified)
                }
                .width(min: 100, ideal: 130)

                TableColumn("Created", value: \.created) { row in
                    DateCell(date: row.created)
                }
                .width(min: 100, ideal: 130)

                TableColumn("") { row in
                    FileActionButtons(
                        path: row.id,
                        category: row.category,
                        bytes: row.physicalBytes,
                        label: row.name,
                        compact: true
                    )
                }
                .width(min: 120, ideal: 130)
            }
            .contextMenu(forSelectionType: MatrixRow.ID.self) { ids in
                contextMenu(for: ids)
            } primaryAction: { ids in
                guard let row = rows.first(where: { ids.contains($0.id) }) else { return }
                if row.isDir && !row.node.children.isEmpty {
                    onDrill(row.node)
                } else {
                    fileOpener.openWithDefaultApp(row.id, category: row.category)
                }
            }
            .onKeyPress(.space) {
                let urls = selectedURLs(in: rows)
                guard !urls.isEmpty else { return .ignored }
                QuickLookCoordinator.shared.toggle(urls: urls)
                return .handled
            }
            .onChange(of: selection) { _, newSelection in
                if let row = rows.first(where: { newSelection.contains($0.id) }) {
                    onSelect(row.node)
                }
                QuickLookCoordinator.shared.updateIfVisible(urls: selectedURLs(in: rows))
            }
            .background(QuickLookBridge())
        }
        .onChange(of: node.path) { _, _ in selection = [] }
    }

    // MARK: Rows

    private var allRows: [MatrixRow] {
        let nodes = includeDescendants ? node.descendants(maxDepth: 4) : node.children
        return nodes.map(MatrixRow.init(node:))
    }

    private var filteredRows: [MatrixRow] {
        let query = searchText.trimmingCharacters(in: .whitespaces).lowercased()
        return allRows
            .filter { categoryFilter == nil || $0.category == categoryFilter }
            .filter { query.isEmpty || $0.name.lowercased().contains(query) || $0.id.lowercased().contains(query) }
            .sorted(using: sortOrder)
    }

    private func selectedURLs(in rows: [MatrixRow]) -> [URL] {
        rows.filter { selection.contains($0.id) }.map { URL(fileURLWithPath: $0.id) }
    }

    // MARK: Filter bar

    private func filterBar(count: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("Filter by name or path", text: $searchText)
                .textFieldStyle(.plain)
                .frame(minWidth: 160)
            Divider().frame(height: 16)
            Picker("Category", selection: $categoryFilter) {
                Text("All Categories").tag(NodeCategory?.none)
                Divider()
                ForEach(NodeCategory.allCases, id: \.self) { category in
                    Label {
                        Text(category.displayName)
                    } icon: {
                        Image(systemName: "circle.fill").foregroundStyle(themeManager.categoryColor(category))
                    }
                    .tag(NodeCategory?.some(category))
                }
            }
            .fixedSize()
            Toggle("Include subfolders", isOn: $includeDescendants)
                .toggleStyle(.checkbox)
                .help("Show items up to four levels below this folder")
            Spacer()
            Text("\(count) items")
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Text("Space: Quick Look")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    // MARK: Context menu

    @ViewBuilder
    private func contextMenu(for ids: Set<MatrixRow.ID>) -> some View {
        let rows = filteredRows.filter { ids.contains($0.id) }
        if let first = rows.first {
            Button("Quick Look") { QuickLookCoordinator.shared.show(urls: rows.map { URL(fileURLWithPath: $0.id) }) }
            Button("Reveal in Finder") { fileOpener.revealInFinder(first.id) }
            Button("Open") { fileOpener.openWithDefaultApp(first.id, category: first.category) }
            OpenWithMenu(path: first.id)
            if first.isDir && !first.node.children.isEmpty {
                Button("Drill Into \(first.name)") { onDrill(first.node) }
            }
            Divider()
            Button("Stage \(rows.count == 1 ? first.name : "\(rows.count) items") to \(themeManager.copy.collectorTitle)") {
                for row in rows {
                    appState.stageToCollector(path: row.id, bytes: row.physicalBytes, label: row.name, category: row.category)
                }
            }
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(rows.map(\.id).joined(separator: "\n"), forType: .string)
            }
        }
    }
}

private struct SizeCell: View {
    @Environment(ThemeManager.self) private var themeManager
    let row: MatrixRow
    let parentBytes: UInt64

    var body: some View {
        HStack(spacing: 6) {
            GeometryReader { proxy in
                Capsule()
                    .fill(themeManager.categoryColor(row.category).opacity(0.7))
                    .frame(width: max(2, proxy.size.width * min(1, CGFloat(Double(row.physicalBytes) / Double(parentBytes)))))
                    .frame(maxHeight: .infinity, alignment: .center)
            }
            .frame(width: 36, height: 6)
            Text(ByteText.format(row.physicalBytes)).monospacedDigit()
        }
    }
}

private struct DateCell: View {
    let date: Date

    var body: some View {
        if date == .distantPast {
            Text("—").foregroundStyle(.tertiary)
        } else {
            Text(date, format: .dateTime.year().month(.abbreviated).day())
                .foregroundStyle(.secondary)
        }
    }
}
