import CleanTreeKit
import SwiftUI

/// Level 1 (Simple): drive health rings, reclaimable hero card, persona-ordered Top Safe Wins.
struct OverviewSimpleView: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                heroCard
                if !appState.volumes.isEmpty {
                    DriveHealthShowcaseView(
                        volumes: appState.volumes,
                        theme: themeManager.activeTheme,
                        onSelectVolume: { volume in
                            Task { await appState.focusAndScanRoot(volume.mountPoint) }
                        }
                    )
                }
                if let summary = appState.activeScanSummary {
                    CategoryBreakdownBar(summary: summary)
                }
                if let root = appState.chartRoot {
                    LargestFoldersCard(root: root)
                }
                safeWins
            }
            .padding(24)
            .frame(maxWidth: 1100, alignment: .leading)
        }
    }

    // MARK: Hero

    private var heroCard: some View {
        let wins = appState.topSafeWins
        let safeWinsList = wins.filter { $0.safety == .safe }
        let safeBytes = safeWinsList.reduce(0) { $0 &+ $1.bytes }
        let reviewBytes = wins.filter { $0.safety != .safe }.reduce(0) { $0 &+ $1.bytes }
        return HStack(alignment: .center, spacing: 20) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Safe to clean")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.secondary)
                HStack(alignment: .firstTextBaseline, spacing: 14) {
                    Text(ByteText.gigabytes(safeBytes))
                        .font(.system(size: 44, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(themeManager.accentColor)
                        .contentTransition(.numericText())
                    if reviewBytes > 0 {
                        Text("+ \(ByteText.format(reviewBytes)) needs review")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                Text(heroSubtitle(winCount: wins.count, hasSafeWins: !safeWinsList.isEmpty))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            VStack(alignment: .trailing, spacing: 8) {
                if appState.activeScanSummary == nil {
                    Button {
                        appState.presentSetupWizard()
                    } label: {
                        Label("Setup & Guided Tour…", systemImage: "wand.and.stars")
                    }
                    .buttonStyle(.borderedProminent)
                }
                Button {
                    Task { await appState.runScan() }
                } label: {
                    Label {
                        Text(appState.activeScanSummary == nil ? themeManager.copy.verbScan : "\(themeManager.copy.verbScan) Again")
                    } icon: {
                        ThemedIcon(.scan)
                    }
                }
                .buttonStyle(.bordered)
                .disabled(appState.isScanning)

                if !safeWinsList.isEmpty {
                    Button {
                        let staged = safeWinsList.reduce(0) { $0 + appState.stageToCollector(win: $1) }
                        appState.statusMessage = "Staged \(staged) safe items in \(themeManager.copy.collectorTitle)."
                        appState.isCollectorPresented = true
                    } label: {
                        Label("Stage all safe wins", systemImage: "tray.and.arrow.down.fill")
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(22)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(themeManager.color(\.surfaceSecondary).opacity(0.7))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(themeManager.accentColor.opacity(0.25))
        )
    }

    private func heroSubtitle(winCount: Int, hasSafeWins: Bool) -> String {
        if appState.isScanning { return "Scanning…" }
        if appState.isAnalyzing { return "Looking for duplicates and finished worktrees…" }
        if appState.activeScanSummary == nil { return "Run a scan to find space you can safely reclaim." }
        if winCount == 0 { return "No safe wins found in the scanned folders." }
        let suffix = hasSafeWins ? " · Trash stays recoverable until emptied." : ""
        return "\(winCount) groups, tailored for \(appState.workerProfile.displayName)\(suffix)"
    }

    // MARK: Safe wins

    private var safeWins: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Top Safe Wins").font(.title3.weight(.semibold))
                Text("for \(appState.workerProfile.displayName)")
                    .foregroundStyle(.secondary)
                Spacer()
                WorkerProfilePill()
            }
            let wins = appState.topSafeWins
            if wins.isEmpty {
                ContentUnavailableView {
                    Label("No wins yet", systemImage: "sparkles")
                } description: {
                    Text(appState.activeScanSummary == nil
                         ? "\(themeManager.copy.verbScan) your folders to see persona-ranked cleanups."
                         : "Nothing safe to reclaim in the scanned roots. Try adding more scan roots.")
                }
                .frame(maxWidth: .infinity, minHeight: 180)
            } else {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 14)], spacing: 14) {
                    ForEach(wins) { win in
                        SafeWinCard(win: win)
                    }
                }
            }
        }
    }
}

// MARK: - Components

/// Largest folders under the chart root as proportional bars; a click opens the Explorer there.
private struct LargestFoldersCard: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    let root: DirNode

    /// Top folders: the root's children, or each scan root's children when several are grouped.
    private var folders: [DirNode] {
        let candidates = root.path.isEmpty ? root.children.flatMap { $0.children.isEmpty ? [$0] : $0.children } : root.children
        return Array(candidates.filter(\.isDir).sorted { $0.physicalBytes > $1.physicalBytes }.prefix(10))
    }

    var body: some View {
        let items = folders
        let largest = items.first?.physicalBytes ?? 0
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Largest Folders").font(.title3.weight(.semibold))
                Text("click to explore").foregroundStyle(.secondary)
                Spacer()
                Button {
                    appState.selectedSection = .explorer
                } label: {
                    Label("Open Explorer", systemImage: "square.grid.3x3.square")
                }
                .buttonStyle(.borderless)
            }
            if items.isEmpty {
                Text("No folders in the scanned roots yet.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            ForEach(items) { folder in
                Button {
                    Task { await appState.focusAndScanRoot(folder.path) }
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(themeManager.categoryColor(folder.category))
                            .frame(width: 18)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(folder.name).lineLimit(1).truncationMode(.middle)
                            Text(subtitle(for: folder))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .frame(width: 210, alignment: .leading)
                        ProportionBar(
                            fraction: FolderBreakdownLogic.fraction(folder.physicalBytes, of: largest),
                            tint: themeManager.categoryColor(folder.category),
                            height: 10
                        )
                        Text(ByteText.format(folder.physicalBytes))
                            .font(.callout.monospacedDigit().weight(.medium))
                            .frame(width: 80, alignment: .trailing)
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Explore \((folder.path as NSString).abbreviatingWithTildeInPath)")
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(themeManager.color(\.surfaceSecondary).opacity(0.45))
        )
    }

    private func subtitle(for folder: DirNode) -> String {
        var parts = [(folder.path as NSString).deletingLastPathComponent.replacingOccurrences(of: NSHomeDirectory(), with: "~")]
        if let modified = folder.modifiedDate {
            parts.append("modified \(modified.formatted(.relative(presentation: .named)))")
        }
        return parts.joined(separator: " · ")
    }
}

/// macOS Storage-style stacked bar of category totals.
private struct CategoryBreakdownBar: View {
    @Environment(ThemeManager.self) private var themeManager
    let summary: ScanSummary

    private var entries: [(category: NodeCategory, bytes: UInt64)] {
        summary.categoryTotals
            .compactMap { key, value in NodeCategory(rawValue: key).map { ($0, value) } }
            .filter { $0.bytes > 0 }
            .sorted { $0.bytes > $1.bytes }
    }

    var body: some View {
        let total = max(1, entries.reduce(UInt64(0)) { $0 &+ $1.bytes })
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("What's in the scanned folders").font(.title3.weight(.semibold))
                Spacer()
                Text("\(ByteText.format(summary.totalPhysicalBytes)) on disk · \(summary.totalFiles) files")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            GeometryReader { proxy in
                HStack(spacing: 1) {
                    ForEach(entries, id: \.category) { entry in
                        Rectangle()
                            .fill(themeManager.categoryColor(entry.category))
                            .frame(width: max(2, proxy.size.width * CGFloat(Double(entry.bytes) / Double(total))))
                            .help("\(entry.category.displayName): \(ByteText.format(entry.bytes))")
                    }
                }
            }
            .frame(height: 16)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            FlowLegend(entries: entries)
        }
    }
}

private struct FlowLegend: View {
    @Environment(ThemeManager.self) private var themeManager
    let entries: [(category: NodeCategory, bytes: UInt64)]

    var body: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), alignment: .leading)], alignment: .leading, spacing: 4) {
            ForEach(entries, id: \.category) { entry in
                HStack(spacing: 6) {
                    Circle().fill(themeManager.categoryColor(entry.category)).frame(width: 8, height: 8)
                    Text(entry.category.displayName)
                    Text(ByteText.format(entry.bytes)).foregroundStyle(.secondary).monospacedDigit()
                }
                .font(.caption)
            }
        }
    }
}

private struct SafeWinCard: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @Environment(FileOpenHelper.self) private var fileOpener
    let win: SafeWin

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top) {
                Image(systemName: win.kind.symbol)
                    .font(.title2)
                    .foregroundStyle(themeManager.accentColor)
                    .frame(width: 30)
                VStack(alignment: .leading, spacing: 2) {
                    Text(win.title).font(.headline)
                    Text(win.detail).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                SafetyBadge(safety: win.safety)
            }
            Text(ByteText.format(win.bytes))
                .font(.system(.title, design: .rounded).weight(.semibold))
                .monospacedDigit()
            if let path = win.primaryPath {
                Text((path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            HStack(spacing: 8) {
                Button {
                    let count = appState.stageToCollector(win: win)
                    appState.statusMessage = count > 0
                        ? "Staged \(count) items in \(themeManager.copy.collectorTitle)."
                        : "Already staged."
                } label: {
                    Label(stageTitle, systemImage: "tray.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .disabled(allStaged)

                if let path = win.primaryPath {
                    Button {
                        fileOpener.revealInFinder(path)
                    } label: {
                        Label("Reveal", systemImage: "folder")
                    }
                    .help("Reveal in Finder")
                    Button {
                        fileOpener.openWithDefaultApp(path)
                    } label: {
                        Label("Open", systemImage: "arrow.up.forward.app")
                    }
                    .help("Open with the default app")
                }
            }
            .controlSize(.small)
            .labelStyle(.titleAndIcon)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.background)
                .shadow(color: .black.opacity(0.06), radius: 6, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.separator)
        )
    }

    private var allStaged: Bool {
        win.paths.allSatisfy { appState.isStaged(path: $0) }
    }

    private var stageTitle: String {
        allStaged ? "Staged" : win.kind == .mergedWorktrees ? themeManager.copy.verbPruneWorktree
            : win.kind == .mediaOffload ? themeManager.copy.verbOffload
            : win.kind == .exactDuplicates ? themeManager.copy.verbDedup
            : themeManager.copy.verbCleanBloat
    }
}

struct SafetyBadge: View {
    @Environment(ThemeManager.self) private var themeManager
    let safety: SafetyRating

    var body: some View {
        Text(safety.rawValue.capitalized)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.15)))
            .foregroundStyle(color)
    }

    private var color: Color {
        switch safety {
        case .safe: return themeManager.color(\.synced)
        case .review: return themeManager.color(\.warning)
        case .caution: return themeManager.color(\.danger)
        }
    }
}
