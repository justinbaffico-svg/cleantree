import CleanTreeKit
import SwiftUI

// MARK: - Pure Testable Logic for Drive Consolidator

struct SwapPlanReadiness: Sendable, Hashable {
    let requiredBytesWithHeadroom: UInt64
    let stagingFreeBytes: UInt64
    let shortfallBytes: UInt64
    let canProceedToStaging: Bool
    let statusMessage: String
}

enum DriveConsolidatorLogic {
    static func roleDisplayName(_ role: VolumeRole) -> String {
        switch role {
        case .system: return "System"
        case .activeProjects: return "Active Projects"
        case .backupVault: return "Backup Vault"
        case .travelScratch: return "Travel Scratch"
        case .unassigned: return "Unassigned"
        }
    }

    static func fsDisplayBadge(_ volume: VolumeInfo) -> (label: String, tone: WorkflowTone) {
        switch volume.fsType {
        case .apfs: return ("APFS", .synced)
        case .exfat: return ("ExFAT", .warning)
        case .hfsPlus: return ("HFS+", .accent)
        case .smb: return ("SMB", .dock)
        case .other: return (volume.fsRawName.uppercased(), .muted)
        }
    }

    static func crossDriveDuplicates(
        between leftMount: String,
        and rightMount: String,
        in report: DuplicateReport?
    ) -> [ExactDuplicateGroup] {
        guard let report, !leftMount.isEmpty, !rightMount.isEmpty, leftMount != rightMount else {
            return []
        }
        return report.orphanDuplicates.filter { group in
            let mounts = Set(group.files.map(\.volumeMount))
            return mounts.contains(leftMount) && mounts.contains(rightMount)
        }
    }

    static func rootNodes(on mount: String, in roots: [DirNode]) -> [DirNode] {
        guard !mount.isEmpty else { return [] }
        return roots.filter { node in
            if mount == "/" {
                return !node.path.hasPrefix("/Volumes/")
            }
            return node.path == mount || node.path.hasPrefix(mount + "/")
        }
    }

    static func uniqueRootNodes(
        on mount: String,
        comparedTo otherMount: String,
        in roots: [DirNode]
    ) -> [DirNode] {
        let own = rootNodes(on: mount, in: roots)
        let otherNames = Set(rootNodes(on: otherMount, in: roots).map { $0.name.lowercased() })
        return own.filter { !otherNames.contains($0.name.lowercased()) }
    }

    /// Evaluates whether a DriveFormatSwapPlan passes the 5% free-space headroom check.
    static func evaluateSwapPlan(_ plan: DriveFormatSwapPlan) -> SwapPlanReadiness {
        // 5% headroom: totalBytes + ceil(totalBytes * 0.05)
        let headroom = (plan.totalBytes + 19) / 20
        let required = plan.totalBytes &+ headroom
        let meetsCalculated = plan.stagingFreeBytes >= required
        let ready = plan.hasSufficientSpace && meetsCalculated
        let shortfall = plan.stagingFreeBytes >= required ? 0 : (required - plan.stagingFreeBytes)
        let message: String
        if ready {
            message = "Staging drive has sufficient space (including 5% safety headroom) for verified BLAKE3 migration."
        } else {
            message = "Insufficient space on \(plan.stagingName): need \(WorkflowBytes.format(required)) (with 5% headroom), short by \(WorkflowBytes.format(shortfall))."
        }
        return SwapPlanReadiness(
            requiredBytesWithHeadroom: required,
            stagingFreeBytes: plan.stagingFreeBytes,
            shortfallBytes: shortfall,
            canProceedToStaging: ready,
            statusMessage: message
        )
    }

    static func premiereMoveWarnings(
        sourcePath: String,
        useSymlinkStub: Bool,
        videoProjects: [VideoProjectInfo],
        destinationVolume: VolumeInfo?
    ) -> [String] {
        var warnings: [String] = []
        let matchingProjects = videoProjects.filter { project in
            sourcePath == project.root
                || project.root.hasPrefix(sourcePath + "/")
                || sourcePath.hasPrefix(project.root + "/")
        }
        let hasPremiere = matchingProjects.contains { $0.nleKind == .premiere }
            || sourcePath.lowercased().contains("premiere")

        if hasPremiere && useSymlinkStub {
            warnings.append("Premiere stores absolute media paths in .prproj files and can resolve symlink stubs inconsistently. Prefer Direct Move and relink media inside Premiere.")
        }
        for project in matchingProjects {
            for relink in project.relinkWarnings where !warnings.contains(relink) {
                warnings.append(relink)
            }
        }
        if let dest = destinationVolume, dest.fsType == .exfat || !dest.supportsSymlinks {
            warnings.append("Destination \(dest.name) is \(dest.fsRawName): symlinks and POSIX permissions cannot be preserved and macOS will create ._ AppleDouble sidecars.")
        }
        return warnings
    }

    static func buildOffloadCollectorItems(
        sourcePath: String,
        destinationPath: String,
        estimatedBytes: UInt64,
        useSymlinkStub: Bool,
        hibernateBeforeMove: Bool
    ) -> [CollectorItem] {
        var items: [CollectorItem] = []
        let projectName = URL(fileURLWithPath: sourcePath).lastPathComponent
        if hibernateBeforeMove {
            items.append(CollectorItem(
                action: .hibernate,
                sourcePath: sourcePath,
                estimatedBytes: 0,
                label: "Hibernate regenerable caches: \(projectName)",
                category: .regenerableCache
            ))
        }
        items.append(CollectorItem(
            action: useSymlinkStub ? .offloadSymlinkStub : .offloadDirect,
            sourcePath: sourcePath,
            destinationPath: destinationPath,
            estimatedBytes: estimatedBytes,
            label: "\(useSymlinkStub ? "Symlink Offload" : "Direct Offload"): \(projectName)",
            category: .code
        ))
        return items
    }

    static func buildAppleDoubleSweepItem(for volume: VolumeInfo, targetSubfolder: String? = nil) -> CollectorItem {
        let path = targetSubfolder?.isEmpty == false ? targetSubfolder! : volume.mountPoint
        let countSuffix = volume.appleDoubleCount.map { " (\($0) files)" } ?? ""
        return CollectorItem(
            action: .cleanAppleDouble,
            sourcePath: path,
            estimatedBytes: (volume.appleDoubleCount ?? 0) * 4096,
            label: "Sweep ._ AppleDouble files on \(volume.name)\(countSuffix)",
            category: .regenerableCache
        )
    }
}

// MARK: - Drive Consolidator View

public struct DriveConsolidatorView: View {
    public let volumes: [VolumeInfo]
    public let duplicateReport: DuplicateReport?
    public let scanRoots: [DirNode]
    public let videoProjects: [VideoProjectInfo]
    public let theme: ThemePack
    public let onStage: @MainActor @Sendable (CollectorItem) -> Void
    public let onSetVolumeRole: @Sendable (SetVolumeRoleRequest) async -> Void
    public let onBuildSwapPlan: @Sendable (DriveFormatSwapRequest) async -> Result<DriveFormatSwapPlan, Error>
    public let onRefresh: @Sendable () async -> Void
    /// Clicking a drive in Drive Health (e.g. explore it). Nil disables the click.
    public let onSelectVolume: (@MainActor (VolumeInfo) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @State private var leftMount: String = ""
    @State private var rightMount: String = ""
    @State private var showFormatSwapSheet: Bool = false
    @State private var showWarmOffloadSheet: Bool = false
    @State private var prefillOffloadSource: String = ""
    @State private var statusBanner: String?

    public init(
        volumes: [VolumeInfo],
        duplicateReport: DuplicateReport? = nil,
        scanRoots: [DirNode] = [],
        videoProjects: [VideoProjectInfo] = [],
        theme: ThemePack = WorkflowThemeDefaults.orchardThemePack,
        onStage: @escaping @MainActor @Sendable (CollectorItem) -> Void = { _ in },
        onSetVolumeRole: @escaping @Sendable (SetVolumeRoleRequest) async -> Void = { _ in },
        onBuildSwapPlan: @escaping @Sendable (DriveFormatSwapRequest) async -> Result<DriveFormatSwapPlan, Error> = { _ in .failure(CancellationError()) },
        onRefresh: @escaping @Sendable () async -> Void = {},
        onSelectVolume: (@MainActor (VolumeInfo) -> Void)? = nil
    ) {
        self.onSelectVolume = onSelectVolume
        self.volumes = volumes
        self.duplicateReport = duplicateReport
        self.scanRoots = scanRoots
        self.videoProjects = videoProjects
        self.theme = theme
        self.onStage = onStage
        self.onSetVolumeRole = onSetVolumeRole
        self.onBuildSwapPlan = onBuildSwapPlan
        self.onRefresh = onRefresh
        _leftMount = State(initialValue: volumes.first?.mountPoint ?? "")
        _rightMount = State(initialValue: volumes.dropFirst().first?.mountPoint ?? volumes.first?.mountPoint ?? "")
    }

    private var palette: ThemePalette {
        WorkflowThemeDefaults.palette(for: theme, isDark: colorScheme == .dark)
    }

    private var leftVolume: VolumeInfo? {
        volumes.first(where: { $0.mountPoint == leftMount }) ?? volumes.first
    }

    private var rightVolume: VolumeInfo? {
        volumes.first(where: { $0.mountPoint == rightMount }) ?? volumes.dropFirst().first ?? volumes.first
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerToolbar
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

            if volumes.isEmpty {
                ContentUnavailableView(
                    "No Volumes Detected",
                    systemImage: "externaldrive",
                    description: Text("Connect an external drive or click Refresh to inspect mounted Mac and external volumes.")
                )
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        DriveHealthShowcaseView(
                            volumes: volumes,
                            theme: theme,
                            title: "Drive Scale & Health",
                            onSelectVolume: onSelectVolume
                        )
                        Divider()
                        volumeCapabilitySection
                        dualPaneComparatorSection
                    }
                    .padding(16)
                }
            }
        }
        .sheet(isPresented: $showFormatSwapSheet) {
            DriveFormatSwapSheet(
                volumes: volumes,
                theme: theme,
                onBuildSwapPlan: onBuildSwapPlan,
                onStage: { item in
                    onStage(item)
                    statusBanner = "Staged migration copy to \(theme.copy.collectorTitle)."
                },
                onClose: { showFormatSwapSheet = false }
            )
            .frame(minWidth: 680, minHeight: 560)
        }
        .sheet(isPresented: $showWarmOffloadSheet) {
            WarmOffloadSheet(
                volumes: volumes,
                scanRoots: scanRoots,
                videoProjects: videoProjects,
                initialSourcePath: prefillOffloadSource,
                theme: theme,
                onStage: { items in
                    for item in items {
                        onStage(item)
                    }
                    statusBanner = "Staged \(items.count) offload action(s) to \(theme.copy.collectorTitle)."
                },
                onClose: { showWarmOffloadSheet = false }
            )
            .frame(minWidth: 640, minHeight: 520)
        }
    }

    // MARK: - Header

    private var headerToolbar: some View {
        HStack(spacing: 12) {
            Image(systemName: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.dock, fallback: "externaldrive"))
                .font(.title2)
                .foregroundStyle(WorkflowColors.parseHex(palette.dockAccent))
            VStack(alignment: .leading, spacing: 2) {
                Text("Drive Consolidator & Advisor")
                    .font(.title3.weight(.semibold))
                Text("Compare drives side-by-side, check APFS vs ExFAT safety, plan format swaps, and offload projects.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()

            Button {
                prefillOffloadSource = ""
                showWarmOffloadSheet = true
            } label: {
                Label(theme.copy.verbOffload, systemImage: "shippingbox.and.arrow.backward")
            }
            .buttonStyle(.borderedProminent)
            .tint(WorkflowColors.parseHex(palette.dockAccent))

            Button {
                showFormatSwapSheet = true
            } label: {
                Label("Format-Swap Wizard", systemImage: "arrow.left.arrow.right.square")
            }
            .buttonStyle(.bordered)

            Button {
                Task { await onRefresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
        }
        .padding(14)
    }

    // MARK: - Filesystem Capability & Role Cards

    private var volumeCapabilitySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Mounted Volumes & Filesystem Capabilities")
                .font(.headline)

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 320), spacing: 12)], spacing: 12) {
                ForEach(volumes) { volume in
                    volumeCard(volume)
                }
            }
        }
    }

    private func volumeCard(_ volume: VolumeInfo) -> some View {
        let fsBadge = DriveConsolidatorLogic.fsDisplayBadge(volume)
        let fsColor = WorkflowColors.color(for: fsBadge.tone, palette: palette)
        let usedFraction = volume.totalBytes > 0 ? min(1.0, Double(volume.usedBytes) / Double(volume.totalBytes)) : 0

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: volume.isInternal ? "internaldrive.fill" : "externaldrive.fill")
                    .font(.title3)
                    .foregroundStyle(volume.isInternal ? WorkflowColors.parseHex(palette.accent) : WorkflowColors.parseHex(palette.dockAccent))
                VStack(alignment: .leading, spacing: 1) {
                    Text(volume.name)
                        .font(.headline)
                    Text(volume.mountPoint)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                WorkflowPill(text: fsBadge.label, color: fsColor)
                WorkflowFileActionControls(path: volume.mountPoint)
            }

            // Capacity Bar
            VStack(alignment: .leading, spacing: 4) {
                ProgressView(value: usedFraction)
                    .tint(usedFraction > 0.85 ? WorkflowColors.parseHex(palette.danger) : WorkflowColors.parseHex(palette.accent))
                HStack {
                    Text("\(WorkflowBytes.format(volume.usedBytes)) used")
                    Spacer()
                    Text("\(WorkflowBytes.format(volume.freeBytes)) free of \(WorkflowBytes.format(volume.totalBytes))")
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            // Capabilities
            HStack(spacing: 6) {
                capabilityPill("clonefile", supported: volume.supportsClonefile)
                capabilityPill("symlinks", supported: volume.supportsSymlinks)
                capabilityPill("POSIX perms", supported: volume.supportsPosixPerms)
            }

            // Role Picker
            HStack {
                Text("Role")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Picker("Role", selection: Binding(
                    get: { volume.role },
                    set: { newRole in
                        Task {
                            await onSetVolumeRole(SetVolumeRoleRequest(mountPoint: volume.mountPoint, role: newRole))
                            statusBanner = "Updated \(volume.name) role to \(DriveConsolidatorLogic.roleDisplayName(newRole))."
                        }
                    }
                )) {
                    ForEach(VolumeRole.allCases, id: \.self) { role in
                        Text(DriveConsolidatorLogic.roleDisplayName(role)).tag(role)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
            }

            // AppleDouble (._*) Count + 1-click Sweep
            if let appleDoubleCount = volume.appleDoubleCount, appleDoubleCount > 0 {
                HStack {
                    WorkflowPill(
                        text: "\(appleDoubleCount) ._ AppleDouble files",
                        systemImage: "doc.badge.ellipsis",
                        color: WorkflowColors.parseHex(palette.warning)
                    )
                    Spacer()
                    Button("Stage ._* Sweep") {
                        let item = DriveConsolidatorLogic.buildAppleDoubleSweepItem(for: volume)
                        onStage(item)
                        statusBanner = "Staged ._ AppleDouble sweep for \(volume.name) to \(theme.copy.collectorTitle)."
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            if !volume.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(volume.warnings, id: \.self) { warn in
                        Label(warn, systemImage: "exclamationmark.triangle")
                            .font(.caption2)
                            .foregroundStyle(WorkflowColors.parseHex(palette.warning))
                    }
                }
            }
        }
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.2)))
    }

    private func capabilityPill(_ name: String, supported: Bool) -> some View {
        WorkflowPill(
            text: name,
            systemImage: supported ? "checkmark" : "xmark",
            color: supported ? WorkflowColors.parseHex(palette.synced) : WorkflowColors.parseHex(palette.warning)
        )
    }

    // MARK: - Dual-Pane Drive Comparator

    private var dualPaneComparatorSection: some View {
        let left = leftVolume
        let right = rightVolume
        let crossDupes = DriveConsolidatorLogic.crossDriveDuplicates(
            between: left?.mountPoint ?? "",
            and: right?.mountPoint ?? "",
            in: duplicateReport
        )

        return VStack(alignment: .leading, spacing: 12) {
            Text("Dual-Pane Drive Comparator")
                .font(.headline)

            HStack(alignment: .top, spacing: 14) {
                comparatorPane(
                    title: "Left Volume",
                    selection: $leftMount,
                    volume: left,
                    otherMount: right?.mountPoint ?? ""
                )
                comparatorPane(
                    title: "Right Volume",
                    selection: $rightMount,
                    volume: right,
                    otherMount: left?.mountPoint ?? ""
                )
            }

            // Cross-Drive Duplicates Between Left & Right
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(
                        "Cross-Drive Duplicates Between \(left?.name ?? "Left") & \(right?.name ?? "Right") (\(crossDupes.count))",
                        systemImage: "doc.on.doc.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    Spacer()
                }

                if crossDupes.isEmpty {
                    Text("No exact cross-drive duplicates detected between these two volumes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(crossDupes) { group in
                        HStack(spacing: 8) {
                            WorkflowPill(text: WorkflowBytes.shortHash(group.blake3Hash), color: WorkflowColors.parseHex(palette.duplicates))
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(group.files) { f in
                                    Text(f.path)
                                        .font(.caption2.monospaced())
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            Spacer()
                            Text(WorkflowBytes.format(group.reclaimableBytes))
                                .font(.caption.weight(.semibold).monospacedDigit())
                            if let second = group.files.dropFirst().first {
                                Button("Stage Copy Trash") {
                                    onStage(CollectorItem(
                                        action: .moveToTrash,
                                        sourcePath: second.path,
                                        estimatedBytes: group.fileSize,
                                        label: "Trash cross-drive duplicate: \(URL(fileURLWithPath: second.path).lastPathComponent)",
                                        category: .other
                                    ))
                                    statusBanner = "Staged cross-drive duplicate to \(theme.copy.collectorTitle)."
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(8)
                        .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
            }
            .padding(12)
            .background(.background, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.2)))
        }
    }

    private func comparatorPane(
        title: String,
        selection: Binding<String>,
        volume: VolumeInfo?,
        otherMount: String
    ) -> some View {
        let uniqueNodes = DriveConsolidatorLogic.uniqueRootNodes(
            on: volume?.mountPoint ?? "",
            comparedTo: otherMount,
            in: scanRoots
        )

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Picker(title, selection: selection) {
                    ForEach(volumes) { v in
                        Text("\(v.name) (\(DriveConsolidatorLogic.fsDisplayBadge(v).label))").tag(v.mountPoint)
                    }
                }
                .labelsHidden()
            }

            if let volume {
                HStack {
                    VStack(alignment: .leading) {
                        Text("Total: \(WorkflowBytes.format(volume.totalBytes))")
                        Text("Used: \(WorkflowBytes.format(volume.usedBytes))")
                    }
                    Spacer()
                    VStack(alignment: .trailing) {
                        Text("Free: \(WorkflowBytes.format(volume.freeBytes))")
                            .foregroundStyle(WorkflowColors.parseHex(palette.synced))
                        Text(volume.fsRawName)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.caption.monospacedDigit())

                Divider()

                Text("Unique Top-Level Items (\(uniqueNodes.count))")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                if uniqueNodes.isEmpty {
                    Text("Run a scan on \(volume.name) to inspect unique folders.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(uniqueNodes.prefix(8)) { node in
                        HStack(spacing: 6) {
                            Image(systemName: node.isDir ? "folder.fill" : "doc.fill")
                                .font(.caption)
                                .foregroundStyle(WorkflowColors.parseHex(palette.accent))
                            Text(node.name)
                                .font(.caption)
                                .lineLimit(1)
                            Spacer()
                            Text(WorkflowBytes.format(node.logicalBytes))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Button("Offload") {
                                prefillOffloadSource = node.path
                                showWarmOffloadSheet = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                            WorkflowFileActionControls(path: node.path)
                        }
                    }
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(.background, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.secondary.opacity(0.2)))
    }
}

// MARK: - Guided Drive Format-Swap Wizard Sheet

public struct DriveFormatSwapSheet: View {
    public let volumes: [VolumeInfo]
    public let theme: ThemePack
    public let onBuildSwapPlan: @Sendable (DriveFormatSwapRequest) async -> Result<DriveFormatSwapPlan, Error>
    public let onStage: @MainActor @Sendable (CollectorItem) -> Void
    public let onClose: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var sourceMount: String
    @State private var stagingMount: String
    @State private var targetFs: FileSystemType = .apfs
    @State private var isBuilding: Bool = false
    @State private var plan: DriveFormatSwapPlan?
    @State private var errorMessage: String?

    public init(
        volumes: [VolumeInfo],
        theme: ThemePack = WorkflowThemeDefaults.orchardThemePack,
        onBuildSwapPlan: @escaping @Sendable (DriveFormatSwapRequest) async -> Result<DriveFormatSwapPlan, Error>,
        onStage: @escaping @MainActor @Sendable (CollectorItem) -> Void = { _ in },
        onClose: @escaping @MainActor () -> Void = {}
    ) {
        self.volumes = volumes
        self.theme = theme
        self.onBuildSwapPlan = onBuildSwapPlan
        self.onStage = onStage
        self.onClose = onClose
        let defaultSource = volumes.first(where: { !$0.isInternal && $0.fsType == .exfat })
            ?? volumes.first(where: { !$0.isInternal })
            ?? volumes.first
        let defaultStaging = volumes
            .filter { $0.mountPoint != defaultSource?.mountPoint }
            .sorted { $0.freeBytes > $1.freeBytes }
            .first
            ?? volumes.first
        _sourceMount = State(initialValue: defaultSource?.mountPoint ?? "")
        _stagingMount = State(initialValue: defaultStaging?.mountPoint ?? "")
    }

    private var palette: ThemePalette {
        WorkflowThemeDefaults.palette(for: theme, isDark: colorScheme == .dark)
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Guided Drive Format-Swap Wizard")
                        .font(.title3.weight(.bold))
                    Text("Safely stage data with BLAKE3 verification before formatting in Apple Disk Utility. CleanTree never auto-formats drives.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close", action: onClose).buttonStyle(.borderless)
            }
            .padding(16)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        Picker("Source Drive (to reformat)", selection: $sourceMount) {
                            ForEach(volumes) { v in
                                Text("\(v.name) (\(DriveConsolidatorLogic.fsDisplayBadge(v).label) • \(WorkflowBytes.format(v.usedBytes)) used)")
                                    .tag(v.mountPoint)
                            }
                        }
                        Picker("Staging Drive (temporary home)", selection: $stagingMount) {
                            ForEach(volumes) { v in
                                Text("\(v.name) (\(DriveConsolidatorLogic.fsDisplayBadge(v).label) • \(WorkflowBytes.format(v.freeBytes)) free)")
                                    .tag(v.mountPoint)
                            }
                        }
                    }

                    Picker("Target Filesystem", selection: $targetFs) {
                        Text("APFS (Recommended for macOS & Git)").tag(FileSystemType.apfs)
                        Text("ExFAT (Cross-platform Windows/Mac)").tag(FileSystemType.exfat)
                    }
                    .pickerStyle(.segmented)

                    HStack {
                        Button("Build Verified Swap Plan") {
                            buildPlan()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(WorkflowColors.parseHex(palette.accent))
                        .disabled(isBuilding || sourceMount.isEmpty || stagingMount.isEmpty || sourceMount == stagingMount)

                        if sourceMount == stagingMount && !sourceMount.isEmpty {
                            Text("Choose two different drives.")
                                .font(.caption)
                                .foregroundStyle(WorkflowColors.parseHex(palette.warning))
                        }

                        if isBuilding {
                            ProgressView().controlSize(.small)
                        }
                    }

                    if let errorMessage {
                        Label(errorMessage, systemImage: "xmark.octagon.fill")
                            .font(.callout)
                            .foregroundStyle(WorkflowColors.parseHex(palette.danger))
                    }

                    if let plan {
                        let readiness = DriveConsolidatorLogic.evaluateSwapPlan(plan)
                        planSummaryView(plan: plan, readiness: readiness)
                    }
                }
                .padding(16)
            }

            Divider()
            HStack {
                Button {
                    WorkflowWorkspace.openDiskUtility()
                } label: {
                    Label("Open Disk Utility", systemImage: "internaldrive.badge.gearshape")
                }
                .buttonStyle(.bordered)
                .help("Opens Apple Disk Utility so you remain in full control of erasing and formatting.")

                Spacer()

                if let plan {
                    let readiness = DriveConsolidatorLogic.evaluateSwapPlan(plan)
                    Button("Stage Verified Backup Copy") {
                        let stagingFolder = URL(fileURLWithPath: plan.stagingMount)
                            .appendingPathComponent("CleanTree-Swap-\(plan.sourceName)").path
                        onStage(CollectorItem(
                            action: .verifiedCopy,
                            sourcePath: plan.sourceMount,
                            destinationPath: stagingFolder,
                            estimatedBytes: plan.totalBytes,
                            label: "BLAKE3 stage copy: \(plan.sourceName) -> \(plan.stagingName)",
                            category: .archive
                        ))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(WorkflowColors.parseHex(palette.dockAccent))
                    .disabled(!readiness.canProceedToStaging)
                }

                Button("Done", action: onClose)
                    .buttonStyle(.bordered)
            }
            .padding(14)
        }
    }

    private func planSummaryView(plan: DriveFormatSwapPlan, readiness: SwapPlanReadiness) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                WorkflowPill(text: "\(plan.fileCount) files", color: WorkflowColors.parseHex(palette.accent))
                WorkflowPill(text: WorkflowBytes.format(plan.totalBytes), color: WorkflowColors.parseHex(palette.dockAccent))
                WorkflowPill(text: "Est. ~\(plan.estimatedMinutes) min", systemImage: "clock", color: .secondary)
                WorkflowPill(
                    text: readiness.canProceedToStaging ? "5% Space Check Passed" : "Insufficient Space",
                    systemImage: readiness.canProceedToStaging ? "checkmark.shield.fill" : "xmark.shield.fill",
                    color: readiness.canProceedToStaging ? WorkflowColors.parseHex(palette.synced) : WorkflowColors.parseHex(palette.danger)
                )
            }

            Text(readiness.statusMessage)
                .font(.callout)
                .foregroundStyle(readiness.canProceedToStaging ? .primary : WorkflowColors.parseHex(palette.danger))

            if !plan.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(plan.warnings, id: \.self) { w in
                        Label(w, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(WorkflowColors.parseHex(palette.warning))
                    }
                }
            }

            Text("Step-by-Step Verified BLAKE3 Checklist")
                .font(.subheadline.weight(.semibold))

            ForEach(plan.verifiedSteps) { step in
                HStack(alignment: .top, spacing: 10) {
                    Text("\(step.stepNumber)")
                        .font(.caption.weight(.bold).monospacedDigit())
                        .frame(width: 22, height: 22)
                        .background(WorkflowColors.parseHex(palette.accent).opacity(0.16), in: Circle())
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(step.title)
                                .font(.subheadline.weight(.semibold))
                            if step.requiresManualAction {
                                WorkflowPill(text: "Manual in Disk Utility", color: WorkflowColors.parseHex(palette.warning))
                            }
                            if step.verified {
                                WorkflowPill(text: "BLAKE3 Verified", systemImage: "checkmark.seal.fill", color: WorkflowColors.parseHex(palette.synced))
                            }
                        }
                        Text(step.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if let cmd = step.commandPreview, !cmd.isEmpty {
                            Text(cmd)
                                .font(.caption2.monospaced())
                                .padding(6)
                                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }

            Label(plan.diskUtilityHandoffNote, systemImage: "hand.raised.fill")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkflowColors.parseHex(palette.warning).opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    private func buildPlan() {
        isBuilding = true
        errorMessage = nil
        let req = DriveFormatSwapRequest(
            sourceMount: sourceMount,
            stagingMount: stagingMount,
            targetFs: targetFs
        )
        Task {
            let res = await onBuildSwapPlan(req)
            isBuilding = false
            switch res {
            case .success(let swapPlan):
                plan = swapPlan
            case .failure(let err):
                errorMessage = err.localizedDescription
            }
        }
    }
}

// MARK: - Warm Offload / Hibernate / Premiere Move Sheet

public struct WarmOffloadSheet: View {
    public let volumes: [VolumeInfo]
    public let scanRoots: [DirNode]
    public let videoProjects: [VideoProjectInfo]
    public let theme: ThemePack
    public let onStage: @MainActor @Sendable ([CollectorItem]) -> Void
    public let onClose: @MainActor () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var sourcePath: String
    @State private var destinationVolumeMount: String
    @State private var destinationSubdir: String = "Offloaded-Projects"
    @State private var useSymlinkStub: Bool = true
    @State private var hibernateBeforeMove: Bool = true

    public init(
        volumes: [VolumeInfo],
        scanRoots: [DirNode] = [],
        videoProjects: [VideoProjectInfo] = [],
        initialSourcePath: String = "",
        theme: ThemePack = WorkflowThemeDefaults.orchardThemePack,
        onStage: @escaping @MainActor @Sendable ([CollectorItem]) -> Void = { _ in },
        onClose: @escaping @MainActor () -> Void = {}
    ) {
        self.volumes = volumes
        self.scanRoots = scanRoots
        self.videoProjects = videoProjects
        self.theme = theme
        self.onStage = onStage
        self.onClose = onClose
        _sourcePath = State(initialValue: initialSourcePath)
        let external = volumes.first(where: { !$0.isInternal && $0.fsType == .apfs })
            ?? volumes.first(where: { !$0.isInternal })
            ?? volumes.first
        _destinationVolumeMount = State(initialValue: external?.mountPoint ?? "")
    }

    private var palette: ThemePalette {
        WorkflowThemeDefaults.palette(for: theme, isDark: colorScheme == .dark)
    }

    private var destinationVolume: VolumeInfo? {
        volumes.first(where: { $0.mountPoint == destinationVolumeMount })
    }

    private var computedDestinationPath: String {
        let projectName = URL(fileURLWithPath: sourcePath).lastPathComponent
        guard !destinationVolumeMount.isEmpty, !projectName.isEmpty else { return "" }
        let base = URL(fileURLWithPath: destinationVolumeMount)
        let folder = destinationSubdir.trimmingCharacters(in: .whitespacesAndNewlines)
        if folder.isEmpty {
            return base.appendingPathComponent(projectName).path
        }
        return base.appendingPathComponent(folder).appendingPathComponent(projectName).path
    }

    public var body: some View {
        let warnings = DriveConsolidatorLogic.premiereMoveWarnings(
            sourcePath: sourcePath,
            useSymlinkStub: useSymlinkStub,
            videoProjects: videoProjects,
            destinationVolume: destinationVolume
        )

        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Warm Offload, Hibernate & Premiere Move")
                        .font(.title3.weight(.bold))
                    Text("Move a project to an external SSD with BLAKE3 verification, optional symlink ghost stub, and hibernate cache stripping.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close", action: onClose).buttonStyle(.borderless)
            }
            .padding(16)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Source Project Folder")
                            .font(.headline)
                        HStack {
                            TextField("/Users/.../Projects/my-project", text: $sourcePath)
                                .textFieldStyle(.roundedBorder)
                            Button("Browse…") {
                                if let chosen = WorkflowWorkspace.chooseDirectory(prompt: "Select Project Folder") {
                                    sourcePath = chosen
                                }
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    VStack(alignment: .leading, spacing: 6) {
                        Text("Destination SSD & Folder")
                            .font(.headline)
                        Picker("Destination Drive", selection: $destinationVolumeMount) {
                            ForEach(volumes) { v in
                                Text("\(v.name) (\(DriveConsolidatorLogic.fsDisplayBadge(v).label) • \(WorkflowBytes.format(v.freeBytes)) free)")
                                    .tag(v.mountPoint)
                            }
                        }
                        TextField("Subfolder on SSD", text: $destinationSubdir)
                            .textFieldStyle(.roundedBorder)
                        if !computedDestinationPath.isEmpty {
                            Text("Destination: \(computedDestinationPath)")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Move & Hibernate Options")
                            .font(.headline)
                        Picker("Offload Mode", selection: $useSymlinkStub) {
                            Text("Symlink Ghost Stub (keeps local path working)").tag(true)
                            Text("Direct Move (recommended for Premiere)").tag(false)
                        }
                        .pickerStyle(.segmented)

                        Toggle("Hibernate before move (strip node_modules / target / venv & write rehydrate receipt)", isOn: $hibernateBeforeMove)
                    }

                    if !warnings.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Label("Premiere & Filesystem Safety Check", systemImage: "film.stack")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(WorkflowColors.parseHex(palette.warning))
                            ForEach(warnings, id: \.self) { warn in
                                Text("• \(warn)")
                                    .font(.caption)
                            }
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(WorkflowColors.parseHex(palette.warning).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(16)
            }

            Divider()
            HStack {
                Spacer()
                Button("Cancel", action: onClose).buttonStyle(.bordered)
                Button("Stage Offload to \(theme.copy.collectorTitle)") {
                    let estimated = scanRoots.first(where: { $0.path == sourcePath })?.logicalBytes ?? 0
                    let items = DriveConsolidatorLogic.buildOffloadCollectorItems(
                        sourcePath: sourcePath,
                        destinationPath: computedDestinationPath,
                        estimatedBytes: estimated,
                        useSymlinkStub: useSymlinkStub,
                        hibernateBeforeMove: hibernateBeforeMove
                    )
                    onStage(items)
                    onClose()
                }
                .buttonStyle(.borderedProminent)
                .tint(WorkflowColors.parseHex(palette.dockAccent))
                .disabled(sourcePath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || computedDestinationPath.isEmpty)
            }
            .padding(14)
        }
    }
}
