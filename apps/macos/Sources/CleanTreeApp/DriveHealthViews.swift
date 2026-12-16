import CleanTreeKit
import SwiftUI

// MARK: - Display mode

/// How Drive Health draws mounted volumes.
public enum DriveDisplayMode: String, CaseIterable, Identifiable, Sendable {
    case percentRings = "% Full Rings"
    case relativeScale = "Relative Size"
    case capacityBars = "Capacity Bars"

    public var id: String { rawValue }

    public var symbol: String {
        switch self {
        case .percentRings: return "circle.inset.filled"
        case .relativeScale: return "circle.grid.2x1"
        case .capacityBars: return "chart.bar.xaxis"
        }
    }

    public var help: String {
        switch self {
        case .percentRings: return "Same-size rings showing how full each drive is"
        case .relativeScale: return "Circle area proportional to capacity, so a 4 TB drive reads 4× a 1 TB drive"
        case .capacityBars: return "Bars aligned to the largest drive, split into used and free space"
        }
    }
}

// MARK: - Pure scale math

/// Size math for comparing drives of different capacities. Pure and unit-tested.
public enum DriveScaleMetrics {
    public static func maxTotalBytes(in volumes: [VolumeInfo]) -> UInt64 {
        volumes.map(\.totalBytes).max() ?? 0
    }

    /// Square-root scaling so circle *area* is proportional to capacity.
    public static func relativeRingDiameter(
        totalBytes: UInt64,
        maxTotalBytes: UInt64,
        minDiameter: CGFloat = 60,
        maxDiameter: CGFloat = 148
    ) -> CGFloat {
        guard maxTotalBytes > 0, totalBytes > 0 else { return minDiameter }
        let ratio = min(1, Double(totalBytes) / Double(maxTotalBytes))
        return minDiameter + (maxDiameter - minDiameter) * CGFloat(ratio.squareRoot())
    }

    /// Linear width fraction against the largest drive, clamped to `[0.04, 1]` for non-zero drives.
    public static func capacityBarFraction(bytes: UInt64, maxTotalBytes: UInt64) -> CGFloat {
        guard maxTotalBytes > 0, bytes > 0 else { return 0 }
        let ratio = CGFloat(Double(bytes) / Double(maxTotalBytes))
        return min(1, max(0.04, ratio))
    }

    /// Used fraction of a drive in `[0, 1]`.
    public static func usedFraction(_ volume: VolumeInfo) -> Double {
        volume.totalBytes == 0 ? 0 : min(1, Double(volume.usedBytes) / Double(volume.totalBytes))
    }

    /// Sum of capacity and free space across drives.
    public static func pool(_ volumes: [VolumeInfo]) -> (total: UInt64, free: UInt64) {
        volumes.reduce((UInt64(0), UInt64(0))) { ($0.0 &+ $1.totalBytes, $0.1 &+ $1.freeBytes) }
    }
}

// MARK: - Showcase

/// Drive Health card shared by the Overview and the Drive Consolidator.
struct DriveHealthShowcaseView: View {
    let volumes: [VolumeInfo]
    var theme: ThemePack = BuiltInThemes.clean
    var title: String = "Drive Health"
    var onSelectVolume: ((VolumeInfo) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @AppStorage("CleanTree.drives.displayMode") private var mode: DriveDisplayMode = .percentRings

    private var palette: ThemePalette {
        WorkflowThemeDefaults.palette(for: theme, isDark: colorScheme == .dark)
    }

    private var ordered: [VolumeInfo] {
        volumes.filter(\.isInternal) + volumes.filter { !$0.isInternal }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.title3.weight(.semibold))
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Picker("Drive display", selection: $mode) {
                    ForEach(DriveDisplayMode.allCases) { mode in
                        Label(mode.rawValue, systemImage: mode.symbol)
                            .help(mode.help)
                            .tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                .help(mode.help)
            }
            content
                .animation(.snappy, value: mode)
        }
    }

    private var subtitle: String {
        let pool = DriveScaleMetrics.pool(volumes)
        let noun = volumes.count == 1 ? "drive" : "drives"
        return "\(volumes.count) \(noun) · \(ByteText.format(pool.total)) total capacity · \(ByteText.format(pool.free)) free"
    }

    @ViewBuilder
    private var content: some View {
        let maxTotal = DriveScaleMetrics.maxTotalBytes(in: volumes)
        switch mode {
        case .percentRings:
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 18) {
                    ForEach(ordered) { volume in
                        driveButton(volume) {
                            DriveRingItem(volume: volume, diameter: 86, palette: palette, showsCapacity: false)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        case .relativeScale:
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .bottom, spacing: 18) {
                    ForEach(ordered) { volume in
                        driveButton(volume) {
                            DriveRingItem(
                                volume: volume,
                                diameter: DriveScaleMetrics.relativeRingDiameter(totalBytes: volume.totalBytes, maxTotalBytes: maxTotal),
                                palette: palette,
                                showsCapacity: true
                            )
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        case .capacityBars:
            VStack(alignment: .leading, spacing: 8) {
                ForEach(ordered) { volume in
                    driveButton(volume) {
                        DriveCapacityBarRow(volume: volume, maxTotalBytes: maxTotal, palette: palette)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func driveButton<Label: View>(_ volume: VolumeInfo, @ViewBuilder label: () -> Label) -> some View {
        if let onSelectVolume {
            Button {
                onSelectVolume(volume)
            } label: {
                label().contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("\(volume.mountPoint) · click to explore")
        } else {
            label().help(volume.mountPoint)
        }
    }
}

// MARK: - Items

private func usageColor(_ usage: Double, palette: ThemePalette) -> Color {
    let hex = usage < 0.75 ? palette.synced : usage < 0.9 ? palette.warning : palette.danger
    return WorkflowColors.parseHex(hex)
}

private struct DriveFileSystemPill: View {
    let volume: VolumeInfo
    let palette: ThemePalette

    var body: some View {
        Text(label)
            .font(.system(size: 9, weight: .semibold, design: .rounded))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.18)))
            .foregroundStyle(tint)
    }

    private var label: String {
        switch volume.fsType {
        case .apfs: return "APFS"
        case .exfat: return "ExFAT"
        case .hfsPlus: return "HFS+"
        case .smb: return "SMB"
        case .other: return volume.fsRawName.uppercased()
        }
    }

    private var tint: Color {
        switch volume.fsType {
        case .apfs: return WorkflowColors.parseHex(palette.synced)
        case .exfat: return WorkflowColors.parseHex(palette.warning)
        case .hfsPlus, .smb, .other: return WorkflowColors.parseHex(palette.system)
        }
    }
}

private struct DriveRingItem: View {
    let volume: VolumeInfo
    let diameter: CGFloat
    let palette: ThemePalette
    let showsCapacity: Bool

    var body: some View {
        let usage = DriveScaleMetrics.usedFraction(volume)
        let line = max(6, min(12, diameter / 9))
        VStack(spacing: 6) {
            ZStack {
                Circle()
                    .stroke(WorkflowColors.parseHex(palette.other).opacity(0.25), lineWidth: line)
                Circle()
                    .trim(from: 0, to: usage)
                    .stroke(usageColor(usage, palette: palette), style: StrokeStyle(lineWidth: line, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                VStack(spacing: 0) {
                    if showsCapacity {
                        Text(ByteText.format(volume.totalBytes))
                            .font(diameter > 100 ? .headline.monospacedDigit() : .caption.weight(.semibold).monospacedDigit())
                            .minimumScaleFactor(0.6)
                        Text("\(Int((usage * 100).rounded()))% used")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("\(Int((usage * 100).rounded()))%")
                            .font(.headline.monospacedDigit())
                        Text("used").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .padding(line)
            }
            .frame(width: diameter, height: diameter)
            HStack(spacing: 4) {
                Image(systemName: volume.isInternal ? "internaldrive" : "externaldrive")
                Text(volume.name).lineLimit(1)
            }
            .font(.caption.weight(.medium))
            HStack(spacing: 4) {
                DriveFileSystemPill(volume: volume, palette: palette)
                Text(showsCapacity
                     ? "\(ByteText.format(volume.usedBytes)) used · \(ByteText.format(volume.freeBytes)) free"
                     : "\(ByteText.format(volume.freeBytes)) free")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if !volume.warnings.isEmpty {
                Label("\(volume.warnings.count)", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption2)
                    .foregroundStyle(WorkflowColors.parseHex(palette.warning))
                    .help(volume.warnings.joined(separator: "\n"))
            }
        }
        .frame(width: max(130, diameter + 24))
    }
}

private struct DriveCapacityBarRow: View {
    let volume: VolumeInfo
    let maxTotalBytes: UInt64
    let palette: ThemePalette

    var body: some View {
        let usage = DriveScaleMetrics.usedFraction(volume)
        let fraction = DriveScaleMetrics.capacityBarFraction(bytes: volume.totalBytes, maxTotalBytes: maxTotalBytes)
        HStack(spacing: 10) {
            HStack(spacing: 5) {
                Image(systemName: volume.isInternal ? "internaldrive" : "externaldrive")
                Text(volume.name).lineLimit(1)
                DriveFileSystemPill(volume: volume, palette: palette)
            }
            .font(.callout.weight(.medium))
            .frame(width: 190, alignment: .leading)

            GeometryReader { proxy in
                let width = proxy.size.width * fraction
                HStack(spacing: 0) {
                    Rectangle()
                        .fill(usageColor(usage, palette: palette))
                        .frame(width: width * CGFloat(usage))
                    Rectangle()
                        .fill(WorkflowColors.parseHex(palette.other).opacity(0.22))
                        .frame(width: width * CGFloat(1 - usage))
                }
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .overlay(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4)
                        .strokeBorder(.separator)
                        .frame(width: width)
                }
            }
            .frame(height: 16)

            Text("\(ByteText.format(volume.usedBytes)) of \(ByteText.format(volume.totalBytes))")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 150, alignment: .trailing)
        }
        .frame(maxWidth: .infinity)
    }
}
