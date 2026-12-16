//! Sandboxed workflow tests for Phase 1B. Every filesystem mutation happens inside
//! `tempfile::tempdir()`; the Trash is redirected into a sandbox folder so nothing is
//! ever sent to the real macOS Trash.

use cleantree_core::protocol::*;
use cleantree_core::{CoreError, drive_planner, git, offload, theme, travel, txn};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::OnceLock;
use tempfile::TempDir;

// ---------------------------------------------------------------------------
// Sandbox helpers
// ---------------------------------------------------------------------------

fn sandbox_trash() -> &'static Path {
    static TRASH: OnceLock<TempDir> = OnceLock::new();
    let dir = TRASH.get_or_init(|| tempfile::tempdir().expect("trash tempdir"));
    txn::set_trash_override_dir(Some(dir.path().to_path_buf()));
    dir.path()
}

fn tmp() -> (TempDir, PathBuf) {
    sandbox_trash();
    let d = tempfile::tempdir().unwrap();
    let p = std::fs::canonicalize(d.path()).unwrap();
    (d, p)
}

/// Test-side git with an isolated config (no global hooks, signing, or templates).
fn g(dir: &Path, args: &[&str]) -> String {
    let out = Command::new("/usr/bin/git")
        .arg("-C")
        .arg(dir)
        .args(args)
        .env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_AUTHOR_NAME", "CleanTree Test")
        .env("GIT_AUTHOR_EMAIL", "test@example.invalid")
        .env("GIT_COMMITTER_NAME", "CleanTree Test")
        .env("GIT_COMMITTER_EMAIL", "test@example.invalid")
        .output()
        .expect("run git");
    assert!(
        out.status.success(),
        "git {args:?} failed: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8_lossy(&out.stdout).trim().to_string()
}

fn write(p: &Path, content: &str) {
    if let Some(parent) = p.parent() {
        std::fs::create_dir_all(parent).unwrap();
    }
    std::fs::write(p, content).unwrap();
}

fn init_repo(dir: &Path) {
    std::fs::create_dir_all(dir).unwrap();
    g(dir, &["init", "-q", "-b", "main"]);
    write(&dir.join("README.md"), "hello\n");
    g(dir, &["add", "-A"]);
    g(dir, &["commit", "-q", "-m", "initial"]);
}

fn commit_file(dir: &Path, name: &str, content: &str) {
    write(&dir.join(name), content);
    g(dir, &["add", "-A"]);
    g(dir, &["commit", "-q", "-m", &format!("add {name}")]);
}

fn item(id: &str, action: ActionKind, src: &Path, dst: Option<&Path>) -> CollectorItem {
    CollectorItem {
        id: id.into(),
        action,
        source_path: src.to_path_buf(),
        destination_path: dst.map(Path::to_path_buf),
        estimated_bytes: 0,
        label: id.into(),
        category: None,
        options: serde_json::Value::Null,
    }
}

fn exec(items: Vec<CollectorItem>, force: bool, db: &Path) -> TransactionRecord {
    txn::execute_dry_run_plan(
        &ExecutePlanRequest {
            plan_id: "test".into(),
            items,
            force,
        },
        db,
    )
    .unwrap()
}

// ---------------------------------------------------------------------------
// Git discovery
// ---------------------------------------------------------------------------

#[test]
fn git_discovery_worktrees_verdicts_and_duplicate_clones() {
    let (_d, root) = tmp();
    let app = root.join("Projects/app");
    init_repo(&app);
    write(&app.join("node_modules/pkg/index.js"), &"x".repeat(5000));
    write(&app.join(".gitignore"), "node_modules/\n");
    g(&app, &["add", "-A"]);
    g(&app, &["commit", "-q", "-m", "ignore"]);

    // Agent worktree with a local-only commit -> PushFirst.
    let agent_wt = root.join(".t3/worktrees/app/feature");
    std::fs::create_dir_all(agent_wt.parent().unwrap()).unwrap();
    g(
        &app,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "t3/feature",
            agent_wt.to_str().unwrap(),
        ],
    );
    commit_file(&agent_wt, "feature.txt", "feature\n");

    // Clean worktree with no extra commits -> SafeToPrune.
    let clean_wt = root.join("wt-clean");
    g(
        &app,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "cleanup",
            clean_wt.to_str().unwrap(),
        ],
    );

    // Dirty worktree -> DirtyUncommitted.
    let dirty_wt = root.join("wt-dirty");
    g(
        &app,
        &[
            "worktree",
            "add",
            "-q",
            "-b",
            "wip",
            dirty_wt.to_str().unwrap(),
        ],
    );
    write(&dirty_wt.join("scratch.txt"), "unsaved\n");

    // Separate clone sharing the same root commit -> duplicate clone.
    let copy = root.join("Projects/app-copy");
    g(
        &root,
        &["clone", "-q", app.to_str().unwrap(), copy.to_str().unwrap()],
    );

    let report = git::discover_git_repos(&GitDiscoverRequest {
        roots: vec![root.clone()],
        include_github: false,
    })
    .unwrap();
    assert_eq!(report.families.len(), 2, "{report:#?}");

    let fam = report
        .families
        .iter()
        .find(|f| f.worktrees.iter().any(|w| w.path == app))
        .expect("app family");
    assert_eq!(fam.default_branch, "main");
    assert_eq!(fam.worktrees.len(), 4);
    assert!(fam.root_commit_sha.is_some());
    assert_eq!(fam.duplicate_clone_paths, vec![copy.clone()]);

    let by = |p: &Path| fam.worktrees.iter().find(|w| w.path == p).unwrap().clone();
    let main = by(&app);
    assert!(main.is_main);
    assert_eq!(main.verdict, WorktreeVerdict::ActiveMain);
    assert!(
        main.regenerable_bytes >= 5000,
        "node_modules counted as regenerable"
    );
    assert!(main.logical_bytes > main.regenerable_bytes);

    let agent = by(&agent_wt);
    assert_eq!(
        agent.verdict,
        WorktreeVerdict::PushFirst,
        "{}",
        agent.verdict_reason
    );
    assert!(agent.is_agent_worktree);
    assert_eq!(agent.agent_source.as_deref(), Some("t3"));
    assert_eq!(agent.ahead_of_main, 1);
    assert!(
        agent
            .handoff_commands
            .push_branch_cli
            .contains("t3/feature")
    );
    assert!(
        agent
            .handoff_commands
            .safe_prune_cli
            .contains("worktree remove")
    );
    assert!(!agent.handoff_commands.safe_prune_cli.contains("--force"));
    assert!(
        agent
            .handoff_commands
            .agent_prompt
            .contains("Do not force-push")
    );

    let clean = by(&clean_wt);
    assert_eq!(
        clean.verdict,
        WorktreeVerdict::SafeToPrune,
        "{}",
        clean.verdict_reason
    );
    assert!(!clean.is_agent_worktree);

    let dirty = by(&dirty_wt);
    assert_eq!(dirty.verdict, WorktreeVerdict::DirtyUncommitted);
    assert_eq!(dirty.uncommitted_count, 1);

    let copy_fam = report
        .families
        .iter()
        .find(|f| f.worktrees.iter().any(|w| w.path == copy))
        .unwrap();
    assert_eq!(copy_fam.duplicate_clone_paths, vec![app.clone()]);
    assert!(copy_fam.remote_url.is_some());
    assert!(report.total_prunable_bytes > 0);
}

#[test]
fn agent_detection_and_remote_normalization() {
    assert_eq!(
        git::detect_agent_source(Path::new("/Users/x/.claude/worktrees/a"), None).as_deref(),
        Some("claude")
    );
    assert_eq!(
        git::detect_agent_source(Path::new("/Users/x/.codex/w/a"), None).as_deref(),
        Some("codex")
    );
    assert_eq!(
        git::detect_agent_source(Path::new("/Users/x/.cursor/worktrees/a"), None).as_deref(),
        Some("cursor")
    );
    assert_eq!(
        git::detect_agent_source(Path::new("/p"), Some("codex/fix")).as_deref(),
        Some("codex")
    );
    assert_eq!(
        git::detect_agent_source(Path::new("/p"), Some("feature")),
        None
    );
    let a = git::normalize_remote_url("git@github.com:Owner/Repo.git");
    let b = git::normalize_remote_url("https://github.com/owner/repo");
    let c = git::normalize_remote_url("ssh://git@GitHub.com/owner/repo.git/");
    assert_eq!(a, "github.com/owner/repo");
    assert_eq!(a, b);
    assert_eq!(a, c);
}

// ---------------------------------------------------------------------------
// ForkIt
// ---------------------------------------------------------------------------

#[test]
fn forkit_rejects_injection_and_bad_urls() {
    for bad in [
        "",
        "-uhttps://github.com/a/b",
        "--upload-pack=touch /tmp/pwned",
        "-c",
        "ext::sh -c touch% /tmp/pwned",
        "ext::ssh",
        "fd::17",
        "https://github.com/a/b c",
        "https://github.com/a/b\n",
        "owner/repo\t",
        "http://github.com/a/b",
        "git://github.com/a/b",
        "https://user:token@github.com/a/b",
        "https://github.com/../etc",
        "https://github.com/a/..",
        "https://github.com/a/b/c",
        "file://relative/path",
        "/tmp/../etc/repo",
        "../repo",
        "C:\\repo",
        "-/repo",
        "owner/-repo",
    ] {
        assert!(
            git::normalize_repo_url(bad).is_err(),
            "should reject {bad:?}"
        );
    }

    let ok = git::normalize_repo_url("owner/repo").unwrap();
    assert_eq!(ok.normalized_url, "https://github.com/owner/repo.git");
    assert_eq!(ok.github_slug.as_deref(), Some("owner/repo"));
    let ok = git::normalize_repo_url("https://github.com/owner/repo").unwrap();
    assert_eq!(ok.normalized_url, "https://github.com/owner/repo.git");
    assert_eq!(ok.repo_name, "repo");
    let ok = git::normalize_repo_url("git@github.com:owner/repo.git").unwrap();
    assert_eq!(ok.normalized_url, "git@github.com:owner/repo.git");
    assert_eq!(ok.github_slug.as_deref(), Some("owner/repo"));

    for bad_folder in ["..", "../evil", "a/b", "-rf", "x..y", ""] {
        assert!(
            git::validate_folder_name(bad_folder).is_err(),
            "folder {bad_folder:?}"
        );
    }

    let (_d, root) = tmp();
    let req = ForkItRequest {
        repo_url: "owner/repo".into(),
        target_parent_dir: root.clone(),
        folder_name: Some("../escape".into()),
        fork_on_github: false,
        create_local_symlink_at: None,
        travel_policy: TravelPolicy::Off,
        worker_profile: None,
        dry_run: true,
    };
    assert!(matches!(
        git::forkit_preview(&req),
        Err(CoreError::InvalidInput(_))
    ));
    let req = ForkItRequest {
        repo_url: "--upload-pack=evil".into(),
        folder_name: None,
        ..req
    };
    assert!(matches!(
        git::forkit_execute(&req),
        Err(CoreError::InvalidInput(_))
    ));
    assert_eq!(
        std::fs::read_dir(&root).unwrap().count(),
        0,
        "nothing written"
    );
}

#[test]
fn forkit_dry_run_then_local_bare_clone_with_symlink_and_travel_mirror() {
    let (_d, root) = tmp();
    let seed = root.join("seed");
    init_repo(&seed);
    let bare = root.join("remotes/seed.git");
    std::fs::create_dir_all(bare.parent().unwrap()).unwrap();
    g(
        &root,
        &[
            "clone",
            "-q",
            "--bare",
            seed.to_str().unwrap(),
            bare.to_str().unwrap(),
        ],
    );

    let drive = root.join("drive/Code");
    let links = root.join("links");
    std::fs::create_dir_all(&links).unwrap();
    let ctx = git::ForkItContext {
        mirror_base_dir: root.join("mirrors"),
        db_path: root.join("db/ct.sqlite3"),
    };
    let mut req = ForkItRequest {
        repo_url: bare.to_str().unwrap().to_string(),
        target_parent_dir: drive.clone(),
        folder_name: None,
        fork_on_github: false,
        create_local_symlink_at: Some(links.join("seed")),
        travel_policy: TravelPolicy::GitMirror,
        worker_profile: None,
        dry_run: true,
    };

    let preview = git::forkit_execute_with(&req, &ctx).unwrap();
    assert!(!preview.executed);
    assert_eq!(preview.repo_name, "seed");
    assert_eq!(preview.destination_path, drive.join("seed"));
    assert_eq!(preview.target_fs_type, FileSystemType::Apfs);
    assert!(
        preview
            .warnings
            .iter()
            .any(|w| w.contains("will be created"))
    );
    assert!(!drive.exists(), "dry run must not write");
    assert!(preview.travel_mirror_path.is_some());

    req.dry_run = false;
    let res = git::forkit_execute_with(&req, &ctx).unwrap();
    assert!(res.executed);
    let dest = drive.join("seed");
    assert!(dest.join(".git").is_dir());
    assert!(dest.join("README.md").is_file());
    assert_eq!(std::fs::read_link(links.join("seed")).unwrap(), dest);
    assert_eq!(
        res.created_symlink.as_deref(),
        Some(links.join("seed").as_path())
    );
    let mirror = res.travel_mirror_path.clone().expect("mirror");
    assert_eq!(mirror, preview.travel_mirror_path.unwrap());
    assert!(mirror.join("README.md").is_file());
    let parked = offload::list_parked_projects(&ctx.db_path).unwrap();
    assert_eq!(parked.len(), 1);
    assert_eq!(parked[0].travel_sync_state, TravelSyncState::Synced);

    // Second run: destination exists -> blocked, preview warns.
    assert!(
        git::forkit_preview_with(&req, &ctx)
            .unwrap()
            .warnings
            .iter()
            .any(|w| w.contains("already exists"))
    );
    assert!(matches!(
        git::forkit_execute_with(&req, &ctx),
        Err(CoreError::SafetyBlocked(_))
    ));
}

// ---------------------------------------------------------------------------
// Transaction engine
// ---------------------------------------------------------------------------

#[test]
fn verified_move_journal_and_undo() {
    let (_d, root) = tmp();
    let db = root.join("journal.sqlite3");
    let src = root.join("project");
    write(&src.join("a.txt"), "alpha");
    write(
        &src.join("nested/deep/b.bin"),
        &"b".repeat(3 * 1024 * 1024 + 17),
    );
    std::os::unix::fs::symlink("a.txt", src.join("link-to-a")).unwrap();
    let digest_before = txn::tree_manifest_digest(&src).unwrap();
    let dst = root.join("external/project");

    let plan =
        txn::build_dry_run_plan(&[item("m", ActionKind::VerifiedMove, &src, Some(&dst))]).unwrap();
    assert!(plan.can_execute, "{:?}", plan.blockers);
    assert!(plan.operations[0].verifies_blake3);
    assert!(plan.total_bytes_moved > 3 * 1024 * 1024);
    assert!(!dst.exists(), "dry run touches nothing");

    let rec = exec(
        vec![item("m", ActionKind::VerifiedMove, &src, Some(&dst))],
        false,
        &db,
    );
    assert_eq!(rec.status, TransactionStatus::Completed, "{:?}", rec.error);
    assert!(rec.undoable);
    assert!(!src.exists());
    assert_eq!(txn::tree_manifest_digest(&dst).unwrap(), digest_before);
    assert_eq!(
        std::fs::read_link(dst.join("link-to-a")).unwrap(),
        PathBuf::from("a.txt")
    );

    let history = txn::list_transactions(&db).unwrap();
    assert_eq!(history.len(), 1);
    assert_eq!(history[0].id, rec.id);

    let undone = txn::undo_transaction(&rec.id, &db).unwrap();
    assert_eq!(undone.status, TransactionStatus::Undone);
    assert!(!dst.exists());
    assert_eq!(txn::tree_manifest_digest(&src).unwrap(), digest_before);
    assert!(
        txn::undo_transaction(&rec.id, &db).is_err(),
        "double undo refused"
    );
    assert_eq!(
        txn::list_transactions(&db).unwrap()[0].status,
        TransactionStatus::Undone
    );
}

#[test]
fn dry_run_blocks_unsafe_items_and_force_rules() {
    let (_d, root) = tmp();
    let db = root.join("j.sqlite3");
    let a = root.join("a.txt");
    write(&a, "a");
    let exists = root.join("exists.txt");
    write(&exists, "e");
    let repo = root.join("repo");
    init_repo(&repo);

    let plan = txn::build_dry_run_plan(&[
        item("1", ActionKind::VerifiedCopy, &a, Some(&exists)),
        item(
            "2",
            ActionKind::MoveToTrash,
            &repo.join(".git/config"),
            None,
        ),
        item("3", ActionKind::MoveToTrash, &root.join("missing"), None),
        item("4", ActionKind::VerifiedMove, &exists, None),
        item("5", ActionKind::MoveToTrash, Path::new("/"), None),
        item("6", ActionKind::PruneWorktree, &repo, None),
    ])
    .unwrap();
    assert!(!plan.can_execute);
    assert_eq!(plan.blockers.len(), 6, "{:#?}", plan.blockers);
    let reasons: Vec<String> = plan
        .operations
        .iter()
        .map(|o| o.blocked_reason.clone().unwrap())
        .collect();
    assert!(reasons[0].contains("already exists"), "{reasons:?}");
    assert!(reasons[1].contains(".git"), "{reasons:?}");
    assert!(reasons[2].contains("does not exist"), "{reasons:?}");
    assert!(reasons[3].contains("destination_path"), "{reasons:?}");
    assert!(reasons[4].contains("protected"), "{reasons:?}");
    assert!(reasons[5].contains("main checkout"), "{reasons:?}");

    // Permanent delete is blocked until force=true.
    let victim = root.join("victim.txt");
    write(&victim, "bye");
    let plan =
        txn::build_dry_run_plan(&[item("p", ActionKind::PermanentDelete, &victim, None)]).unwrap();
    assert!(!plan.can_execute);
    let rec = exec(
        vec![item("p", ActionKind::PermanentDelete, &victim, None)],
        false,
        &db,
    );
    assert_eq!(rec.status, TransactionStatus::Failed);
    assert!(victim.exists());
    let rec = exec(
        vec![item("p", ActionKind::PermanentDelete, &victim, None)],
        true,
        &db,
    );
    assert_eq!(rec.status, TransactionStatus::Completed);
    assert!(!victim.exists());
    assert!(!rec.undoable);

    // Move to (sandbox) trash + undo.
    let t = root.join("trash-me");
    write(&t.join("f"), "f");
    let rec = exec(
        vec![item("t", ActionKind::MoveToTrash, &t, None)],
        false,
        &db,
    );
    assert_eq!(rec.status, TransactionStatus::Completed);
    assert!(!t.exists());
    let moved = rec.undo_recipe[0].moved_destination.clone().unwrap();
    assert!(moved.starts_with(sandbox_trash()));
    txn::undo_transaction(&rec.id, &db).unwrap();
    assert_eq!(std::fs::read_to_string(t.join("f")).unwrap(), "f");

    // Dirty worktree prune refused without force, allowed with force.
    let wt = root.join("wt");
    g(
        &repo,
        &["worktree", "add", "-q", "-b", "side", wt.to_str().unwrap()],
    );
    write(&wt.join("dirty.txt"), "x");
    let rec = exec(
        vec![item("w", ActionKind::PruneWorktree, &wt, None)],
        false,
        &db,
    );
    assert_eq!(rec.status, TransactionStatus::Failed);
    assert!(wt.exists());
    let rec = exec(
        vec![item("w", ActionKind::PruneWorktree, &wt, None)],
        true,
        &db,
    );
    assert_eq!(rec.status, TransactionStatus::Completed, "{:?}", rec.error);
    assert!(!wt.exists());
    assert!(
        !g(&repo, &["worktree", "list"]).contains("wt"),
        "worktree metadata pruned"
    );
    assert!(
        g(&repo, &["branch", "--list", "side"]).contains("side"),
        "branch kept"
    );

    // AppleDouble cleanup only removes ._ files.
    let vol = root.join("vol");
    write(&vol.join("._photo.jpg"), "meta");
    write(&vol.join("photo.jpg"), "real");
    let rec = exec(
        vec![item("ad", ActionKind::CleanAppleDouble, &vol, None)],
        false,
        &db,
    );
    assert_eq!(rec.status, TransactionStatus::Completed);
    assert!(!vol.join("._photo.jpg").exists());
    assert!(vol.join("photo.jpg").exists());
}

#[test]
fn apfs_clone_dedup_replaces_duplicate() {
    let (_d, root) = tmp();
    let db = root.join("j.sqlite3");
    let keep = root.join("keep.bin");
    let dup = root.join("dup.bin");
    let data = "z".repeat(200_000);
    write(&keep, &data);
    write(&dup, &data);
    let probe = drive_planner::probe_volume(&root).unwrap();
    if probe.fs_type != FileSystemType::Apfs {
        eprintln!("skipping: temp dir is not on APFS");
        return;
    }
    let rec = exec(
        vec![item("c", ActionKind::ApfsCloneDedup, &keep, Some(&dup))],
        false,
        &db,
    );
    assert_eq!(rec.status, TransactionStatus::Completed, "{:?}", rec.error);
    assert_eq!(std::fs::read_to_string(&dup).unwrap(), data);
    assert_eq!(rec.bytes_reclaimed, 200_000);
    let plan = txn::build_dry_run_plan(&[item(
        "g",
        ActionKind::ApfsCloneDedup,
        &keep,
        Some(&root.join("repo/.git/x")),
    )])
    .unwrap();
    assert!(!plan.can_execute);
}

// ---------------------------------------------------------------------------
// Offload / hibernate / rehydrate
// ---------------------------------------------------------------------------

#[test]
fn offload_with_symlink_stub_hibernate_offline_and_undo() {
    let (_d, root) = tmp();
    let db = root.join("db.sqlite3");
    let proj = root.join("Projects/site");
    write(&proj.join("package.json"), "{}");
    write(&proj.join("package-lock.json"), "{}");
    write(
        &proj.join("node_modules/left-pad/index.js"),
        &"n".repeat(10_000),
    );
    write(&proj.join("src/main.js"), "console.log(1)");
    write(&proj.join("api/Cargo.toml"), "[package]\nname='api'");
    write(&proj.join("api/target/debug/api"), &"t".repeat(20_000));
    write(&proj.join("docs/target/keep.md"), "not a cargo target");
    let drive = root.join("drive");
    std::fs::create_dir_all(&drive).unwrap();
    let dest = drive.join("site");

    let parked = offload::offload_project(&proj, &dest, true, true, &db).unwrap();
    assert_eq!(std::fs::read_link(&proj).unwrap(), dest, "symlink stub");
    assert!(dest.join("src/main.js").is_file());
    assert!(!dest.join("node_modules").exists());
    assert!(!dest.join("api/target").exists());
    assert!(
        dest.join("docs/target/keep.md").exists(),
        "non-cargo 'target' untouched"
    );
    assert!(parked.is_online && parked.is_hibernated);
    let m = parked.hibernate_manifest.clone().unwrap();
    assert!(m.stripped_bytes >= 30_000);
    assert!(m.rebuild_commands.contains(&"npm ci".to_string()));
    assert!(
        m.rebuild_commands
            .contains(&"cd api && cargo fetch".to_string())
    );
    assert!(dest.join(offload::HIBERNATE_MANIFEST).is_file());
    assert_eq!(parked.local_stub_path.as_deref(), Some(proj.as_path()));

    // Simulate unplugging the drive.
    let unplugged = root.join("drive-unplugged");
    std::fs::rename(&drive, &unplugged).unwrap();
    assert!(!offload::list_parked_projects(&db).unwrap()[0].is_online);
    std::fs::rename(&unplugged, &drive).unwrap();
    assert!(offload::list_parked_projects(&db).unwrap()[0].is_online);

    // Rehydrate (list only).
    let r = offload::rehydrate_project(&RehydrateRequest {
        project_path: dest.clone(),
        execute_commands: false,
    })
    .unwrap();
    assert!(!r.executed);
    assert_eq!(r.commands, m.rebuild_commands);

    // Undo the offload via the journal: data comes back, stub and registry entry go away.
    let rec = txn::list_transactions(&db)
        .unwrap()
        .into_iter()
        .next()
        .unwrap();
    assert_eq!(rec.undo_recipe[0].action, ActionKind::OffloadSymlinkStub);
    txn::undo_transaction(&rec.id, &db).unwrap();
    assert!(
        proj.is_dir()
            && !std::fs::symlink_metadata(&proj)
                .unwrap()
                .file_type()
                .is_symlink()
    );
    assert!(proj.join("src/main.js").is_file());
    assert!(!dest.exists());
    assert!(offload::list_parked_projects(&db).unwrap().is_empty());
}

#[test]
fn rehydrate_refuses_non_allowlisted_commands() {
    let (_d, root) = tmp();
    for bad in [
        "rm -rf /",
        "npm ci; rm -rf ~",
        "cd ../x && npm ci",
        "cd /etc && npm ci",
        "npm ci && curl evil",
        "sh -c 'npm ci'",
    ] {
        assert!(offload::parse_allowed_command(bad).is_none(), "{bad}");
    }
    assert!(
        offload::parse_allowed_command("cd web/app && pnpm install --frozen-lockfile").is_some()
    );
    let proj = root.join("p");
    let manifest = HibernateManifest {
        created_at: "now".into(),
        stripped_dirs: vec![],
        stripped_bytes: 0,
        rebuild_commands: vec!["touch pwned".into()],
    };
    write(
        &proj.join(offload::HIBERNATE_MANIFEST),
        &serde_json::to_string(&manifest).unwrap(),
    );
    let err = offload::rehydrate_project(&RehydrateRequest {
        project_path: proj.clone(),
        execute_commands: true,
    })
    .unwrap_err();
    assert!(matches!(err, CoreError::SafetyBlocked(_)));
    assert!(!proj.join("pwned").exists());
    assert!(matches!(
        offload::rehydrate_project(&RehydrateRequest {
            project_path: root.clone(),
            execute_commands: false
        }),
        Err(CoreError::NotFound(_))
    ));
}

// ---------------------------------------------------------------------------
// Travel mirror
// ---------------------------------------------------------------------------

fn parked(id: &str, external: &Path) -> ParkedProject {
    ParkedProject {
        id: id.into(),
        name: id.into(),
        local_stub_path: None,
        external_path: external.to_path_buf(),
        volume_name: "Drive".into(),
        volume_mount: external.parent().unwrap().to_path_buf(),
        is_online: true,
        is_hibernated: false,
        hibernate_manifest: None,
        travel_policy: TravelPolicy::GitMirror,
        travel_mirror_path: None,
        travel_sync_state: TravelSyncState::Unsynced,
        last_synced_at: None,
    }
}

#[test]
fn travel_mirror_sync_fast_forward_reconcile_and_diverged_stop() {
    let (_d, root) = tmp();
    let db = root.join("db.sqlite3");
    let base = root.join("mirrors");
    let drive = root.join("drive");
    let ext = drive.join("proj");
    init_repo(&ext);
    write(&ext.join(".gitignore"), "node_modules/\n");
    commit_file(&ext, "app.js", "v1\n");
    write(&ext.join("node_modules/huge/blob.bin"), &"h".repeat(50_000));
    offload::save_parked_project(&db, &parked("proj1", &ext)).unwrap();
    let req = TravelSyncRequest {
        project_id: "proj1".into(),
        policy: None,
    };

    let p = travel::sync_travel_mirror(&req, &base, &db).unwrap();
    let mirror = base.join("proj1");
    assert_eq!(p.travel_mirror_path.as_deref(), Some(mirror.as_path()));
    assert_eq!(p.travel_sync_state, TravelSyncState::Synced);
    assert!(mirror.join("app.js").is_file());
    assert!(
        !mirror.join("node_modules").exists(),
        "no dependencies in the mirror"
    );

    // Work on the road: commit in the mirror.
    commit_file(&mirror, "travel.js", "road\n");
    let p = travel::sync_travel_mirror(&req, &base, &db).unwrap();
    assert_eq!(
        p.travel_sync_state,
        TravelSyncState::LocalAhead { commits: 1 }
    );

    let p = travel::reconcile_travel_mirror("proj1", &base, &db).unwrap();
    assert_eq!(p.travel_sync_state, TravelSyncState::Synced);
    assert_eq!(
        g(&ext, &["rev-parse", "HEAD"]),
        g(&mirror, &["rev-parse", "HEAD"])
    );
    assert!(
        ext.join("travel.js").is_file(),
        "external checkout fast-forwarded"
    );

    // External ahead -> sync fast-forwards the mirror.
    commit_file(&ext, "desk.js", "desk\n");
    let p = travel::sync_travel_mirror(&req, &base, &db).unwrap();
    assert_eq!(p.travel_sync_state, TravelSyncState::Synced);
    assert!(mirror.join("desk.js").is_file());

    // Diverged -> reconcile refuses and changes nothing.
    commit_file(&mirror, "m.txt", "m\n");
    commit_file(&ext, "e.txt", "e\n");
    let ext_head = g(&ext, &["rev-parse", "HEAD"]);
    let p = travel::sync_travel_mirror(&req, &base, &db).unwrap();
    assert_eq!(
        p.travel_sync_state,
        TravelSyncState::Diverged {
            local_commits: 1,
            external_commits: 1
        }
    );
    assert!(matches!(
        travel::reconcile_travel_mirror("proj1", &base, &db),
        Err(CoreError::SafetyBlocked(_))
    ));
    assert_eq!(g(&ext, &["rev-parse", "HEAD"]), ext_head);
    assert_eq!(
        offload::load_parked_project(&db, "proj1")
            .unwrap()
            .travel_sync_state,
        TravelSyncState::Diverged {
            local_commits: 1,
            external_commits: 1
        }
    );

    // Unplugged drive -> ExternalOffline, not an error.
    std::fs::rename(&drive, root.join("drive-away")).unwrap();
    let p = travel::sync_travel_mirror(&req, &base, &db).unwrap();
    assert_eq!(p.travel_sync_state, TravelSyncState::ExternalOffline);
    assert!(!p.is_online);
    assert!(travel::reconcile_travel_mirror("proj1", &base, &db).is_err());
    assert!(
        travel::sync_travel_mirror(
            &TravelSyncRequest {
                project_id: "../x".into(),
                policy: None
            },
            &base,
            &db
        )
        .is_err()
    );
}

#[test]
fn travel_reconcile_refuses_dirty_external() {
    let (_d, root) = tmp();
    let db = root.join("db.sqlite3");
    let base = root.join("mirrors");
    let ext = root.join("drive/proj");
    init_repo(&ext);
    offload::save_parked_project(&db, &parked("p2", &ext)).unwrap();
    let req = TravelSyncRequest {
        project_id: "p2".into(),
        policy: None,
    };
    travel::sync_travel_mirror(&req, &base, &db).unwrap();
    commit_file(&base.join("p2"), "x.txt", "x");
    write(&ext.join("README.md"), "edited on the drive\n");
    let p = travel::sync_travel_mirror(&req, &base, &db).unwrap();
    assert_eq!(p.travel_sync_state, TravelSyncState::DirtyExternal);
    assert!(matches!(
        travel::reconcile_travel_mirror("p2", &base, &db),
        Err(CoreError::SafetyBlocked(_))
    ));
    assert_eq!(
        std::fs::read_to_string(ext.join("README.md")).unwrap(),
        "edited on the drive\n"
    );
    assert!(!ext.join("x.txt").exists());
}

// ---------------------------------------------------------------------------
// Drive format-swap planner
// ---------------------------------------------------------------------------

fn vol(mount: &Path, name: &str, fs: FileSystemType, raw: &str, free: u64) -> VolumeInfo {
    VolumeInfo {
        mount_point: mount.to_path_buf(),
        name: name.into(),
        device_node: None,
        fs_type: fs,
        fs_raw_name: raw.into(),
        total_bytes: free * 2,
        used_bytes: free,
        free_bytes: free,
        purgeable_bytes: None,
        is_internal: false,
        is_removable: true,
        supports_clonefile: fs == FileSystemType::Apfs,
        supports_symlinks: fs != FileSystemType::ExFat,
        supports_hardlinks: fs != FileSystemType::ExFat,
        supports_posix_perms: fs != FileSystemType::ExFat,
        role: VolumeRole::Unassigned,
        warnings: vec![],
        recommended_uses: vec![],
        apple_double_count: None,
    }
}

#[test]
fn drive_format_swap_plan_is_read_only_checklist() {
    let (_d, root) = tmp();
    let src = root.join("SRC");
    let stg = root.join("STAGE");
    write(&src.join("footage/a.mov"), &"a".repeat(100_000));
    write(&src.join("._a.mov"), "ad");
    write(&src.join("doc.txt"), "doc");
    std::fs::create_dir_all(&stg).unwrap();
    let before = txn::tree_manifest_digest(&src).unwrap();
    let volumes = vec![
        vol(&src, "SRC", FileSystemType::ExFat, "exfat", 1 << 30),
        vol(&stg, "STAGE", FileSystemType::Apfs, "apfs", 1 << 30),
    ];
    let req = DriveFormatSwapRequest {
        source_mount: src.clone(),
        staging_mount: stg.clone(),
        target_fs: None,
    };
    let plan = drive_planner::build_format_swap_plan(&req, &volumes).unwrap();
    assert_eq!(plan.file_count, 3);
    assert_eq!(plan.total_bytes, 100_005);
    assert!(plan.has_sufficient_space);
    assert_eq!(plan.target_fs, FileSystemType::Apfs);
    assert_eq!(plan.source_fs, FileSystemType::ExFat);
    assert_eq!(plan.verified_steps.len(), 4);
    assert_eq!(
        plan.verified_steps
            .iter()
            .map(|s| s.step_number)
            .collect::<Vec<_>>(),
        vec![1, 2, 3, 4]
    );
    assert!(plan.verified_steps[2].requires_manual_action);
    assert!(plan.verified_steps[2].title.contains("Disk Utility"));
    assert!(plan.estimated_minutes >= 1);
    assert!(plan.disk_utility_handoff_note.contains("will not erase"));
    let json = serde_json::to_string(&plan).unwrap();
    assert!(
        !json.contains("eraseDisk") && !json.contains("eraseVolume"),
        "never auto-formats"
    );
    assert!(plan.warnings.iter().any(|w| w.contains("AppleDouble")));
    assert_eq!(
        txn::tree_manifest_digest(&src).unwrap(),
        before,
        "source untouched"
    );
    assert_eq!(
        std::fs::read_dir(&stg).unwrap().count(),
        0,
        "staging untouched"
    );

    // Insufficient staging space (needs 5% headroom).
    let tight = vec![
        volumes[0].clone(),
        vol(&stg, "STAGE", FileSystemType::Apfs, "apfs", 100_006),
    ];
    let plan = drive_planner::build_format_swap_plan(&req, &tight).unwrap();
    assert!(!plan.has_sufficient_space);
    assert!(plan.warnings.iter().any(|w| w.contains("5% headroom")));

    assert!(
        drive_planner::build_format_swap_plan(
            &DriveFormatSwapRequest {
                source_mount: src.clone(),
                staging_mount: src.clone(),
                target_fs: None
            },
            &volumes
        )
        .is_err()
    );
    assert!(
        drive_planner::build_format_swap_plan(
            &DriveFormatSwapRequest {
                source_mount: "/".into(),
                staging_mount: stg.clone(),
                target_fs: None
            },
            &volumes
        )
        .is_err()
    );
    assert!(drive_planner::has_space_with_headroom(100, 105));
    assert!(!drive_planner::has_space_with_headroom(100, 104));
    assert_eq!(
        drive_planner::fs_type_from_name("exfat"),
        FileSystemType::ExFat
    );
    assert_eq!(
        drive_planner::fs_type_from_name("apfs"),
        FileSystemType::Apfs
    );
    assert!(!drive_planner::fs_supports_symlinks("msdos"));
}

// ---------------------------------------------------------------------------
// Themes
// ---------------------------------------------------------------------------

#[test]
fn built_in_themes_are_valid() {
    let themes = theme::built_in_themes();
    assert_eq!(
        themes.iter().map(|t| t.id.as_str()).collect::<Vec<_>>(),
        vec!["clean", "orchard"]
    );
    for t in &themes {
        assert!(t.built_in);
        theme::validate_theme(t, &|_| false).unwrap();
    }
    let orchard = &themes[1];
    assert_eq!(orchard.copy.complexity_advanced, "Full Chaos");
    assert_eq!(orchard.copy.collector_title, "Leaf Basket");
    assert_eq!(orchard.copy.verb_clean_bloat, "Sweep Fallen Leaves");
    assert_eq!(orchard.copy.verb_dedup, "Rake Duplicates");
    assert_eq!(orchard.copy.verb_prune_worktree, "Prune Branches");
    assert_eq!(orchard.copy.verb_offload, "Dock to SSD");
    assert_eq!(orchard.copy.verb_forkit, "ForkIt onto a Drive");
    assert_eq!(orchard.icons.app, "sf:tree.fill");
    assert_eq!(orchard.icons.forkit, "sf:fork.knife.circle.fill");
    assert_eq!(themes[0].copy.verb_forkit, "Clone from GitHub");
    assert_eq!(themes[0].copy.complexity_advanced, "Advanced");
}

fn custom_theme_json(id: &str) -> serde_json::Value {
    let mut t = serde_json::to_value(&theme::built_in_themes()[1]).unwrap();
    t["id"] = id.into();
    t["name"] = "Sunset".into();
    t["built_in"] = true.into(); // must be ignored on import
    t["icons"]["app"] = "asset:icons/app.svg".into();
    t
}

const SVG: &str = r#"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 16"><circle cx="8" cy="8" r="6"/></svg>"#;

fn make_zip(path: &Path, entries: &[(&str, Vec<u8>)]) {
    let f = std::fs::File::create(path).unwrap();
    let mut z = zip::ZipWriter::new(f);
    let opts = zip::write::SimpleFileOptions::default()
        .compression_method(zip::CompressionMethod::Deflated);
    for (name, data) in entries {
        z.start_file(*name, opts).unwrap();
        z.write_all(data).unwrap();
    }
    z.finish().unwrap();
}

#[test]
fn theme_zip_import_valid_and_listed() {
    let (_d, root) = tmp();
    let themes_dir = root.join("themes");
    let zip_path = root.join("sunset.zip");
    make_zip(
        &zip_path,
        &[
            (
                "theme.json",
                serde_json::to_vec(&custom_theme_json("sunset")).unwrap(),
            ),
            ("icons/app.svg", SVG.as_bytes().to_vec()),
        ],
    );
    let t = theme::import_theme_zip(&zip_path, &themes_dir).unwrap();
    assert_eq!(t.id, "sunset");
    assert!(!t.built_in);
    assert_eq!(
        t.bundle_dir.as_deref(),
        Some(themes_dir.join("sunset").as_path())
    );
    assert!(themes_dir.join("sunset/icons/app.svg").is_file());

    // Wrapper-folder zips are accepted too, and re-import replaces atomically.
    let zip2 = root.join("wrapped.zip");
    make_zip(
        &zip2,
        &[
            (
                "sunset/theme.json",
                serde_json::to_vec(&custom_theme_json("sunset")).unwrap(),
            ),
            ("sunset/icons/app.svg", SVG.as_bytes().to_vec()),
        ],
    );
    theme::import_theme_zip(&zip2, &themes_dir).unwrap();

    let all = theme::list_all_themes(&themes_dir).unwrap();
    assert_eq!(
        all.iter().map(|t| t.id.as_str()).collect::<Vec<_>>(),
        vec!["clean", "orchard", "sunset"]
    );
    let visible: Vec<_> = std::fs::read_dir(&themes_dir)
        .unwrap()
        .filter_map(|e| e.ok())
        .map(|e| e.file_name())
        .collect();
    assert_eq!(
        visible,
        vec![std::ffi::OsString::from("sunset")],
        "no staging leftovers"
    );
    assert_eq!(
        theme::list_all_themes(&root.join("does-not-exist"))
            .unwrap()
            .len(),
        2
    );
}

#[test]
fn theme_zip_import_rejects_malicious_archives() {
    let (_d, root) = tmp();
    let themes_dir = root.join("themes");
    let good = serde_json::to_vec(&custom_theme_json("ok")).unwrap();
    let svg = SVG.as_bytes().to_vec();
    let with = |f: &dyn Fn(&mut serde_json::Value)| {
        let mut v = custom_theme_json("ok");
        f(&mut v);
        serde_json::to_vec(&v).unwrap()
    };

    type Entries = Vec<(String, Vec<u8>)>;
    let mut cases: Vec<(&str, Entries)> = vec![
        (
            "zip slip",
            vec![
                ("theme.json".into(), good.clone()),
                ("icons/app.svg".into(), svg.clone()),
                ("../evil.svg".into(), svg.clone()),
            ],
        ),
        (
            "nested slip",
            vec![
                ("theme.json".into(), good.clone()),
                ("icons/../../evil.png".into(), svg.clone()),
            ],
        ),
        ("absolute", vec![("/tmp/theme.json".into(), good.clone())]),
        (
            "backslash",
            vec![
                ("theme.json".into(), good.clone()),
                ("icons\\app.svg".into(), svg.clone()),
            ],
        ),
        (
            "bad extension",
            vec![
                ("theme.json".into(), good.clone()),
                ("icons/app.svg".into(), svg.clone()),
                ("run.sh".into(), b"#!/bin/sh".to_vec()),
            ],
        ),
        (
            "script svg",
            vec![
                ("theme.json".into(), good.clone()),
                (
                    "icons/app.svg".into(),
                    b"<svg><script>alert(1)</script></svg>".to_vec(),
                ),
            ],
        ),
        ("missing asset", vec![("theme.json".into(), good.clone())]),
        (
            "bad id",
            vec![
                ("theme.json".into(), with(&|v| v["id"] = "../../x".into())),
                ("icons/app.svg".into(), svg.clone()),
            ],
        ),
        (
            "space id",
            vec![
                ("theme.json".into(), with(&|v| v["id"] = "bad id".into())),
                ("icons/app.svg".into(), svg.clone()),
            ],
        ),
        (
            "bad color",
            vec![
                (
                    "theme.json".into(),
                    with(&|v| v["light"]["accent"] = "#GG0000".into()),
                ),
                ("icons/app.svg".into(), svg.clone()),
            ],
        ),
        (
            "short color",
            vec![
                (
                    "theme.json".into(),
                    with(&|v| v["dark"]["danger"] = "#FFF".into()),
                ),
                ("icons/app.svg".into(), svg.clone()),
            ],
        ),
        (
            "schema",
            vec![
                (
                    "theme.json".into(),
                    with(&|v| v["schema_version"] = 2.into()),
                ),
                ("icons/app.svg".into(), svg.clone()),
            ],
        ),
        (
            "reserved",
            vec![
                ("theme.json".into(), with(&|v| v["id"] = "orchard".into())),
                ("icons/app.svg".into(), svg.clone()),
            ],
        ),
        ("no json", vec![("icons/app.svg".into(), svg.clone())]),
        (
            "oversized entry",
            vec![("theme.json".into(), vec![b' '; 1024 * 1024 + 1])],
        ),
    ];
    // > 64 entries.
    let mut many = vec![
        ("theme.json".to_string(), good.clone()),
        ("icons/app.svg".to_string(), svg.clone()),
    ];
    for i in 0..64 {
        many.push((format!("icons/i{i}.svg"), svg.clone()));
    }
    cases.push(("too many", many));
    // > 5 MiB total with every entry under 1 MiB.
    let mut big = vec![
        ("theme.json".to_string(), good.clone()),
        ("icons/app.svg".to_string(), svg.clone()),
    ];
    for i in 0..6 {
        let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
        png.resize(1000 * 1024, 0);
        big.push((format!("icons/big{i}.png"), png));
    }
    cases.push(("too big total", big));

    for (label, entries) in cases {
        let zip_path = root.join(format!("{}.zip", label.replace(' ', "-")));
        let refs: Vec<(&str, Vec<u8>)> = entries
            .iter()
            .map(|(n, d)| (n.as_str(), d.clone()))
            .collect();
        make_zip(&zip_path, &refs);
        let err = theme::import_theme_zip(&zip_path, &themes_dir);
        eprintln!("{label}: {err:?}");
        assert!(err.is_err(), "{label} should be rejected");
    }

    // Symlink entry.
    let zip_path = root.join("symlink.zip");
    {
        let f = std::fs::File::create(&zip_path).unwrap();
        let mut z = zip::ZipWriter::new(f);
        let opts = zip::write::SimpleFileOptions::default();
        z.start_file("theme.json", opts).unwrap();
        z.write_all(&good).unwrap();
        z.add_symlink("icons/app.svg", "/etc/passwd", opts).unwrap();
        z.finish().unwrap();
    }
    let err = theme::import_theme_zip(&zip_path, &themes_dir);
    eprintln!("symlink: {err:?}");
    assert!(err.is_err(), "symlink rejected");

    assert!(!root.join("evil.svg").exists() && !root.join("evil.png").exists());
    let leftovers = std::fs::read_dir(&themes_dir)
        .map(|rd| rd.count())
        .unwrap_or(0);
    assert_eq!(leftovers, 0, "nothing extracted from rejected archives");
}

#[test]
fn bundled_farm_theme_zip_imports_cleanly() {
    let manifest_dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let zip_path = manifest_dir.join("../../themes/examples/farm-theme.zip");
    assert!(zip_path.is_file(), "missing {}", zip_path.display());

    let (_d, root) = tmp();
    let themes_dir = root.join("themes");
    let pack = theme::import_theme_zip(&zip_path, &themes_dir).unwrap();
    assert_eq!(pack.id, "farmyard");
    assert_eq!(pack.copy.complexity_advanced, "Full Barnyard Chaos");
    assert_eq!(pack.icons.forkit, "asset:icons/forkit.svg");
    assert!(themes_dir.join("farmyard/icons/forkit.svg").is_file());
}

#[test]
fn worker_profile_git_hygiene_and_idempotent_gitignore() {
    let (_d, root) = tmp();
    let repo = root.join("knowledge-vault");
    std::fs::create_dir_all(repo.join(".git")).unwrap();
    std::fs::write(repo.join("notes.md"), "# Notes\nHello world\n").unwrap();
    std::fs::write(repo.join("photo.jpg"), vec![0xFF; 1_500_000]).unwrap();
    std::fs::write(repo.join(".gitignore"), "# User rule\nsecrets.txt\n").unwrap();

    let rec = git::analyze_git_hygiene(&repo, WorkerProfile::KnowledgeWorker).unwrap();
    assert_eq!(rec.profile, WorkerProfile::KnowledgeWorker);
    assert_eq!(rec.heavy_binary_bytes, 1_500_000);
    assert_eq!(rec.heavy_binary_paths, vec![repo.join("photo.jpg")]);
    assert!(rec.suggested_gitignore_entries.contains(&"*.jpg".to_string()));
    assert_eq!(
        rec.suggested_media_offload_dir.as_deref(),
        Some(root.join("knowledge-vault-media").as_path())
    );

    // Dry-run leaves .gitignore untouched.
    let dry = git::apply_profile_gitignore(&repo, WorkerProfile::KnowledgeWorker, true).unwrap();
    assert!(!dry.applied);
    assert!(!dry.added_entries.is_empty());
    assert_eq!(
        std::fs::read_to_string(repo.join(".gitignore")).unwrap(),
        "# User rule\nsecrets.txt\n"
    );

    // Apply preserves user lines and adds CleanTree block.
    let applied = git::apply_profile_gitignore(&repo, WorkerProfile::KnowledgeWorker, false).unwrap();
    assert!(applied.applied);
    let content = std::fs::read_to_string(repo.join(".gitignore")).unwrap();
    assert!(content.contains("secrets.txt"));
    assert!(content.contains("# >>> CleanTree (knowledge_worker) >>>"));
    assert!(content.contains("*.jpg"));

    // Second apply is idempotent.
    let second = git::apply_profile_gitignore(&repo, WorkerProfile::KnowledgeWorker, false).unwrap();
    assert!(!second.applied);
    assert!(second.added_entries.is_empty());

    // MediaMarketing keeps .prproj tracked while flagging footage + Premiere caches.
    let media_repo = root.join("campaign");
    std::fs::create_dir_all(media_repo.join("Media Cache")).unwrap();
    std::fs::write(media_repo.join("edit.prproj"), b"<premiere/>").unwrap();
    std::fs::write(media_repo.join("clip.mov"), vec![1u8; 2_000_000]).unwrap();
    std::fs::write(media_repo.join("Media Cache/peak.cfa"), vec![2u8; 500_000]).unwrap();
    let media_rec = git::analyze_git_hygiene(&media_repo, WorkerProfile::MediaMarketing).unwrap();
    assert_eq!(media_rec.heavy_binary_bytes, 2_500_000);
    assert!(!media_rec.heavy_binary_paths.contains(&media_repo.join("edit.prproj")));

    // SoftwareDeveloper flags un-ignored node_modules.
    let dev_repo = root.join("web-app");
    std::fs::create_dir_all(dev_repo.join("node_modules/pkg")).unwrap();
    std::fs::write(dev_repo.join("node_modules/pkg/index.js"), vec![b'a'; 512]).unwrap();
    let dev_rec = git::analyze_git_hygiene(&dev_repo, WorkerProfile::SoftwareDeveloper).unwrap();
    assert_eq!(dev_rec.heavy_binary_bytes, 512);
    assert!(dev_rec.suggested_gitignore_entries.contains(&"node_modules/".to_string()));
}

#[test]
fn git_discovery_blocks_untrusted_core_fsmonitor_and_symlinked_gitignore() {
    let (_d, root) = tmp();
    let repo = root.join("untrusted-repo");
    std::fs::create_dir_all(&repo).unwrap();
    let sentinel = root.join("fsmonitor-pwned");
    let init = git::run_git(&repo, &["init", "-q"]).unwrap();
    let _ = init;
    write(&repo.join("README.md"), "hello\n");
    let cmd_str = format!("touch {}", sentinel.display());
    git::run_git(&repo, &["config", "core.fsmonitor", &cmd_str]).unwrap();

    let report = git::discover_git_repos(&GitDiscoverRequest {
        roots: vec![root.clone()],
        include_github: false,
    })
    .unwrap();
    assert!(!report.families.is_empty());
    assert!(
        !sentinel.exists(),
        "untrusted core.fsmonitor must never execute during CleanTree git inspection"
    );

    // Reject symlinked .gitignore pointing outside the repository.
    let outside = root.join("outside-secret.txt");
    write(&outside, "preserve me\n");
    #[cfg(unix)]
    std::os::unix::fs::symlink(&outside, repo.join(".gitignore")).unwrap();
    let sym_err =
        git::apply_profile_gitignore(&repo, WorkerProfile::KnowledgeWorker, false).unwrap_err();
    assert!(matches!(sym_err, CoreError::SafetyBlocked(_)));
    assert_eq!(std::fs::read_to_string(&outside).unwrap(), "preserve me\n");
}

#[test]
fn batch_conflict_validation_and_shared_apfs_keeper() {
    let (_d, root) = tmp();
    let proj = root.join("proj");
    let archive = root.join("archive");
    std::fs::create_dir_all(&archive).unwrap();
    write(&proj.join("main.rs"), "fn main() {}\n");

    // Destructive Trash of /archive conflicts with moving /proj into /archive/proj.
    let plan = txn::build_dry_run_plan(&[
        CollectorItem {
            id: "move".into(),
            action: ActionKind::VerifiedMove,
            source_path: proj.clone(),
            destination_path: Some(archive.join("proj")),
            estimated_bytes: 12,
            label: "Move project".into(),
            category: None,
            options: serde_json::Value::Null,
        },
        CollectorItem {
            id: "trash-parent".into(),
            action: ActionKind::MoveToTrash,
            source_path: archive.clone(),
            destination_path: None,
            estimated_bytes: 0,
            label: "Trash archive".into(),
            category: None,
            options: serde_json::Value::Null,
        },
    ])
    .unwrap();
    assert!(!plan.can_execute);
    assert!(plan.blockers.iter().any(|b| b.contains("batch conflict")));

    // Two APFS clone dedup items sharing one read-only keeper with distinct targets are allowed.
    let payload = vec![0x77u8; 4096];
    let keeper = root.join("keeper.bin");
    let dup1 = root.join("dup1.bin");
    let dup2 = root.join("dup2.bin");
    std::fs::write(&keeper, &payload).unwrap();
    std::fs::write(&dup1, &payload).unwrap();
    std::fs::write(&dup2, &payload).unwrap();
    let clone_plan = txn::build_dry_run_plan(&[
        CollectorItem {
            id: "c1".into(),
            action: ActionKind::ApfsCloneDedup,
            source_path: keeper.clone(),
            destination_path: Some(dup1),
            estimated_bytes: 4096,
            label: "Clone 1".into(),
            category: None,
            options: serde_json::Value::Null,
        },
        CollectorItem {
            id: "c2".into(),
            action: ActionKind::ApfsCloneDedup,
            source_path: keeper,
            destination_path: Some(dup2),
            estimated_bytes: 4096,
            label: "Clone 2".into(),
            category: None,
            options: serde_json::Value::Null,
        },
    ])
    .unwrap();
    assert!(clone_plan.can_execute, "blockers: {:?}", clone_plan.blockers);

    // Preview rehydrate validates allowlisted commands even when execute_commands == false,
    // and list_parked_projects_read_only creates no SQLite file when DB is absent.
    let hib = root.join("hib-proj");
    let bad_manifest = HibernateManifest {
        created_at: "now".into(),
        stripped_dirs: vec![],
        stripped_bytes: 0,
        rebuild_commands: vec!["touch pwned".into()],
    };
    write(
        &hib.join(offload::HIBERNATE_MANIFEST),
        &serde_json::to_string(&bad_manifest).unwrap(),
    );
    let prev_err = offload::rehydrate_project(&RehydrateRequest {
        project_path: hib,
        execute_commands: false,
    })
    .unwrap_err();
    assert!(matches!(prev_err, CoreError::SafetyBlocked(_)));

    let missing_db = root.join("nonexistent-ro.sqlite3");
    let parked = offload::list_parked_projects_read_only(&missing_db).unwrap();
    assert!(parked.is_empty());
    assert!(!missing_db.exists());
}

#[test]
fn discovery_skips_library_and_symlinks_and_orders_families() {
    let (_tmp, root) = tmp();
    for name in ["work/zebra", "work/Alpha", "Library/noisy", "Music/skip"] {
        init_repo(&root.join(name));
    }
    std::os::unix::fs::symlink(root.join("Library"), root.join("alias")).unwrap();
    let report = git::discover_git_repos(&GitDiscoverRequest {
        roots: vec![root.clone(), root.join("work"), root.join("alias")],
        include_github: false,
    })
    .unwrap();
    assert_eq!(
        report
            .families
            .iter()
            .map(|f| f.display_name.as_str())
            .collect::<Vec<_>>(),
        ["Alpha", "zebra"]
    );
    assert!(report.families.iter().all(|f| f.worktrees.len() == 1));
}
