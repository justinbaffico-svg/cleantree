import CleanTreeKit
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Pure logic

enum SetupWizardStep: Int, CaseIterable, Identifiable, Sendable {
    case welcome
    case roots
    case initialRun
    case tour
    case summary

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .welcome: return "Welcome"
        case .roots: return "Your Roots"
        case .initialRun: return "Initial Run"
        case .tour: return "Tour"
        case .summary: return "All Set"
        }
    }

    var symbol: String {
        switch self {
        case .welcome: return "hand.wave"
        case .roots: return "pin"
        case .initialRun: return "play.circle"
        case .tour: return "map"
        case .summary: return "checkmark.seal"
        }
    }
}

enum SetupRunPhase: Int, CaseIterable, Identifiable, Sendable {
    case folderIndex
    case gitTrees
    case duplicates

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .folderIndex: return "Full Folder Index"
        case .gitTrees: return "Git Trees & Agent Worktrees"
        case .duplicates: return "4-Class Duplicates & Bloat"
        }
    }

    var detail: String {
        switch self {
        case .folderIndex: return "Measures every folder (on-disk and logical sizes) six levels deep."
        case .gitTrees: return "Finds repos, AI agent worktrees and duplicate clones."
        case .duplicates: return "Hashes files of 4 KB and up and spots regenerable caches."
        }
    }
}

enum SetupPhaseState: Equatable, Sendable {
    case pending
    case running
    case done
    case skipped
    case failed
}

struct SetupTourCard: Identifiable, Hashable, Sendable {
    let id: Int
    let title: String
    let body: String
    let symbols: [String]
    let section: NavSection
}

/// Step transitions, default roots and timer formatting for the setup wizard. Pure and tested.
enum SetupWizardLogic {
    static let candidateFolderNames = ["Personal", "Projects", "Developer", "Desktop", "Downloads"]

    static func next(after step: SetupWizardStep) -> SetupWizardStep? {
        SetupWizardStep(rawValue: step.rawValue + 1)
    }

    static func previous(before step: SetupWizardStep) -> SetupWizardStep? {
        SetupWizardStep(rawValue: step.rawValue - 1)
    }

    /// Whether "Continue" is enabled on `step`.
    static func canAdvance(from step: SetupWizardStep, selectedRoots: [String], isRunning: Bool) -> Bool {
        switch step {
        case .roots: return !selectedRoots.isEmpty
        case .initialRun: return !isRunning
        case .welcome, .tour, .summary: return true
        }
    }

    /// Existing candidate folders under `home`, in display order.
    static func candidateRoots(home: String, fileExists: (String) -> Bool) -> [String] {
        candidateFolderNames
            .map { (home as NSString).appendingPathComponent($0) }
            .filter(fileExists)
    }

    /// Pre-checked roots: workspace folders (Personal/Projects/Developer) when present, else the
    /// other candidates (Desktop/Downloads), else the home folder. External drives stay
    /// unchecked so the first run stays quick; the user can add them.
    static func defaultCheckedRoots(candidates: [String], volumes: [VolumeInfo], home: String) -> [String] {
        let workspaceNames = Set(AppState.workspaceFolderNames)
        let workspaces = candidates.filter { workspaceNames.contains(($0 as NSString).lastPathComponent) }
        if !workspaces.isEmpty { return workspaces }
        if !candidates.isEmpty { return candidates }
        return [home]
    }

    /// External volumes worth offering as roots (mounted under `/Volumes`).
    static func driveCandidates(_ volumes: [VolumeInfo]) -> [VolumeInfo] {
        volumes.filter { !$0.isInternal && $0.mountPoint.hasPrefix("/Volumes/") }
    }

    /// "MM:SS.d" elapsed time, e.g. `00:12.4`.
    static func formatElapsed(_ seconds: TimeInterval) -> String {
        let clamped = max(0, seconds.isFinite ? seconds : 0)
        let tenths = Int((clamped * 10).rounded(.down))
        let minutes = tenths / 600
        let secs = (tenths / 10) % 60
        return String(format: "%02d:%02d.%d", minutes, secs, tenths % 10)
    }

    static func clampTourIndex(_ index: Int) -> Int {
        min(max(0, index), tourCards.count - 1)
    }

    static let tourCards: [SetupTourCard] = [
        SetupTourCard(
            id: 0,
            title: "Drive Health & Relative Scale",
            body: "See how full every drive is, then switch Drive Health between % Full Rings, Relative Size (circle area follows capacity, so a 4 TB drive reads four times a 1 TB drive) and Capacity Bars. Click any drive to explore it.",
            symbols: ["circle.inset.filled", "circle.grid.2x1", "chart.bar.xaxis"],
            section: .overview
        ),
        SetupTourCard(
            id: 1,
            title: "Visual Folder & Subfolder Explorer",
            body: "Every folder shows its contained size as a bar, and each subfolder expands into its own bars. Pin folders to the sidebar Roots for one-click access; folders past the scan depth are scanned on demand when you open them.",
            symbols: ["chart.bar.doc.horizontal", "pin.fill", "chart.pie"],
            section: .explorer
        ),
        SetupTourCard(
            id: 2,
            title: "Git Command Center & Agent Worktrees",
            body: "Repos are grouped into families with their AI agent worktrees (T3, Claude, Codex, Cursor). Each worktree gets a verdict: safe to prune, push first, or has uncommitted work. ForkIt clones a repo onto another drive.",
            symbols: ["arrow.triangle.branch", "cpu", "fork.knife.circle"],
            section: .gitCommand
        ),
        SetupTourCard(
            id: 3,
            title: "4-Class Duplicates & APFS Clones",
            body: "Findings are split into worktree siblings, regenerable caches, true duplicates and near-duplicate folders. On APFS, duplicates can become copy-on-write clones: the files stay, the extra space comes back.",
            symbols: ["doc.on.doc", "leaf.fill", "square.on.square.dashed"],
            section: .duplicates
        ),
        SetupTourCard(
            id: 4,
            title: "Collector, Dry-Run Gate & Undo",
            body: "Nothing changes until you stage items in the Collector and review a dry run. Deletions go to the Trash, and every transaction can be undone from the Transaction Journal.",
            symbols: ["tray.full", "checkmark.shield", "arrow.uturn.backward.circle"],
            section: .journal
        ),
    ]
}

// MARK: - Wizard view

struct SetupWizardView: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @Environment(PowerManager.self) private var power

    @State private var step: SetupWizardStep = .welcome
    @State private var candidates: [String] = []
    @State private var customRoots: [String] = []
    @State private var selectedRoots: [String] = []
    @State private var isImporting = false
    @State private var phaseStates: [SetupRunPhase: SetupPhaseState] = [:]
    @State private var phaseStartedAt: [SetupRunPhase: Date] = [:]
    @State private var phaseDurations: [SetupRunPhase: TimeInterval] = [:]
    @State private var runStartedAt: Date?
    @State private var runTask: Task<Void, Never>?
    @State private var tourIndex = 0

    private var isRunning: Bool { runTask != nil }

    var body: some View {
        VStack(spacing: 0) {
            stepHeader
            Divider()
            ScrollView {
                Group {
                    switch step {
                    case .welcome: welcomeStep
                    case .roots: rootsStep
                    case .initialRun: initialRunStep
                    case .tour: tourStep
                    case .summary: summaryStep
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Divider()
            footer
        }
        .frame(minWidth: 680, minHeight: 540)
        .onAppear(perform: loadCandidates)
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                for path in urls.map(\.path) where !customRoots.contains(path) && !candidates.contains(path) {
                    customRoots.append(path)
                    selectedRoots.append(path)
                }
            }
        }
        .onDisappear {
            runTask?.cancel()
        }
    }

    // MARK: Chrome

    private var stepHeader: some View {
        HStack(spacing: 14) {
            ForEach(SetupWizardStep.allCases) { item in
                HStack(spacing: 6) {
                    Image(systemName: item.rawValue < step.rawValue ? "checkmark.circle.fill" : item.symbol)
                        .foregroundStyle(item == step ? themeManager.accentColor : item.rawValue < step.rawValue ? themeManager.color(\.synced) : .secondary)
                    Text(item.title)
                        .font(.callout.weight(item == step ? .semibold : .regular))
                        .foregroundStyle(item == step ? .primary : .secondary)
                }
                if item != SetupWizardStep.allCases.last {
                    Rectangle().fill(.separator).frame(width: 18, height: 1)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
    }

    private var footer: some View {
        HStack {
            if step == .welcome || step == .roots {
                Button("Skip Setup") { finish() }
                    .help("Close the wizard. You can reopen it from Settings or the Help menu.")
            }
            Spacer()
            if let previous = SetupWizardLogic.previous(before: step), step != .summary {
                Button("Back") { step = previous }
                    .disabled(isRunning)
            }
            switch step {
            case .initialRun:
                if isRunning {
                    Button("Cancel Run", role: .cancel) { cancelRun() }
                } else if allPhasesFinished {
                    Button("Continue") { step = .tour }
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button("Skip for Now") { step = .tour }
                    Button {
                        startRun()
                    } label: {
                        Label("Run Initial Analysis", systemImage: "play.fill")
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(selectedRoots.isEmpty)
                }
            case .summary:
                Button {
                    finish()
                } label: {
                    Label("Open CleanTree", systemImage: "arrow.right.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            default:
                Button("Continue") {
                    if step == .roots { applyRoots() }
                    if let next = SetupWizardLogic.next(after: step) { step = next }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!SetupWizardLogic.canAdvance(from: step, selectedRoots: selectedRoots, isRunning: isRunning))
            }
        }
        .padding(16)
    }

    // MARK: Step 1: Welcome

    private var welcomeStep: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(spacing: 14) {
                ThemedIcon(.app)
                    .font(.system(size: 40))
                    .foregroundStyle(themeManager.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Welcome to CleanTree").font(.largeTitle.weight(.bold))
                    Text("A few choices now make every scan faster and every suggestion more relevant.")
                        .foregroundStyle(.secondary)
                }
            }

            GroupBox("How do you mostly work?") {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(WorkerProfile.allCases, id: \.self) { profile in
                        profileRow(profile)
                    }
                }
                .padding(6)
            }

            GroupBox("Theme") {
                HStack(spacing: 10) {
                    ForEach(themeManager.themes) { theme in
                        Button {
                            themeManager.selectTheme(id: theme.id)
                        } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(Color(themeHex: theme.light.accent))
                                    .frame(width: 12, height: 12)
                                Text(theme.name)
                                if theme.id == themeManager.activeThemeId {
                                    Image(systemName: "checkmark")
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 8)
                                    .strokeBorder(theme.id == themeManager.activeThemeId ? themeManager.accentColor : Color.secondary.opacity(0.3))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                    Spacer()
                }
                .padding(6)
            }
        }
    }

    private func profileRow(_ profile: WorkerProfile) -> some View {
        let isSelected = appState.workerProfile == profile
        return Button {
            Task { await appState.setWorkerProfile(profile) }
        } label: {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(isSelected ? themeManager.accentColor : .secondary)
                Image(systemName: profile.symbol)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 2) {
                    Text(profile.displayName).font(.headline)
                    Text(profileExplanation(profile))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func profileExplanation(_ profile: WorkerProfile) -> String {
        switch profile {
        case .softwareDeveloper:
            return "Merged worktrees, node_modules, Rust target/ and Xcode DerivedData rank first; .gitignore suggestions cover build output and agent caches."
        case .knowledgeWorker:
            return "Duplicate documents, large archives and installers rank first; .gitignore suggestions stay light."
        case .mediaMarketing:
            return "Premiere and render caches plus media to offload rank first; .gitignore suggestions cover render and proxy folders."
        }
    }

    // MARK: Step 2: Roots

    private var rootsStep: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Select & Pin Your Roots").font(.title2.weight(.semibold))
                Text("CleanTree indexes your workspace folders instead of the whole home folder, which skips gigabytes of ~/Library caches and app data you can't safely clean by hand. Checked folders are pinned to the sidebar.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            GroupBox("Folders") {
                VStack(alignment: .leading, spacing: 6) {
                    if candidates.isEmpty && customRoots.isEmpty {
                        rootToggle(NSHomeDirectory(), subtitle: "Home folder")
                    }
                    ForEach(candidates + customRoots, id: \.self) { path in
                        rootToggle(path, subtitle: AppState.workspaceFolderNames.contains((path as NSString).lastPathComponent) ? "Workspace" : nil)
                    }
                    Button {
                        isImporting = true
                    } label: {
                        Label("Add Custom Folder…", systemImage: "plus")
                    }
                    .buttonStyle(.borderless)
                    .padding(.top, 4)
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            let drives = SetupWizardLogic.driveCandidates(appState.volumes)
            GroupBox("Connected Drives") {
                VStack(alignment: .leading, spacing: 6) {
                    if drives.isEmpty {
                        Text("No external drives connected. You can add one later from the sidebar.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    ForEach(drives) { volume in
                        Toggle(isOn: binding(for: volume.mountPoint)) {
                            HStack(spacing: 6) {
                                Image(systemName: "externaldrive")
                                Text(volume.name)
                                FileSystemBadge(fsType: volume.fsType)
                                Text("\(ByteText.format(volume.totalBytes)) · \(ByteText.format(volume.freeBytes)) free")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            @Bindable var power = power
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "bolt.fill").foregroundStyle(themeManager.color(\.warning))
                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Keep the Mac awake during long scans", isOn: $power.autoAwakeDuringJobs)
                    Text("The first full index of large drives can take several minutes. Keep Awake holds a power assertion only while CleanTree jobs run.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func rootToggle(_ path: String, subtitle: String?) -> some View {
        Toggle(isOn: binding(for: path)) {
            HStack(spacing: 6) {
                Image(systemName: "folder.fill").foregroundStyle(themeManager.accentColor)
                Text((path as NSString).abbreviatingWithTildeInPath)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(themeManager.accentColor.opacity(0.15)))
                }
            }
        }
    }

    private func binding(for path: String) -> Binding<Bool> {
        Binding(
            get: { selectedRoots.contains(path) },
            set: { isOn in
                if isOn {
                    if !selectedRoots.contains(path) { selectedRoots.append(path) }
                } else {
                    selectedRoots.removeAll { $0 == path }
                }
            }
        )
    }

    // MARK: Step 3: Initial run

    private var initialRunStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Initial Full Run").font(.title2.weight(.semibold))
                Text("Indexes \(DuplicatesBloatLogic.scopeLabel(selectedRoots)), then finds Git trees and duplicates.")
                    .foregroundStyle(.secondary)
            }

            TimelineView(.periodic(from: .now, by: 0.2)) { context in
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(SetupWizardLogic.formatElapsed(totalElapsed(at: context.date)))
                            .font(.system(size: 34, weight: .semibold, design: .rounded))
                            .monospacedDigit()
                        Text("elapsed").foregroundStyle(.secondary)
                        Spacer()
                        if let status = appState.scanStatus, phaseStates[.folderIndex] == .running {
                            VStack(alignment: .trailing, spacing: 2) {
                                Text("\(status.filesScanned) files · \(ByteText.format(status.bytesScanned))")
                                    .monospacedDigit()
                                Text("\(status.dirsScanned) folders")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if phaseStates[.folderIndex] == .running, let current = appState.scanStatus?.currentPath {
                        Text(current)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    ForEach(SetupRunPhase.allCases) { phase in
                        phaseRow(phase, now: context.date)
                    }
                }
            }
            .padding(16)
            .background(RoundedRectangle(cornerRadius: 12).fill(themeManager.color(\.surfaceSecondary).opacity(0.5)))

            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "info.circle.fill").foregroundStyle(themeManager.accentColor)
                Text("After this initial full run, CleanTree keeps a background SQLite hash cache and FSEvents monitor running so subsequent refreshes only re-scan changed folders in milliseconds.")
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func phaseRow(_ phase: SetupRunPhase, now: Date) -> some View {
        let state = phaseStates[phase] ?? .pending
        return HStack(spacing: 10) {
            Group {
                switch state {
                case .pending: Image(systemName: "circle").foregroundStyle(.secondary)
                case .running: ProgressView().controlSize(.small)
                case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(themeManager.color(\.synced))
                case .skipped: Image(systemName: "forward.circle").foregroundStyle(.secondary)
                case .failed: Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(themeManager.color(\.danger))
                }
            }
            .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(phase.title).font(.callout.weight(.medium))
                Text(phase.detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let elapsed = phaseElapsed(phase, now: now) {
                Text(SetupWizardLogic.formatElapsed(elapsed))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var allPhasesFinished: Bool {
        SetupRunPhase.allCases.allSatisfy { [.done, .skipped, .failed].contains(phaseStates[$0] ?? .pending) }
    }

    private func totalElapsed(at now: Date) -> TimeInterval {
        guard let runStartedAt else { return phaseDurations.values.reduce(0, +) }
        return now.timeIntervalSince(runStartedAt)
    }

    private func phaseElapsed(_ phase: SetupRunPhase, now: Date) -> TimeInterval? {
        if let duration = phaseDurations[phase] { return duration }
        if let start = phaseStartedAt[phase] { return now.timeIntervalSince(start) }
        return nil
    }

    // MARK: Step 4: Tour

    private var tourStep: some View {
        let card = SetupWizardLogic.tourCards[SetupWizardLogic.clampTourIndex(tourIndex)]
        return VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Quick Tour").font(.title2.weight(.semibold))
                Spacer()
                Text("\(tourIndex + 1) of \(SetupWizardLogic.tourCards.count)")
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 18) {
                    ForEach(card.symbols, id: \.self) { symbol in
                        Image(systemName: symbol)
                            .font(.system(size: 34))
                            .foregroundStyle(themeManager.accentColor)
                            .frame(width: 64, height: 64)
                            .background(Circle().fill(themeManager.accentColor.opacity(0.12)))
                    }
                }
                .frame(maxWidth: .infinity)
                Text(card.title).font(.title3.weight(.semibold))
                Text(card.body)
                    .fixedSize(horizontal: false, vertical: true)
                Button {
                    appState.selectedSection = card.section
                } label: {
                    Label("Preview in App", systemImage: "eye")
                }
                .help("Switches the main window behind this sheet to \(card.section.title)")
            }
            .padding(20)
            .background(RoundedRectangle(cornerRadius: 14).fill(themeManager.color(\.surfaceSecondary).opacity(0.5)))
            .id(card.id)
            .transition(.opacity)

            HStack {
                Button {
                    tourIndex = SetupWizardLogic.clampTourIndex(tourIndex - 1)
                } label: {
                    Label("Previous", systemImage: "chevron.left")
                }
                .disabled(tourIndex == 0)
                Spacer()
                HStack(spacing: 6) {
                    ForEach(SetupWizardLogic.tourCards) { item in
                        Button {
                            tourIndex = item.id
                        } label: {
                            Circle()
                                .fill(item.id == tourIndex ? themeManager.accentColor : Color.secondary.opacity(0.35))
                                .frame(width: 8, height: 8)
                        }
                        .buttonStyle(.plain)
                        .help(item.title)
                    }
                }
                Spacer()
                Button {
                    tourIndex = SetupWizardLogic.clampTourIndex(tourIndex + 1)
                } label: {
                    Label("Next", systemImage: "chevron.right")
                        .labelStyle(.titleAndIcon)
                }
                .disabled(tourIndex == SetupWizardLogic.tourCards.count - 1)
            }
        }
        .animation(.snappy, value: tourIndex)
    }

    // MARK: Step 5: Summary

    private var summaryStep: some View {
        let summary = appState.activeScanSummary
        let families = appState.gitReport?.families ?? []
        let worktrees = families.reduce(0) { $0 + $1.worktrees.filter { !$0.isMain }.count }
        let dupes = appState.dupesReport
        let reclaimable = (dupes?.totalReclaimableBloatBytes ?? 0) &+ (dupes?.totalReclaimableDuplicateBytes ?? 0)
        return VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 36))
                    .foregroundStyle(themeManager.color(\.synced))
                VStack(alignment: .leading, spacing: 2) {
                    Text("You're all set").font(.title.weight(.bold))
                    Text("Here's what CleanTree found.").foregroundStyle(.secondary)
                }
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 190), spacing: 12)], spacing: 12) {
                summaryTile("Indexed", value: summary.map { ByteText.format($0.totalPhysicalBytes) } ?? "Not yet",
                            detail: summary.map { "\($0.totalFiles) files · \($0.totalDirs) folders" } ?? "Run a scan any time", symbol: "folder")
                summaryTile("Git", value: "\(families.count) repos",
                            detail: "\(worktrees) worktrees", symbol: "arrow.triangle.branch")
                summaryTile("Reclaimable", value: ByteText.format(reclaimable),
                            detail: "bloat and duplicates", symbol: "leaf")
                summaryTile("Pinned Roots", value: "\(appState.pinnedRoots.count)",
                            detail: DuplicatesBloatLogic.scopeLabel(appState.pinnedRoots), symbol: "pin")
            }
            if let cache = appState.cacheStatus, cache.lastScanId != nil {
                Label("Cached: \(cache.watchedRoots.count) watched roots · \(cache.hashCacheEntries) hashed files. Next refresh only re-scans what changed.",
                      systemImage: "externaldrive.badge.checkmark")
                    .font(.callout)
                    .foregroundStyle(themeManager.color(\.synced))
            } else {
                Label("Results stay cached between launches so CleanTree opens instantly.", systemImage: "clock.arrow.circlepath")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func summaryTile(_ title: String, value: String, detail: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: symbol).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(themeManager.color(\.surfaceSecondary).opacity(0.5)))
    }

    // MARK: Actions

    private func loadCandidates() {
        guard candidates.isEmpty else { return }
        let home = NSHomeDirectory()
        candidates = SetupWizardLogic.candidateRoots(home: home, fileExists: AppState.directoryExists)
        let pinned = appState.pinnedRoots.filter { !candidates.contains($0) }
        customRoots = pinned
        selectedRoots = SetupWizardLogic.defaultCheckedRoots(candidates: candidates, volumes: appState.volumes, home: home)
        for path in pinned where !selectedRoots.contains(path) { selectedRoots.append(path) }
    }

    private func applyRoots() {
        guard !selectedRoots.isEmpty else { return }
        appState.selectedScanRoots = selectedRoots
        for root in selectedRoots { appState.pinRoot(root) }
    }

    private func startRun() {
        applyRoots()
        phaseStates = [:]
        phaseStartedAt = [:]
        phaseDurations = [:]
        runStartedAt = Date()
        runTask = Task { @MainActor in
            await runPhase(.folderIndex) {
                let before = appState.activeScanSummary?.scanId
                await appState.runScan(incremental: false, maxDepth: 6, analyze: false)
                return appState.activeScanSummary != nil && appState.activeScanSummary?.scanId != before
            }
            await runPhase(.gitTrees) {
                await appState.refreshGit()
                return appState.gitReport != nil
            }
            await runPhase(.duplicates) {
                await appState.refreshDuplicates()
                return appState.dupesReport != nil
            }
            await appState.refreshCacheStatus()
            // The header timer now shows the sum of the phase durations.
            runStartedAt = nil
            runTask = nil
        }
    }

    private func runPhase(_ phase: SetupRunPhase, _ work: @MainActor () async -> Bool) async {
        guard !Task.isCancelled else {
            phaseStates[phase] = .skipped
            return
        }
        phaseStates[phase] = .running
        let start = Date()
        phaseStartedAt[phase] = start
        let succeeded = await work()
        phaseDurations[phase] = Date().timeIntervalSince(start)
        phaseStates[phase] = Task.isCancelled ? .skipped : (succeeded ? .done : .failed)
    }

    private func cancelRun() {
        runTask?.cancel()
        runStartedAt = nil
        for phase in SetupRunPhase.allCases where (phaseStates[phase] ?? .pending) == .pending {
            phaseStates[phase] = .skipped
        }
    }

    private func finish() {
        runTask?.cancel()
        appState.completeSetup()
    }
}
