import Foundation
import Observation

// MARK: - Navigation & complexity

/// The three UI complexity tiers. Labels come from the active theme's copy.
public enum ComplexityLevel: String, CaseIterable, Sendable, Codable, Identifiable, Comparable {
    case simple
    case explorer
    case advanced

    public var id: String { rawValue }

    private var rank: Int {
        switch self {
        case .simple: return 0
        case .explorer: return 1
        case .advanced: return 2
        }
    }

    public static func < (lhs: ComplexityLevel, rhs: ComplexityLevel) -> Bool { lhs.rank < rhs.rank }
}

public enum NavSection: String, CaseIterable, Sendable, Identifiable, Hashable {
    case overview
    case explorer
    case gitCommand
    case duplicates
    case consolidator
    case parked
    case journal
    case settings

    public var id: String { rawValue }

    /// Lowest complexity tier where the section appears in the sidebar. Every section is
    /// visible from Simple on, so first-time users see Explorer, Git Command Center, Duplicates
    /// and the Drive Consolidator immediately; complexity only changes information density.
    public var minimumComplexity: ComplexityLevel {
        switch self {
        case .overview, .explorer, .gitCommand, .duplicates, .consolidator, .parked, .journal, .settings:
            return .simple
        }
    }

    public var title: String {
        switch self {
        case .overview: return "Overview"
        case .explorer: return "Explorer"
        case .gitCommand: return "Git Command Center"
        case .duplicates: return "Duplicates & Bloat"
        case .consolidator: return "Drive Consolidator"
        case .parked: return "Parked Projects"
        case .journal: return "Transaction Journal"
        case .settings: return "Settings"
        }
    }

    public var symbol: String {
        switch self {
        case .overview: return "chart.pie"
        case .explorer: return "square.grid.3x3.square"
        case .gitCommand: return "arrow.triangle.branch"
        case .duplicates: return "doc.on.doc"
        case .consolidator: return "externaldrive.badge.plus"
        case .parked: return "parkingsign.circle"
        case .journal: return "clock.arrow.circlepath"
        case .settings: return "gearshape"
        }
    }
}

// MARK: - Safe wins

/// Groups of one-click reclaim opportunities shown on the Simple overview.
public enum SafeWinKind: String, CaseIterable, Sendable, Hashable {
    case mergedWorktrees
    case devBuildArtifacts
    case xcodeDerivedData
    case agentCaches
    case videoRenderCaches
    case exactDuplicates
    case appleDouble
    case largeArchives
    case mediaOffload

    public var title: String {
        switch self {
        case .mergedWorktrees: return "Merged Git worktrees"
        case .devBuildArtifacts: return "Rebuildable dev folders"
        case .xcodeDerivedData: return "Xcode DerivedData"
        case .agentCaches: return "AI agent caches"
        case .videoRenderCaches: return "Video render caches"
        case .exactDuplicates: return "Exact duplicate files"
        case .appleDouble: return "AppleDouble (._) files"
        case .largeArchives: return "Large archives & installers"
        case .mediaOffload: return "Media to offload"
        }
    }

    public var symbol: String {
        switch self {
        case .mergedWorktrees: return "arrow.triangle.branch"
        case .devBuildArtifacts: return "shippingbox"
        case .xcodeDerivedData: return "hammer"
        case .agentCaches: return "cpu"
        case .videoRenderCaches: return "film.stack"
        case .exactDuplicates: return "doc.on.doc"
        case .appleDouble: return "doc.badge.ellipsis"
        case .largeArchives: return "archivebox"
        case .mediaOffload: return "externaldrive.badge.plus"
        }
    }
}

public struct SafeWin: Identifiable, Sendable, Hashable {
    public var id: String { kind.rawValue }
    public let kind: SafeWinKind
    public let detail: String
    public let bytes: UInt64
    public let safety: SafetyRating
    public let paths: [String]
    public let items: [CollectorItem]

    public init(kind: SafeWinKind, detail: String, bytes: UInt64, safety: SafetyRating, paths: [String], items: [CollectorItem]) {
        self.kind = kind
        self.detail = detail
        self.bytes = bytes
        self.safety = safety
        self.paths = paths
        self.items = items
    }

    public var title: String { kind.title }
    public var primaryPath: String? { paths.first }
}

/// Orders safe wins for each worker profile.
public enum SafeWinRanker {
    public static func priority(for profile: WorkerProfile) -> [SafeWinKind] {
        switch profile {
        case .softwareDeveloper:
            return [.mergedWorktrees, .devBuildArtifacts, .xcodeDerivedData, .agentCaches, .exactDuplicates,
                    .appleDouble, .largeArchives, .videoRenderCaches, .mediaOffload]
        case .knowledgeWorker:
            return [.exactDuplicates, .largeArchives, .appleDouble, .mediaOffload, .agentCaches,
                    .videoRenderCaches, .devBuildArtifacts, .xcodeDerivedData, .mergedWorktrees]
        case .mediaMarketing:
            return [.videoRenderCaches, .mediaOffload, .exactDuplicates, .appleDouble, .largeArchives,
                    .agentCaches, .devBuildArtifacts, .xcodeDerivedData, .mergedWorktrees]
        }
    }

    /// Profile priority first, then bytes (largest first). Empty wins are dropped.
    public static func rank(_ wins: [SafeWin], for profile: WorkerProfile) -> [SafeWin] {
        let order = priority(for: profile)
        func index(_ kind: SafeWinKind) -> Int { order.firstIndex(of: kind) ?? order.count }
        return wins
            .filter { $0.bytes > 0 && !$0.items.isEmpty }
            .sorted { lhs, rhs in
                let (li, ri) = (index(lhs.kind), index(rhs.kind))
                return li != ri ? li < ri : lhs.bytes > rhs.bytes
            }
    }
}

/// Builds safe-win groups from daemon reports.
public enum SafeWinBuilder {
    public static let largeArchiveThreshold: UInt64 = 500_000_000
    public static let mediaOffloadThreshold: UInt64 = 1_000_000_000

    public static func build(
        dupes: DuplicateReport?,
        git: GitDiscoverReport?,
        scan: ScanSummary?,
        volumes: [VolumeInfo]
    ) -> [SafeWin] {
        var buckets: [SafeWinKind: (bytes: UInt64, paths: [String], items: [CollectorItem], safety: SafetyRating)] = [:]
        func add(_ kind: SafeWinKind, path: String, bytes: UInt64, safety: SafetyRating, item: CollectorItem) {
            var bucket = buckets[kind] ?? (0, [], [], .safe)
            guard !bucket.paths.contains(path) else { return }
            bucket.bytes &+= bytes
            bucket.paths.append(path)
            bucket.items.append(item)
            if safety == .review || (safety == .caution && bucket.safety != .caution) { bucket.safety = safety }
            buckets[kind] = bucket
        }

        for bloat in dupes?.regenerableBloat ?? [] where bloat.safety != .caution {
            let kind: SafeWinKind
            switch bloat.kind {
            case .nodeModules, .cargoTarget, .pythonVenv, .nextBuild, .other: kind = .devBuildArtifacts
            case .xcodeDerivedData: kind = .xcodeDerivedData
            case .premiereCache: kind = .videoRenderCaches
            case .appleDouble: kind = .appleDouble
            case .agentCache: kind = .agentCaches
            }
            let action: ActionKind = bloat.kind == .appleDouble ? .cleanAppleDouble : .moveToTrash
            let category: NodeCategory = bloat.kind == .premiereCache ? .videoProject : .regenerableCache
            add(kind, path: bloat.path, bytes: bloat.physicalBytes, safety: bloat.safety, item: CollectorItem(
                action: action, sourcePath: bloat.path, estimatedBytes: bloat.physicalBytes,
                label: bloat.description, category: category
            ))
        }

        for group in dupes?.orphanDuplicates ?? [] {
            let candidates = group.files.filter { !$0.inGitRepo }
            guard let keeper = candidates.first ?? group.files.first else { continue }
            for duplicate in candidates where duplicate.path != keeper.path {
                let item: CollectorItem
                if group.apfsCloneEligible && duplicate.volumeMount == keeper.volumeMount {
                    item = CollectorItem(
                        action: .apfsCloneDedup, sourcePath: keeper.path, destinationPath: duplicate.path,
                        estimatedBytes: duplicate.physicalBytes, label: "Clone-dedup \((duplicate.path as NSString).lastPathComponent)"
                    )
                } else {
                    item = CollectorItem(
                        action: .moveToTrash, sourcePath: duplicate.path, estimatedBytes: duplicate.physicalBytes,
                        label: "Duplicate of \((keeper.path as NSString).lastPathComponent)"
                    )
                }
                add(.exactDuplicates, path: duplicate.path, bytes: duplicate.physicalBytes, safety: .review, item: item)
            }
        }

        for family in git?.families ?? [] {
            for worktree in family.worktrees where worktree.verdict == .safeToPrune && !worktree.isMain {
                add(.mergedWorktrees, path: worktree.path, bytes: worktree.physicalBytes, safety: .safe, item: CollectorItem(
                    action: .pruneWorktree, sourcePath: worktree.path, estimatedBytes: worktree.physicalBytes,
                    label: "Prune \(family.displayName) worktree \(worktree.branch ?? (worktree.path as NSString).lastPathComponent)",
                    category: .worktree
                ))
            }
        }

        if let scan {
            for project in scan.videoProjects where project.regenerableCacheBytes > 0 {
                let share = project.regenerableCacheBytes / UInt64(max(1, project.cachePaths.count))
                for cache in project.cachePaths {
                    add(.videoRenderCaches, path: cache, bytes: share, safety: .safe, item: CollectorItem(
                        action: .moveToTrash, sourcePath: cache, estimatedBytes: share,
                        label: "\(project.name) render cache", category: .videoProject
                    ))
                }
            }

            let nodes = scan.roots.flatMap { $0.descendants(maxDepth: 6) }
            for node in nodes where node.category == .archive && !node.isDir && node.physicalBytes >= largeArchiveThreshold {
                add(.largeArchives, path: node.path, bytes: node.physicalBytes, safety: .review, item: CollectorItem(
                    action: .moveToTrash, sourcePath: node.path, estimatedBytes: node.physicalBytes,
                    label: node.name, category: .archive
                ))
            }

            let offloadTarget = volumes.first { !$0.isInternal && ($0.role == .backupVault || $0.role == .activeProjects) }
            if let target = offloadTarget {
                let mediaFolders = nodes.filter {
                    $0.isDir && $0.category == .media && $0.physicalBytes >= mediaOffloadThreshold
                        && !$0.path.hasPrefix(target.mountPoint + "/")
                }
                // Only top-most qualifying folders.
                let topMost = mediaFolders.filter { folder in
                    !mediaFolders.contains { $0.path != folder.path && folder.path.hasPrefix($0.path + "/") }
                }
                for folder in topMost {
                    add(.mediaOffload, path: folder.path, bytes: folder.physicalBytes, safety: .review, item: CollectorItem(
                        action: .offloadDirect, sourcePath: folder.path,
                        destinationPath: target.mountPoint + "/CleanTree Offload/" + folder.name,
                        estimatedBytes: folder.physicalBytes, label: "Offload \(folder.name) to \(target.name)",
                        category: .media
                    ))
                }
            }
        }

        return buckets.map { kind, bucket in
            let count = bucket.paths.count
            let noun = count == 1 ? "item" : "items"
            return SafeWin(
                kind: kind,
                detail: "\(count) \(noun) · \(ByteText.format(bucket.bytes))",
                bytes: bucket.bytes,
                safety: bucket.safety,
                paths: bucket.paths,
                items: bucket.items
            )
        }
    }
}

// MARK: - Collector staging

public enum CollectorStagingResult: Equatable, Sendable {
    case staged
    case alreadyStaged
    /// A folder above this path is already staged for removal.
    case coveredByParent(parentPath: String)
    /// Staged and replaced `count` earlier items (same target with another action, or children).
    case replaced(count: Int)

    public var didStage: Bool {
        switch self {
        case .staged, .replaced: return true
        case .alreadyStaged, .coveredByParent: return false
        }
    }
}

// MARK: - Tree helpers

extension DirNode {
    /// A synthetic root that groups several scan roots for drill-down charts.
    public static func virtualRoot(name: String = "All Scan Roots", children: [DirNode]) -> DirNode {
        DirNode(
            path: "",
            name: name,
            logicalBytes: children.reduce(0) { $0 &+ $1.logicalBytes },
            physicalBytes: children.reduce(0) { $0 &+ $1.physicalBytes },
            fileCount: children.reduce(0) { $0 &+ $1.fileCount },
            dirCount: children.reduce(0) { $0 &+ $1.dirCount },
            createdAt: nil,
            modifiedAt: nil,
            category: .other,
            children: children,
            badges: [],
            isDir: true,
            isSymlink: false,
            inode: nil,
            hardlinkCount: nil
        )
    }

    /// Depth-first search for `path`.
    public func find(path target: String) -> DirNode? {
        if path == target { return self }
        guard target.hasPrefix(path) || path.isEmpty else { return nil }
        for child in children {
            if let hit = child.find(path: target) { return hit }
        }
        return nil
    }

    /// All descendants (excluding self) down to `maxDepth` levels.
    public func descendants(maxDepth: Int) -> [DirNode] {
        guard maxDepth > 0 else { return [] }
        var result: [DirNode] = []
        for child in children {
            result.append(child)
            result.append(contentsOf: child.descendants(maxDepth: maxDepth - 1))
        }
        return result
    }

    /// Physical minus logical bytes (negative when APFS clones/sparse files save space).
    public var apfsBlockDelta: Int64 {
        Int64(clamping: physicalBytes) - Int64(clamping: logicalBytes)
    }

    public var modifiedDate: Date? { DaemonDate.parse(modifiedAt) }
    public var createdDate: Date? { DaemonDate.parse(createdAt) }

    /// A folder whose children were cut off by the scan's `max_depth`: its rolled-up totals are
    /// accurate but it lists no children, so drilling in needs a targeted scan.
    public var isTruncated: Bool {
        isDir && children.isEmpty && (dirCount > 0 || fileCount > 0)
    }

    /// Returns this tree with the node at `target.path` replaced by `target`, or nil when the
    /// path is not present. Ancestors keep their totals (a truncated node already carried them).
    public func replacingNode(at targetPath: String, with replacement: DirNode) -> DirNode? {
        if path == targetPath { return replacement }
        guard path.isEmpty || targetPath.hasPrefix(path == "/" ? "/" : path + "/") else { return nil }
        for (index, child) in children.enumerated() {
            if let updated = child.replacingNode(at: targetPath, with: replacement) {
                var newChildren = children
                newChildren[index] = updated
                return DirNode(
                    path: path, name: name, logicalBytes: logicalBytes, physicalBytes: physicalBytes,
                    fileCount: fileCount, dirCount: dirCount, createdAt: createdAt, modifiedAt: modifiedAt,
                    category: category, children: newChildren, badges: badges, isDir: isDir,
                    isSymlink: isSymlink, inode: inode, hardlinkCount: hardlinkCount
                )
            }
        }
        return nil
    }

    /// The deepest node on the way to `targetPath` (self when nothing deeper matches).
    public func deepestAncestor(of targetPath: String) -> DirNode? {
        guard path.isEmpty || path == targetPath || targetPath.hasPrefix(path == "/" ? "/" : path + "/") else { return nil }
        for child in children {
            if let hit = child.deepestAncestor(of: targetPath) { return hit }
        }
        return path.isEmpty ? nil : self
    }
}

/// Folds a targeted scan (a pinned root, a drive, or a folder truncated at `max_depth`) into
/// the active scan so the Explorer can keep drilling without re-scanning everything.
public enum ScanTreeMerge {
    public static func merge(_ scanned: ScanSummary, into existing: ScanSummary?) -> ScanSummary {
        guard let existing else { return scanned }
        var roots = existing.roots
        var appended = false
        var removedExisting = false
        for newRoot in scanned.roots {
            if let index = roots.firstIndex(where: { $0.find(path: newRoot.path) != nil }),
               let grafted = roots[index].replacingNode(at: newRoot.path, with: newRoot) {
                roots[index] = grafted
                continue
            }
            let before = roots.count
            roots.removeAll { $0.path == newRoot.path || $0.path.hasPrefix(newRoot.path == "/" ? "/" : newRoot.path + "/") }
            removedExisting = removedExisting || roots.count != before
            roots.append(newRoot)
            appended = true
        }

        var categoryTotals = existing.categoryTotals
        if appended {
            for (key, value) in scanned.categoryTotals {
                let current = categoryTotals[key] ?? 0
                categoryTotals[key] = removedExisting ? max(current, value) : current &+ value
            }
        }
        var videoProjects = existing.videoProjects
        for project in scanned.videoProjects where !videoProjects.contains(where: { $0.root == project.root }) {
            videoProjects.append(project)
        }
        var snapshots = existing.apfsSnapshots
        for snapshot in scanned.apfsSnapshots where !snapshots.contains(snapshot) {
            snapshots.append(snapshot)
        }
        var warnings = existing.warnings
        for warning in scanned.warnings where !warnings.contains(warning) {
            warnings.append(warning)
        }

        return ScanSummary(
            scanId: scanned.scanId,
            scannedAt: scanned.scannedAt,
            durationMs: scanned.durationMs,
            roots: roots,
            totalLogicalBytes: roots.reduce(0) { $0 &+ $1.logicalBytes },
            totalPhysicalBytes: roots.reduce(0) { $0 &+ $1.physicalBytes },
            totalFiles: roots.reduce(0) { $0 &+ $1.fileCount },
            totalDirs: roots.reduce(0) { $0 &+ ($1.isDir ? $1.dirCount &+ 1 : $1.dirCount) },
            apfsSnapshots: snapshots,
            videoProjects: videoProjects,
            categoryTotals: categoryTotals,
            warnings: warnings,
            incrementalUsed: scanned.incrementalUsed,
            rescannedSubtrees: scanned.rescannedSubtrees
        )
    }
}

/// Parses daemon RFC 3339 timestamps (chrono `to_rfc3339`, with or without fractional seconds).
public enum DaemonDate {
    nonisolated(unsafe) private static let fractional: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    nonisolated(unsafe) private static let plain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    public static func parse(_ text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        return fractional.date(from: text) ?? plain.date(from: text)
    }
}

// MARK: - App state

@MainActor
@Observable
public final class AppState {
    // Services
    @ObservationIgnored public let daemon: DaemonClient
    public let power: PowerManager
    public let volumeMonitor: VolumeLifecycleMonitor
    public let themeManager: ThemeManager
    public let fileOpener: FileOpenHelper

    // UI state
    public private(set) var complexityLevel: ComplexityLevel
    public private(set) var workerProfile: WorkerProfile
    public var selectedSection: NavSection = .overview
    public var selectedScanRoots: [String] {
        didSet { defaults.set(selectedScanRoots, forKey: Keys.scanRoots) }
    }
    public var selectedNode: DirNode?
    public var isCollectorPresented = false
    public var isForkItPresented = false
    public var isDryRunPresented = false
    public var isSetupWizardPresented = false
    /// Folders pinned to the sidebar ("Roots"). Persisted.
    public var pinnedRoots: [String] {
        didSet { defaults.set(pinnedRoots, forKey: Keys.pinnedRoots) }
    }
    /// A path the Explorer should drill into on its next update (pinned root, drive, Overview bar).
    public var requestedExplorerPath: String?
    /// True once the first-launch setup wizard finished (or was skipped). Persisted.
    public var setupCompleted: Bool {
        didSet { defaults.set(setupCompleted, forKey: Keys.setupCompleted) }
    }

    // Daemon data
    public var volumes: [VolumeInfo] = []
    public var activeScanSummary: ScanSummary?
    public var scanStatus: ScanStatus?
    public var dupesReport: DuplicateReport?
    public var gitReport: GitDiscoverReport?
    public var parkedProjects: [ParkedProject] = []
    public var transactions: [TransactionRecord] = []
    public private(set) var collectorItems: [CollectorItem] = []
    public private(set) var collectorRevision: Int = 0
    public var pendingPlan: DryRunPlan?
    public private(set) var pendingPlanItems: [CollectorItem] = []
    public private(set) var pendingPlanRevision: Int?
    public var memoryPressure: MemoryPressureInfo?
    public var activeJobs: [ActiveJobInfo] = []
    public var alerts: [DaemonAlert] = []
    public var ejectReadinessByMount: [String: EjectReadiness] = [:]
    public var locksByMount: [String: [OpenFileLock]] = [:]
    public var hygieneByRepo: [String: GitHygieneRecommendation] = [:]
    public var cacheStatus: CacheStatus?
    /// Roots of the last Git discovery; nil means the daemon's smart default roots.
    public private(set) var gitScopeRoots: [String]?
    /// Roots of the last duplicate analysis.
    public private(set) var dupesScopeRoots: [String] = []
    /// When the running scan started (drives elapsed-time displays).
    public private(set) var scanStartedAt: Date?
    /// True after `start()` finished its first daemon refresh (cached data is loaded).
    public private(set) var didFinishInitialLoad = false
    public private(set) var isScanning = false
    public private(set) var isAnalyzing = false
    public private(set) var isRefreshingGit = false
    public private(set) var isRefreshingParked = false
    public private(set) var isRefreshingTransactions = false
    public private(set) var isRunningDryRun = false
    public private(set) var isExecutingPlan = false
    public private(set) var isDaemonConnected = false
    public private(set) var daemonInfo: PingResponse?
    public var statusMessage: String?
    public var lastError: String?

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var telemetryTask: Task<Void, Never>?
    @ObservationIgnored private var started = false

    private enum Keys {
        static let complexity = "CleanTree.complexityLevel"
        static let profile = "CleanTree.workerProfile"
        static let scanRoots = "CleanTree.scanRoots"
        static let pinnedRoots = "CleanTree.pinnedRoots"
        static let setupCompleted = "CleanTree.setupCompleted"
    }

    /// Workspace folders CleanTree prefers over the whole home folder (which drags in `~/Library`).
    public nonisolated static let workspaceFolderNames = ["Personal", "Projects", "Developer"]

    /// True when `path` exists and is a directory.
    public nonisolated static func directoryExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// Existing `~/Personal`, `~/Projects`, `~/Developer` (in that order).
    public nonisolated static func detectedWorkspaceFolders(
        home: String = NSHomeDirectory(),
        fileExists: (String) -> Bool = AppState.directoryExists
    ) -> [String] {
        workspaceFolderNames
            .map { (home as NSString).appendingPathComponent($0) }
            .filter(fileExists)
    }

    /// Smart default scan roots: detected workspace folders, else the home folder.
    public nonisolated static func defaultScanRoots(
        home: String = NSHomeDirectory(),
        fileExists: (String) -> Bool = AppState.directoryExists
    ) -> [String] {
        let workspaces = detectedWorkspaceFolders(home: home, fileExists: fileExists)
        return workspaces.isEmpty ? [home] : workspaces
    }

    public init(
        daemon: DaemonClient? = nil,
        power: PowerManager? = nil,
        volumeMonitor: VolumeLifecycleMonitor? = nil,
        themeManager: ThemeManager? = nil,
        fileOpener: FileOpenHelper? = nil,
        defaults: UserDefaults = .standard,
        homeDirectory: String = NSHomeDirectory(),
        workspaceProbe: (String) -> Bool = AppState.directoryExists
    ) {
        self.daemon = daemon ?? DaemonClient()
        self.power = power ?? PowerManager(defaults: defaults)
        self.volumeMonitor = volumeMonitor ?? VolumeLifecycleMonitor()
        self.themeManager = themeManager ?? ThemeManager(defaults: defaults)
        self.fileOpener = fileOpener ?? FileOpenHelper(defaults: defaults)
        self.defaults = defaults
        self.complexityLevel = defaults.string(forKey: Keys.complexity).flatMap(ComplexityLevel.init(rawValue:)) ?? .simple
        self.workerProfile = defaults.string(forKey: Keys.profile).flatMap(WorkerProfile.init(rawValue:)) ?? .softwareDeveloper
        let workspaces = Self.detectedWorkspaceFolders(home: homeDirectory, fileExists: workspaceProbe)
        self.selectedScanRoots = defaults.stringArray(forKey: Keys.scanRoots)
            ?? (workspaces.isEmpty ? [homeDirectory] : workspaces)
        if let stored = defaults.stringArray(forKey: Keys.pinnedRoots) {
            self.pinnedRoots = stored
        } else {
            self.pinnedRoots = workspaces
            defaults.set(workspaces, forKey: Keys.pinnedRoots)
        }
        self.setupCompleted = defaults.bool(forKey: Keys.setupCompleted)
    }

    // MARK: Derived

    public var visibleSections: [NavSection] {
        NavSection.allCases.filter { $0.minimumComplexity <= complexityLevel }
    }

    public var complexityLabel: String { themeManager.complexityLabel(for: complexityLevel) }

    /// Explorer and Advanced show extra metrics (logical vs on-disk, counts, dates).
    public var showsDetailedMetrics: Bool { complexityLevel >= .explorer }

    /// Advanced shows the forensics side panel.
    public var showsForensicsPanel: Bool { complexityLevel == .advanced }

    public var topSafeWins: [SafeWin] {
        SafeWinRanker.rank(
            SafeWinBuilder.build(dupes: dupesReport, git: gitReport, scan: activeScanSummary, volumes: volumes),
            for: workerProfile
        )
    }

    public var totalReclaimableBytes: UInt64 {
        topSafeWins.reduce(0) { $0 &+ $1.bytes }
    }

    public var collectorTotalBytes: UInt64 {
        collectorItems.reduce(0) { $0 &+ $1.estimatedBytes }
    }

    public var internalVolumes: [VolumeInfo] { volumes.filter(\.isInternal) }
    public var externalVolumes: [VolumeInfo] { volumes.filter { !$0.isInternal } }

    /// Root node for charts: the single scan root, or a virtual root grouping several.
    public var chartRoot: DirNode? {
        guard let roots = activeScanSummary?.roots, !roots.isEmpty else { return nil }
        return roots.count == 1 ? roots[0] : DirNode.virtualRoot(children: roots)
    }

    public var hasBackgroundWork: Bool {
        isScanning || isAnalyzing || isExecutingPlan || !activeJobs.isEmpty
    }

    // MARK: Complexity & profile

    public func setComplexity(_ level: ComplexityLevel) {
        complexityLevel = level
        defaults.set(level.rawValue, forKey: Keys.complexity)
        if !visibleSections.contains(selectedSection) {
            selectedSection = .overview
        }
    }

    /// Updates the profile locally first (UI reorders immediately), then tells the daemon.
    public func setWorkerProfile(_ profile: WorkerProfile) async {
        workerProfile = profile
        defaults.set(profile.rawValue, forKey: Keys.profile)
        do {
            try await daemon.profileSet(profile)
        } catch {
            record(error)
        }
    }

    // MARK: Lifecycle

    /// Connects to the daemon, loads initial data and starts volume/telemetry monitoring.
    public func start() async {
        guard !started else { return }
        started = true
        volumeMonitor.onDidMount = { [weak self] _ in
            guard let self else { return }
            Task { await self.volumesChanged() }
        }
        volumeMonitor.onDidUnmount = { [weak self] mount in
            guard let self else { return }
            self.ejectReadinessByMount[mount] = nil
            self.locksByMount[mount] = nil
            Task { await self.volumesChanged() }
        }
        volumeMonitor.onWillUnmount = { [weak self] mount in
            guard let self else { return }
            Task { await self.prepareEject(mountPoint: mount) }
        }
        volumeMonitor.start()
        syncExternalMountState()
        await refreshAll()
        startTelemetryLoop()
        didFinishInitialLoad = true
    }

    public func stop() {
        telemetryTask?.cancel()
        telemetryTask = nil
        volumeMonitor.stop()
        power.releaseAll()
        started = false
    }

    public func refreshAll() async {
        do {
            daemonInfo = try await daemon.ping()
            isDaemonConnected = true
            lastError = nil
        } catch {
            isDaemonConnected = false
            record(error)
            return
        }
        if let profile = try? await daemon.profileGet() {
            workerProfile = profile
            defaults.set(profile.rawValue, forKey: Keys.profile)
        }
        try? await themeManager.refresh(using: daemon)
        await refreshVolumes()
        await refreshTelemetry()
        await refreshTransactions()
        await refreshParked()
        await loadCachedResults()
    }

    /// Restores the daemon's cached scan, Git and duplicate reports so the app opens instantly.
    /// Older daemons without these methods are ignored silently.
    public func loadCachedResults() async {
        await refreshCacheStatus()
        if activeScanSummary == nil, let latest = try? await daemon.scanLatest() {
            activeScanSummary = latest
        }
        if gitReport == nil, let latest = try? await daemon.gitLatest() {
            gitReport = latest
        }
        if dupesReport == nil, let latest = try? await daemon.dupesLatest() {
            dupesReport = latest
            dupesScopeRoots = latest.scannedRoots
        }
    }

    public func refreshCacheStatus() async {
        if let status = try? await daemon.cacheStatus() {
            cacheStatus = status
        }
    }

    // MARK: Setup wizard

    /// Opens the first-launch wizard once: only when setup never finished and nothing is cached.
    /// Called from the main window, never from `init`, so unit tests stay non-interactive.
    public func autoPromptSetupIfNeeded() {
        guard !setupCompleted, activeScanSummary == nil, !isSetupWizardPresented else { return }
        isSetupWizardPresented = true
    }

    public func presentSetupWizard() {
        isSetupWizardPresented = true
    }

    public func completeSetup() {
        setupCompleted = true
        isSetupWizardPresented = false
    }

    // MARK: Pinned roots

    public func isRootPinned(_ path: String) -> Bool {
        pinnedRoots.contains(Self.normalize(path))
    }

    public func pinRoot(_ path: String) {
        let normalized = Self.normalize(path)
        guard !normalized.isEmpty, !pinnedRoots.contains(normalized) else { return }
        pinnedRoots.append(normalized)
    }

    public func unpinRoot(_ path: String) {
        let normalized = Self.normalize(path)
        pinnedRoots.removeAll { $0 == normalized }
    }

    private func startTelemetryLoop() {
        telemetryTask?.cancel()
        telemetryTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled else { return }
                await self.refreshTelemetry()
            }
        }
    }

    // MARK: Refresh

    public func refreshVolumes() async {
        do {
            volumes = try await daemon.volumesList()
        } catch {
            record(error)
        }
        syncExternalMountState()
    }

    public func refreshTelemetry() async {
        do {
            memoryPressure = try await daemon.systemMemory()
            activeJobs = try await daemon.daemonJobs()
            alerts = try await daemon.daemonAlerts()
            isDaemonConnected = true
        } catch {
            activeJobs = []
            isDaemonConnected = false
        }
        syncPowerJobState()
    }

    public func refreshTransactions() async {
        isRefreshingTransactions = true
        defer { isRefreshingTransactions = false }
        do {
            transactions = try await daemon.txnHistory()
        } catch {
            record(error)
        }
    }

    public func refreshParked() async {
        isRefreshingParked = true
        defer { isRefreshingParked = false }
        do {
            parkedProjects = try await daemon.listParked()
        } catch {
            record(error)
        }
    }

    /// Git discovery. With `roots == nil` the daemon uses its smart default roots
    /// (`~/Personal`, `~/Projects`, `~/Developer`, agent worktree folders, `/Volumes/*`)
    /// instead of crawling the whole home folder.
    public func refreshGit(roots: [String]? = nil, includeGithub: Bool = false) async {
        isRefreshingGit = true
        defer { isRefreshingGit = false }
        let scoped = roots.map { $0.map(Self.normalize) }
        gitScopeRoots = scoped
        let request = GitDiscoverRequest(roots: scoped ?? [], includeGithub: includeGithub)
        do {
            gitReport = includeGithub ? try await daemon.gitRefreshGithub(request) : try await daemon.gitDiscover(request)
        } catch {
            record(error)
        }
    }

    /// Duplicate & bloat analysis of `roots` (default: the selected scan roots), files >= 4 KiB.
    public func refreshDuplicates(roots: [String]? = nil) async {
        let scope = (roots ?? selectedScanRoots).map(Self.normalize)
        dupesScopeRoots = scope
        isAnalyzing = true
        syncPowerJobState()
        defer {
            isAnalyzing = false
            syncPowerJobState()
        }
        let worktrees = gitReport?.families.flatMap { $0.worktrees.map(\.path) } ?? []
        do {
            dupesReport = try await daemon.dupesAnalyze(
                DupesAnalyzeRequest(roots: scope, minFileSizeBytes: 4096, worktreeRoots: worktrees)
            )
        } catch {
            record(error)
        }
    }

    public func refreshLocks(mountPoint: String) async {
        do {
            locksByMount[mountPoint] = try await daemon.systemLocks(mountPoint: mountPoint)
        } catch {
            record(error)
        }
    }

    public func refreshLocksForExternalVolumes() async {
        for volume in externalVolumes {
            await refreshLocks(mountPoint: volume.mountPoint)
        }
    }

    private func volumesChanged() async {
        volumeMonitor.refreshMountedVolumes()
        await refreshVolumes()
    }

    private func syncExternalMountState() {
        let external = volumes.contains { !$0.isInternal && $0.mountPoint.hasPrefix("/Volumes/") }
        power.updateExternalDriveMounted(external || volumeMonitor.hasExternalVolumeMounted)
    }

    private func syncPowerJobState() {
        power.updateJobActive(hasBackgroundWork)
    }

    // MARK: Scan

    /// Scans the selected roots. `incremental` lets the daemon re-walk only FSEvents-dirty
    /// subtrees of its cached scan; `maxDepth` keeps returned trees compact while totals stay
    /// exact. `analyze` follows up with Git discovery and duplicate analysis.
    public func runScan(incremental: Bool = true, maxDepth: Int = 6, analyze: Bool = true) async {
        guard !isScanning else { return }
        let roots = selectedScanRoots.isEmpty ? Self.defaultScanRoots() : selectedScanRoots
        guard let summary = await performScan(roots: roots, maxDepth: maxDepth, incremental: incremental) else { return }
        activeScanSummary = summary
        selectedNode = nil
        if analyze {
            await analyzeAfterScan()
        }
        await refreshCacheStatus()
    }

    /// A full (non-incremental) rescan of the selected roots.
    public func runFullScan() async {
        await runScan(incremental: false)
    }

    /// Runs one scan job to completion and returns its summary (nil on failure or cancellation).
    private func performScan(roots: [String], maxDepth: Int?, incremental: Bool) async -> ScanSummary? {
        guard !isScanning else {
            statusMessage = "A scan is already running."
            return nil
        }
        isScanning = true
        scanStartedAt = Date()
        syncPowerJobState()
        statusMessage = "\(themeManager.copy.verbScan): \(roots.map { ($0 as NSString).lastPathComponent }.joined(separator: ", "))"
        defer {
            isScanning = false
            scanStartedAt = nil
            syncPowerJobState()
        }
        do {
            var status = try await daemon.scanStart(ScanRequest(roots: roots, maxDepth: maxDepth, incremental: incremental))
            scanStatus = status
            while status.state == .queued || status.state == .running {
                try await Task.sleep(for: .milliseconds(400))
                status = try await daemon.scanStatus(jobId: status.jobId)
                scanStatus = status
            }
            guard status.state == .completed else {
                lastError = status.error ?? "Scan \(status.state.rawValue)"
                return nil
            }
            let summary = try await daemon.scanResult(jobId: status.jobId)
            var message = "Scanned \(status.filesScanned) files · \(ByteText.format(status.bytesScanned))"
            if summary.incrementalUsed {
                message += " · Smart Refresh re-scanned \(summary.rescannedSubtrees) changed folder\(summary.rescannedSubtrees == 1 ? "" : "s")"
            }
            statusMessage = message
            return summary
        } catch is CancellationError {
            statusMessage = "Scan cancelled."
            return nil
        } catch {
            record(error)
            return nil
        }
    }

    // MARK: Focused drill-down

    /// Jumps to `path` (a pinned root, a drive or an Overview folder bar) in the Explorer,
    /// scanning just that folder when the active scan does not cover it in detail.
    /// The system volume (`/`) maps to the current scan roots instead of a whole-disk crawl.
    public func focusAndScanRoot(_ path: String, switchToExplorer: Bool = true) async {
        let target = Self.normalize(path)
        if switchToExplorer { selectedSection = .explorer }
        if target == "/" {
            if activeScanSummary == nil {
                await runScan()
            }
            requestedExplorerPath = ""
            return
        }
        let roots = activeScanSummary?.roots ?? []
        if let node = roots.lazy.compactMap({ $0.find(path: target) }).first, !node.isTruncated {
            requestedExplorerPath = target
            return
        }
        // Inside a scanned root but below its depth limit: re-scan the deepest truncated
        // ancestor deep enough to reach the target, so the graft keeps totals exact.
        var scanPath = target
        var depth = 6
        if let ancestor = roots.lazy.compactMap({ $0.deepestAncestor(of: target) }).first, ancestor.isTruncated {
            scanPath = ancestor.path
            depth += Self.componentDistance(from: ancestor.path, to: target)
        }
        guard let scanned = await performScan(roots: [scanPath], maxDepth: depth, incremental: false) else { return }
        activeScanSummary = ScanTreeMerge.merge(scanned, into: activeScanSummary)
        requestedExplorerPath = target
    }

    /// Re-scans `path` even when the active scan already covers it, then focuses it.
    public func rescanRoot(_ path: String, switchToExplorer: Bool = true) async {
        let target = Self.normalize(path)
        if switchToExplorer { selectedSection = .explorer }
        guard target != "/" else {
            await runScan()
            requestedExplorerPath = ""
            return
        }
        guard let scanned = await performScan(roots: [target], maxDepth: 6, incremental: false) else { return }
        activeScanSummary = ScanTreeMerge.merge(scanned, into: activeScanSummary)
        requestedExplorerPath = target
    }

    /// Scans a folder whose children were truncated at `max_depth`, grafts the result into the
    /// active scan and asks the Explorer to drill into it. Returns the freshly scanned node.
    @discardableResult
    public func scanSubfolderForDrillDown(_ path: String) async -> DirNode? {
        let target = Self.normalize(path)
        guard let scanned = await performScan(roots: [target], maxDepth: 5, incremental: false),
              let scannedRoot = scanned.roots.first
        else { return nil }
        let merged = ScanTreeMerge.merge(scanned, into: activeScanSummary)
        activeScanSummary = merged
        requestedExplorerPath = target
        return merged.roots.lazy.compactMap { $0.find(path: target) }.first ?? scannedRoot
    }

    nonisolated static func componentDistance(from ancestor: String, to descendant: String) -> Int {
        max(0, (descendant as NSString).pathComponents.count - (ancestor as NSString).pathComponents.count)
    }

    /// Git discovery and duplicate analysis feed the Safe Wins list.
    public func analyzeAfterScan() async {
        isAnalyzing = true
        syncPowerJobState()
        await refreshGit()
        await refreshDuplicates()
        isAnalyzing = false
        syncPowerJobState()
    }

    // MARK: Collector

    nonisolated static func normalize(_ path: String) -> String {
        var result = (path as NSString).standardizingPath
        while result.count > 1 && result.hasSuffix("/") { result.removeLast() }
        return result
    }

    /// The path an item changes: the duplicate for clone-dedup, otherwise the source.
    nonisolated static func targetPath(of item: CollectorItem) -> String {
        if item.action == .apfsCloneDedup, let destination = item.destinationPath {
            return normalize(destination)
        }
        return normalize(item.sourcePath)
    }

    nonisolated static func removesWholeTree(_ action: ActionKind) -> Bool {
        action == .moveToTrash || action == .permanentDelete || action == .pruneWorktree
    }

    /// Stages an item, de-duplicating by target path:
    /// - same target and action: ignored;
    /// - inside a folder already staged for removal: ignored;
    /// - same target, other action, or a folder staged for removal that contains staged items:
    ///   the earlier items are replaced.
    @discardableResult
    public func stageToCollector(_ item: CollectorItem) -> CollectorStagingResult {
        let target = Self.targetPath(of: item)
        if collectorItems.contains(where: { Self.targetPath(of: $0) == target && $0.action == item.action }) {
            return .alreadyStaged
        }
        if let parent = collectorItems.first(where: {
            Self.removesWholeTree($0.action) && target.hasPrefix(Self.targetPath(of: $0) + "/")
        }) {
            return .coveredByParent(parentPath: Self.targetPath(of: parent))
        }
        let before = collectorItems.count
        collectorItems.removeAll { existing in
            let existingTarget = Self.targetPath(of: existing)
            if existingTarget == target { return true }
            return Self.removesWholeTree(item.action) && existingTarget.hasPrefix(target + "/")
        }
        let replaced = before - collectorItems.count
        collectorItems.append(item)
        invalidatePendingPlan()
        return replaced > 0 ? .replaced(count: replaced) : .staged
    }

    private func invalidatePendingPlan() {
        collectorRevision &+= 1
        pendingPlan = nil
        pendingPlanItems = []
        pendingPlanRevision = nil
    }

    @discardableResult
    public func stageToCollector(node: DirNode, action: ActionKind = .moveToTrash, destinationPath: String? = nil) -> CollectorStagingResult {
        stageToCollector(CollectorItem(
            action: action,
            sourcePath: node.path,
            destinationPath: destinationPath,
            estimatedBytes: node.physicalBytes,
            label: node.name,
            category: node.category
        ))
    }

    @discardableResult
    public func stageToCollector(path: String, bytes: UInt64, label: String? = nil, category: NodeCategory? = nil, action: ActionKind = .moveToTrash) -> CollectorStagingResult {
        stageToCollector(CollectorItem(
            action: action,
            sourcePath: path,
            estimatedBytes: bytes,
            label: label ?? (path as NSString).lastPathComponent,
            category: category
        ))
    }

    /// Stages every item of a safe win; returns how many were newly staged.
    @discardableResult
    public func stageToCollector(win: SafeWin) -> Int {
        win.items.reduce(0) { $0 + (stageToCollector($1).didStage ? 1 : 0) }
    }

    @discardableResult
    public func stageToCollector(bloat: BloatItem) -> CollectorStagingResult {
        stageToCollector(CollectorItem(
            action: bloat.kind == .appleDouble ? .cleanAppleDouble : .moveToTrash,
            sourcePath: bloat.path,
            estimatedBytes: bloat.physicalBytes,
            label: bloat.description,
            category: .regenerableCache
        ))
    }

    public func removeCollectorItem(id: String) {
        guard !isRunningDryRun && !isExecutingPlan else { return }
        collectorItems.removeAll { $0.id == id }
        invalidatePendingPlan()
    }

    public func clearCollector() {
        guard !isRunningDryRun && !isExecutingPlan else { return }
        collectorItems.removeAll()
        invalidatePendingPlan()
    }

    public func isStaged(path: String) -> Bool {
        let target = Self.normalize(path)
        return collectorItems.contains { existing in
            let staged = Self.targetPath(of: existing)
            return staged == target || (Self.removesWholeTree(existing.action) && target.hasPrefix(staged + "/"))
        }
    }

    // MARK: Transactions

    public func dismissDryRunPlan() {
        pendingPlan = nil
        pendingPlanItems = []
        pendingPlanRevision = nil
        isDryRunPresented = false
    }

    /// Asks the daemon to validate a frozen snapshot of the collector and presents the dry-run sheet.
    public func runDryRun() async {
        guard !collectorItems.isEmpty else {
            statusMessage = "\(themeManager.copy.collectorTitle) is empty."
            return
        }
        let snapshotItems = collectorItems
        let snapshotRevision = collectorRevision
        isRunningDryRun = true
        defer { isRunningDryRun = false }
        do {
            let plan = try await daemon.txnDryRun(items: snapshotItems)
            // Discard stale dry-run results if the Collector changed while planning was in flight.
            guard collectorRevision == snapshotRevision else {
                statusMessage = "\(themeManager.copy.collectorTitle) changed while validating; run Dry-Run again."
                return
            }
            pendingPlan = plan
            pendingPlanItems = snapshotItems
            pendingPlanRevision = snapshotRevision
            isDryRunPresented = true
        } catch {
            record(error)
        }
    }

    /// Executes a reviewed `ExecutePlanRequest` from `DryRunConfirmSheet`, returning the result
    /// while leaving `isDryRunPresented` open so the sheet can display the completion receipt.
    public func executeDryRunRequest(_ request: ExecutePlanRequest) async -> Result<TransactionRecord, Error> {
        guard let plan = pendingPlan,
              plan.planId == request.planId,
              pendingPlanRevision == collectorRevision,
              !pendingPlanItems.isEmpty
        else {
            let err = NSError(
                domain: "CleanTree",
                code: 409,
                userInfo: [NSLocalizedDescriptionKey: "Dry-run plan is stale or invalidated; run Dry-Run again."]
            )
            record(err)
            return .failure(err)
        }
        let frozenRequest = ExecutePlanRequest(
            planId: plan.planId,
            items: pendingPlanItems,
            force: request.force
        )
        isExecutingPlan = true
        syncPowerJobState()
        defer {
            isExecutingPlan = false
            syncPowerJobState()
        }
        do {
            let txn = try await daemon.txnExecute(frozenRequest)
            transactions.insert(txn, at: 0)
            if txn.status == .completed {
                collectorItems.removeAll()
                collectorRevision &+= 1
            } else if let errorText = txn.error {
                lastError = errorText
            }
            statusMessage = txn.summary
            await refreshVolumes()
            await refreshTransactions()
            await refreshParked()
            return .success(txn)
        } catch {
            record(error)
            return .failure(error)
        }
    }

    /// Executes the pending dry-run plan. Blocked plans run only with `force`.
    @discardableResult
    public func executePlan(force: Bool = false) async -> TransactionRecord? {
        guard let plan = pendingPlan,
              pendingPlanRevision == collectorRevision,
              !pendingPlanItems.isEmpty
        else {
            lastError = "Run a fresh dry run before executing."
            return nil
        }
        guard plan.canExecute || force else {
            lastError = plan.blockers.first ?? "The plan has blockers."
            return nil
        }
        let frozenRequest = ExecutePlanRequest(
            planId: plan.planId,
            items: pendingPlanItems,
            force: force
        )
        isExecutingPlan = true
        syncPowerJobState()
        defer {
            isExecutingPlan = false
            syncPowerJobState()
        }
        do {
            let txn = try await daemon.txnExecute(frozenRequest)
            transactions.insert(txn, at: 0)
            if txn.status == .completed {
                collectorItems.removeAll()
                collectorRevision &+= 1
            } else if let errorText = txn.error {
                lastError = errorText
            }
            pendingPlan = nil
            pendingPlanItems = []
            pendingPlanRevision = nil
            isDryRunPresented = false
            statusMessage = txn.summary
            await refreshVolumes()
            await refreshTransactions()
            return txn
        } catch {
            record(error)
            return nil
        }
    }

    /// Undoes `transactionId`, or the most recent undoable transaction when nil.
    @discardableResult
    public func undoTransaction(_ transactionId: String? = nil) async -> TransactionRecord? {
        guard let id = transactionId ?? transactions.first(where: { $0.undoable && $0.status != .undone })?.id else {
            statusMessage = "Nothing to undo."
            return nil
        }
        do {
            let txn = try await daemon.txnUndo(transactionId: id)
            statusMessage = "Undid: \(txn.summary)"
            await refreshTransactions()
            await refreshVolumes()
            return txn
        } catch {
            record(error)
            return nil
        }
    }

    // MARK: Eject

    @discardableResult
    public func prepareEject(mountPoint: String) async -> EjectReadiness? {
        do {
            let readiness = try await daemon.prepareEject(mountPoint: mountPoint)
            ejectReadinessByMount[mountPoint] = readiness
            locksByMount[mountPoint] = readiness.blockingProcesses
            return readiness
        } catch {
            record(error)
            return nil
        }
    }

    /// Releases daemon handles, then ejects when nothing blocks; otherwise surfaces the blockers.
    public func safeEject(mountPoint: String) async {
        guard let readiness = await prepareEject(mountPoint: mountPoint) else { return }
        guard readiness.safeToEject else {
            statusMessage = readiness.summary
            return
        }
        do {
            try await volumeMonitor.eject(mountPoint: mountPoint)
            statusMessage = "\(themeManager.copy.verbEject): \(readiness.volumeName) is safe to remove."
        } catch {
            volumeMonitor.clearRecentWillUnmount(mountPoint)
            record(error)
        }
    }

    // MARK: Workflow Actions (Git Hygiene, ForkIt, Consolidator, Travel)

    public func analyzeGitHygiene(repoPath: String, profile: WorkerProfile) async -> GitHygieneRecommendation? {
        do {
            let rec = try await daemon.gitHygieneAnalyze(GitHygieneRequest(repoPath: repoPath, profile: profile))
            hygieneByRepo[repoPath] = rec
            return rec
        } catch {
            record(error)
            return nil
        }
    }

    public func applyProfileGitignore(_ request: GitApplyGitignoreRequest) async -> GitApplyGitignoreResult? {
        do {
            let result = try await daemon.gitApplyGitignore(request)
            if result.applied {
                statusMessage = "Added \(result.addedEntries.count) .gitignore rules to \(result.gitignorePath)"
                _ = await analyzeGitHygiene(repoPath: request.repoPath, profile: request.profile)
            }
            return result
        } catch {
            record(error)
            return nil
        }
    }

    public func forkitPreview(_ request: ForkItRequest) async -> Result<ForkItResult, Error> {
        do {
            return .success(try await daemon.forkitPreview(request))
        } catch {
            record(error)
            return .failure(error)
        }
    }

    public func forkitClone(_ request: ForkItRequest) async -> Result<ForkItResult, Error> {
        isExecutingPlan = true
        syncPowerJobState()
        defer {
            isExecutingPlan = false
            syncPowerJobState()
        }
        do {
            let result = try await daemon.forkitClone(request)
            statusMessage = "Cloned \(result.repoName) to \(result.destinationPath)"
            await refreshParked()
            await refreshVolumes()
            return .success(result)
        } catch {
            record(error)
            return .failure(error)
        }
    }

    public func setVolumeRole(_ request: SetVolumeRoleRequest) async {
        do {
            _ = try await daemon.setVolumeRole(mountPoint: request.mountPoint, role: request.role)
            await refreshVolumes()
        } catch {
            record(error)
        }
    }

    public func buildFormatSwapPlan(_ request: DriveFormatSwapRequest) async -> Result<DriveFormatSwapPlan, Error> {
        do {
            return .success(try await daemon.formatSwapPlan(request))
        } catch {
            record(error)
            return .failure(error)
        }
    }

    public func travelSync(_ request: TravelSyncRequest) async -> Result<ParkedProject, Error> {
        do {
            let updated = try await daemon.travelSync(request)
            await refreshParked()
            return .success(updated)
        } catch {
            record(error)
            return .failure(error)
        }
    }

    public func travelReconcile(_ request: TravelSyncRequest) async -> Result<ParkedProject, Error> {
        do {
            let updated = try await daemon.travelReconcile(request)
            await refreshParked()
            return .success(updated)
        } catch {
            record(error)
            return .failure(error)
        }
    }

    public func rehydrate(_ request: RehydrateRequest) async -> Result<RehydrateResult, Error> {
        do {
            let result = try await daemon.rehydrate(request)
            await refreshParked()
            return .success(result)
        } catch {
            record(error)
            return .failure(error)
        }
    }

    public func undoTransactionResult(_ transactionId: String) async -> Result<TransactionRecord, Error> {
        do {
            let txn = try await daemon.txnUndo(transactionId: transactionId)
            statusMessage = "Undid: \(txn.summary)"
            await refreshTransactions()
            await refreshVolumes()
            await refreshParked()
            return .success(txn)
        } catch {
            record(error)
            return .failure(error)
        }
    }

    // MARK: Themes

    public func importTheme(from url: URL) async {
        do {
            let pack = try await themeManager.importZip(at: url, using: daemon)
            statusMessage = "Imported theme \(pack.name) by \(pack.author)"
        } catch {
            record(error)
        }
    }

    // MARK: Errors

    public func record(_ error: any Error) {
        lastError = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
    }
}
