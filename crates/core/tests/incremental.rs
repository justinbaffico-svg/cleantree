use cleantree_core::{
    dedup::{self, HashCacheProvider, HashEntry},
    scanner,
};
use cleantree_protocol::{DupesAnalyzeRequest, ScanRequest, ScanSummary};
use std::{
    collections::HashMap,
    fs,
    path::{Path, PathBuf},
    sync::{
        Mutex,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    time::{Duration, Instant},
};
use tempfile::tempdir;

fn write(root: &Path, name: &str, data: &[u8]) {
    let path = root.join(name);
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, data).unwrap();
}

fn request(root: &Path) -> DupesAnalyzeRequest {
    DupesAnalyzeRequest {
        roots: vec![root.to_owned()],
        min_file_size_bytes: 1,
        worktree_roots: vec![],
    }
}

type Identity = (PathBuf, u64, u64, i64, u64);
#[derive(Default)]
struct TestCache {
    entries: Mutex<HashMap<Identity, String>>,
    hits: AtomicUsize,
    writes: AtomicUsize,
}
impl HashCacheProvider for TestCache {
    fn get(&self, path: &Path, dev: u64, ino: u64, mtime: i64, size: u64) -> Option<String> {
        let value = self
            .entries
            .lock()
            .unwrap()
            .get(&(path.to_owned(), dev, ino, mtime, size))
            .cloned();
        if value.is_some() {
            self.hits.fetch_add(1, Ordering::Relaxed);
        }
        value
    }
    fn put_batch(&self, entries: &[HashEntry<'_>]) {
        self.writes.fetch_add(1, Ordering::Relaxed);
        let mut store = self.entries.lock().unwrap();
        for &(path, dev, ino, mtime, size, hash) in entries {
            store.insert((path.to_owned(), dev, ino, mtime, size), hash.to_owned());
        }
    }
}

#[test]
fn cache_reuses_hashes_and_skips_bloat() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    for name in [
        "node_modules/a",
        "project/target/a",
        "venv/a",
        ".next/a",
        "regular/target/a",
        "b",
    ] {
        write(root, name, b"payload");
    }
    write(root, "project/Cargo.toml", b"[package]");
    let cache = TestCache::default();
    let run = || dedup::analyze_duplicates_with_cache(&request(root), &[], Some(&cache)).unwrap();
    let first = run();
    assert_eq!(first.orphan_duplicates[0].files.len(), 2);
    assert!(
        first
            .regenerable_bloat
            .iter()
            .any(|i| i.path.ends_with("node_modules"))
    );
    assert_eq!(cache.entries.lock().unwrap().len(), 2);
    assert_eq!(run().orphan_duplicates, first.orphan_duplicates);
    assert_eq!(cache.hits.load(Ordering::Relaxed), 2);
    assert_eq!(cache.writes.load(Ordering::Relaxed), 1);
    write(root, "replacement", b"changed");
    fs::rename(root.join("replacement"), root.join("b")).unwrap();
    assert!(run().orphan_duplicates.is_empty());
}

#[test]
fn size_bound_keeps_exact_threshold_and_counts_unhashed_singletons() {
    let tmp = tempdir().unwrap();
    let root = tmp.path();
    for dir in ["one", "two"] {
        for name in ["a", "b"] {
            write(root, &format!("{dir}/{name}"), b"repeat");
        }
    }
    write(root, "one/c", b"x");
    write(root, "two/c", b"yy");
    write(root, "three/a", b"repeat");
    write(root, "three/b", b"unrelated");
    write(root, "three/c", b"unrelated two");
    let cache = TestCache::default();
    let mut req = request(root);
    req.min_file_size_bytes = u64::MAX; // Exercise only the folder pass.
    let run = || dedup::analyze_duplicates_with_cache(&req, &[], Some(&cache)).unwrap();
    let pairs = run().near_duplicate_folders;
    assert_eq!(pairs.len(), 1);
    assert_eq!(pairs[0].jaccard_similarity, 0.5);
    assert_eq!(pairs[0].shared_bytes, 12);
    assert_eq!(cache.entries.lock().unwrap().len(), 4);
    assert_eq!(run().near_duplicate_folders, pairs);
    assert_eq!(cache.hits.load(Ordering::Relaxed), 4);
    assert_eq!(cache.writes.load(Ordering::Relaxed), 1);
}

#[test]
fn bounded_folder_pairing_on_large_home() {
    // Isolate HOME in a child process, never mutate the test runner environment.
    let flag = "CLEANTREE_TEST_TEMP_HOME";
    if let Some(path) = std::env::var_os(flag) {
        let root = PathBuf::from(path);
        assert_eq!(root.as_os_str(), std::env::var_os("HOME").unwrap());
        let start = Instant::now();
        let report = dedup::analyze_duplicates(&request(&root), &[]).unwrap();
        let elapsed = start.elapsed();
        eprintln!("2,000-folder analysis took {elapsed:?}");
        assert!(elapsed < Duration::from_secs(2));
        assert_eq!(report.near_duplicate_folders.len(), 500);
        assert_eq!(report.orphan_duplicates.len(), 100);
        assert!(
            report
                .orphan_duplicates
                .iter()
                .flat_map(|g| &g.files)
                .all(|f| !f.path.starts_with(root.join("Library")))
        );
        return;
    }
    let tmp = tempdir().unwrap();
    for i in 0..2000 {
        write(tmp.path(), &format!("f{i}/file"), &vec![0; 1 + i % 100]);
    }
    write(tmp.path(), "Library/should_skip", &[0; 50]);
    let status = std::process::Command::new(std::env::current_exe().unwrap())
        .args([
            "--exact",
            "bounded_folder_pairing_on_large_home",
            "--nocapture",
        ])
        .env(flag, tmp.path())
        .env("HOME", tmp.path())
        .status()
        .unwrap();
    assert!(status.success());
}

fn assert_same_tree(patched: &ScanSummary, req: &ScanRequest) {
    let full = scanner::scan_paths(req, None).unwrap();
    assert_eq!(patched.total_logical_bytes, full.total_logical_bytes);
    assert_eq!(patched.total_physical_bytes, full.total_physical_bytes);
    assert_eq!(patched.total_files, full.total_files);
    assert_eq!(patched.total_dirs, full.total_dirs);
    assert_eq!(patched.category_totals, full.category_totals);
    assert_eq!(patched.roots, full.roots);
}

#[test]
fn patch_nested_create_modify_delete_with_and_without_cutoff() {
    for max_depth in [None, Some(2), Some(1), Some(0)] {
        let tmp = tempdir().unwrap();
        let root = tmp.path();
        write(root, "node_modules/pkg/src/a.rs", b"old");
        write(root, "other/doc.pdf", b"pdf");
        write(root, "other/sub/movie.mov", b"movie");
        let req = ScanRequest {
            incremental: true,
            roots: vec![root.to_owned()],
            include_hidden: false,
            max_depth,
            detect_video: false,
            detect_apfs_snapshots: false,
        };
        let scan = scanner::scan_paths(&req, None).unwrap();
        let cancel = AtomicBool::new(false);
        let patch = |prev: &ScanSummary, paths: &[PathBuf]| {
            scanner::patch_scan_summary(prev, &req, paths, &cancel, None).unwrap()
        };
        let clean = patch(&scan, &[root.with_extension("unrelated")]);
        assert!(clean.incremental_used);
        assert_ne!(clean.scan_id, scan.scan_id);
        assert_eq!(clean.rescanned_subtrees, 0);
        let dir = root.join("node_modules/pkg/src");
        write(&dir, "b.mp4", &[4; 8192]);
        write(&dir, ".ignored", b"hidden");
        write(&dir, "a.rs", &[5; 9000]);
        let created = patch(&clean, &[dir.join("b.mp4"), dir.clone(), dir.join("a.rs")]);
        assert!(created.incremental_used);
        assert_eq!(created.rescanned_subtrees, 1);
        assert_same_tree(&created, &req);
        fs::remove_file(dir.join("a.rs")).unwrap();
        let deleted = patch(&created, &[dir.join("a.rs")]);
        assert_same_tree(&deleted, &req);
        fs::remove_dir_all(&dir).unwrap();
        let removed = patch(&deleted, &[dir]);
        assert_same_tree(&removed, &req);
        let changed = ScanRequest {
            roots: vec![root.join("other")],
            ..req.clone()
        };
        assert!(
            !scanner::patch_scan_summary(&removed, &changed, &[], &cancel, None)
                .unwrap()
                .incremental_used
        );
        assert!(
            scanner::patch_scan_summary(&removed, &req, &[], &AtomicBool::new(true), None).is_err()
        );
    }
}

#[test]
fn patch_stops_at_replaced_symlink_and_never_scans_its_target() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().join("workspace");
    write(&root, "a/b/inside", b"original");
    write(tmp.path(), "elsewhere/b/outside", b"excluded");
    let req = ScanRequest {
        incremental: true,
        roots: vec![root.clone()],
        include_hidden: true,
        max_depth: None,
        detect_video: false,
        detect_apfs_snapshots: false,
    };
    let scan = scanner::scan_paths(&req, None).unwrap();
    fs::remove_dir_all(root.join("a")).unwrap();
    std::os::unix::fs::symlink(tmp.path().join("elsewhere"), root.join("a")).unwrap();
    let patched = scanner::patch_scan_summary(
        &scan,
        &req,
        &[root.join("a/b/inside")],
        &AtomicBool::new(false),
        None,
    )
    .unwrap();
    assert_same_tree(&patched, &req);
    assert!(patched.roots[0].children[0].is_symlink);
    assert!(dedup::analyze_duplicates(&request(&root.join("a/b")), &[]).is_err());
}
