use cleantree_core::{
    dedup, detectors, git,
    scanner::{self, ScannerBackend},
};
use cleantree_protocol::{DupesAnalyzeRequest, ScanProgress, ScanRequest};
use std::{
    fs,
    os::unix::fs::{MetadataExt, symlink},
    path::Path,
    sync::{
        Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Duration,
};
use tempfile::tempdir;

fn write(path: &Path, bytes: &[u8]) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, bytes).unwrap();
}

fn request(root: &Path) -> ScanRequest {
    ScanRequest {
        roots: vec![root.to_owned()],
        max_depth: None,
        include_hidden: true,
        detect_video: true,
        detect_apfs_snapshots: false,
        incremental: true,
    }
}

#[test]
fn deterministic_hardlinks_across_workers_roots_and_cutoffs() {
    let dir = tempdir().unwrap();
    let root = dir.path();
    let src = root.join("z/original.mp4");
    write(&src, &[5; 8192]);
    let physical = src.symlink_metadata().unwrap().blocks() * 512;
    for name in ["node_modules/pkg", "a/first", "m"] {
        fs::create_dir_all(root.join(name)).unwrap();
        fs::hard_link(&src, root.join(name).join("copy.txt")).unwrap();
    }
    let cancel = AtomicBool::new(false);
    for max_depth in [None, Some(0), Some(1), Some(2)] {
        let mut req = request(root);
        req.max_depth = max_depth;
        req.roots.push(src.clone());
        let expected =
            scanner::scan_paths_with_backend(&req, &cancel, None, ScannerBackend::Fallback)
                .unwrap();
        assert_eq!(expected.total_files, 5);
        assert_eq!(expected.total_logical_bytes, 5 * 8192);
        assert_eq!(expected.total_physical_bytes, physical);
        assert_eq!(expected.category_totals["documents"], physical);
        assert_eq!(expected.roots[1].physical_bytes, 0);
        assert_eq!(
            expected
                .patch_metadata
                .as_ref()
                .unwrap()
                .hardlink_dirs
                .len(),
            4
        );
        if max_depth != Some(0) {
            assert_eq!(expected.roots[0].children[0].name, "a");
        }
        for _ in 0..3 {
            let actual = scanner::scan_paths(&req, None).unwrap();
            assert_eq!(actual.roots, expected.roots);
            assert_eq!(actual.category_totals, expected.category_totals);
            assert_eq!(actual.patch_metadata, expected.patch_metadata);
        }
        let patch =
            scanner::patch_scan_summary(&expected, &req, &[root.join("a/first")], &cancel, None)
                .unwrap();
        assert!(!patch.incremental_used);
        assert_eq!(patch.roots, expected.roots);
    }
}

#[test]
fn integrated_video_matches_standalone_below_cutoff_and_after_patch() {
    let dir = tempdir().unwrap();
    let root = dir.path();
    for name in [
        "edit/project.prproj",
        "edit/nested/color.drp",
        "edit/footage/raw.mov",
        "edit/Adobe Premiere Pro Auto-Save/draft.prproj",
        "node_modules/no.drp",
        ".git/ignored.drp",
        ".hidden/edit.drp",
        "cut/lib.FCPBUNDLE/inside.drp",
        "clips/a.mov",
        "clips/b.MP4",
        "clips/c.avi",
    ] {
        write(&root.join(name), b"data");
    }
    symlink(root, root.join("edit/loop")).unwrap();
    let mut req = request(root);
    req.include_hidden = false;
    req.max_depth = Some(2);
    let before = scanner::scan_paths(&req, None).unwrap();
    assert_eq!(before.video_projects.len(), 4);
    assert_eq!(
        before.video_projects,
        detectors::detect_video_projects(&req.roots).unwrap()
    );
    write(&root.join("edit/footage/b.mp4"), b"new footage");
    let after = scanner::patch_scan_summary(
        &before,
        &req,
        &[root.join("edit/footage")],
        &AtomicBool::new(false),
        None,
    )
    .unwrap();
    assert!(after.incremental_used);
    let full = scanner::scan_paths(&req, None).unwrap();
    assert_eq!(after.video_projects, full.video_projects);
    assert_eq!(after.roots, full.roots);
    assert_eq!(after.patch_metadata, full.patch_metadata);
}

#[test]
fn progress_is_monotonic_exact_and_cancellable() {
    let dir = tempdir().unwrap();
    let root = dir.path();
    write(&root.join("a"), &[1; 8192]);
    for i in 0..128 {
        fs::create_dir(root.join(i.to_string())).unwrap();
        fs::hard_link(root.join("a"), root.join(format!("{i}/link"))).unwrap();
    }
    let req = request(root);
    let events = Mutex::new(Vec::new());
    let scan = scanner::scan_paths(&req, Some(&|p| events.lock().unwrap().push(p))).unwrap();
    let events = events.into_inner().unwrap();
    for pair in events.windows(2) {
        assert!(pair[0].files_scanned <= pair[1].files_scanned);
        assert!(pair[0].dirs_scanned <= pair[1].dirs_scanned);
        assert!(pair[0].bytes_scanned <= pair[1].bytes_scanned);
    }
    let last = events.last().unwrap();
    assert!(last.current_path.is_none());
    assert_eq!(last.files_scanned, scan.total_files);
    assert_eq!(last.dirs_scanned, scan.total_dirs);
    assert_eq!(last.bytes_scanned, scan.total_physical_bytes);
    let cancel = AtomicBool::new(false);
    let callback = |_: ScanProgress| cancel.store(true, Ordering::Relaxed);
    assert!(scanner::scan_paths_cancellable(&req, &cancel, Some(&callback)).is_err());
}

#[test]
fn shared_bloat_walk_preserves_independent_pruning_and_link_accounting() {
    let dir = tempdir().unwrap();
    let root = dir.path();
    let src = root.join("project/node_modules/a/file");
    write(&src, &[1; 8192]);
    let other = root.join("project/node_modules/b/target/file");
    fs::create_dir_all(other.parent().unwrap()).unwrap();
    fs::hard_link(&src, other).unwrap();
    write(&root.join("Pods/pkg/node_modules/file"), b"nested");
    write(&root.join("regular/Media Cache/a.pek"), &[2; 8192]);
    write(&root.join("copy"), &[2; 8192]);
    symlink(root, root.join("project/loop")).unwrap();
    let req = DupesAnalyzeRequest {
        roots: vec![root.into(), root.join("project"), root.join("copy")],
        min_file_size_bytes: 1,
        worktree_roots: vec![],
    };
    let report = dedup::analyze_duplicates(&req, &[]).unwrap();
    assert_eq!(
        report.regenerable_bloat,
        detectors::detect_bloat_items(&req.roots).unwrap()
    );
    assert_eq!(report.regenerable_bloat.len(), 3);
    let item = report
        .regenerable_bloat
        .iter()
        .find(|i| i.path.ends_with("project/node_modules"))
        .unwrap();
    assert_eq!(
        item.physical_bytes,
        src.symlink_metadata().unwrap().blocks() * 512
    );
    assert_eq!(item.logical_bytes, 16384);
    assert_eq!(report.orphan_duplicates.len(), 1);
    assert_eq!(report.orphan_duplicates[0].files.len(), 2);
}

#[test]
fn both_backends_stop_on_mismatched_device_and_symlink_directories() {
    let dir = tempdir().unwrap();
    let real = dir.path().join("real");
    let link = dir.path().join("link");
    write(&real.join("child"), b"not visible");
    symlink(&real, &link).unwrap();
    let dev = real.symlink_metadata().unwrap().dev();
    type Reader = fn(&Path, Option<u64>) -> std::io::Result<(u64, Vec<scanner::RawDirEntry>)>;
    let readers = [
        scanner::fallback::read_dir_entries_on_dev as Reader,
        #[cfg(target_os = "macos")]
        scanner::macos::read_dir_entries_on_dev,
    ];
    for read in readers {
        assert!(read(&link, None).is_err());
        let (actual, entries) = read(&real, Some(dev + 1)).unwrap();
        assert_eq!(actual, dev);
        assert!(entries.is_empty());
    }
}

#[test]
fn bounded_process_drains_both_pipes_and_handles_early_eof() {
    let result = git::run_command(
        "/bin/sh",
        &[
            "-c",
            "head -c 131072 /dev/zero >&2; head -c 131072 /dev/zero",
        ],
        None,
        &[],
        Duration::from_secs(10),
    )
    .unwrap();
    assert!(result.success);
    assert_eq!(result.stdout.len(), 131072);
    assert_eq!(result.stderr.len(), 131072);
    let error = git::run_command(
        "/bin/sh",
        &["-c", "exec 1>&- 2>&-; exec sleep 2"],
        None,
        &[],
        Duration::from_millis(30),
    )
    .unwrap_err();
    assert!(error.to_string().contains("timed out"));
}

#[cfg(target_os = "macos")]
#[test]
fn resource_fork_does_not_change_data_fork_size_or_hash_identity() {
    use std::io::Write;
    let dir = tempdir().unwrap();
    let src = dir.path().join("with-fork");
    write(&src, &[3; 8192]);
    let mut fork = fs::File::create(src.join("..namedfork/rsrc")).unwrap();
    fork.write_all(&[4; 8192]).unwrap();
    drop(fork);
    let raw = scanner::macos::read_dir_entries(dir.path())
        .unwrap()
        .pop()
        .unwrap();
    let expected = scanner::fallback::read_dir_entries(dir.path())
        .unwrap()
        .pop()
        .unwrap();
    assert_eq!(raw.logical_bytes, expected.logical_bytes);
    assert_eq!(raw.physical_bytes, expected.physical_bytes);
    write(&dir.path().join("plain"), &[3; 8192]);
    let req = DupesAnalyzeRequest {
        roots: vec![dir.path().to_owned()],
        min_file_size_bytes: 1,
        worktree_roots: vec![],
    };
    assert_eq!(
        dedup::analyze_duplicates(&req, &[])
            .unwrap()
            .orphan_duplicates
            .len(),
        1
    );
}

#[cfg(target_os = "macos")]
#[test]
fn native_opens_refuse_symlinks_in_ancestor_components() {
    let temp = tempdir().unwrap();
    let root = temp.path();
    write(&root.join("real/sub/file"), b"payload");
    symlink(root.join("real"), root.join("link")).unwrap();
    let path = root.join("link/sub");
    assert!(scanner::macos::read_dir_entries(&path).is_err());
    assert!(cleantree_core::apfs::blake3_file(&path.join("file")).is_err());
}
