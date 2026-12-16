import AppKit
import CleanTreeKit
import SwiftUI

// MARK: - Internal Shared Workflow UI Helpers (2B-scoped, zero collision with 2A)

enum WorkflowTone: Sendable, Hashable {
    case accent
    case synced
    case warning
    case danger
    case gitBranch
    case dock
    case worktree
    case muted
}

enum WorkflowColors {
    static func defaultPreviewThemePalette(isDark: Bool = false) -> ThemePalette {
        WorkflowThemeDefaults.palette(for: WorkflowThemeDefaults.orchardThemePack, isDark: isDark)
    }

    static func parseHex(_ hex: String, fallback: Color = .accentColor) -> Color {
        let cleaned = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            return fallback
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    static func color(for tone: WorkflowTone, palette: ThemePalette) -> Color {
        switch tone {
        case .accent: return parseHex(palette.accent)
        case .synced: return parseHex(palette.synced)
        case .warning: return parseHex(palette.warning)
        case .danger: return parseHex(palette.danger)
        case .gitBranch: return parseHex(palette.gitBranch)
        case .dock: return parseHex(palette.dockAccent)
        case .worktree: return parseHex(palette.worktree)
        case .muted: return .secondary
        }
    }
}

enum WorkflowBytes {
    static func format(_ bytes: UInt64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useBytes, .useKB, .useMB, .useGB, .useTB]
        formatter.countStyle = .file
        formatter.includesUnit = true
        return formatter.string(fromByteCount: Int64(min(bytes, UInt64(Int64.max))))
    }

    static func shortHash(_ hash: String, length: Int = 12) -> String {
        if hash.count <= length {
            return hash
        }
        return String(hash.prefix(length)) + "…"
    }
}

@MainActor
enum WorkflowWorkspace {
    static func revealInFinder(_ path: String) {
        let url = URL(fileURLWithPath: path)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    static func openWithDefaultApp(_ path: String) {
        FileOpenHelper().openWithDefaultApp(path)
    }

    static func open(_ path: String, withApplicationAt appURL: URL) {
        let targetURL = URL(fileURLWithPath: path)
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([targetURL], withApplicationAt: appURL, configuration: config)
    }

    static func openWithApplications(for path: String) -> [URL] {
        let targetURL = URL(fileURLWithPath: path)
        var urls = NSWorkspace.shared.urlsForApplications(toOpen: targetURL)
        let extraCandidates = [
            "/Applications/T3 Code.app",
            "/Applications/Cursor.app",
            "/Applications/Visual Studio Code.app",
            "/Applications/Zed.app",
            "/Applications/Xcode.app",
            "/System/Applications/Utilities/Terminal.app"
        ]
        var seenPaths = Set(urls.map(\.path))
        for candidate in extraCandidates where FileManager.default.fileExists(atPath: candidate) {
            if seenPaths.insert(candidate).inserted {
                urls.append(URL(fileURLWithPath: candidate))
            }
        }
        return urls
    }

    static func openDiskUtility() {
        let url = URL(fileURLWithPath: "/System/Applications/Utilities/Disk Utility.app")
        if FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.openApplication(at: url, configuration: .init())
        } else if let resolved = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.DiskUtility") {
            NSWorkspace.shared.openApplication(at: resolved, configuration: .init())
        }
    }

    static func chooseDirectory(prompt: String = "Choose Folder", initialPath: String? = nil) -> String? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.prompt = prompt
        if let initialPath, !initialPath.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: initialPath)
        }
        return panel.runModal() == .OK ? panel.url?.path : nil
    }
}

struct WorkflowPill: View {
    let text: String
    var systemImage: String? = nil
    let color: Color

    var body: some View {
        HStack(spacing: 4) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption2.weight(.semibold))
            }
            Text(text)
                .font(.caption2.weight(.semibold))
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .foregroundStyle(color)
        .background(color.opacity(0.14), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.28), lineWidth: 0.75))
    }
}

struct WorkflowFileActionControls: View {
    let path: String
    var compact: Bool = true

    var body: some View {
        HStack(spacing: 4) {
            Button {
                WorkflowWorkspace.revealInFinder(path)
            } label: {
                if compact {
                    Image(systemName: "folder")
                } else {
                    Label("Reveal in Finder", systemImage: "folder")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Reveal in Finder: \(path)")

            Button {
                WorkflowWorkspace.openWithDefaultApp(path)
            } label: {
                if compact {
                    Image(systemName: "arrow.up.forward.app")
                } else {
                    Label("Open", systemImage: "arrow.up.forward.app")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Open with Default App")

            Menu {
                Button {
                    WorkflowWorkspace.revealInFinder(path)
                } label: {
                    Label("Reveal in Finder", systemImage: "folder")
                }
                Button {
                    WorkflowWorkspace.openWithDefaultApp(path)
                } label: {
                    Label("Open with Default App", systemImage: "arrow.up.forward.app")
                }
                Divider()
                let apps = WorkflowWorkspace.openWithApplications(for: path)
                if apps.isEmpty {
                    Text("No compatible apps found")
                } else {
                    ForEach(apps, id: \.path) { appURL in
                        Button(appURL.deletingPathExtension().lastPathComponent) {
                            WorkflowWorkspace.open(path, withApplicationAt: appURL)
                        }
                    }
                }
            } label: {
                if compact {
                    Image(systemName: "ellipsis.circle")
                } else {
                    Label("Open With…", systemImage: "ellipsis.circle")
                }
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
            .help("Open With…")
        }
    }
}

// MARK: - Pure Testable Logic for Git Command Center

struct GitDiskSegment: Identifiable, Sendable, Hashable {
    let id: String
    let label: String
    let bytes: UInt64
    let fraction: Double
    let isMain: Bool
    let agentBadge: String?
    let verdict: WorktreeVerdict
}

enum GitCommandCenterFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case safeToPrune = "Safe to Prune"
    case pushFirst = "Push First"
    case dirty = "Dirty Uncommitted"
    case duplicateClones = "Duplicate Clones"

    var id: String { rawValue }
}

enum GitCommandCenterLogic {
    static func verdictPriority(_ verdict: WorktreeVerdict) -> Int {
        switch verdict {
        case .activeMain: return 0
        case .dirtyUncommitted: return 1
        case .pushFirst: return 2
        case .safeToPrune: return 3
        }
    }

    static func sortedWorktrees(_ worktrees: [WorktreeInfo]) -> [WorktreeInfo] {
        worktrees.sorted { lhs, rhs in
            let pL = verdictPriority(lhs.verdict)
            let pR = verdictPriority(rhs.verdict)
            if pL != pR { return pL < pR }
            if lhs.logicalBytes != rhs.logicalBytes { return lhs.logicalBytes > rhs.logicalBytes }
            return lhs.path < rhs.path
        }
    }

    static func verdictBadgeSpec(_ verdict: WorktreeVerdict) -> (title: String, icon: String, tone: WorkflowTone) {
        switch verdict {
        case .safeToPrune:
            return ("Safe to Prune", "scissors", .synced)
        case .pushFirst:
            return ("Push First", "arrow.up.circle.fill", .warning)
        case .dirtyUncommitted:
            return ("Dirty Uncommitted", "exclamationmark.triangle.fill", .danger)
        case .activeMain:
            return ("Active Main", "checkmark.seal.fill", .accent)
        }
    }

    static func agentBadgeLabel(_ agentSource: String?) -> String? {
        guard let raw = agentSource?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lowered = raw.lowercased()
        if lowered.contains("t3") { return "T3" }
        if lowered.contains("claude") { return "Claude" }
        if lowered.contains("codex") { return "Codex" }
        if lowered.contains("cursor") { return "Cursor" }
        return raw.capitalized
    }

    static func syncPillTexts(for worktree: WorktreeInfo) -> [String] {
        var pills: [String] = []
        if worktree.uncommittedCount > 0 {
            pills.append("\(worktree.uncommittedCount) uncommitted")
        }
        if worktree.aheadOfOrigin > 0 {
            let remoteLabel = worktree.hasGithubRemote ? "GitHub" : "origin"
            pills.append("\(worktree.aheadOfOrigin) unpushed to \(remoteLabel)")
        }
        if worktree.behindOfOrigin > 0 {
            let remoteLabel = worktree.hasGithubRemote ? "GitHub" : "origin"
            pills.append("\(worktree.behindOfOrigin) behind \(remoteLabel)")
        }
        if worktree.aheadOfMain > 0 {
            pills.append("\(worktree.aheadOfMain) ahead of main")
        }
        if worktree.behindOfMain > 0 {
            pills.append("\(worktree.behindOfMain) behind main")
        }
        if let prState = worktree.githubPrState, !prState.isEmpty {
            if let prNumber = worktree.githubPrNumber {
                pills.append("PR #\(prNumber) (\(prState.uppercased()))")
            } else {
                pills.append("PR \(prState.uppercased())")
            }
        }
        if pills.isEmpty && !worktree.isDirty {
            pills.append("In sync")
        }
        return pills
    }

    static func hasDuplicateClones(_ family: RepoFamily) -> Bool {
        !family.duplicateClonePaths.isEmpty
    }

    static func diskSegments(for family: RepoFamily) -> [GitDiskSegment] {
        let sorted = sortedWorktrees(family.worktrees)
        let total = max(sorted.reduce(UInt64(0)) { $0 + $1.logicalBytes }, 1)
        return sorted.map { wt in
            GitDiskSegment(
                id: wt.path,
                label: wt.isMain ? "Main (\(wt.branch ?? family.defaultBranch))" : (wt.branch ?? URL(fileURLWithPath: wt.path).lastPathComponent),
                bytes: wt.logicalBytes,
                fraction: Double(wt.logicalBytes) / Double(total),
                isMain: wt.isMain,
                agentBadge: agentBadgeLabel(wt.agentSource),
                verdict: wt.verdict
            )
        }
    }

    static func profileHygieneHeadline(
        for profile: WorkerProfile,
        recommendation: GitHygieneRecommendation?
    ) -> String {
        if let rec = recommendation, !rec.summary.isEmpty {
            return rec.summary
        }
        switch profile {
        case .knowledgeWorker:
            return "Knowledge Worker: keep photos, videos, and large PDFs out of Git history so backups stay fast and tiny."
        case .mediaMarketing:
            return "Media & Marketing: exclude Premiere caches, render previews, and raw footage from Git commits."
        case .softwareDeveloper:
            return "Software Developer: keep dependency folders (node_modules, target, .venv) out of Git and prune merged worktrees."
        }
    }

    static func mediaOffloadCollectorItems(
        for recommendation: GitHygieneRecommendation
    ) -> [CollectorItem] {
        guard let offloadDir = recommendation.suggestedMediaOffloadDir, !offloadDir.isEmpty else {
            return []
        }
        let repoPrefix = recommendation.repoPath.hasSuffix("/")
            ? recommendation.repoPath
            : recommendation.repoPath + "/"
        let count = UInt64(max(recommendation.heavyBinaryPaths.count, 1))
        let perFileEstimate = recommendation.heavyBinaryBytes / count
        var usedDestinations: Set<String> = []
        return recommendation.heavyBinaryPaths.enumerated().map { idx, path in
            let relPath: String
            if path.hasPrefix(repoPrefix) {
                relPath = String(path.dropFirst(repoPrefix.count))
            } else {
                relPath = URL(fileURLWithPath: path).lastPathComponent
            }
            let baseDest = URL(fileURLWithPath: offloadDir).appendingPathComponent(relPath).path
            var finalDest = baseDest
            if !usedDestinations.insert(finalDest).inserted {
                let ext = URL(fileURLWithPath: baseDest).pathExtension
                let stem = URL(fileURLWithPath: baseDest).deletingPathExtension().path
                finalDest = ext.isEmpty ? "\(stem)-\(idx + 1)" : "\(stem)-\(idx + 1).\(ext)"
                usedDestinations.insert(finalDest)
            }
            return CollectorItem(
                action: .verifiedMove,
                sourcePath: path,
                destinationPath: finalDest,
                estimatedBytes: perFileEstimate,
                label: "Offload media: \(relPath)",
                category: .media
            )
        }
    }

    static func filteredFamilies(
        _ families: [RepoFamily],
        filter: GitCommandCenterFilter,
        query: String
    ) -> [RepoFamily] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return families.filter { family in
            let matchesQuery: Bool
            if trimmed.isEmpty {
                matchesQuery = true
            } else {
                matchesQuery = family.displayName.lowercased().contains(trimmed)
                    || (family.remoteUrl?.lowercased().contains(trimmed) ?? false)
                    || family.worktrees.contains {
                        $0.path.lowercased().contains(trimmed)
                            || ($0.branch?.lowercased().contains(trimmed) ?? false)
                    }
                    || family.duplicateClonePaths.contains { $0.lowercased().contains(trimmed) }
            }
            guard matchesQuery else { return false }
            switch filter {
            case .all:
                return true
            case .safeToPrune:
                return family.worktrees.contains { $0.verdict == .safeToPrune }
            case .pushFirst:
                return family.worktrees.contains { $0.verdict == .pushFirst }
            case .dirty:
                return family.worktrees.contains { $0.verdict == .dirtyUncommitted }
            case .duplicateClones:
                return hasDuplicateClones(family)
            }
        }
    }
}

// MARK: - Git Command Center View

public struct GitCommandCenterView: View {
    public let report: GitDiscoverReport?
    public let volumes: [VolumeInfo]
    public let theme: ThemePack
    public let activeProfile: WorkerProfile
    public let hygieneRecommendations: [String: GitHygieneRecommendation]
    public let isLoading: Bool

    public let onRefresh: @Sendable (Bool) async -> Void
    public let onStage: @MainActor @Sendable (CollectorItem) -> Void
    public let onAnalyzeHygiene: @Sendable (String, WorkerProfile) async -> GitHygieneRecommendation?
    public let onApplyGitignore: @Sendable (GitApplyGitignoreRequest) async -> GitApplyGitignoreResult?
    public let onForkItPreview: @Sendable (ForkItRequest) async -> Result<ForkItResult, Error>
    public let onForkItExecute: @Sendable (ForkItRequest) async -> Result<ForkItResult, Error>
    public let onSelectProfile: (@MainActor @Sendable (WorkerProfile) -> Void)?
    /// Roots of the current discovery; nil means the daemon's smart dev & agent roots.
    public let scopeRoots: [String]?
    public let scanRoots: [String]
    public let pinnedRoots: [String]
    /// Discover Git trees in a scope; nil means all dev & agent roots.
    public let onDiscoverScope: @Sendable ([String]?) async -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var filter: GitCommandCenterFilter = .all
    @State private var searchQuery: String = ""
    @State private var showForkItSheet: Bool = false
    @State private var localHygieneCache: [String: GitHygieneRecommendation] = [:]
    @State private var analyzingRepos: Set<String> = []
    @State private var statusBanner: String?
    @State private var gitignorePreviewItem: GitignorePreviewItem?

    public init(
        report: GitDiscoverReport?,
        volumes: [VolumeInfo] = [],
        theme: ThemePack = WorkflowThemeDefaults.orchardThemePack,
        activeProfile: WorkerProfile = .softwareDeveloper,
        hygieneRecommendations: [String: GitHygieneRecommendation] = [:],
        isLoading: Bool = false,
        onRefresh: @escaping @Sendable (Bool) async -> Void = { _ in },
        onStage: @escaping @MainActor @Sendable (CollectorItem) -> Void = { _ in },
        onAnalyzeHygiene: @escaping @Sendable (String, WorkerProfile) async -> GitHygieneRecommendation? = { _, _ in nil },
        onApplyGitignore: @escaping @Sendable (GitApplyGitignoreRequest) async -> GitApplyGitignoreResult? = { _ in nil },
        onForkItPreview: @escaping @Sendable (ForkItRequest) async -> Result<ForkItResult, Error> = { _ in .failure(CancellationError()) },
        onForkItExecute: @escaping @Sendable (ForkItRequest) async -> Result<ForkItResult, Error> = { _ in .failure(CancellationError()) },
        onSelectProfile: (@MainActor @Sendable (WorkerProfile) -> Void)? = nil,
        scopeRoots: [String]? = nil,
        scanRoots: [String] = [],
        pinnedRoots: [String] = [],
        onDiscoverScope: (@Sendable ([String]?) async -> Void)? = nil
    ) {
        self.scopeRoots = scopeRoots
        self.scanRoots = scanRoots
        self.pinnedRoots = pinnedRoots
        self.onDiscoverScope = onDiscoverScope ?? { _ in await onRefresh(false) }
        self.report = report
        self.volumes = volumes
        self.theme = theme
        self.activeProfile = activeProfile
        self.hygieneRecommendations = hygieneRecommendations
        self.isLoading = isLoading
        self.onRefresh = onRefresh
        self.onStage = onStage
        self.onAnalyzeHygiene = onAnalyzeHygiene
        self.onApplyGitignore = onApplyGitignore
        self.onForkItPreview = onForkItPreview
        self.onForkItExecute = onForkItExecute
        self.onSelectProfile = onSelectProfile
    }

    private var palette: ThemePalette {
        WorkflowThemeDefaults.palette(for: theme, isDark: colorScheme == .dark)
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerToolbar
            Divider()

            if let statusBanner {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle.fill")
                        .foregroundStyle(WorkflowColors.parseHex(palette.accent))
                    Text(statusBanner)
                        .font(.callout)
                    Spacer()
                    Button("Dismiss") { self.statusBanner = nil }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(WorkflowColors.parseHex(palette.accent).opacity(0.1))
                Divider()
            }

            if isLoading && report == nil {
                ProgressView("Discovering Git repositories & worktrees…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let report {
                let families = GitCommandCenterLogic.filteredFamilies(
                    report.families,
                    filter: filter,
                    query: searchQuery
                )
                if families.isEmpty {
                    ContentUnavailableView(
                        "No Matching Repositories",
                        systemImage: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.gitTree, fallback: "arrow.triangle.branch"),
                        description: Text("Adjust your search or filter, or click Refresh to scan your workspaces.")
                    )
                } else {
                    ScrollView {
                        LazyVStack(spacing: 14) {
                            summaryMetricsRow(report)
                            ForEach(families) { family in
                                repoFamilyCard(family)
                            }
                        }
                        .padding(16)
                    }
                }
            } else {
                ContentUnavailableView {
                    Label("Git & Worktree Command Center", systemImage: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.gitTree, fallback: "arrow.triangle.branch"))
                } description: {
                    Text("Discover main repos, AI agent worktrees (T3, Claude, Codex, Cursor), duplicate clones, and profile-aware hygiene across ~/Personal, ~/Projects, ~/Developer and connected drives.")
                } actions: {
                    Button {
                        Task { await onDiscoverScope(nil) }
                    } label: {
                        Label("Discover Git Trees", systemImage: "sparkle.magnifyingglass")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(WorkflowColors.parseHex(palette.accent))
                    .disabled(isLoading)
                }
            }
        }
        .task {
            if report == nil && !isLoading {
                await onDiscoverScope(nil)
            }
        }
        .sheet(isPresented: $showForkItSheet) {
            ForkItSheetView(
                volumes: volumes,
                theme: theme,
                defaultProfile: activeProfile,
                onPreview: onForkItPreview,
                onExecute: onForkItExecute,
                onClose: { showForkItSheet = false }
            )
            .frame(minWidth: 660, minHeight: 560)
        }
        .sheet(item: $gitignorePreviewItem) { item in
            gitignorePreviewSheet(item.result)
        }
    }

    // MARK: - Header & Filters

    private var headerToolbar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.gitTree, fallback: "arrow.triangle.branch"))
                    .font(.title2)
                    .foregroundStyle(WorkflowColors.parseHex(palette.gitBranch))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Git & Worktree Command Center")
                        .font(.title3.weight(.semibold))
                    Text("Profile: \(activeProfile.displayName)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if let onSelectProfile {
                    Picker("Profile", selection: Binding(
                        get: { activeProfile },
                        set: { onSelectProfile($0) }
                    )) {
                        ForEach(WorkerProfile.allCases, id: \.self) { profile in
                            Text(profile.displayName).tag(profile)
                        }
                    }
                    .pickerStyle(.menu)
                    .frame(width: 170)
                }

                Button {
                    showForkItSheet = true
                } label: {
                    Label(
                        theme.copy.verbForkit,
                        systemImage: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.forkit, fallback: "fork.knife.circle.fill")
                    )
                }
                .buttonStyle(.borderedProminent)
                .tint(WorkflowColors.parseHex(palette.accent))

                Menu {
                    Button("Quick Local Refresh") {
                        Task { await onRefresh(false) }
                    }
                    Button("Refresh + GitHub PR Status") {
                        Task { await onRefresh(true) }
                    }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isLoading)
            }

            HStack(spacing: 10) {
                Picker("Filter", selection: $filter) {
                    ForEach(GitCommandCenterFilter.allCases) { f in
                        Text(f.rawValue).tag(f)
                    }
                }
                .pickerStyle(.segmented)

                TextField("Search repo, branch, or path…", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 240)
            }

            scopeStrip
        }
        .padding(14)
    }

    private var scopeLabel: String {
        guard let scopeRoots, !scopeRoots.isEmpty else { return "All Dev & Agent Roots" }
        let names = scopeRoots.map { ($0 as NSString).abbreviatingWithTildeInPath }
        return names.count <= 2 ? names.joined(separator: ", ") : "\(names[0]), \(names[1]) +\(names.count - 2)"
    }

    private var scopeStrip: some View {
        HStack(spacing: 8) {
            Image(systemName: "scope").foregroundStyle(.secondary)
            Text("Scope: \(scopeLabel)")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .help(scopeRoots == nil
                      ? "~/Personal, ~/Projects, ~/Developer, ~/.t3/worktrees, ~/.claude, ~/.codex, ~/.cursor/worktrees and /Volumes/*"
                      : (scopeRoots ?? []).joined(separator: "\n"))
            Spacer()
            Menu {
                Button("All Dev & Agent Roots") {
                    Task { await onDiscoverScope(nil) }
                }
                if !scanRoots.isEmpty {
                    Button("Current Scan Roots") {
                        Task { await onDiscoverScope(scanRoots) }
                    }
                }
                if !pinnedRoots.isEmpty {
                    Section("Pinned Roots") {
                        ForEach(pinnedRoots, id: \.self) { root in
                            Button((root as NSString).abbreviatingWithTildeInPath) {
                                Task { await onDiscoverScope([root]) }
                            }
                        }
                    }
                }
            } label: {
                Label("Discovery Scope", systemImage: "folder.badge.gearshape")
            }
            .menuIndicator(.visible)
            .fixedSize()
            .disabled(isLoading)
        }
    }

    private func summaryMetricsRow(_ report: GitDiscoverReport) -> some View {
        let dupFamilies = report.families.filter(GitCommandCenterLogic.hasDuplicateClones).count
        return HStack(spacing: 12) {
            metricTile(title: "Repo Families", value: "\(report.families.count)", icon: "folder.badge.gearshape", color: WorkflowColors.parseHex(palette.code))
            metricTile(title: "Total Repo Footprints", value: WorkflowBytes.format(report.totalRepoBytes), icon: "internaldrive", color: WorkflowColors.parseHex(palette.worktree))
            metricTile(title: "Safe to Prune", value: WorkflowBytes.format(report.totalPrunableBytes), icon: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.prune, fallback: "scissors"), color: WorkflowColors.parseHex(palette.synced))
            metricTile(title: "Duplicate-Clone Families", value: "\(dupFamilies)", icon: "exclamationmark.2", color: dupFamilies > 0 ? WorkflowColors.parseHex(palette.warning) : .secondary)
        }
    }

    private func metricTile(title: String, value: String, icon: String, color: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.title3)
                .foregroundStyle(color)
            VStack(alignment: .leading, spacing: 2) {
                Text(value)
                    .font(.headline.monospacedDigit())
                Text(title)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(12)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Repo Family Card

    private func repoFamilyCard(_ family: RepoFamily) -> some View {
        let mainPath = family.worktrees.first(where: \.isMain)?.path ?? family.worktrees.first?.path ?? ""
        let recommendation = localHygieneCache[mainPath] ?? hygieneRecommendations[mainPath]

        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text(family.displayName)
                            .font(.headline)
                        WorkflowPill(text: family.defaultBranch, systemImage: "arrow.triangle.branch", color: WorkflowColors.parseHex(palette.gitBranch))
                        WorkflowPill(text: "\(family.worktrees.count) checkout\(family.worktrees.count == 1 ? "" : "s")", color: WorkflowColors.parseHex(palette.worktree))
                    }
                    if let remote = family.remoteUrl, !remote.isEmpty {
                        Text(remote)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                Spacer()
                Text(WorkflowBytes.format(family.totalLogicalBytes))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                if !mainPath.isEmpty {
                    WorkflowFileActionControls(path: mainPath)
                }
            }

            // Proportional Segmented Disk Bar
            proportionalDiskBar(family)

            // Duplicate-Repo Radar Banner
            if GitCommandCenterLogic.hasDuplicateClones(family) {
                duplicateCloneBanner(family)
            }

            // Profile-Aware Git Hygiene Section
            if !mainPath.isEmpty {
                hygieneSection(repoPath: mainPath, recommendation: recommendation)
            }

            Divider()

            // Worktree Rows
            VStack(spacing: 8) {
                ForEach(GitCommandCenterLogic.sortedWorktrees(family.worktrees)) { worktree in
                    worktreeRow(family: family, worktree: worktree)
                }
            }
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.secondary.opacity(0.2), lineWidth: 1)
        )
    }

    private func proportionalDiskBar(_ family: RepoFamily) -> some View {
        let segments = GitCommandCenterLogic.diskSegments(for: family)
        return VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                HStack(spacing: 2) {
                    ForEach(segments) { seg in
                        let segColor: Color = seg.isMain
                            ? WorkflowColors.parseHex(palette.code)
                            : WorkflowColors.color(for: GitCommandCenterLogic.verdictBadgeSpec(seg.verdict).tone, palette: palette)
                        RoundedRectangle(cornerRadius: 4)
                            .fill(segColor)
                            .frame(width: max(6, geo.size.width * seg.fraction - 2))
                            .help("\(seg.label): \(WorkflowBytes.format(seg.bytes))")
                    }
                }
            }
            .frame(height: 10)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(segments) { seg in
                        let segColor: Color = seg.isMain
                            ? WorkflowColors.parseHex(palette.code)
                            : WorkflowColors.color(for: GitCommandCenterLogic.verdictBadgeSpec(seg.verdict).tone, palette: palette)
                        HStack(spacing: 4) {
                            Circle().fill(segColor).frame(width: 7, height: 7)
                            Text(seg.label)
                                .font(.caption2)
                                .lineLimit(1)
                            if let agent = seg.agentBadge {
                                WorkflowPill(text: agent, systemImage: "cpu", color: WorkflowColors.parseHex(palette.agentData))
                            }
                            Text(WorkflowBytes.format(seg.bytes))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func duplicateCloneBanner(_ family: RepoFamily) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .foregroundStyle(WorkflowColors.parseHex(palette.warning))
                Text("Duplicate-Repo Radar: \(family.duplicateClonePaths.count) separate clone\(family.duplicateClonePaths.count == 1 ? "" : "s") share this repository's history")
                    .font(.subheadline.weight(.semibold))
            }
            Text("These are standalone copies rather than linked Git worktrees, so each duplicates the full .git history and dependencies.")
                .font(.caption)
                .foregroundStyle(.secondary)

            ForEach(family.duplicateClonePaths, id: \.self) { dupPath in
                HStack(spacing: 8) {
                    Image(systemName: "doc.on.doc")
                        .font(.caption)
                        .foregroundStyle(WorkflowColors.parseHex(palette.warning))
                    Text(dupPath)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    WorkflowFileActionControls(path: dupPath)
                    Button("Stage Trash") {
                        let name = URL(fileURLWithPath: dupPath).lastPathComponent
                        onStage(CollectorItem(
                            action: .moveToTrash,
                            sourcePath: dupPath,
                            estimatedBytes: 0,
                            label: "Trash duplicate clone: \(name)",
                            category: .code
                        ))
                        statusBanner = "Staged duplicate clone \(name) to \(theme.copy.collectorTitle)."
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
        .padding(10)
        .background(WorkflowColors.parseHex(palette.warning).opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(WorkflowColors.parseHex(palette.warning).opacity(0.35), lineWidth: 1)
        )
    }

    private func hygieneSection(repoPath: String, recommendation: GitHygieneRecommendation?) -> some View {
        let isKnowledgeWarning = activeProfile == .knowledgeWorker && (recommendation?.heavyBinaryBytes ?? 0) > 0
        let accentColor = isKnowledgeWarning
            ? WorkflowColors.parseHex(palette.warning)
            : WorkflowColors.parseHex(palette.accent)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: isKnowledgeWarning ? "photo.badge.exclamationmark" : "sparkles")
                    .foregroundStyle(accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(activeProfile.displayName) Git Hygiene")
                        .font(.caption.weight(.semibold))
                    Text(GitCommandCenterLogic.profileHygieneHeadline(for: activeProfile, recommendation: recommendation))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if analyzingRepos.contains(repoPath) {
                    ProgressView().controlSize(.small)
                } else {
                    Button("Analyze Hygiene") {
                        analyzingRepos.insert(repoPath)
                        Task {
                            let rec = await onAnalyzeHygiene(repoPath, activeProfile)
                            analyzingRepos.remove(repoPath)
                            if let rec {
                                localHygieneCache[repoPath] = rec
                            }
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if let rec = recommendation {
                if rec.heavyBinaryBytes > 0 {
                    HStack(spacing: 8) {
                        WorkflowPill(
                            text: "\(rec.heavyBinaryPaths.count) heavy media/binary file\(rec.heavyBinaryPaths.count == 1 ? "" : "s") (\(WorkflowBytes.format(rec.heavyBinaryBytes)))",
                            systemImage: "photo.on.rectangle.angled",
                            color: WorkflowColors.parseHex(palette.warning)
                        )
                        Spacer()
                        Button {
                            let offloadItems = GitCommandCenterLogic.mediaOffloadCollectorItems(for: rec)
                            for item in offloadItems {
                                onStage(item)
                            }
                            Task {
                                let req = GitApplyGitignoreRequest(repoPath: repoPath, profile: activeProfile, dryRun: false)
                                let applied = await onApplyGitignore(req)
                                if let applied {
                                    statusBanner = "Staged \(offloadItems.count) media offload item(s) and updated \(applied.gitignorePath)."
                                } else {
                                    statusBanner = "Staged \(offloadItems.count) media offload item(s) to \(theme.copy.collectorTitle)."
                                }
                            }
                        } label: {
                            Label("Stage Media Offload + Update .gitignore", systemImage: "externaldrive.badge.plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(WorkflowColors.parseHex(palette.warning))
                        .controlSize(.small)
                    }
                } else if !rec.suggestedGitignoreEntries.isEmpty {
                    HStack {
                        Text("Suggested .gitignore additions: \(rec.suggestedGitignoreEntries.prefix(4).joined(separator: ", "))")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Preview .gitignore") {
                            Task {
                                let req = GitApplyGitignoreRequest(repoPath: repoPath, profile: activeProfile, dryRun: true)
                                if let res = await onApplyGitignore(req) {
                                    gitignorePreviewItem = GitignorePreviewItem(result: res)
                                }
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(10)
        .background(accentColor.opacity(0.07), in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Worktree Row

    private func worktreeRow(family: RepoFamily, worktree: WorktreeInfo) -> some View {
        let verdictSpec = GitCommandCenterLogic.verdictBadgeSpec(worktree.verdict)
        let verdictColor = WorkflowColors.color(for: verdictSpec.tone, palette: palette)
        let syncPills = GitCommandCenterLogic.syncPillTexts(for: worktree)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 8) {
                WorkflowPill(text: verdictSpec.title, systemImage: verdictSpec.icon, color: verdictColor)

                Text(worktree.branch ?? "detached HEAD")
                    .font(.subheadline.weight(.medium))

                if let agent = GitCommandCenterLogic.agentBadgeLabel(worktree.agentSource) {
                    WorkflowPill(text: agent, systemImage: "cpu", color: WorkflowColors.parseHex(palette.agentData))
                }

                Spacer()

                VStack(alignment: .trailing, spacing: 1) {
                    Text(WorkflowBytes.format(worktree.logicalBytes))
                        .font(.caption.weight(.semibold).monospacedDigit())
                    if worktree.regenerableBytes > 0 {
                        Text("\(WorkflowBytes.format(worktree.regenerableBytes)) cache")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                // One-Click Catch-Up Handoff Menu
                handoffMenu(family: family, worktree: worktree)

                if !worktree.isMain {
                    Button {
                        onStage(CollectorItem(
                            action: .pruneWorktree,
                            sourcePath: worktree.path,
                            estimatedBytes: worktree.logicalBytes,
                            label: "\(theme.copy.verbPruneWorktree): \(worktree.branch ?? URL(fileURLWithPath: worktree.path).lastPathComponent)",
                            category: .worktree
                        ))
                        statusBanner = "Staged worktree \(worktree.branch ?? worktree.path) to \(theme.copy.collectorTitle)."
                    } label: {
                        Label(theme.copy.verbPruneWorktree, systemImage: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.prune, fallback: "scissors"))
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                WorkflowFileActionControls(path: worktree.path)
            }

            HStack(spacing: 6) {
                Text(worktree.path)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
                ForEach(syncPills, id: \.self) { pill in
                    WorkflowPill(text: pill, color: pill.contains("uncommitted") || pill.contains("unpushed") ? WorkflowColors.parseHex(palette.warning) : .secondary)
                }
            }

            if !worktree.verdictReason.isEmpty {
                Text(worktree.verdictReason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }

    private func handoffMenu(family: RepoFamily, worktree: WorktreeInfo) -> some View {
        let prompt = AgentHandoff.buildCatchUpPrompt(repoName: family.displayName, worktree: worktree)
        return Menu {
            Section("Copy CLI Commands") {
                Button("Copy Catch-Up Main Command") {
                    let outcome = AgentHandoff.copySnippet(worktree.handoffCommands.catchUpMainCli)
                    statusBanner = outcome.message
                }
                Button("Copy Push Branch Command") {
                    let outcome = AgentHandoff.copySnippet(worktree.handoffCommands.pushBranchCli)
                    statusBanner = outcome.message
                }
                if !worktree.isMain {
                    Button("Copy Safe Prune Command") {
                        let outcome = AgentHandoff.copySnippet(worktree.handoffCommands.safePruneCli)
                        statusBanner = outcome.message
                    }
                }
            }
            Section("Open & Hand Off") {
                Button {
                    let outcome = AgentHandoff.openInTerminal(
                        repoPath: worktree.path,
                        command: worktree.handoffCommands.catchUpMainCli
                    )
                    statusBanner = outcome.message
                } label: {
                    Label("Open Catch-Up in Terminal", systemImage: CodingAgentTarget.terminal.systemImage)
                }
                ForEach([CodingAgentTarget.t3Code, .claudeCode, .codex]) { target in
                    Button {
                        let outcome = AgentHandoff.handoffToAgent(
                            target,
                            repoPath: worktree.path,
                            prompt: prompt
                        )
                        statusBanner = outcome.message
                    } label: {
                        Label("Hand Off to \(target.displayName)", systemImage: target.systemImage)
                    }
                }
            }
        } label: {
            Label("Catch-Up", systemImage: "paperplane")
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Copy catch-up/push/prune CLI commands or hand off to Terminal, T3 Code, Claude Code, or Codex")
    }

    private func gitignorePreviewSheet(_ result: GitApplyGitignoreResult) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(".gitignore Preview")
                .font(.title3.weight(.semibold))
            Text(result.gitignorePath)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            ScrollView {
                Text(result.previewBlock)
                    .font(.system(.caption, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            }
            HStack {
                Spacer()
                Button("Close") { gitignorePreviewItem = nil }
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(minWidth: 480, minHeight: 320)
    }
}

private struct GitignorePreviewItem: Identifiable {
    let id = UUID()
    let result: GitApplyGitignoreResult
}
