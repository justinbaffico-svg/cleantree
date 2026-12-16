mod patch;
pub(crate) mod walk;
pub use patch::patch_scan_summary;
pub mod fallback;
#[cfg(target_os = "macos")]
pub mod macos;

use crate::apfs;
use crate::detectors;
use crate::{CoreError, Result};
use chrono::Utc;
use cleantree_protocol::{
    ApfsSnapshotInfo, DirNode, NodeCategory, ScanPatchMetadata, ScanProgress, ScanRequest,
    ScanSummary,
};
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

#[cfg(unix)]
use std::os::unix::ffi::OsStrExt;

pub type ProgressCallback<'a> = &'a (dyn Fn(ScanProgress) + Send + Sync);

/// Raw directory entry emitted by either the native macOS `getattrlistbulk(2)` backend
/// or the portable `symlink_metadata` fallback backend.
#[derive(Debug, Clone)]
pub struct RawDirEntry {
    pub name_os: OsString,
    pub name_display: String,
    pub is_dir: bool,
    pub is_file: bool,
    pub is_symlink: bool,
    /// FileProvider placeholder. Never open it for content hashing.
    pub is_dataless: bool,
    pub logical_bytes: u64,
    pub physical_bytes: u64,
    pub dev: u64,
    pub inode: u64,
    pub hardlink_count: u32,
    pub created_at: Option<(i64, u32)>,
    pub modified_at: Option<(i64, u32)>,
}

/// Backend selection for directory enumeration (useful for parity testing).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ScannerBackend {
    Auto,
    Fallback,
    #[cfg(target_os = "macos")]
    MacOsBulk,
}

pub fn scan_paths(
    req: &ScanRequest,
    on_progress: Option<ProgressCallback<'_>>,
) -> Result<ScanSummary> {
    let cancel = AtomicBool::new(false);
    scan_paths_cancellable(req, &cancel, on_progress)
}

pub fn scan_paths_cancellable(
    req: &ScanRequest,
    cancel: &AtomicBool,
    on_progress: Option<ProgressCallback<'_>>,
) -> Result<ScanSummary> {
    scan_paths_with_backend(req, cancel, on_progress, ScannerBackend::Auto)
}

/// Same as `scan_paths_cancellable`, with explicit backend selection for parity testing.
pub fn scan_paths_with_backend(
    req: &ScanRequest,
    cancel: &AtomicBool,
    on_progress: Option<ProgressCallback<'_>>,
    backend: ScannerBackend,
) -> Result<ScanSummary> {
    let started = Instant::now();
    let scan_id = uuid::Uuid::new_v4().to_string();

    for root in &req.roots {
        if crate::has_symlink_component(root) {
            return Err(CoreError::SafetyBlocked(format!(
                "Symlink in scan root {}",
                root.display()
            )));
        }
        if !root.exists() {
            return Err(CoreError::NotFound(format!(
                "Scan root does not exist: {}",
                root.display()
            )));
        }
    }

    let mut ctx = ScanContext::new(&scan_id, req, backend, cancel, on_progress);

    let mut root_nodes = Vec::with_capacity(req.roots.len());
    let mut total_logical_bytes = 0u64;
    let mut total_physical_bytes = 0u64;
    let mut total_files = 0u64;
    let mut total_dirs = 0u64;

    for root in &req.roots {
        check_cancelled(cancel)?;
        let node = scan_root_entry(root, &mut ctx)?;
        total_logical_bytes = total_logical_bytes.saturating_add(node.logical_bytes);
        total_physical_bytes = total_physical_bytes.saturating_add(node.physical_bytes);
        total_files = total_files.saturating_add(node.file_count);
        total_dirs = total_dirs.saturating_add(if node.is_dir {
            node.dir_count.saturating_add(1)
        } else {
            node.dir_count
        });
        root_nodes.push(node);
    }

    // Emit final progress snapshot if a callback was provided.
    ctx.emit_progress_now(None);

    check_cancelled(cancel)?;
    let video_projects = ctx.videos.inspect();
    check_cancelled(cancel)?;

    let apfs_snapshots = if req.detect_apfs_snapshots && !req.roots.is_empty() {
        collect_apfs_snapshots(&req.roots, &mut ctx.warnings)
    } else {
        Vec::new()
    };

    check_cancelled(cancel)?;
    let category_totals = ctx.category_totals;
    let warnings = ctx.warnings;

    Ok(ScanSummary {
        patch_metadata: Some(ScanPatchMetadata {
            request: req.clone(),
            truncated_categories: ctx.truncated_categories,
            hardlink_dirs: ctx.hardlink_dirs,
        }),
        incremental_used: false,
        rescanned_subtrees: 0,
        scan_id,
        scanned_at: Utc::now().to_rfc3339(),
        duration_ms: started.elapsed().as_millis() as u64,
        roots: root_nodes,
        total_logical_bytes,
        total_physical_bytes,
        total_files,
        total_dirs,
        apfs_snapshots,
        video_projects,
        category_totals,
        warnings,
    })
}

fn collect_apfs_snapshots(roots: &[PathBuf], warnings: &mut Vec<String>) -> Vec<ApfsSnapshotInfo> {
    let mut mounts = BTreeSet::new();
    for root in roots {
        if let Some(mnt) = apfs::volume_mount_for_path(root)
            && apfs::is_path_on_apfs(&mnt)
        {
            mounts.insert(mnt);
        }
    }

    let mut all_snapshots = Vec::new();
    for mnt in mounts {
        match apfs::list_apfs_local_snapshots(&mnt) {
            Ok(snaps) => all_snapshots.extend(snaps),
            Err(err) => warnings.push(format!(
                "Could not list APFS snapshots on {}: {err}",
                mnt.display()
            )),
        }
    }
    all_snapshots
}

struct ScanContext<'a> {
    scan_id: &'a str,
    include_hidden: bool,
    max_depth: Option<usize>,
    backend: ScannerBackend,
    cancel: &'a AtomicBool,
    on_progress: Option<ProgressCallback<'a>>,
    current_root_dev: u64,
    /// Tracks `(st_dev, st_ino)` for files with `hardlink_count > 1` so physical blocks
    /// are attributed exactly once across the scan.
    seen_hardlinks: HashSet<(u64, u64)>,
    hardlink_dirs: BTreeSet<PathBuf>,
    category_totals: BTreeMap<String, u64>,
    truncated_categories: BTreeMap<PathBuf, BTreeMap<String, u64>>,
    warnings: Vec<String>,
    videos: detectors::VideoCandidates,
    detect_video: bool,
    files_scanned: AtomicU64,
    dirs_scanned: AtomicU64,
    bytes_scanned: AtomicU64,
    last_progress_emit: Mutex<Instant>,
}

impl<'a> ScanContext<'a> {
    fn new(
        scan_id: &'a str,
        req: &ScanRequest,
        backend: ScannerBackend,
        cancel: &'a AtomicBool,
        on_progress: Option<ProgressCallback<'a>>,
    ) -> Self {
        Self {
            scan_id,
            include_hidden: req.include_hidden,
            max_depth: req.max_depth,
            backend,
            cancel,
            on_progress,
            current_root_dev: 0,
            seen_hardlinks: HashSet::new(),
            hardlink_dirs: BTreeSet::new(),
            category_totals: BTreeMap::new(),
            truncated_categories: BTreeMap::new(),
            warnings: Vec::new(),
            videos: detectors::VideoCandidates::default(),
            detect_video: req.detect_video,
            files_scanned: AtomicU64::new(0),
            dirs_scanned: AtomicU64::new(0),
            bytes_scanned: AtomicU64::new(0),
            last_progress_emit: Mutex::new(Instant::now() - Duration::from_secs(1)),
        }
    }

    fn progress(&self, path: &Path, files: u64, dirs: u64, bytes: u64) {
        if self.on_progress.is_none() {
            return;
        }
        self.files_scanned.fetch_add(files, Ordering::Relaxed);
        self.dirs_scanned.fetch_add(dirs, Ordering::Relaxed);
        self.bytes_scanned.fetch_add(bytes, Ordering::Relaxed);
        // Do not queue callbacks behind a busy UI consumer.
        if let Ok(mut last) = self.last_progress_emit.try_lock()
            && last.elapsed() >= Duration::from_millis(100)
        {
            *last = Instant::now();
            self.emit_progress_now(Some(path.to_string_lossy().into_owned()));
        }
    }

    fn emit_progress_now(&self, current_path: Option<String>) {
        if let Some(cb) = self.on_progress {
            cb(ScanProgress {
                job_id: self.scan_id.to_string(),
                files_scanned: self.files_scanned.load(Ordering::Relaxed),
                dirs_scanned: self.dirs_scanned.load(Ordering::Relaxed),
                bytes_scanned: self.bytes_scanned.load(Ordering::Relaxed),
                current_path,
            });
        }
    }

    fn record_category_bytes(&mut self, cat: NodeCategory, physical_bytes: u64) {
        if physical_bytes == 0 {
            return;
        }
        let key = detectors::category_key(cat).to_string();
        let slot = self.category_totals.entry(key).or_insert(0);
        *slot = slot.saturating_add(physical_bytes);
    }

    fn attribute_link(&mut self, path: &Path, entry: &RawDirEntry) -> bool {
        self.hardlink_dirs
            .insert(path.parent().unwrap_or(path).to_owned());
        self.seen_hardlinks.insert((entry.dev, entry.inode))
    }
}

fn scan_root_entry(root: &Path, ctx: &mut ScanContext<'_>) -> Result<DirNode> {
    let entry = walk::root_entry(root)?;
    ctx.current_root_dev = entry.dev;
    if entry.is_dir {
        scan_dir(root, entry, 0, None, ctx)
    } else {
        if ctx.detect_video {
            ctx.videos.observe(root.parent().unwrap_or(root), &entry);
        }
        let shared = is_hardlink(&entry) && !ctx.attribute_link(root, &entry);
        let (category, badges) = detectors::classify_file_semantics(&entry.name_display);
        let node = leaf_node(root.to_owned(), entry, category, badges, shared);
        ctx.record_category_bytes(category, node.physical_bytes);
        ctx.progress(root, 1, 0, node.physical_bytes);
        Ok(node)
    }
}

struct Directory {
    path: PathBuf,
    entry: RawDirEntry,
    depth: usize,
    inherited: Option<NodeCategory>,
    video: bool,
}

type Timestamp = Option<(i64, u32)>;

struct Rollup {
    node: DirNode,
    depth: usize,
    include_children: bool,
    inherited: Option<NodeCategory>,
    category: Option<NodeCategory>,
    weights: BTreeMap<NodeCategory, u64>,
    totals: BTreeMap<NodeCategory, u64>,
    created: Timestamp,
    modified: Timestamp,
    links: Vec<RawDirEntry>,
    videos: detectors::VideoCandidates,
    warnings: Vec<String>,
}

impl Rollup {
    fn add_weight(&mut self, category: NodeCategory, weight: u64) {
        if weight > 0 {
            let total = self.weights.entry(category).or_default();
            *total = total.saturating_add(weight);
        }
    }

    fn add_file(&mut self, entry: RawDirEntry, shared: bool) {
        let (file_category, badges) = detectors::classify_file_semantics(&entry.name_display);
        let category = match self.inherited {
            Some(c @ (NodeCategory::RegenerableCache | NodeCategory::AgentData)) => c,
            _ => file_category,
        };
        let bytes = if shared { 0 } else { entry.physical_bytes };
        self.node.logical_bytes = self.node.logical_bytes.saturating_add(entry.logical_bytes);
        self.node.physical_bytes = self.node.physical_bytes.saturating_add(bytes);
        self.node.file_count += 1;
        self.created = min_ts(self.created, entry.created_at);
        self.modified = max_ts(self.modified, entry.modified_at);
        self.add_weight(category, bytes.max(entry.logical_bytes));
        if bytes > 0 {
            let total = self.totals.entry(category).or_default();
            *total = total.saturating_add(bytes);
        }
        // Beyond max_depth, avoid allocating paths, DirNodes and RFC3339 strings.
        if self.include_children {
            let path = self.node.path.join(&entry.name_os);
            self.node
                .children
                .push(leaf_node(path, entry, category, badges, shared));
        }
    }

    fn add_dir(&mut self, child: Self) {
        let node = child.node;
        self.node.logical_bytes = self.node.logical_bytes.saturating_add(node.logical_bytes);
        self.node.physical_bytes = self.node.physical_bytes.saturating_add(node.physical_bytes);
        self.node.file_count += node.file_count;
        self.node.dir_count += node.dir_count + 1;
        self.created = min_ts(self.created, child.created);
        self.modified = max_ts(self.modified, child.modified);
        self.add_weight(node.category, node.logical_bytes.max(node.physical_bytes));
        for (category, bytes) in child.totals {
            let total = self.totals.entry(category).or_default();
            *total = total.saturating_add(bytes);
        }
        if self.include_children {
            self.node.children.push(node);
        }
    }
}

fn scan_dir(
    path: &Path,
    entry: RawDirEntry,
    depth: usize,
    inherited: Option<NodeCategory>,
    ctx: &mut ScanContext<'_>,
) -> Result<DirNode> {
    check_cancelled(ctx.cancel)?;
    let video = ctx.detect_video && ctx.videos.observe(path.parent().unwrap_or(path), &entry);
    let root = Directory {
        path: path.to_owned(),
        entry,
        depth,
        inherited,
        video,
    };
    let mut rows = walk::try_map_tree(root, |task, children| scan_listing(task, children, ctx))?;
    check_cancelled(ctx.cancel)?;

    // Only multi-link files wait for the deterministic merge. All ordinary
    // files have already been rolled up by the thread that read the directory.
    let mut links = Vec::new();
    for (i, (_, dir)) in rows.iter_mut().enumerate() {
        check_cancelled(ctx.cancel)?;
        ctx.warnings.append(&mut dir.warnings);
        ctx.videos.merge(std::mem::take(&mut dir.videos));
        for entry in dir.links.drain(..) {
            links.push((dir.node.path.join(&entry.name_os), i, entry));
        }
    }
    links.sort_unstable_by(|a, b| a.0.cmp(&b.0));
    for (path, i, entry) in links {
        check_cancelled(ctx.cancel)?;
        let shared = !ctx.attribute_link(&path, &entry);
        let bytes = if shared { 0 } else { entry.physical_bytes };
        rows[i].1.add_file(entry, shared);
        ctx.progress(&path, 1, 0, bytes);
    }

    while let Some((parent, mut dir)) = rows.pop() {
        check_cancelled(ctx.cancel)?;
        if dir.node.badges.iter().any(|b| b == "mount_point_skipped") {
            if parent.is_some() {
                continue;
            }
            return Err(CoreError::SafetyBlocked(
                "Subtree changed during scan".into(),
            ));
        }
        if ctx.max_depth == Some(dir.depth) && !dir.totals.is_empty() {
            let totals = dir
                .totals
                .iter()
                .map(|(&cat, &n)| (detectors::category_key(cat).to_owned(), n))
                .collect();
            ctx.truncated_categories
                .insert(dir.node.path.clone(), totals);
        }
        dir.node.category = dir
            .category
            .unwrap_or_else(|| dominant_child_category(&dir.weights));
        if ctx.max_depth.is_none_or(|limit| dir.depth <= limit) {
            dir.node.created_at = format_ts(dir.created);
            dir.node.modified_at = format_ts(dir.modified);
            sort_children(&mut dir.node.children);
        }
        if let Some(i) = parent {
            rows[i].1.add_dir(dir);
        } else {
            for (cat, bytes) in dir.totals {
                ctx.record_category_bytes(cat, bytes);
            }
            return Ok(dir.node);
        }
    }
    unreachable!("a tree always has a root")
}

fn scan_listing(
    task: Directory,
    children: &mut Vec<Directory>,
    ctx: &ScanContext<'_>,
) -> Result<Rollup> {
    check_cancelled(ctx.cancel)?;
    let Directory {
        path,
        entry,
        depth,
        inherited,
        video,
    } = task;
    let mut warnings = Vec::new();
    let (entries, own, badges) = match ctx.backend.read_dir_on_dev(&path, ctx.current_root_dev) {
        Ok((dev, _)) if !walk::same_device(dev, ctx.current_root_dev) => {
            warnings.push(format!(
                "Skipped cross-filesystem mount point {}",
                path.display()
            ));
            (Vec::new(), None, vec!["mount_point_skipped".to_owned()])
        }
        Ok((_, entries)) => {
            let (own, badges) =
                detectors::classify_directory_semantics(&path, &entry.name_display, Some(&entries));
            (entries, own, badges)
        }
        Err(err) => {
            warnings.push(format!(
                "Could not read directory {}: {err}",
                path.display()
            ));
            (Vec::new(), None, vec!["unreadable".to_owned()])
        }
    };
    let mut dir = Rollup {
        node: DirNode {
            path,
            name: entry.name_display,
            logical_bytes: 0,
            physical_bytes: 0,
            file_count: 0,
            dir_count: 0,
            created_at: None,
            modified_at: None,
            category: NodeCategory::Other,
            children: Vec::new(),
            badges,
            is_dir: true,
            is_symlink: false,
            inode: Some(entry.inode),
            hardlink_count: None,
        },
        depth,
        include_children: ctx.max_depth.is_none_or(|limit| depth < limit),
        inherited: child_category(own, inherited),
        category: own.or(inherited),
        weights: BTreeMap::new(),
        totals: BTreeMap::new(),
        created: entry.created_at,
        modified: entry.modified_at,
        links: Vec::new(),
        videos: detectors::VideoCandidates::default(),
        warnings,
    };
    let mut marker = false;
    let mut reported_files = 0;
    let mut reported_bytes = 0;
    if !dir.node.badges.iter().any(|b| b == "mount_point_skipped") {
        ctx.progress(&dir.node.path, 0, 1, 0);
    }
    for raw in entries {
        check_cancelled(ctx.cancel)?;
        if raw.is_dir && !walk::same_device(raw.dev, ctx.current_root_dev) {
            dir.warnings.push(format!(
                "Skipped cross-filesystem mount point {}",
                dir.node.path.join(raw.name_os).display()
            ));
            continue;
        }
        if !ctx.include_hidden && is_hidden_name(&raw.name_os) {
            // Standalone detection has always included hidden projects, even
            // when their paths are omitted from the storage tree.
            if video {
                dir.videos
                    .collect_subtree(&dir.node.path.join(&raw.name_os), &raw);
            }
            continue;
        }
        let discover = video && dir.videos.observe(&dir.node.path, &raw);
        if raw.is_dir {
            let path = dir.node.path.join(&raw.name_os);
            if path == Path::new("/System/Volumes/Data") {
                dir.warnings.push(
                    "Skipped /System/Volumes/Data to avoid double-counting firmlinked root volume"
                        .to_string(),
                );
                continue;
            }
            children.push(Directory {
                path,
                entry: raw,
                depth: depth + 1,
                inherited: dir.inherited,
                video: discover,
            });
        } else {
            marker |= raw.is_file && is_video_project_marker(&raw.name_display);
            if is_hardlink(&raw) {
                dir.links.push(raw);
            } else {
                dir.add_file(raw, false);
                if dir.node.file_count - reported_files == 256 {
                    ctx.progress(
                        &dir.node.path,
                        256,
                        0,
                        dir.node.physical_bytes - reported_bytes,
                    );
                    reported_files = dir.node.file_count;
                    reported_bytes = dir.node.physical_bytes;
                }
            }
        }
    }
    if marker {
        if !dir.node.badges.iter().any(|b| b == "video_project") {
            dir.node.badges.push("video_project".to_owned());
        }
        dir.category = own.or(Some(NodeCategory::VideoProject));
    }
    ctx.progress(
        &dir.node.path,
        dir.node.file_count - reported_files,
        0,
        dir.node.physical_bytes - reported_bytes,
    );
    Ok(dir)
}

fn is_hardlink(entry: &RawDirEntry) -> bool {
    entry.is_file && entry.hardlink_count > 1 && entry.inode != 0
}

fn format_ts(timestamp: Timestamp) -> Option<String> {
    timestamp.and_then(|(s, ns)| detectors::format_unix_timestamp_rfc3339(s, ns))
}

fn leaf_node(
    path: PathBuf,
    entry: RawDirEntry,
    category: NodeCategory,
    mut badges: Vec<String>,
    shared: bool,
) -> DirNode {
    if entry.is_symlink {
        badges.push("symlink".to_owned());
    }
    if is_hardlink(&entry) {
        badges.push("hardlink".to_owned());
        if shared {
            badges.push("hardlink_shared".to_owned());
        }
    }
    DirNode {
        path,
        name: entry.name_display,
        logical_bytes: entry.logical_bytes,
        physical_bytes: if shared { 0 } else { entry.physical_bytes },
        file_count: 1,
        dir_count: 0,
        created_at: format_ts(entry.created_at),
        modified_at: format_ts(entry.modified_at),
        category,
        children: Vec::new(),
        badges,
        is_dir: false,
        is_symlink: entry.is_symlink,
        inode: Some(entry.inode),
        hardlink_count: Some(entry.hardlink_count),
    }
}

fn child_category(
    own_dir_category: Option<NodeCategory>,
    inherited_category: Option<NodeCategory>,
) -> Option<NodeCategory> {
    match own_dir_category {
        Some(NodeCategory::RegenerableCache) => Some(NodeCategory::RegenerableCache),
        Some(NodeCategory::AgentData) => Some(NodeCategory::AgentData),
        Some(NodeCategory::VideoProject) => Some(NodeCategory::VideoProject),
        _ => inherited_category,
    }
}

fn sort_children(children: &mut [DirNode]) {
    children.sort_by(|a, b| {
        b.physical_bytes
            .cmp(&a.physical_bytes)
            .then_with(|| b.logical_bytes.cmp(&a.logical_bytes))
            .then_with(|| a.name.cmp(&b.name))
            .then_with(|| a.path.cmp(&b.path))
    });
}

fn dominant_child_category(counts: &BTreeMap<NodeCategory, u64>) -> NodeCategory {
    let mut best_non_other: Option<(NodeCategory, u64)> = None;
    let mut best_any: Option<(NodeCategory, u64)> = None;

    for (&cat, &bytes) in counts {
        if best_any.is_none_or(|(_, b)| bytes > b) {
            best_any = Some((cat, bytes));
        }
        if cat != NodeCategory::Other && best_non_other.is_none_or(|(_, b)| bytes > b) {
            best_non_other = Some((cat, bytes));
        }
    }

    best_non_other
        .or(best_any)
        .map(|(cat, _)| cat)
        .unwrap_or(NodeCategory::Other)
}

fn is_hidden_name(name: &OsString) -> bool {
    #[cfg(unix)]
    {
        name.as_os_str().as_bytes().starts_with(b".")
    }
    #[cfg(not(unix))]
    {
        name.to_string_lossy().starts_with('.')
    }
}

fn is_video_project_marker(name: &str) -> bool {
    match name.rsplit_once('.') {
        Some((stem, ext)) if !stem.is_empty() => {
            ext.eq_ignore_ascii_case("prproj")
                || ext.eq_ignore_ascii_case("drp")
                || ext.eq_ignore_ascii_case("fcpxml")
        }
        _ => false,
    }
}

fn min_ts(a: Option<(i64, u32)>, b: Option<(i64, u32)>) -> Option<(i64, u32)> {
    match (a, b) {
        (Some(x), Some(y)) => Some(if x <= y { x } else { y }),
        (Some(x), None) | (None, Some(x)) => Some(x),
        (None, None) => None,
    }
}

fn max_ts(a: Option<(i64, u32)>, b: Option<(i64, u32)>) -> Option<(i64, u32)> {
    match (a, b) {
        (Some(x), Some(y)) => Some(if x >= y { x } else { y }),
        (Some(x), None) | (None, Some(x)) => Some(x),
        (None, None) => None,
    }
}

fn check_cancelled(cancel: &AtomicBool) -> Result<()> {
    if cancel.load(Ordering::Relaxed) {
        Err(CoreError::Other("Scan cancelled".into()))
    } else {
        Ok(())
    }
}
