import CleanTreeKit
import SwiftUI

// MARK: - Pure Testable Logic for ForkIt

enum ForkItLogic {
    /// Normalizes `https://github.com/owner/repo`, `git@github.com:owner/repo.git`, or `owner/repo`.
    static func normalizeRepoUrlPreview(_ input: String) -> String? {
        let raw = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return nil }

        if raw.hasPrefix("https://") || raw.hasPrefix("http://") {
            guard let url = URL(string: raw),
                  let host = url.host,
                  !host.isEmpty
            else { return nil }
            let parts = url.pathComponents.filter { $0 != "/" }
            guard parts.count >= 2 else { return nil }
            let owner = parts[0]
            let repo = stripGitSuffix(parts[1])
            guard !owner.isEmpty, !repo.isEmpty else { return nil }
            return "https://\(host)/\(owner)/\(repo).git"
        }

        if raw.hasPrefix("git@"), let colonIndex = raw.firstIndex(of: ":") {
            let hostPart = raw[raw.index(raw.startIndex, offsetBy: 4)..<colonIndex]
            let pathPart = raw[raw.index(after: colonIndex)...]
            let parts = pathPart.split(separator: "/").map(String.init)
            guard !hostPart.isEmpty, parts.count >= 2 else { return nil }
            let owner = parts[0]
            let repo = stripGitSuffix(parts[1])
            guard !owner.isEmpty, !repo.isEmpty else { return nil }
            return "https://\(hostPart)/\(owner)/\(repo).git"
        }

        // Shorthand: owner/repo (reject local paths starting with `/` or `~`)
        let shorthandParts = raw.split(separator: "/").map(String.init)
        if !raw.hasPrefix("/"),
           !raw.hasPrefix("~"),
           shorthandParts.count == 2,
           !raw.contains(" "),
           !raw.contains(":"),
           !shorthandParts[0].isEmpty,
           !shorthandParts[1].isEmpty
        {
            let owner = shorthandParts[0]
            let repo = stripGitSuffix(shorthandParts[1])
            guard !repo.isEmpty else { return nil }
            return "https://github.com/\(owner)/\(repo).git"
        }

        return nil
    }

    static func extractRepoName(from normalizedUrl: String) -> String? {
        guard let last = normalizedUrl.split(separator: "/").last else { return nil }
        let stripped = stripGitSuffix(String(last))
        return stripped.isEmpty ? nil : stripped
    }

    static func exfatWarnings(for volume: VolumeInfo?, createLocalSymlink: Bool) -> [String] {
        guard let volume else { return [] }
        var warnings: [String] = []
        if volume.fsType == .exfat || !volume.supportsSymlinks {
            warnings.append("\(volume.name) is formatted as \(volume.fsRawName): Git clones work best on APFS because ExFAT lacks symlinks, POSIX executable bits, and creates ._ AppleDouble sidecars.")
        }
        if volume.fsType == .exfat && createLocalSymlink {
            warnings.append("A local symlink stub on your Mac can still point to \(volume.name), but symlinks inside the repository itself (such as npm binaries) cannot be stored on ExFAT.")
        }
        for w in volume.warnings where !warnings.contains(w) {
            warnings.append(w)
        }
        return warnings
    }

    static func gitignorePreview(for profile: WorkerProfile) -> [String] {
        switch profile {
        case .softwareDeveloper:
            return [
                ".DS_Store",
                "node_modules/",
                "target/",
                ".venv/",
                ".next/",
                "DerivedData/"
            ]
        case .knowledgeWorker:
            return [
                ".DS_Store",
                "*.jpg",
                "*.jpeg",
                "*.png",
                "*.heic",
                "*.mov",
                "*.mp4",
                "media-offload/"
            ]
        case .mediaMarketing:
            return [
                ".DS_Store",
                "Adobe Premiere Auto-Save/",
                "Media Cache/",
                "Media Cache Files/",
                "Peak Files/",
                "*.pek",
                "*.cfa",
                "*.mov",
                "*.mp4"
            ]
        }
    }

    static func isFormValid(repoUrl: String, targetParentDir: String) -> Bool {
        normalizeRepoUrlPreview(repoUrl) != nil
            && !targetParentDir.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static func canExecute(
        repoUrl: String,
        targetParentDir: String,
        previewResult: ForkItResult?
    ) -> Bool {
        isFormValid(repoUrl: repoUrl, targetParentDir: targetParentDir) && previewResult != nil
    }

    static func suggestedDestinationPath(
        parentDir: String,
        customFolderName: String,
        repoUrl: String
    ) -> String {
        let trimmedParent = parentDir.trimmingCharacters(in: .whitespacesAndNewlines)
        let custom = customFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder: String
        if !custom.isEmpty {
            folder = custom
        } else if let normalized = normalizeRepoUrlPreview(repoUrl),
                  let repoName = extractRepoName(from: normalized)
        {
            folder = repoName
        } else {
            folder = "<repo>"
        }
        if trimmedParent.isEmpty {
            return folder
        }
        return URL(fileURLWithPath: trimmedParent).appendingPathComponent(folder).path
    }

    private static func stripGitSuffix(_ value: String) -> String {
        if value.hasSuffix(".git") {
            return String(value.dropLast(4))
        }
        return value
    }
}

// MARK: - ForkIt Sheet View

public struct ForkItSheetView: View {
    public let volumes: [VolumeInfo]
    public let theme: ThemePack
    public let defaultProfile: WorkerProfile
    public let onPreview: @Sendable (ForkItRequest) async -> Result<ForkItResult, Error>
    public let onExecute: @Sendable (ForkItRequest) async -> Result<ForkItResult, Error>
    public let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var repoUrl: String = ""
    @State private var selectedVolumeMount: String = ""
    @State private var targetParentDir: String = ""
    @State private var customFolderName: String = ""
    @State private var selectedProfile: WorkerProfile
    @State private var forkOnGithub: Bool = false
    @State private var createLocalSymlink: Bool = false
    @State private var localSymlinkPath: String = ""
    @State private var enableTravelMirror: Bool = false
    @State private var travelPolicy: TravelPolicy = .gitMirror

    @State private var isWorking: Bool = false
    @State private var previewResult: ForkItResult?
    @State private var executedResult: ForkItResult?
    @State private var errorMessage: String?
    @State private var handoffMessage: String?

    public init(
        volumes: [VolumeInfo] = [],
        theme: ThemePack = WorkflowThemeDefaults.orchardThemePack,
        defaultProfile: WorkerProfile = .softwareDeveloper,
        onPreview: @escaping @Sendable (ForkItRequest) async -> Result<ForkItResult, Error> = { _ in .failure(CancellationError()) },
        onExecute: @escaping @Sendable (ForkItRequest) async -> Result<ForkItResult, Error> = { _ in .failure(CancellationError()) },
        onClose: @escaping () -> Void = {}
    ) {
        self.volumes = volumes
        self.theme = theme
        self.defaultProfile = defaultProfile
        self.onPreview = onPreview
        self.onExecute = onExecute
        self.onClose = onClose
        _selectedProfile = State(initialValue: defaultProfile)

        let preferredVolume = volumes.first(where: { !$0.isInternal && $0.fsType == .apfs })
            ?? volumes.first(where: { !$0.isInternal })
            ?? volumes.first
        _selectedVolumeMount = State(initialValue: preferredVolume?.mountPoint ?? "")
        if let mount = preferredVolume?.mountPoint {
            let defaultDir = mount == "/"
                ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projects").path
                : URL(fileURLWithPath: mount).appendingPathComponent("Projects").path
            _targetParentDir = State(initialValue: defaultDir)
        } else {
            _targetParentDir = State(initialValue: FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projects").path)
        }
    }

    private var palette: ThemePalette {
        WorkflowThemeDefaults.palette(for: theme, isDark: colorScheme == .dark)
    }

    private var selectedVolume: VolumeInfo? {
        volumes.first(where: { $0.mountPoint == selectedVolumeMount })
            ?? volumes.first(where: { targetParentDir.hasPrefix($0.mountPoint) && $0.mountPoint != "/" })
            ?? volumes.first(where: { $0.mountPoint == "/" })
    }

    private var isPlayfulTheme: Bool {
        theme.id != "clean" || theme.icons.forkit.contains("fork.knife")
    }

    private var formFingerprint: String {
        [
            repoUrl,
            selectedVolumeMount,
            targetParentDir,
            customFolderName,
            selectedProfile.rawValue,
            String(forkOnGithub),
            String(createLocalSymlink),
            localSymlinkPath,
            String(enableTravelMirror),
            travelPolicy.rawValue
        ].joined(separator: "\u{1F}")
    }

    public var body: some View {
        VStack(spacing: 0) {
            playfulHeader
            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let executedResult {
                        executedSuccessCard(executedResult)
                    } else {
                        repoInputSection
                        destinationDriveSection
                        profileAndOptionsSection

                        if let previewResult {
                            previewResultCard(previewResult)
                        }
                    }

                    if let errorMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "xmark.octagon.fill")
                                .foregroundStyle(WorkflowColors.parseHex(palette.danger))
                            Text(errorMessage)
                                .font(.callout)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(WorkflowColors.parseHex(palette.danger).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }

                    if let handoffMessage {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(WorkflowColors.parseHex(palette.synced))
                            Text(handoffMessage)
                                .font(.callout)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(WorkflowColors.parseHex(palette.synced).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    }
                }
                .padding(18)
            }

            Divider()
            footerActions
        }
        .onChange(of: formFingerprint) { _, _ in
            previewResult = nil
            errorMessage = nil
        }
    }

    // MARK: - Header

    private var playfulHeader: some View {
        HStack(spacing: 14) {
            ZStack {
                Circle()
                    .fill(WorkflowColors.parseHex(palette.accent).opacity(isPlayfulTheme ? 0.16 : 0.10))
                    .frame(width: 48, height: 48)
                if isPlayfulTheme {
                    Circle()
                        .strokeBorder(WorkflowColors.parseHex(palette.accent).opacity(0.45), style: StrokeStyle(lineWidth: 1.5, dash: [4, 2]))
                        .frame(width: 40, height: 40)
                }
                Image(systemName: WorkflowThemeDefaults.sfSymbolName(from: theme.icons.forkit, fallback: "fork.knife.circle.fill"))
                    .font(.title2)
                    .foregroundStyle(WorkflowColors.parseHex(palette.accent))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(theme.copy.verbForkit)
                    .font(.title2.weight(.bold))
                Text(isPlayfulTheme
                     ? "Serve a GitHub repo straight onto any Mac or external SSD — clean, verified, and ready for your coding agents."
                     : "Clone a GitHub repository directly to an internal or external volume with filesystem safety checks.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Close", action: onClose)
                .buttonStyle(.borderless)
        }
        .padding(16)
    }

    // MARK: - Sections

    private var repoInputSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("GitHub Repository")
                .font(.headline)

            TextField("https://github.com/owner/repo, git@github.com:owner/repo, or owner/repo", text: $repoUrl)
                .textFieldStyle(.roundedBorder)

            if let normalized = ForkItLogic.normalizeRepoUrlPreview(repoUrl) {
                HStack(spacing: 6) {
                    WorkflowPill(text: "Valid URL", systemImage: "checkmark.circle.fill", color: WorkflowColors.parseHex(palette.synced))
                    Text(normalized)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            } else if !repoUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                WorkflowPill(text: "Enter owner/repo or a full GitHub URL", systemImage: "exclamationmark.triangle", color: WorkflowColors.parseHex(palette.warning))
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    private var destinationDriveSection: some View {
        let exfatWarnings = ForkItLogic.exfatWarnings(for: selectedVolume, createLocalSymlink: createLocalSymlink)

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Destination Drive & Folder")
                    .font(.headline)
                Spacer()
                if let vol = selectedVolume {
                    WorkflowPill(
                        text: vol.fsType == .apfs ? "APFS" : vol.fsRawName.uppercased(),
                        systemImage: vol.fsType == .apfs ? "checkmark.shield.fill" : "exclamationmark.triangle.fill",
                        color: vol.fsType == .apfs ? WorkflowColors.parseHex(palette.synced) : WorkflowColors.parseHex(palette.warning)
                    )
                    Text("\(WorkflowBytes.format(vol.freeBytes)) free")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if !volumes.isEmpty {
                Picker("Destination Drive", selection: $selectedVolumeMount) {
                    ForEach(volumes) { vol in
                        Text("\(vol.name) (\(vol.fsType == .apfs ? "APFS" : vol.fsRawName) • \(WorkflowBytes.format(vol.freeBytes)) free)")
                            .tag(vol.mountPoint)
                    }
                }
                .onChange(of: selectedVolumeMount) { _, newMount in
                    if newMount == "/" {
                        targetParentDir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Projects").path
                    } else if !newMount.isEmpty {
                        targetParentDir = URL(fileURLWithPath: newMount).appendingPathComponent("Projects").path
                    }
                }
            }

            HStack(spacing: 8) {
                TextField("Destination parent folder", text: $targetParentDir)
                    .textFieldStyle(.roundedBorder)
                Button("Choose Folder…") {
                    if let chosen = WorkflowWorkspace.chooseDirectory(prompt: "Select Destination Folder", initialPath: targetParentDir) {
                        targetParentDir = chosen
                    }
                }
                .buttonStyle(.bordered)
            }

            TextField("Optional custom folder name (defaults to repository name)", text: $customFolderName)
                .textFieldStyle(.roundedBorder)

            Text("Final path: \(ForkItLogic.suggestedDestinationPath(parentDir: targetParentDir, customFolderName: customFolderName, repoUrl: repoUrl))")
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)

            if !exfatWarnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(exfatWarnings, id: \.self) { warning in
                        HStack(alignment: .top, spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(WorkflowColors.parseHex(palette.warning))
                            Text(warning)
                                .font(.caption)
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(WorkflowColors.parseHex(palette.warning).opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    private var profileAndOptionsSection: some View {
        let previewRules = ForkItLogic.gitignorePreview(for: selectedProfile)
        return VStack(alignment: .leading, spacing: 10) {
            Text("Worker Profile & Options")
                .font(.headline)

            Picker("Worker Profile", selection: $selectedProfile) {
                ForEach(WorkerProfile.allCases, id: \.self) { profile in
                    Text(profile.displayName).tag(profile)
                }
            }
            .pickerStyle(.segmented)

            VStack(alignment: .leading, spacing: 4) {
                Text("Profile .gitignore starter preview:")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(previewRules.joined(separator: "  •  "))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 6))

            Toggle("Fork to my GitHub first (via gh CLI)", isOn: $forkOnGithub)
            Toggle("Create local symlink stub on Macintosh HD", isOn: $createLocalSymlink)
            if createLocalSymlink {
                TextField("Local symlink stub path (e.g. ~/Projects/repo)", text: $localSymlinkPath)
                    .textFieldStyle(.roundedBorder)
            }

            Toggle("Enable Travel Mirror for offline work", isOn: $enableTravelMirror)
            if enableTravelMirror {
                Picker("Travel Policy", selection: $travelPolicy) {
                    Text("Git Mirror (lightweight)").tag(TravelPolicy.gitMirror)
                    Text("Full Pinned Copy").tag(TravelPolicy.fullPinned)
                }
                .pickerStyle(.segmented)
            }
        }
        .padding(12)
        .background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    // MARK: - Preview & Executed Result Cards

    private func previewResultCard(_ result: ForkItResult) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Dry-Run Preview Ready", systemImage: "eye.fill")
                    .font(.headline)
                    .foregroundStyle(WorkflowColors.parseHex(palette.accent))
                Spacer()
                WorkflowPill(
                    text: result.targetFsType == .apfs ? "APFS" : result.targetFsType.rawValue.uppercased(),
                    color: result.targetFsType == .apfs ? WorkflowColors.parseHex(palette.synced) : WorkflowColors.parseHex(palette.warning)
                )
            }

            LabeledContent("Normalized URL", value: result.normalizedUrl)
                .font(.caption)
            LabeledContent("Destination Path", value: result.destinationPath)
                .font(.caption)
            LabeledContent("Target Volume", value: result.targetVolumeMount)
                .font(.caption)

            if !result.warnings.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(result.warnings, id: \.self) { warning in
                        Label(warning, systemImage: "exclamationmark.triangle")
                            .font(.caption)
                            .foregroundStyle(WorkflowColors.parseHex(palette.warning))
                    }
                }
            }
        }
        .padding(12)
        .background(WorkflowColors.parseHex(palette.accent).opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(WorkflowColors.parseHex(palette.accent).opacity(0.3), lineWidth: 1)
        )
    }

    private func executedSuccessCard(_ result: ForkItResult) -> some View {
        let prompt = AgentHandoff.buildForkItPrompt(result: result)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.title)
                    .foregroundStyle(WorkflowColors.parseHex(palette.synced))
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(result.repoName) is ready!")
                        .font(.title3.weight(.bold))
                    Text(result.destinationPath)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if let symlink = result.createdSymlink {
                Label("Local symlink stub: \(symlink)", systemImage: "link")
                    .font(.caption)
            }
            if let mirror = result.travelMirrorPath {
                Label("Travel Mirror created at: \(mirror)", systemImage: "airplane")
                    .font(.caption)
            }

            Divider()

            Text("Launch & Open")
                .font(.subheadline.weight(.semibold))

            HStack(spacing: 8) {
                ForEach(CodingAgentTarget.allCases) { target in
                    Button {
                        let outcome = AgentHandoff.handoffToAgent(
                            target,
                            repoPath: result.destinationPath,
                            prompt: target == .terminal ? "git status -sb" : prompt
                        )
                        handoffMessage = outcome.message
                    } label: {
                        Label(target.displayName, systemImage: target.systemImage)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(target == .t3Code ? WorkflowColors.parseHex(palette.accent) : WorkflowColors.parseHex(palette.dockAccent))
                    .controlSize(.small)
                }
            }

            HStack(spacing: 8) {
                WorkflowFileActionControls(path: result.destinationPath, compact: false)
                Spacer()
                Button("Clone Another") {
                    self.executedResult = nil
                    self.previewResult = nil
                    self.repoUrl = ""
                    self.customFolderName = ""
                }
                .buttonStyle(.bordered)
            }
        }
        .padding(14)
        .background(WorkflowColors.parseHex(palette.synced).opacity(0.09), in: RoundedRectangle(cornerRadius: 12))
    }

    // MARK: - Footer

    private var footerActions: some View {
        HStack {
            if isWorking {
                ProgressView().controlSize(.small)
                Text("Running ForkIt…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if executedResult == nil {
                if previewResult == nil && ForkItLogic.isFormValid(repoUrl: repoUrl, targetParentDir: targetParentDir) {
                    Text("Run Preview first")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Button("Preview (Dry-Run)") {
                    runForkIt(dryRun: true)
                }
                .buttonStyle(.bordered)
                .disabled(isWorking || !ForkItLogic.isFormValid(repoUrl: repoUrl, targetParentDir: targetParentDir))

                Button("Execute ForkIt") {
                    runForkIt(dryRun: false)
                }
                .buttonStyle(.borderedProminent)
                .tint(WorkflowColors.parseHex(palette.accent))
                .disabled(isWorking || !ForkItLogic.canExecute(repoUrl: repoUrl, targetParentDir: targetParentDir, previewResult: previewResult))
            } else {
                Button("Done", action: onClose)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(14)
    }

    private func buildRequest(dryRun: Bool) -> ForkItRequest {
        let trimmedFolder = customFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSymlink = localSymlinkPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveSymlink: String?
        if createLocalSymlink {
            if !trimmedSymlink.isEmpty {
                effectiveSymlink = trimmedSymlink
            } else if let normalized = ForkItLogic.normalizeRepoUrlPreview(repoUrl),
                      let name = ForkItLogic.extractRepoName(from: normalized)
            {
                effectiveSymlink = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Projects")
                    .appendingPathComponent(trimmedFolder.isEmpty ? name : trimmedFolder).path
            } else {
                effectiveSymlink = nil
            }
        } else {
            effectiveSymlink = nil
        }

        return ForkItRequest(
            repoUrl: repoUrl.trimmingCharacters(in: .whitespacesAndNewlines),
            targetParentDir: targetParentDir.trimmingCharacters(in: .whitespacesAndNewlines),
            folderName: trimmedFolder.isEmpty ? nil : trimmedFolder,
            forkOnGithub: forkOnGithub,
            createLocalSymlinkAt: effectiveSymlink,
            travelPolicy: enableTravelMirror ? travelPolicy : .off,
            workerProfile: selectedProfile,
            dryRun: dryRun
        )
    }

    private func runForkIt(dryRun: Bool) {
        isWorking = true
        errorMessage = nil
        let request = buildRequest(dryRun: dryRun)
        Task {
            let outcome = dryRun ? await onPreview(request) : await onExecute(request)
            isWorking = false
            switch outcome {
            case .success(let res):
                if dryRun {
                    previewResult = res
                } else {
                    executedResult = res
                }
            case .failure(let err):
                errorMessage = err.localizedDescription
            }
        }
    }
}
