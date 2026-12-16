import Foundation
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Coding Agent Target

public enum CodingAgentTarget: String, Sendable, Codable, Hashable, CaseIterable, Identifiable {
    case terminal
    case t3Code = "t3_code"
    case claudeCode = "claude_code"
    case codex

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .terminal: return "Terminal"
        case .t3Code: return "T3 Code"
        case .claudeCode: return "Claude Code"
        case .codex: return "Codex"
        }
    }

    public var subtitle: String {
        switch self {
        case .terminal: return "Open macOS Terminal at this folder"
        case .t3Code: return "Copy prompt & launch T3 Code"
        case .claudeCode: return "Copy prompt & launch Claude Code"
        case .codex: return "Copy prompt & launch Codex"
        }
    }

    public var systemImage: String {
        switch self {
        case .terminal: return "terminal"
        case .t3Code: return "sparkles.rectangle.stack"
        case .claudeCode: return "bubble.left.and.text.bubble.right"
        case .codex: return "chevron.left.forwardslash.chevron.right"
        }
    }

    public var candidateBundleIdentifiers: [String] {
        switch self {
        case .terminal:
            return ["com.apple.Terminal"]
        case .t3Code:
            return ["com.t3tools.t3code", "gg.t3.code", "com.t3.code"]
        case .claudeCode:
            return ["com.anthropic.claudefordesktop", "com.anthropic.claude"]
        case .codex:
            return ["com.openai.codex", "com.openai.chat"]
        }
    }

    public var candidateAppNames: [String] {
        switch self {
        case .terminal:
            return ["Terminal.app"]
        case .t3Code:
            return ["T3 Code.app", "T3Code.app"]
        case .claudeCode:
            return ["Claude.app", "Claude Code.app"]
        case .codex:
            return ["Codex.app"]
        }
    }

    public var cliExecutableName: String? {
        switch self {
        case .terminal: return nil
        case .t3Code: return "t3"
        case .claudeCode: return "claude"
        case .codex: return "codex"
        }
    }
}

// MARK: - Handoff Outcome

public struct HandoffOutcome: Sendable, Codable, Hashable {
    public let target: CodingAgentTarget
    public let launched: Bool
    public let copiedToPasteboard: Bool
    public let launchedTargetName: String?
    public let commandOrPrompt: String
    public let message: String

    public init(
        target: CodingAgentTarget,
        launched: Bool,
        copiedToPasteboard: Bool,
        launchedTargetName: String? = nil,
        commandOrPrompt: String,
        message: String
    ) {
        self.target = target
        self.launched = launched
        self.copiedToPasteboard = copiedToPasteboard
        self.launchedTargetName = launchedTargetName
        self.commandOrPrompt = commandOrPrompt
        self.message = message
    }
}

// MARK: - Agent Handoff Engine

public enum AgentHandoff {
    /// Safely single-quotes a POSIX shell argument.
    public static func shellQuoted(_ value: String) -> String {
        if value.isEmpty {
            return "''"
        }
        let escaped = value.replacingOccurrences(of: "'", with: "'\\''")
        return "'\(escaped)'"
    }

    /// Escapes backslashes and double quotes for an AppleScript string literal.
    public static func appleScriptEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    /// Builds a clean shell command that changes into `repoPath` and optionally runs `command`.
    public static func buildTerminalCommand(repoPath: String, command: String) -> String {
        let trimmedPath = repoPath.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCommand = command.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPath.isEmpty {
            return trimmedCommand
        }
        if trimmedCommand.isEmpty {
            return "cd \(shellQuoted(trimmedPath))"
        }
        if trimmedCommand.hasPrefix("cd ") {
            return trimmedCommand
        }
        return "cd \(shellQuoted(trimmedPath)) && \(trimmedCommand)"
    }

    /// Builds a guided natural-language prompt for a coding agent targeting `repoPath`.
    public static func buildAgentPrompt(
        target: CodingAgentTarget,
        repoPath: String,
        prompt: String
    ) -> String {
        let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPath = repoPath.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedPrompt.isEmpty {
            return "Inspect the repository at \(trimmedPath), check git status and branch sync against main and origin, and help me safely clean up or push any pending work."
        }
        if trimmedPath.isEmpty || trimmedPrompt.contains(trimmedPath) {
            return trimmedPrompt
        }
        return """
        Repository path: \(trimmedPath)
        Target assistant: \(target.displayName)

        \(trimmedPrompt)
        """
    }

    /// Builds a CLI command for launching the agent in a terminal session when its GUI app is absent.
    public static func buildCliLaunchCommand(
        target: CodingAgentTarget,
        repoPath: String,
        prompt: String
    ) -> String {
        switch target {
        case .terminal:
            return buildTerminalCommand(repoPath: repoPath, command: prompt)
        case .claudeCode:
            return buildTerminalCommand(repoPath: repoPath, command: "claude")
        case .codex:
            return buildTerminalCommand(repoPath: repoPath, command: "codex")
        case .t3Code:
            return buildTerminalCommand(repoPath: repoPath, command: "git status -sb")
        }
    }

    /// Builds a beginner-friendly catch-up/push/prune handoff prompt for a specific worktree.
    public static func buildCatchUpPrompt(repoName: String, worktree: WorktreeInfo) -> String {
        let base = worktree.handoffCommands.agentPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !base.isEmpty {
            return base
        }
        let branchLabel = worktree.branch ?? "detached HEAD"
        var facts: [String] = []
        if worktree.uncommittedCount > 0 {
            facts.append("\(worktree.uncommittedCount) uncommitted change(s)")
        }
        if worktree.aheadOfOrigin > 0 {
            facts.append("\(worktree.aheadOfOrigin) commit(s) unpushed to origin")
        }
        if worktree.behindOfMain > 0 {
            facts.append("\(worktree.behindOfMain) commit(s) behind main")
        }
        let summary = facts.isEmpty ? "working tree is clean" : facts.joined(separator: ", ")
        return "In \(repoName) (\(worktree.path), branch \(branchLabel)): \(summary). Help me review changes, safely push or merge what should be kept, and confirm if this worktree is safe to prune."
    }

    /// Builds an onboarding prompt right after ForkIt clones a repository onto a drive.
    public static func buildForkItPrompt(result: ForkItResult) -> String {
        let existing = result.handoffCommands.agentPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if !existing.isEmpty {
            return existing
        }
        return "I just cloned \(result.repoName) (\(result.normalizedUrl)) to \(result.destinationPath). Help me inspect the repository structure, verify git remotes, and get started."
    }

    /// Copies a command or prompt to the system pasteboard.
    @MainActor
    @discardableResult
    public static func copySnippet(_ command: String) -> HandoffOutcome {
        let copied = writeToPasteboard(command)
        return HandoffOutcome(
            target: .terminal,
            launched: false,
            copiedToPasteboard: copied,
            launchedTargetName: nil,
            commandOrPrompt: command,
            message: copied
                ? "Copied snippet to clipboard."
                : "Prepared snippet (clipboard unavailable in this environment)."
        )
    }

    /// Opens macOS Terminal at `repoPath` and runs `command`, falling back gracefully if automation is blocked.
    @MainActor
    @discardableResult
    public static func openInTerminal(
        repoPath: String,
        command: String,
        dryRun: Bool = false
    ) -> HandoffOutcome {
        let fullCommand = buildTerminalCommand(repoPath: repoPath, command: command)
        let copied = writeToPasteboard(fullCommand)

        if dryRun {
            return HandoffOutcome(
                target: .terminal,
                launched: false,
                copiedToPasteboard: copied,
                launchedTargetName: "Terminal",
                commandOrPrompt: fullCommand,
                message: "Preview ready: copied command to clipboard (\(fullCommand))."
            )
        }

        #if canImport(AppKit)
        if launchTerminalViaAppleScript(command: fullCommand) {
            return HandoffOutcome(
                target: .terminal,
                launched: true,
                copiedToPasteboard: copied,
                launchedTargetName: "Terminal",
                commandOrPrompt: fullCommand,
                message: "Opened Terminal at \(repoPath) and copied the command to clipboard."
            )
        }

        if let scriptURL = writeTemporaryCommandScript(command: fullCommand),
           NSWorkspace.shared.open(scriptURL)
        {
            return HandoffOutcome(
                target: .terminal,
                launched: true,
                copiedToPasteboard: copied,
                launchedTargetName: "Terminal",
                commandOrPrompt: fullCommand,
                message: "Launched Terminal runner script and copied the command to clipboard."
            )
        }

        if let terminalURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal") {
            let folderURL = URL(fileURLWithPath: repoPath)
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([folderURL], withApplicationAt: terminalURL, configuration: config)
            return HandoffOutcome(
                target: .terminal,
                launched: true,
                copiedToPasteboard: copied,
                launchedTargetName: "Terminal",
                commandOrPrompt: fullCommand,
                message: "Opened Terminal at \(repoPath). Paste from clipboard to run the command."
            )
        }
        #endif

        return HandoffOutcome(
            target: .terminal,
            launched: false,
            copiedToPasteboard: copied,
            launchedTargetName: nil,
            commandOrPrompt: fullCommand,
            message: "Copied command to clipboard. Open Terminal and paste to run it."
        )
    }

    /// Hands off a guided prompt to the chosen coding agent without failing if the app is not installed.
    @MainActor
    @discardableResult
    public static func handoffToAgent(
        _ target: CodingAgentTarget,
        repoPath: String,
        prompt: String,
        dryRun: Bool = false
    ) -> HandoffOutcome {
        if target == .terminal {
            return openInTerminal(repoPath: repoPath, command: prompt, dryRun: dryRun)
        }

        let guidedPrompt = buildAgentPrompt(target: target, repoPath: repoPath, prompt: prompt)
        let copied = writeToPasteboard(guidedPrompt)

        if dryRun {
            return HandoffOutcome(
                target: target,
                launched: false,
                copiedToPasteboard: copied,
                launchedTargetName: target.displayName,
                commandOrPrompt: guidedPrompt,
                message: "Copied guided prompt for \(target.displayName) to clipboard."
            )
        }

        #if canImport(AppKit)
        if let appURL = resolveInstalledApplication(for: target) {
            let config = NSWorkspace.OpenConfiguration()
            let repoURL = URL(fileURLWithPath: repoPath)
            if FileManager.default.fileExists(atPath: repoPath) {
                NSWorkspace.shared.open([repoURL], withApplicationAt: appURL, configuration: config)
            } else {
                NSWorkspace.shared.openApplication(at: appURL, configuration: config)
            }
            let appName = appURL.deletingPathExtension().lastPathComponent
            return HandoffOutcome(
                target: target,
                launched: true,
                copiedToPasteboard: copied,
                launchedTargetName: appName,
                commandOrPrompt: guidedPrompt,
                message: "Launched \(appName) and copied the guided prompt to your clipboard — press ⌘V to paste."
            )
        }

        if let cli = target.cliExecutableName, isCliAvailable(cli) {
            let cliCmd = buildCliLaunchCommand(target: target, repoPath: repoPath, prompt: guidedPrompt)
            let launched = launchTerminalViaAppleScript(command: cliCmd)
            if launched {
                return HandoffOutcome(
                    target: target,
                    launched: true,
                    copiedToPasteboard: copied,
                    launchedTargetName: "\(target.displayName) CLI",
                    commandOrPrompt: guidedPrompt,
                    message: "Started \(target.displayName) CLI in Terminal at \(repoPath). Prompt is on your clipboard (⌘V)."
                )
            }
        }
        #endif

        return HandoffOutcome(
            target: target,
            launched: false,
            copiedToPasteboard: copied,
            launchedTargetName: nil,
            commandOrPrompt: guidedPrompt,
            message: "Copied guided prompt to clipboard. \(target.displayName) wasn't found in Applications — open \(target.displayName) at \(repoPath) and paste."
        )
    }

    // MARK: - Private Helpers

    @MainActor
    private static func writeToPasteboard(_ text: String) -> Bool {
        #if canImport(AppKit)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        return pasteboard.setString(text, forType: .string)
        #else
        return false
        #endif
    }

    #if canImport(AppKit)
    @MainActor
    private static func resolveInstalledApplication(for target: CodingAgentTarget) -> URL? {
        for bundleId in target.candidateBundleIdentifiers {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
                return url
            }
        }
        let searchRoots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        ]
        for root in searchRoots {
            for appName in target.candidateAppNames {
                let candidate = root.appendingPathComponent(appName, isDirectory: true)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }

    private static func isCliAvailable(_ executable: String) -> Bool {
        let candidates = [
            "/opt/homebrew/bin/\(executable)",
            "/usr/local/bin/\(executable)",
            "\(FileManager.default.homeDirectoryForCurrentUser.path)/.local/bin/\(executable)",
            "\(FileManager.default.homeDirectoryForCurrentUser.path)/.npm-global/bin/\(executable)"
        ]
        return candidates.contains { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func launchTerminalViaAppleScript(command: String) -> Bool {
        let escaped = appleScriptEscaped(command)
        let scriptSource = """
        tell application "Terminal"
            activate
            do script "\(escaped)"
        end tell
        """
        guard let script = NSAppleScript(source: scriptSource) else {
            return false
        }
        var errorDict: NSDictionary?
        _ = script.executeAndReturnError(&errorDict)
        return errorDict == nil
    }

    private static func writeTemporaryCommandScript(command: String) -> URL? {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cleantree-handoff", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let fileURL = dir.appendingPathComponent("handoff-\(UUID().uuidString.prefix(8)).command")
            let contents = """
            #!/bin/zsh
            \(command)
            exec $SHELL -l
            """
            try contents.write(to: fileURL, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: fileURL.path)
            return fileURL
        } catch {
            return nil
        }
    }
    #endif
}

// MARK: - Default Theme Packs & Helpers (CleanTreeKit)

public enum WorkflowThemeDefaults {
    public static let cleanThemePack = ThemePack(
        schemaVersion: 1,
        id: "clean",
        name: "Clean",
        author: "CleanTree",
        version: "1.0.0",
        license: "MIT OR Apache-2.0",
        description: "Calm, familiar colors in the style of macOS Storage settings, with plain-language labels.",
        builtIn: true,
        bundleDir: nil,
        light: ThemePalette(
            accent: "#007AFF",
            surface: "#FFFFFF",
            surfaceSecondary: "#F2F2F7",
            code: "#007AFF",
            worktree: "#5856D6",
            regenerable: "#FFCC00",
            video: "#FF2D55",
            media: "#AF52DE",
            duplicates: "#FF9500",
            documents: "#34C759",
            agentData: "#5AC8FA",
            system: "#8E8E93",
            other: "#C7C7CC",
            synced: "#34C759",
            warning: "#FF9500",
            danger: "#FF3B30",
            gitBranch: "#30B0C7",
            dockAccent: "#007AFF"
        ),
        dark: ThemePalette(
            accent: "#0A84FF",
            surface: "#1C1C1E",
            surfaceSecondary: "#2C2C2E",
            code: "#0A84FF",
            worktree: "#5E5CE6",
            regenerable: "#FFD60A",
            video: "#FF375F",
            media: "#BF5AF2",
            duplicates: "#FF9F0A",
            documents: "#30D158",
            agentData: "#64D2FF",
            system: "#98989D",
            other: "#48484A",
            synced: "#30D158",
            warning: "#FF9F0A",
            danger: "#FF453A",
            gitBranch: "#40C8E0",
            dockAccent: "#0A84FF"
        ),
        copy: ThemeCopy(
            complexitySimple: "Simple",
            complexityExplorer: "Explorer",
            complexityAdvanced: "Advanced",
            verbScan: "Scan",
            verbCleanBloat: "Clean Up",
            verbDedup: "Remove Duplicates",
            verbPruneWorktree: "Remove Worktree",
            verbOffload: "Move to External Drive",
            verbWake: "Bring Back",
            verbEject: "Prepare to Eject",
            verbTravelSync: "Sync Travel Copy",
            verbForkit: "Clone from GitHub",
            collectorTitle: "Review Queue"
        ),
        icons: ThemeIcons(
            app: "sf:internaldrive",
            scan: "sf:magnifyingglass",
            rake: "sf:doc.on.doc",
            sweep: "sf:trash",
            prune: "sf:scissors",
            dock: "sf:externaldrive",
            travel: "sf:airplane",
            gitTree: "sf:arrow.triangle.branch",
            video: "sf:film",
            awake: "sf:bolt.fill",
            forkit: "sf:square.and.arrow.down",
            collector: "sf:tray.full"
        )
    )

    public static let orchardThemePack = ThemePack(
        schemaVersion: 1,
        id: "orchard",
        name: "Orchard",
        author: "CleanTree",
        version: "1.0.0",
        license: "MIT OR Apache-2.0",
        description: "Forest greens, bark, autumn leaves and a harbor-blue dock. Tend your repos like an orchard.",
        builtIn: true,
        bundleDir: nil,
        light: ThemePalette(
            accent: "#2DA44E",
            surface: "#FBF8F1",
            surfaceSecondary: "#F1EADB",
            code: "#2F6B3A",
            worktree: "#6B8E23",
            regenerable: "#D9A21B",
            video: "#C2410C",
            media: "#8C5A3C",
            duplicates: "#E07A2F",
            documents: "#5F8D4E",
            agentData: "#3B7A78",
            system: "#7A6F64",
            other: "#B5A894",
            synced: "#2DA44E",
            warning: "#D97706",
            danger: "#B42318",
            gitBranch: "#216E39",
            dockAccent: "#2F5D8A"
        ),
        dark: ThemePalette(
            accent: "#3FB950",
            surface: "#161B14",
            surfaceSecondary: "#1F261C",
            code: "#57A773",
            worktree: "#9BC25B",
            regenerable: "#E8B931",
            video: "#F07A3E",
            media: "#B07D5B",
            duplicates: "#F59E5B",
            documents: "#7FB069",
            agentData: "#5FB3AE",
            system: "#8B8178",
            other: "#4A4A3F",
            synced: "#3FB950",
            warning: "#F0A030",
            danger: "#F85149",
            gitBranch: "#56D364",
            dockAccent: "#58A6D6"
        ),
        copy: ThemeCopy(
            complexitySimple: "Simple",
            complexityExplorer: "Explorer",
            complexityAdvanced: "Full Chaos",
            verbScan: "Survey the Orchard",
            verbCleanBloat: "Sweep Fallen Leaves",
            verbDedup: "Rake Duplicates",
            verbPruneWorktree: "Prune Branches",
            verbOffload: "Dock to SSD",
            verbWake: "Sail Home",
            verbEject: "Cast Off",
            verbTravelSync: "Pack a Travel Sapling",
            verbForkit: "ForkIt onto a Drive",
            collectorTitle: "Leaf Basket"
        ),
        icons: ThemeIcons(
            app: "sf:tree.fill",
            scan: "sf:binoculars.fill",
            rake: "sf:leaf.arrow.triangle.circlepath",
            sweep: "sf:leaf.fill",
            prune: "sf:scissors",
            dock: "sf:ferry.fill",
            travel: "sf:sailboat.fill",
            gitTree: "sf:tree",
            video: "sf:film.stack",
            awake: "sf:sun.max.fill",
            forkit: "sf:fork.knife.circle.fill",
            collector: "sf:basket.fill"
        )
    )

    public static func palette(for theme: ThemePack, isDark: Bool) -> ThemePalette {
        isDark ? theme.dark : theme.light
    }

    public static func sfSymbolName(from themeIcon: String, fallback: String) -> String {
        if themeIcon.hasPrefix("sf:") {
            let stripped = String(themeIcon.dropFirst(3))
            return stripped.isEmpty ? fallback : stripped
        }
        if themeIcon.hasPrefix("asset:") {
            return fallback
        }
        return themeIcon.isEmpty ? fallback : themeIcon
    }
}
