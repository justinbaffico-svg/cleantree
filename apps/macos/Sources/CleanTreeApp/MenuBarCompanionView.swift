import AppKit
import CleanTreeKit
import SwiftUI

/// Compact popover: drive gauges with Safe Eject, RAM/Swap, jobs, Keep Awake, Open CleanTree.
struct MenuBarCompanionView: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            drives
            if let memory = appState.memoryPressure {
                Divider()
                MemoryGaugeRow(memory: memory)
            }
            if !appState.activeJobs.isEmpty || appState.isScanning {
                Divider()
                jobs
            }
            Divider()
            KeepAwakeSection()
            Divider()
            footer
        }
        .padding(14)
        .frame(width: 340)
        .tint(themeManager.accentColor)
        .onChange(of: colorScheme, initial: true) { _, scheme in
            themeManager.appearance = ThemeAppearance(scheme)
        }
        .task {
            await appState.refreshVolumes()
            await appState.refreshTelemetry()
        }
    }

    private var header: some View {
        HStack(spacing: 8) {
            ThemedIcon(.app)
                .font(.title2)
                .foregroundStyle(themeManager.accentColor)
            VStack(alignment: .leading, spacing: 0) {
                Text("CleanTree").font(.headline)
                Text(appState.isDaemonConnected ? "Daemon connected" : "Daemon offline")
                    .font(.caption)
                    .foregroundStyle(appState.isDaemonConnected ? themeManager.color(\.synced) : themeManager.color(\.danger))
            }
            Spacer()
            if appState.collectorItems.count > 0 {
                Label("\(appState.collectorItems.count)", systemImage: "tray.full")
                    .font(.caption)
                    .help(themeManager.copy.collectorTitle)
            }
        }
    }

    private var drives: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Drives").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            if appState.volumes.isEmpty {
                Text("No volumes reported yet.").font(.caption).foregroundStyle(.secondary)
            }
            ForEach(appState.internalVolumes + appState.externalVolumes) { volume in
                DriveGaugeRow(volume: volume)
            }
        }
    }

    private var jobs: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Background Jobs").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
            if appState.isScanning, let status = appState.scanStatus {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("\(themeManager.copy.verbScan): \(status.filesScanned) files")
                        .font(.caption)
                        .monospacedDigit()
                }
            }
            ForEach(appState.activeJobs) { job in
                HStack {
                    if let progress = job.progress {
                        ProgressView(value: progress).frame(width: 60)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                    Text(job.description).font(.caption).lineLimit(1)
                }
            }
        }
    }

    private var footer: some View {
        HStack {
            Button {
                openWindow(id: MainWindowView.windowID)
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Label("Open CleanTree", systemImage: "macwindow")
            }
            .buttonStyle(.borderedProminent)
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
                .buttonStyle(.borderless)
        }
    }
}

/// One drive: usage gauge, filesystem badge and, for externals, Safe Eject with blockers.
private struct DriveGaugeRow: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    let volume: VolumeInfo
    @State private var isEjecting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: volume.isInternal ? "internaldrive.fill" : "externaldrive.fill")
                    .foregroundStyle(volume.isInternal ? themeManager.color(\.system) : themeManager.color(\.dockAccent))
                Text(volume.name).font(.callout.weight(.medium)).lineLimit(1)
                FileSystemBadge(fsType: volume.fsType)
                Spacer()
                if !volume.isInternal {
                    Button {
                        isEjecting = true
                        Task {
                            await appState.safeEject(mountPoint: volume.mountPoint)
                            isEjecting = false
                        }
                    } label: {
                        if isEjecting {
                            ProgressView().controlSize(.small)
                        } else {
                            Label(themeManager.copy.verbEject, systemImage: "eject.fill")
                                .labelStyle(.iconOnly)
                        }
                    }
                    .buttonStyle(.borderless)
                    .help("\(themeManager.copy.verbEject): release CleanTree handles, check open files, then eject")
                    .disabled(isEjecting)
                }
            }
            Gauge(value: usage) {
                EmptyView()
            }
            .gaugeStyle(.accessoryLinearCapacity)
            .tint(usageColor)
            Text("\(ByteText.format(volume.freeBytes)) free of \(ByteText.format(volume.totalBytes))")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let readiness = appState.ejectReadinessByMount[volume.mountPoint], !readiness.safeToEject {
                EjectBlockersView(readiness: readiness)
            }
        }
    }

    private var usage: Double {
        volume.totalBytes == 0 ? 0 : min(1, Double(volume.usedBytes) / Double(volume.totalBytes))
    }

    private var usageColor: Color {
        usage < 0.75 ? themeManager.color(\.synced) : usage < 0.9 ? themeManager.color(\.warning) : themeManager.color(\.danger)
    }
}

/// Surfaces `lsof` holders and dirty travel mirrors that block an eject.
struct EjectBlockersView: View {
    @Environment(ThemeManager.self) private var themeManager
    let readiness: EjectReadiness

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Label(readiness.summary, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(themeManager.color(\.warning))
            ForEach(readiness.blockingProcesses.prefix(5)) { lock in
                Text("\(lock.processName) (\(lock.pid)) · \((lock.path as NSString).lastPathComponent)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if readiness.blockingProcesses.count > 5 {
                Text("+\(readiness.blockingProcesses.count - 5) more open files")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            ForEach(readiness.dirtyTravelMirrors, id: \.self) { mirror in
                Label((mirror as NSString).lastPathComponent, systemImage: "airplane")
                    .font(.caption2)
                    .foregroundStyle(themeManager.color(\.warning))
                    .help("Travel mirror has unsynced changes: \(mirror)")
            }
        }
        .padding(6)
        .background(RoundedRectangle(cornerRadius: 6).fill(themeManager.color(\.warning).opacity(0.1)))
    }
}

/// RAM used / swap gauge with pressure color.
struct MemoryGaugeRow: View {
    @Environment(ThemeManager.self) private var themeManager
    let memory: MemoryPressureInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Memory").font(.subheadline.weight(.semibold)).foregroundStyle(.secondary)
                Spacer()
                Text(memory.pressureLevel.rawValue.capitalized)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(pressureColor)
            }
            Gauge(value: ramUsage) { EmptyView() }
                .gaugeStyle(.accessoryLinearCapacity)
                .tint(pressureColor)
            HStack {
                Text("RAM \(ByteText.format(memory.usedRamBytes)) of \(ByteText.format(memory.totalRamBytes))")
                Spacer()
                Text("Swap \(ByteText.format(memory.swapUsedBytes))")
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .monospacedDigit()
        }
    }

    private var ramUsage: Double {
        memory.totalRamBytes == 0 ? 0 : min(1, Double(memory.usedRamBytes) / Double(memory.totalRamBytes))
    }

    private var pressureColor: Color {
        switch memory.pressureLevel {
        case .nominal: return themeManager.color(\.synced)
        case .warning: return themeManager.color(\.warning)
        case .critical: return themeManager.color(\.danger)
        }
    }
}

/// Keep Awake quick selector: manual modes plus the auto-during-jobs switch.
struct KeepAwakeSection: View {
    @Environment(PowerManager.self) private var power
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        @Bindable var power = power
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                ThemedIcon(.awake)
                    .foregroundStyle(power.isAssertionActive ? themeManager.color(\.warning) : .secondary)
                Text("Keep Awake").font(.subheadline.weight(.semibold))
                Spacer()
                Text(statusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), spacing: 4) {
                ForEach(KeepAwakeMode.allCases) { mode in
                    Button {
                        power.setManualMode(mode)
                    } label: {
                        Text(mode.shortLabel)
                            .font(.caption)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .tint(mode == power.manualMode ? themeManager.accentColor : nil)
                    .help(mode.displayName)
                }
            }
            Toggle("Auto during jobs", isOn: $power.autoAwakeDuringJobs)
                .toggleStyle(.switch)
                .controlSize(.small)
                .help("Hold a sleep assertion while scans, transfers or daemon jobs run")
        }
    }

    private var statusText: String {
        if power.isHeldForJobs && power.manualMode == .off { return "On for jobs" }
        if power.isAssertionActive { return power.remainingTimeText ?? "On" }
        return power.manualMode == .whileExternalMounted ? "Waiting for SSD" : "Off"
    }
}
