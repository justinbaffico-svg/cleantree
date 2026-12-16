import AppKit
import CleanTreeKit
import SwiftUI
import UniformTypeIdentifiers

/// Theme gallery, `.zip` import (picker or drag-and-drop), Worker Profile, Keep Awake default
/// and preferred apps per file type or category.
struct ThemeSettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Form {
            Section("Setup") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Setup & Guided Tour")
                        Text("Pick your roots, run the initial analysis and take the 5-step tour again.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Setup & Guided Tour…") {
                        openWindow(id: MainWindowView.windowID)
                        appState.presentSetupWizard()
                    }
                }
            }
            ThemeGallerySection()
            ThemeImportSection()
            Section("Worker Profile") {
                Picker("I mostly work as a", selection: Binding(
                    get: { appState.workerProfile },
                    set: { profile in Task { await appState.setWorkerProfile(profile) } }
                )) {
                    ForEach(WorkerProfile.allCases, id: \.self) { profile in
                        Label(profile.displayName, systemImage: profile.symbol).tag(profile)
                    }
                }
                .pickerStyle(.radioGroup)
                Text("Reorders Top Safe Wins and tailors Git hygiene suggestions.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            KeepAwakeSettingsSection()
            PreferredAppsSection()
        }
        .formStyle(.grouped)
    }
}

// MARK: - Gallery

private struct ThemeGallerySection: View {
    @Environment(ThemeManager.self) private var themeManager

    var body: some View {
        Section("Themes") {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 220), spacing: 12)], spacing: 12) {
                ForEach(themeManager.themes) { theme in
                    ThemeCard(theme: theme, isActive: theme.id == themeManager.activeThemeId) {
                        themeManager.selectTheme(id: theme.id)
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }
}

private struct ThemeCard: View {
    @Environment(ThemeManager.self) private var themeManager
    let theme: ThemePack
    let isActive: Bool
    let select: () -> Void

    var body: some View {
        let palette = themeManager.appearance == .dark ? theme.dark : theme.light
        Button(action: select) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    ThemedIcon(.app, theme: theme)
                        .foregroundStyle(Color(themeHex: palette.accent))
                    Text(theme.name).font(.headline)
                    Spacer()
                    if isActive {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(Color(themeHex: palette.accent))
                    } else if !theme.builtIn {
                        Text("Imported").font(.caption2).foregroundStyle(.secondary)
                    }
                }
                HStack(spacing: 3) {
                    ForEach([palette.accent, palette.code, palette.worktree, palette.regenerable, palette.video, palette.media, palette.documents, palette.dockAccent], id: \.self) { hex in
                        RoundedRectangle(cornerRadius: 3).fill(Color(themeHex: hex)).frame(height: 14)
                    }
                }
                Text("\(theme.copy.complexitySimple) · \(theme.copy.complexityExplorer) · \(theme.copy.complexityAdvanced)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("\(theme.author) · \(theme.license) · v\(theme.version)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(themeHex: palette.surfaceSecondary).opacity(0.6)))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(isActive ? Color(themeHex: palette.accent) : Color.secondary.opacity(0.2), lineWidth: isActive ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
        .help(theme.description)
    }
}

// MARK: - Import

private struct ThemeImportSection: View {
    @Environment(AppState.self) private var appState
    @Environment(ThemeManager.self) private var themeManager
    @State private var isImporting = false
    @State private var isDropTargeted = false
    @State private var isWorking = false

    var body: some View {
        Section("Import Theme") {
            VStack(spacing: 10) {
                Image(systemName: "shippingbox.and.arrow.backward")
                    .font(.system(size: 28))
                    .foregroundStyle(isDropTargeted ? themeManager.accentColor : .secondary)
                Text("Drop a theme .zip here")
                    .font(.headline)
                Text("Packs contain theme.json plus optional icons/ SVG or PNG files. See docs/THEMES.md.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    isImporting = true
                } label: {
                    if isWorking {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Import Theme (.zip)…", systemImage: "square.and.arrow.down")
                    }
                }
                .disabled(isWorking)
            }
            .frame(maxWidth: .infinity)
            .padding(18)
            .background(
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.5, dash: [6, 4]))
                    .foregroundStyle(isDropTargeted ? themeManager.accentColor : Color.secondary.opacity(0.4))
            )
            .dropDestination(for: URL.self) { urls, _ in
                guard let zip = urls.first(where: { $0.pathExtension.lowercased() == "zip" }) else { return false }
                importTheme(zip)
                return true
            } isTargeted: { isDropTargeted = $0 }
            .fileImporter(isPresented: $isImporting, allowedContentTypes: [.zip]) { result in
                if case .success(let url) = result {
                    importTheme(url)
                }
            }

            if let pack = themeManager.lastImportedTheme {
                ImportedThemePreview(theme: pack)
            }
        }
    }

    private func importTheme(_ url: URL) {
        isWorking = true
        Task {
            let scoped = url.startAccessingSecurityScopedResource()
            await appState.importTheme(from: url)
            if scoped { url.stopAccessingSecurityScopedResource() }
            isWorking = false
        }
    }
}

/// Author, license and copy preview for the most recently imported pack.
private struct ImportedThemePreview: View {
    let theme: ThemePack

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(theme.name).font(.headline)
                Text("v\(theme.version)").foregroundStyle(.secondary)
                Spacer()
                Text(theme.license).font(.caption).padding(.horizontal, 6).background(Capsule().fill(.quaternary))
            }
            Text("by \(theme.author)").font(.caption).foregroundStyle(.secondary)
            Text(theme.description).font(.caption)
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 3) {
                copyRow("View levels", "\(theme.copy.complexitySimple) / \(theme.copy.complexityExplorer) / \(theme.copy.complexityAdvanced)")
                copyRow("Scan", theme.copy.verbScan)
                copyRow("Clean bloat", theme.copy.verbCleanBloat)
                copyRow("Dedup", theme.copy.verbDedup)
                copyRow("Prune worktree", theme.copy.verbPruneWorktree)
                copyRow("Offload", theme.copy.verbOffload)
                copyRow("Wake", theme.copy.verbWake)
                copyRow("Eject", theme.copy.verbEject)
                copyRow("Travel sync", theme.copy.verbTravelSync)
                copyRow("ForkIt", theme.copy.verbForkit)
                copyRow("Collector", theme.copy.collectorTitle)
            }
            .font(.caption)
        }
        .padding(.vertical, 4)
    }

    private func copyRow(_ key: String, _ value: String) -> some View {
        GridRow {
            Text(key).foregroundStyle(.secondary)
            Text(value)
        }
    }
}

// MARK: - Keep Awake

private struct KeepAwakeSettingsSection: View {
    @Environment(PowerManager.self) private var power

    var body: some View {
        @Bindable var power = power
        Section("Keep Awake") {
            Toggle("Keep the Mac awake while scans, transfers and daemon jobs run", isOn: $power.autoAwakeDuringJobs)
            Picker("Manual Keep Awake", selection: Binding(
                get: { power.manualMode },
                set: { power.setManualMode($0) }
            )) {
                ForEach(KeepAwakeMode.allCases) { mode in
                    Text(mode.displayName).tag(mode)
                }
            }
            if let text = power.remainingTimeText {
                Text(text).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Preferred apps

private struct PreferredAppsSection: View {
    @Environment(FileOpenHelper.self) private var fileOpener

    private enum TargetKind: String, CaseIterable, Identifiable {
        case fileExtension = "File Extension"
        case category = "Category"
        var id: String { rawValue }
    }

    @State private var targetKind: TargetKind = .fileExtension
    @State private var extensionText = ""
    @State private var category: NodeCategory = .media

    var body: some View {
        Section {
            let entries = fileOpener.preferredAppsByKey.sorted { $0.key < $1.key }
            if entries.isEmpty {
                Text("No custom apps yet. CleanTree uses each file's default app.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            ForEach(entries, id: \.key) { key, appPath in
                HStack {
                    Text(FileOpenHelper.label(forKey: key))
                        .font(.body.monospaced())
                        .frame(minWidth: 140, alignment: .leading)
                    Image(nsImage: NSWorkspace.shared.icon(forFile: appPath))
                        .resizable()
                        .frame(width: 18, height: 18)
                    Text(FileOpenHelper.applicationName(URL(fileURLWithPath: appPath)))
                    Spacer()
                    Button(role: .destructive) {
                        fileOpener.removePreference(forKey: key)
                    } label: {
                        Image(systemName: "minus.circle")
                    }
                    .buttonStyle(.borderless)
                    .help("Remove")
                }
            }
            HStack {
                Picker("Match", selection: $targetKind) {
                    ForEach(TargetKind.allCases) { Text($0.rawValue).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                switch targetKind {
                case .fileExtension:
                    TextField("e.g. mp4", text: $extensionText)
                        .frame(width: 100)
                case .category:
                    Picker("Category", selection: $category) {
                        ForEach(NodeCategory.allCases, id: \.self) { Text($0.displayName).tag($0) }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
                Spacer()
                Button("Choose App…") { chooseApp() }
                    .disabled(targetKind == .fileExtension && extensionText.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        } header: {
            Text("Preferred Apps")
        } footer: {
            Text("Open buttons use these apps first: an extension match wins over a category match.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func chooseApp() {
        let panel = NSOpenPanel()
        panel.title = "Choose an Application"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let app = panel.url else { return }
        switch targetKind {
        case .fileExtension:
            fileOpener.setPreferredApp(app, forExtension: extensionText)
            extensionText = ""
        case .category:
            fileOpener.setPreferredApp(app, forCategory: category)
        }
    }
}
