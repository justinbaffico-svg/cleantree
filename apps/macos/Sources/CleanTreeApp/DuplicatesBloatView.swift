import CleanTreeKit
import SwiftUI

// MARK: - 4-Class Filter & Pure Testable Logic

public enum DuplicateFilterClass: String, CaseIterable, Identifiable, Sendable {
    case worktreeSiblings = "Worktree Siblings"
    case regenerableBloat = "Regenerable Caches & Premiere"
    case orphanDuplicates = "Orphan & Cross-Drive Duplicates"
    case nearDuplicateFolders = "Near-Duplicate Folders"

    public var id: String { rawValue }

    public var systemImage: String {
        switch self {
        case .worktreeSiblings: return "arrow.triangle.branch"
        case .regenerableBloat: return "leaf.fill"
        case .orphanDuplicates: return "doc.on.doc.fill"
        case .nearDuplicateFolders: return "folder.badge.questionmark"
        }
    }
}

enum ApfsCowEligibility: Sendable, Hashable {
    case eligible(volumeMount: String, canonicalPath: String, duplicatePaths: [String])
    case ineligible(reason: String)

    var isEligible: Bool {
        if case .eligible = self { return true }
        return false
    }

    var disabledReason: String? {
        if case .ineligible(let reason) = self { return reason }
        return nil
    }
}

enum DuplicatesBloatLogic {
    static func count(for filter: DuplicateFilterClass, in report: DuplicateReport) -> Int {
        switch filter {
        case .worktreeSiblings: return report.worktreeSiblings.count
        case .regenerableBloat: return report.regenerableBloat.count
        case .orphanDuplicates: return report.orphanDuplicates.count
        case .nearDuplicateFolders: return report.nearDuplicateFolders.count
        }
    }

    /// Tab order used when auto-picking a class that actually has findings.
    static let autoSelectOrder: [DuplicateFilterClass] = [
        .regenerableBloat, .orphanDuplicates, .nearDuplicateFolders, .worktreeSiblings,
    ]

    /// Keeps `current` when it has findings; otherwise the first class (in `autoSelectOrder`)
    /// with findings, so the user never stares at an empty tab while another has results.
    static func preferredClass(current: DuplicateFilterClass, in report: DuplicateReport?) -> DuplicateFilterClass {
        guard let report, count(for: current, in: report) == 0 else { return current }
        return autoSelectOrder.first { count(for: $0, in: report) > 0 } ?? current
    }

    /// "~/Personal, ~/Projects" style label for analysis roots.
    static func scopeLabel(_ roots: [String]) -> String {
        guard !roots.isEmpty else { return "No roots" }
        let names = roots.map { ($0 as NSString).abbreviatingWithTildeInPath }
        return names.count <= 2 ? names.joined(separator: ", ") : "\(names[0]), \(names[1]) +\(names.count - 2)"
    }

    static func pathTouchesGitInternals(_ path: String) -> Bool {
        let components = URL(fileURLWithPath: path).pathComponents
        return components.contains(".git")
    }

    static func apfsCowEligibility(
        for group: ExactDuplicateGroup,
        volumes: [VolumeInfo]
    ) -> ApfsCowEligibility {
        guard group.files.count >= 2 else {
            return .ineligible(reason: "Needs at least two identical files to deduplicate.")
        }
        if group.files.contains(where: { pathTouchesGitInternals($0.path) }) {
            return .ineligible(reason: "Disabled inside .git/ internals — CleanTree never modifies repository object storage.")
        }
        if group.crossDrive {
            return .ineligible(reason: "Files span multiple drives; APFS copy-on-write clonefile only works within one APFS volume.")
        }
        let targetMount = group.apfsVolumeMount ?? group.files.first?.volumeMount ?? ""
        if let volume = volumes.first(where: { $0.mountPoint == targetMount }) {
            if volume.fsType != .apfs || !volume.supportsClonefile {
                return .ineligible(reason: "Disabled on \(volume.fsRawName) (\(volume.name)): APFS is required for non-destructive copy-on-write clonefile.")
            }
        }
        guard group.apfsCloneEligible else {
            return .ineligible(reason: "Disabled: volume is not APFS (such as ExFAT) or files are ineligible for APFS clonefile.")
        }
        let canonical = group.files[0].path
        let dupes = Array(group.files.dropFirst().map(\.path))
        return .eligible(volumeMount: targetMount, canonicalPath: canonical, duplicatePaths: dupes)
    }

    static func buildApfsCowCollectorItems(
        for group: ExactDuplicateGroup,
        keepPath: String? = nil
    ) -> [CollectorItem] {
        guard group.files.count >= 2 else { return [] }
        let canonical = keepPath ?? group.files[0].path
        return group.files
            .filter { $0.path != canonical }
            .map { dup in
                let name = URL(fileURLWithPath: dup.path).lastPathComponent
                return CollectorItem(
                    action: .apfsCloneDedup,
                    sourcePath: canonical,
                    destinationPath: dup.path,
                    estimatedBytes: dup.physicalBytes > 0 ? dup.physicalBytes : group.fileSize,
                    label: "APFS CoW dedup: \(name)",
                    category: .other
                )
            }
    }

    static func buildBloatCollectorItem(_ item: BloatItem, verb: String) -> CollectorItem {
        let name = URL(fileURLWithPath: item.path).lastPathComponent
        let action: ActionKind = item.kind == .appleDouble ? .cleanAppleDouble : .moveToTrash
        return CollectorItem(
            action: action,
            sourcePath: item.path,
            estimatedBytes: item.physicalBytes > 0 ? item.physicalBytes : item.logicalBytes,
            label: "\(verb): \(name)",
            category: .regenerableCache
        )
    }

    static func safetyBadgeSpec(_ rating: SafetyRating) -> (label: String, icon: String, tone: WorkflowTone) {
        switch rating {
        case .safe: return ("Safe", "checkmark.shield.fill", .synced)
        case .review: return ("Review", "eye.circle.fill", .warning)
        case .caution: return ("Caution", "exclamationmark.triangle.fill", .danger)
        }
    }

    static func bloatKindLabel(_ kind: BloatKind) -> String {
        switch kind {
        case .nodeModules: return "node_modules"
        case .cargoTarget: return "Rust target/"
        case .pythonVenv: return "Python venv"
        case .nextBuild: return "Next.js .next"
        case .xcodeDerivedData: return "Xcode DerivedData"
        case .premiereCache: return "Premiere Media Cache"
        case .appleDouble: return "._ AppleDouble"
        case .agentCache: return "Agent Cache"
        case .other: return "Cache / Bloat"
        }
    }

    static func filteredBloat(_ items: [BloatItem], query: String) -> [BloatItem] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return items }
        return items.filter {
            $0.path.lowercased().contains(q)
                || $0.description.lowercased().contains(q)
                || $0.rebuildHint.lowercased().contains(q)
                || ($0.parentProject?.lowercased().contains(q) ?? false)
        }
    }

    static func filteredOrphanDuplicates(_ groups: [ExactDuplicateGroup], query: String) -> [ExactDuplicateGroup] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return groups }
        return groups.filter { group in
            group.blake3Hash.lowercased().contains(q)
                || group.files.contains { $0.path.lowercased().contains(q) || $0.volumeMount.lowercased().contains(q) }
        }
    }

    static func filteredNearPairs(_ pairs: [NearDuplicateFolderPair], query: String) -> [NearDuplicateFolderPair] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return pairs }
        return pairs.filter {
            $0.folderA.lowercased().contains(q)
                || $0.folderB.lowercased().contains(q)
                || $0.reason.lowercased().contains(q)
        }
    }

    static func filteredWorktreeSiblings(_ groups: [WorktreeSiblingGroup], query: String) -> [WorktreeSiblingGroup] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return groups }
        return groups.filter {
            $0.repoName.lowercased().contains(q)
                || $0.canonicalRepo.lowercased().contains(q)
                || $0.worktreePaths.contains { $0.lowercased().contains(q) }
        }
    }
}

// MARK: - Duplicates & Bloat View

public struct DuplicatesBloatView: View {
    public let report: DuplicateReport?
    public let volumes: [VolumeInfo]
    public let videoProjects: [VideoProjectInfo]
    public let theme: ThemePack
    public let isLoading: Bool
    public let onStage: @MainActor @Sendable (CollectorItem) -> Void
    public let onRefresh: @Sendable () async -> Void
    /// Roots of the current analysis (shown in the scope strip).
    public let scopedRoots: [String]
    /// Pinned roots offered as one-click analysis scopes.
    public let pinnedRoots: [String]
    /// Re-analyze a specific scope; nil means the selected scan roots.
    public let onAnalyzeRoots: @Sendable ([String]?) async -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var selectedClass: DuplicateFilterClass = .regenerableBloat
    @State private var searchQuery: String = ""
    @State private var activeCowExplainerGroupId: String?
    @State private var statusBanner: String?

    public init(
        report: DuplicateReport?,
        volumes: [VolumeInfo] = [],
        videoProjects: [VideoProjectInfo] = [],
        theme: ThemePack = WorkflowThemeDefaults.orchardThemePack,
        isLoading: Bool = false,
        onStage: @escaping @MainActor @Sendable (CollectorItem) -> Void = { _ in },
        onRefresh: @escaping @Sendable () async -> Void = {},
        scopedRoots: [String] = [],
        pinnedRoots: [String] = [],
        onAnalyzeRoots: (@Sendable ([String]?) async -> Void)? = nil
    ) {
        self.report = report
        self.volumes = volumes
        self.videoProjects = videoProjects
        self.theme = theme
        self.isLoading = isLoading
        self.onStage = onStage
        self.onRefresh = onRefresh
        self.scopedRoots = scopedRoots
        self.pinnedRoots = pinnedRoots
        self.onAnalyzeRoots = onAnalyzeRoots ?? { _ in await onRefresh() }
    }

    private var palette: ThemePalette {
        WorkflowThemeDefaults.palette(for: theme, isDark: colorScheme == .dark)
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            if let statusBanner {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(WorkflowColors.parseHex(palette.synced))
                    Text(statusBanner)
                        .font(.callout)
                    Spacer()
                    Button("Dismiss") { self.statusBanner = nil }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(WorkflowColors.parseHex(palette.synced).opacity(0.1))
                Divider()
            }

            if isLoading && report == nil {
                ProgressView("Analyzing 4-class duplicates & regenerable bloat…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let report {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        summaryStrip(report)
                        switch selectedClass {
                        case .worktreeSiblings:
                            worktreeSiblingsSection(report)
                        case .regenerableBloat:
                            regenerableBloatSection(report)
                        case .orphanDuplicates:
                            orphanDuplicatesSection(report)
                        case .nearDuplicateFolders:
                            nearDuplicateFoldersSection(report)
                        }
                    }
                    .padding(16)
                }
            } else {
                ContentUnavailableView {
                    Label("4-Class Duplicates & Bloat", systemImage: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.rake, fallback: "doc.on.doc"))
                } description: {
                    Text("Run a duplicate & cache analysis to separate expected worktree siblings from regenerable bloat, exact duplicates, and near-duplicate folders. Files of 4 KB and up are compared by BLAKE3 hash.")
                } actions: {
                    Button {
                        Task { await onRefresh() }
                    } label: {
                        Label("Analyze Now", systemImage: "sparkle.magnifyingglass")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(WorkflowColors.parseHex(palette.accent))
                    .disabled(isLoading)
                }
            }
        }
        .onChange(of: report?.generatedAt, initial: true) { _, _ in
            selectedClass = DuplicatesBloatLogic.preferredClass(current: selectedClass, in: report)
        }
    }

    private var scopeStrip: some View {
        HStack(spacing: 8) {
            Image(systemName: "scope")
                .foregroundStyle(.secondary)
            Text("Scope: \(DuplicatesBloatLogic.scopeLabel(scopedRoots.isEmpty ? (report?.scannedRoots ?? []) : scopedRoots))")
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            Menu {
                Button("Current Scan Roots") {
                    Task { await onAnalyzeRoots(nil) }
                }
                if !pinnedRoots.isEmpty {
                    Section("Pinned Roots") {
                        ForEach(pinnedRoots, id: \.self) { root in
                            Button((root as NSString).abbreviatingWithTildeInPath) {
                                Task { await onAnalyzeRoots([root]) }
                            }
                        }
                    }
                }
            } label: {
                Label("Analyze Scope", systemImage: "folder.badge.gearshape")
            }
            .menuIndicator(.visible)
            .fixedSize()
            .disabled(isLoading)
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.rake, fallback: "doc.on.doc"))
                    .font(.title2)
                    .foregroundStyle(WorkflowColors.parseHex(palette.duplicates))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Duplicates & Regenerable Bloat")
                        .font(.title3.weight(.semibold))
                    Text("Four clean classes so Git worktrees are never mistaken for orphan duplicates.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                TextField("Filter path, hash, or project…", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 230)
                Button {
                    Task { await onRefresh() }
                } label: {
                    Label("Re-Analyze", systemImage: "arrow.clockwise")
                }
                .disabled(isLoading)
            }

            Picker("Duplicate Class", selection: $selectedClass) {
                ForEach(DuplicateFilterClass.allCases) { cls in
                    let countText = report.map { " (\(DuplicatesBloatLogic.count(for: cls, in: $0)))" } ?? ""
                    Text("\(cls.rawValue)\(countText)").tag(cls)
                }
            }
            .pickerStyle(.segmented)

            scopeStrip
        }
        .padding(14)
    }

    private func summaryStrip(_ report: DuplicateReport) -> some View {
        HStack(spacing: 12) {
            summaryBox(
                title: "Reclaimable Bloat",
                value: WorkflowBytes.format(report.totalReclaimableBloatBytes),
                color: WorkflowColors.parseHex(palette.regenerable)
            )
            summaryBox(
                title: "Reclaimable Duplicates",
                value: WorkflowBytes.format(report.totalReclaimableDuplicateBytes),
                color: WorkflowColors.parseHex(palette.duplicates)
            )
            summaryBox(
                title: "Near-Duplicate Pairs",
                value: "\(report.nearDuplicateFolders.count)",
                color: WorkflowColors.parseHex(palette.warning)
            )
            summaryBox(
                title: "Worktree Families",
                value: "\(report.worktreeSiblings.count)",
                color: WorkflowColors.parseHex(palette.worktree)
            )
        }
    }

    private func summaryBox(title: String, value: String, color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.headline.monospacedDigit())
                .foregroundStyle(color)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
    }

    // MARK: - Class 1: Worktree Siblings

    @ViewBuilder
    private func worktreeSiblingsSection(_ report: DuplicateReport) -> some View {
        let items = DuplicatesBloatLogic.filteredWorktreeSiblings(report.worktreeSiblings, query: searchQuery)

        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "info.circle.fill")
                .foregroundStyle(WorkflowColors.parseHex(palette.worktree))
            Text("Worktree siblings are expected Git branch checkouts sharing a common repository history. Rather than deleting individual files inside them, prune finished branches from the Git Command Center or sweep regenerable caches inside idle worktrees.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkflowColors.parseHex(palette.worktree).opacity(0.1), in: RoundedRectangle(cornerRadius: 8))

        if items.isEmpty {
            ContentUnavailableView("No Worktree Sibling Groups", systemImage: "arrow.triangle.branch")
        } else {
            ForEach(items) { group in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(group.repoName)
                            .font(.headline)
                        WorkflowPill(text: "\(group.worktreePaths.count) worktrees", color: WorkflowColors.parseHex(palette.worktree))
                        Spacer()
                        WorkflowPill(text: "Tracked shared: \(WorkflowBytes.format(group.sharedTrackedBytes))", color: WorkflowColors.parseHex(palette.code))
                        WorkflowPill(text: "Duplicated untracked: \(WorkflowBytes.format(group.duplicatedUntrackedBytes))", color: WorkflowColors.parseHex(palette.warning))
                    }
                    ForEach(group.worktreePaths, id: \.self) { path in
                        HStack(spacing: 8) {
                            Text(path)
                                .font(.caption.monospaced())
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            WorkflowFileActionControls(path: path)
                        }
                    }
                }
                .padding(12)
                .background(.background, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.2)))
            }
        }
    }

    // MARK: - Class 2: Regenerable Caches & Premiere

    @ViewBuilder
    private func regenerableBloatSection(_ report: DuplicateReport) -> some View {
        let items = DuplicatesBloatLogic.filteredBloat(report.regenerableBloat, query: searchQuery)

        if !videoProjects.isEmpty {
            let premiereWarnings = videoProjects.flatMap(\.relinkWarnings)
            if !premiereWarnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Label("Premiere Relink & Media Cache Notes", systemImage: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.video, fallback: "film"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(WorkflowColors.parseHex(palette.video))
                    ForEach(premiereWarnings, id: \.self) { warn in
                        Text("• \(warn)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkflowColors.parseHex(palette.video).opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            }
        }

        if items.isEmpty {
            ContentUnavailableView("No Regenerable Bloat Found", systemImage: "sparkles")
        } else {
            ForEach(items) { item in
                let safety = DuplicatesBloatLogic.safetyBadgeSpec(item.safety)
                let safetyColor = WorkflowColors.color(for: safety.tone, palette: palette)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .center, spacing: 8) {
                        WorkflowPill(text: safety.label, systemImage: safety.icon, color: safetyColor)
                        WorkflowPill(text: DuplicatesBloatLogic.bloatKindLabel(item.kind), color: WorkflowColors.parseHex(palette.regenerable))
                        Text(URL(fileURLWithPath: item.path).lastPathComponent)
                            .font(.headline)
                        Spacer()
                        Text(WorkflowBytes.format(item.physicalBytes > 0 ? item.physicalBytes : item.logicalBytes))
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                        Button {
                            let staged = DuplicatesBloatLogic.buildBloatCollectorItem(item, verb: theme.copy.verbCleanBloat)
                            onStage(staged)
                            statusBanner = "Staged \(staged.label) to \(theme.copy.collectorTitle)."
                        } label: {
                            Label(theme.copy.verbCleanBloat, systemImage: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.sweep, fallback: "trash"))
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(WorkflowColors.parseHex(palette.accent))
                        .controlSize(.small)
                        WorkflowFileActionControls(path: item.path)
                    }

                    Text(item.description)
                        .font(.callout)

                    HStack(spacing: 12) {
                        Label("Rebuild: \(item.rebuildHint)", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(item.path)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    if item.kind == .premiereCache {
                        Label(
                            "Premiere will regenerate peaks and render previews on next launch; close Premiere before sweeping active media caches.",
                            systemImage: "film"
                        )
                        .font(.caption)
                        .foregroundStyle(WorkflowColors.parseHex(palette.video))
                    }
                }
                .padding(12)
                .background(.background, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.2)))
            }
        }
    }

    // MARK: - Class 3: Orphan & Cross-Drive Duplicates

    @ViewBuilder
    private func orphanDuplicatesSection(_ report: DuplicateReport) -> some View {
        let groups = DuplicatesBloatLogic.filteredOrphanDuplicates(report.orphanDuplicates, query: searchQuery)
        if groups.isEmpty {
            ContentUnavailableView("No Exact Duplicates Found", systemImage: "checkmark.circle")
        } else {
            ForEach(groups) { group in
                let cowEligibility = DuplicatesBloatLogic.apfsCowEligibility(for: group, volumes: volumes)

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        WorkflowPill(
                            text: "BLAKE3 \(WorkflowBytes.shortHash(group.blake3Hash))",
                            systemImage: "number",
                            color: WorkflowColors.parseHex(palette.duplicates)
                        )
                        WorkflowPill(
                            text: group.crossDrive ? "Cross-Drive" : "Same-Drive",
                            systemImage: group.crossDrive ? "externaldrive.connected.to.line.below" : "internaldrive",
                            color: group.crossDrive ? WorkflowColors.parseHex(palette.dockAccent) : WorkflowColors.parseHex(palette.accent)
                        )
                        Text("\(group.files.count) identical copies • \(WorkflowBytes.format(group.fileSize)) each")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                        Text("Reclaim \(WorkflowBytes.format(group.reclaimableBytes))")
                            .font(.caption.weight(.semibold).monospacedDigit())
                            .foregroundStyle(WorkflowColors.parseHex(palette.synced))

                        // Opt-In APFS Copy-on-Write Deduplicate (clonefile)
                        HStack(spacing: 4) {
                            Button {
                                let items = DuplicatesBloatLogic.buildApfsCowCollectorItems(for: group)
                                for item in items {
                                    onStage(item)
                                }
                                statusBanner = "Staged \(items.count) APFS copy-on-write clone deduplication operation(s) to \(theme.copy.collectorTitle)."
                            } label: {
                                Label("APFS CoW Deduplicate", systemImage: "square.on.square.intersection.dashed")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(!cowEligibility.isEligible)
                            .help(cowEligibility.disabledReason ?? "Replace duplicate copies with non-destructive APFS clonefile references.")

                            Button {
                                activeCowExplainerGroupId = activeCowExplainerGroupId == group.groupId ? nil : group.groupId
                            } label: {
                                Image(systemName: "questionmark.circle")
                            }
                            .buttonStyle(.borderless)
                            .popover(isPresented: Binding(
                                get: { activeCowExplainerGroupId == group.groupId },
                                set: { if !$0 { activeCowExplainerGroupId = nil } }
                            )) {
                                apfsCowExplainerPopover(eligibility: cowEligibility)
                            }
                        }
                    }

                    if let disabledReason = cowEligibility.disabledReason {
                        Label(disabledReason, systemImage: "lock.shield")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }

                    VStack(spacing: 6) {
                        ForEach(Array(group.files.enumerated()), id: \.element.id) { index, file in
                            HStack(spacing: 8) {
                                WorkflowPill(
                                    text: index == 0 ? "Keep" : "Copy \(index + 1)",
                                    color: index == 0 ? WorkflowColors.parseHex(palette.synced) : .secondary
                                )
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(file.path)
                                        .font(.caption.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    HStack(spacing: 8) {
                                        Text(file.volumeMount)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                        if file.inGitRepo {
                                            Text("Inside Git repo")
                                                .font(.caption2)
                                                .foregroundStyle(WorkflowColors.parseHex(palette.warning))
                                        }
                                        if let modified = file.modifiedAt {
                                            Text("Modified \(modified)")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                Spacer()
                                WorkflowFileActionControls(path: file.path)
                                Button("Stage Trash") {
                                    let name = URL(fileURLWithPath: file.path).lastPathComponent
                                    onStage(CollectorItem(
                                        action: .moveToTrash,
                                        sourcePath: file.path,
                                        estimatedBytes: file.physicalBytes > 0 ? file.physicalBytes : group.fileSize,
                                        label: "\(theme.copy.verbDedup): \(name)",
                                        category: .other
                                    ))
                                    statusBanner = "Staged duplicate \(name) for Trash in \(theme.copy.collectorTitle)."
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(8)
                            .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .padding(12)
                .background(.background, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.2)))
            }
        }
    }

    private func apfsCowExplainerPopover(eligibility: ApfsCowEligibility) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label("How APFS Copy-on-Write Deduplication Works", systemImage: "sparkles.rectangle.stack")
                .font(.headline)
            Text("Instead of deleting a duplicate file, macOS APFS `clonefile` links both file paths to the exact same physical disk blocks while keeping them completely independent.")
                .font(.caption)
            Text("If you later edit either copy, APFS automatically writes only the changed blocks to new space — neither path breaks and no data is deleted.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text("Safety limits: strictly opt-in, BLAKE3-verified before cloning, only available on the same APFS volume, and always disabled on ExFAT drives or inside `.git/`.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if let reason = eligibility.disabledReason {
                Divider()
                Label(reason, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(WorkflowColors.parseHex(palette.warning))
            }
        }
        .padding(14)
        .frame(width: 340)
    }

    // MARK: - Class 4: Near-Duplicate Folders

    @ViewBuilder
    private func nearDuplicateFoldersSection(_ report: DuplicateReport) -> some View {
        let pairs = DuplicatesBloatLogic.filteredNearPairs(report.nearDuplicateFolders, query: searchQuery)
        if pairs.isEmpty {
            ContentUnavailableView("No Near-Duplicate Folders", systemImage: "folder")
        } else {
            ForEach(pairs) { pair in
                let pct = Int((pair.jaccardSimilarity * 100.0).rounded())
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        WorkflowPill(
                            text: "\(pct)% similar",
                            systemImage: "chart.pie.fill",
                            color: pct >= 85 ? WorkflowColors.parseHex(palette.warning) : WorkflowColors.parseHex(palette.accent)
                        )
                        Text("Shared content: \(WorkflowBytes.format(pair.sharedBytes))")
                            .font(.subheadline.weight(.semibold))
                        Spacer()
                    }
                    Text(pair.reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 12) {
                        nearFolderSide(label: "Folder A", path: pair.folderA, bytes: pair.folderABytes)
                        nearFolderSide(label: "Folder B", path: pair.folderB, bytes: pair.folderBBytes)
                    }
                }
                .padding(12)
                .background(.background, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.2)))
            }
        }
    }

    private func nearFolderSide(label: String, path: String, bytes: UInt64) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text(WorkflowBytes.format(bytes))
                    .font(.caption.weight(.semibold).monospacedDigit())
            }
            Text(path)
                .font(.caption.monospaced())
                .lineLimit(2)
                .truncationMode(.middle)
            HStack {
                WorkflowFileActionControls(path: path)
                Spacer()
                Button("Stage Trash") {
                    let name = URL(fileURLWithPath: path).lastPathComponent
                    onStage(CollectorItem(
                        action: .moveToTrash,
                        sourcePath: path,
                        estimatedBytes: bytes,
                        label: "Trash near-duplicate folder: \(name)",
                        category: .other
                    ))
                    statusBanner = "Staged folder \(name) to \(theme.copy.collectorTitle)."
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}
