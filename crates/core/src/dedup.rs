use crate::apfs;
use crate::detectors;
use crate::scanner::RawDirEntry;
use crate::{CoreError, Result};
use chrono::Utc;
use cleantree_protocol::{
    BloatItem, DupesAnalyzeRequest, DuplicateFileEntry, DuplicateReport, ExactDuplicateGroup,
    NearDuplicateFolderPair, WorktreeSiblingGroup,
};
use rayon::prelude::*;
use std::cmp::Reverse;
use std::collections::{BTreeMap, BTreeSet, BinaryHeap, HashMap, HashSet};
use std::ffi::OsStr;
use std::path::{Path, PathBuf};

// For small files, a second open costs more than finishing the full hash.
const DIRECT_HASH_LIMIT: u64 = 256 * 1024;
const NEAR_DUPLICATE_JACCARD_THRESHOLD: f64 = 0.50;
const NEAR_DUPLICATE_MAX_FOLDER_DEPTH: usize = 3;

#[derive(Debug, Clone)]
struct ScannedFile {
    path: PathBuf,
    canonical_path: Option<PathBuf>,
    logical_bytes: u64,
    physical_bytes: u64,
    dev: u64,
    inode: u64,
    mtime_ns: i64,
    root_in_repo: bool,
    created_at: Option<(i64, u32)>,
    modified_at: Option<(i64, u32)>,
}

impl ScannedFile {
    fn canonical_path(&self) -> &Path {
        self.canonical_path.as_deref().unwrap_or(&self.path)
    }
}

#[derive(Debug, Clone)]
struct WorktreeRegistration {
    root: PathBuf,
    canonical_root: PathBuf,
    canonical_repo: String,
    repo_name: String,
}

#[derive(Debug, Clone)]
struct WorktreeMatch {
    worktree_root: PathBuf,
    canonical_repo: String,
    repo_name: String,
    rel_path: PathBuf,
}

pub type HashKey<'a> = (&'a Path, u64, u64, i64, u64);
pub type HashEntry<'a> = (&'a Path, u64, u64, i64, u64, &'a str);

pub trait HashCacheProvider: Sync {
    fn get(&self, path: &Path, dev: u64, ino: u64, mtime_ns: i64, size: u64) -> Option<String>;
    /// One result per identity, in input order. Providers can share a read
    /// transaction without requiring a database connection per Rayon worker.
    fn get_batch(&self, keys: &[HashKey<'_>]) -> Vec<Option<String>> {
        keys.iter()
            .map(|&(path, dev, ino, mtime, size)| self.get(path, dev, ino, mtime, size))
            .collect()
    }
    fn put_batch(&self, entries: &[HashEntry<'_>]);
}

fn load_hashes(
    files: &[ScannedFile],
    indices: &[usize],
    hashes: &mut HashMap<usize, String>,
    cache: &dyn HashCacheProvider,
) {
    for chunk in indices.chunks(4096) {
        let keys: Vec<_> = chunk
            .iter()
            .map(|&i| {
                let f = &files[i];
                (
                    f.canonical_path(),
                    f.dev,
                    f.inode,
                    f.mtime_ns,
                    f.logical_bytes,
                )
            })
            .collect();
        for (&i, value) in chunk.iter().zip(cache.get_batch(&keys)) {
            if let Some(hash) = value
                && blake3::Hash::from_hex(&hash).is_ok()
            {
                hashes.insert(i, hash);
            }
        }
    }
}

// File indices uniquely identify canonical paths within this analysis.
fn hash_files(
    files: &[ScannedFile],
    indices: &[usize],
    hashes: &mut HashMap<usize, String>,
    cache: Option<&dyn HashCacheProvider>,
    already_probed: bool,
) {
    if let Some(cache) = cache
        && !already_probed
    {
        load_hashes(files, indices, hashes, cache);
    }
    // Only database writes require a batch boundary. Let Rayon balance large
    // reads across the whole job when running the standalone CLI.
    let batch_size = if cache.is_some() {
        4096
    } else {
        indices.len().max(1)
    };
    for chunk in indices.chunks(batch_size) {
        let results: Vec<_> = chunk
            .par_iter()
            .filter_map(|&i| {
                if hashes.contains_key(&i) {
                    return None;
                }
                let f = &files[i];
                Some((i, apfs::blake3_file(&f.path).ok()?))
            })
            .collect();
        if let Some(cache) = cache {
            let entries: Vec<_> = results
                .iter()
                .map(|(i, hash)| {
                    let f = &files[*i];
                    (
                        f.canonical_path(),
                        f.dev,
                        f.inode,
                        f.mtime_ns,
                        f.logical_bytes,
                        hash.as_str(),
                    )
                })
                .collect();
            if !entries.is_empty() {
                cache.put_batch(&entries);
            }
        }
        hashes.extend(results);
    }
}

/// Analyze `req.roots` using a 3-tier parallel BLAKE3 pipeline (`size -> partial BLAKE3 -> full BLAKE3`)
/// and classify findings into CleanTree's 4 deduplication classes:
/// 1. `worktree_siblings`: expected duplicates across linked Git worktree siblings
/// 2. `regenerable_bloat`: developer/NLE/agent caches via `detectors::detect_bloat_items`
/// 3. `orphan_duplicates`: true exact duplicates outside worktree siblings (with APFS CoW eligibility)
/// 4. `near_duplicate_folders`: sibling/project folders with file-hash multiset Jaccard >= 0.50
pub fn analyze_duplicates(
    req: &DupesAnalyzeRequest,
    known_worktree_roots: &[PathBuf],
) -> Result<DuplicateReport> {
    analyze_duplicates_with_cache(req, known_worktree_roots, None)
}

pub fn analyze_duplicates_with_cache(
    req: &DupesAnalyzeRequest,
    known_worktree_roots: &[PathBuf],
    cache: Option<&dyn HashCacheProvider>,
) -> Result<DuplicateReport> {
    for root in &req.roots {
        if crate::has_symlink_component(root) {
            return Err(CoreError::SafetyBlocked(format!(
                "Symlink in duplicate scan root {}",
                root.display()
            )));
        }
        if !root.exists() {
            return Err(CoreError::NotFound(format!(
                "Duplicate analysis root does not exist: {}",
                root.display()
            )));
        }
    }

    if req.roots.is_empty() {
        return Ok(DuplicateReport {
            generated_at: Utc::now().to_rfc3339(),
            scanned_roots: Vec::new(),
            worktree_siblings: Vec::new(),
            regenerable_bloat: Vec::new(),
            orphan_duplicates: Vec::new(),
            near_duplicate_folders: Vec::new(),
            total_reclaimable_bloat_bytes: 0,
            total_reclaimable_duplicate_bytes: 0,
        });
    }

    // Step 1: Discover Git repos/worktrees and collect all regular files (never following symlinks, ignoring .git).
    let mut worktrees =
        build_worktree_registry(&req.roots, known_worktree_roots, &req.worktree_roots);
    let mut folders = BTreeMap::new();
    let (all_files, regenerable_bloat) =
        collect_regular_files(&req.roots, &mut worktrees, &mut folders);

    // Nearest ancestor wins, without comparing every file to every checkout.
    let worktree_index: HashMap<_, _> = worktrees
        .iter()
        .rev()
        .map(|w| (w.canonical_root.as_path(), w))
        .collect();

    // Step 2: 3-tier BLAKE3 exact duplicate pipeline using rayon.
    // Tier 1: bucket by exact file size (respecting min_file_size_bytes and ignoring 0-byte files).
    let mut size_buckets: HashMap<u64, Vec<usize>> = HashMap::new();
    for (idx, file) in all_files.iter().enumerate() {
        if file.logical_bytes > 0 && file.logical_bytes >= req.min_file_size_bytes {
            size_buckets
                .entry(file.logical_bytes)
                .or_default()
                .push(idx);
        }
    }

    let mut full_hash_cache = HashMap::new();
    size_buckets
        .retain(|_, indices| indices.len() > 1 && count_distinct_inodes(&all_files, indices) >= 2);
    if let Some(cache) = cache {
        let mut probes: Vec<_> = size_buckets.values().flatten().copied().collect();
        probes.sort_unstable();
        load_hashes(&all_files, &probes, &mut full_hash_cache, cache);
    }
    let mut tier1_candidates = Vec::new();
    let mut direct = Vec::new();
    for (size, indices) in size_buckets {
        // Fully cached buckets skip disk reads. Large mixed buckets need
        // partial hashes of both warm and cold files for comparison.
        if cache.is_some() && indices.iter().all(|i| full_hash_cache.contains_key(i)) {
            continue;
        }
        if size <= DIRECT_HASH_LIMIT {
            direct.extend(indices);
        } else {
            tier1_candidates.extend(indices.into_iter().map(|i| (i, size)));
        }
    }
    tier1_candidates.sort_unstable();
    let mut partial_buckets: HashMap<(u64, String), Vec<usize>> = HashMap::new();
    for (i, size, hash) in tier1_candidates
        .into_par_iter()
        .filter_map(|(i, size)| {
            Some((
                i,
                size,
                apfs::blake3_partial_file(&all_files[i].path, size).ok()?,
            ))
        })
        .collect::<Vec<_>>()
    {
        partial_buckets.entry((size, hash)).or_default().push(i);
    }
    let mut tier2_candidates = direct;
    tier2_candidates.extend(
        partial_buckets
            .into_values()
            .filter(|v| v.len() > 1 && count_distinct_inodes(&all_files, v) >= 2)
            .flatten(),
    );
    // Keep adjacent paths together instead of randomizing disk I/O by hash bucket.
    tier2_candidates.sort_unstable();
    hash_files(
        &all_files,
        &tier2_candidates,
        &mut full_hash_cache,
        cache,
        true,
    );
    drop(tier2_candidates);
    let mut exact_buckets: HashMap<(u64, String), Vec<usize>> = HashMap::new();
    for (&i, hash) in &full_hash_cache {
        exact_buckets
            .entry((all_files[i].logical_bytes, hash.clone()))
            .or_default()
            .push(i);
    }

    // Volume mount & APFS capability cache keyed by st_dev.
    let mut dev_volume_cache: HashMap<u64, (PathBuf, bool)> = HashMap::new();

    // Step 3: Classify exact duplicate groups into Class 1 (worktree_siblings) vs Class 3 (orphan_duplicates).
    let mut worktree_acc: BTreeMap<String, WorktreeAcc> = BTreeMap::new();
    let mut orphan_duplicates: Vec<ExactDuplicateGroup> = Vec::new();

    for ((file_size, blake3_hash), mut indices) in exact_buckets {
        if count_distinct_inodes(&all_files, &indices) < 2 {
            continue;
        }

        // Stable representatives when a worktree contains multiple copies.
        indices.sort_unstable_by(|&a, &b| all_files[a].path.cmp(&all_files[b].path));
        // Annotate each file with its matching worktree (if any).
        let matches: Vec<(usize, Option<WorktreeMatch>)> = indices
            .iter()
            .map(|&idx| (idx, match_worktree(&all_files[idx], &worktree_index)))
            .collect();

        // Group files by canonical_repo -> worktree_root -> Vec<idx>.
        let mut by_repo: BTreeMap<String, (String, BTreeMap<PathBuf, Vec<usize>>)> =
            BTreeMap::new();
        let mut outside_worktrees: Vec<usize> = Vec::new();

        let mut untracked_repos = HashSet::new();
        for (idx, wt_opt) in &matches {
            if let Some(wt) = wt_opt {
                if is_untracked_or_cache_rel_path(&wt.rel_path) {
                    untracked_repos.insert(&wt.canonical_repo);
                }
                let repo_entry = by_repo
                    .entry(wt.canonical_repo.clone())
                    .or_insert_with(|| (wt.repo_name.clone(), BTreeMap::new()));
                repo_entry
                    .1
                    .entry(wt.worktree_root.clone())
                    .or_default()
                    .push(*idx);
            } else {
                outside_worktrees.push(*idx);
            }
        }

        // Record Class 1 worktree sibling overlap whenever a canonical repo has >= 2 distinct worktrees
        // containing this exact file.
        let mut pure_single_repo_siblings = false;
        if outside_worktrees.is_empty() && by_repo.len() == 1 {
            let (_, (_, wt_map)) = by_repo.iter().next().unwrap();
            if wt_map.len() >= 2 && wt_map.values().all(|v| v.len() == 1) {
                pure_single_repo_siblings = true;
            }
        }

        for (canonical_repo, (repo_name, wt_map)) in &by_repo {
            if wt_map.len() >= 2 {
                let acc = worktree_acc
                    .entry(canonical_repo.clone())
                    .or_insert_with(|| WorktreeAcc {
                        canonical_repo: canonical_repo.clone(),
                        repo_name: repo_name.clone(),
                        worktree_paths: BTreeSet::new(),
                        shared_tracked_bytes: 0,
                        duplicated_untracked_bytes: 0,
                    });
                for wt_path in wt_map.keys() {
                    acc.worktree_paths.insert(wt_path.clone());
                }
                let extra_copies = (wt_map.len() - 1) as u64;
                let dup_bytes = file_size.saturating_mul(extra_copies);

                if untracked_repos.contains(canonical_repo) {
                    acc.duplicated_untracked_bytes =
                        acc.duplicated_untracked_bytes.saturating_add(dup_bytes);
                } else {
                    acc.shared_tracked_bytes = acc.shared_tracked_bytes.saturating_add(dup_bytes);
                }
            }
        }

        if pure_single_repo_siblings {
            continue;
        }

        // Build the Class 3 orphan duplicate file list.
        // If a repo contributed multiple sibling worktrees AND there are also orphan copies outside
        // (or intra-worktree duplicates), collapse sibling worktrees of the same repo to 1 representative
        // copy (preserving any intra-worktree extra copies) so sibling worktree bytes aren't double-counted.
        let mut orphan_indices: Vec<usize> = Vec::new();
        orphan_indices.extend(&outside_worktrees);
        for (_, wt_map) in by_repo.values() {
            let mut took_repo_representative = false;
            for files_in_wt in wt_map.values() {
                if !took_repo_representative {
                    orphan_indices.extend(files_in_wt.iter().copied());
                    took_repo_representative = true;
                } else if files_in_wt.len() > 1 {
                    // Intra-worktree extra duplicates inside this second worktree are real duplicates.
                    orphan_indices.extend(files_in_wt[1..].iter().copied());
                }
            }
        }

        let distinct_inodes = count_distinct_inodes(&all_files, &orphan_indices);
        if distinct_inodes < 2 {
            continue;
        }

        let mut entries: Vec<DuplicateFileEntry> = Vec::with_capacity(orphan_indices.len());
        let mut mounts: BTreeSet<PathBuf> = BTreeSet::new();
        // Map dev -> (mount_point, is_apfs, distinct non-.git inodes)
        let mut apfs_dev_inodes: BTreeMap<u64, (PathBuf, HashSet<u64>)> = BTreeMap::new();

        for &idx in &orphan_indices {
            let file = &all_files[idx];
            let (mount_point, is_apfs) = resolve_dev_volume(file, &mut dev_volume_cache);
            mounts.insert(mount_point.clone());

            let in_git_repo = file.root_in_repo
                || file
                    .canonical_path()
                    .ancestors()
                    .any(|p| worktree_index.contains_key(p));

            if is_apfs && !apfs::path_contains_git_component(&file.path) {
                let slot = apfs_dev_inodes
                    .entry(file.dev)
                    .or_insert_with(|| (mount_point.clone(), HashSet::new()));
                slot.1.insert(file.inode);
            }

            entries.push(DuplicateFileEntry {
                path: file.path.clone(),
                volume_mount: mount_point,
                in_git_repo,
                modified_at: file
                    .modified_at
                    .and_then(|(s, ns)| detectors::format_unix_timestamp_rfc3339(s, ns)),
                created_at: file
                    .created_at
                    .and_then(|(s, ns)| detectors::format_unix_timestamp_rfc3339(s, ns)),
                logical_bytes: file.logical_bytes,
                physical_bytes: file.physical_bytes,
                inode: Some(file.inode),
            });
        }

        entries.sort_by(|a, b| a.path.cmp(&b.path));

        let apfs_volume_mount = apfs_dev_inodes
            .into_values()
            .filter(|(_, inos)| inos.len() >= 2)
            .max_by_key(|(_, inos)| inos.len())
            .map(|(mnt, _)| mnt);
        let apfs_clone_eligible = apfs_volume_mount.is_some();
        let cross_drive = mounts.len() > 1;
        let reclaimable_bytes = file_size.saturating_mul((distinct_inodes - 1) as u64);

        orphan_duplicates.push(ExactDuplicateGroup {
            group_id: format!("dup-{}", &blake3_hash[..12]),
            blake3_hash,
            file_size,
            reclaimable_bytes,
            apfs_clone_eligible,
            apfs_volume_mount,
            cross_drive,
            files: entries,
        });
    }

    orphan_duplicates.sort_by(|a, b| {
        b.reclaimable_bytes
            .cmp(&a.reclaimable_bytes)
            .then_with(|| a.blake3_hash.cmp(&b.blake3_hash))
    });

    // Class 1 reports estimated redundant cache space, never actionable exact
    // duplicates. Match same-sized bloat trees at the same worktree-relative path.
    let checkout_paths: HashMap<_, _> =
        worktrees.iter().map(|wt| (wt.root.as_path(), wt)).collect();
    let mut seen = HashSet::new();
    for item in &regenerable_bloat {
        if item.logical_bytes >= req.min_file_size_bytes
            && skip_directory(&item.path, None)
            && let Some(wt) = item.path.ancestors().find_map(|p| checkout_paths.get(p))
            && let Some(acc) = worktree_acc.get_mut(&wt.canonical_repo)
            && acc.worktree_paths.contains(&wt.root)
            && let Ok(rel) = item.path.strip_prefix(&wt.root)
            && !seen.insert((&wt.canonical_repo, rel, item.logical_bytes))
        {
            acc.duplicated_untracked_bytes = acc
                .duplicated_untracked_bytes
                .saturating_add(item.logical_bytes);
        }
    }

    let mut worktree_siblings: Vec<WorktreeSiblingGroup> = worktree_acc
        .into_values()
        .map(|acc| WorktreeSiblingGroup {
            canonical_repo: acc.canonical_repo,
            repo_name: acc.repo_name,
            worktree_paths: acc.worktree_paths.into_iter().collect(),
            shared_tracked_bytes: acc.shared_tracked_bytes,
            duplicated_untracked_bytes: acc.duplicated_untracked_bytes,
        })
        .collect();
    worktree_siblings.sort_by(|a, b| {
        let total_b = b
            .shared_tracked_bytes
            .saturating_add(b.duplicated_untracked_bytes);
        let total_a = a
            .shared_tracked_bytes
            .saturating_add(a.duplicated_untracked_bytes);
        total_b
            .cmp(&total_a)
            .then_with(|| a.canonical_repo.cmp(&b.canonical_repo))
    });

    // Step 4: Class 4 near-duplicate folders (file-hash multiset Jaccard >= 0.50).
    let near_duplicate_folders =
        detect_near_duplicate_folders(folders, &all_files, &worktrees, &mut full_hash_cache, cache);

    let total_reclaimable_bloat_bytes = regenerable_bloat
        .iter()
        .fold(0u64, |acc, item| acc.saturating_add(item.physical_bytes));
    let total_reclaimable_duplicate_bytes = orphan_duplicates
        .iter()
        .fold(0u64, |acc, g| acc.saturating_add(g.reclaimable_bytes));

    Ok(DuplicateReport {
        generated_at: Utc::now().to_rfc3339(),
        scanned_roots: req.roots.clone(),
        worktree_siblings,
        regenerable_bloat,
        orphan_duplicates,
        near_duplicate_folders,
        total_reclaimable_bloat_bytes,
        total_reclaimable_duplicate_bytes,
    })
}

struct WorktreeAcc {
    canonical_repo: String,
    repo_name: String,
    worktree_paths: BTreeSet<PathBuf>,
    shared_tracked_bytes: u64,
    duplicated_untracked_bytes: u64,
}

fn skip_directory(path: &Path, home: Option<&Path>) -> bool {
    let name = path.file_name().and_then(OsStr::to_str).unwrap_or_default();
    matches!(
        name,
        ".git"
            | ".Trashes"
            | ".Spotlight-V100"
            | ".fseventsd"
            | ".DocumentRevisions-V100"
            | "node_modules"
            | ".venv"
            | "venv"
            | "__pycache__"
            | ".next"
            | ".nuxt"
            | ".turbo"
            | "DerivedData"
            | "Pods"
            | ".gradle"
            | ".m2"
    ) || (name == "target"
        && path.parent().is_some_and(|p| {
            p.join("Cargo.toml")
                .symlink_metadata()
                .is_ok_and(|m| m.is_file())
        }))
        || (home.is_some()
            && path.parent() == home
            && matches!(
                name,
                "Library"
                    | ".Trash"
                    | "miniconda3"
                    | "anaconda3"
                    | ".nvm"
                    | ".pyenv"
                    | ".local"
                    | ".npm"
                    | ".cargo"
                    | ".rustup"
                    | ".cache"
            ))
}

fn collect_regular_files(
    roots: &[PathBuf],
    worktrees: &mut Vec<WorktreeRegistration>,
    folders: &mut BTreeMap<PathBuf, PathBuf>,
) -> (Vec<ScannedFile>, Vec<BloatItem>) {
    let home = std::env::var_os("HOME").map(PathBuf::from);
    let mut files = Vec::new();
    let mut bloat = Vec::new();
    let mut seen_canonical = HashSet::new();

    for root in roots {
        let root_in_repo = path_has_enclosing_git_repo(root);
        let root_canon = root.canonicalize().unwrap_or_else(|_| root.clone());
        let canonical = |path: &Path| {
            if root == &root_canon {
                path.to_owned()
            } else if path == root {
                root_canon.clone()
            } else {
                root_canon.join(path.strip_prefix(root).unwrap())
            }
        };
        let file = |path: PathBuf, entry: &RawDirEntry| {
            let mtime_ns = entry.modified_at.map_or(0, |(s, ns)| {
                s.saturating_mul(1_000_000_000)
                    .saturating_add(i64::from(ns))
            });
            ScannedFile {
                canonical_path: (root != &root_canon).then(|| canonical(&path)),
                path,
                logical_bytes: entry.logical_bytes,
                physical_bytes: entry.physical_bytes,
                dev: entry.dev,
                inode: entry.inode,
                root_in_repo,
                mtime_ns,
                created_at: entry.created_at,
                modified_at: entry.modified_at,
            }
        };
        let batches =
            detectors::collect_with_bloat(root, &mut bloat, |dir, entry, depth, entries| {
                if apfs::path_contains_git_component(dir) {
                    return None;
                }
                if entry.is_file {
                    let files = if !entry.is_dataless && entry.logical_bytes > 0 {
                        vec![file(dir.to_owned(), entry)]
                    } else {
                        Vec::new()
                    };
                    return Some((None, None, files));
                }
                if skip_directory(dir, home.as_deref()) {
                    return None;
                }
                let folder = (1..=NEAR_DUPLICATE_MAX_FOLDER_DEPTH)
                    .contains(&depth)
                    .then(|| (canonical(dir), dir.to_owned()));
                let mut registration = None;
                let mut files = Vec::new();
                for item in entries {
                    if item.name_display.eq_ignore_ascii_case(".git") {
                        if !item.is_dataless && !item.is_symlink {
                            registration = detect_git_worktree_registration(dir);
                        }
                    } else if item.is_file && !item.is_dataless && item.logical_bytes > 0 {
                        files.push(file(dir.join(&item.name_os), item));
                    }
                }
                Some((folder, registration, files))
            });
        for (folder, registration, batch) in batches {
            if let Some((canon, path)) = folder {
                folders.entry(canon).or_insert(path);
            }
            worktrees.extend(registration);
            if roots.len() == 1 {
                files.extend(batch);
            } else {
                files.extend(
                    batch
                        .into_iter()
                        .filter(|f| seen_canonical.insert(f.canonical_path().to_owned())),
                );
            }
        }
    }
    detectors::sort_bloat(&mut bloat);
    (files, bloat)
}

fn count_distinct_inodes(all_files: &[ScannedFile], indices: &[usize]) -> usize {
    let mut set: HashSet<(u64, u64)> = HashSet::with_capacity(indices.len());
    for &idx in indices {
        let f = &all_files[idx];
        if f.inode != 0 {
            set.insert((f.dev, f.inode));
        } else {
            // Fallback when inode is unavailable (non-unix).
            set.insert((f.dev, idx as u64 + 1));
        }
    }
    set.len()
}

fn resolve_dev_volume(
    file: &ScannedFile,
    cache: &mut HashMap<u64, (PathBuf, bool)>,
) -> (PathBuf, bool) {
    if let Some(cached) = cache.get(&file.dev) {
        return cached.clone();
    }
    let mount = apfs::volume_mount_for_path(&file.path).unwrap_or_else(|| PathBuf::from("/"));
    let is_apfs = apfs::is_path_on_apfs(&file.path);
    cache.insert(file.dev, (mount.clone(), is_apfs));
    (mount, is_apfs)
}

fn build_worktree_registry(
    scan_roots: &[PathBuf],
    known_worktree_roots: &[PathBuf],
    req_worktree_roots: &[PathBuf],
) -> Vec<WorktreeRegistration> {
    let mut regs = Vec::new();
    let mut explicit_roots: Vec<PathBuf> = Vec::new();
    explicit_roots.extend(known_worktree_roots.iter().cloned());
    explicit_roots.extend(req_worktree_roots.iter().cloned());

    // First register any explicit worktree roots that have real .git metadata.
    let mut non_git_explicit: Vec<PathBuf> = Vec::new();
    for wt in explicit_roots {
        if crate::has_symlink_component(&wt) || !wt.exists() {
            continue;
        }
        if let Some(reg) = detect_git_worktree_registration(&wt) {
            regs.push(reg);
        } else {
            non_git_explicit.push(wt);
        }
    }

    // For explicit worktree roots without a `.git` file/dir (e.g., caller-provided or test worktrees),
    // group siblings by their shared parent directory so they are recognized as worktree siblings.
    for wt in non_git_explicit {
        let canonical_root = std::fs::canonicalize(&wt).unwrap_or_else(|_| wt.clone());
        let parent = canonical_root
            .parent()
            .unwrap_or(&canonical_root)
            .to_path_buf();
        let repo_name = parent
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "worktree-group".to_string());
        regs.push(WorktreeRegistration {
            root: wt,
            canonical_root,
            canonical_repo: parent.to_string_lossy().into_owned(),
            repo_name,
        });
    }

    // Check scan roots themselves for Git metadata (in case a root is inside a repo).
    for root in scan_roots {
        if let Some(reg) = detect_git_worktree_registration(root) {
            regs.push(reg);
        }
    }

    regs
}

fn detect_git_worktree_registration(dir: &Path) -> Option<WorktreeRegistration> {
    let dot_git = dir.join(".git");
    let meta = std::fs::symlink_metadata(&dot_git).ok()?;

    let canonical_root = std::fs::canonicalize(dir).unwrap_or_else(|_| dir.to_path_buf());

    if meta.file_type().is_dir() {
        let repo_name = canonical_root
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| canonical_root.to_string_lossy().into_owned());
        return Some(WorktreeRegistration {
            root: dir.to_path_buf(),
            canonical_repo: canonical_root.to_string_lossy().into_owned(),
            canonical_root,
            repo_name,
        });
    }

    if meta.file_type().is_file() {
        let content = std::fs::read_to_string(&dot_git).ok()?;
        let gitdir_raw = content
            .lines()
            .find_map(|line| line.trim().strip_prefix("gitdir:"))?
            .trim();
        let gitdir_path = if Path::new(gitdir_raw).is_absolute() {
            PathBuf::from(gitdir_raw)
        } else {
            dir.join(gitdir_raw)
        };
        if crate::has_symlink_component(&gitdir_path) {
            return None;
        }
        let common_git_dir = resolve_common_git_dir(&gitdir_path);
        let canonical_repo_path = common_git_dir
            .parent()
            .map(|p| std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf()))
            .unwrap_or_else(|| {
                std::fs::canonicalize(&common_git_dir).unwrap_or(common_git_dir.clone())
            });
        let repo_name = canonical_repo_path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| canonical_repo_path.to_string_lossy().into_owned());

        return Some(WorktreeRegistration {
            root: dir.to_path_buf(),
            canonical_root,
            canonical_repo: canonical_repo_path.to_string_lossy().into_owned(),
            repo_name,
        });
    }

    None
}

fn resolve_common_git_dir(gitdir: &Path) -> PathBuf {
    let commondir_file = gitdir.join("commondir");
    if !crate::has_symlink_component(&commondir_file)
        && let Ok(rel) = std::fs::read_to_string(&commondir_file)
    {
        let trimmed = rel.trim();
        if !trimmed.is_empty() {
            let resolved = if Path::new(trimmed).is_absolute() {
                PathBuf::from(trimmed)
            } else {
                gitdir.join(trimmed)
            };
            return std::fs::canonicalize(&resolved).unwrap_or(resolved);
        }
    }

    // Standard layout: <repo>/.git/worktrees/<name>
    if let Some(worktrees_dir) = gitdir.parent()
        && worktrees_dir.file_name() == Some(OsStr::new("worktrees"))
        && let Some(common_git) = worktrees_dir.parent()
    {
        return std::fs::canonicalize(common_git).unwrap_or_else(|_| common_git.to_path_buf());
    }

    std::fs::canonicalize(gitdir).unwrap_or_else(|_| gitdir.to_path_buf())
}

fn match_worktree(
    file: &ScannedFile,
    worktrees: &HashMap<&Path, &WorktreeRegistration>,
) -> Option<WorktreeMatch> {
    let wt = file
        .canonical_path()
        .ancestors()
        .find_map(|p| worktrees.get(p))?;
    Some(WorktreeMatch {
        worktree_root: wt.root.clone(),
        canonical_repo: wt.canonical_repo.clone(),
        repo_name: wt.repo_name.clone(),
        rel_path: file
            .canonical_path()
            .strip_prefix(&wt.canonical_root)
            .ok()?
            .to_owned(),
    })
}

fn path_has_enclosing_git_repo(path: &Path) -> bool {
    let mut cur = path.parent();
    while let Some(dir) = cur {
        if dir
            .join(".git")
            .symlink_metadata()
            .is_ok_and(|m| !m.is_symlink())
        {
            return true;
        }
        cur = dir.parent();
    }
    false
}

fn is_untracked_or_cache_rel_path(rel: &Path) -> bool {
    rel.components().any(|c| {
        let s = c.as_os_str().to_string_lossy();
        matches!(
            s.as_ref(),
            "node_modules"
                | "target"
                | ".venv"
                | "venv"
                | "__pycache__"
                | ".next"
                | ".nuxt"
                | ".turbo"
                | "DerivedData"
                | "dist"
                | "build"
        )
    })
}

struct CandidateFolder {
    path: PathBuf,
    canon_slash: String,
    depth: usize,
    worktree_repo: Option<String>,
    file_indices: Vec<usize>,
    sizes: HashMap<u64, u64>,
    total_bytes: u64,
}

impl CandidateFolder {
    fn len(&self) -> u64 {
        self.file_indices.len() as u64
    }

    fn size_bound(&self, other: &Self) -> Option<u64> {
        if self.len().min(other.len()) * 2 < self.len().max(other.len())
            || (self.worktree_repo.is_some() && self.worktree_repo == other.worktree_repo)
            || (self.depth < other.depth && other.canon_slash.starts_with(&self.canon_slash))
            || (other.depth < self.depth && self.canon_slash.starts_with(&other.canon_slash))
        {
            return None;
        }
        // Equal content implies equal size. Counting *all* sizes, including
        // ubiquitous sizes omitted from the seed index, gives an upper bound.
        let (small, large) = if self.sizes.len() <= other.sizes.len() {
            (&self.sizes, &other.sizes)
        } else {
            (&other.sizes, &self.sizes)
        };
        let mut inter = 0;
        let mut bytes = 0u64;
        for (&size, &count) in small {
            if let Some(&n) = large.get(&size) {
                let shared = n.min(count);
                inter += shared;
                bytes = bytes.saturating_add(shared.saturating_mul(size));
            }
        }
        let union = self.len() + other.len() - inter;
        (inter as f64 / union as f64 >= NEAR_DUPLICATE_JACCARD_THRESHOLD).then_some(bytes)
    }
}

fn detect_near_duplicate_folders(
    folders: BTreeMap<PathBuf, PathBuf>,
    all_files: &[ScannedFile],
    worktrees: &[WorktreeRegistration],
    full_hash_cache: &mut HashMap<usize, String>,
    cache: Option<&dyn HashCacheProvider>,
) -> Vec<NearDuplicateFolderPair> {
    let repos: HashMap<_, _> = worktrees
        .iter()
        .map(|w| (w.canonical_root.as_path(), &w.canonical_repo))
        .collect();
    let mut candidates = Vec::with_capacity(folders.len());
    let mut index = HashMap::with_capacity(folders.len());
    for (canon, path) in folders {
        candidates.push(CandidateFolder {
            path,
            canon_slash: format!("{}/", canon.display()),
            depth: canon.components().count(),
            worktree_repo: canon
                .ancestors()
                .find_map(|p| repos.get(p).copied())
                .cloned(),
            file_indices: Vec::new(),
            sizes: HashMap::new(),
            total_bytes: 0,
        });
        index.insert(canon, candidates.len() - 1);
    }
    // The collector emits each directory's files together. Resolve their
    // shared ancestry once, including candidates from overlapping roots.
    let mut last_parent = None;
    let mut ancestors = Vec::new();
    for (i, f) in all_files.iter().enumerate() {
        let parent = f.canonical_path().parent();
        if parent != last_parent {
            ancestors.clear();
            if let Some(dir) = parent {
                ancestors.extend(dir.ancestors().filter_map(|p| index.get(p).copied()));
            }
            last_parent = parent;
        }
        for &idx in &ancestors {
            let c = &mut candidates[idx];
            c.file_indices.push(i);
            *c.sizes.entry(f.logical_bytes).or_default() += 1;
            c.total_bytes = c.total_bytes.saturating_add(f.logical_bytes);
        }
    }
    drop(index);
    candidates.retain(|c| !c.file_indices.is_empty());

    // Never materialize a global set of all pairs. Cap each posting at a
    // sentinel 129th entry and only keep the best 500 bounds in a min-heap.
    let mut postings: HashMap<u64, Vec<usize>> = HashMap::new();
    for (i, c) in candidates.iter().enumerate() {
        for &size in c.sizes.keys() {
            let bucket = postings.entry(size).or_default();
            if bucket.len() <= 128 {
                bucket.push(i);
            }
        }
    }
    let mut seen = vec![usize::MAX; candidates.len()];
    let mut top = BinaryHeap::new();
    for (a, c) in candidates.iter().enumerate() {
        for size in c.sizes.keys() {
            let bucket = &postings[size];
            if !(2..=128).contains(&bucket.len()) {
                continue;
            }
            for &b in bucket {
                if b <= a || seen[b] == a {
                    continue;
                }
                seen[b] = a;
                if let Some(bytes) = c.size_bound(&candidates[b]) {
                    top.push(Reverse((bytes, Reverse((a, b)))));
                    if top.len() > 500 {
                        top.pop();
                    }
                }
            }
        }
    }
    drop(postings);
    let pairs_by_size: Vec<_> = top
        .into_sorted_vec()
        .into_iter()
        .map(|Reverse((_, Reverse(pair)))| pair)
        .collect();
    let mut shared_sizes: HashMap<usize, HashSet<u64>> = HashMap::new();
    for &(a, b) in &pairs_by_size {
        for &size in candidates[a].sizes.keys() {
            if candidates[b].sizes.contains_key(&size) {
                shared_sizes.entry(a).or_default().insert(size);
                shared_sizes.entry(b).or_default().insert(size);
            }
        }
    }
    let mut needed = HashSet::new();
    for (&idx, sizes) in &shared_sizes {
        for &i in &candidates[idx].file_indices {
            if sizes.contains(&all_files[i].logical_bytes) && !full_hash_cache.contains_key(&i) {
                needed.insert(i);
            }
        }
    }
    hash_files(
        all_files,
        &needed.into_iter().collect::<Vec<_>>(),
        full_hash_cache,
        cache,
        false,
    );

    let mut multisets = HashMap::new();
    for (idx, sizes) in shared_sizes {
        let mut counts = HashMap::new();
        for &i in &candidates[idx].file_indices {
            let size = all_files[i].logical_bytes;
            if sizes.contains(&size)
                && let Some(hash) = full_hash_cache.get(&i)
            {
                *counts.entry((hash.as_str(), size)).or_insert(0u64) += 1;
            }
        }
        multisets.insert(idx, counts);
    }
    let mut raw_matches = Vec::new();
    for (a, b) in pairs_by_size {
        let mut inter = 0;
        let mut shared_bytes = 0u64;
        for (key, &n) in &multisets[&a] {
            if let Some(&m) = multisets[&b].get(key) {
                let count = m.min(n);
                inter += count;
                shared_bytes = shared_bytes.saturating_add(count.saturating_mul(key.1));
            }
        }
        // Singleton sizes contribute to the union without a disk read.
        let union = candidates[a].len() + candidates[b].len() - inter;
        let jaccard = inter as f64 / union as f64;
        if jaccard >= NEAR_DUPLICATE_JACCARD_THRESHOLD {
            raw_matches.push((a, b, jaccard, shared_bytes, inter, union));
        }
    }
    raw_matches.sort_by_key(|&(a, b, ..)| candidates[a].depth + candidates[b].depth);
    let mut accepted: Vec<(&str, &str)> = Vec::new();
    let mut pairs = Vec::new();
    for (a, b, jaccard, shared_bytes, inter, union) in raw_matches {
        let ca = &candidates[a].canon_slash;
        let cb = &candidates[b].canon_slash;
        if accepted.iter().any(|&(pa, pb)| {
            (ca.starts_with(pa) && cb.starts_with(pb)) || (ca.starts_with(pb) && cb.starts_with(pa))
        }) {
            continue;
        }
        accepted.push((ca, cb));

        let name_a = candidates[a]
            .path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default();
        let name_b = candidates[b]
            .path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_default();
        let pct = (jaccard * 100.0).round();
        let reason = if names_look_related(&name_a, &name_b) {
            format!(
                "Similar folder names ('{name_a}' vs '{name_b}') with {pct:.0}% identical file content ({inter}/{union} files matched via BLAKE3 — likely a recovery or renamed backup copy)."
            )
        } else {
            format!(
                "{pct:.0}% identical file content ({inter}/{union} files matched via BLAKE3 multiset Jaccard)."
            )
        };

        pairs.push(NearDuplicateFolderPair {
            folder_a: candidates[a].path.clone(),
            folder_b: candidates[b].path.clone(),
            jaccard_similarity: (jaccard * 10_000.0).round() / 10_000.0,
            shared_bytes,
            folder_a_bytes: candidates[a].total_bytes,
            folder_b_bytes: candidates[b].total_bytes,
            reason,
        });
    }

    pairs.sort_by(|a, b| {
        b.shared_bytes
            .cmp(&a.shared_bytes)
            .then_with(|| {
                b.jaccard_similarity
                    .partial_cmp(&a.jaccard_similarity)
                    .unwrap_or(std::cmp::Ordering::Equal)
            })
            .then_with(|| a.folder_a.cmp(&b.folder_a))
    });

    pairs
}

fn names_look_related(a: &str, b: &str) -> bool {
    let norm_a = normalize_folder_name(a);
    let norm_b = normalize_folder_name(b);
    if norm_a.is_empty() || norm_b.is_empty() {
        return false;
    }
    norm_a == norm_b || norm_a.starts_with(&norm_b) || norm_b.starts_with(&norm_a)
}

fn normalize_folder_name(name: &str) -> String {
    name.chars()
        .filter(|c| c.is_ascii_alphanumeric())
        .map(|c| c.to_ascii_lowercase())
        .collect()
}
