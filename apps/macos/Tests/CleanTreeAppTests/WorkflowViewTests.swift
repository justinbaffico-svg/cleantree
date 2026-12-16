import Foundation
import Testing
@testable import CleanTreeApp
@testable import CleanTreeKit

@Suite("Phase 2B Workflow Views & Agent Handoff")
struct WorkflowViewTests {

    // MARK: - Fixtures

    private func makeHandoffCommands(
        catchUp: String = "git fetch origin && git rebase origin/main",
        push: String = "git push -u origin HEAD",
        prune: String = "git worktree remove /tmp/repo-wt",
        prompt: String = ""
    ) -> HandoffCommands {
        HandoffCommands(
            catchUpMainCli: catchUp,
            pushBranchCli: push,
            safePruneCli: prune,
            agentPrompt: prompt
        )
    }

    private func makeWorktree(
        path: String,
        isMain: Bool = false,
        agentSource: String? = nil,
        branch: String? = "main",
        isDirty: Bool = false,
        uncommitted: UInt32 = 0,
        aheadMain: UInt32 = 0,
        behindMain: UInt32 = 0,
        aheadOrigin: UInt32 = 0,
        behindOrigin: UInt32 = 0,
        prNumber: UInt64? = nil,
        prState: String? = nil,
        logicalBytes: UInt64 = 100_000_000,
        verdict: WorktreeVerdict = .activeMain
    ) -> WorktreeInfo {
        WorktreeInfo(
            path: path,
            isMain: isMain,
            isAgentWorktree: agentSource != nil,
            agentSource: agentSource,
            branch: branch,
            headSha: "abcdef123456",
            isDirty: isDirty,
            uncommittedCount: uncommitted,
            aheadOfMain: aheadMain,
            behindOfMain: behindMain,
            aheadOfOrigin: aheadOrigin,
            behindOfOrigin: behindOrigin,
            hasGithubRemote: true,
            githubPrNumber: prNumber,
            githubPrState: prState,
            githubPrUrl: nil,
            logicalBytes: logicalBytes,
            physicalBytes: logicalBytes,
            regenerableBytes: 12_000_000,
            lastCommitAt: "2026-12-15T10:00:00Z",
            lastModifiedAt: "2026-12-15T11:00:00Z",
            verdict: verdict,
            verdictReason: "Summary for \(verdict.rawValue)",
            handoffCommands: makeHandoffCommands()
        )
    }

    private func makeVolume(
        mountPoint: String,
        name: String,
        fsType: FileSystemType,
        fsRawName: String,
        totalBytes: UInt64 = 4_000_000_000_000,
        usedBytes: UInt64 = 1_500_000_000_000,
        freeBytes: UInt64 = 2_500_000_000_000,
        isInternal: Bool = false,
        role: VolumeRole = .activeProjects,
        appleDoubleCount: UInt64? = nil
    ) -> VolumeInfo {
        let isApfs = fsType == .apfs
        return VolumeInfo(
            mountPoint: mountPoint,
            name: name,
            deviceNode: "/dev/disk4s1",
            fsType: fsType,
            fsRawName: fsRawName,
            totalBytes: totalBytes,
            usedBytes: usedBytes,
            freeBytes: freeBytes,
            purgeableBytes: nil,
            isInternal: isInternal,
            isRemovable: !isInternal,
            supportsClonefile: isApfs,
            supportsSymlinks: fsType != .exfat,
            supportsHardlinks: fsType != .exfat,
            supportsPosixPerms: fsType != .exfat,
            role: role,
            warnings: fsType == .exfat ? ["ExFAT creates ._ AppleDouble files"] : [],
            recommendedUses: isApfs ? ["Git worktrees", "Active projects"] : ["Cross-platform transfer"],
            appleDoubleCount: appleDoubleCount
        )
    }

    // MARK: - 1. AgentHandoff Tests

    @Test("AgentHandoff shell quoting and terminal command composition handle spaces and apostrophes")
    func agentHandoffCommandGeneration() {
        #expect(AgentHandoff.shellQuoted("/Volumes/Justin's SSD/my repo") == "'/Volumes/Justin'\\''s SSD/my repo'")
        #expect(AgentHandoff.appleScriptEscaped("echo \"hi\\there\"") == "echo \\\"hi\\\\there\\\"")

        let cmd = AgentHandoff.buildTerminalCommand(
            repoPath: "/Volumes/justin-ssd-4tb/Projects/CleanTree",
            command: "git status -sb"
        )
        #expect(cmd == "cd '/Volumes/justin-ssd-4tb/Projects/CleanTree' && git status -sb")

        let alreadyCd = AgentHandoff.buildTerminalCommand(
            repoPath: "/tmp/repo",
            command: "cd /tmp/repo && git pull"
        )
        #expect(alreadyCd == "cd /tmp/repo && git pull")

        let claudeCli = AgentHandoff.buildCliLaunchCommand(
            target: .claudeCode,
            repoPath: "/tmp/my app",
            prompt: "review"
        )
        #expect(claudeCli == "cd '/tmp/my app' && claude")
    }

    @Test("AgentHandoff builds guided prompts and returns non-failing dry-run outcomes")
    @MainActor
    func agentHandoffPromptsAndOutcome() {
        let wt = makeWorktree(
            path: "/Users/justin/.t3/worktrees/app/feat-sync",
            isMain: false,
            agentSource: "t3",
            branch: "feat/sync",
            isDirty: true,
            uncommitted: 3,
            behindMain: 4,
            aheadOrigin: 2,
            verdict: .dirtyUncommitted
        )

        let catchUp = AgentHandoff.buildCatchUpPrompt(repoName: "grocery-list-app", worktree: wt)
        #expect(catchUp.contains("grocery-list-app"))
        #expect(catchUp.contains("3 uncommitted"))
        #expect(catchUp.contains("2 commit(s) unpushed"))

        let guided = AgentHandoff.buildAgentPrompt(
            target: .t3Code,
            repoPath: "/tmp/repo",
            prompt: "Check branch sync"
        )
        #expect(guided.contains("/tmp/repo"))
        #expect(guided.contains("T3 Code"))
        #expect(guided.contains("Check branch sync"))

        let outcome = AgentHandoff.handoffToAgent(
            .codex,
            repoPath: "/tmp/repo",
            prompt: "Inspect status",
            dryRun: true
        )
        #expect(outcome.target == .codex)
        #expect(outcome.launched == false)
        #expect(outcome.commandOrPrompt.contains("Inspect status"))
        #expect(outcome.message.contains("Codex"))
    }

    @Test("WorkflowThemeDefaults resolves SF symbols and built-in theme copy")
    func themeDefaultsAndIcons() {
        #expect(WorkflowThemeDefaults.sfSymbolName(from: "sf:fork.knife.circle.fill", fallback: "doc") == "fork.knife.circle.fill")
        #expect(WorkflowThemeDefaults.sfSymbolName(from: "sf:", fallback: "folder") == "folder")
        #expect(WorkflowThemeDefaults.orchardThemePack.copy.collectorTitle == "Leaf Basket")
        #expect(WorkflowThemeDefaults.cleanThemePack.copy.collectorTitle == "Review Queue")
        #expect(WorkflowThemeDefaults.orchardThemePack.copy.verbForkit == "ForkIt onto a Drive")
        #expect(WorkflowThemeDefaults.cleanThemePack.copy.verbForkit == "Clone from GitHub")
    }

    // MARK: - 2. GitCommandCenterView Logic Tests

    @Test("GitCommandCenterLogic sorts worktrees by verdict priority then logical bytes")
    func gitWorktreeVerdictSorting() {
        let pruneSmall = makeWorktree(path: "/wt/prune-small", branch: "old-1", logicalBytes: 50_000, verdict: .safeToPrune)
        let pruneBig = makeWorktree(path: "/wt/prune-big", branch: "old-2", logicalBytes: 900_000, verdict: .safeToPrune)
        let pushFirst = makeWorktree(path: "/wt/push", branch: "feat/a", aheadOrigin: 2, logicalBytes: 200_000, verdict: .pushFirst)
        let dirty = makeWorktree(path: "/wt/dirty", branch: "feat/wip", isDirty: true, uncommitted: 4, logicalBytes: 150_000, verdict: .dirtyUncommitted)
        let main = makeWorktree(path: "/repo/main", isMain: true, branch: "main", logicalBytes: 400_000, verdict: .activeMain)

        let sorted = GitCommandCenterLogic.sortedWorktrees([pruneSmall, pushFirst, pruneBig, dirty, main])
        #expect(sorted.map(\.path) == [
            "/repo/main",
            "/wt/dirty",
            "/wt/push",
            "/wt/prune-big",
            "/wt/prune-small"
        ])
    }

    @Test("GitCommandCenterLogic formats beginner-friendly sync pills, agent badges, duplicate clones, and profile hygiene")
    func gitSyncPillsDuplicatesAndHygiene() {
        let wt = makeWorktree(
            path: "/wt/claude-1",
            isMain: false,
            agentSource: "claude-code",
            branch: "feat/polish",
            isDirty: true,
            uncommitted: 1,
            aheadMain: 3,
            behindMain: 2,
            aheadOrigin: 2,
            behindOrigin: 0,
            prNumber: 42,
            prState: "open",
            verdict: .dirtyUncommitted
        )

        #expect(GitCommandCenterLogic.agentBadgeLabel(wt.agentSource) == "Claude")
        #expect(GitCommandCenterLogic.agentBadgeLabel("t3-code") == "T3")
        #expect(GitCommandCenterLogic.agentBadgeLabel("codex") == "Codex")
        #expect(GitCommandCenterLogic.agentBadgeLabel("cursor") == "Cursor")

        let pills = GitCommandCenterLogic.syncPillTexts(for: wt)
        #expect(pills.contains("1 uncommitted"))
        #expect(pills.contains("2 unpushed to GitHub"))
        #expect(pills.contains("3 ahead of main"))
        #expect(pills.contains("2 behind main"))
        #expect(pills.contains("PR #42 (OPEN)"))

        let family = RepoFamily(
            canonicalId: "github.com/justin/grocery-list-app",
            displayName: "grocery-list-app",
            remoteUrl: "https://github.com/justin/grocery-list-app.git",
            rootCommitSha: "0123456789",
            defaultBranch: "main",
            totalLogicalBytes: 500_000_000,
            totalPhysicalBytes: 400_000_000,
            duplicateClonePaths: ["/Users/justin/grocery-list-app-recovery-2026"],
            worktrees: [wt]
        )
        #expect(GitCommandCenterLogic.hasDuplicateClones(family) == true)
        #expect(GitCommandCenterLogic.filteredFamilies([family], filter: .duplicateClones, query: "").count == 1)

        let hygiene = GitHygieneRecommendation(
            repoPath: "/Users/justin/Notes",
            profile: .knowledgeWorker,
            heavyBinaryBytes: 400_000_000,
            heavyBinaryPaths: ["/Users/justin/Notes/clip.mov", "/Users/justin/Notes/photo.jpg"],
            suggestedGitignoreEntries: ["*.mov", "*.jpg", "media-offload/"],
            suggestedMediaOffloadDir: "/Users/justin/Notes-media",
            summary: "Knowledge Worker: 381 MB of photos/videos detected in Git repo."
        )
        let offloadItems = GitCommandCenterLogic.mediaOffloadCollectorItems(for: hygiene)
        #expect(offloadItems.count == 2)
        #expect(offloadItems[0].action == .verifiedMove)
        #expect(offloadItems[0].destinationPath == "/Users/justin/Notes-media/clip.mov")
        #expect(GitCommandCenterLogic.profileHygieneHeadline(for: .knowledgeWorker, recommendation: hygiene).contains("381 MB"))
    }

    // MARK: - 3. ForkItSheetView Logic Tests

    @Test("ForkItLogic normalizes URLs and flags ExFAT warnings")
    func forkItUrlValidationAndExfatWarnings() {
        #expect(ForkItLogic.normalizeRepoUrlPreview("octocat/Hello-World") == "https://github.com/octocat/Hello-World.git")
        #expect(ForkItLogic.normalizeRepoUrlPreview("https://github.com/octocat/Hello-World") == "https://github.com/octocat/Hello-World.git")
        #expect(ForkItLogic.normalizeRepoUrlPreview("git@github.com:octocat/Hello-World.git") == "https://github.com/octocat/Hello-World.git")
        #expect(ForkItLogic.normalizeRepoUrlPreview("not a valid url") == nil)
        #expect(ForkItLogic.isFormValid(repoUrl: "octocat/Hello-World", targetParentDir: "/Volumes/justin-ssd-4tb/Projects") == true)
        #expect(ForkItLogic.isFormValid(repoUrl: "bad", targetParentDir: "/Volumes/justin-ssd-4tb/Projects") == false)

        let exfatVol = makeVolume(mountPoint: "/Volumes/SSD-Justin", name: "SSD-Justin", fsType: .exfat, fsRawName: "exfat")
        let apfsVol = makeVolume(mountPoint: "/Volumes/justin-ssd-4tb", name: "justin-ssd-4tb", fsType: .apfs, fsRawName: "apfs")

        let exfatWarnings = ForkItLogic.exfatWarnings(for: exfatVol, createLocalSymlink: true)
        #expect(exfatWarnings.count >= 2)
        #expect(exfatWarnings.joined(separator: " ").contains("ExFAT"))

        let apfsWarnings = ForkItLogic.exfatWarnings(for: apfsVol, createLocalSymlink: true)
        #expect(apfsWarnings.isEmpty)

        let kwGitignore = ForkItLogic.gitignorePreview(for: .knowledgeWorker)
        #expect(kwGitignore.contains("*.heic"))
        #expect(kwGitignore.contains("media-offload/"))
    }

    // MARK: - 4. DuplicatesBloatView Logic Tests

    @Test("DuplicatesBloatLogic gates APFS CoW eligibility for APFS vs ExFAT, cross-drive, and .git internals")
    func duplicatesApfsCowEligibilityAndFiltering() {
        let apfsVol = makeVolume(mountPoint: "/Volumes/justin-ssd-4tb", name: "justin-ssd-4tb", fsType: .apfs, fsRawName: "apfs")
        let exfatVol = makeVolume(mountPoint: "/Volumes/SSD-Justin", name: "SSD-Justin", fsType: .exfat, fsRawName: "exfat")
        let volumes = [apfsVol, exfatVol]

        let apfsEligibleGroup = ExactDuplicateGroup(
            groupId: "g-apfs",
            blake3Hash: "a1b2c3d4e5f6a1b2c3d4e5f6",
            fileSize: 50_000_000,
            reclaimableBytes: 50_000_000,
            apfsCloneEligible: true,
            apfsVolumeMount: "/Volumes/justin-ssd-4tb",
            crossDrive: false,
            files: [
                DuplicateFileEntry(path: "/Volumes/justin-ssd-4tb/a.mov", volumeMount: "/Volumes/justin-ssd-4tb", inGitRepo: false, modifiedAt: nil, createdAt: nil, logicalBytes: 50_000_000, physicalBytes: 50_000_000, inode: 1),
                DuplicateFileEntry(path: "/Volumes/justin-ssd-4tb/b.mov", volumeMount: "/Volumes/justin-ssd-4tb", inGitRepo: false, modifiedAt: nil, createdAt: nil, logicalBytes: 50_000_000, physicalBytes: 50_000_000, inode: 2)
            ]
        )
        #expect(DuplicatesBloatLogic.apfsCowEligibility(for: apfsEligibleGroup, volumes: volumes).isEligible == true)

        let exfatGroup = ExactDuplicateGroup(
            groupId: "g-exfat",
            blake3Hash: "deadbeef1234",
            fileSize: 50_000_000,
            reclaimableBytes: 50_000_000,
            apfsCloneEligible: false,
            apfsVolumeMount: "/Volumes/SSD-Justin",
            crossDrive: false,
            files: [
                DuplicateFileEntry(path: "/Volumes/SSD-Justin/a.mov", volumeMount: "/Volumes/SSD-Justin", inGitRepo: false, modifiedAt: nil, createdAt: nil, logicalBytes: 50_000_000, physicalBytes: 50_000_000, inode: 10),
                DuplicateFileEntry(path: "/Volumes/SSD-Justin/b.mov", volumeMount: "/Volumes/SSD-Justin", inGitRepo: false, modifiedAt: nil, createdAt: nil, logicalBytes: 50_000_000, physicalBytes: 50_000_000, inode: 11)
            ]
        )
        let exfatCheck = DuplicatesBloatLogic.apfsCowEligibility(for: exfatGroup, volumes: volumes)
        #expect(exfatCheck.isEligible == false)
        #expect(exfatCheck.disabledReason?.contains("APFS") == true)

        let gitGroup = ExactDuplicateGroup(
            groupId: "g-git",
            blake3Hash: "112233445566",
            fileSize: 10_000,
            reclaimableBytes: 10_000,
            apfsCloneEligible: true,
            apfsVolumeMount: "/Volumes/justin-ssd-4tb",
            crossDrive: false,
            files: [
                DuplicateFileEntry(path: "/Volumes/justin-ssd-4tb/repo/.git/objects/ab/cd", volumeMount: "/Volumes/justin-ssd-4tb", inGitRepo: true, modifiedAt: nil, createdAt: nil, logicalBytes: 10_000, physicalBytes: 10_000, inode: 20),
                DuplicateFileEntry(path: "/Volumes/justin-ssd-4tb/copy/cd", volumeMount: "/Volumes/justin-ssd-4tb", inGitRepo: false, modifiedAt: nil, createdAt: nil, logicalBytes: 10_000, physicalBytes: 10_000, inode: 21)
            ]
        )
        let gitCheck = DuplicatesBloatLogic.apfsCowEligibility(for: gitGroup, volumes: volumes)
        #expect(gitCheck.isEligible == false)
        #expect(gitCheck.disabledReason?.contains(".git") == true)

        let crossDriveGroup = ExactDuplicateGroup(
            groupId: "g-cross",
            blake3Hash: "998877665544",
            fileSize: 20_000_000,
            reclaimableBytes: 20_000_000,
            apfsCloneEligible: false,
            apfsVolumeMount: nil,
            crossDrive: true,
            files: [
                DuplicateFileEntry(path: "/Volumes/justin-ssd-4tb/video.mp4", volumeMount: "/Volumes/justin-ssd-4tb", inGitRepo: false, modifiedAt: nil, createdAt: nil, logicalBytes: 20_000_000, physicalBytes: 20_000_000, inode: 30),
                DuplicateFileEntry(path: "/Volumes/SSD-Justin/video.mp4", volumeMount: "/Volumes/SSD-Justin", inGitRepo: false, modifiedAt: nil, createdAt: nil, logicalBytes: 20_000_000, physicalBytes: 20_000_000, inode: 31)
            ]
        )
        #expect(DuplicatesBloatLogic.apfsCowEligibility(for: crossDriveGroup, volumes: volumes).isEligible == false)

        let cowItems = DuplicatesBloatLogic.buildApfsCowCollectorItems(for: apfsEligibleGroup)
        #expect(cowItems.count == 1)
        #expect(cowItems[0].action == .apfsCloneDedup)
        #expect(cowItems[0].sourcePath == "/Volumes/justin-ssd-4tb/a.mov")
        #expect(cowItems[0].destinationPath == "/Volumes/justin-ssd-4tb/b.mov")

        let report = DuplicateReport(
            generatedAt: "2026-12-15T12:00:00Z",
            scannedRoots: ["/Volumes/justin-ssd-4tb"],
            worktreeSiblings: [
                WorktreeSiblingGroup(canonicalRepo: "/repo", repoName: "repo", worktreePaths: ["/repo", "/wt/a"], sharedTrackedBytes: 100, duplicatedUntrackedBytes: 50)
            ],
            regenerableBloat: [
                BloatItem(id: "b1", path: "/repo/node_modules", kind: .nodeModules, safety: .safe, description: "JS packages", rebuildHint: "npm install", logicalBytes: 300, physicalBytes: 300, modifiedAt: nil, parentProject: "/repo")
            ],
            orphanDuplicates: [apfsEligibleGroup, crossDriveGroup],
            nearDuplicateFolders: [
                NearDuplicateFolderPair(folderA: "/a", folderB: "/b", jaccardSimilarity: 0.91, sharedBytes: 1000, folderABytes: 1100, folderBBytes: 1050, reason: "91% overlap")
            ],
            totalReclaimableBloatBytes: 300,
            totalReclaimableDuplicateBytes: 70_000_000
        )

        #expect(DuplicatesBloatLogic.count(for: .worktreeSiblings, in: report) == 1)
        #expect(DuplicatesBloatLogic.count(for: .regenerableBloat, in: report) == 1)
        #expect(DuplicatesBloatLogic.count(for: .orphanDuplicates, in: report) == 2)
        #expect(DuplicatesBloatLogic.count(for: .nearDuplicateFolders, in: report) == 1)
    }

    // MARK: - 5. DriveConsolidatorView Logic Tests

    @Test("DriveConsolidatorLogic enforces 5% headroom space gating on DriveFormatSwapPlan")
    func driveFormatSwapSpaceGating() {
        let passingPlan = DriveFormatSwapPlan(
            sourceMount: "/Volumes/SSD-Justin",
            sourceName: "SSD-Justin",
            sourceFs: .exfat,
            targetFs: .apfs,
            stagingMount: "/Volumes/justin-ssd-4tb",
            stagingName: "justin-ssd-4tb",
            fileCount: 4_200,
            totalBytes: 100_000_000_000, // 100 GB -> needs 105 GB with 5% headroom
            stagingFreeBytes: 250_000_000_000,
            hasSufficientSpace: true,
            estimatedMinutes: 6,
            verifiedSteps: [],
            warnings: [],
            diskUtilityHandoffNote: "Format manually in Disk Utility."
        )
        let passReadiness = DriveConsolidatorLogic.evaluateSwapPlan(passingPlan)
        #expect(passReadiness.canProceedToStaging == true)
        #expect(passReadiness.shortfallBytes == 0)
        #expect(passReadiness.requiredBytesWithHeadroom == 105_000_000_000)

        let tightPlan = DriveFormatSwapPlan(
            sourceMount: "/Volumes/SSD-Justin",
            sourceName: "SSD-Justin",
            sourceFs: .exfat,
            targetFs: .apfs,
            stagingMount: "/Volumes/justin-ssd-4tb",
            stagingName: "justin-ssd-4tb",
            fileCount: 4_200,
            totalBytes: 100_000_000_000,
            stagingFreeBytes: 102_000_000_000, // Below 105 GB headroom
            hasSufficientSpace: false,
            estimatedMinutes: 6,
            verifiedSteps: [],
            warnings: ["Not enough free space"],
            diskUtilityHandoffNote: "Format manually in Disk Utility."
        )
        let failReadiness = DriveConsolidatorLogic.evaluateSwapPlan(tightPlan)
        #expect(failReadiness.canProceedToStaging == false)
        #expect(failReadiness.shortfallBytes == 3_000_000_000)
    }

    @Test("DriveConsolidatorLogic warns on Premiere symlink stubs and builds offload + hibernate items")
    func driveConsolidatorPremiereAndOffload() {
        let videoProject = VideoProjectInfo(
            root: "/Users/justin/Videos/Q4-Launch",
            name: "Q4-Launch",
            nleKind: .premiere,
            projectFiles: ["/Users/justin/Videos/Q4-Launch/Q4.prproj"],
            mediaBytes: 40_000_000_000,
            regenerableCacheBytes: 6_000_000_000,
            cachePaths: ["/Users/justin/Videos/Q4-Launch/Media Cache"],
            relinkWarnings: ["Relink media clips inside Premiere after moving."]
        )
        let exfatDest = makeVolume(mountPoint: "/Volumes/SSD-Justin", name: "SSD-Justin", fsType: .exfat, fsRawName: "exfat")
        let warnings = DriveConsolidatorLogic.premiereMoveWarnings(
            sourcePath: "/Users/justin/Videos/Q4-Launch",
            useSymlinkStub: true,
            videoProjects: [videoProject],
            destinationVolume: exfatDest
        )
        #expect(warnings.count == 3)
        #expect(warnings[0].contains(".prproj"))

        let items = DriveConsolidatorLogic.buildOffloadCollectorItems(
            sourcePath: "/Users/justin/Projects/web-app",
            destinationPath: "/Volumes/justin-ssd-4tb/Offloaded-Projects/web-app",
            estimatedBytes: 2_000_000_000,
            useSymlinkStub: true,
            hibernateBeforeMove: true
        )
        #expect(items.count == 2)
        #expect(items[0].action == .hibernate)
        #expect(items[1].action == .offloadSymlinkStub)
    }

    // MARK: - 6. ParkedProjectsView Logic Tests

    @Test("ParkedProjectsLogic formats online/parked status and all TravelSyncState variants")
    func parkedProjectsTravelStatus() {
        let offlineProject = ParkedProject(
            id: "p1",
            name: "client-video",
            localStubPath: "/Users/justin/Projects/client-video",
            externalPath: "/Volumes/justin-ssd-4tb/Projects/client-video",
            volumeName: "justin-ssd-4tb",
            volumeMount: "/Volumes/justin-ssd-4tb",
            isOnline: false,
            isHibernated: true,
            hibernateManifest: nil,
            travelPolicy: .gitMirror,
            travelMirrorPath: "/Users/justin/Library/Application Support/CleanTree/mirrors/client-video",
            travelSyncState: .localAhead(commits: 3),
            lastSyncedAt: "2026-12-14T18:00:00Z"
        )
        #expect(ParkedProjectsLogic.onlineStatusText(for: offlineProject) == "Parked — Plug in justin-ssd-4tb")
        #expect(ParkedProjectsLogic.needsSync(offlineProject) == true)

        #expect(ParkedProjectsLogic.travelSyncPresentation(.synced).label == "Synced ✓")
        #expect(ParkedProjectsLogic.travelSyncPresentation(.localAhead(commits: 2)).label == "Local Ahead (2 commits) — Reconcile to SSD")
        #expect(ParkedProjectsLogic.travelSyncPresentation(.externalAhead(commits: 1)).label == "External Ahead (1 commit)")
        let diverged = ParkedProjectsLogic.travelSyncPresentation(.diverged(localCommits: 2, externalCommits: 4))
        #expect(diverged.needsCarefulResolution == true)
        #expect(diverged.label.contains("Resolve Carefully"))
        #expect(ParkedProjectsLogic.travelSyncPresentation(.dirtyExternal).label == "Dirty on SSD")
    }

    // MARK: - 7. Collector, DryRunConfirmSheet & TransactionJournal Tests

    @Test("CollectorDrawerLogic computes themed verbs and reclaim vs move totals")
    func collectorDrawerGroupingAndTotals() {
        let items = [
            CollectorItem(action: .moveToTrash, sourcePath: "/a/node_modules", estimatedBytes: 500, label: "node_modules"),
            CollectorItem(action: .pruneWorktree, sourcePath: "/wt/old", estimatedBytes: 300, label: "old"),
            CollectorItem(action: .offloadSymlinkStub, sourcePath: "/proj/app", destinationPath: "/Volumes/SSD/app", estimatedBytes: 1_200, label: "app")
        ]
        #expect(CollectorDrawerLogic.totalReclaimBytes(items) == 800)
        #expect(CollectorDrawerLogic.totalMoveBytes(items) == 1_200)
        #expect(CollectorDrawerLogic.themedVerb(for: .pruneWorktree, copy: WorkflowThemeDefaults.orchardThemePack.copy) == "Prune Branches")
        #expect(CollectorDrawerLogic.themedVerb(for: .pruneWorktree, copy: WorkflowThemeDefaults.cleanThemePack.copy) == "Remove Worktree")

        let groups = CollectorDrawerLogic.groupedItems(items, theme: WorkflowThemeDefaults.orchardThemePack)
        #expect(groups.count == 3)
    }

    @Test("DryRunConfirmLogic disables Execute when canExecute is false and distinguishes hard vs forceable soft blockers")
    func dryRunConfirmBlockerGating() {
        let readyPlan = DryRunPlan(
            planId: "plan-ok",
            createdAt: "2026-12-15T12:00:00Z",
            operations: [],
            totalBytesReclaimed: 1_000,
            totalBytesMoved: 0,
            warnings: [],
            blockers: [],
            canExecute: true
        )
        #expect(DryRunConfirmLogic.canProceed(plan: readyPlan, forceConfirmed: false) == true)

        let hardBlockedPlan = DryRunPlan(
            planId: "plan-hard",
            createdAt: "2026-12-15T12:00:00Z",
            operations: [],
            totalBytesReclaimed: 0,
            totalBytesMoved: 0,
            warnings: [],
            blockers: ["/System is a protected system, home, or volume-root location"],
            canExecute: false
        )
        #expect(DryRunConfirmLogic.canProceed(plan: hardBlockedPlan, forceConfirmed: false) == false)
        #expect(DryRunConfirmLogic.canProceed(plan: hardBlockedPlan, forceConfirmed: true) == false)

        let softBlockedPlan = DryRunPlan(
            planId: "plan-soft",
            createdAt: "2026-12-15T12:00:00Z",
            operations: [],
            totalBytesReclaimed: 500,
            totalBytesMoved: 0,
            warnings: [],
            blockers: ["worktree has 2 uncommitted changes (execute with force=true to override)"],
            canExecute: false
        )
        #expect(DryRunConfirmLogic.canProceed(plan: softBlockedPlan, forceConfirmed: false) == false)
        #expect(DryRunConfirmLogic.canProceed(plan: softBlockedPlan, forceConfirmed: true) == true)
    }

    @Test("TransactionJournalLogic enforces undo eligibility across transaction statuses")
    func transactionJournalUndoEligibility() {
        func makeRecord(status: TransactionStatus, undoable: Bool) -> TransactionRecord {
            TransactionRecord(
                id: UUID().uuidString,
                createdAt: "2026-12-15T12:00:00Z",
                status: status,
                summary: "Test transaction",
                bytesReclaimed: 500,
                bytesMoved: 0,
                operations: [],
                undoable: undoable,
                undoRecipe: [],
                error: status == .failed ? "Disk full" : nil
            )
        }

        #expect(TransactionJournalLogic.canUndo(makeRecord(status: .completed, undoable: true)) == true)
        #expect(TransactionJournalLogic.canUndo(makeRecord(status: .completed, undoable: false)) == false)
        #expect(TransactionJournalLogic.canUndo(makeRecord(status: .undone, undoable: true)) == false)
        #expect(TransactionJournalLogic.canUndo(makeRecord(status: .failed, undoable: true)) == false)
        #expect(TransactionJournalLogic.canUndo(makeRecord(status: .partiallyFailed, undoable: true)) == true)
    }

    @Test("Phase 3 safety & taste guarantees: status tones, literal verbs, ForkIt preview gate, relative offload, and asset fallback")
    func phase3SafetyAndTasteRegressionChecks() {
        // Dry-run completion card branches on TransactionStatus.
        #expect(DryRunConfirmLogic.completionTone(for: .completed) == .synced)
        #expect(DryRunConfirmLogic.completionTone(for: .partiallyFailed) == .warning)
        #expect(DryRunConfirmLogic.completionTone(for: .failed) == .danger)
        #expect(DryRunConfirmLogic.actionTitle(.moveToTrash) == "Move to Trash")
        #expect(DryRunConfirmLogic.actionTitle(.apfsCloneDedup) == "Replace duplicate (APFS Clone)")
        #expect(DryRunConfirmLogic.actionTitle(.permanentDelete) == "Permanently delete")

        // ForkIt requires preview before execute and avoids parsing local `/` paths as GitHub shorthand.
        #expect(ForkItLogic.normalizeRepoUrlPreview("/tmp/myrepo") == nil)
        #expect(ForkItLogic.canExecute(repoUrl: "owner/repo", targetParentDir: "/Volumes/SSD/Projects", previewResult: nil) == false)
        let handoffJson = Data(#"{"catch_up_main_cli":"","push_branch_cli":"","safe_prune_cli":"","agent_prompt":"Inspect repo"}"#.utf8)
        let dummyHandoff = try! JSONDecoder().decode(HandoffCommands.self, from: handoffJson)
        let dummyPreview = ForkItResult(
            repoUrl: "owner/repo",
            normalizedUrl: "https://github.com/owner/repo.git",
            repoName: "repo",
            destinationPath: "/Volumes/SSD/Projects/repo",
            targetVolumeMount: "/Volumes/SSD",
            targetFsType: .apfs,
            warnings: [],
            executed: false,
            createdSymlink: nil,
            travelMirrorPath: nil,
            handoffCommands: dummyHandoff
        )
        #expect(ForkItLogic.canExecute(repoUrl: "owner/repo", targetParentDir: "/Volumes/SSD/Projects", previewResult: dummyPreview) == true)

        // Nested media offload preserves relative paths cleanly instead of colliding on basename.
        let nestedHygiene = GitHygieneRecommendation(
            repoPath: "/Users/justin/Shoot",
            profile: .mediaMarketing,
            heavyBinaryBytes: 20_000_000,
            heavyBinaryPaths: ["/Users/justin/Shoot/camA/clip.mov", "/Users/justin/Shoot/camB/clip.mov"],
            suggestedGitignoreEntries: [],
            suggestedMediaOffloadDir: "/Users/justin/Shoot-footage",
            summary: "Footage"
        )
        let nestedItems = GitCommandCenterLogic.mediaOffloadCollectorItems(for: nestedHygiene)
        #expect(nestedItems.count == 2)
        #expect(nestedItems[0].destinationPath == "/Users/justin/Shoot-footage/camA/clip.mov")
        #expect(nestedItems[1].destinationPath == "/Users/justin/Shoot-footage/camB/clip.mov")

        // Asset icon URIs never leak raw `asset:` paths to `Image(systemName:)`.
        #expect(WorkflowThemeDefaults.sfSymbolName(from: "asset:icons/forkit.svg", fallback: "fork.knife") == "fork.knife")
    }
}

// MARK: - Onboarding, drive scale & breakdown logic

@Suite("Onboarding wizard, drive scale, folder breakdown & duplicates auto-select")
struct OnboardingViewLogicTests {
    private func volume(_ mount: String, total: UInt64, used: UInt64, isInternal: Bool = false) -> VolumeInfo {
        VolumeInfo(
            mountPoint: mount, name: (mount as NSString).lastPathComponent, deviceNode: nil, fsType: .apfs,
            fsRawName: "apfs", totalBytes: total, usedBytes: used, freeBytes: total - used, purgeableBytes: nil,
            isInternal: isInternal, isRemovable: !isInternal, supportsClonefile: true, supportsSymlinks: true,
            supportsHardlinks: true, supportsPosixPerms: true, role: .unassigned, warnings: [],
            recommendedUses: [], appleDoubleCount: nil
        )
    }

    private func node(_ path: String, bytes: UInt64, logical: UInt64? = nil, children: [DirNode] = [], isDir: Bool = true) -> DirNode {
        DirNode(
            path: path, name: (path as NSString).lastPathComponent, logicalBytes: logical ?? bytes, physicalBytes: bytes,
            fileCount: 1, dirCount: 0, createdAt: nil, modifiedAt: nil, category: .other, children: children,
            badges: [], isDir: isDir, isSymlink: false, inode: nil, hardlinkCount: nil
        )
    }

    private func report(bloat: Int = 0, orphans: Int = 0, near: Int = 0, siblings: Int = 0) -> DuplicateReport {
        DuplicateReport(
            generatedAt: UUID().uuidString,
            scannedRoots: ["/r"],
            worktreeSiblings: (0..<siblings).map { i in
                WorktreeSiblingGroup(canonicalRepo: "/r/repo\(i)", repoName: "repo\(i)", worktreePaths: [], sharedTrackedBytes: 0, duplicatedUntrackedBytes: 0)
            },
            regenerableBloat: (0..<bloat).map { i in
                BloatItem(id: "b\(i)", path: "/r/nm\(i)", kind: .nodeModules, safety: .safe, description: "", rebuildHint: "",
                          logicalBytes: 1, physicalBytes: 1, modifiedAt: nil, parentProject: nil)
            },
            orphanDuplicates: (0..<orphans).map { i in
                ExactDuplicateGroup(groupId: "g\(i)", blake3Hash: "h", fileSize: 1, reclaimableBytes: 1, apfsCloneEligible: false,
                                    apfsVolumeMount: nil, crossDrive: false, files: [])
            },
            nearDuplicateFolders: (0..<near).map { i in
                NearDuplicateFolderPair(folderA: "/a\(i)", folderB: "/b\(i)", jaccardSimilarity: 0.9, sharedBytes: 1, folderABytes: 1, folderBBytes: 1, reason: "")
            },
            totalReclaimableBloatBytes: 0,
            totalReclaimableDuplicateBytes: 0
        )
    }

    @Test("DriveScaleMetrics: 4 TB vs 1 TB relative diameter (area) and capacity bars (width)")
    func driveScale() {
        let tb: UInt64 = 1_000_000_000_000
        let volumes = [volume("/", total: 1 * tb, used: tb / 2, isInternal: true), volume("/Volumes/Vault", total: 4 * tb, used: tb)]
        let maxTotal = DriveScaleMetrics.maxTotalBytes(in: volumes)
        #expect(maxTotal == 4 * tb)
        #expect(DriveScaleMetrics.maxTotalBytes(in: []) == 0)

        let big = DriveScaleMetrics.relativeRingDiameter(totalBytes: 4 * tb, maxTotalBytes: maxTotal)
        let small = DriveScaleMetrics.relativeRingDiameter(totalBytes: 1 * tb, maxTotalBytes: maxTotal)
        #expect(big == 148)
        #expect(abs(small - 104) < 0.0001, "60 + 88 × √0.25 = 104")
        // With minDiameter 0 the area ratio is exactly the capacity ratio.
        let pureBig = DriveScaleMetrics.relativeRingDiameter(totalBytes: 4 * tb, maxTotalBytes: maxTotal, minDiameter: 0, maxDiameter: 100)
        let pureSmall = DriveScaleMetrics.relativeRingDiameter(totalBytes: 1 * tb, maxTotalBytes: maxTotal, minDiameter: 0, maxDiameter: 100)
        #expect(abs((pureBig * pureBig) / (pureSmall * pureSmall) - 4) < 0.0001)
        #expect(DriveScaleMetrics.relativeRingDiameter(totalBytes: 0, maxTotalBytes: maxTotal) == 60)
        #expect(DriveScaleMetrics.relativeRingDiameter(totalBytes: tb, maxTotalBytes: 0) == 60)

        #expect(DriveScaleMetrics.capacityBarFraction(bytes: 4 * tb, maxTotalBytes: maxTotal) == 1)
        #expect(DriveScaleMetrics.capacityBarFraction(bytes: 1 * tb, maxTotalBytes: maxTotal) == 0.25)
        #expect(DriveScaleMetrics.capacityBarFraction(bytes: 1_000_000, maxTotalBytes: maxTotal) == 0.04, "tiny drives stay visible")
        #expect(DriveScaleMetrics.capacityBarFraction(bytes: 0, maxTotalBytes: maxTotal) == 0)
        #expect(DriveScaleMetrics.usedFraction(volumes[1]) == 0.25)
        #expect(DriveScaleMetrics.pool(volumes).total == 5 * tb)
        #expect(DriveScaleMetrics.pool(volumes).free == 3 * tb + tb / 2)

        #expect(DriveDisplayMode.allCases.map(\.rawValue) == ["% Full Rings", "Relative Size", "Capacity Bars"])
    }

    @Test("SetupWizardLogic: step progression, gating, default roots and MM:SS.d timer")
    func setupWizardLogic() {
        #expect(SetupWizardStep.allCases.count == 5)
        var step = SetupWizardStep.welcome
        var visited = [step]
        while let next = SetupWizardLogic.next(after: step) {
            step = next
            visited.append(step)
        }
        #expect(visited == [.welcome, .roots, .initialRun, .tour, .summary])
        #expect(SetupWizardLogic.previous(before: .welcome) == nil)
        #expect(SetupWizardLogic.previous(before: .tour) == .initialRun)
        #expect(SetupWizardLogic.next(after: .summary) == nil)

        #expect(!SetupWizardLogic.canAdvance(from: .roots, selectedRoots: [], isRunning: false))
        #expect(SetupWizardLogic.canAdvance(from: .roots, selectedRoots: ["/a"], isRunning: false))
        #expect(!SetupWizardLogic.canAdvance(from: .initialRun, selectedRoots: ["/a"], isRunning: true))
        #expect(SetupWizardLogic.canAdvance(from: .welcome, selectedRoots: [], isRunning: false))

        let home = "/Users/test"
        let existing: Set<String> = ["/Users/test/Personal", "/Users/test/Desktop", "/Users/test/Downloads"]
        let candidates = SetupWizardLogic.candidateRoots(home: home) { existing.contains($0) }
        #expect(candidates == ["/Users/test/Personal", "/Users/test/Desktop", "/Users/test/Downloads"])
        #expect(SetupWizardLogic.defaultCheckedRoots(candidates: candidates, volumes: [], home: home) == ["/Users/test/Personal"])
        let noWorkspace = ["/Users/test/Desktop", "/Users/test/Downloads"]
        #expect(SetupWizardLogic.defaultCheckedRoots(candidates: noWorkspace, volumes: [], home: home) == noWorkspace)
        #expect(SetupWizardLogic.defaultCheckedRoots(candidates: [], volumes: [], home: home) == [home])

        let drives = [volume("/", total: 10, used: 1, isInternal: true), volume("/Volumes/SSD", total: 10, used: 1), volume("/private/net", total: 10, used: 1)]
        #expect(SetupWizardLogic.driveCandidates(drives).map(\.mountPoint) == ["/Volumes/SSD"])

        #expect(SetupWizardLogic.formatElapsed(0) == "00:00.0")
        #expect(SetupWizardLogic.formatElapsed(12.46) == "00:12.4")
        #expect(SetupWizardLogic.formatElapsed(65.08) == "01:05.0")
        #expect(SetupWizardLogic.formatElapsed(3_599.99) == "59:59.9")
        #expect(SetupWizardLogic.formatElapsed(-3) == "00:00.0")
        #expect(SetupWizardLogic.formatElapsed(.infinity) == "00:00.0")

        #expect(SetupWizardLogic.tourCards.count == 5)
        #expect(SetupWizardLogic.clampTourIndex(-1) == 0)
        #expect(SetupWizardLogic.clampTourIndex(9) == 4)
        #expect(SetupRunPhase.allCases.map(\.title) == ["Full Folder Index", "Git Trees & Agent Worktrees", "4-Class Duplicates & Bloat"])

        // No new onboarding copy uses the word Pro.
        let labels = SetupWizardStep.allCases.map(\.title) + SetupRunPhase.allCases.map(\.title)
            + SetupWizardLogic.tourCards.flatMap { [$0.title, $0.body] }
            + DriveDisplayMode.allCases.map(\.rawValue) + ExplorerVisualization.allCases.map(\.rawValue)
        for label in labels {
            #expect(!label.split(whereSeparator: { !$0.isLetter }).contains("Pro"), "\(label) contains the word Pro")
        }
    }

    @Test("Duplicates view auto-selects a class with findings instead of an empty tab")
    func duplicatesAutoSelect() {
        #expect(DuplicatesBloatLogic.preferredClass(current: .regenerableBloat, in: nil) == .regenerableBloat)
        #expect(DuplicatesBloatLogic.preferredClass(current: .regenerableBloat, in: report(bloat: 2, orphans: 1)) == .regenerableBloat)
        #expect(DuplicatesBloatLogic.preferredClass(current: .regenerableBloat, in: report(orphans: 1, siblings: 3)) == .orphanDuplicates)
        #expect(DuplicatesBloatLogic.preferredClass(current: .regenerableBloat, in: report(near: 1, siblings: 3)) == .nearDuplicateFolders)
        #expect(DuplicatesBloatLogic.preferredClass(current: .orphanDuplicates, in: report(siblings: 1)) == .worktreeSiblings)
        #expect(DuplicatesBloatLogic.preferredClass(current: .nearDuplicateFolders, in: report()) == .nearDuplicateFolders)
        #expect(DuplicatesBloatLogic.preferredClass(current: .worktreeSiblings, in: report(bloat: 1, siblings: 2)) == .worktreeSiblings)

        #expect(DuplicatesBloatLogic.scopeLabel([]) == "No roots")
        #expect(DuplicatesBloatLogic.scopeLabel(["/a", "/b", "/c", "/d"]) == "/a, /b +2")
    }

    @Test("Folder breakdown rows: largest first with share of the parent, nested top 8, remainder")
    func folderBreakdown() {
        let parent = node("/p", bytes: 1_000, logical: 800, children: [
            node("/p/small", bytes: 100, logical: 400),
            node("/p/big", bytes: 600, logical: 100, children: (0..<10).map { node("/p/big/c\($0)", bytes: UInt64(10 + $0), isDir: false) }),
            node("/p/mid", bytes: 200, logical: 200),
        ])
        let rows = FolderBreakdownLogic.rows(for: parent, metric: .physical)
        #expect(rows.map(\.node.name) == ["big", "mid", "small"])
        #expect(rows.map(\.fraction) == [0.6, 0.2, 0.1])
        #expect(FolderBreakdownLogic.remainderBytes(parent: parent, rows: rows, metric: .physical) == 100)

        let logical = FolderBreakdownLogic.rows(for: parent, metric: .logical)
        #expect(logical.map(\.node.name) == ["small", "mid", "big"])
        #expect(logical.first?.fraction == 0.5)

        let nested = FolderBreakdownLogic.rows(for: rows[0].node, metric: .physical, limit: 8)
        #expect(nested.count == 8)
        #expect(nested.first?.node.name == "c9")
        #expect(abs(nested[0].fraction - 19.0 / 600.0) < 0.000_001)

        #expect(FolderBreakdownLogic.fraction(5, of: 0) == 0)
        #expect(FolderBreakdownLogic.fraction(50, of: 10) == 1)
        #expect(FolderBreakdownLogic.percentText(0.6) == "60%")
        #expect(FolderBreakdownLogic.percentText(0.034) == "3.4%")
        #expect(FolderBreakdownLogic.percentText(0.0001) == "<0.1%")
        #expect(FolderBreakdownLogic.percentText(0) == "0.0%")

        // Path-based Explorer navigation (pinned roots, drives, Overview bars).
        let root = node("/", bytes: 2_000, children: [parent])
        #expect(ExplorerView.stack(toPath: "/p/big", in: root).map(\.path) == ["/p", "/p/big"])
        #expect(ExplorerView.stack(toPath: "/", in: root).isEmpty)
        #expect(ExplorerView.stack(toPath: nil, in: root).isEmpty)
        #expect(ExplorerView.stack(toPath: "/missing", in: root).isEmpty)
        #expect(ExplorerVisualization.breakdown.supportsBreakdownPane == false)
        #expect(ExplorerVisualization.sunburst.supportsBreakdownPane)
    }
}
