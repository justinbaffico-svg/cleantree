import CleanTreeKit
import SwiftUI

// MARK: - Pure Testable Logic for Collector Drawer

struct CollectorActionGroup: Identifiable, Sendable, Hashable {
    var id: ActionKind { action }
    let action: ActionKind
    let title: String
    let icon: String
    let items: [CollectorItem]
    let totalBytes: UInt64
}

enum CollectorDrawerLogic {
    static func isReclaimAction(_ action: ActionKind) -> Bool {
        switch action {
        case .moveToTrash, .permanentDelete, .cleanAppleDouble, .apfsCloneDedup, .pruneWorktree, .hibernate:
            return true
        case .verifiedMove, .verifiedCopy, .offloadDirect, .offloadSymlinkStub, .rehydrate, .travelMirrorSync, .travelMirrorReconcile:
            return false
        }
    }

    static func isMoveAction(_ action: ActionKind) -> Bool {
        switch action {
        case .verifiedMove, .verifiedCopy, .offloadDirect, .offloadSymlinkStub:
            return true
        default:
            return false
        }
    }

    static func themedVerb(for action: ActionKind, copy: ThemeCopy) -> String {
        switch action {
        case .moveToTrash: return copy.verbCleanBloat
        case .permanentDelete: return "Permanent Delete"
        case .cleanAppleDouble: return copy.verbCleanBloat
        case .apfsCloneDedup: return copy.verbDedup
        case .pruneWorktree: return copy.verbPruneWorktree
        case .offloadDirect, .offloadSymlinkStub: return copy.verbOffload
        case .verifiedMove: return "Verified Move"
        case .verifiedCopy: return "Verified Copy"
        case .hibernate: return "Hibernate"
        case .rehydrate: return copy.verbWake
        case .travelMirrorSync, .travelMirrorReconcile: return copy.verbTravelSync
        }
    }

    static func themedIcon(for action: ActionKind, icons: ThemeIcons) -> String {
        switch action {
        case .moveToTrash, .cleanAppleDouble, .hibernate:
            return WorkflowThemeDefaults.sfSymbolName(from: icons.sweep, fallback: "trash")
        case .permanentDelete:
            return "trash.slash.fill"
        case .apfsCloneDedup:
            return WorkflowThemeDefaults.sfSymbolName(from: icons.rake, fallback: "doc.on.doc")
        case .pruneWorktree:
            return WorkflowThemeDefaults.sfSymbolName(from: icons.prune, fallback: "scissors")
        case .offloadDirect, .offloadSymlinkStub, .verifiedMove, .verifiedCopy:
            return WorkflowThemeDefaults.sfSymbolName(from: icons.dock, fallback: "externaldrive")
        case .rehydrate:
            return WorkflowThemeDefaults.sfSymbolName(from: icons.awake, fallback: "sun.max.fill")
        case .travelMirrorSync, .travelMirrorReconcile:
            return WorkflowThemeDefaults.sfSymbolName(from: icons.travel, fallback: "airplane")
        }
    }

    static func totalReclaimBytes(_ items: [CollectorItem]) -> UInt64 {
        items.filter { isReclaimAction($0.action) }.reduce(UInt64(0)) { $0 &+ $1.estimatedBytes }
    }

    static func totalMoveBytes(_ items: [CollectorItem]) -> UInt64 {
        items.filter { isMoveAction($0.action) }.reduce(UInt64(0)) { $0 &+ $1.estimatedBytes }
    }

    static func groupedItems(_ items: [CollectorItem], theme: ThemePack) -> [CollectorActionGroup] {
        var order: [ActionKind] = []
        var map: [ActionKind: [CollectorItem]] = [:]
        for item in items {
            if map[item.action] == nil {
                order.append(item.action)
                map[item.action] = []
            }
            map[item.action]?.append(item)
        }
        return order.compactMap { action in
            guard let groupItems = map[action], !groupItems.isEmpty else { return nil }
            let sum = groupItems.reduce(UInt64(0)) { $0 &+ $1.estimatedBytes }
            return CollectorActionGroup(
                action: action,
                title: themedVerb(for: action, copy: theme.copy),
                icon: themedIcon(for: action, icons: theme.icons),
                items: groupItems,
                totalBytes: sum
            )
        }
    }
}

// MARK: - Collector Drawer View

public struct CollectorDrawerView: View {
    public let items: [CollectorItem]
    public let theme: ThemePack
    public let isRunningDryRun: Bool
    public let onRemoveItem: @MainActor @Sendable (String) -> Void
    public let onClearAll: @MainActor @Sendable () -> Void
    public let onRunDryRun: @Sendable () async -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isExpanded: Bool = true

    public init(
        items: [CollectorItem],
        theme: ThemePack = WorkflowThemeDefaults.orchardThemePack,
        isRunningDryRun: Bool = false,
        onRemoveItem: @escaping @MainActor @Sendable (String) -> Void = { _ in },
        onClearAll: @escaping @MainActor @Sendable () -> Void = {},
        onRunDryRun: @escaping @Sendable () async -> Void = {}
    ) {
        self.items = items
        self.theme = theme
        self.isRunningDryRun = isRunningDryRun
        self.onRemoveItem = onRemoveItem
        self.onClearAll = onClearAll
        self.onRunDryRun = onRunDryRun
    }

    private var palette: ThemePalette {
        WorkflowThemeDefaults.palette(for: theme, isDark: colorScheme == .dark)
    }

    public var body: some View {
        let reclaimBytes = CollectorDrawerLogic.totalReclaimBytes(items)
        let moveBytes = CollectorDrawerLogic.totalMoveBytes(items)
        let groups = CollectorDrawerLogic.groupedItems(items, theme: theme)

        VStack(spacing: 0) {
            // Drawer Header Bar
            HStack(spacing: 10) {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        isExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.up")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.secondary)
                        Image(systemName: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.collector, fallback: "basket.fill"))
                            .font(.title3)
                            .foregroundStyle(WorkflowColors.parseHex(palette.accent))
                        Text(theme.copy.collectorTitle)
                            .font(.headline)
                        WorkflowPill(text: "\(items.count)", color: WorkflowColors.parseHex(palette.accent))
                    }
                }
                .buttonStyle(.plain)

                if reclaimBytes > 0 {
                    WorkflowPill(
                        text: "Reclaim \(WorkflowBytes.format(reclaimBytes))",
                        systemImage: "sparkles",
                        color: WorkflowColors.parseHex(palette.synced)
                    )
                }
                if moveBytes > 0 {
                    WorkflowPill(
                        text: "Move \(WorkflowBytes.format(moveBytes))",
                        systemImage: "externaldrive",
                        color: WorkflowColors.parseHex(palette.dockAccent)
                    )
                }

                Spacer()

                if !items.isEmpty {
                    Button("Clear All", action: onClearAll)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isRunningDryRun)
                }

                Button {
                    Task { await onRunDryRun() }
                } label: {
                    if isRunningDryRun {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.small)
                            Text("Validating…")
                        }
                    } else {
                        Label("Dry-Run & Review", systemImage: "checkmark.shield.fill")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(WorkflowColors.parseHex(palette.accent))
                .disabled(items.isEmpty || isRunningDryRun)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if isExpanded {
                Divider()
                if items.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "tray")
                            .foregroundStyle(.secondary)
                        Text("Your \(theme.copy.collectorTitle) is empty. Stage caches, duplicate files, worktrees, or SSD offloads to review them safely in one Dry-Run.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }
                    .padding(14)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(groups) { group in
                                groupCard(group)
                            }
                        }
                        .padding(12)
                    }
                    .frame(maxHeight: 240)
                }
            }
        }
        .background(.regularMaterial)
        .overlay(alignment: .top) { Divider() }
    }

    private func groupCard(_ group: CollectorActionGroup) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: group.icon)
                    .foregroundStyle(WorkflowColors.parseHex(palette.accent))
                Text(group.title)
                    .font(.subheadline.weight(.semibold))
                WorkflowPill(text: "\(group.items.count)", color: .secondary)
                Spacer()
                Text(WorkflowBytes.format(group.totalBytes))
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            ForEach(group.items) { item in
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.label)
                            .font(.caption.weight(.medium))
                        Text(item.destinationPath.map { "\(item.sourcePath) → \($0)" } ?? item.sourcePath)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Spacer()
                    Text(WorkflowBytes.format(item.estimatedBytes))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Button {
                        WorkflowWorkspace.revealInFinder(item.sourcePath)
                    } label: {
                        Image(systemName: "folder")
                    }
                    .buttonStyle(.borderless)
                    .help("Reveal in Finder")

                    Button {
                        onRemoveItem(item.id)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                    .disabled(isRunningDryRun)
                    .help("Remove from \(theme.copy.collectorTitle)")
                }
                .padding(.vertical, 4)
                .padding(.horizontal, 8)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
            }
        }
    }
}
