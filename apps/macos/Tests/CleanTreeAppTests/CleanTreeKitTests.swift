import AppKit
import Darwin
import Foundation
import Testing
@testable import CleanTreeKit

// MARK: - Test doubles

/// Records requests and answers them from a handler, like an in-memory `cleantreed`.
final class MockDaemonTransport: DaemonTransport, @unchecked Sendable {
    struct RPCFailure: Error {
        let code: Int64
        let message: String
    }

    typealias Handler = @Sendable (_ method: String, _ params: Data) throws -> String

    private let lock = NSLock()
    private var recorded: [(method: String, line: String)] = []
    private let handler: Handler

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    var requests: [(method: String, line: String)] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    var methods: [String] { requests.map(\.method) }

    private func record(method: String, line: String) {
        lock.lock()
        recorded.append((method, line))
        lock.unlock()
    }

    func roundTrip(_ requestLine: Data, id: JsonRpcId, method: String, timeout: TimeInterval) async throws -> Data {
        record(method: method, line: String(decoding: requestLine, as: UTF8.self))
        let object = try JSONSerialization.jsonObject(with: requestLine) as? [String: Any] ?? [:]
        let params = try JSONSerialization.data(withJSONObject: object["params"] ?? [String: Any](), options: [.fragmentsAllowed])
        let idJSON = String(decoding: try JSONEncoder().encode(id), as: UTF8.self)
        do {
            let result = try handler(method, params)
            return Data(#"{"jsonrpc":"2.0","id":\#(idJSON),"result":\#(result)}"#.utf8)
        } catch let failure as RPCFailure {
            return Data(#"{"jsonrpc":"2.0","id":\#(idJSON),"error":{"code":\#(failure.code),"message":"\#(failure.message)"}}"#.utf8)
        }
    }
}

func json<T: Encodable>(_ value: T) -> String {
    String(decoding: try! JSONEncoder().encode(value), as: UTF8.self)
}

@MainActor
final class MockPowerAssertionProvider: PowerAssertionProviding {
    private(set) var active: Set<UInt32> = []
    private(set) var createdReasons: [String] = []
    private(set) var releaseCount = 0
    var refuses = false
    private var nextID: UInt32 = 100

    func createAssertion(reason: String) -> UInt32? {
        guard !refuses else { return nil }
        nextID += 1
        active.insert(nextID)
        createdReasons.append(reason)
        return nextID
    }

    func releaseAssertion(_ id: UInt32) {
        #expect(active.contains(id), "released an assertion that was not held")
        active.remove(id)
        releaseCount += 1
    }
}

@MainActor
final class MockWorkspace: WorkspaceActions {
    var revealed: [[URL]] = []
    var opened: [URL] = []
    var openedWith: [(file: URL, app: URL)] = []
    var installedApps: Set<String> = []
    var appsForFile: [URL] = []

    func activateFileViewerSelecting(_ urls: [URL]) { revealed.append(urls) }

    func open(_ url: URL) -> Bool {
        opened.append(url)
        return true
    }

    func open(_ url: URL, withApplicationAt appURL: URL) { openedWith.append((url, appURL)) }

    func urlsForApplications(toOpen url: URL) -> [URL] { appsForFile }

    func applicationExists(at url: URL) -> Bool { installedApps.contains(url.path) }
}

@MainActor
final class TestClock {
    var now = Date(timeIntervalSince1970: 1_800_000_000)
    func advance(minutes: Double) { now = now.addingTimeInterval(minutes * 60) }
}

/// Unique, disposable `UserDefaults` suite.
final class TestDefaults {
    let name = "CleanTreeTests.\(UUID().uuidString)"
    let defaults: UserDefaults

    init() {
        defaults = UserDefaults(suiteName: name)!
    }

    deinit {
        defaults.removePersistentDomain(forName: name)
    }
}

// MARK: - Fixtures

enum Fixtures {
    static func node(
        _ path: String,
        bytes: UInt64,
        category: NodeCategory = .other,
        isDir: Bool = true,
        children: [DirNode] = []
    ) -> DirNode {
        DirNode(
            path: path,
            name: (path as NSString).lastPathComponent,
            logicalBytes: bytes,
            physicalBytes: bytes,
            fileCount: 1,
            dirCount: isDir ? 1 : 0,
            createdAt: "2026-01-02T03:04:05Z",
            modifiedAt: "2026-06-07T08:09:10.123456+00:00",
            category: category,
            children: children,
            badges: [],
            isDir: isDir,
            isSymlink: false,
            inode: 42,
            hardlinkCount: 1
        )
    }

    static func bloat(_ path: String, kind: BloatKind, bytes: UInt64, safety: SafetyRating = .safe) -> BloatItem {
        BloatItem(
            id: path, path: path, kind: kind, safety: safety, description: "\(kind.rawValue) at \(path)",
            rebuildHint: "rebuild", logicalBytes: bytes, physicalBytes: bytes, modifiedAt: nil, parentProject: nil
        )
    }

    static func dupeFile(_ path: String, bytes: UInt64) -> DuplicateFileEntry {
        DuplicateFileEntry(
            path: path, volumeMount: "/", inGitRepo: false, modifiedAt: nil, createdAt: nil,
            logicalBytes: bytes, physicalBytes: bytes, inode: nil
        )
    }

    static func dupesReport() -> DuplicateReport {
        DuplicateReport(
            generatedAt: "2026-12-15T00:00:00Z",
            scannedRoots: ["/Users/test"],
            worktreeSiblings: [],
            regenerableBloat: [
                bloat("/Users/test/app/node_modules", kind: .nodeModules, bytes: 900_000_000),
                bloat("/Users/test/video/Media Cache", kind: .premiereCache, bytes: 400_000_000),
                bloat("/Users/test/risky", kind: .other, bytes: 5_000_000_000, safety: .caution),
            ],
            orphanDuplicates: [
                ExactDuplicateGroup(
                    groupId: "g1", blake3Hash: "abc", fileSize: 300_000_000, reclaimableBytes: 300_000_000,
                    apfsCloneEligible: true, apfsVolumeMount: "/", crossDrive: false,
                    files: [dupeFile("/Users/test/a.mov", bytes: 300_000_000), dupeFile("/Users/test/b.mov", bytes: 300_000_000)]
                ),
            ],
            nearDuplicateFolders: [],
            totalReclaimableBloatBytes: 1_300_000_000,
            totalReclaimableDuplicateBytes: 300_000_000
        )
    }

    static func gitReport() -> GitDiscoverReport {
        let handoff = HandoffCommands(catchUpMainCli: "", pushBranchCli: "", safePruneCli: "", agentPrompt: "")
        let worktree = WorktreeInfo(
            path: "/Users/test/repo-feature", isMain: false, isAgentWorktree: true, agentSource: "claude",
            branch: "feature", headSha: "deadbeef", isDirty: false, uncommittedCount: 0, aheadOfMain: 0,
            behindOfMain: 0, aheadOfOrigin: 0, behindOfOrigin: 0, hasGithubRemote: true, githubPrNumber: 7,
            githubPrState: "merged", githubPrUrl: nil, logicalBytes: 200_000_000, physicalBytes: 200_000_000,
            regenerableBytes: 0, lastCommitAt: nil, lastModifiedAt: nil, verdict: .safeToPrune,
            verdictReason: "merged", handoffCommands: handoff
        )
        let family = RepoFamily(
            canonicalId: "repo", displayName: "repo", remoteUrl: nil, rootCommitSha: nil, defaultBranch: "main",
            totalLogicalBytes: 1, totalPhysicalBytes: 1, duplicateClonePaths: [], worktrees: [worktree]
        )
        return GitDiscoverReport(
            discoveredAt: "2026-12-15T00:00:00Z", scannedRoots: ["/Users/test"], families: [family],
            totalRepoBytes: 1, totalPrunableBytes: 200_000_000
        )
    }

    static func dryRunPlan(for items: [CollectorItem], canExecute: Bool = true) -> DryRunPlan {
        DryRunPlan(
            planId: "plan-1",
            createdAt: "2026-12-15T00:00:00Z",
            operations: items.map {
                DryRunOperation(
                    itemId: $0.id, action: $0.action, sourcePath: $0.sourcePath, destinationPath: $0.destinationPath,
                    bytesAffected: $0.estimatedBytes, isDestructive: true, usesTrash: true, verifiesBlake3: false,
                    warnings: [], blockedReason: nil
                )
            },
            totalBytesReclaimed: items.reduce(0) { $0 + $1.estimatedBytes },
            totalBytesMoved: 0,
            warnings: [],
            blockers: canExecute ? [] : ["blocked"],
            canExecute: canExecute
        )
    }

    static func transaction(id: String, undoable: Bool = true, status: TransactionStatus = .completed) -> TransactionRecord {
        TransactionRecord(
            id: id, createdAt: "2026-12-15T00:00:00Z", status: status, summary: "Moved 1 item to Trash",
            bytesReclaimed: 10, bytesMoved: 0, operations: [], undoable: undoable, undoRecipe: [], error: nil
        )
    }
}

@MainActor
func makeAppState(
    defaults: TestDefaults = TestDefaults(),
    handler: @escaping MockDaemonTransport.Handler = { _, _ in "{}" }
) -> (AppState, MockDaemonTransport, MockPowerAssertionProvider, TestDefaults) {
    let transport = MockDaemonTransport(handler: handler)
    let provider = MockPowerAssertionProvider()
    let state = AppState(
        daemon: DaemonClient(transport: transport),
        power: PowerManager(provider: provider, defaults: nil, schedulesTimers: false, observesTermination: false),
        volumeMonitor: VolumeLifecycleMonitor(),
        themeManager: ThemeManager(defaults: defaults.defaults),
        fileOpener: FileOpenHelper(defaults: defaults.defaults, workspace: MockWorkspace()),
        defaults: defaults.defaults
    )
    return (state, transport, provider, defaults)
}

// MARK: - ThemeManager

@Suite("ThemeManager")
@MainActor
struct ThemeManagerTests {
    @Test("Built-in Clean and Orchard themes are embedded and Clean is the default")
    func builtIns() {
        let manager = ThemeManager(defaults: nil)
        #expect(manager.themes.map(\.id) == ["clean", "orchard"])
        #expect(manager.activeThemeId == "clean")
        #expect(manager.activeTheme.name == "Clean")
        #expect(BuiltInThemes.clean.light.accent == "#007AFF")
        #expect(BuiltInThemes.clean.dark.accent == "#0A84FF")
        #expect(BuiltInThemes.orchard.copy.verbForkit == "ForkIt onto a Drive")
        #expect(BuiltInThemes.orchard.copy.verbOffload == "Dock to SSD")
        #expect(BuiltInThemes.orchard.icons.dock == "sf:ferry.fill")
        #expect(BuiltInThemes.all.allSatisfy { $0.builtIn })
    }

    @Test("Complexity labels follow the active theme: Advanced vs Full Chaos")
    func dynamicComplexityLabels() {
        let manager = ThemeManager(defaults: nil)
        #expect(ComplexityLevel.allCases.map(\.rawValue) == ["simple", "explorer", "advanced"])
        #expect(ComplexityLevel.allCases.map(manager.complexityLabel(for:)) == ["Simple", "Explorer", "Advanced"])

        manager.selectTheme(id: "orchard")
        #expect(manager.activeTheme.name == "Orchard")
        #expect(ComplexityLevel.allCases.map(manager.complexityLabel(for:)) == ["Simple", "Explorer", "Full Chaos"])
    }

    @Test("No built-in label, tier or identifier uses the word Pro")
    func noProLabels() {
        let manager = ThemeManager(defaults: nil)
        var labels: [String] = ComplexityLevel.allCases.map(\.rawValue) + NavSection.allCases.map(\.title)
        labels += KeepAwakeMode.allCases.flatMap { [$0.shortLabel, $0.displayName, $0.rawValue] }
        labels += SafeWinKind.allCases.map(\.title)
        for theme in BuiltInThemes.all {
            manager.selectTheme(id: theme.id)
            labels += ComplexityLevel.allCases.map(manager.complexityLabel(for:))
            let copy = theme.copy
            labels += [copy.complexitySimple, copy.complexityExplorer, copy.complexityAdvanced, copy.verbScan,
                       copy.verbCleanBloat, copy.verbDedup, copy.verbPruneWorktree, copy.verbOffload, copy.verbWake,
                       copy.verbEject, copy.verbTravelSync, copy.verbForkit, copy.collectorTitle, theme.name]
        }
        for label in labels {
            #expect(!label.contains("Pro "), "\(label) contains 'Pro '")
            #expect(!label.split(separator: " ").contains("Pro"), "\(label) contains the word Pro")
            #expect(!label.lowercased().hasPrefix("pro"), "\(label) starts with pro")
        }
    }

    @Test("Icon parsing: sf: symbols, asset: files, traversal and fallbacks")
    func iconParsing() {
        #expect(ThemeIconSource.parse("sf:leaf.fill", bundleDir: nil, fallbackSymbol: "trash") == .sfSymbol("leaf.fill"))
        #expect(ThemeIconSource.parse("sf:", bundleDir: nil, fallbackSymbol: "trash") == .sfSymbol("trash"))
        #expect(ThemeIconSource.parse("sf:bad symbol!", bundleDir: nil, fallbackSymbol: "trash") == .sfSymbol("trash"))
        #expect(ThemeIconSource.parse("http://example.com/x.png", bundleDir: "/t", fallbackSymbol: "trash") == .sfSymbol("trash"))

        let present = ThemeIconSource.parse("asset:icons/scan.svg", bundleDir: "/themes/farm", fallbackSymbol: "magnifyingglass") { _ in true }
        #expect(present == .asset(fileURL: URL(fileURLWithPath: "/themes/farm/icons/scan.svg"), fallbackSymbol: "magnifyingglass"))
        #expect(present.symbolName == "magnifyingglass")

        let missing = ThemeIconSource.parse("asset:icons/scan.png", bundleDir: "/themes/farm", fallbackSymbol: "magnifyingglass") { _ in false }
        #expect(missing == .asset(fileURL: nil, fallbackSymbol: "magnifyingglass"))

        let traversal = ThemeIconSource.parse("asset:icons/../../etc/x.svg", bundleDir: "/themes/farm", fallbackSymbol: "trash") { _ in true }
        #expect(traversal == .asset(fileURL: nil, fallbackSymbol: "trash"))

        let wrongType = ThemeIconSource.parse("asset:icons/scan.gif", bundleDir: "/themes/farm", fallbackSymbol: "trash") { _ in true }
        #expect(wrongType == .asset(fileURL: nil, fallbackSymbol: "trash"))

        let noBundle = ThemeIconSource.parse("asset:icons/scan.svg", bundleDir: nil, fallbackSymbol: "trash") { _ in true }
        #expect(noBundle == .asset(fileURL: nil, fallbackSymbol: "trash"))

        let manager = ThemeManager(defaults: nil)
        #expect(manager.iconSource(.collector) == .sfSymbol("tray.full"))
        manager.selectTheme(id: "orchard")
        #expect(manager.iconSource(.collector) == .sfSymbol("basket.fill"))
    }

    @Test("Bundled SVG icons load from bundle_dir, with SF fallback when missing")
    func assetImageLoading() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ct-theme-\(UUID().uuidString)")
        let icons = dir.appendingPathComponent("icons")
        try FileManager.default.createDirectory(at: icons, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let svg = #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16" width="16" height="16"><circle cx="8" cy="8" r="6" fill="black"/></svg>"#
        try svg.write(to: icons.appendingPathComponent("scan.svg"), atomically: true, encoding: .utf8)

        var farm = BuiltInThemes.clean
        farm = ThemePack(
            schemaVersion: 1, id: "farmyard", name: "Farmyard", author: "Tester", version: "1.0.0",
            license: "MIT", description: "Test", builtIn: false, bundleDir: dir.path, light: farm.light,
            dark: farm.dark, copy: farm.copy,
            icons: ThemeIcons(app: "sf:tree", scan: "asset:icons/scan.svg", rake: "sf:leaf", sweep: "sf:leaf",
                              prune: "sf:scissors", dock: "sf:ferry", travel: "sf:airplane", gitTree: "sf:tree",
                              video: "sf:film", awake: "sf:sun.max", forkit: "sf:fork.knife",
                              collector: "asset:icons/missing.png")
        )
        let manager = ThemeManager(defaults: nil)
        manager.merge(daemonThemes: BuiltInThemes.all + [farm])
        manager.selectTheme(id: "farmyard")

        let scan = manager.iconSource(.scan)
        #expect(scan == .asset(fileURL: icons.appendingPathComponent("scan.svg"), fallbackSymbol: "magnifyingglass"))
        #expect(manager.image(for: scan) != nil)

        let collector = manager.iconSource(.collector)
        #expect(collector == .asset(fileURL: nil, fallbackSymbol: "tray.full"))
        #expect(manager.image(for: collector) == nil)
        #expect(collector.symbolName == "tray.full")
    }

    @Test("Daemon themes merge, restore a persisted custom theme and fall back to Clean")
    func mergeAndRestore() {
        let store = TestDefaults()
        let custom = ThemePack(
            schemaVersion: 1, id: "farmyard", name: "Farmyard", author: "A", version: "1", license: "MIT",
            description: "", builtIn: false, bundleDir: "/tmp/farm", light: BuiltInThemes.clean.light,
            dark: BuiltInThemes.clean.dark, copy: BuiltInThemes.clean.copy, icons: BuiltInThemes.clean.icons
        )
        let first = ThemeManager(defaults: store.defaults)
        first.merge(daemonThemes: BuiltInThemes.all + [custom])
        first.selectTheme(id: "farmyard")
        #expect(first.customThemes.map(\.id) == ["farmyard"])

        // A new launch shows Clean until the daemon lists the custom pack again.
        let second = ThemeManager(defaults: store.defaults)
        #expect(second.activeThemeId == "clean")
        second.merge(daemonThemes: [custom])
        #expect(second.activeThemeId == "farmyard")
        #expect(second.themes.map(\.id) == ["clean", "orchard", "farmyard"])

        // If the pack disappears, Clean takes over.
        second.merge(daemonThemes: [])
        #expect(second.activeThemeId == "clean")
    }

    @Test("Palette follows the tracked appearance")
    func appearanceTracking() {
        let manager = ThemeManager(defaults: nil)
        manager.appearance = .light
        #expect(manager.palette.surface == "#FFFFFF")
        manager.appearance = .dark
        #expect(manager.palette.surface == "#1C1C1E")
        let red = ThemeColorParser.rgb("#FF0000")
        #expect(red?.red == 1 && red?.green == 0 && red?.blue == 0)
        #expect(ThemeColorParser.rgb("nope") == nil)
    }
}

// MARK: - PowerManager

@Suite("PowerManager Keep Awake state machine")
@MainActor
struct PowerManagerTests {
    func make(clock: TestClock = TestClock()) -> (PowerManager, MockPowerAssertionProvider, TestClock) {
        let provider = MockPowerAssertionProvider()
        let manager = PowerManager(
            provider: provider,
            now: { clock.now },
            defaults: nil,
            schedulesTimers: false,
            observesTermination: false
        )
        return (manager, provider, clock)
    }

    @Test("Defaults: auto during jobs on, manual off, no assertion")
    func defaults() {
        let (manager, provider, _) = make()
        #expect(manager.autoAwakeDuringJobs)
        #expect(manager.manualMode == .off)
        #expect(!manager.isAssertionActive)
        #expect(manager.remainingTimeText == nil)
        #expect(provider.active.isEmpty)
    }

    @Test("Auto-awake holds exactly one assertion while jobs run")
    func autoDuringJobs() {
        let (manager, provider, _) = make()
        manager.updateJobActive(true)
        #expect(manager.isAssertionActive)
        #expect(manager.isHeldForJobs)
        #expect(provider.active.count == 1)
        manager.updateJobActive(true)
        #expect(provider.createdReasons.count == 1)
        manager.updateJobActive(false)
        #expect(!manager.isAssertionActive)
        #expect(provider.active.isEmpty)

        manager.autoAwakeDuringJobs = false
        manager.updateJobActive(true)
        #expect(!manager.isAssertionActive)
        manager.autoAwakeDuringJobs = true
        #expect(manager.isAssertionActive)
        manager.autoAwakeDuringJobs = false
        #expect(!manager.isAssertionActive)
        #expect(provider.active.isEmpty)
    }

    @Test("Timed manual mode expires back to Off and releases")
    func timedExpiry() {
        let (manager, provider, clock) = make()
        manager.setManualMode(.minutes30)
        #expect(manager.isAssertionActive)
        #expect(manager.remainingTimeText == "30m left")

        clock.advance(minutes: 29)
        manager.tick()
        #expect(manager.isAssertionActive)
        #expect(manager.remainingTimeText == "1m left")

        clock.advance(minutes: 1.5)
        manager.tick()
        #expect(manager.manualMode == .off)
        #expect(!manager.isAssertionActive)
        #expect(manager.remainingTimeText == nil)
        #expect(provider.active.isEmpty)

        manager.setManualMode(.hours2)
        #expect(manager.remainingTimeText == "2h 00m left")
        clock.advance(minutes: 55)
        manager.tick()
        #expect(manager.remainingTimeText == "1h 05m left")
    }

    @Test("While-SSD-mounted follows the external drive state")
    func whileExternalMounted() {
        let (manager, provider, _) = make()
        manager.setManualMode(.whileExternalMounted)
        #expect(!manager.isAssertionActive)
        manager.updateExternalDriveMounted(true)
        #expect(manager.isAssertionActive)
        #expect(manager.remainingTimeText == "On while SSD mounted")
        manager.updateExternalDriveMounted(false)
        #expect(!manager.isAssertionActive)
        #expect(provider.active.isEmpty)
        #expect(manager.manualMode == .whileExternalMounted)
    }

    @Test("Overlapping manual and job sources share one assertion")
    func overlappingSources() {
        let (manager, provider, _) = make()
        manager.setManualMode(.indefinite)
        manager.updateJobActive(true)
        #expect(provider.createdReasons.count == 1)
        manager.updateJobActive(false)
        #expect(manager.isAssertionActive)
        manager.setManualMode(.off)
        #expect(!manager.isAssertionActive)
        #expect(provider.active.isEmpty)
        #expect(provider.releaseCount == 1)
    }

    @Test("releaseAll clears every source and is idempotent")
    func releaseAll() {
        let (manager, provider, _) = make()
        manager.setManualMode(.hour1)
        manager.updateJobActive(true)
        manager.releaseAll()
        #expect(!manager.isAssertionActive)
        #expect(manager.manualMode == .off)
        #expect(!manager.isJobActive)
        #expect(provider.active.isEmpty)
        manager.releaseAll()
        #expect(provider.releaseCount == 1)
    }

    @Test("A refused assertion leaves the manager inactive")
    func refusedAssertion() {
        let (manager, provider, _) = make()
        provider.refuses = true
        manager.setManualMode(.indefinite)
        #expect(!manager.isAssertionActive)
        #expect(manager.activeReason == nil)
    }

    @Test("autoAwakeDuringJobs persists to UserDefaults")
    func persistence() {
        let store = TestDefaults()
        let provider = MockPowerAssertionProvider()
        let first = PowerManager(provider: provider, defaults: store.defaults, schedulesTimers: false, observesTermination: false)
        first.autoAwakeDuringJobs = false
        let second = PowerManager(provider: provider, defaults: store.defaults, schedulesTimers: false, observesTermination: false)
        #expect(!second.autoAwakeDuringJobs)
    }

    @Test("Remaining time formatting")
    func remainingText() {
        let now = Date(timeIntervalSince1970: 0)
        #expect(PowerManager.remainingText(until: now.addingTimeInterval(30), now: now, mode: .minutes30) == "<1m left")
        #expect(PowerManager.remainingText(until: now.addingTimeInterval(61), now: now, mode: .minutes30) == "2m left")
        #expect(PowerManager.remainingText(until: now.addingTimeInterval(3600), now: now, mode: .hour1) == "1h 00m left")
        #expect(PowerManager.remainingText(until: nil, now: now, mode: .indefinite) == "On until turned off")
        #expect(PowerManager.remainingText(until: nil, now: now, mode: .off) == nil)
        #expect(KeepAwakeMode.allCases.map(\.shortLabel) == ["Off", "30m", "1h", "2h", "Indefinite", "While SSD Mounted"])
    }
}

// MARK: - FileOpenHelper

@Suite("FileOpenHelper preferred apps")
@MainActor
struct FileOpenHelperTests {
    @Test("Preferences persist per extension and category")
    func persistence() {
        let store = TestDefaults()
        let workspace = MockWorkspace()
        let helper = FileOpenHelper(defaults: store.defaults, workspace: workspace)
        helper.setPreferredApp(URL(fileURLWithPath: "/Applications/IINA.app"), forExtension: ".MP4")
        helper.setPreferredApp(URL(fileURLWithPath: "/Applications/Preview.app"), forCategory: .documents)
        #expect(helper.preferredAppsByKey == [
            "ext:mp4": "/Applications/IINA.app",
            "category:documents": "/Applications/Preview.app",
        ])

        let reloaded = FileOpenHelper(defaults: store.defaults, workspace: workspace)
        #expect(reloaded.preferredAppsByKey == helper.preferredAppsByKey)

        reloaded.removePreference(forKey: "ext:mp4")
        #expect(FileOpenHelper(defaults: store.defaults, workspace: workspace).preferredAppsByKey == ["category:documents": "/Applications/Preview.app"])
        #expect(FileOpenHelper.label(forKey: "ext:mp4") == ".mp4")
        #expect(FileOpenHelper.label(forKey: "category:video_project") == "Video Projects")
    }

    @Test("Resolution: extension beats category; inferred category; missing apps ignored")
    func resolution() {
        let store = TestDefaults()
        let workspace = MockWorkspace()
        workspace.installedApps = ["/Applications/IINA.app", "/Applications/VLC.app", "/Applications/Preview.app"]
        let helper = FileOpenHelper(defaults: store.defaults, workspace: workspace)
        helper.setPreferredApp(URL(fileURLWithPath: "/Applications/VLC.app"), forCategory: .media)
        helper.setPreferredApp(URL(fileURLWithPath: "/Applications/IINA.app"), forExtension: "mp4")

        #expect(helper.preferredApplication(for: "/x/clip.MP4")?.path == "/Applications/IINA.app")
        #expect(helper.preferredApplication(for: "/x/clip.mov")?.path == "/Applications/VLC.app")
        #expect(helper.preferredApplication(for: "/x/folder", category: .media)?.path == "/Applications/VLC.app")
        #expect(helper.preferredApplication(for: "/x/readme.txt") == nil)

        helper.setPreferredApp(URL(fileURLWithPath: "/Applications/Gone.app"), forExtension: "txt")
        #expect(helper.preferredApplication(for: "/x/readme.txt") == nil)
        #expect(FileOpenHelper.inferredCategory(forExtension: "prproj") == .videoProject)
        #expect(FileOpenHelper.inferredCategory(forExtension: "zip") == .archive)
    }

    @Test("Open, Reveal and Open With route through the workspace")
    func actions() {
        let store = TestDefaults()
        let workspace = MockWorkspace()
        workspace.installedApps = ["/Applications/IINA.app"]
        workspace.appsForFile = [
            URL(fileURLWithPath: "/Applications/IINA.app"),
            URL(fileURLWithPath: "/Applications/IINA.app/"),
            URL(fileURLWithPath: "/Applications/QuickTime Player.app"),
        ]
        let helper = FileOpenHelper(defaults: store.defaults, workspace: workspace)

        helper.openWithDefaultApp("/x/clip.mp4")
        #expect(workspace.opened == [URL(fileURLWithPath: "/x/clip.mp4")])

        helper.setPreferredApp(URL(fileURLWithPath: "/Applications/IINA.app"), forExtension: "mp4")
        helper.openWithDefaultApp("/x/clip.mp4")
        #expect(workspace.openedWith.map(\.app.path) == ["/Applications/IINA.app"])
        #expect(workspace.opened.count == 1)

        helper.revealInFinder("/x/clip.mp4")
        #expect(workspace.revealed == [[URL(fileURLWithPath: "/x/clip.mp4")]])

        #expect(helper.availableApplications(for: "/x/clip.mp4").map(FileOpenHelper.applicationName) == ["IINA", "QuickTime Player"])
        helper.open("/x/clip.mp4", withApplication: URL(fileURLWithPath: "/Applications/QuickTime Player.app"))
        #expect(workspace.openedWith.last?.app.lastPathComponent == "QuickTime Player.app")
    }
}

// MARK: - AppState

@Suite("AppState")
@MainActor
struct AppStateTests {
    @Test("Collector staging de-duplicates exact, nested and re-actioned items")
    func collectorDedup() {
        let (state, _, _, _) = makeAppState()
        let child = CollectorItem(action: .moveToTrash, sourcePath: "/Users/test/app/node_modules", estimatedBytes: 100, label: "nm")
        #expect(state.stageToCollector(child) == .staged)
        #expect(state.stageToCollector(CollectorItem(action: .moveToTrash, sourcePath: "/Users/test/app/node_modules/", estimatedBytes: 100, label: "dup")) == .alreadyStaged)
        #expect(state.collectorItems.count == 1)

        #expect(state.stageToCollector(path: "/Users/test/app/dist", bytes: 50) == .staged)
        #expect(state.stageToCollector(path: "/Users/test/app/node_modules/react", bytes: 10) == .coveredByParent(parentPath: "/Users/test/app/node_modules"))

        // Staging the parent folder replaces both children.
        #expect(state.stageToCollector(path: "/Users/test/app", bytes: 500) == .replaced(count: 2))
        #expect(state.collectorItems.map(\.sourcePath) == ["/Users/test/app"])
        #expect(state.isStaged(path: "/Users/test/app/src/main.rs"))
        #expect(!state.isStaged(path: "/Users/test/application"))

        // Same path, different action: the newer intent wins.
        let offload = CollectorItem(action: .offloadDirect, sourcePath: "/Users/test/app", destinationPath: "/Volumes/SSD/app", estimatedBytes: 500, label: "offload")
        #expect(state.stageToCollector(offload) == .replaced(count: 1))
        #expect(state.collectorItems.map(\.action) == [.offloadDirect])
        #expect(state.collectorTotalBytes == 500)

        // Clone-dedup items with one keeper and different duplicates are distinct.
        state.clearCollector()
        let a = CollectorItem(action: .apfsCloneDedup, sourcePath: "/k.mov", destinationPath: "/d1.mov", estimatedBytes: 1, label: "a")
        let b = CollectorItem(action: .apfsCloneDedup, sourcePath: "/k.mov", destinationPath: "/d2.mov", estimatedBytes: 1, label: "b")
        #expect(state.stageToCollector(a) == .staged)
        #expect(state.stageToCollector(b) == .staged)
        #expect(state.stageToCollector(a) == .alreadyStaged)
        state.removeCollectorItem(id: a.id)
        #expect(state.collectorItems.map(\.id) == [b.id])
    }

    @Test("Every section is visible from Simple on; complexity only changes density and persists")
    func complexitySwitching() {
        let store = TestDefaults()
        let (state, _, _, _) = makeAppState(defaults: store)
        #expect(state.complexityLevel == .simple)
        #expect(state.visibleSections == NavSection.allCases)
        #expect(state.visibleSections.contains(.explorer))
        #expect(state.visibleSections.contains(.gitCommand))
        #expect(state.visibleSections.contains(.duplicates))
        #expect(state.visibleSections.contains(.consolidator))
        #expect(NavSection.allCases.allSatisfy { $0.minimumComplexity == .simple })
        #expect(state.complexityLabel == "Simple")
        #expect(!state.showsDetailedMetrics)
        #expect(!state.showsForensicsPanel)

        state.setComplexity(.explorer)
        #expect(state.showsDetailedMetrics)
        #expect(!state.showsForensicsPanel)
        state.selectedSection = .gitCommand

        state.setComplexity(.advanced)
        #expect(state.visibleSections == NavSection.allCases)
        #expect(state.selectedSection == .gitCommand)
        #expect(state.showsDetailedMetrics)
        #expect(state.showsForensicsPanel)
        #expect(state.complexityLabel == "Advanced")
        state.themeManager.selectTheme(id: "orchard")
        #expect(state.complexityLabel == "Full Chaos")

        // Sections never hide, so dropping to Simple keeps the current section.
        state.setComplexity(.simple)
        #expect(state.selectedSection == .gitCommand)
        #expect(state.visibleSections == NavSection.allCases)

        let labels = ComplexityLevel.allCases.map(state.themeManager.complexityLabel(for:)) + NavSection.allCases.map(\.title)
        for label in labels {
            #expect(!label.split(separator: " ").contains("Pro"), "\(label) contains the word Pro")
        }

        state.setComplexity(.advanced)
        let (relaunched, _, _, _) = makeAppState(defaults: store)
        #expect(relaunched.complexityLevel == .advanced)
    }

    @Test("Safe-win ranking follows the worker profile")
    func profileOrdering() {
        let wins = [SafeWinKind.devBuildArtifacts, .videoRenderCaches, .exactDuplicates, .mergedWorktrees, .mediaOffload].map {
            SafeWin(kind: $0, detail: "", bytes: 1_000, safety: .safe, paths: ["/\($0.rawValue)"],
                    items: [CollectorItem(action: .moveToTrash, sourcePath: "/\($0.rawValue)", estimatedBytes: 1_000, label: "")])
        }
        #expect(SafeWinRanker.rank(wins, for: .softwareDeveloper).map(\.kind).prefix(2) == [.mergedWorktrees, .devBuildArtifacts])
        #expect(SafeWinRanker.rank(wins, for: .knowledgeWorker).first?.kind == .exactDuplicates)
        #expect(SafeWinRanker.rank(wins, for: .mediaMarketing).map(\.kind).prefix(2) == [.videoRenderCaches, .mediaOffload])

        let empty = SafeWin(kind: .appleDouble, detail: "", bytes: 0, safety: .safe, paths: [], items: [])
        #expect(!SafeWinRanker.rank(wins + [empty], for: .softwareDeveloper).contains(empty))
        for profile in WorkerProfile.allCases {
            #expect(Set(SafeWinRanker.priority(for: profile)) == Set(SafeWinKind.allCases))
        }
    }

    @Test("Top Safe Wins are built from reports and reorder when the profile changes")
    func topSafeWinsFollowProfile() async {
        let (state, transport, _, _) = makeAppState { method, params in
            if method == RpcMethod.profileSet { return String(decoding: params, as: UTF8.self) }
            return "{}"
        }
        state.dupesReport = Fixtures.dupesReport()
        state.gitReport = Fixtures.gitReport()

        await state.setWorkerProfile(.softwareDeveloper)
        let dev = state.topSafeWins
        #expect(dev.first?.kind == .mergedWorktrees)
        #expect(!dev.contains { $0.paths.contains("/Users/test/risky") }, "caution bloat must not be a safe win")
        let dupes = dev.first { $0.kind == .exactDuplicates }
        #expect(dupes?.items.first?.action == .apfsCloneDedup)
        #expect(dupes?.items.first?.destinationPath == "/Users/test/b.mov")

        await state.setWorkerProfile(.mediaMarketing)
        #expect(state.topSafeWins.first?.kind == .videoRenderCaches)
        await state.setWorkerProfile(.knowledgeWorker)
        #expect(state.topSafeWins.first?.kind == .exactDuplicates)
        #expect(state.totalReclaimableBytes == 900_000_000 + 400_000_000 + 300_000_000 + 200_000_000)

        #expect(transport.methods.filter { $0 == RpcMethod.profileSet }.count == 3)
        #expect(transport.requests.last?.line.contains(#""profile":"knowledge_worker""#) == true)

        // Staging a whole win is idempotent.
        let first = state.topSafeWins[0]
        #expect(state.stageToCollector(win: first) == first.items.count)
        #expect(state.stageToCollector(win: first) == 0)
    }

    @Test("Dry run, execute and undo go through the daemon and update state")
    func transactionFlow() async {
        let (state, transport, provider, _) = makeAppState { method, params in
            switch method {
            case RpcMethod.txnDryRun:
                let request = try JSONDecoder().decode(DryRunRequest.self, from: params)
                return json(Fixtures.dryRunPlan(for: request.items))
            case RpcMethod.txnExecute:
                return json(Fixtures.transaction(id: "t1"))
            case RpcMethod.txnHistory:
                return json([Fixtures.transaction(id: "t1")])
            case RpcMethod.txnUndo:
                return json(Fixtures.transaction(id: "t1", status: .undone))
            case RpcMethod.volumesList:
                return "[]"
            default:
                return "{}"
            }
        }
        await state.runDryRun()
        #expect(state.pendingPlan == nil)
        #expect(!transport.methods.contains(RpcMethod.txnDryRun))

        state.stageToCollector(path: "/Users/test/cache", bytes: 10)
        await state.runDryRun()
        #expect(state.pendingPlan?.planId == "plan-1")
        #expect(state.isDryRunPresented)

        let record = await state.executePlan()
        #expect(record?.id == "t1")
        #expect(state.collectorItems.isEmpty)
        #expect(state.pendingPlan == nil)
        #expect(state.transactions.first?.id == "t1")
        #expect(!state.isExecutingPlan)
        #expect(provider.active.isEmpty, "Keep Awake must release after the job")
        #expect(provider.createdReasons.count == 1, "Keep Awake held during execution")

        let undone = await state.undoTransaction()
        #expect(undone?.status == .undone)
        let executeLine = transport.requests.first { $0.method == RpcMethod.txnExecute }?.line ?? ""
        #expect(executeLine.contains(#""plan_id":"plan-1""#))
        #expect(transport.requests.first { $0.method == RpcMethod.txnUndo }?.line.contains(#""transaction_id":"t1""#) == true)
    }

    @Test("Blocked plans do not execute without force")
    func blockedPlan() async {
        let (state, transport, _, _) = makeAppState { method, params in
            if method == RpcMethod.txnDryRun {
                let request = try JSONDecoder().decode(DryRunRequest.self, from: params)
                return json(Fixtures.dryRunPlan(for: request.items, canExecute: false))
            }
            return "{}"
        }
        state.stageToCollector(path: "/Users/test/repo", bytes: 10)
        await state.runDryRun()
        let record = await state.executePlan()
        #expect(record == nil)
        #expect(state.lastError == "blocked")
        #expect(!transport.methods.contains(RpcMethod.txnExecute))
        #expect(state.collectorItems.count == 1)
    }

    @Test("Prepare eject records readiness and lock holders")
    func prepareEject() async {
        let readiness = EjectReadiness(
            mountPoint: "/Volumes/SSD", volumeName: "SSD", daemonReleased: true,
            blockingProcesses: [OpenFileLock(pid: 12, processName: "Finder", user: "me", path: "/Volumes/SSD/a", fdMode: "r")],
            dirtyTravelMirrors: ["/Volumes/SSD/mirror"], activeJobsCancelled: 0, safeToEject: false, summary: "1 open file"
        )
        let (state, _, _, _) = makeAppState { method, _ in
            method == RpcMethod.systemPrepareEject ? json(readiness) : "[]"
        }
        await state.safeEject(mountPoint: "/Volumes/SSD")
        #expect(state.ejectReadinessByMount["/Volumes/SSD"] == readiness)
        #expect(state.locksByMount["/Volumes/SSD"]?.first?.processName == "Finder")
        #expect(state.statusMessage == "1 open file")
    }

    @Test("Stale dry-run revisions are discarded and failed transactions keep Collector items")
    func staleDryRunAndFailedTransactionRetention() async {
        final class TestTransport: DaemonTransport, @unchecked Sendable {
            private let lock = NSLock()
            var failExec = false
            var failTelemetry = false
            var midFlight: (@Sendable () async -> Void)?

            func setMidFlight(_ hook: (@Sendable () async -> Void)?) {
                lock.lock(); midFlight = hook; lock.unlock()
            }
            func takeMidFlight() -> (@Sendable () async -> Void)? {
                lock.lock(); let h = midFlight; midFlight = nil; lock.unlock(); return h
            }
            func setFailExec(_ v: Bool) { lock.lock(); failExec = v; lock.unlock() }
            func isFailExec() -> Bool { lock.lock(); defer { lock.unlock() }; return failExec }
            func setFailTelemetry(_ v: Bool) { lock.lock(); failTelemetry = v; lock.unlock() }
            func isFailTelemetry() -> Bool { lock.lock(); defer { lock.unlock() }; return failTelemetry }

            func roundTrip(_ requestLine: Data, id: JsonRpcId, method: String, timeout: TimeInterval) async throws -> Data {
                let object = try JSONSerialization.jsonObject(with: requestLine) as? [String: Any] ?? [:]
                let params = try JSONSerialization.data(withJSONObject: object["params"] ?? [String: Any](), options: [.fragmentsAllowed])
                let idJSON = String(decoding: try JSONEncoder().encode(id), as: UTF8.self)
                let result: String
                switch method {
                case RpcMethod.txnDryRun:
                    if let hook = takeMidFlight() {
                        await hook()
                    }
                    let req = try JSONDecoder().decode(DryRunRequest.self, from: params)
                    result = json(Fixtures.dryRunPlan(for: req.items))
                case RpcMethod.txnExecute:
                    let failed = isFailExec()
                    let status: TransactionStatus = failed ? .failed : .completed
                    result = json(TransactionRecord(
                        id: "tx-ret", createdAt: "2026-12-15T12:00:00Z", status: status,
                        summary: failed ? "Failed" : "Done", bytesReclaimed: 0, bytesMoved: 0,
                        operations: [], undoable: false, undoRecipe: [],
                        error: failed ? "Disk disconnected" : nil
                    ))
                case RpcMethod.daemonJobs:
                    if isFailTelemetry() { throw DaemonClientError.disconnected }
                    result = json([ActiveJobInfo(jobId: "j1", kind: "scan", description: "scan", progress: nil, cancellable: true, startedAt: "2026-12-15T12:00:00Z")])
                case RpcMethod.systemMemory:
                    if isFailTelemetry() { throw DaemonClientError.disconnected }
                    result = json(MemoryPressureInfo(
                        totalRamBytes: 16_000_000_000, usedRamBytes: 8_000_000_000, freeRamBytes: 8_000_000_000,
                        wiredBytes: 2_000_000_000, compressedBytes: 1_000_000_000, swapUsedBytes: 0,
                        swapTotalBytes: 0, pressureLevel: .nominal, sampledAt: "2026-12-15T12:00:00Z"
                    ))
                case RpcMethod.daemonAlerts, RpcMethod.volumesList, RpcMethod.txnHistory, RpcMethod.projectsListParked:
                    result = "[]"
                default:
                    result = "{}"
                }
                return Data(#"{"jsonrpc":"2.0","id":\#(idJSON),"result":\#(result)}"#.utf8)
            }
        }

        let transport = TestTransport()
        let provider = MockPowerAssertionProvider()
        let defaults = TestDefaults()
        let state = AppState(
            daemon: DaemonClient(transport: transport),
            power: PowerManager(provider: provider, defaults: nil, schedulesTimers: false, observesTermination: false),
            volumeMonitor: VolumeLifecycleMonitor(),
            themeManager: ThemeManager(defaults: defaults.defaults),
            fileOpener: FileOpenHelper(defaults: defaults.defaults, workspace: MockWorkspace()),
            defaults: defaults.defaults
        )

        // Mid-flight Collector mutation discards stale dry-run plan.
        state.stageToCollector(path: "/Users/test/a", bytes: 10)
        transport.setMidFlight {
            await MainActor.run {
                _ = state.stageToCollector(path: "/Users/test/b", bytes: 20)
            }
        }
        await state.runDryRun()
        #expect(state.pendingPlan == nil)
        #expect(!state.isDryRunPresented)

        // Fresh dry run succeeds, and a `.failed` execution retains Collector items.
        await state.runDryRun()
        #expect(state.pendingPlan != nil)
        transport.setFailExec(true)
        let failedRes = await state.executeDryRunRequest(ExecutePlanRequest(planId: state.pendingPlan!.planId, items: state.pendingPlanItems, force: false))
        if case .success(let rec) = failedRes {
            #expect(rec.status == TransactionStatus.failed)
        } else {
            Issue.record("Expected TransactionRecord result")
        }
        #expect(state.collectorItems.count == 2)

        // Daemon telemetry failure clears activeJobs so Keep Awake does not stick on.
        await state.refreshTelemetry()
        #expect(!state.activeJobs.isEmpty)
        #expect(state.power.isHeldForJobs)
        transport.setFailTelemetry(true)
        await state.refreshTelemetry()
        #expect(state.activeJobs.isEmpty)
        #expect(!state.power.isHeldForJobs)
        #expect(provider.active.isEmpty)
    }
}

// MARK: - DaemonClient

@Suite("DaemonClient")
struct DaemonClientTests {
    @Test("Requests are newline-delimited JSON-RPC 2.0 with snake_case params")
    func requestEncoding() async throws {
        let status = ScanStatus(
            jobId: "job-1", state: .running, roots: ["/"], filesScanned: 1, dirsScanned: 1, bytesScanned: 1,
            currentPath: nil, startedAt: "2026-12-15T00:00:00Z", finishedAt: nil, error: nil
        )
        let transport = MockDaemonTransport { _, _ in json(status) }
        let client = DaemonClient(transport: transport)
        let result = try await client.scanStatus(jobId: "job-1")
        #expect(result == status)
        _ = try await client.scanStatus(jobId: "job-1")

        let lines = transport.requests.map(\.line)
        #expect(lines.allSatisfy { $0.hasSuffix("\n") })
        let first = try #require(try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
        #expect(first["jsonrpc"] as? String == "2.0")
        #expect(first["method"] as? String == "scan.status")
        #expect((first["params"] as? [String: Any])?["job_id"] as? String == "job-1")
        let second = try #require(try JSONSerialization.jsonObject(with: Data(lines[1].utf8)) as? [String: Any])
        #expect((first["id"] as? Int) != (second["id"] as? Int))
    }

    @Test("RPC errors surface as DaemonClientError.rpc")
    func rpcError() async {
        let transport = MockDaemonTransport { _, _ in
            throw MockDaemonTransport.RPCFailure(code: -32001, message: "safety blocked")
        }
        let client = DaemonClient(transport: transport)
        await #expect(throws: DaemonClientError.rpc(code: -32001, message: "safety blocked")) {
            _ = try await client.txnHistory()
        }
    }

    @Test("Socket path resolution: explicit, CLEANTREE_SOCKET, then data dir")
    func socketResolution() {
        #expect(DaemonClient.resolveSocketPath(explicit: "/tmp/x.sock", environment: ["CLEANTREE_SOCKET": "/tmp/y.sock"]) == "/tmp/x.sock")
        #expect(DaemonClient.resolveSocketPath(explicit: nil, environment: ["CLEANTREE_SOCKET": "/tmp/y.sock"]) == "/tmp/y.sock")
        #expect(DaemonClient.resolveSocketPath(explicit: nil, environment: ["CLEANTREE_DATA_DIR": "/tmp/ct"]) == "/tmp/ct/cleantreed.sock")
        #expect(DaemonClient.resolveSocketPath(explicit: nil, environment: [:]).hasSuffix("/Library/Application Support/CleanTree/cleantreed.sock"))
    }

    @Test("Helper search covers the app bundle, sibling binary and workspace target dirs")
    func helperCandidates() {
        let candidates = DaemonHelperLocator.candidates(
            bundleURL: URL(fileURLWithPath: "/Applications/CleanTree.app"),
            executableURL: URL(fileURLWithPath: "/Applications/CleanTree.app/Contents/MacOS/CleanTree"),
            workingDirectory: "/Users/test/src/cleantree/apps/macos",
            environment: ["CLEANTREE_DAEMON_PATH": "/opt/cleantreed"]
        ).map(\.path)
        #expect(candidates.first == "/opt/cleantreed")
        #expect(candidates.contains("/Applications/CleanTree.app/Contents/Helpers/cleantreed"))
        #expect(candidates.contains("/Applications/CleanTree.app/Contents/MacOS/cleantreed"))
        #expect(candidates.contains("/Users/test/src/cleantree/target/release/cleantreed"))
        #expect(candidates.contains("/Users/test/src/cleantree/target/debug/cleantreed"))
        let release = candidates.firstIndex(of: "/Users/test/src/cleantree/target/release/cleantreed")!
        let debug = candidates.firstIndex(of: "/Users/test/src/cleantree/target/debug/cleantreed")!
        #expect(release < debug)
    }

    @Test("Connecting to a missing socket reports a connection failure")
    func missingSocket() async {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("ct-\(UUID().uuidString.prefix(8)).sock").path
        let client = DaemonClient(socketPath: path, autoSpawn: false, requestTimeout: 1)
        do {
            _ = try await client.ping()
            Issue.record("ping should fail without a daemon")
        } catch let error as DaemonClientError {
            #expect(error.isConnectionFailure)
        } catch {
            Issue.record("unexpected error \(error)")
        }
    }

    @Test("Unix socket transport skips notifications and matches the response id")
    func unixSocketRoundTrip() async throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("ct-\(UUID().uuidString.prefix(8)).sock").path
        let server = try LineServer(path: path) { requestLine in
            let request = try JSONSerialization.jsonObject(with: Data(requestLine.utf8)) as? [String: Any] ?? [:]
            let id = request["id"] as? Int ?? -1
            let notification = #"{"jsonrpc":"2.0","method":"scan.progress","params":{"job_id":"x","files_scanned":1,"dirs_scanned":1,"bytes_scanned":1}}"#
            let other = #"{"jsonrpc":"2.0","id":999,"result":{}}"#
            let ping = #"{"jsonrpc":"2.0","id":\#(id),"result":{"service":"cleantreed","version":"0.1.0","pid":4242,"socket_path":"\#(path)","uptime_secs":7}}"#
            return [notification, other, ping].joined(separator: "\n") + "\n"
        }
        defer { server.stop() }
        let client = DaemonClient(socketPath: path, autoSpawn: false, requestTimeout: 5)
        let ping = try await client.ping()
        #expect(ping.service == "cleantreed")
        #expect(ping.pid == 4242)
        #expect(ping.uptimeSecs == 7)
    }
}

/// Minimal one-shot AF_UNIX server for transport tests.
final class LineServer: @unchecked Sendable {
    private let fd: Int32
    private let path: String

    init(path: String, respond: @escaping @Sendable (String) throws -> String) throws {
        self.path = path
        unlink(path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            raw.copyBytes(from: bytes)
            raw[bytes.count] = 0
        }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 4) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        self.fd = fd
        Thread.detachNewThread {
            let client = accept(fd, nil, nil)
            guard client >= 0 else { return }
            defer { close(client) }
            var buffer = [UInt8](repeating: 0, count: 65_536)
            var received = Data()
            while !received.contains(UInt8(ascii: "\n")) {
                let count = read(client, &buffer, buffer.count)
                if count <= 0 { return }
                received.append(contentsOf: buffer[0..<count])
            }
            let line = String(decoding: received.prefix { $0 != UInt8(ascii: "\n") }, as: UTF8.self)
            guard let reply = try? respond(line) else { return }
            _ = reply.withCString { write(client, $0, strlen($0)) }
        }
    }

    func stop() {
        close(fd)
        unlink(path)
    }
}

// MARK: - VolumeLifecycleMonitor

@Suite("VolumeLifecycleMonitor")
@MainActor
struct VolumeLifecycleMonitorTests {
    @Test("Mount events update state and will-unmount fires once per attempt")
    func eventHandling() {
        let monitor = VolumeLifecycleMonitor()
        var mounted: [String] = []
        var willUnmount: [String] = []
        var unmounted: [String] = []
        monitor.onDidMount = { mounted.append($0) }
        monitor.onWillUnmount = { willUnmount.append($0) }
        monitor.onDidUnmount = { unmounted.append($0) }

        let start = Date()
        monitor.handle(VolumeEvent(kind: .didMount, mountPoint: "/Volumes/SSD", date: start))
        #expect(monitor.mountedVolumePaths.contains("/Volumes/SSD"))
        #expect(monitor.hasExternalVolumeMounted)

        // NSWorkspace and DiskArbitration both report the same unmount.
        monitor.handle(VolumeEvent(kind: .willUnmount, mountPoint: "/Volumes/SSD", date: start.addingTimeInterval(1)))
        monitor.handle(VolumeEvent(kind: .willUnmount, mountPoint: "/Volumes/SSD", date: start.addingTimeInterval(2)))
        monitor.handle(VolumeEvent(kind: .didUnmount, mountPoint: "/Volumes/SSD", date: start.addingTimeInterval(3)))
        #expect(!monitor.mountedVolumePaths.contains("/Volumes/SSD"))

        monitor.handle(VolumeEvent(kind: .didMount, mountPoint: "/Volumes/SSD", date: start.addingTimeInterval(4)))
        monitor.handle(VolumeEvent(kind: .willUnmount, mountPoint: "/Volumes/SSD", date: start.addingTimeInterval(5)))

        #expect(mounted == ["/Volumes/SSD", "/Volumes/SSD"])
        #expect(willUnmount == ["/Volumes/SSD", "/Volumes/SSD"])
        #expect(unmounted == ["/Volumes/SSD"])
        #expect(VolumeLifecycleMonitor.normalize("/Volumes/SSD/") == "/Volumes/SSD")
    }
}

// MARK: - Tree helpers

@Suite("Scan tree helpers")
struct TreeHelperTests {
    @Test("Virtual root, find, descendants, APFS delta and RFC 3339 dates")
    func helpers() {
        let leaf = Fixtures.node("/r/a/file.zip", bytes: 10, category: .archive, isDir: false)
        let a = Fixtures.node("/r/a", bytes: 10, children: [leaf])
        let b = Fixtures.node("/q/b", bytes: 5)
        let root = DirNode.virtualRoot(children: [a, b])
        #expect(root.physicalBytes == 15)
        #expect(root.find(path: "/r/a/file.zip")?.name == "file.zip")
        #expect(root.find(path: "/missing") == nil)
        #expect(root.descendants(maxDepth: 1).count == 2)
        #expect(root.descendants(maxDepth: 2).count == 3)
        #expect(leaf.modifiedDate != nil)
        #expect(leaf.createdDate != nil)
        #expect(DaemonDate.parse("garbage") == nil)

        let sparse = DirNode(
            path: "/s", name: "s", logicalBytes: 100, physicalBytes: 40, fileCount: 1, dirCount: 0,
            createdAt: nil, modifiedAt: nil, category: .media, children: [], badges: [], isDir: false,
            isSymlink: false, inode: 9, hardlinkCount: 2
        )
        #expect(sparse.apfsBlockDelta == -60)
    }
}

// MARK: - Live daemon integration (opt-in)

// MARK: - Onboarding, roots, cache & drill-down

enum OnboardingFixtures {
    static func dir(_ path: String, bytes: UInt64, files: UInt64 = 1, dirs: UInt64 = 0, children: [DirNode] = []) -> DirNode {
        DirNode(
            path: path, name: (path as NSString).lastPathComponent, logicalBytes: bytes, physicalBytes: bytes,
            fileCount: files, dirCount: dirs, createdAt: nil, modifiedAt: nil, category: .other,
            children: children, badges: [], isDir: true, isSymlink: false, inode: nil, hardlinkCount: nil
        )
    }

    static func file(_ path: String, bytes: UInt64) -> DirNode {
        DirNode(
            path: path, name: (path as NSString).lastPathComponent, logicalBytes: bytes, physicalBytes: bytes,
            fileCount: 1, dirCount: 0, createdAt: nil, modifiedAt: nil, category: .documents,
            children: [], badges: [], isDir: false, isSymlink: false, inode: nil, hardlinkCount: nil
        )
    }

    static func summary(id: String, roots: [DirNode], categories: [String: UInt64] = [:]) -> ScanSummary {
        ScanSummary(
            scanId: id, scannedAt: "2026-12-15T00:00:00Z", durationMs: 5, roots: roots,
            totalLogicalBytes: roots.reduce(0) { $0 + $1.logicalBytes },
            totalPhysicalBytes: roots.reduce(0) { $0 + $1.physicalBytes },
            totalFiles: roots.reduce(0) { $0 + $1.fileCount },
            totalDirs: roots.reduce(0) { $0 + $1.dirCount + 1 },
            categoryTotals: categories
        )
    }

    static func completedStatus(roots: [String]) -> ScanStatus {
        ScanStatus(
            jobId: "job-\(roots.joined())", state: .completed, roots: roots, filesScanned: 3, dirsScanned: 2,
            bytesScanned: 300, currentPath: nil, startedAt: "2026-12-15T00:00:00Z",
            finishedAt: "2026-12-15T00:00:01Z", error: nil
        )
    }

    /// `/w` (truncated child `/w/deep`) plus `/w/a.txt`.
    static func shallowTree() -> DirNode {
        dir("/w", bytes: 1_000, files: 5, dirs: 2, children: [
            dir("/w/deep", bytes: 900, files: 4, dirs: 1),
            file("/w/a.txt", bytes: 100),
        ])
    }

    static func deepScan() -> DirNode {
        dir("/w/deep", bytes: 900, files: 4, dirs: 1, children: [
            dir("/w/deep/inner", bytes: 600, files: 3, dirs: 0, children: [
                file("/w/deep/inner/x.bin", bytes: 600),
            ]),
            file("/w/deep/y.bin", bytes: 300),
        ])
    }
}

@Suite("Onboarding, pinned roots, cache & drill-down")
@MainActor
struct OnboardingStateTests {
    @Test("Default scan roots prefer ~/Personal, ~/Projects, ~/Developer and fall back to home")
    func defaultRoots() {
        let home = "/Users/test"
        let some: Set<String> = ["/Users/test/Developer", "/Users/test/Personal"]
        #expect(AppState.defaultScanRoots(home: home) { some.contains($0) } == ["/Users/test/Personal", "/Users/test/Developer"])
        #expect(AppState.defaultScanRoots(home: home) { _ in false } == [home])
        #expect(AppState.defaultScanRoots(home: home) { _ in true }
                == ["/Users/test/Personal", "/Users/test/Projects", "/Users/test/Developer"])
        #expect(AppState.detectedWorkspaceFolders(home: home) { _ in false }.isEmpty)
    }

    @Test("Pinned roots seed from workspace folders, pin/unpin normalizes and persists")
    func pinnedRootsPersist() {
        let store = TestDefaults()
        func make() -> AppState {
            AppState(
                daemon: DaemonClient(transport: MockDaemonTransport { _, _ in "{}" }),
                power: PowerManager(provider: MockPowerAssertionProvider(), defaults: nil, schedulesTimers: false, observesTermination: false),
                volumeMonitor: VolumeLifecycleMonitor(),
                themeManager: ThemeManager(defaults: store.defaults),
                fileOpener: FileOpenHelper(defaults: store.defaults, workspace: MockWorkspace()),
                defaults: store.defaults,
                homeDirectory: "/Users/test",
                workspaceProbe: { $0 == "/Users/test/Projects" }
            )
        }
        let state = make()
        #expect(state.selectedScanRoots == ["/Users/test/Projects"])
        #expect(state.pinnedRoots == ["/Users/test/Projects"])
        #expect(state.isRootPinned("/Users/test/Projects/"))

        state.pinRoot("/Volumes/SSD/")
        state.pinRoot("/Volumes/SSD")
        #expect(state.pinnedRoots == ["/Users/test/Projects", "/Volumes/SSD"])
        state.unpinRoot("/Users/test/Projects")
        #expect(!state.isRootPinned("/Users/test/Projects"))

        // A relaunch keeps the user's list instead of re-seeding.
        let relaunched = make()
        #expect(relaunched.pinnedRoots == ["/Volumes/SSD"])

        // No workspace folders: roots fall back to home and nothing is pinned.
        let empty = TestDefaults()
        let bare = AppState(
            daemon: DaemonClient(transport: MockDaemonTransport { _, _ in "{}" }),
            power: PowerManager(provider: MockPowerAssertionProvider(), defaults: nil, schedulesTimers: false, observesTermination: false),
            themeManager: ThemeManager(defaults: empty.defaults),
            fileOpener: FileOpenHelper(defaults: empty.defaults, workspace: MockWorkspace()),
            defaults: empty.defaults,
            homeDirectory: "/Users/bare",
            workspaceProbe: { _ in false }
        )
        #expect(bare.selectedScanRoots == ["/Users/bare"])
        #expect(bare.pinnedRoots.isEmpty)
    }

    @Test("Setup wizard auto-prompts only on first launch with nothing cached, and completion persists")
    func setupPrompt() {
        let store = TestDefaults()
        let (state, _, _, _) = makeAppState(defaults: store)
        #expect(!state.setupCompleted)
        #expect(!state.isSetupWizardPresented, "init must never present the wizard")

        state.activeScanSummary = OnboardingFixtures.summary(id: "cached", roots: [OnboardingFixtures.shallowTree()])
        state.autoPromptSetupIfNeeded()
        #expect(!state.isSetupWizardPresented, "a cached scan skips the wizard")

        state.activeScanSummary = nil
        state.autoPromptSetupIfNeeded()
        #expect(state.isSetupWizardPresented)
        state.completeSetup()
        #expect(state.setupCompleted)
        #expect(!state.isSetupWizardPresented)

        let (relaunched, _, _, _) = makeAppState(defaults: store)
        #expect(relaunched.setupCompleted)
        relaunched.autoPromptSetupIfNeeded()
        #expect(!relaunched.isSetupWizardPresented)
        relaunched.presentSetupWizard()
        #expect(relaunched.isSetupWizardPresented)
    }

    @Test("CacheStatus and ScanSummary decode with and without the new keys")
    func backwardCompatibleDecoding() throws {
        let empty = try JSONDecoder().decode(CacheStatus.self, from: Data("{}".utf8))
        #expect(empty == CacheStatus())
        #expect(!empty.supportsIncrementalRefresh)

        let full = try JSONDecoder().decode(CacheStatus.self, from: Data("""
        {"last_scan_id":"s1","last_scan_at":"2026-12-15T00:00:00Z","cached_roots":["/a"],
         "dirty_paths":["/a/b/c"],"watched_roots":["/a","/b"],"has_cached_git":true,
         "has_cached_dupes":true,"hash_cache_entries":42}
        """.utf8))
        #expect(full.lastScanId == "s1")
        #expect(full.watchedRoots == ["/a", "/b"])
        #expect(full.cleanWatchedRoots == ["/b"])
        #expect(full.hasCachedGit && full.hasCachedDupes)
        #expect(full.hashCacheEntries == 42)
        #expect(full.supportsIncrementalRefresh)
        #expect(try JSONDecoder().decode(CacheStatus.self, from: JSONEncoder().encode(full)) == full)

        let legacy = """
        {"scan_id":"s","scanned_at":"t","duration_ms":1,"roots":[],"total_logical_bytes":0,
         "total_physical_bytes":0,"total_files":0,"total_dirs":0,"apfs_snapshots":[],
         "video_projects":[],"category_totals":{},"warnings":[]}
        """
        let old = try JSONDecoder().decode(ScanSummary.self, from: Data(legacy.utf8))
        #expect(!old.incrementalUsed)
        #expect(old.rescannedSubtrees == 0)

        let withKeys = legacy.replacingOccurrences(of: #""warnings":[]"#, with: #""warnings":[],"incremental_used":true,"rescanned_subtrees":3"#)
        let incremental = try JSONDecoder().decode(ScanSummary.self, from: Data(withKeys.utf8))
        #expect(incremental.incrementalUsed)
        #expect(incremental.rescannedSubtrees == 3)
        let encoded = String(decoding: try JSONEncoder().encode(incremental), as: UTF8.self)
        #expect(encoded.contains(#""incremental_used":true"#))
        #expect(encoded.contains(#""rescanned_subtrees":3"#))

        // ScanRequest: `incremental` defaults to false, is sent on the wire, and old JSON decodes.
        let request = ScanRequest(roots: ["/a"], maxDepth: 6, incremental: true)
        #expect(String(decoding: try JSONEncoder().encode(request), as: UTF8.self).contains(#""incremental":true"#))
        #expect(!ScanRequest(roots: ["/a"]).incremental)
        let oldRequest = try JSONDecoder().decode(ScanRequest.self, from: Data(#"{"roots":["/a"],"include_hidden":true,"detect_video":true,"detect_apfs_snapshots":false}"#.utf8))
        #expect(!oldRequest.incremental)
        #expect(oldRequest.maxDepth == nil)
    }

    @Test("Latest-result RPCs map JSON null to nil and decode cached reports")
    func latestRPCs() async throws {
        let summary = OnboardingFixtures.summary(id: "cached", roots: [OnboardingFixtures.shallowTree()])
        let transport = MockDaemonTransport { method, params in
            switch method {
            case RpcMethod.scanLatest:
                let object = try JSONSerialization.jsonObject(with: params) as? [String: Any]
                return object?["roots"] == nil ? json(summary) : "null"
            case RpcMethod.gitLatest, RpcMethod.dupesLatest:
                return "null"
            case RpcMethod.cacheStatus:
                return #"{"last_scan_id":"cached","watched_roots":["/w"]}"#
            default:
                return "{}"
            }
        }
        let client = DaemonClient(transport: transport)
        #expect(try await client.scanLatest() == summary)
        #expect(try await client.scanLatest(roots: ["/elsewhere"]) == nil)
        #expect(try await client.gitLatest() == nil)
        #expect(try await client.dupesLatest() == nil)
        #expect(try await client.cacheStatus().lastScanId == "cached")
        #expect(transport.requests[1].line.contains("elsewhere"))
        #expect(!transport.requests[0].line.contains("roots"), "nil roots are omitted")

        // RPC errors still throw.
        let failing = DaemonClient(transport: MockDaemonTransport { _, _ in
            throw MockDaemonTransport.RPCFailure(code: -32601, message: "method not found")
        })
        await #expect(throws: DaemonClientError.rpc(code: -32601, message: "method not found")) {
            _ = try await failing.gitLatest()
        }
    }

    @Test("Cached results load on startup and older daemons are ignored")
    func cachedStartup() async {
        let summary = OnboardingFixtures.summary(id: "cached", roots: [OnboardingFixtures.shallowTree()])
        let (state, _, _, _) = makeAppState { method, _ in
            switch method {
            case RpcMethod.scanLatest: return json(summary)
            case RpcMethod.gitLatest: return json(Fixtures.gitReport())
            case RpcMethod.dupesLatest: return "null"
            case RpcMethod.cacheStatus: return #"{"last_scan_id":"cached","watched_roots":["/w"]}"#
            default: return "{}"
            }
        }
        await state.loadCachedResults()
        #expect(state.activeScanSummary?.scanId == "cached")
        #expect(state.gitReport == Fixtures.gitReport())
        #expect(state.dupesReport == nil)
        #expect(state.cacheStatus?.supportsIncrementalRefresh == true)
        #expect(state.lastError == nil)

        // A daemon that answers `{}` for unknown methods leaves the state untouched.
        let (legacy, _, _, _) = makeAppState()
        await legacy.loadCachedResults()
        #expect(legacy.activeScanSummary == nil)
        #expect(legacy.gitReport == nil)
        #expect(legacy.dupesReport == nil)
        #expect(legacy.lastError == nil)
    }

    @Test("Git discovery defaults to the daemon's smart roots; duplicates scope to custom roots at 4 KiB")
    func scopedDiscovery() async throws {
        let (state, transport, _, _) = makeAppState { method, _ in
            switch method {
            case RpcMethod.gitDiscover: return json(Fixtures.gitReport())
            case RpcMethod.dupesAnalyze: return json(Fixtures.dupesReport())
            default: return "{}"
            }
        }
        state.selectedScanRoots = ["/Users/test/Projects"]
        await state.refreshGit()
        #expect(state.gitScopeRoots == nil)
        let gitParams = try #require(transport.requests.last?.line)
        #expect(gitParams.contains(#""roots":[]"#))

        await state.refreshGit(roots: ["/Users/test/Personal/"])
        #expect(state.gitScopeRoots == ["/Users/test/Personal"])

        await state.refreshDuplicates()
        #expect(state.dupesScopeRoots == ["/Users/test/Projects"])
        let dupesLine = try #require(transport.requests.last?.line)
        #expect(dupesLine.contains(#""min_file_size_bytes":4096"#))

        await state.refreshDuplicates(roots: ["/Volumes/SSD"])
        #expect(state.dupesScopeRoots == ["/Volumes/SSD"])
        #expect(transport.requests.last?.line.contains("SSD") == true)
    }

    @Test("Truncation, grafting and appending scan trees keep totals exact")
    func scanTreeMerge() throws {
        let shallow = OnboardingFixtures.shallowTree()
        let truncated = try #require(shallow.find(path: "/w/deep"))
        #expect(truncated.isTruncated)
        #expect(!shallow.isTruncated)
        #expect(!OnboardingFixtures.file("/w/a.txt", bytes: 1).isTruncated)
        #expect(!OnboardingFixtures.dir("/empty", bytes: 0, files: 0, dirs: 0).isTruncated)
        #expect(shallow.deepestAncestor(of: "/w/deep/inner/x.bin")?.path == "/w/deep")
        #expect(shallow.deepestAncestor(of: "/elsewhere") == nil)

        let existing = OnboardingFixtures.summary(id: "base", roots: [shallow], categories: ["other": 1_000])
        let grafted = ScanTreeMerge.merge(OnboardingFixtures.summary(id: "deep", roots: [OnboardingFixtures.deepScan()]), into: existing)
        #expect(grafted.scanId == "deep")
        #expect(grafted.roots.count == 1)
        #expect(grafted.roots[0].find(path: "/w/deep/inner/x.bin") != nil)
        #expect(grafted.totalPhysicalBytes == 1_000, "grafting must not double count")
        #expect(grafted.categoryTotals == ["other": 1_000])

        let other = OnboardingFixtures.dir("/Volumes/SSD", bytes: 4_000, files: 2, dirs: 0, children: [
            OnboardingFixtures.file("/Volumes/SSD/movie.mov", bytes: 4_000),
        ])
        let appended = ScanTreeMerge.merge(OnboardingFixtures.summary(id: "ssd", roots: [other], categories: ["media": 4_000]), into: grafted)
        #expect(appended.roots.map(\.path) == ["/w", "/Volumes/SSD"])
        #expect(appended.totalPhysicalBytes == 5_000)
        #expect(appended.categoryTotals == ["other": 1_000, "media": 4_000])

        // A new root above an existing one replaces it instead of double counting.
        let parent = OnboardingFixtures.dir("/", bytes: 9_000, files: 9, dirs: 3, children: [shallow])
        let replaced = ScanTreeMerge.merge(OnboardingFixtures.summary(id: "all", roots: [parent]), into: OnboardingFixtures.summary(id: "w", roots: [shallow]))
        #expect(replaced.roots.map(\.path) == ["/"])
        #expect(replaced.totalPhysicalBytes == 9_000)

        #expect(ScanTreeMerge.merge(existing, into: nil) == existing)
    }

    @Test("Focus scans only when needed and drill-down grafts truncated folders")
    func focusAndDrill() async throws {
        let base = OnboardingFixtures.summary(id: "base", roots: [OnboardingFixtures.shallowTree()])
        let (state, transport, _, _) = makeAppState { method, params in
            switch method {
            case RpcMethod.scanStart:
                let request = try JSONDecoder().decode(ScanRequest.self, from: params)
                return json(OnboardingFixtures.completedStatus(roots: request.roots))
            case RpcMethod.scanResult:
                let object = try JSONSerialization.jsonObject(with: params) as? [String: Any]
                let job = object?["job_id"] as? String ?? ""
                if job.contains("/Volumes/SSD") {
                    return json(OnboardingFixtures.summary(id: "ssd", roots: [
                        OnboardingFixtures.dir("/Volumes/SSD", bytes: 10, files: 1, dirs: 0, children: [
                            OnboardingFixtures.file("/Volumes/SSD/f", bytes: 10),
                        ]),
                    ]))
                }
                return json(OnboardingFixtures.summary(id: "deep-\(UUID().uuidString)", roots: [OnboardingFixtures.deepScan()]))
            default:
                return "{}"
            }
        }
        state.activeScanSummary = base

        // Present and complete: no scan, just a request to drill.
        await state.focusAndScanRoot("/w")
        #expect(state.selectedSection == .explorer)
        #expect(state.requestedExplorerPath == "/w")
        #expect(!transport.methods.contains(RpcMethod.scanStart))

        // Truncated: targeted scan, grafted into the tree.
        state.requestedExplorerPath = nil
        state.selectedSection = .overview
        await state.focusAndScanRoot("/w/deep", switchToExplorer: false)
        #expect(state.selectedSection == .overview)
        #expect(state.requestedExplorerPath == "/w/deep")
        #expect(state.activeScanSummary?.roots.first?.find(path: "/w/deep/inner") != nil)
        let focusRequest = try #require(transport.requests.first { $0.method == RpcMethod.scanStart }?.line)
        #expect(focusRequest.contains(#""max_depth":6"#))
        #expect(focusRequest.contains(#""incremental":false"#))

        // Outside every root: scanned and appended as a new root.
        await state.focusAndScanRoot("/Volumes/SSD")
        #expect(state.activeScanSummary?.roots.map(\.path) == ["/w", "/Volumes/SSD"])
        #expect(state.requestedExplorerPath == "/Volumes/SSD")

        // Drill-down scan of a truncated folder.
        state.activeScanSummary = base
        let node = await state.scanSubfolderForDrillDown("/w/deep")
        #expect(node?.children.isEmpty == false)
        #expect(state.requestedExplorerPath == "/w/deep")
        #expect(state.activeScanSummary?.totalPhysicalBytes == 1_000)
        let drillRequest = try #require(transport.requests.last { $0.method == RpcMethod.scanStart }?.line)
        #expect(drillRequest.contains(#""max_depth":5"#))
        #expect(!state.isScanning)
    }

    @Test("Scan requests send incremental and max depth; Full Rescan disables incremental")
    func scanModes() async throws {
        let (state, transport, _, _) = makeAppState { method, params in
            switch method {
            case RpcMethod.scanStart:
                let request = try JSONDecoder().decode(ScanRequest.self, from: params)
                return json(OnboardingFixtures.completedStatus(roots: request.roots))
            case RpcMethod.scanResult:
                var summary = OnboardingFixtures.summary(id: UUID().uuidString, roots: [OnboardingFixtures.shallowTree()])
                summary = ScanSummary(
                    scanId: summary.scanId, scannedAt: summary.scannedAt, durationMs: 1, roots: summary.roots,
                    totalLogicalBytes: 1, totalPhysicalBytes: 1, totalFiles: 1, totalDirs: 1,
                    incrementalUsed: true, rescannedSubtrees: 2
                )
                return json(summary)
            default:
                return "{}"
            }
        }
        state.selectedScanRoots = ["/w"]
        await state.runScan(analyze: false)
        let smart = try #require(transport.requests.first { $0.method == RpcMethod.scanStart }?.line)
        #expect(smart.contains(#""incremental":true"#))
        #expect(smart.contains(#""max_depth":6"#))
        #expect(state.statusMessage?.contains("Smart Refresh re-scanned 2 changed folders") == true)
        #expect(state.activeScanSummary?.incrementalUsed == true)

        await state.runFullScan()
        let full = try #require(transport.requests.last { $0.method == RpcMethod.scanStart }?.line)
        #expect(full.contains(#""incremental":false"#))
        #expect(transport.methods.contains(RpcMethod.cacheStatus))
    }
}

/// Runs against a real `cleantreed` when `CLEANTREE_INTEGRATION=1`. The client auto-spawns the
/// helper (found in the workspace `target/{release,debug}`) with an isolated socket and data dir.
///
///     cargo build -p cleantree-daemon --bin cleantreed
///     CLEANTREE_INTEGRATION=1 swift test --filter Integration
@Suite("cleantreed Integration", .enabled(if: ProcessInfo.processInfo.environment["CLEANTREE_INTEGRATION"] == "1"))
struct DaemonIntegrationTests {
    @Test("Typed client, auto-spawn and AppState against a live daemon")
    @MainActor
    func liveDaemon() async throws {
        #expect(DaemonHelperLocator.locate() != nil, "build cleantreed first")
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ct-it-\(UUID().uuidString.prefix(6))")
        let data = base.appendingPathComponent("data")
        let corpus = base.appendingPathComponent("corpus")
        try FileManager.default.createDirectory(at: corpus, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let payload = Data(repeating: 0x5A, count: 64 * 1024)
        try payload.write(to: corpus.appendingPathComponent("one.bin"))
        try payload.write(to: corpus.appendingPathComponent("two.bin"))
        try Data("notes".utf8).write(to: corpus.appendingPathComponent("notes.txt"))
        let root = corpus.resolvingSymlinksInPath().path

        let client = DaemonClient(socketPath: base.appendingPathComponent("d.sock").path, dataDirectory: data.path, autoSpawn: true, requestTimeout: 30)
        do {
            try await exercise(client, root: root)
        } catch {
            await client.terminateSpawnedHelper()
            throw error
        }
        await client.terminateSpawnedHelper()
        #expect(await !client.didSpawnHelper)
    }

    @MainActor
    private func exercise(_ client: DaemonClient, root: String) async throws {
        let ping = try await client.ping()
        #expect(ping.service == "cleantreed")
        #expect(await client.didSpawnHelper)

        // Embedded themes must match the daemon's built-ins exactly.
        let themes = try await client.themesList()
        #expect(themes.first { $0.id == "clean" } == BuiltInThemes.clean)
        #expect(themes.first { $0.id == "orchard" } == BuiltInThemes.orchard)

        #expect(try await client.profileSet(.mediaMarketing) == .mediaMarketing)
        #expect(try await client.profileGet() == .mediaMarketing)
        _ = try await client.volumesList()
        #expect(try await client.systemMemory().totalRamBytes > 0)
        _ = try await client.daemonJobs()
        _ = try await client.daemonAlerts()
        _ = try await client.txnHistory()
        _ = try await client.listParked()
        _ = try await client.systemLocks(mountPoint: root)
        #expect(try await client.gitDiscover(GitDiscoverRequest(roots: [root])).families.isEmpty)

        var status = try await client.scanStart(ScanRequest(roots: [root]))
        while status.state == .queued || status.state == .running {
            try await Task.sleep(for: .milliseconds(100))
            status = try await client.scanStatus(jobId: status.jobId)
        }
        #expect(status.state == .completed)
        let summary = try await client.scanResult(jobId: status.jobId)
        #expect(summary.totalFiles >= 3)

        let dupes = try await client.dupesAnalyze(DupesAnalyzeRequest(roots: [root]))
        #expect(dupes.orphanDuplicates.count == 1)

        let item = CollectorItem(action: .moveToTrash, sourcePath: root + "/notes.txt", estimatedBytes: 5, label: "notes")
        let plan = try await client.txnDryRun(items: [item])
        #expect(plan.operations.map(\.itemId) == [item.id])

        await #expect(throws: DaemonClientError.self) {
            _ = try await client.scanResult(jobId: "missing")
        }

        // AppState end to end: scan, analyze, persona-ranked wins.
        let store = TestDefaults()
        let state = AppState(
            daemon: client,
            power: PowerManager(provider: MockPowerAssertionProvider(), defaults: nil, schedulesTimers: false, observesTermination: false),
            volumeMonitor: VolumeLifecycleMonitor(),
            themeManager: ThemeManager(defaults: store.defaults),
            fileOpener: FileOpenHelper(defaults: store.defaults, workspace: MockWorkspace()),
            defaults: store.defaults
        )
        await state.refreshAll()
        #expect(state.isDaemonConnected)
        #expect(state.workerProfile == .mediaMarketing)
        state.selectedScanRoots = [root]
        await state.runScan()
        #expect(state.activeScanSummary != nil)
        #expect(state.dupesReport?.orphanDuplicates.count == 1)
        #expect(state.topSafeWins.contains { $0.kind == .exactDuplicates })
        #expect(!state.isScanning && !state.isAnalyzing)
    }
}
