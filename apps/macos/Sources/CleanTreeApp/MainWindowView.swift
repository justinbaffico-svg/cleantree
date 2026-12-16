import AppKit
import CleanTreeKit
import SwiftUI
import UniformTypeIdentifiers

struct MainWindowView: View {
    static let windowID = "main"

    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        @Bindable var appState = appState
        NavigationSplitView {
            SidebarView()
                .navigationSplitViewColumnWidth(min: 200, ideal: 230, max: 300)
        } detail: {
            DetailRouter()
                .frame(minWidth: 560, minHeight: 420)
        }
        .toolbar { MainToolbar() }
        .inspector(isPresented: $appState.isCollectorPresented) {
            CollectorDrawerHost()
                .inspectorColumnWidth(min: 280, ideal: 340, max: 460)
        }
        .sheet(isPresented: $appState.isForkItPresented) {
            ForkItSheetHost()
        }
        .sheet(isPresented: $appState.isDryRunPresented) {
            DryRunSheetHost()
        }
        .sheet(isPresented: $appState.isSetupWizardPresented) {
            SetupWizardView()
        }
        .onChange(of: appState.didFinishInitialLoad, initial: true) { _, loaded in
            // First launch only: offer setup once cached results had a chance to load.
            if loaded { appState.autoPromptSetupIfNeeded() }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            StatusBarView()
        }
        .tint(themeManager.accentColor)
        .onChange(of: colorScheme, initial: true) { _, scheme in
            themeManager.appearance = ThemeAppearance(scheme)
        }
    }
}

// MARK: - Sidebar

private struct SidebarView: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        let selection = Binding<NavSection?>(
            get: { appState.selectedSection },
            set: { if let section = $0 { appState.selectedSection = section } }
        )
        List(selection: selection) {
            Section("CleanTree") {
                ForEach(appState.visibleSections.filter { $0 != .settings }) { section in
                    NavigationLink(value: section) {
                        SidebarLabel(section: section)
                    }
                }
            }
            PinnedRootsSection()
            if !appState.volumes.isEmpty {
                Section("Drives") {
                    ForEach(appState.volumes) { volume in
                        SidebarDriveRow(volume: volume)
                    }
                }
            }
            Section {
                NavigationLink(value: NavSection.settings) {
                    SidebarLabel(section: .settings)
                }
            }
        }
        .listStyle(.sidebar)
    }
}

private struct SidebarLabel: View {
    @Environment(ThemeManager.self) private var themeManager
    let section: NavSection

    var body: some View {
        Label {
            Text(title)
        } icon: {
            if let slot {
                ThemedIcon(slot)
            } else {
                Image(systemName: section.symbol)
            }
        }
    }

    private var slot: ThemeIconSlot? {
        switch section {
        case .gitCommand: return .gitTree
        case .duplicates: return .rake
        case .consolidator: return .dock
        case .parked: return .travel
        case .explorer: return .scan
        default: return nil
        }
    }

    private var title: String {
        // Orchard-style themes rename a few sections through their copy.
        switch section {
        case .duplicates where themeManager.activeTheme.id != BuiltInThemes.clean.id:
            return themeManager.copy.verbDedup
        default:
            return section.title
        }
    }
}

/// Pinned folders ("Roots"): one click focuses the folder in the Explorer, scanning it if needed.
private struct PinnedRootsSection: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @Environment(FileOpenHelper.self) private var fileOpener
    @State private var isImporting = false

    var body: some View {
        Section("Roots") {
            ForEach(appState.pinnedRoots, id: \.self) { root in
                Button {
                    Task { await appState.focusAndScanRoot(root) }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: AppState.directoryExists(root) ? "pin.fill" : "pin.slash")
                            .foregroundStyle(themeManager.accentColor)
                            .frame(width: 16)
                        Text((root as NSString).lastPathComponent.isEmpty ? root : (root as NSString).lastPathComponent)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if let bytes = scannedBytes(root) {
                            Text(ByteText.format(bytes))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help((root as NSString).abbreviatingWithTildeInPath)
                .contextMenu {
                    Button("Focus in Explorer") { Task { await appState.focusAndScanRoot(root) } }
                    Button("Scan Again") { Task { await appState.rescanRoot(root) } }
                    Button("Find Duplicates Here") {
                        appState.selectedSection = .duplicates
                        Task { await appState.refreshDuplicates(roots: [root]) }
                    }
                    Button("Discover Git Here") {
                        appState.selectedSection = .gitCommand
                        Task { await appState.refreshGit(roots: [root]) }
                    }
                    Divider()
                    Button("Reveal in Finder") { fileOpener.revealInFinder(root) }
                    Button("Unpin") { appState.unpinRoot(root) }
                }
            }
            Button {
                isImporting = true
            } label: {
                Label("Pin Folder…", systemImage: "plus")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .help("Pin a folder for 1-click access")
        }
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                for url in urls { appState.pinRoot(url.path) }
            }
        }
    }

    private func scannedBytes(_ path: String) -> UInt64? {
        appState.activeScanSummary?.roots.lazy.compactMap { $0.find(path: path) }.first?.physicalBytes
    }
}

private struct SidebarDriveRow: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @Environment(FileOpenHelper.self) private var fileOpener
    let volume: VolumeInfo

    var body: some View {
        Button {
            Task { await appState.focusAndScanRoot(volume.mountPoint) }
        } label: {
            rowContent.contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(volume.mountPoint) · click to explore")
        .contextMenu {
            Button("Explore Drive") { Task { await appState.focusAndScanRoot(volume.mountPoint) } }
            Button("Open in Drive Consolidator") { appState.selectedSection = .consolidator }
            if !volume.isInternal {
                Button(appState.isRootPinned(volume.mountPoint) ? "Unpin Drive" : "Pin Drive") {
                    if appState.isRootPinned(volume.mountPoint) {
                        appState.unpinRoot(volume.mountPoint)
                    } else {
                        appState.pinRoot(volume.mountPoint)
                    }
                }
            }
            Divider()
            Button("Reveal in Finder") { fileOpener.revealInFinder(volume.mountPoint) }
        }
    }

    private var rowContent: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: volume.isInternal ? "internaldrive" : "externaldrive")
                Text(volume.name).lineLimit(1)
                Spacer(minLength: 4)
                FileSystemBadge(fsType: volume.fsType)
            }
            ProgressView(value: usage)
                .progressViewStyle(.linear)
                .tint(usageColor)
            Text("\(ByteText.format(volume.freeBytes)) free of \(ByteText.format(volume.totalBytes))")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }

    private var usage: Double {
        volume.totalBytes == 0 ? 0 : min(1, Double(volume.usedBytes) / Double(volume.totalBytes))
    }

    private var usageColor: Color {
        usage < 0.75 ? themeManager.color(\.synced) : usage < 0.9 ? themeManager.color(\.warning) : themeManager.color(\.danger)
    }
}

/// APFS / ExFAT / HFS+ / SMB pill.
struct FileSystemBadge: View {
    @Environment(ThemeManager.self) private var themeManager
    let fsType: FileSystemType

    var body: some View {
        Text(label)
            .font(.system(size: 9, weight: .semibold, design: .rounded))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(Capsule().fill(tint.opacity(0.18)))
            .foregroundStyle(tint)
    }

    private var label: String {
        switch fsType {
        case .apfs: return "APFS"
        case .exfat: return "ExFAT"
        case .hfsPlus: return "HFS+"
        case .smb: return "SMB"
        case .other: return "OTHER"
        }
    }

    private var tint: Color {
        switch fsType {
        case .apfs: return themeManager.color(\.synced)
        case .exfat: return themeManager.color(\.warning)
        case .hfsPlus, .smb, .other: return themeManager.color(\.system)
        }
    }
}

// MARK: - Detail routing

private struct DetailRouter: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        HStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if appState.showsForensicsPanel && appState.selectedSection != .settings {
                Divider()
                ForensicsPanelView()
                    .frame(width: 320)
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.snappy, value: appState.complexityLevel)
        .navigationTitle(appState.selectedSection.title)
    }

    @ViewBuilder
    private var content: some View {
        switch appState.selectedSection {
        case .overview:
            OverviewSimpleView()
        case .explorer:
            ExplorerView()
        case .gitCommand:
            GitCommandCenterHost()
        case .duplicates:
            DuplicatesHost()
        case .consolidator:
            ConsolidatorHost()
        case .parked:
            ParkedProjectsHost()
        case .journal:
            TransactionJournalHost()
        case .settings:
            ThemeSettingsView()
        }
    }
}

// MARK: - Toolbar

private struct MainToolbar: ToolbarContent {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager

    var body: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            Picker("View Level", selection: Binding(
                get: { appState.complexityLevel },
                set: { appState.setComplexity($0) }
            )) {
                ForEach(ComplexityLevel.allCases) { level in
                    Text(themeManager.complexityLabel(for: level)).tag(level)
                }
            }
            .pickerStyle(.segmented)
            .fixedSize()
            .help("Choose how much detail CleanTree shows")
        }

        ToolbarItemGroup(placement: .primaryAction) {
            WorkerProfilePill()
            ThemePill()
            ScanRootsPicker()

            CacheStatusPill()

            Menu {
                Button {
                    Task { await appState.runScan(incremental: true) }
                } label: {
                    Label("Smart Refresh (Incremental)", systemImage: "bolt.horizontal.circle")
                }
                Button {
                    Task { await appState.runFullScan() }
                } label: {
                    Label("Full Rescan", systemImage: "arrow.clockwise.circle")
                }
                Divider()
                Button("Setup & Guided Tour…") { appState.presentSetupWizard() }
            } label: {
                Label {
                    Text(themeManager.copy.verbScan)
                } icon: {
                    if appState.isScanning {
                        ProgressView().controlSize(.small)
                    } else {
                        ThemedIcon(.scan)
                    }
                }
                .labelStyle(.titleAndIcon)
            } primaryAction: {
                Task { await appState.runScan() }
            }
            .menuIndicator(.visible)
            .fixedSize()
            .disabled(appState.isScanning)
            .help("\(themeManager.copy.verbScan) the selected roots (⌘R). Smart Refresh re-scans only changed folders; the menu offers a Full Rescan.")

            Button {
                appState.isForkItPresented = true
            } label: {
                Label {
                    Text(themeManager.copy.verbForkit)
                } icon: {
                    ThemedIcon(.forkit)
                }
            }
            .help(themeManager.copy.verbForkit)

            Button {
                appState.isCollectorPresented.toggle()
            } label: {
                CollectorBadgeLabel(count: appState.collectorItems.count)
            }
            .help(themeManager.copy.collectorTitle)
        }
    }
}

private struct CollectorBadgeLabel: View {
    @Environment(ThemeManager.self) private var themeManager
    let count: Int

    var body: some View {
        HStack(spacing: 4) {
            ThemedIcon(.collector)
            if count > 0 {
                Text("\(count)")
                    .font(.caption2.weight(.bold))
                    .monospacedDigit()
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(themeManager.accentColor))
                    .foregroundStyle(.white)
            }
        }
    }
}

/// Shows when the daemon can refresh incrementally from its cached, FSEvents-watched scan.
private struct CacheStatusPill: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        if let cache = appState.cacheStatus, cache.supportsIncrementalRefresh {
            let dirty = cache.dirtyPaths.count
            let clean = cache.cleanWatchedRoots.count
            Label(dirty == 0 ? "Cached" : "\(dirty) changed", systemImage: dirty == 0 ? "bolt.horizontal.circle.fill" : "arrow.triangle.2.circlepath")
                .font(.caption.weight(.medium))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Capsule().fill((dirty == 0 ? themeManager.color(\.synced) : themeManager.color(\.warning)).opacity(0.15)))
                .foregroundStyle(dirty == 0 ? themeManager.color(\.synced) : themeManager.color(\.warning))
                .help("\(clean) of \(cache.watchedRoots.count) watched roots unchanged since the last scan · \(cache.hashCacheEntries) cached file hashes. Smart Refresh re-scans only changed folders.")
        }
    }
}

/// Compact worker profile pill.
struct WorkerProfilePill: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        Menu {
            ForEach(WorkerProfile.allCases, id: \.self) { profile in
                Button {
                    Task { await appState.setWorkerProfile(profile) }
                } label: {
                    if profile == appState.workerProfile {
                        Label(profile.displayName, systemImage: "checkmark")
                    } else {
                        Label(profile.displayName, systemImage: profile.symbol)
                    }
                }
            }
        } label: {
            Label(appState.workerProfile.displayName, systemImage: appState.workerProfile.symbol)
                .labelStyle(.titleAndIcon)
        }
        .menuIndicator(.visible)
        .fixedSize()
        .help("Worker Profile: reorders Safe Wins and Git hygiene suggestions")
    }
}

/// Compact theme switcher pill: built-ins plus imported packs.
struct ThemePill: View {
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        Menu {
            Section("Built-in") {
                ForEach(themeManager.builtInThemes) { theme in
                    themeButton(theme)
                }
            }
            if !themeManager.customThemes.isEmpty {
                Section("Imported") {
                    ForEach(themeManager.customThemes) { theme in
                        themeButton(theme)
                    }
                }
            }
        } label: {
            Label {
                Text(themeManager.activeTheme.name)
            } icon: {
                Circle()
                    .fill(themeManager.accentColor)
                    .frame(width: 10, height: 10)
            }
            .labelStyle(.titleAndIcon)
        }
        .menuIndicator(.visible)
        .fixedSize()
        .help("Theme")
    }

    private func themeButton(_ theme: ThemePack) -> some View {
        Button {
            themeManager.selectTheme(id: theme.id)
        } label: {
            if theme.id == themeManager.activeThemeId {
                Label(theme.name, systemImage: "checkmark")
            } else {
                Text(theme.name)
            }
        }
    }
}

/// Picks scan roots: home, mounted volumes, or any folder.
private struct ScanRootsPicker: View {
    @Environment(AppState.self) private var appState
    @State private var isImporting = false

    var body: some View {
        Menu {
            Section("Scan Roots") {
                ForEach(appState.pinnedRoots, id: \.self) { root in
                    rootToggle(root, title: (root as NSString).abbreviatingWithTildeInPath)
                }
                rootToggle(NSHomeDirectory(), title: "Home Folder")
                ForEach(appState.volumes) { volume in
                    rootToggle(volume.mountPoint, title: volume.name)
                }
                ForEach(customRoots, id: \.self) { root in
                    rootToggle(root, title: (root as NSString).abbreviatingWithTildeInPath)
                }
            }
            Divider()
            Button("Choose Folder…") { isImporting = true }
            Button("Reset to Workspace Folders") { appState.selectedScanRoots = AppState.defaultScanRoots() }
        } label: {
            Label(summary, systemImage: "folder.badge.gearshape")
                .labelStyle(.titleAndIcon)
        }
        .menuIndicator(.visible)
        .fixedSize()
        .help(appState.selectedScanRoots.joined(separator: "\n"))
        .fileImporter(isPresented: $isImporting, allowedContentTypes: [.folder], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result {
                let added = urls.map(\.path).filter { !appState.selectedScanRoots.contains($0) }
                appState.selectedScanRoots.append(contentsOf: added)
            }
        }
    }

    private var customRoots: [String] {
        let known = Set([NSHomeDirectory()] + appState.volumes.map(\.mountPoint) + appState.pinnedRoots)
        return appState.selectedScanRoots.filter { !known.contains($0) }
    }

    private var summary: String {
        let roots = appState.selectedScanRoots
        guard let first = roots.first else { return "No Roots" }
        let name = first == NSHomeDirectory() ? "Home" : (first as NSString).lastPathComponent
        return roots.count == 1 ? name : "\(name) +\(roots.count - 1)"
    }

    private func rootToggle(_ path: String, title: String) -> some View {
        Toggle(title, isOn: Binding(
            get: { appState.selectedScanRoots.contains(path) },
            set: { isOn in
                if isOn {
                    if !appState.selectedScanRoots.contains(path) { appState.selectedScanRoots.append(path) }
                } else {
                    appState.selectedScanRoots.removeAll { $0 == path }
                }
            }
        ))
    }
}

extension WorkerProfile {
    var symbol: String {
        switch self {
        case .softwareDeveloper: return "chevron.left.forwardslash.chevron.right"
        case .knowledgeWorker: return "doc.text"
        case .mediaMarketing: return "film"
        }
    }
}

// MARK: - Status bar

private struct StatusBarView: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(appState.isDaemonConnected ? themeManager.color(\.synced) : themeManager.color(\.danger))
                .frame(width: 8, height: 8)
                .help(appState.isDaemonConnected ? "Connected to cleantreed \(appState.daemonInfo?.version ?? "")" : "cleantreed is not reachable")

            if appState.isScanning, let status = appState.scanStatus {
                ProgressView().controlSize(.mini)
                Text("\(status.filesScanned) files · \(ByteText.format(status.bytesScanned))")
                    .monospacedDigit()
                if let current = status.currentPath {
                    Text(current).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
                }
            } else if appState.isAnalyzing {
                ProgressView().controlSize(.mini)
                Text("Finding duplicates and worktrees…")
            } else if let message = appState.statusMessage {
                Text(message).lineLimit(1)
            }

            Spacer()

            if let error = appState.lastError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(themeManager.color(\.danger))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Button {
                    appState.lastError = nil
                } label: {
                    Image(systemName: "xmark.circle.fill")
                }
                .buttonStyle(.plain)
                .help("Dismiss")
            }

            if appState.power.isAssertionActive {
                Label(appState.power.remainingTimeText ?? themeManager.copy.verbWake, systemImage: "bolt.fill")
                    .foregroundStyle(themeManager.color(\.warning))
            }
        }
        .font(.caption)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
        .background(.bar)
    }
}

// MARK: - Phase 2 Wired Hosts

private struct GitCommandCenterHost: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        GitCommandCenterView(
            report: appState.gitReport,
            volumes: appState.volumes,
            theme: themeManager.activeTheme,
            activeProfile: appState.workerProfile,
            hygieneRecommendations: appState.hygieneByRepo,
            isLoading: appState.isRefreshingGit,
            onRefresh: { includeGithub in
                await appState.refreshGit(roots: appState.gitScopeRoots, includeGithub: includeGithub)
            },
            onStage: { item in
                _ = appState.stageToCollector(item)
            },
            onAnalyzeHygiene: { repoPath, profile in
                await appState.analyzeGitHygiene(repoPath: repoPath, profile: profile)
            },
            onApplyGitignore: { req in
                await appState.applyProfileGitignore(req)
            },
            onForkItPreview: { req in
                await appState.forkitPreview(req)
            },
            onForkItExecute: { req in
                await appState.forkitClone(req)
            },
            onSelectProfile: { profile in
                Task { await appState.setWorkerProfile(profile) }
            },
            scopeRoots: appState.gitScopeRoots,
            scanRoots: appState.selectedScanRoots,
            pinnedRoots: appState.pinnedRoots,
            onDiscoverScope: { roots in
                await appState.refreshGit(roots: roots)
            }
        )
    }
}

private struct DuplicatesHost: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        DuplicatesBloatView(
            report: appState.dupesReport,
            volumes: appState.volumes,
            videoProjects: appState.activeScanSummary?.videoProjects ?? [],
            theme: themeManager.activeTheme,
            isLoading: appState.isAnalyzing,
            onStage: { item in
                _ = appState.stageToCollector(item)
            },
            onRefresh: {
                await appState.refreshDuplicates(roots: appState.dupesScopeRoots.isEmpty ? nil : appState.dupesScopeRoots)
            },
            scopedRoots: appState.dupesScopeRoots,
            pinnedRoots: appState.pinnedRoots,
            onAnalyzeRoots: { roots in
                await appState.refreshDuplicates(roots: roots)
            }
        )
    }
}

private struct ConsolidatorHost: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        DriveConsolidatorView(
            volumes: appState.volumes,
            duplicateReport: appState.dupesReport,
            scanRoots: appState.activeScanSummary?.roots ?? [],
            videoProjects: appState.activeScanSummary?.videoProjects ?? [],
            theme: themeManager.activeTheme,
            onStage: { item in
                _ = appState.stageToCollector(item)
            },
            onSetVolumeRole: { req in
                await appState.setVolumeRole(req)
            },
            onBuildSwapPlan: { req in
                await appState.buildFormatSwapPlan(req)
            },
            onRefresh: {
                await appState.refreshVolumes()
                await appState.refreshDuplicates()
            },
            onSelectVolume: { volume in
                Task { await appState.focusAndScanRoot(volume.mountPoint) }
            }
        )
    }
}

private struct ParkedProjectsHost: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        ParkedProjectsView(
            projects: appState.parkedProjects,
            theme: themeManager.activeTheme,
            isLoading: appState.isRefreshingParked,
            onTravelSync: { req in
                await appState.travelSync(req)
            },
            onTravelReconcile: { req in
                await appState.travelReconcile(req)
            },
            onRehydrate: { req in
                await appState.rehydrate(req)
            },
            onRefresh: {
                await appState.refreshParked()
            }
        )
    }
}

private struct TransactionJournalHost: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        TransactionJournalView(
            records: appState.transactions,
            theme: themeManager.activeTheme,
            isLoading: appState.isRefreshingTransactions,
            onUndo: { txnId in
                await appState.undoTransactionResult(txnId)
            },
            onRefresh: {
                await appState.refreshTransactions()
            }
        )
    }
}

private struct CollectorDrawerHost: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        CollectorDrawerView(
            items: appState.collectorItems,
            theme: themeManager.activeTheme,
            isRunningDryRun: appState.isRunningDryRun || appState.isExecutingPlan,
            onRemoveItem: { id in
                appState.removeCollectorItem(id: id)
            },
            onClearAll: {
                appState.clearCollector()
            },
            onRunDryRun: {
                await appState.runDryRun()
            }
        )
    }
}

private struct ForkItSheetHost: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ForkItSheetView(
            volumes: appState.volumes,
            theme: themeManager.activeTheme,
            defaultProfile: appState.workerProfile,
            onPreview: { req in
                await appState.forkitPreview(req)
            },
            onExecute: { req in
                await appState.forkitClone(req)
            },
            onClose: {
                appState.isForkItPresented = false
                dismiss()
            }
        )
        .frame(minWidth: 580, minHeight: 520)
    }
}

private struct DryRunSheetHost: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let plan = appState.pendingPlan {
            DryRunConfirmSheet(
                plan: plan,
                items: appState.pendingPlanItems,
                theme: themeManager.activeTheme,
                isExecuting: appState.isExecutingPlan,
                onExecute: { req in
                    await appState.executeDryRunRequest(req)
                },
                onCancel: {
                    appState.dismissDryRunPlan()
                    dismiss()
                }
            )
            .frame(minWidth: 620, minHeight: 480)
        } else {
            VStack(spacing: 12) {
                Text("No Dry-Run Plan").font(.headline)
                Button("Close") {
                    appState.dismissDryRunPlan()
                    dismiss()
                }
            }
            .padding(24)
        }
    }
}
