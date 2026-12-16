import CleanTreeKit
import SwiftUI

// MARK: - Pure Testable Logic for Parked Projects

enum ParkedProjectFilter: String, CaseIterable, Identifiable, Sendable {
    case all = "All"
    case online = "Online"
    case offline = "Offline"
    case hibernated = "Hibernated"
    case needsSync = "Needs Sync"

    var id: String { rawValue }
}

struct TravelSyncPresentation: Sendable, Hashable {
    let label: String
    let icon: String
    let tone: WorkflowTone
    let canReconcile: Bool
    let needsCarefulResolution: Bool
}

enum ParkedProjectsLogic {
    static func onlineStatusText(for project: ParkedProject) -> String {
        project.isOnline ? "Online" : "Parked — Plug in \(project.volumeName)"
    }

    static func travelPolicyLabel(_ policy: TravelPolicy) -> String {
        switch policy {
        case .off: return "Off"
        case .gitMirror: return "Git Mirror"
        case .fullPinned: return "Full Pinned"
        }
    }

    static func travelSyncPresentation(_ state: TravelSyncState) -> TravelSyncPresentation {
        switch state {
        case .synced:
            return TravelSyncPresentation(
                label: "Synced ✓",
                icon: "checkmark.circle.fill",
                tone: .synced,
                canReconcile: false,
                needsCarefulResolution: false
            )
        case .localAhead(let commits):
            let unit = commits == 1 ? "commit" : "commits"
            return TravelSyncPresentation(
                label: "Local Ahead (\(commits) \(unit)) — Reconcile to SSD",
                icon: "arrow.up.circle.fill",
                tone: .warning,
                canReconcile: true,
                needsCarefulResolution: false
            )
        case .externalAhead(let commits):
            let unit = commits == 1 ? "commit" : "commits"
            return TravelSyncPresentation(
                label: "External Ahead (\(commits) \(unit))",
                icon: "arrow.down.circle.fill",
                tone: .dock,
                canReconcile: true,
                needsCarefulResolution: false
            )
        case .diverged(let local, let external):
            return TravelSyncPresentation(
                label: "Diverged (+\(local) local / +\(external) SSD) — Resolve Carefully",
                icon: "exclamationmark.triangle.fill",
                tone: .danger,
                canReconcile: false,
                needsCarefulResolution: true
            )
        case .dirtyExternal:
            return TravelSyncPresentation(
                label: "Dirty on SSD",
                icon: "pencil.circle.fill",
                tone: .warning,
                canReconcile: false,
                needsCarefulResolution: true
            )
        case .unsynced:
            return TravelSyncPresentation(
                label: "Not Yet Synced",
                icon: "arrow.triangle.2.circlepath",
                tone: .muted,
                canReconcile: false,
                needsCarefulResolution: false
            )
        case .externalOffline:
            return TravelSyncPresentation(
                label: "SSD Offline",
                icon: "externaldrive.badge.xmark",
                tone: .muted,
                canReconcile: false,
                needsCarefulResolution: false
            )
        }
    }

    static func statusBanner(for project: ParkedProject, actionName: String) -> String {
        let pres = travelSyncPresentation(project.travelSyncState)
        if project.travelSyncState == .synced {
            return "\(actionName) complete: \(project.name) is Synced ✓."
        }
        return "\(actionName) status for \(project.name): \(pres.label)"
    }

    static func needsSync(_ project: ParkedProject) -> Bool {
        guard project.travelPolicy != .off else { return false }
        switch project.travelSyncState {
        case .synced: return false
        case .localAhead, .externalAhead, .diverged, .dirtyExternal, .unsynced, .externalOffline:
            return true
        }
    }

    static func filtered(_ projects: [ParkedProject], filter: ParkedProjectFilter, query: String) -> [ParkedProject] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return projects.filter { p in
            let matchesQuery = q.isEmpty
                || p.name.lowercased().contains(q)
                || p.volumeName.lowercased().contains(q)
                || p.externalPath.lowercased().contains(q)
                || (p.localStubPath?.lowercased().contains(q) ?? false)
            guard matchesQuery else { return false }
            switch filter {
            case .all: return true
            case .online: return p.isOnline
            case .offline: return !p.isOnline
            case .hibernated: return p.isHibernated
            case .needsSync: return needsSync(p)
            }
        }
    }
}

// MARK: - Parked Projects View

public struct ParkedProjectsView: View {
    public let projects: [ParkedProject]
    public let theme: ThemePack
    public let isLoading: Bool
    public let onTravelSync: @Sendable (TravelSyncRequest) async -> Result<ParkedProject, Error>
    public let onTravelReconcile: @Sendable (TravelSyncRequest) async -> Result<ParkedProject, Error>
    public let onRehydrate: @Sendable (RehydrateRequest) async -> Result<RehydrateResult, Error>
    public let onRefresh: @Sendable () async -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var filter: ParkedProjectFilter = .all
    @State private var searchQuery: String = ""
    @State private var activeRehydrateTarget: ParkedProject?
    @State private var busyProjectIds: Set<String> = []
    @State private var statusBanner: String?

    public init(
        projects: [ParkedProject],
        theme: ThemePack = WorkflowThemeDefaults.orchardThemePack,
        isLoading: Bool = false,
        onTravelSync: @escaping @Sendable (TravelSyncRequest) async -> Result<ParkedProject, Error> = { _ in .failure(CancellationError()) },
        onTravelReconcile: @escaping @Sendable (TravelSyncRequest) async -> Result<ParkedProject, Error> = { _ in .failure(CancellationError()) },
        onRehydrate: @escaping @Sendable (RehydrateRequest) async -> Result<RehydrateResult, Error> = { _ in .failure(CancellationError()) },
        onRefresh: @escaping @Sendable () async -> Void = {}
    ) {
        self.projects = projects
        self.theme = theme
        self.isLoading = isLoading
        self.onTravelSync = onTravelSync
        self.onTravelReconcile = onTravelReconcile
        self.onRehydrate = onRehydrate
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

            let visible = ParkedProjectsLogic.filtered(projects, filter: filter, query: searchQuery)
            if isLoading && projects.isEmpty {
                ProgressView("Loading parked & travel-mirrored projects…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if visible.isEmpty {
                ContentUnavailableView(
                    "No Parked Projects",
                    systemImage: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.travel, fallback: "sailboat.fill"),
                    description: Text("Projects offloaded to external SSDs, hibernated, or configured with a Travel Mirror appear here.")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 12) {
                        ForEach(visible) { project in
                            projectCard(project)
                        }
                    }
                    .padding(16)
                }
            }
        }
        .sheet(item: $activeRehydrateTarget) { project in
            RehydratePreviewSheet(
                project: project,
                theme: theme,
                onRehydrate: onRehydrate,
                onClose: { activeRehydrateTarget = nil }
            )
            .frame(minWidth: 560, minHeight: 420)
        }
    }

    private var headerBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.travel, fallback: "sailboat.fill"))
                    .font(.title2)
                    .foregroundStyle(WorkflowColors.parseHex(palette.dockAccent))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Parked Projects & Travel Mirrors")
                        .font(.title3.weight(.semibold))
                    Text("Track external SSD projects, wake hibernated workspaces, and reconcile offline travel commits.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                TextField("Search project or SSD…", text: $searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                Button {
                    Task { await onRefresh() }
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .disabled(isLoading)
            }

            Picker("Filter", selection: $filter) {
                ForEach(ParkedProjectFilter.allCases) { f in
                    Text(f.rawValue).tag(f)
                }
            }
            .pickerStyle(.segmented)
        }
        .padding(14)
    }

    private func projectCard(_ project: ParkedProject) -> some View {
        let syncInfo = ParkedProjectsLogic.travelSyncPresentation(project.travelSyncState)
        let syncColor = WorkflowColors.color(for: syncInfo.tone, palette: palette)
        let isBusy = busyProjectIds.contains(project.id)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                WorkflowPill(
                    text: ParkedProjectsLogic.onlineStatusText(for: project),
                    systemImage: project.isOnline ? "externaldrive.fill.badge.checkmark" : "externaldrive.badge.xmark",
                    color: project.isOnline ? WorkflowColors.parseHex(palette.synced) : WorkflowColors.parseHex(palette.warning)
                )

                Text(project.name)
                    .font(.headline)

                if project.isHibernated {
                    WorkflowPill(
                        text: "Hibernated",
                        systemImage: "moon.zzz.fill",
                        color: WorkflowColors.parseHex(palette.regenerable)
                    )
                }

                Spacer()

                if project.isOnline {
                    WorkflowFileActionControls(path: project.externalPath)
                } else if let stub = project.localStubPath {
                    WorkflowFileActionControls(path: stub)
                }
            }

            // Paths
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("SSD Path:")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(project.externalPath)
                        .font(.caption2.monospaced())
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let stub = project.localStubPath, !stub.isEmpty {
                    HStack(spacing: 6) {
                        Text("Symlink Stub:")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text(stub)
                            .font(.caption2.monospaced())
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button {
                            WorkflowWorkspace.revealInFinder(stub)
                        } label: {
                            Image(systemName: "folder")
                        }
                        .buttonStyle(.borderless)
                        .help("Reveal symlink stub in Finder")
                    }
                }
            }

            // Hibernate section
            if project.isHibernated {
                HStack(spacing: 10) {
                    Image(systemName: "zzz")
                        .foregroundStyle(WorkflowColors.parseHex(palette.regenerable))
                    VStack(alignment: .leading, spacing: 2) {
                        if let manifest = project.hibernateManifest {
                            Text("Stripped \(manifest.strippedDirs.count) cache folder(s) — saved \(WorkflowBytes.format(manifest.strippedBytes))")
                                .font(.caption.weight(.medium))
                            Text("Rebuild recipe: \(manifest.rebuildCommands.joined(separator: " && "))")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            Text("Workspace is hibernated; regenerable build caches were stripped.")
                                .font(.caption)
                        }
                    }
                    Spacer()
                    Button {
                        activeRehydrateTarget = project
                    } label: {
                        Label("\(theme.copy.verbWake) / Rehydrate", systemImage: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.awake, fallback: "sun.max.fill"))
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(WorkflowColors.parseHex(palette.accent))
                    .controlSize(.small)
                    .disabled(!project.isOnline)
                }
                .padding(10)
                .background(WorkflowColors.parseHex(palette.regenerable).opacity(0.11), in: RoundedRectangle(cornerRadius: 8))
            }

            // Travel Mirror Section
            HStack(spacing: 8) {
                Image(systemName: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.travel, fallback: "airplane"))
                    .foregroundStyle(WorkflowColors.parseHex(palette.dockAccent))

                Text("Travel Mirror:")
                    .font(.caption.weight(.semibold))

                Menu {
                    ForEach(TravelPolicy.allCases, id: \.self) { policy in
                        Button(ParkedProjectsLogic.travelPolicyLabel(policy)) {
                            runTravelSync(project: project, policy: policy)
                        }
                    }
                } label: {
                    Text(ParkedProjectsLogic.travelPolicyLabel(project.travelPolicy))
                        .font(.caption.weight(.medium))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                WorkflowPill(text: syncInfo.label, systemImage: syncInfo.icon, color: syncColor)

                Spacer()

                if isBusy {
                    ProgressView().controlSize(.small)
                } else {
                    Button {
                        runTravelSync(project: project, policy: project.travelPolicy == .off ? .gitMirror : project.travelPolicy)
                    } label: {
                        Label(theme.copy.verbTravelSync, systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(!project.isOnline)

                    Button("Reconcile") {
                        runTravelReconcile(project: project)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(syncInfo.needsCarefulResolution ? WorkflowColors.parseHex(palette.warning) : WorkflowColors.parseHex(palette.dockAccent))
                    .controlSize(.small)
                    .disabled(!project.isOnline || project.travelPolicy == .off)
                }
            }
            .padding(10)
            .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))

            if syncInfo.needsCarefulResolution {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(WorkflowColors.parseHex(palette.danger))
                    Text("Diverged or dirty state detected — inspect both copies or hand off to a coding agent before reconciling.")
                        .font(.caption)
                    Spacer()
                    if let mirrorPath = project.travelMirrorPath {
                        Button("Hand Off to T3 Code") {
                            let outcome = AgentHandoff.handoffToAgent(
                                .t3Code,
                                repoPath: mirrorPath,
                                prompt: "Help me reconcile the diverged travel mirror at \(mirrorPath) with the external SSD copy at \(project.externalPath) without losing any commits."
                            )
                            statusBanner = outcome.message
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
        .padding(14)
        .background(.background, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Color.secondary.opacity(0.2)))
    }

    private func runTravelSync(project: ParkedProject, policy: TravelPolicy) {
        busyProjectIds.insert(project.id)
        Task {
            let result = await onTravelSync(TravelSyncRequest(projectId: project.id, policy: policy))
            busyProjectIds.remove(project.id)
            switch result {
            case .success(let updated):
                statusBanner = ParkedProjectsLogic.statusBanner(for: updated, actionName: "Travel sync")
            case .failure(let error):
                statusBanner = "Travel sync failed: \(error.localizedDescription)"
            }
        }
    }

    private func runTravelReconcile(project: ParkedProject) {
        busyProjectIds.insert(project.id)
        Task {
            let result = await onTravelReconcile(TravelSyncRequest(projectId: project.id, policy: project.travelPolicy))
            busyProjectIds.remove(project.id)
            switch result {
            case .success(let updated):
                statusBanner = ParkedProjectsLogic.statusBanner(for: updated, actionName: "Travel reconcile")
            case .failure(let error):
                statusBanner = "Travel reconcile failed: \(error.localizedDescription)"
            }
        }
    }
}

// MARK: - Rehydrate Preview Sheet (Allowlisted Command Inspection)

struct RehydratePreviewSheet: View {
    let project: ParkedProject
    let theme: ThemePack
    let onRehydrate: @Sendable (RehydrateRequest) async -> Result<RehydrateResult, Error>
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var isLoadingPreview: Bool = false
    @State private var isExecuting: Bool = false
    @State private var previewResult: RehydrateResult?
    @State private var executedResult: RehydrateResult?
    @State private var errorMessage: String?

    private var palette: ThemePalette {
        WorkflowThemeDefaults.palette(for: theme, isDark: colorScheme == .dark)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(theme.copy.verbWake) / Rehydrate \(project.name)")
                        .font(.title3.weight(.bold))
                    Text("Review allowlisted rebuild commands before running them inside \(project.externalPath).")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close", action: onClose).buttonStyle(.borderless)
            }
            .padding(16)
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if isLoadingPreview {
                        ProgressView("Inspecting allowlisted rebuild commands…")
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(24)
                    } else {
                        let commands = executedResult?.commands
                            ?? previewResult?.commands
                            ?? project.hibernateManifest?.rebuildCommands
                            ?? []

                        Text("Allowlisted Rebuild Commands")
                            .font(.headline)

                        if commands.isEmpty {
                            Text("No rebuild commands recorded in the hibernate receipt.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        } else {
                            VStack(alignment: .leading, spacing: 6) {
                                ForEach(commands, id: \.self) { cmd in
                                    HStack(spacing: 8) {
                                        Image(systemName: "terminal")
                                            .foregroundStyle(WorkflowColors.parseHex(palette.accent))
                                        Text(cmd)
                                            .font(.callout.monospaced())
                                        Spacer()
                                    }
                                    .padding(8)
                                    .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                                }
                            }
                        }

                        if let output = executedResult?.output, !output.isEmpty {
                            Text("Execution Output")
                                .font(.headline)
                            Text(output)
                                .font(.caption.monospaced())
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                        }
                    }

                    if let errorMessage {
                        Label(errorMessage, systemImage: "xmark.octagon.fill")
                            .font(.callout)
                            .foregroundStyle(WorkflowColors.parseHex(palette.danger))
                    }
                }
                .padding(16)
            }

            Divider()
            HStack {
                if isExecuting {
                    ProgressView().controlSize(.small)
                    Text("Running allowlisted rebuild commands…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Close", action: onClose).buttonStyle(.bordered)
                if executedResult == nil {
                    Button("Run Rebuild Commands") {
                        runRehydrate(execute: true)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(WorkflowColors.parseHex(palette.accent))
                    .disabled(isLoadingPreview || isExecuting)
                }
            }
            .padding(14)
        }
        .task {
            runRehydrate(execute: false)
        }
    }

    private func runRehydrate(execute: Bool) {
        if execute {
            isExecuting = true
        } else {
            isLoadingPreview = true
        }
        errorMessage = nil
        let req = RehydrateRequest(projectPath: project.externalPath, executeCommands: execute)
        Task {
            let res = await onRehydrate(req)
            isLoadingPreview = false
            isExecuting = false
            switch res {
            case .success(let value):
                if execute {
                    executedResult = value
                } else {
                    previewResult = value
                }
            case .failure(let err):
                errorMessage = err.localizedDescription
            }
        }
    }
}
