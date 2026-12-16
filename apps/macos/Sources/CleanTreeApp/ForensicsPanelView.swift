import CleanTreeKit
import SwiftUI

/// Level 3 (Advanced / Full Chaos) panel: APFS block deltas, local snapshots, inode and hard
/// link counts, open-file locks per external drive, RAM/Swap breakdown, daemon jobs and alerts.
struct ForensicsPanelView: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Image(systemName: "stethoscope")
                    Text(themeManager.copy.complexityAdvanced).font(.headline)
                    Spacer()
                    Button {
                        Task {
                            await appState.refreshTelemetry()
                            await appState.refreshLocksForExternalVolumes()
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(.borderless)
                    .help("Refresh telemetry and open-file locks")
                }
                apfsBlocks
                inodeSection
                snapshots
                locks
                memory
                jobsAndAlerts
            }
            .padding(14)
        }
        .background(themeManager.color(\.surfaceSecondary).opacity(0.35))
        .task {
            await appState.refreshLocksForExternalVolumes()
        }
    }

    // MARK: APFS

    private var apfsBlocks: some View {
        let subject = appState.selectedNode
        let logical = subject?.logicalBytes ?? appState.activeScanSummary?.totalLogicalBytes ?? 0
        let physical = subject?.physicalBytes ?? appState.activeScanSummary?.totalPhysicalBytes ?? 0
        let delta = Int64(clamping: physical) - Int64(clamping: logical)
        return ForensicsGroup(title: "APFS Blocks", symbol: "square.stack.3d.up") {
            Text(subject?.name ?? "All scanned roots")
                .font(.caption.weight(.medium))
                .lineLimit(1)
            KeyValueRow(key: "Logical", value: ByteText.format(logical))
            KeyValueRow(key: "Physical", value: ByteText.format(physical))
            KeyValueRow(
                key: "Delta",
                value: (delta >= 0 ? "+" : "−") + ByteText.format(delta.magnitude),
                valueColor: delta > 0 ? themeManager.color(\.warning) : themeManager.color(\.synced)
            )
            if logical > 0 {
                let ratio = Double(physical) / Double(logical)
                ProgressView(value: min(1, ratio / 2)) {
                    Text(String(format: "%.0f%% of logical size allocated", ratio * 100)).font(.caption2)
                }
                .tint(delta > 0 ? themeManager.color(\.warning) : themeManager.color(\.synced))
            }
            Text(delta < 0
                 ? "Clones, sparse files or compression save space here."
                 : "Block rounding and small files add allocation overhead.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
    }

    // MARK: Inode

    @ViewBuilder
    private var inodeSection: some View {
        ForensicsGroup(title: "Inode & Links", symbol: "link") {
            if let node = appState.selectedNode {
                KeyValueRow(key: "Inode", value: node.inode.map(String.init) ?? "—")
                KeyValueRow(key: "Hard links", value: node.hardlinkCount.map(String.init) ?? "—",
                            valueColor: (node.hardlinkCount ?? 0) > 1 ? themeManager.color(\.warning) : nil)
                KeyValueRow(key: "Files", value: "\(node.fileCount)")
                KeyValueRow(key: "Folders", value: "\(node.dirCount)")
                KeyValueRow(key: "Symlink", value: node.isSymlink ? "Yes" : "No")
                if !node.badges.isEmpty {
                    Text(node.badges.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Select a folder or file in Explorer.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Snapshots

    private var snapshots: some View {
        let list = appState.activeScanSummary?.apfsSnapshots ?? []
        return ForensicsGroup(title: "Local Snapshots (\(list.count))", symbol: "camera.viewfinder") {
            if list.isEmpty {
                Text(appState.activeScanSummary == nil ? "Scan to list APFS local snapshots." : "No local snapshots found.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(list.prefix(12)) { snapshot in
                VStack(alignment: .leading, spacing: 1) {
                    Text(snapshot.snapshotName)
                        .font(.caption.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("\(snapshot.volumeMount) · \(snapshot.createdAt ?? "unknown date")")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if list.count > 12 {
                Text("+\(list.count - 12) more").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Locks

    private var locks: some View {
        ForensicsGroup(title: "Open File Locks", symbol: "lock.doc") {
            if appState.externalVolumes.isEmpty {
                Text("No external drives mounted.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(appState.externalVolumes) { volume in
                let entries = appState.locksByMount[volume.mountPoint] ?? []
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Image(systemName: "externaldrive")
                        Text(volume.name).font(.caption.weight(.semibold))
                        Spacer()
                        Text(entries.isEmpty ? "No locks" : "\(entries.count) open")
                            .font(.caption2)
                            .foregroundStyle(entries.isEmpty ? themeManager.color(\.synced) : themeManager.color(\.warning))
                    }
                    ForEach(entries.prefix(8)) { lock in
                        HStack(spacing: 4) {
                            Text("\(lock.processName)")
                                .font(.caption2.weight(.medium))
                            Text("pid \(lock.pid) · \(lock.fdMode)")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Spacer()
                        }
                        Text(lock.path)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    if let readiness = appState.ejectReadinessByMount[volume.mountPoint] {
                        ForEach(readiness.dirtyTravelMirrors, id: \.self) { mirror in
                            Label("Dirty travel mirror: \((mirror as NSString).lastPathComponent)", systemImage: "airplane")
                                .font(.caption2)
                                .foregroundStyle(themeManager.color(\.warning))
                        }
                    }
                }
            }
        }
    }

    // MARK: Memory

    @ViewBuilder
    private var memory: some View {
        ForensicsGroup(title: "RAM & Swap", symbol: "memorychip") {
            if let memory = appState.memoryPressure {
                MemoryBreakdownBar(memory: memory)
                KeyValueRow(key: "Used", value: "\(ByteText.format(memory.usedRamBytes)) / \(ByteText.format(memory.totalRamBytes))")
                KeyValueRow(key: "Wired", value: ByteText.format(memory.wiredBytes))
                KeyValueRow(key: "Compressed", value: ByteText.format(memory.compressedBytes))
                KeyValueRow(key: "Free", value: ByteText.format(memory.freeRamBytes))
                KeyValueRow(
                    key: "Swap",
                    value: "\(ByteText.format(memory.swapUsedBytes)) / \(ByteText.format(memory.swapTotalBytes))",
                    valueColor: memory.swapUsedBytes > 0 ? themeManager.color(\.warning) : nil
                )
                KeyValueRow(key: "Pressure", value: memory.pressureLevel.rawValue.capitalized)
            } else {
                Text("Waiting for daemon telemetry…").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    // MARK: Jobs & alerts

    private var jobsAndAlerts: some View {
        ForensicsGroup(title: "Daemon Jobs & Alerts", symbol: "waveform.path.ecg") {
            if appState.activeJobs.isEmpty {
                Text("No active jobs.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(appState.activeJobs) { job in
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(job.kind.uppercased()).font(.caption2.weight(.bold)).foregroundStyle(themeManager.accentColor)
                        Text(job.description).font(.caption).lineLimit(1)
                    }
                    if let progress = job.progress {
                        ProgressView(value: progress)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
            }
            if !appState.alerts.isEmpty {
                Divider()
            }
            ForEach(appState.alerts.prefix(10)) { alert in
                VStack(alignment: .leading, spacing: 1) {
                    Label(alert.title, systemImage: alertSymbol(alert.level))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(alertColor(alert.level))
                    Text(alert.message).font(.caption2).foregroundStyle(.secondary).lineLimit(3)
                    Text(alert.createdAt).font(.caption2).foregroundStyle(.tertiary)
                }
            }
        }
    }

    private func alertSymbol(_ level: String) -> String {
        switch level.lowercased() {
        case "error", "critical": return "xmark.octagon.fill"
        case "warning", "warn": return "exclamationmark.triangle.fill"
        default: return "info.circle.fill"
        }
    }

    private func alertColor(_ level: String) -> Color {
        switch level.lowercased() {
        case "error", "critical": return themeManager.color(\.danger)
        case "warning", "warn": return themeManager.color(\.warning)
        default: return themeManager.accentColor
        }
    }
}

// MARK: - Components

private struct ForensicsGroup<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 5) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } label: {
            Label(title, systemImage: symbol).font(.caption.weight(.semibold))
        }
    }
}

private struct KeyValueRow: View {
    let key: String
    let value: String
    var valueColor: Color?

    var body: some View {
        HStack {
            Text(key).foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .monospacedDigit()
                .foregroundStyle(valueColor ?? .primary)
        }
        .font(.caption)
    }
}

private struct MemoryBreakdownBar: View {
    @Environment(ThemeManager.self) private var themeManager
    let memory: MemoryPressureInfo

    var body: some View {
        let total = Double(max(1, memory.totalRamBytes))
        let wired = Double(memory.wiredBytes) / total
        let compressed = Double(memory.compressedBytes) / total
        let other = max(0, Double(memory.usedRamBytes) / total - wired - compressed)
        GeometryReader { proxy in
            HStack(spacing: 0) {
                Rectangle().fill(themeManager.color(\.danger)).frame(width: proxy.size.width * wired)
                Rectangle().fill(themeManager.color(\.warning)).frame(width: proxy.size.width * compressed)
                Rectangle().fill(themeManager.accentColor).frame(width: proxy.size.width * other)
                Spacer(minLength: 0)
            }
        }
        .frame(height: 8)
        .background(themeManager.color(\.other).opacity(0.25))
        .clipShape(Capsule())
        .help("Wired · Compressed · Other used")
    }
}
