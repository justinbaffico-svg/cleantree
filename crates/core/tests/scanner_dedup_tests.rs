use cleantree_core::apfs;
use cleantree_core::dedup;
use cleantree_core::detectors;
use cleantree_core::scanner::{self, ScannerBackend};
use cleantree_core::CoreError;
use cleantree_protocol::{
    BloatKind, DirNode, DupesAnalyzeRequest, FileSystemType, NleKind, NodeCategory, SafetyRating,
    ScanProgress, ScanRequest,
};
use std::fs;
use std::path::Path;
use std::sync::atomic::AtomicBool;
use std::sync::{Arc, Mutex};
use tempfile::tempdir;

#[cfg(unix)]
use std::os::unix::fs::symlink;

fn write_bytes(path: &Path, data: &[u8]) {
    if let Some(parent) = path.parent() {
        fs::create_dir_all(parent).unwrap();
    }
    fs::write(path, data).unwrap();
}

fn find_child<'a>(node: &'a DirNode, name: &str) -> Option<&'a DirNode> {
    node.children.iter().find(|c| c.name == name)
}

#[test]
fn scanner_parity_macos_bulk_vs_fallback() {
    let dir = tempdir().unwrap();
    let root = dir.path();

    write_bytes(&root.join("alpha.rs"), b"fn main() { println!(\"hello\"); }\n");
    write_bytes(&root.join("empty.txt"), b"");
    write_bytes(&root.join(".hidden_file"), &vec![b'h'; 4096]);
    write_bytes(&root.join("sub/nested.mp4"), &vec![0xAB; 65_536]);
    write_bytes(&root.join("sub/deep/doc.pdf"), &vec![0xCD; 12_345]);

    // Circular symlink must never be followed and must match across both backends.
    #[cfg(unix)]
    {
        symlink(root, root.join("sub/loop_to_root")).unwrap();
        symlink(root.join("alpha.rs"), root.join("link_to_alpha")).unwrap();
    }

    let req = ScanRequest {
        incremental: false,
        roots: vec![root.to_path_buf()],
        include_hidden: true,
        max_depth: None,
        detect_video: false,
        detect_apfs_snapshots: false,
    };

    let cancel = AtomicBool::new(false);
    let fallback_sum =
        scanner::scan_paths_with_backend(&req, &cancel, None, ScannerBackend::Fallback).unwrap();

    #[cfg(target_os = "macos")]
    {
        let bulk_sum =
            scanner::scan_paths_with_backend(&req, &cancel, None, ScannerBackend::MacOsBulk)
                .unwrap();

        assert_eq!(bulk_sum.total_logical_bytes, fallback_sum.total_logical_bytes);
        assert_eq!(bulk_sum.total_physical_bytes, fallback_sum.total_physical_bytes);
        assert_eq!(bulk_sum.total_files, fallback_sum.total_files);
        assert_eq!(bulk_sum.total_dirs, fallback_sum.total_dirs);
        assert_eq!(bulk_sum.category_totals, fallback_sum.category_totals);

        let b_root = &bulk_sum.roots[0];
        let f_root = &fallback_sum.roots[0];
        assert_tree_parity(b_root, f_root);
    }

    assert!(fallback_sum.total_logical_bytes >= 65_536 + 12_345 + 4096);
    assert_eq!(fallback_sum.roots[0].children.len(), 5);
}

#[cfg(target_os = "macos")]
fn assert_tree_parity(a: &DirNode, b: &DirNode) {
    assert_eq!(a.name, b.name);
    assert_eq!(a.path, b.path);
    assert_eq!(a.is_dir, b.is_dir);
    assert_eq!(a.is_symlink, b.is_symlink);
    assert_eq!(a.logical_bytes, b.logical_bytes, "logical mismatch at {:?}", a.path);
    assert_eq!(a.physical_bytes, b.physical_bytes, "physical mismatch at {:?}", a.path);
    assert_eq!(a.file_count, b.file_count);
    assert_eq!(a.dir_count, b.dir_count);
    assert_eq!(a.inode, b.inode);
    assert_eq!(a.hardlink_count, b.hardlink_count);
    assert_eq!(a.category, b.category);
    assert_eq!(a.badges, b.badges);
    assert_eq!(a.created_at, b.created_at);
    assert_eq!(a.modified_at, b.modified_at);
    assert_eq!(a.children.len(), b.children.len());
    for (ca, cb) in a.children.iter().zip(b.children.iter()) {
        assert_tree_parity(ca, cb);
    }
}

#[test]
fn scanner_handles_weird_filenames_safely() {
    let dir = tempdir().unwrap();
    let root = dir.path();

    // Classic macOS custom folder icon filename with trailing carriage return (`Icon\r`)
    write_bytes(&root.join("Icon\r"), b"icon-resource-bytes");
    write_bytes(&root.join("trailing space "), b"spaces-work");
    write_bytes(&root.join("quotes 'and' \"double\".txt"), b"quoted");
    write_bytes(&root.join("dir with\ttab/clip 🎬.mov"), &vec![7u8; 8192]);

    let req = ScanRequest {
        incremental: false,
        roots: vec![root.to_path_buf()],
        include_hidden: true,
        max_depth: None,
        detect_video: false,
        detect_apfs_snapshots: false,
    };

    let summary = scanner::scan_paths(&req, None).unwrap();
    assert_eq!(summary.total_files, 4);
    let r = &summary.roots[0];
    assert!(find_child(r, "Icon\r").is_some(), "expected Icon\\r node");
    assert!(find_child(r, "trailing space ").is_some());
    assert!(find_child(r, "quotes 'and' \"double\".txt").is_some());
    assert!(find_child(r, "dir with\ttab").is_some());
}

#[test]
fn scanner_deduplicates_hardlink_physical_bytes() {
    let dir = tempdir().unwrap();
    let root = dir.path();

    let payload = vec![0x42u8; 65_536];
    let file_a = root.join("dir_a/original.bin");
    let file_b = root.join("dir_b/hardlinked.bin");
    write_bytes(&file_a, &payload);
    fs::create_dir_all(file_b.parent().unwrap()).unwrap();
    fs::hard_link(&file_a, &file_b).unwrap();

    let req = ScanRequest {
        incremental: false,
        roots: vec![root.to_path_buf()],
        include_hidden: true,
        max_depth: None,
        detect_video: false,
        detect_apfs_snapshots: false,
    };

    let summary = scanner::scan_paths(&req, None).unwrap();
    assert_eq!(summary.total_files, 2);
    assert_eq!(summary.total_logical_bytes, 2 * 65_536);

    // Physical bytes must NOT be double-counted across hardlinks!
    let single_phys = {
        #[cfg(unix)]
        {
            use std::os::unix::fs::MetadataExt;
            fs::symlink_metadata(&file_a).unwrap().blocks() * 512
        }
        #[cfg(not(unix))]
        {
            65_536u64
        }
    };
    assert_eq!(summary.total_physical_bytes, single_phys);

    // One hardlink should have physical_bytes == single_phys, the other == 0 with "hardlink_shared".
    let node_a = find_child(find_child(&summary.roots[0], "dir_a").unwrap(), "original.bin").unwrap();
    let node_b = find_child(find_child(&summary.roots[0], "dir_b").unwrap(), "hardlinked.bin").unwrap();
    assert_eq!(node_a.physical_bytes + node_b.physical_bytes, single_phys);
    assert!(node_a.badges.iter().any(|b| b == "hardlink"));
    assert!(node_b.badges.iter().any(|b| b == "hardlink"));
    assert!(
        node_a.badges.iter().any(|b| b == "hardlink_shared")
            || node_b.badges.iter().any(|b| b == "hardlink_shared")
    );
}

#[test]
fn scanner_respects_cancel_hidden_depth_and_progress() {
    let dir = tempdir().unwrap();
    let root = dir.path();

    write_bytes(&root.join("visible.txt"), b"hello");
    write_bytes(&root.join(".secret"), b"hidden");
    write_bytes(&root.join("level1/level2/deep.txt"), b"deep");

    // 1. Progress callback fires
    let events: Arc<Mutex<Vec<ScanProgress>>> = Arc::new(Mutex::new(Vec::new()));
    let events_clone = Arc::clone(&events);
    let cb = move |p: ScanProgress| {
        events_clone.lock().unwrap().push(p);
    };

    let req = ScanRequest {
        incremental: false,
        roots: vec![root.to_path_buf()],
        include_hidden: false,
        max_depth: Some(1),
        detect_video: false,
        detect_apfs_snapshots: false,
    };

    let summary = scanner::scan_paths(&req, Some(&cb)).unwrap();
    assert!(!events.lock().unwrap().is_empty());
    // Hidden file excluded, depth 2 children truncated while size rolls up accurately
    assert!(find_child(&summary.roots[0], ".secret").is_none());
    let l1 = find_child(&summary.roots[0], "level1").unwrap();
    assert!(l1.children.is_empty());
    assert_eq!(l1.logical_bytes, 4);

    // 2. Pre-cancelled scan returns error immediately
    let cancel = AtomicBool::new(true);
    let cancelled = scanner::scan_paths_cancellable(&req, &cancel, None);
    assert!(cancelled.is_err());
}

#[test]
fn dedup_three_tier_blake3_exact_and_hardlink_exclusion() {
    let dir = tempdir().unwrap();
    let root = dir.path();

    // Build two 48 KiB files that share identical first 16 KiB + last 16 KiB,
    // differing ONLY in the middle byte -> must collide at Tier 2 and separate at Tier 3!
    let mut partial_collide_a = vec![0x11u8; 49_152];
    let mut partial_collide_b = vec![0x11u8; 49_152];
    partial_collide_a[24_000] = 0xAA;
    partial_collide_b[24_000] = 0xBB;

    write_bytes(&root.join("unique_a.bin"), &partial_collide_a);
    write_bytes(&root.join("unique_b.bin"), &partial_collide_b);

    // True exact duplicate pair (50 KiB)
    let dup_payload = vec![0x77u8; 51_200];
    write_bytes(&root.join("copies/copy_1.bin"), &dup_payload);
    write_bytes(&root.join("other/copy_2.bin"), &dup_payload);
    write_bytes(&root.join("other/copy_3.bin"), &dup_payload);

    // Hardlink pair of a unique file must NOT be reported as a duplicate needing dedup!
    let hl_payload = vec![0x99u8; 20_480];
    let hl_src = root.join("hl/a.bin");
    let hl_dst = root.join("hl/b.bin");
    write_bytes(&hl_src, &hl_payload);
    fs::hard_link(&hl_src, &hl_dst).unwrap();

    let req = DupesAnalyzeRequest {
        roots: vec![root.to_path_buf()],
        min_file_size_bytes: 4096,
        worktree_roots: Vec::new(),
    };

    let report = dedup::analyze_duplicates(&req, &[]).unwrap();
    assert_eq!(
        report.orphan_duplicates.len(),
        1,
        "only the 3-way exact duplicate should appear, not partial collisions or hardlinks"
    );
    let grp = &report.orphan_duplicates[0];
    assert_eq!(grp.file_size, 51_200);
    assert_eq!(grp.files.len(), 3);
    assert_eq!(grp.reclaimable_bytes, 2 * 51_200);
    assert_eq!(grp.blake3_hash, blake3::hash(&dup_payload).to_hex().as_str());
    assert_eq!(report.total_reclaimable_duplicate_bytes, 2 * 51_200);

    #[cfg(target_os = "macos")]
    {
        if apfs::is_path_on_apfs(root) {
            assert!(grp.apfs_clone_eligible);
            assert!(grp.apfs_volume_mount.is_some());
        }
    }
}

#[test]
fn dedup_separates_worktree_siblings_from_orphan_duplicates() {
    let dir = tempdir().unwrap();
    let root = dir.path();

    // Create a fake main git repo and a linked worktree pointing to it via `.git` file.
    let main_repo = root.join("my-app");
    let worktree_feat = root.join("my-app-feat");
    let main_git = main_repo.join(".git");
    let wt_gitdir = main_git.join("worktrees/feat");
    fs::create_dir_all(&wt_gitdir).unwrap();
    fs::write(wt_gitdir.join("commondir"), "../..\n").unwrap();

    fs::create_dir_all(&worktree_feat).unwrap();
    fs::write(
        worktree_feat.join(".git"),
        format!("gitdir: {}\n", wt_gitdir.display()),
    )
    .unwrap();

    // Tracked file duplicated across main repo + linked worktree => Class 1 worktree_siblings!
    let tracked = vec![b'T'; 16_384];
    write_bytes(&main_repo.join("src/engine.rs"), &tracked);
    write_bytes(&worktree_feat.join("src/engine.rs"), &tracked);

    // Untracked/cache file duplicated across main repo + linked worktree => Class 1 duplicated_untracked_bytes!
    let untracked = vec![b'U'; 12_288];
    write_bytes(&main_repo.join("node_modules/pkg/index.js"), &untracked);
    write_bytes(&worktree_feat.join("node_modules/pkg/index.js"), &untracked);

    // True orphan duplicate outside worktrees => Class 3 orphan_duplicates!
    let orphan = vec![b'O'; 24_576];
    write_bytes(&root.join("downloads/installer.pkg"), &orphan);
    write_bytes(&root.join("desktop/installer-copy.pkg"), &orphan);

    let req = DupesAnalyzeRequest {
        roots: vec![root.to_path_buf()],
        min_file_size_bytes: 4096,
        worktree_roots: Vec::new(),
    };

    let report = dedup::analyze_duplicates(&req, &[]).unwrap();

    assert_eq!(report.worktree_siblings.len(), 1);
    let wt_grp = &report.worktree_siblings[0];
    assert_eq!(wt_grp.repo_name, "my-app");
    assert_eq!(wt_grp.worktree_paths.len(), 2);
    assert_eq!(wt_grp.shared_tracked_bytes, 16_384);
    assert_eq!(wt_grp.duplicated_untracked_bytes, 12_288);

    assert_eq!(report.orphan_duplicates.len(), 1);
    assert_eq!(report.orphan_duplicates[0].file_size, 24_576);
    assert_eq!(report.orphan_duplicates[0].reclaimable_bytes, 24_576);
}

#[test]
fn dedup_detects_near_duplicate_folders_via_jaccard() {
    let dir = tempdir().unwrap();
    let root = dir.path();

    // Recovery copy: `foo` vs `foo-recovery-2026` share 3 of 4 files (3 / 5 = 0.60 Jaccard >= 0.50).
    let f1 = vec![1u8; 8192];
    let f2 = vec![2u8; 8192];
    let f3 = vec![3u8; 8192];
    let f4_orig = vec![4u8; 8192];
    let f4_mod = vec![5u8; 8192];

    write_bytes(&root.join("foo/a.dat"), &f1);
    write_bytes(&root.join("foo/b.dat"), &f2);
    write_bytes(&root.join("foo/c.dat"), &f3);
    write_bytes(&root.join("foo/d.dat"), &f4_orig);

    write_bytes(&root.join("foo-recovery-2026/a.dat"), &f1);
    write_bytes(&root.join("foo-recovery-2026/b.dat"), &f2);
    write_bytes(&root.join("foo-recovery-2026/c.dat"), &f3);
    write_bytes(&root.join("foo-recovery-2026/d.dat"), &f4_mod);

    // Renamed copy: `mobile songs` vs `mobile-songs` share 2 of 2 files (Jaccard = 1.0).
    let s1 = vec![11u8; 6000];
    let s2 = vec![12u8; 7000];
    write_bytes(&root.join("mobile songs/track1.mp3"), &s1);
    write_bytes(&root.join("mobile songs/track2.mp3"), &s2);
    write_bytes(&root.join("mobile-songs/track1.mp3"), &s1);
    write_bytes(&root.join("mobile-songs/track2.mp3"), &s2);

    // Completely unrelated folder
    write_bytes(&root.join("unrelated/notes.txt"), &vec![99u8; 5000]);

    let req = DupesAnalyzeRequest {
        roots: vec![root.to_path_buf()],
        min_file_size_bytes: 4096,
        worktree_roots: Vec::new(),
    };

    let report = dedup::analyze_duplicates(&req, &[]).unwrap();
    assert_eq!(report.near_duplicate_folders.len(), 2);

    let foo_pair = report
        .near_duplicate_folders
        .iter()
        .find(|p| {
            let a = p.folder_a.file_name().unwrap().to_string_lossy();
            let b = p.folder_b.file_name().unwrap().to_string_lossy();
            (a == "foo" && b == "foo-recovery-2026") || (b == "foo" && a == "foo-recovery-2026")
        })
        .expect("expected foo vs foo-recovery-2026 near-duplicate pair");
    assert!((foo_pair.jaccard_similarity - 0.60).abs() < 0.01);
    assert_eq!(foo_pair.shared_bytes, 3 * 8192);
    assert!(foo_pair.reason.contains("Similar folder names"));

    let songs_pair = report
        .near_duplicate_folders
        .iter()
        .find(|p| {
            let a = p.folder_a.file_name().unwrap().to_string_lossy();
            let b = p.folder_b.file_name().unwrap().to_string_lossy();
            (a == "mobile songs" && b == "mobile-songs")
                || (b == "mobile songs" && a == "mobile-songs")
        })
        .expect("expected mobile songs vs mobile-songs near-duplicate pair");
    assert!((songs_pair.jaccard_similarity - 1.0).abs() < 0.001);
    assert_eq!(songs_pair.shared_bytes, 13_000);
}

#[test]
fn detectors_bloat_items_and_no_nested_recursion() {
    let dir = tempdir().unwrap();
    let root = dir.path();

    // 1. node_modules with nested node_modules inside -> ONLY outer should be flagged!
    write_bytes(&root.join("web-app/pnpm-lock.yaml"), b"lockfileVersion: 9");
    write_bytes(
        &root.join("web-app/node_modules/pkg/index.js"),
        &vec![b'a'; 8192],
    );
    write_bytes(
        &root.join("web-app/node_modules/pkg/node_modules/inner/index.js"),
        &vec![b'b'; 4096],
    );
    write_bytes(&root.join("web-app/.next/cache/chunk.js"), &vec![b'c'; 4096]);

    // 2. Cargo target next to Cargo.toml -> flagged; plain target without Cargo.toml -> NOT flagged!
    write_bytes(&root.join("rust-app/Cargo.toml"), b"[package]\nname = \"x\"\n");
    write_bytes(
        &root.join("rust-app/target/debug/app"),
        &vec![b'r'; 16_384],
    );
    write_bytes(
        &root.join("rust-app/target/nested/node_modules/should_not_report.js"),
        b"skip",
    );
    write_bytes(&root.join("non-rust/target/data.txt"), b"keep me");

    // 3. Python venv + __pycache__
    write_bytes(&root.join("ml-proj/.venv/pyvenv.cfg"), b"home = /usr/bin");
    write_bytes(&root.join("ml-proj/.venv/lib/mod.py"), &vec![b'p'; 4096]);
    write_bytes(&root.join("ml-proj/src/__pycache__/a.pyc"), b"pyc");

    // 4. Xcode DerivedData
    write_bytes(
        &root.join("Library/Developer/Xcode/DerivedData/MyApp/Build/obj.o"),
        &vec![b'x'; 4096],
    );

    // 5. AI agent caches
    write_bytes(&root.join(".t3/caches/index.bin"), &vec![b't'; 4096]);
    write_bytes(&root.join(".codex/cache/tokens.bin"), &vec![b'o'; 4096]);
    write_bytes(&root.join(".claude/file-history/snap1"), &vec![b'l'; 4096]);

    // 6. ExFAT AppleDouble file
    write_bytes(&root.join("external/._vacation.mov"), &[0u8; 4096]);

    let items = detectors::detect_bloat_items(&[root.to_path_buf()]).unwrap();

    // Ensure no nested node_modules inside node_modules or target was reported.
    let nm_items: Vec<_> = items
        .iter()
        .filter(|i| i.kind == BloatKind::NodeModules)
        .collect();
    assert_eq!(nm_items.len(), 1);
    assert_eq!(nm_items[0].rebuild_hint, "pnpm install");
    assert_eq!(nm_items[0].parent_project.as_deref(), Some("web-app"));
    assert_eq!(nm_items[0].logical_bytes, 8192 + 4096);

    let cargo_items: Vec<_> = items
        .iter()
        .filter(|i| i.kind == BloatKind::CargoTarget)
        .collect();
    assert_eq!(cargo_items.len(), 1);
    assert_eq!(cargo_items[0].parent_project.as_deref(), Some("rust-app"));
    assert_eq!(cargo_items[0].rebuild_hint, "cargo build");

    assert!(items.iter().any(|i| i.kind == BloatKind::NextBuild));
    assert!(items.iter().any(|i| i.kind == BloatKind::PythonVenv));
    assert!(items.iter().any(|i| i.kind == BloatKind::XcodeDerivedData));
    assert!(items.iter().any(|i| i.kind == BloatKind::AppleDouble));

    let agent_items: Vec<_> = items
        .iter()
        .filter(|i| i.kind == BloatKind::AgentCache)
        .collect();
    assert_eq!(agent_items.len(), 3);
    let claude_history = agent_items
        .iter()
        .find(|i| i.path.ends_with(".claude/file-history"))
        .unwrap();
    assert_eq!(claude_history.safety, SafetyRating::Review);
}

#[test]
fn detectors_premiere_video_project_and_scanner_integration() {
    let dir = tempdir().unwrap();
    let root = dir.path();

    let proj = root.join("ClientShoot2026");
    write_bytes(&proj.join("MainEdit.prproj"), b"<PremiereData/>");
    write_bytes(&proj.join("Footage/A001.mov"), &vec![1u8; 20_000]);
    write_bytes(&proj.join("Audio/interview.wav"), &vec![2u8; 10_000]);
    write_bytes(
        &proj.join("Adobe Premiere Pro Video Previews/prev01.mpeg"),
        &vec![3u8; 15_000],
    );
    write_bytes(
        &proj.join("Media Cache Files/clip.cfa"),
        &vec![4u8; 5_000],
    );
    write_bytes(&proj.join("Peak Files/audio.pek"), &vec![5u8; 3_000]);
    write_bytes(
        &proj.join("Adobe Premiere Pro Auto-Save/MainEdit-1.prproj"),
        &vec![6u8; 2_000],
    );
    #[cfg(unix)]
    symlink(proj.join("Footage/A001.mov"), proj.join("linked_clip.mov")).unwrap();

    let projects = detectors::detect_video_projects(&[root.to_path_buf()]).unwrap();
    assert_eq!(projects.len(), 1);
    let vp = &projects[0];
    assert_eq!(vp.name, "ClientShoot2026");
    assert_eq!(vp.nle_kind, NleKind::Premiere);
    assert_eq!(vp.project_files.len(), 1);
    assert_eq!(vp.media_bytes, 30_000);
    assert_eq!(vp.regenerable_cache_bytes, 25_000);
    assert_eq!(vp.cache_paths.len(), 4);
    assert!(vp
        .relink_warnings
        .iter()
        .any(|w| w.contains("Premiere Pro")));
    assert!(vp
        .relink_warnings
        .iter()
        .any(|w| w.contains("Auto-Save")));
    #[cfg(unix)]
    assert!(vp
        .relink_warnings
        .iter()
        .any(|w| w.contains("symbolic links")));

    // Verify scan_paths integrates video project detection and VideoProject node category.
    let summary = scanner::scan_paths(
        &ScanRequest {
            incremental: false,
            roots: vec![root.to_path_buf()],
            include_hidden: true,
            max_depth: None,
            detect_video: true,
            detect_apfs_snapshots: false,
        },
        None,
    )
    .unwrap();
    assert_eq!(summary.video_projects.len(), 1);
    let proj_node = find_child(&summary.roots[0], "ClientShoot2026").unwrap();
    assert_eq!(proj_node.category, NodeCategory::VideoProject);
}

#[test]
fn apfs_clone_dedup_safety_checks_and_clone_success() {
    let dir = tempdir().unwrap();
    let root = dir.path();

    let payload = vec![0x5Au8; 65_536];
    let src = root.join("src.bin");
    let dst = root.join("dst.bin");
    write_bytes(&src, &payload);
    write_bytes(&dst, &payload);

    // 1. Streaming BLAKE3 matches direct hash
    assert_eq!(
        apfs::blake3_file(&src).unwrap(),
        blake3::hash(&payload).to_hex().as_str()
    );

    // 2. Reject .git paths
    let git_file = root.join(".git/objects/aa");
    write_bytes(&git_file, &payload);
    let err = apfs::apfs_clone_dedup_file(&src, &git_file).unwrap_err();
    assert!(matches!(err, CoreError::SafetyBlocked(_)));

    // 3. Reject content mismatch (same length, different byte)
    let mut diff_payload = payload.clone();
    diff_payload[100] ^= 0xFF;
    let mismatch = root.join("mismatch.bin");
    write_bytes(&mismatch, &diff_payload);
    let err = apfs::apfs_clone_dedup_file(&src, &mismatch).unwrap_err();
    assert!(matches!(err, CoreError::SafetyBlocked(_)));

    // 4. Reject size mismatch
    let shorter = root.join("shorter.bin");
    write_bytes(&shorter, &payload[..1024]);
    let err = apfs::apfs_clone_dedup_file(&src, &shorter).unwrap_err();
    assert!(matches!(err, CoreError::SafetyBlocked(_)));

    // 5. Reject identical path
    let err = apfs::apfs_clone_dedup_file(&src, &src).unwrap_err();
    assert!(matches!(err, CoreError::SafetyBlocked(_)));

    // 6. Reject symlink target or source
    #[cfg(unix)]
    {
        let link = root.join("sym.bin");
        symlink(&dst, &link).unwrap();
        let err = apfs::apfs_clone_dedup_file(&src, &link).unwrap_err();
        assert!(matches!(err, CoreError::SafetyBlocked(_)));
        let err = apfs::apfs_clone_dedup_file(&link, &dst).unwrap_err();
        assert!(matches!(err, CoreError::SafetyBlocked(_)));
    }

    // 7. Reject already-hardlinked files (same inode)
    let hardlinked = root.join("hl.bin");
    fs::hard_link(&src, &hardlinked).unwrap();
    let err = apfs::apfs_clone_dedup_file(&src, &hardlinked).unwrap_err();
    assert!(matches!(err, CoreError::SafetyBlocked(_)));

    // 8. Real APFS clonefile dedup on macOS APFS volume succeeds and leaves no temp file
    #[cfg(target_os = "macos")]
    if apfs::is_path_on_apfs(root) {
        let saved = apfs::apfs_clone_dedup_file(&src, &dst).unwrap();
        assert_eq!(saved, 65_536);
        assert_eq!(apfs::blake3_file(&dst).unwrap(), apfs::blake3_file(&src).unwrap());
        // Ensure no leftover `.cleantree_cow_*` sibling temp files remain
        for entry in fs::read_dir(root).unwrap().flatten() {
            let name = entry.file_name().to_string_lossy().into_owned();
            assert!(!name.starts_with(".cleantree_cow_"), "leftover temp file: {name}");
        }
    }
}

#[test]
fn apfs_volume_listing_and_tmutil_snapshot_parsing() {
    let sample_tmutil = "\
Snapshots for disk /:
com.apple.TimeMachine.2026-04-14-123456.local
com.apple.os.update-B5CB9346EBC63C08
";
    let snaps = apfs::parse_tmutil_snapshots(sample_tmutil, Path::new("/"));
    assert_eq!(snaps.len(), 2);
    assert_eq!(
        snaps[0].snapshot_name,
        "com.apple.TimeMachine.2026-04-14-123456.local"
    );
    assert_eq!(
        snaps[0].created_at.as_deref(),
        Some("2026-04-14T12:34:56Z")
    );
    assert_eq!(snaps[1].created_at, None);

    // Capabilities check for ExFAT vs APFS
    assert_eq!(apfs::capabilities_for_fs(FileSystemType::Apfs), (true, true, true, true));
    assert_eq!(
        apfs::capabilities_for_fs(FileSystemType::ExFat),
        (false, false, false, false)
    );

    #[cfg(target_os = "macos")]
    {
        let volumes = apfs::list_volumes().unwrap();
        assert!(!volumes.is_empty());
        let root_vol = volumes
            .iter()
            .find(|v| v.mount_point == Path::new("/"))
            .expect("expected root / volume");
        assert_eq!(root_vol.fs_type, FileSystemType::Apfs);
        assert!(root_vol.supports_clonefile);
        assert!(root_vol.is_internal);
        assert!(root_vol.total_bytes > 0);
        // Virtual filesystems must not appear
        assert!(!volumes.iter().any(|v| v.mount_point == Path::new("/dev")));
        assert!(!volumes
            .iter()
            .any(|v| v.mount_point.starts_with("/System/Volumes/Preboot")));

        let cap = apfs::detect_volume_capabilities(Path::new("/")).unwrap();
        assert_eq!(cap.fs_type, FileSystemType::Apfs);
        assert!(cap.supports_clonefile);
        assert!(cap.supports_symlinks);
        assert!(cap.supports_hardlinks);
        assert!(cap.supports_posix_perms);
    }
}

#[test]
fn dedup_known_worktree_roots_without_git_metadata() {
    let dir = tempdir().unwrap();
    let root = dir.path();

    let wt_a = root.join("wt-main");
    let wt_b = root.join("wt-branch");
    let shared_src = vec![b'S'; 16_384];
    write_bytes(&wt_a.join("src/lib.rs"), &shared_src);
    write_bytes(&wt_b.join("src/lib.rs"), &shared_src);

    let req = DupesAnalyzeRequest {
        roots: vec![root.to_path_buf()],
        min_file_size_bytes: 4096,
        worktree_roots: Vec::new(),
    };

    let report = dedup::analyze_duplicates(&req, &[wt_a, wt_b]).unwrap();
    assert_eq!(report.worktree_siblings.len(), 1);
    assert_eq!(report.worktree_siblings[0].shared_tracked_bytes, 16_384);
    assert!(report.orphan_duplicates.is_empty());
}

#[test]
fn detectors_final_cut_davinci_and_generic_video() {
    let dir = tempdir().unwrap();
    let root = dir.path();

    // Final Cut Pro bundle
    write_bytes(
        &root.join("FcpEdit/MyMovie.fcpxbundle/CurrentVersion.flexolibrary"),
        b"fcp",
    );
    write_bytes(&root.join("FcpEdit/Raw/clip1.mov"), &vec![1u8; 8000]);

    // DaVinci Resolve project
    write_bytes(&root.join("ResolveProject/grade.drp"), b"drp");
    write_bytes(&root.join("ResolveProject/clips/raw.braw"), &vec![2u8; 9000]);
    write_bytes(
        &root.join("ResolveProject/CacheClip/cache.tmp"),
        &vec![3u8; 4000],
    );

    // Generic video folder (3+ video files, no NLE file)
    write_bytes(&root.join("CameraCard/C001.mp4"), &vec![4u8; 5000]);
    write_bytes(&root.join("CameraCard/C002.mp4"), &vec![5u8; 5000]);
    write_bytes(&root.join("CameraCard/C003.mov"), &vec![6u8; 5000]);

    let projects = detectors::detect_video_projects(&[root.to_path_buf()]).unwrap();
    assert_eq!(projects.len(), 3);
    assert!(projects.iter().any(|p| p.nle_kind == NleKind::FinalCut));
    let resolve = projects
        .iter()
        .find(|p| p.nle_kind == NleKind::DaVinci)
        .unwrap();
    assert_eq!(resolve.media_bytes, 9000);
    assert_eq!(resolve.regenerable_cache_bytes, 4000);
    let generic = projects
        .iter()
        .find(|p| p.nle_kind == NleKind::GenericVideo)
        .unwrap();
    assert_eq!(generic.media_bytes, 15_000);
}

#[test]
fn scanner_nonexistent_root_returns_not_found_and_snapshots_flag_runs() {
    let dir = tempdir().unwrap();
    write_bytes(&dir.path().join("hello.txt"), b"hi");

    let missing_req = ScanRequest {
        incremental: false,
        roots: vec![dir.path().join("does-not-exist")],
        include_hidden: true,
        max_depth: None,
        detect_video: false,
        detect_apfs_snapshots: false,
    };
    let err = scanner::scan_paths(&missing_req, None).unwrap_err();
    assert!(matches!(err, CoreError::NotFound(_)));

    let snap_req = ScanRequest {
        incremental: false,
        roots: vec![dir.path().to_path_buf()],
        include_hidden: true,
        max_depth: None,
        detect_video: false,
        detect_apfs_snapshots: true,
    };
    let summary = scanner::scan_paths(&snap_req, None).unwrap();
    assert_eq!(summary.total_files, 1);
}

#[test]
fn detectors_match_fcpbundle_and_apfs_rejects_hardlinked_target_and_recovery_mounts() {
    let dir = tempdir().unwrap();
    let root = dir.path();

    // .fcpbundle (real Final Cut Pro library extension) detected as FinalCut
    write_bytes(&root.join("Edit/MyLib.fcpbundle/CurrentVersion.fcpevent"), &[9u8; 4096]);
    let projects = detectors::detect_video_projects(&[root.to_path_buf()]).unwrap();
    assert_eq!(projects.len(), 1);
    assert_eq!(projects[0].nle_kind, NleKind::FinalCut);

    // apfs_clone_dedup_file refuses hardlinked targets (nlink > 1)
    let payload = vec![0x33u8; 32_768];
    let keeper = root.join("keeper.bin");
    let dup_a = root.join("dup_a.bin");
    let dup_hardlink = root.join("dup_hardlink.bin");
    write_bytes(&keeper, &payload);
    write_bytes(&dup_a, &payload);
    fs::hard_link(&dup_a, &dup_hardlink).unwrap();
    let err = apfs::apfs_clone_dedup_file(&keeper, &dup_a).unwrap_err();
    assert!(matches!(err, CoreError::SafetyBlocked(_)));

    #[cfg(target_os = "macos")]
    {
        assert!(apfs::should_skip_mount("/Volumes/Recovery", "apfs", 0, true));
        assert!(apfs::should_skip_mount(
            "/Volumes/Hidden",
            "apfs",
            libc::MNT_DONTBROWSE as u32,
            true
        ));
        assert!(!apfs::should_skip_mount(
            "/System/Volumes/Data",
            "apfs",
            libc::MNT_DONTBROWSE as u32,
            false
        ));
        assert!(apfs::should_skip_mount(
            "/System/Volumes/Data",
            "apfs",
            libc::MNT_DONTBROWSE as u32,
            true
        ));
    }
}
