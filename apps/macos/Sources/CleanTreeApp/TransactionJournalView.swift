import CleanTreeKit
import SwiftUI

// MARK: - Pure Testable Logic for Transaction Journal

enum TransactionJournalFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case completed = "Completed"
    case undone = "Undone"
    case failed = "Failed"

    var id: String { rawValue }
}

enum TransactionJournalLogic {
    static func statusSpec(_ status: TransactionStatus) -> (label: String, icon: String, tone: WorkflowTone) {
        switch status {
        case .completed:
            return ("Completed", "checkmark.circle.fill", .synced)
        case .partiallyFailed:
            return ("Partially Failed", "exclamationmark.triangle.fill", .warning)
        case .failed:
            return ("Failed", "xmark.octagon.fill", .danger)
        case .undone:
            return ("Undone", "arrow.uturn.backward.circle.fill", .dock)
        }
    }

    static func canUndo(_ record: TransactionRecord) -> Bool {
        guard record.undoable else { return false }
        switch record.status {
        case .completed, .partiallyFailed:
            return true
        case .undone, .failed:
            return false
        }
    }

    static func filtered(_ records: [TransactionRecord], filter: TransactionJournalFilter) -> [TransactionRecord] {
        switch filter {
        case .all:
            return records
        case .completed:
            return records.filter { $0.status == .completed }
        case .undone:
            return records.filter { $0.status == .undone }
        case .failed:
            return records.filter { $0.status == .failed || $0.status == .partiallyFailed }
        }
    }
}

// MARK: - Transaction Journal View

public struct TransactionJournalView: View {
    public let records: [TransactionRecord]
    public let theme: ThemePack
    public let isLoading: Bool
    public let onUndo: @Sendable (String) async -> Result<TransactionRecord, Error>
    public let onRefresh: @Sendable () async -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var filter: TransactionJournalFilter = .all
    @State private var expandedRecordIds: Set<String> = []
    @State private var undoingIds: Set<String> = []
    @State private var statusBanner: String?

    public init(
        records: [TransactionRecord],
        theme: ThemePack = WorkflowThemeDefaults.orchardThemePack,
        isLoading: Bool = false,
        onUndo: @escaping @Sendable (String) async -> Result<TransactionRecord, Error> = { _ in .failure(CancellationError()) },
        onRefresh: @escaping @Sendable () async -> Void = {}
    ) {
        self.records = records
        self.theme = theme
        self.isLoading = isLoading
        self.onUndo = onUndo
        self.onRefresh = onRefresh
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

            let visible = TransactionJournalLogic.filtered(records, filter: filter)
            if isLoading && records.isEmpty {
                ProgressView("Loading transaction journal…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visible.isEmpty {
                ContentUnavailableView(
                    "No Transactions Recorded",
                    systemImage: "clock.arrow.circlepath",
                    description: Text("Every Trash-first cleanup, verified SSD move, and APFS deduplication is journaled here with 1-click Undo.")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(visible) { record in
                            recordCard(record)
                        }
                    }
                    .padding(16)
                }
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            Image(systemName: "clock.arrow.circlepath")
                .font(.title2)
                .foregroundStyle(WorkflowColors.parseHex(palette.accent))
            VStack(alignment: .leading, spacing: 2) {
                Text("Transaction Journal")
                    .font(.title3.weight(.semibold))
                Text("Full audit log of verified storage actions with 1-click Undo.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Picker("Filter", selection: $filter) {
                ForEach(TransactionJournalFilter.allCases) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .pickerStyle(.segmented)
            .frame(maxWidth: 320)

            Button {
                Task { await onRefresh() }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .disabled(isLoading)
        }
        .padding(14)
    }

    private func recordCard(_ record: TransactionRecord) -> some View {
        let status = TransactionJournalLogic.statusSpec(record.status)
        let statusColor = WorkflowColors.color(for: status.tone, palette: palette)
        let isUndoEligible = TransactionJournalLogic.canUndo(record)
        let isUndoing = undoingIds.contains(record.id)
        let isExpanded = expandedRecordIds.contains(record.id)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                WorkflowPill(text: status.label, systemImage: status.icon, color: statusColor)
                Text(record.summary)
                    .font(.headline)
                    .lineLimit(2)
                Spacer()
                Text(record.createdAt)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)

                Button {
                    undoingIds.insert(record.id)
                    Task {
                        let res = await onUndo(record.id)
                        undoingIds.remove(record.id)
                        switch res {
                        case .success(let updated):
                            statusBanner = "Undid transaction \(WorkflowBytes.shortHash(updated.id, length: 8))."
                        case .failure(let err):
                            statusBanner = "Undo failed: \(err.localizedDescription)"
                        }
                    }
                } label: {
                    if isUndoing {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Undo", systemImage: "arrow.uturn.backward")
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(WorkflowColors.parseHex(palette.dockAccent))
                .controlSize(.small)
                .disabled(!isUndoEligible || isUndoing)
            }

            HStack(spacing: 10) {
                if record.bytesReclaimed > 0 {
                    WorkflowPill(
                        text: "Reclaimed \(WorkflowBytes.format(record.bytesReclaimed))",
                        systemImage: "sparkles",
                        color: WorkflowColors.parseHex(palette.synced)
                    )
                }
                if record.bytesMoved > 0 {
                    WorkflowPill(
                        text: "Moved \(WorkflowBytes.format(record.bytesMoved))",
                        systemImage: "externaldrive",
                        color: WorkflowColors.parseHex(palette.dockAccent)
                    )
                }
                WorkflowPill(text: "\(record.operations.count) operation\(record.operations.count == 1 ? "" : "s")", color: .secondary)

                Spacer()

                if !record.undoRecipe.isEmpty || !record.operations.isEmpty {
                    Button {
                        if isExpanded {
                            expandedRecordIds.remove(record.id)
                        } else {
                            expandedRecordIds.insert(record.id)
                        }
                    } label: {
                        Label(isExpanded ? "Hide Details" : "Undo Notes & Details", systemImage: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption)
                    }
                    .buttonStyle(.borderless)
                }
            }

            if let error = record.error, !error.isEmpty {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(WorkflowColors.parseHex(palette.danger))
            }

            if isExpanded {
                Divider()
                if !record.undoRecipe.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Itemized Undo Notes")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        ForEach(Array(record.undoRecipe.enumerated()), id: \.offset) { _, recipe in
                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(DryRunConfirmLogic.actionTitle(recipe.action))
                                        .font(.caption.weight(.semibold))
                                    Spacer()
                                    WorkflowFileActionControls(path: recipe.movedDestination ?? recipe.originalSource)
                                }
                                Text(recipe.notes)
                                    .font(.caption)
                                Text(recipe.movedDestination.map { "\(recipe.originalSource) → \($0)" } ?? recipe.originalSource)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                if let symlink = recipe.createdSymlink {
                                    Text("Symlink: \(symlink)")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .padding(8)
                            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.2)))
    }
}
