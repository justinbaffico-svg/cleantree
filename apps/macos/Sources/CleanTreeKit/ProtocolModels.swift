import Foundation

// MARK: - Dynamic JSON Value

public enum JSONValue: Sendable, Codable, Hashable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let boolVal = try? container.decode(Bool.self) {
            self = .bool(boolVal)
        } else if let intVal = try? container.decode(Int64.self) {
            self = .int(intVal)
        } else if let doubleVal = try? container.decode(Double.self) {
            self = .double(doubleVal)
        } else if let strVal = try? container.decode(String.self) {
            self = .string(strVal)
        } else if let arrVal = try? container.decode([JSONValue].self) {
            self = .array(arrVal)
        } else if let objVal = try? container.decode([String: JSONValue].self) {
            self = .object(objVal)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported JSON value"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let v):
            try container.encode(v)
        case .int(let v):
            try container.encode(v)
        case .double(let v):
            try container.encode(v)
        case .string(let v):
            try container.encode(v)
        case .array(let v):
            try container.encode(v)
        case .object(let v):
            try container.encode(v)
        }
    }
}

// MARK: - JSON-RPC 2.0

public enum JsonRpcId: Sendable, Codable, Hashable {
    case number(Int64)
    case string(String)
    case null

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let n = try? container.decode(Int64.self) {
            self = .number(n)
        } else if let s = try? container.decode(String.self) {
            self = .string(s)
        } else {
            throw DecodingError.typeMismatch(
                JsonRpcId.self,
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "Invalid JsonRpcId")
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .number(let n): try container.encode(n)
        case .string(let s): try container.encode(s)
        case .null: try container.encodeNil()
        }
    }
}

public struct JsonRpcRequest: Sendable, Codable, Hashable {
    public let jsonrpc: String
    public let id: JsonRpcId
    public let method: String
    public let params: JSONValue

    public init(id: JsonRpcId, method: String, params: JSONValue = .object([:])) {
        self.jsonrpc = "2.0"
        self.id = id
        self.method = method
        self.params = params
    }
}

public struct JsonRpcErrorPayload: Sendable, Codable, Hashable, Error {
    public let code: Int64
    public let message: String
    public let data: JSONValue?
}

public struct JsonRpcResponse: Sendable, Codable, Hashable {
    public let jsonrpc: String
    public let id: JsonRpcId
    public let result: JSONValue?
    public let error: JsonRpcErrorPayload?
}

public struct JsonRpcNotification: Sendable, Codable, Hashable {
    public let jsonrpc: String
    public let method: String
    public let params: JSONValue
}

public enum RpcMethod {
    public static let ping = "ping"
    public static let volumesList = "volumes.list"
    public static let volumesSetRole = "volumes.set_role"
    public static let volumesFormatSwapPlan = "volumes.format_swap_plan"
    public static let scanStart = "scan.start"
    public static let scanStatus = "scan.status"
    public static let scanResult = "scan.result"
    public static let scanLatest = "scan.latest"
    public static let gitLatest = "git.latest"
    public static let dupesLatest = "dupes.latest"
    public static let cacheStatus = "cache.status"
    public static let dupesAnalyze = "dupes.analyze"
    public static let gitDiscover = "git.discover"
    public static let gitRefreshGithub = "git.refresh_github"
    public static let gitForkitPreview = "git.forkit_preview"
    public static let gitForkitClone = "git.forkit_clone"
    public static let gitHygieneAnalyze = "git.hygiene_analyze"
    public static let gitApplyGitignore = "git.apply_gitignore"
    public static let profileGet = "profile.get"
    public static let profileSet = "profile.set"
    public static let txnDryRun = "txn.dry_run"
    public static let txnExecute = "txn.execute"
    public static let txnHistory = "txn.history"
    public static let txnUndo = "txn.undo"
    public static let projectsListParked = "projects.list_parked"
    public static let projectsTravelSync = "projects.travel_sync"
    public static let projectsTravelReconcile = "projects.travel_reconcile"
    public static let projectsRehydrate = "projects.rehydrate"
    public static let systemMemory = "system.memory"
    public static let systemLocks = "system.locks"
    public static let systemPrepareEject = "system.prepare_eject"
    public static let themesList = "themes.list"
    public static let themesImportZip = "themes.import_zip"
    public static let daemonJobs = "daemon.jobs"
    public static let daemonAlerts = "daemon.alerts"
    public static let notifyScanProgress = "scan.progress"
    public static let notifyDaemonAlert = "daemon.alert"
}

public struct PingResponse: Sendable, Codable, Hashable {
    public let service: String
    public let version: String
    public let pid: UInt32
    public let socketPath: String
    public let uptimeSecs: UInt64

    enum CodingKeys: String, CodingKey {
        case service, version, pid
        case socketPath = "socket_path"
        case uptimeSecs = "uptime_secs"
    }
}

// MARK: - Volumes & Drive Advisor

public enum FileSystemType: String, Sendable, Codable, Hashable, CaseIterable {
    case apfs
    case exfat = "ex_fat"
    case hfsPlus = "hfs_plus"
    case smb
    case other

    public init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "apfs": self = .apfs
        case "ex_fat", "exfat": self = .exfat
        case "hfs_plus": self = .hfsPlus
        case "smb": self = .smb
        default: self = .other
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .apfs: try c.encode("apfs")
        case .exfat: try c.encode("ex_fat")
        case .hfsPlus: try c.encode("hfs_plus")
        case .smb: try c.encode("smb")
        case .other: try c.encode("other")
        }
    }
}

public enum VolumeRole: String, Sendable, Codable, Hashable, CaseIterable {
    case system
    case activeProjects = "active_projects"
    case backupVault = "backup_vault"
    case travelScratch = "travel_scratch"
    case unassigned
}

public struct VolumeInfo: Sendable, Codable, Hashable, Identifiable {
    public var id: String { mountPoint }
    public let mountPoint: String
    public let name: String
    public let deviceNode: String?
    public let fsType: FileSystemType
    public let fsRawName: String
    public let totalBytes: UInt64
    public let usedBytes: UInt64
    public let freeBytes: UInt64
    public let purgeableBytes: UInt64?
    public let isInternal: Bool
    public let isRemovable: Bool
    public let supportsClonefile: Bool
    public let supportsSymlinks: Bool
    public let supportsHardlinks: Bool
    public let supportsPosixPerms: Bool
    public let role: VolumeRole
    public let warnings: [String]
    public let recommendedUses: [String]
    public let appleDoubleCount: UInt64?

    enum CodingKeys: String, CodingKey {
        case mountPoint = "mount_point"
        case name
        case deviceNode = "device_node"
        case fsType = "fs_type"
        case fsRawName = "fs_raw_name"
        case totalBytes = "total_bytes"
        case usedBytes = "used_bytes"
        case freeBytes = "free_bytes"
        case purgeableBytes = "purgeable_bytes"
        case isInternal = "is_internal"
        case isRemovable = "is_removable"
        case supportsClonefile = "supports_clonefile"
        case supportsSymlinks = "supports_symlinks"
        case supportsHardlinks = "supports_hardlinks"
        case supportsPosixPerms = "supports_posix_perms"
        case role, warnings
        case recommendedUses = "recommended_uses"
        case appleDoubleCount = "apple_double_count"
    }
}

public struct SetVolumeRoleRequest: Sendable, Codable, Hashable {
    public let mountPoint: String
    public let role: VolumeRole

    public init(mountPoint: String, role: VolumeRole) {
        self.mountPoint = mountPoint
        self.role = role
    }

    enum CodingKeys: String, CodingKey {
        case mountPoint = "mount_point"
        case role
    }
}

public struct FormatSwapStep: Sendable, Codable, Hashable, Identifiable {
    public var id: UInt32 { stepNumber }
    public let stepNumber: UInt32
    public let title: String
    public let description: String
    public let commandPreview: String?
    public let verified: Bool
    public let requiresManualAction: Bool

    enum CodingKeys: String, CodingKey {
        case stepNumber = "step_number"
        case title, description
        case commandPreview = "command_preview"
        case verified
        case requiresManualAction = "requires_manual_action"
    }
}

public struct DriveFormatSwapRequest: Sendable, Codable, Hashable {
    public let sourceMount: String
    public let stagingMount: String
    public let targetFs: FileSystemType?

    public init(sourceMount: String, stagingMount: String, targetFs: FileSystemType? = nil) {
        self.sourceMount = sourceMount
        self.stagingMount = stagingMount
        self.targetFs = targetFs
    }

    enum CodingKeys: String, CodingKey {
        case sourceMount = "source_mount"
        case stagingMount = "staging_mount"
        case targetFs = "target_fs"
    }
}

public struct DriveFormatSwapPlan: Sendable, Codable, Hashable {
    public let sourceMount: String
    public let sourceName: String
    public let sourceFs: FileSystemType
    public let targetFs: FileSystemType
    public let stagingMount: String
    public let stagingName: String
    public let fileCount: UInt64
    public let totalBytes: UInt64
    public let stagingFreeBytes: UInt64
    public let hasSufficientSpace: Bool
    public let estimatedMinutes: UInt32
    public let verifiedSteps: [FormatSwapStep]
    public let warnings: [String]
    public let diskUtilityHandoffNote: String

    enum CodingKeys: String, CodingKey {
        case sourceMount = "source_mount"
        case sourceName = "source_name"
        case sourceFs = "source_fs"
        case targetFs = "target_fs"
        case stagingMount = "staging_mount"
        case stagingName = "staging_name"
        case fileCount = "file_count"
        case totalBytes = "total_bytes"
        case stagingFreeBytes = "staging_free_bytes"
        case hasSufficientSpace = "has_sufficient_space"
        case estimatedMinutes = "estimated_minutes"
        case verifiedSteps = "verified_steps"
        case warnings
        case diskUtilityHandoffNote = "disk_utility_handoff_note"
    }
}

// MARK: - Scan & Tree

public enum NodeCategory: String, Sendable, Codable, Hashable, CaseIterable {
    case code
    case worktree
    case regenerableCache = "regenerable_cache"
    case videoProject = "video_project"
    case media
    case documents
    case archive
    case agentData = "agent_data"
    case system
    case other
}

public struct ScanRequest: Sendable, Codable, Hashable {
    public let roots: [String]
    public let includeHidden: Bool
    public let maxDepth: Int?
    public let detectVideo: Bool
    public let detectApfsSnapshots: Bool
    /// Re-scan only subtrees the daemon's FSEvents monitor marked dirty since the cached scan.
    public let incremental: Bool

    public init(
        roots: [String],
        includeHidden: Bool = true,
        maxDepth: Int? = nil,
        detectVideo: Bool = true,
        detectApfsSnapshots: Bool = true,
        incremental: Bool = false
    ) {
        self.roots = roots
        self.includeHidden = includeHidden
        self.maxDepth = maxDepth
        self.detectVideo = detectVideo
        self.detectApfsSnapshots = detectApfsSnapshots
        self.incremental = incremental
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        roots = try container.decode([String].self, forKey: .roots)
        includeHidden = try container.decode(Bool.self, forKey: .includeHidden)
        maxDepth = try container.decodeIfPresent(Int.self, forKey: .maxDepth)
        detectVideo = try container.decode(Bool.self, forKey: .detectVideo)
        detectApfsSnapshots = try container.decode(Bool.self, forKey: .detectApfsSnapshots)
        incremental = try container.decodeIfPresent(Bool.self, forKey: .incremental) ?? false
    }

    enum CodingKeys: String, CodingKey {
        case roots
        case includeHidden = "include_hidden"
        case maxDepth = "max_depth"
        case detectVideo = "detect_video"
        case detectApfsSnapshots = "detect_apfs_snapshots"
        case incremental
    }
}

public enum ScanJobState: String, Sendable, Codable, Hashable {
    case queued, running, completed, cancelled, failed
}

public struct ScanStatus: Sendable, Codable, Hashable {
    public let jobId: String
    public let state: ScanJobState
    public let roots: [String]
    public let filesScanned: UInt64
    public let dirsScanned: UInt64
    public let bytesScanned: UInt64
    public let currentPath: String?
    public let startedAt: String
    public let finishedAt: String?
    public let error: String?

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case state, roots
        case filesScanned = "files_scanned"
        case dirsScanned = "dirs_scanned"
        case bytesScanned = "bytes_scanned"
        case currentPath = "current_path"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case error
    }
}

public struct ScanProgress: Sendable, Codable, Hashable {
    public let jobId: String
    public let filesScanned: UInt64
    public let dirsScanned: UInt64
    public let bytesScanned: UInt64
    public let currentPath: String?

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case filesScanned = "files_scanned"
        case dirsScanned = "dirs_scanned"
        case bytesScanned = "bytes_scanned"
        case currentPath = "current_path"
    }
}

public struct DirNode: Sendable, Codable, Hashable, Identifiable {
    public var id: String { path }
    public let path: String
    public let name: String
    public let logicalBytes: UInt64
    public let physicalBytes: UInt64
    public let fileCount: UInt64
    public let dirCount: UInt64
    public let createdAt: String?
    public let modifiedAt: String?
    public let category: NodeCategory
    public let children: [DirNode]
    public let badges: [String]
    public let isDir: Bool
    public let isSymlink: Bool
    public let inode: UInt64?
    public let hardlinkCount: UInt32?

    enum CodingKeys: String, CodingKey {
        case path, name
        case logicalBytes = "logical_bytes"
        case physicalBytes = "physical_bytes"
        case fileCount = "file_count"
        case dirCount = "dir_count"
        case createdAt = "created_at"
        case modifiedAt = "modified_at"
        case category, children, badges
        case isDir = "is_dir"
        case isSymlink = "is_symlink"
        case inode
        case hardlinkCount = "hardlink_count"
    }
}

public struct ApfsSnapshotInfo: Sendable, Codable, Hashable, Identifiable {
    public var id: String { "\(volumeMount)::\(snapshotName)" }
    public let volumeMount: String
    public let snapshotName: String
    public let createdAt: String?

    enum CodingKeys: String, CodingKey {
        case volumeMount = "volume_mount"
        case snapshotName = "snapshot_name"
        case createdAt = "created_at"
    }
}

public enum NleKind: String, Sendable, Codable, Hashable {
    case premiere
    case finalCut = "final_cut"
    case daVinci = "da_vinci"
    case genericVideo = "generic_video"
}

public struct VideoProjectInfo: Sendable, Codable, Hashable, Identifiable {
    public var id: String { root }
    public let root: String
    public let name: String
    public let nleKind: NleKind
    public let projectFiles: [String]
    public let mediaBytes: UInt64
    public let regenerableCacheBytes: UInt64
    public let cachePaths: [String]
    public let relinkWarnings: [String]

    enum CodingKeys: String, CodingKey {
        case root, name
        case nleKind = "nle_kind"
        case projectFiles = "project_files"
        case mediaBytes = "media_bytes"
        case regenerableCacheBytes = "regenerable_cache_bytes"
        case cachePaths = "cache_paths"
        case relinkWarnings = "relink_warnings"
    }
}

public struct ScanSummary: Sendable, Codable, Hashable {
    public let scanId: String
    public let scannedAt: String
    public let durationMs: UInt64
    public let roots: [DirNode]
    public let totalLogicalBytes: UInt64
    public let totalPhysicalBytes: UInt64
    public let totalFiles: UInt64
    public let totalDirs: UInt64
    public let apfsSnapshots: [ApfsSnapshotInfo]
    public let videoProjects: [VideoProjectInfo]
    public let categoryTotals: [String: UInt64]
    public let warnings: [String]
    /// True when the daemon reused cached subtrees and re-scanned only dirty ones.
    public let incrementalUsed: Bool
    /// Number of subtrees re-walked during an incremental scan.
    public let rescannedSubtrees: UInt64

    public init(
        scanId: String,
        scannedAt: String,
        durationMs: UInt64,
        roots: [DirNode],
        totalLogicalBytes: UInt64,
        totalPhysicalBytes: UInt64,
        totalFiles: UInt64,
        totalDirs: UInt64,
        apfsSnapshots: [ApfsSnapshotInfo] = [],
        videoProjects: [VideoProjectInfo] = [],
        categoryTotals: [String: UInt64] = [:],
        warnings: [String] = [],
        incrementalUsed: Bool = false,
        rescannedSubtrees: UInt64 = 0
    ) {
        self.scanId = scanId
        self.scannedAt = scannedAt
        self.durationMs = durationMs
        self.roots = roots
        self.totalLogicalBytes = totalLogicalBytes
        self.totalPhysicalBytes = totalPhysicalBytes
        self.totalFiles = totalFiles
        self.totalDirs = totalDirs
        self.apfsSnapshots = apfsSnapshots
        self.videoProjects = videoProjects
        self.categoryTotals = categoryTotals
        self.warnings = warnings
        self.incrementalUsed = incrementalUsed
        self.rescannedSubtrees = rescannedSubtrees
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        scanId = try container.decode(String.self, forKey: .scanId)
        scannedAt = try container.decode(String.self, forKey: .scannedAt)
        durationMs = try container.decode(UInt64.self, forKey: .durationMs)
        roots = try container.decode([DirNode].self, forKey: .roots)
        totalLogicalBytes = try container.decode(UInt64.self, forKey: .totalLogicalBytes)
        totalPhysicalBytes = try container.decode(UInt64.self, forKey: .totalPhysicalBytes)
        totalFiles = try container.decode(UInt64.self, forKey: .totalFiles)
        totalDirs = try container.decode(UInt64.self, forKey: .totalDirs)
        apfsSnapshots = try container.decode([ApfsSnapshotInfo].self, forKey: .apfsSnapshots)
        videoProjects = try container.decode([VideoProjectInfo].self, forKey: .videoProjects)
        categoryTotals = try container.decode([String: UInt64].self, forKey: .categoryTotals)
        warnings = try container.decode([String].self, forKey: .warnings)
        incrementalUsed = try container.decodeIfPresent(Bool.self, forKey: .incrementalUsed) ?? false
        rescannedSubtrees = try container.decodeIfPresent(UInt64.self, forKey: .rescannedSubtrees) ?? 0
    }

    enum CodingKeys: String, CodingKey {
        case scanId = "scan_id"
        case scannedAt = "scanned_at"
        case durationMs = "duration_ms"
        case roots
        case totalLogicalBytes = "total_logical_bytes"
        case totalPhysicalBytes = "total_physical_bytes"
        case totalFiles = "total_files"
        case totalDirs = "total_dirs"
        case apfsSnapshots = "apfs_snapshots"
        case videoProjects = "video_projects"
        case categoryTotals = "category_totals"
        case warnings
        case incrementalUsed = "incremental_used"
        case rescannedSubtrees = "rescanned_subtrees"
    }
}

// MARK: - Cache status

/// Daemon cache & FSEvents monitor state (`cache.status`).
public struct CacheStatus: Sendable, Codable, Hashable {
    public let lastScanId: String?
    public let lastScanAt: String?
    public let cachedRoots: [String]
    public let dirtyPaths: [String]
    public let watchedRoots: [String]
    public let hasCachedGit: Bool
    public let hasCachedDupes: Bool
    public let hashCacheEntries: UInt64

    public init(
        lastScanId: String? = nil,
        lastScanAt: String? = nil,
        cachedRoots: [String] = [],
        dirtyPaths: [String] = [],
        watchedRoots: [String] = [],
        hasCachedGit: Bool = false,
        hasCachedDupes: Bool = false,
        hashCacheEntries: UInt64 = 0
    ) {
        self.lastScanId = lastScanId
        self.lastScanAt = lastScanAt
        self.cachedRoots = cachedRoots
        self.dirtyPaths = dirtyPaths
        self.watchedRoots = watchedRoots
        self.hasCachedGit = hasCachedGit
        self.hasCachedDupes = hasCachedDupes
        self.hashCacheEntries = hashCacheEntries
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        lastScanId = try container.decodeIfPresent(String.self, forKey: .lastScanId)
        lastScanAt = try container.decodeIfPresent(String.self, forKey: .lastScanAt)
        cachedRoots = try container.decodeIfPresent([String].self, forKey: .cachedRoots) ?? []
        dirtyPaths = try container.decodeIfPresent([String].self, forKey: .dirtyPaths) ?? []
        watchedRoots = try container.decodeIfPresent([String].self, forKey: .watchedRoots) ?? []
        hasCachedGit = try container.decodeIfPresent(Bool.self, forKey: .hasCachedGit) ?? false
        hasCachedDupes = try container.decodeIfPresent(Bool.self, forKey: .hasCachedDupes) ?? false
        hashCacheEntries = try container.decodeIfPresent(UInt64.self, forKey: .hashCacheEntries) ?? 0
    }

    /// Watched roots with no pending FSEvents changes: a Smart Refresh is near-instant for them.
    public var cleanWatchedRoots: [String] {
        watchedRoots.filter { root in
            !dirtyPaths.contains { $0 == root || $0.hasPrefix(root + "/") }
        }
    }

    /// True when the daemon has a cached scan it can refresh incrementally.
    public var supportsIncrementalRefresh: Bool {
        lastScanId != nil && !watchedRoots.isEmpty
    }

    enum CodingKeys: String, CodingKey {
        case lastScanId = "last_scan_id"
        case lastScanAt = "last_scan_at"
        case cachedRoots = "cached_roots"
        case dirtyPaths = "dirty_paths"
        case watchedRoots = "watched_roots"
        case hasCachedGit = "has_cached_git"
        case hasCachedDupes = "has_cached_dupes"
        case hashCacheEntries = "hash_cache_entries"
    }
}

// MARK: - 4-Class Duplicates & Bloat

public enum BloatKind: String, Sendable, Codable, Hashable {
    case nodeModules = "node_modules"
    case cargoTarget = "cargo_target"
    case pythonVenv = "python_venv"
    case nextBuild = "next_build"
    case xcodeDerivedData = "xcode_derived_data"
    case premiereCache = "premiere_cache"
    case appleDouble = "apple_double"
    case agentCache = "agent_cache"
    case other
}

public enum SafetyRating: String, Sendable, Codable, Hashable {
    case safe, review, caution
}

public struct BloatItem: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let path: String
    public let kind: BloatKind
    public let safety: SafetyRating
    public let description: String
    public let rebuildHint: String
    public let logicalBytes: UInt64
    public let physicalBytes: UInt64
    public let modifiedAt: String?
    public let parentProject: String?

    enum CodingKeys: String, CodingKey {
        case id, path, kind, safety, description
        case rebuildHint = "rebuild_hint"
        case logicalBytes = "logical_bytes"
        case physicalBytes = "physical_bytes"
        case modifiedAt = "modified_at"
        case parentProject = "parent_project"
    }
}

public struct WorktreeSiblingGroup: Sendable, Codable, Hashable, Identifiable {
    public var id: String { canonicalRepo }
    public let canonicalRepo: String
    public let repoName: String
    public let worktreePaths: [String]
    public let sharedTrackedBytes: UInt64
    public let duplicatedUntrackedBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case canonicalRepo = "canonical_repo"
        case repoName = "repo_name"
        case worktreePaths = "worktree_paths"
        case sharedTrackedBytes = "shared_tracked_bytes"
        case duplicatedUntrackedBytes = "duplicated_untracked_bytes"
    }
}

public struct DuplicateFileEntry: Sendable, Codable, Hashable, Identifiable {
    public var id: String { path }
    public let path: String
    public let volumeMount: String
    public let inGitRepo: Bool
    public let modifiedAt: String?
    public let createdAt: String?
    public let logicalBytes: UInt64
    public let physicalBytes: UInt64
    public let inode: UInt64?

    enum CodingKeys: String, CodingKey {
        case path
        case volumeMount = "volume_mount"
        case inGitRepo = "in_git_repo"
        case modifiedAt = "modified_at"
        case createdAt = "created_at"
        case logicalBytes = "logical_bytes"
        case physicalBytes = "physical_bytes"
        case inode
    }
}

public struct ExactDuplicateGroup: Sendable, Codable, Hashable, Identifiable {
    public var id: String { groupId }
    public let groupId: String
    public let blake3Hash: String
    public let fileSize: UInt64
    public let reclaimableBytes: UInt64
    public let apfsCloneEligible: Bool
    public let apfsVolumeMount: String?
    public let crossDrive: Bool
    public let files: [DuplicateFileEntry]

    enum CodingKeys: String, CodingKey {
        case groupId = "group_id"
        case blake3Hash = "blake3_hash"
        case fileSize = "file_size"
        case reclaimableBytes = "reclaimable_bytes"
        case apfsCloneEligible = "apfs_clone_eligible"
        case apfsVolumeMount = "apfs_volume_mount"
        case crossDrive = "cross_drive"
        case files
    }
}

public struct NearDuplicateFolderPair: Sendable, Codable, Hashable, Identifiable {
    public var id: String { "\(folderA)::\(folderB)" }
    public let folderA: String
    public let folderB: String
    public let jaccardSimilarity: Double
    public let sharedBytes: UInt64
    public let folderABytes: UInt64
    public let folderBBytes: UInt64
    public let reason: String

    enum CodingKeys: String, CodingKey {
        case folderA = "folder_a"
        case folderB = "folder_b"
        case jaccardSimilarity = "jaccard_similarity"
        case sharedBytes = "shared_bytes"
        case folderABytes = "folder_a_bytes"
        case folderBBytes = "folder_b_bytes"
        case reason
    }
}

public struct DupesAnalyzeRequest: Sendable, Codable, Hashable {
    public let roots: [String]
    public let minFileSizeBytes: UInt64
    public let worktreeRoots: [String]

    public init(roots: [String], minFileSizeBytes: UInt64 = 4096, worktreeRoots: [String] = []) {
        self.roots = roots
        self.minFileSizeBytes = minFileSizeBytes
        self.worktreeRoots = worktreeRoots
    }

    enum CodingKeys: String, CodingKey {
        case roots
        case minFileSizeBytes = "min_file_size_bytes"
        case worktreeRoots = "worktree_roots"
    }
}

public struct DuplicateReport: Sendable, Codable, Hashable {
    public let generatedAt: String
    public let scannedRoots: [String]
    public let worktreeSiblings: [WorktreeSiblingGroup]
    public let regenerableBloat: [BloatItem]
    public let orphanDuplicates: [ExactDuplicateGroup]
    public let nearDuplicateFolders: [NearDuplicateFolderPair]
    public let totalReclaimableBloatBytes: UInt64
    public let totalReclaimableDuplicateBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case generatedAt = "generated_at"
        case scannedRoots = "scanned_roots"
        case worktreeSiblings = "worktree_siblings"
        case regenerableBloat = "regenerable_bloat"
        case orphanDuplicates = "orphan_duplicates"
        case nearDuplicateFolders = "near_duplicate_folders"
        case totalReclaimableBloatBytes = "total_reclaimable_bloat_bytes"
        case totalReclaimableDuplicateBytes = "total_reclaimable_duplicate_bytes"
    }
}

// MARK: - Git & ForkIt

public enum WorktreeVerdict: String, Sendable, Codable, Hashable {
    case safeToPrune = "safe_to_prune"
    case pushFirst = "push_first"
    case dirtyUncommitted = "dirty_uncommitted"
    case activeMain = "active_main"
}

public struct HandoffCommands: Sendable, Codable, Hashable {
    public let catchUpMainCli: String
    public let pushBranchCli: String
    public let safePruneCli: String
    public let agentPrompt: String

    enum CodingKeys: String, CodingKey {
        case catchUpMainCli = "catch_up_main_cli"
        case pushBranchCli = "push_branch_cli"
        case safePruneCli = "safe_prune_cli"
        case agentPrompt = "agent_prompt"
    }
}

public struct WorktreeInfo: Sendable, Codable, Hashable, Identifiable {
    public var id: String { path }
    public let path: String
    public let isMain: Bool
    public let isAgentWorktree: Bool
    public let agentSource: String?
    public let branch: String?
    public let headSha: String?
    public let isDirty: Bool
    public let uncommittedCount: UInt32
    public let aheadOfMain: UInt32
    public let behindOfMain: UInt32
    public let aheadOfOrigin: UInt32
    public let behindOfOrigin: UInt32
    public let hasGithubRemote: Bool
    public let githubPrNumber: UInt64?
    public let githubPrState: String?
    public let githubPrUrl: String?
    public let logicalBytes: UInt64
    public let physicalBytes: UInt64
    public let regenerableBytes: UInt64
    public let lastCommitAt: String?
    public let lastModifiedAt: String?
    public let verdict: WorktreeVerdict
    public let verdictReason: String
    public let handoffCommands: HandoffCommands

    enum CodingKeys: String, CodingKey {
        case path
        case isMain = "is_main"
        case isAgentWorktree = "is_agent_worktree"
        case agentSource = "agent_source"
        case branch
        case headSha = "head_sha"
        case isDirty = "is_dirty"
        case uncommittedCount = "uncommitted_count"
        case aheadOfMain = "ahead_of_main"
        case behindOfMain = "behind_of_main"
        case aheadOfOrigin = "ahead_of_origin"
        case behindOfOrigin = "behind_of_origin"
        case hasGithubRemote = "has_github_remote"
        case githubPrNumber = "github_pr_number"
        case githubPrState = "github_pr_state"
        case githubPrUrl = "github_pr_url"
        case logicalBytes = "logical_bytes"
        case physicalBytes = "physical_bytes"
        case regenerableBytes = "regenerable_bytes"
        case lastCommitAt = "last_commit_at"
        case lastModifiedAt = "last_modified_at"
        case verdict
        case verdictReason = "verdict_reason"
        case handoffCommands = "handoff_commands"
    }
}

public struct RepoFamily: Sendable, Codable, Hashable, Identifiable {
    public var id: String { canonicalId }
    public let canonicalId: String
    public let displayName: String
    public let remoteUrl: String?
    public let rootCommitSha: String?
    public let defaultBranch: String
    public let totalLogicalBytes: UInt64
    public let totalPhysicalBytes: UInt64
    public let duplicateClonePaths: [String]
    public let worktrees: [WorktreeInfo]

    enum CodingKeys: String, CodingKey {
        case canonicalId = "canonical_id"
        case displayName = "display_name"
        case remoteUrl = "remote_url"
        case rootCommitSha = "root_commit_sha"
        case defaultBranch = "default_branch"
        case totalLogicalBytes = "total_logical_bytes"
        case totalPhysicalBytes = "total_physical_bytes"
        case duplicateClonePaths = "duplicate_clone_paths"
        case worktrees
    }
}

public struct GitDiscoverRequest: Sendable, Codable, Hashable {
    public let roots: [String]
    public let includeGithub: Bool

    public init(roots: [String] = [], includeGithub: Bool = false) {
        self.roots = roots
        self.includeGithub = includeGithub
    }

    enum CodingKeys: String, CodingKey {
        case roots
        case includeGithub = "include_github"
    }
}

public struct GitDiscoverReport: Sendable, Codable, Hashable {
    public let discoveredAt: String
    public let scannedRoots: [String]
    public let families: [RepoFamily]
    public let totalRepoBytes: UInt64
    public let totalPrunableBytes: UInt64

    enum CodingKeys: String, CodingKey {
        case discoveredAt = "discovered_at"
        case scannedRoots = "scanned_roots"
        case families
        case totalRepoBytes = "total_repo_bytes"
        case totalPrunableBytes = "total_prunable_bytes"
    }
}

public enum WorkerProfile: String, Sendable, Codable, Hashable, CaseIterable {
    case softwareDeveloper = "software_developer"
    case knowledgeWorker = "knowledge_worker"
    case mediaMarketing = "media_marketing"

    public var displayName: String {
        switch self {
        case .softwareDeveloper: return "Software Developer"
        case .knowledgeWorker: return "Knowledge Worker"
        case .mediaMarketing: return "Media & Marketing"
        }
    }
}

public struct ProfilePayload: Sendable, Codable, Hashable {
    public let profile: WorkerProfile
    public init(profile: WorkerProfile) { self.profile = profile }
}

public struct GitHygieneRequest: Sendable, Codable, Hashable {
    public let repoPath: String
    public let profile: WorkerProfile

    public init(repoPath: String, profile: WorkerProfile) {
        self.repoPath = repoPath
        self.profile = profile
    }

    enum CodingKeys: String, CodingKey {
        case repoPath = "repo_path"
        case profile
    }
}

public struct GitHygieneRecommendation: Sendable, Codable, Hashable {
    public let repoPath: String
    public let profile: WorkerProfile
    public let heavyBinaryBytes: UInt64
    public let heavyBinaryPaths: [String]
    public let suggestedGitignoreEntries: [String]
    public let suggestedMediaOffloadDir: String?
    public let summary: String

    enum CodingKeys: String, CodingKey {
        case repoPath = "repo_path"
        case profile
        case heavyBinaryBytes = "heavy_binary_bytes"
        case heavyBinaryPaths = "heavy_binary_paths"
        case suggestedGitignoreEntries = "suggested_gitignore_entries"
        case suggestedMediaOffloadDir = "suggested_media_offload_dir"
        case summary
    }
}

public struct GitApplyGitignoreRequest: Sendable, Codable, Hashable {
    public let repoPath: String
    public let profile: WorkerProfile
    public let dryRun: Bool

    public init(repoPath: String, profile: WorkerProfile, dryRun: Bool = true) {
        self.repoPath = repoPath
        self.profile = profile
        self.dryRun = dryRun
    }

    enum CodingKeys: String, CodingKey {
        case repoPath = "repo_path"
        case profile
        case dryRun = "dry_run"
    }
}

public struct GitApplyGitignoreResult: Sendable, Codable, Hashable {
    public let gitignorePath: String
    public let addedEntries: [String]
    public let previewBlock: String
    public let applied: Bool

    enum CodingKeys: String, CodingKey {
        case gitignorePath = "gitignore_path"
        case addedEntries = "added_entries"
        case previewBlock = "preview_block"
        case applied
    }
}

public struct ForkItRequest: Sendable, Codable, Hashable {
    public let repoUrl: String
    public let targetParentDir: String
    public let folderName: String?
    public let forkOnGithub: Bool
    public let createLocalSymlinkAt: String?
    public let travelPolicy: TravelPolicy
    public let workerProfile: WorkerProfile?
    public let dryRun: Bool

    public init(
        repoUrl: String,
        targetParentDir: String,
        folderName: String? = nil,
        forkOnGithub: Bool = false,
        createLocalSymlinkAt: String? = nil,
        travelPolicy: TravelPolicy = .off,
        workerProfile: WorkerProfile? = nil,
        dryRun: Bool = true
    ) {
        self.repoUrl = repoUrl
        self.targetParentDir = targetParentDir
        self.folderName = folderName
        self.forkOnGithub = forkOnGithub
        self.createLocalSymlinkAt = createLocalSymlinkAt
        self.travelPolicy = travelPolicy
        self.workerProfile = workerProfile
        self.dryRun = dryRun
    }

    enum CodingKeys: String, CodingKey {
        case repoUrl = "repo_url"
        case targetParentDir = "target_parent_dir"
        case folderName = "folder_name"
        case forkOnGithub = "fork_on_github"
        case createLocalSymlinkAt = "create_local_symlink_at"
        case travelPolicy = "travel_policy"
        case workerProfile = "worker_profile"
        case dryRun = "dry_run"
    }
}

public struct ForkItResult: Sendable, Codable, Hashable {
    public let repoUrl: String
    public let normalizedUrl: String
    public let repoName: String
    public let destinationPath: String
    public let targetVolumeMount: String
    public let targetFsType: FileSystemType
    public let warnings: [String]
    public let executed: Bool
    public let createdSymlink: String?
    public let travelMirrorPath: String?
    public let handoffCommands: HandoffCommands

    enum CodingKeys: String, CodingKey {
        case repoUrl = "repo_url"
        case normalizedUrl = "normalized_url"
        case repoName = "repo_name"
        case destinationPath = "destination_path"
        case targetVolumeMount = "target_volume_mount"
        case targetFsType = "target_fs_type"
        case warnings, executed
        case createdSymlink = "created_symlink"
        case travelMirrorPath = "travel_mirror_path"
        case handoffCommands = "handoff_commands"
    }
}

// MARK: - Transactions, Offload & Travel Mirror

public enum ActionKind: String, Sendable, Codable, Hashable {
    case moveToTrash = "move_to_trash"
    case permanentDelete = "permanent_delete"
    case verifiedMove = "verified_move"
    case verifiedCopy = "verified_copy"
    case apfsCloneDedup = "apfs_clone_dedup"
    case offloadDirect = "offload_direct"
    case offloadSymlinkStub = "offload_symlink_stub"
    case hibernate
    case rehydrate
    case pruneWorktree = "prune_worktree"
    case cleanAppleDouble = "clean_apple_double"
    case travelMirrorSync = "travel_mirror_sync"
    case travelMirrorReconcile = "travel_mirror_reconcile"
}

public struct CollectorItem: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let action: ActionKind
    public let sourcePath: String
    public let destinationPath: String?
    public let estimatedBytes: UInt64
    public let label: String
    public let category: NodeCategory?
    public let options: JSONValue

    public init(
        id: String = UUID().uuidString,
        action: ActionKind,
        sourcePath: String,
        destinationPath: String? = nil,
        estimatedBytes: UInt64,
        label: String,
        category: NodeCategory? = nil,
        options: JSONValue = .object([:])
    ) {
        self.id = id
        self.action = action
        self.sourcePath = sourcePath
        self.destinationPath = destinationPath
        self.estimatedBytes = estimatedBytes
        self.label = label
        self.category = category
        self.options = options
    }

    enum CodingKeys: String, CodingKey {
        case id, action
        case sourcePath = "source_path"
        case destinationPath = "destination_path"
        case estimatedBytes = "estimated_bytes"
        case label, category, options
    }
}

public struct DryRunRequest: Sendable, Codable, Hashable {
    public let items: [CollectorItem]
    public init(items: [CollectorItem]) { self.items = items }
}

public struct DryRunOperation: Sendable, Codable, Hashable, Identifiable {
    public var id: String { itemId }
    public let itemId: String
    public let action: ActionKind
    public let sourcePath: String
    public let destinationPath: String?
    public let bytesAffected: UInt64
    public let isDestructive: Bool
    public let usesTrash: Bool
    public let verifiesBlake3: Bool
    public let warnings: [String]
    public let blockedReason: String?

    enum CodingKeys: String, CodingKey {
        case itemId = "item_id"
        case action
        case sourcePath = "source_path"
        case destinationPath = "destination_path"
        case bytesAffected = "bytes_affected"
        case isDestructive = "is_destructive"
        case usesTrash = "uses_trash"
        case verifiesBlake3 = "verifies_blake3"
        case warnings
        case blockedReason = "blocked_reason"
    }
}

public struct DryRunPlan: Sendable, Codable, Hashable, Identifiable {
    public var id: String { planId }
    public let planId: String
    public let createdAt: String
    public let operations: [DryRunOperation]
    public let totalBytesReclaimed: UInt64
    public let totalBytesMoved: UInt64
    public let warnings: [String]
    public let blockers: [String]
    public let canExecute: Bool

    enum CodingKeys: String, CodingKey {
        case planId = "plan_id"
        case createdAt = "created_at"
        case operations
        case totalBytesReclaimed = "total_bytes_reclaimed"
        case totalBytesMoved = "total_bytes_moved"
        case warnings, blockers
        case canExecute = "can_execute"
    }
}

public struct ExecutePlanRequest: Sendable, Codable, Hashable {
    public let planId: String
    public let items: [CollectorItem]
    public let force: Bool

    public init(planId: String, items: [CollectorItem], force: Bool = false) {
        self.planId = planId
        self.items = items
        self.force = force
    }

    enum CodingKeys: String, CodingKey {
        case planId = "plan_id"
        case items, force
    }
}

public enum TransactionStatus: String, Sendable, Codable, Hashable {
    case completed
    case partiallyFailed = "partially_failed"
    case failed
    case undone
}

public struct UndoRecipe: Sendable, Codable, Hashable {
    public let action: ActionKind
    public let originalSource: String
    public let movedDestination: String?
    public let createdSymlink: String?
    public let notes: String

    enum CodingKeys: String, CodingKey {
        case action
        case originalSource = "original_source"
        case movedDestination = "moved_destination"
        case createdSymlink = "created_symlink"
        case notes
    }
}

public struct TransactionRecord: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let createdAt: String
    public let status: TransactionStatus
    public let summary: String
    public let bytesReclaimed: UInt64
    public let bytesMoved: UInt64
    public let operations: [DryRunOperation]
    public let undoable: Bool
    public let undoRecipe: [UndoRecipe]
    public let error: String?

    enum CodingKeys: String, CodingKey {
        case id
        case createdAt = "created_at"
        case status, summary
        case bytesReclaimed = "bytes_reclaimed"
        case bytesMoved = "bytes_moved"
        case operations, undoable
        case undoRecipe = "undo_recipe"
        case error
    }
}

public struct UndoRequest: Sendable, Codable, Hashable {
    public let transactionId: String
    public init(transactionId: String) { self.transactionId = transactionId }

    enum CodingKeys: String, CodingKey {
        case transactionId = "transaction_id"
    }
}

public enum TravelPolicy: String, Sendable, Codable, Hashable, CaseIterable {
    case off
    case gitMirror = "git_mirror"
    case fullPinned = "full_pinned"
}

public enum TravelSyncState: Sendable, Codable, Hashable {
    case synced
    case localAhead(commits: UInt32)
    case externalAhead(commits: UInt32)
    case diverged(localCommits: UInt32, externalCommits: UInt32)
    case dirtyExternal
    case unsynced
    case externalOffline

    enum CodingKeys: String, CodingKey {
        case kind, commits
        case localCommits = "local_commits"
        case externalCommits = "external_commits"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        switch kind {
        case "synced":
            self = .synced
        case "local_ahead":
            self = .localAhead(commits: try c.decode(UInt32.self, forKey: .commits))
        case "external_ahead":
            self = .externalAhead(commits: try c.decode(UInt32.self, forKey: .commits))
        case "diverged":
            self = .diverged(
                localCommits: try c.decode(UInt32.self, forKey: .localCommits),
                externalCommits: try c.decode(UInt32.self, forKey: .externalCommits)
            )
        case "dirty_external":
            self = .dirtyExternal
        case "unsynced":
            self = .unsynced
        case "external_offline":
            self = .externalOffline
        default:
            self = .unsynced
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .synced:
            try c.encode("synced", forKey: .kind)
        case .localAhead(let commits):
            try c.encode("local_ahead", forKey: .kind)
            try c.encode(commits, forKey: .commits)
        case .externalAhead(let commits):
            try c.encode("external_ahead", forKey: .kind)
            try c.encode(commits, forKey: .commits)
        case .diverged(let local, let external):
            try c.encode("diverged", forKey: .kind)
            try c.encode(local, forKey: .localCommits)
            try c.encode(external, forKey: .externalCommits)
        case .dirtyExternal:
            try c.encode("dirty_external", forKey: .kind)
        case .unsynced:
            try c.encode("unsynced", forKey: .kind)
        case .externalOffline:
            try c.encode("external_offline", forKey: .kind)
        }
    }
}

public struct HibernateManifest: Sendable, Codable, Hashable {
    public let createdAt: String
    public let strippedDirs: [String]
    public let strippedBytes: UInt64
    public let rebuildCommands: [String]

    enum CodingKeys: String, CodingKey {
        case createdAt = "created_at"
        case strippedDirs = "stripped_dirs"
        case strippedBytes = "stripped_bytes"
        case rebuildCommands = "rebuild_commands"
    }
}

public struct ParkedProject: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let name: String
    public let localStubPath: String?
    public let externalPath: String
    public let volumeName: String
    public let volumeMount: String
    public let isOnline: Bool
    public let isHibernated: Bool
    public let hibernateManifest: HibernateManifest?
    public let travelPolicy: TravelPolicy
    public let travelMirrorPath: String?
    public let travelSyncState: TravelSyncState
    public let lastSyncedAt: String?

    enum CodingKeys: String, CodingKey {
        case id, name
        case localStubPath = "local_stub_path"
        case externalPath = "external_path"
        case volumeName = "volume_name"
        case volumeMount = "volume_mount"
        case isOnline = "is_online"
        case isHibernated = "is_hibernated"
        case hibernateManifest = "hibernate_manifest"
        case travelPolicy = "travel_policy"
        case travelMirrorPath = "travel_mirror_path"
        case travelSyncState = "travel_sync_state"
        case lastSyncedAt = "last_synced_at"
    }
}

public struct TravelSyncRequest: Sendable, Codable, Hashable {
    public let projectId: String
    public let policy: TravelPolicy?

    public init(projectId: String, policy: TravelPolicy? = nil) {
        self.projectId = projectId
        self.policy = policy
    }

    enum CodingKeys: String, CodingKey {
        case projectId = "project_id"
        case policy
    }
}

public struct RehydrateRequest: Sendable, Codable, Hashable {
    public let projectPath: String
    public let executeCommands: Bool

    public init(projectPath: String, executeCommands: Bool = false) {
        self.projectPath = projectPath
        self.executeCommands = executeCommands
    }

    enum CodingKeys: String, CodingKey {
        case projectPath = "project_path"
        case executeCommands = "execute_commands"
    }
}

public struct RehydrateResult: Sendable, Codable, Hashable {
    public let projectPath: String
    public let commands: [String]
    public let executed: Bool
    public let output: String

    enum CodingKeys: String, CodingKey {
        case projectPath = "project_path"
        case commands, executed, output
    }
}

// MARK: - System, Telemetry & Eject

public enum MemoryPressureLevel: String, Sendable, Codable, Hashable {
    case nominal, warning, critical
}

public struct MemoryPressureInfo: Sendable, Codable, Hashable {
    public let totalRamBytes: UInt64
    public let usedRamBytes: UInt64
    public let freeRamBytes: UInt64
    public let wiredBytes: UInt64
    public let compressedBytes: UInt64
    public let swapUsedBytes: UInt64
    public let swapTotalBytes: UInt64
    public let pressureLevel: MemoryPressureLevel
    public let sampledAt: String

    enum CodingKeys: String, CodingKey {
        case totalRamBytes = "total_ram_bytes"
        case usedRamBytes = "used_ram_bytes"
        case freeRamBytes = "free_ram_bytes"
        case wiredBytes = "wired_bytes"
        case compressedBytes = "compressed_bytes"
        case swapUsedBytes = "swap_used_bytes"
        case swapTotalBytes = "swap_total_bytes"
        case pressureLevel = "pressure_level"
        case sampledAt = "sampled_at"
    }
}

public struct OpenFileLock: Sendable, Codable, Hashable, Identifiable {
    public var id: String { "\(pid)::\(path)" }
    public let pid: UInt32
    public let processName: String
    public let user: String
    public let path: String
    public let fdMode: String

    enum CodingKeys: String, CodingKey {
        case pid
        case processName = "process_name"
        case user, path
        case fdMode = "fd_mode"
    }
}

public struct VolumeTargetRequest: Sendable, Codable, Hashable {
    public let mountPoint: String
    public init(mountPoint: String) { self.mountPoint = mountPoint }
    enum CodingKeys: String, CodingKey { case mountPoint = "mount_point" }
}

public struct EjectReadiness: Sendable, Codable, Hashable {
    public let mountPoint: String
    public let volumeName: String
    public let daemonReleased: Bool
    public let blockingProcesses: [OpenFileLock]
    public let dirtyTravelMirrors: [String]
    public let activeJobsCancelled: UInt32
    public let safeToEject: Bool
    public let summary: String

    enum CodingKeys: String, CodingKey {
        case mountPoint = "mount_point"
        case volumeName = "volume_name"
        case daemonReleased = "daemon_released"
        case blockingProcesses = "blocking_processes"
        case dirtyTravelMirrors = "dirty_travel_mirrors"
        case activeJobsCancelled = "active_jobs_cancelled"
        case safeToEject = "safe_to_eject"
        case summary
    }
}

public struct ActiveJobInfo: Sendable, Codable, Hashable, Identifiable {
    public var id: String { jobId }
    public let jobId: String
    public let kind: String
    public let description: String
    public let progress: Double?
    public let cancellable: Bool
    public let startedAt: String

    enum CodingKeys: String, CodingKey {
        case jobId = "job_id"
        case kind, description, progress, cancellable
        case startedAt = "started_at"
    }
}

public struct DaemonAlert: Sendable, Codable, Hashable, Identifiable {
    public let id: String
    public let level: String
    public let title: String
    public let message: String
    public let createdAt: String
    public let relatedPath: String?

    enum CodingKeys: String, CodingKey {
        case id, level, title, message
        case createdAt = "created_at"
        case relatedPath = "related_path"
    }
}

// MARK: - Themes

public struct ThemePalette: Sendable, Codable, Hashable {
    public let accent: String
    public let surface: String
    public let surfaceSecondary: String
    public let code: String
    public let worktree: String
    public let regenerable: String
    public let video: String
    public let media: String
    public let duplicates: String
    public let documents: String
    public let agentData: String
    public let system: String
    public let other: String
    public let synced: String
    public let warning: String
    public let danger: String
    public let gitBranch: String
    public let dockAccent: String

    enum CodingKeys: String, CodingKey {
        case accent, surface
        case surfaceSecondary = "surface_secondary"
        case code, worktree, regenerable, video, media, duplicates, documents
        case agentData = "agent_data"
        case system, other, synced, warning, danger
        case gitBranch = "git_branch"
        case dockAccent = "dock_accent"
    }
}

public struct ThemeCopy: Sendable, Codable, Hashable {
    public let complexitySimple: String
    public let complexityExplorer: String
    public let complexityAdvanced: String
    public let verbScan: String
    public let verbCleanBloat: String
    public let verbDedup: String
    public let verbPruneWorktree: String
    public let verbOffload: String
    public let verbWake: String
    public let verbEject: String
    public let verbTravelSync: String
    public let verbForkit: String
    public let collectorTitle: String

    enum CodingKeys: String, CodingKey {
        case complexitySimple = "complexity_simple"
        case complexityExplorer = "complexity_explorer"
        case complexityAdvanced = "complexity_advanced"
        case verbScan = "verb_scan"
        case verbCleanBloat = "verb_clean_bloat"
        case verbDedup = "verb_dedup"
        case verbPruneWorktree = "verb_prune_worktree"
        case verbOffload = "verb_offload"
        case verbWake = "verb_wake"
        case verbEject = "verb_eject"
        case verbTravelSync = "verb_travel_sync"
        case verbForkit = "verb_forkit"
        case collectorTitle = "collector_title"
    }
}

public struct ThemeIcons: Sendable, Codable, Hashable {
    public let app: String
    public let scan: String
    public let rake: String
    public let sweep: String
    public let prune: String
    public let dock: String
    public let travel: String
    public let gitTree: String
    public let video: String
    public let awake: String
    public let forkit: String
    public let collector: String

    enum CodingKeys: String, CodingKey {
        case app, scan, rake, sweep, prune, dock, travel
        case gitTree = "git_tree"
        case video, awake, forkit, collector
    }
}

public struct ThemePack: Sendable, Codable, Hashable, Identifiable {
    public let schemaVersion: UInt32
    public let id: String
    public let name: String
    public let author: String
    public let version: String
    public let license: String
    public let description: String
    public let builtIn: Bool
    public let bundleDir: String?
    public let light: ThemePalette
    public let dark: ThemePalette
    public let copy: ThemeCopy
    public let icons: ThemeIcons

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case id, name, author, version, license, description
        case builtIn = "built_in"
        case bundleDir = "bundle_dir"
        case light, dark, copy, icons
    }
}

public struct ImportThemeZipRequest: Sendable, Codable, Hashable {
    public let zipPath: String
    public init(zipPath: String) { self.zipPath = zipPath }
    enum CodingKeys: String, CodingKey { case zipPath = "zip_path" }
}
