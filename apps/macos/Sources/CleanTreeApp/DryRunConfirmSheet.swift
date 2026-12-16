import CleanTreeKit
import SwiftUI

// MARK: - Pure Testable Logic for Dry-Run Confirmation

enum DryRunConfirmLogic {
    /// Checks whether a blocker message is a daemon-declared soft-block (overrideable with `force=true`).
    static func isForceableSoftBlocker(_ blocker: String) -> Bool {
        let lower = blocker.lowercased()
        return lower.contains("force=true") || lower.contains("explicit confirmation")
    }

    static func hasForceableSoftBlockers(in plan: DryRunPlan) -> Bool {
        !plan.blockers.isEmpty && plan.blockers.allSatisfy(isForceableSoftBlocker)
    }

    static func hasHardBlockers(in plan: DryRunPlan) -> Bool {
        if plan.blockers.isEmpty {
            return !plan.canExecute
        }
        return plan.blockers.contains { !isForceableSoftBlocker($0) }
    }

    /// Determines whether the Execute Verified Plan button should be enabled.
    static func canProceed(plan: DryRunPlan, forceConfirmed: Bool) -> Bool {
        if plan.canExecute {
            return true
        }
        if hasForceableSoftBlockers(in: plan) && !hasHardBlockers(in: plan) && forceConfirmed {
            return true
        }
        return false
    }

    static func actionTitle(_ action: ActionKind) -> String {
        switch action {
        case .moveToTrash: return "Move to Trash"
        case .permanentDelete: return "Permanently delete"
        case .verifiedMove: return "BLAKE3 Verified Move"
        case .verifiedCopy: return "BLAKE3 Verified Copy"
        case .apfsCloneDedup: return "Replace duplicate (APFS Clone)"
        case .offloadDirect: return "Offload to External SSD"
        case .offloadSymlinkStub: return "Offload + Symlink Stub"
        case .hibernate: return "Hibernate Caches"
        case .rehydrate: return "Rehydrate"
        case .pruneWorktree: return "Prune Worktree"
        case .cleanAppleDouble: return "Sweep ._ AppleDouble"
        case .travelMirrorSync: return "Travel Mirror Sync"
        case .travelMirrorReconcile: return "Travel Mirror Reconcile"
        }
    }

    static func completionTitle(for status: TransactionStatus) -> String {
        switch status {
        case .completed: return "Transaction Completed"
        case .partiallyFailed: return "Completed with Partial Failures"
        case .failed: return "Transaction Failed"
        case .undone: return "Transaction Undone"
        }
    }

    static func completionIcon(for status: TransactionStatus) -> String {
        switch status {
        case .completed: return "checkmark.seal.fill"
        case .partiallyFailed: return "exclamationmark.triangle.fill"
        case .failed: return "xmark.octagon.fill"
        case .undone: return "arrow.uturn.backward.circle.fill"
        }
    }

    static func completionTone(for status: TransactionStatus) -> WorkflowTone {
        switch status {
        case .completed: return .synced
        case .partiallyFailed: return .warning
        case .failed: return .danger
        case .undone: return .dock
        }
    }
}

// MARK: - Dry-Run Confirmation Sheet

public struct DryRunConfirmSheet: View {
    public let plan: DryRunPlan
    public let items: [CollectorItem]
    public let theme: ThemePack
    public let isExecuting: Bool
    public let onExecute: @Sendable (ExecutePlanRequest) async -> Result<TransactionRecord, Error>
    public let onCancel: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var forceConfirmed: Bool = false
    @State private var localExecuting: Bool = false
    @State private var executionError: String?
    @State private var completedRecord: TransactionRecord?

    public init(
        plan: DryRunPlan,
        items: [CollectorItem],
        theme: ThemePack = WorkflowThemeDefaults.orchardThemePack,
        isExecuting: Bool = false,
        onExecute: @escaping @Sendable (ExecutePlanRequest) async -> Result<TransactionRecord, Error> = { _ in .failure(CancellationError()) },
        onCancel: @escaping () -> Void = {}
    ) {
        self.plan = plan
        self.items = items
        self.theme = theme
        self.isExecuting = isExecuting
        self.onExecute = onExecute
        self.onCancel = onCancel
    }

    private var palette: ThemePalette {
        WorkflowThemeDefaults.palette(for: theme, isDark: colorScheme == .dark)
    }

    private var isBusy: Bool {
        isExecuting || localExecuting
    }

    private var canExecuteNow: Bool {
        DryRunConfirmLogic.canProceed(plan: plan, forceConfirmed: forceConfirmed) && !isBusy
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerSection
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let completedRecord {
                        completedSummaryCard(completedRecord)
                    } else {
                        summaryRow

                        if !plan.blockers.isEmpty {
                            blockersBanner
                        }

                        if !plan.warnings.isEmpty {
                            warningsBanner
                        }

                        if DryRunConfirmLogic.hasForceableSoftBlockers(in: plan) && !DryRunConfirmLogic.hasHardBlockers(in: plan) {
                            Toggle(isOn: $forceConfirmed) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Explicitly override forceable safety blocks")
                                        .font(.callout.weight(.semibold))
                                    Text("I have reviewed the blocked items above and want to execute this plan with force enabled.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(10)
                            .background(WorkflowColors.parseHex(palette.danger).opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        }

                        operationsList
                    }

                    if let executionError {
                        Label(executionError, systemImage: "xmark.octagon.fill")
                            .font(.callout)
                            .foregroundStyle(WorkflowColors.parseHex(palette.danger))
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(WorkflowColors.parseHex(palette.danger).opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(16)
            }

            Divider()
            footerSection
        }
        .interactiveDismissDisabled(isBusy)
    }

    // MARK: - Sections

    private func statusColor(for status: TransactionStatus) -> Color {
        switch DryRunConfirmLogic.completionTone(for: status) {
        case .synced: return WorkflowColors.parseHex(palette.synced)
        case .warning: return WorkflowColors.parseHex(palette.warning)
        case .danger: return WorkflowColors.parseHex(palette.danger)
        case .dock: return WorkflowColors.parseHex(palette.dockAccent)
        default: return WorkflowColors.parseHex(palette.accent)
        }
    }

    private var headerSection: some View {
        let headerIcon: String
        let headerColor: Color
        let subtitle: String
        if let completedRecord {
            headerIcon = DryRunConfirmLogic.completionIcon(for: completedRecord.status)
            headerColor = statusColor(for: completedRecord.status)
            subtitle = DryRunConfirmLogic.completionTitle(for: completedRecord.status)
        } else if isBusy {
            headerIcon = "arrow.triangle.2.circlepath"
            headerColor = WorkflowColors.parseHex(palette.accent)
            subtitle = "Executing verified plan on disk…"
        } else {
            headerIcon = plan.canExecute ? "checkmark.shield.fill" : "exclamationmark.shield.fill"
            headerColor = plan.canExecute ? WorkflowColors.parseHex(palette.synced) : WorkflowColors.parseHex(palette.danger)
            subtitle = "Plan \(WorkflowBytes.shortHash(plan.planId, length: 10)) • Nothing has been modified on disk yet."
        }
        return HStack(spacing: 12) {
            Image(systemName: headerIcon)
                .font(.title2)
                .foregroundStyle(headerColor)
            VStack(alignment: .leading, spacing: 2) {
                Text(completedRecord == nil ? "Dry-Run Plan Review" : "Transaction Receipt")
                    .font(.title3.weight(.bold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Close", action: onCancel)
                .buttonStyle(.borderless)
                .disabled(isBusy)
        }
        .padding(16)
    }

    private var summaryRow: some View {
        HStack(spacing: 12) {
            summaryCard(title: "Operations", value: "\(plan.operations.count)", color: WorkflowColors.parseHex(palette.accent))
            summaryCard(title: "Bytes Reclaimed", value: WorkflowBytes.format(plan.totalBytesReclaimed), color: WorkflowColors.parseHex(palette.synced))
            summaryCard(title: "Bytes Moved", value: WorkflowBytes.format(plan.totalBytesMoved), color: WorkflowColors.parseHex(palette.dockAccent))
            summaryCard(
                title: "Status",
                value: plan.canExecute ? "Ready" : "Blocked",
                color: plan.canExecute ? WorkflowColors.parseHex(palette.synced) : WorkflowColors.parseHex(palette.danger)
            )
        }
    }

    private func summaryCard(title: String, value: String, color: Color) -> some View {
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

    private var blockersBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Blockers (\(plan.blockers.count)) — Execution Disabled Until Cleared", systemImage: "hand.raised.fill")
                .font(.subheadline.weight(.bold))
                .foregroundStyle(WorkflowColors.parseHex(palette.danger))
            ForEach(plan.blockers, id: \.self) { blocker in
                Text("• \(blocker)")
                    .font(.caption)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkflowColors.parseHex(palette.danger).opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WorkflowColors.parseHex(palette.danger).opacity(0.4)))
    }

    private var warningsBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Warnings (\(plan.warnings.count))", systemImage: "exclamationmark.triangle.fill")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(WorkflowColors.parseHex(palette.warning))
            ForEach(plan.warnings, id: \.self) { warning in
                Text("• \(warning)")
                    .font(.caption)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WorkflowColors.parseHex(palette.warning).opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(WorkflowColors.parseHex(palette.warning).opacity(0.35)))
    }

    private var operationsList: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Itemized Operations")
                .font(.headline)

            ForEach(plan.operations) { op in
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        WorkflowPill(
                            text: DryRunConfirmLogic.actionTitle(op.action),
                            color: op.blockedReason != nil ? WorkflowColors.parseHex(palette.danger) : WorkflowColors.parseHex(palette.accent)
                        )
                        if op.usesTrash {
                            WorkflowPill(text: "Trash-First", systemImage: "trash", color: WorkflowColors.parseHex(palette.synced))
                        } else if op.isDestructive {
                            WorkflowPill(text: "Bypasses Trash", systemImage: "exclamationmark.triangle", color: WorkflowColors.parseHex(palette.danger))
                        }
                        if op.verifiesBlake3 {
                            WorkflowPill(text: "Will verify with BLAKE3", systemImage: "lock.shield", color: WorkflowColors.parseHex(palette.dockAccent))
                        }
                        Spacer()
                        Text(WorkflowBytes.format(op.bytesAffected))
                            .font(.caption.weight(.semibold).monospacedDigit())
                    }

                    Text(op.destinationPath.map { "\(op.sourcePath)  →  \($0)" } ?? op.sourcePath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .truncationMode(.middle)

                    if let blocked = op.blockedReason {
                        Label(blocked, systemImage: "xmark.octagon.fill")
                            .font(.caption)
                            .foregroundStyle(WorkflowColors.parseHex(palette.danger))
                    }

                    ForEach(op.warnings, id: \.self) { warn in
                        Label(warn, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(WorkflowColors.parseHex(palette.warning))
                    }
                }
                .padding(10)
                .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
            }
        }
    }

    private func completedSummaryCard(_ record: TransactionRecord) -> some View {
        let color = statusColor(for: record.status)
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: DryRunConfirmLogic.completionIcon(for: record.status))
                    .font(.title)
                    .foregroundStyle(color)
                VStack(alignment: .leading, spacing: 2) {
                    Text(DryRunConfirmLogic.completionTitle(for: record.status))
                        .font(.title3.weight(.bold))
                        .foregroundStyle(color)
                    Text(record.summary)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            if let errorText = record.error, !errorText.isEmpty {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(color)
            }
            if record.status != .completed {
                Text("Unfinished items were retained in your \(theme.copy.collectorTitle) for inspection.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 12) {
                WorkflowPill(text: "Reclaimed: \(WorkflowBytes.format(record.bytesReclaimed))", color: WorkflowColors.parseHex(palette.synced))
                WorkflowPill(text: "Moved: \(WorkflowBytes.format(record.bytesMoved))", color: WorkflowColors.parseHex(palette.dockAccent))
                if record.undoable {
                    WorkflowPill(text: "Undoable in Journal", systemImage: "arrow.uturn.backward", color: WorkflowColors.parseHex(palette.accent))
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.11), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(color.opacity(0.35)))
    }

    private var footerSection: some View {
        HStack {
            if isBusy {
                ProgressView().controlSize(.small)
                Text("Executing verified transaction…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if completedRecord == nil {
                Button("Cancel", action: onCancel)
                    .buttonStyle(.bordered)
                    .disabled(isBusy)

                Button("Execute Verified Plan") {
                    localExecuting = true
                    executionError = nil
                    let req = ExecutePlanRequest(planId: plan.planId, items: items, force: forceConfirmed)
                    Task {
                        let res = await onExecute(req)
                        localExecuting = false
                        switch res {
                        case .success(let rec):
                            completedRecord = rec
                        case .failure(let err):
                            executionError = err.localizedDescription
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(forceConfirmed ? WorkflowColors.parseHex(palette.danger) : WorkflowColors.parseHex(palette.accent))
                .disabled(!canExecuteNow)
            } else {
                Button("Done", action: onCancel)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
    }
}
