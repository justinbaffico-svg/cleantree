//! Safe Transaction Engine: dry-run validation, BLAKE3-verified copy/move, Trash-first
//! deletion, SQLite journaling, and undo.
//!
//! Safety principles:
//! * Every [`CollectorItem`] is validated before anything touches disk, and execution
//!   re-validates instead of trusting a previously returned plan.
//! * Deletions go to the Trash. Permanent deletion requires an explicit `force`.
//! * Copies are streamed through BLAKE3, the destination is re-read and re-hashed after
//!   `fsync`, and a source is only sent to the Trash after a 100% hash match.
//! * `.git` internals, system folders, the home folder and mount roots are never touched.

use crate::drive_planner::{
    FREE_SPACE_HEADROOM, fs_supports_symlinks, has_space_with_headroom, nearest_existing_ancestor,
    path_is_within, probe_volume,
};
use crate::{CoreError, Result};
use cleantree_protocol::{
    ActionKind, CollectorItem, DryRunOperation, DryRunPlan, ExecutePlanRequest, FileSystemType,
    TransactionRecord, TransactionStatus, UndoRecipe,
};
use rusqlite::{Connection, OptionalExtension, params};
use std::collections::BTreeMap;
use std::ffi::CString;
use std::fs::{self, File, FileTimes, OpenOptions};
use std::io::{Read, Write};
use std::os::macos::fs::FileTimesExt;
use std::os::unix::ffi::OsStrExt;
#[cfg(unix)]
use std::os::unix::fs::DirBuilderExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path, PathBuf};
use std::sync::RwLock;

// ---------------------------------------------------------------------------
// Paths & timestamps
// ---------------------------------------------------------------------------

pub(crate) fn now_rfc3339() -> String {
    chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

/// `~/Library/Application Support/CleanTree` (not created by this function).
pub fn default_app_support_dir() -> PathBuf {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/tmp"));
    home.join("Library/Application Support/CleanTree")
}

/// Default SQLite journal location used by the daemon.
pub fn default_db_path() -> PathBuf {
    default_app_support_dir().join("cleantree.sqlite3")
}

fn home_dir() -> Option<PathBuf> {
    std::env::var_os("HOME").map(PathBuf::from)
}

/// Resolve existing ancestor components without following a final symlink leaf, so
/// symlinked ancestor traversal is caught while symlink stubs themselves remain inspectable.
fn resolve_parent_preserving_leaf(p: &Path) -> PathBuf {
    let Some(parent) = p.parent() else {
        return p.to_path_buf();
    };
    let Some(name) = p.file_name() else {
        return p.to_path_buf();
    };
    let Some(anc) = nearest_existing_ancestor(parent) else {
        return p.to_path_buf();
    };
    let canon_anc = fs::canonicalize(&anc).unwrap_or_else(|_| anc.clone());
    let tail = parent.strip_prefix(&anc).unwrap_or(Path::new(""));
    canon_anc.join(tail).join(name)
}

/// `true` if any component of `p` (or its resolved parent path) is `.git` (ASCII case-insensitive).
pub fn path_has_git_component(p: &Path) -> bool {
    let has_git = |candidate: &Path| {
        candidate.components().any(|c| {
            matches!(c, Component::Normal(n) if n.to_string_lossy().eq_ignore_ascii_case(".git"))
        })
    };
    has_git(p) || has_git(&resolve_parent_preserving_leaf(p))
}

fn is_protected_single_path(p: &Path) -> bool {
    const EXACT: &[&str] = &[
        "/",
        "/System",
        "/Library",
        "/Applications",
        "/Users",
        "/Volumes",
        "/usr",
        "/bin",
        "/sbin",
        "/etc",
        "/var",
        "/tmp",
        "/private",
        "/private/var",
        "/private/etc",
        "/private/tmp",
        "/opt",
        "/cores",
        "/dev",
        "/Network",
    ];
    if EXACT.iter().any(|e| p == Path::new(e)) {
        return true;
    }
    for prefix in [
        "/System/",
        "/usr/",
        "/bin/",
        "/sbin/",
        "/dev/",
        "/etc/",
        "/private/etc/",
    ] {
        if p.starts_with(prefix) {
            return true;
        }
    }
    // Mount roots like /Volumes/SSD.
    if p.parent() == Some(Path::new("/Volumes")) {
        return true;
    }
    if let Some(home) = home_dir() {
        let homes = [
            home.clone(),
            fs::canonicalize(&home).unwrap_or_else(|_| home.clone()),
        ];
        for h in homes {
            if p == h {
                return true;
            }
            for sub in [
                "Library",
                "Documents",
                "Desktop",
                "Downloads",
                "Pictures",
                "Movies",
                "Music",
                ".Trash",
            ] {
                if p == h.join(sub) {
                    return true;
                }
            }
        }
    }
    false
}

/// Paths CleanTree must never mutate (system folders, home root, mount roots).
pub fn is_protected_path(p: &Path) -> bool {
    if !p.is_absolute() {
        return true;
    }
    if p.components().any(|c| matches!(c, Component::ParentDir)) {
        return true;
    }
    if is_protected_single_path(p) {
        return true;
    }
    let resolved_parent = resolve_parent_preserving_leaf(p);
    if is_protected_single_path(&resolved_parent) {
        return true;
    }
    false
}

// ---------------------------------------------------------------------------
// Trash
// ---------------------------------------------------------------------------

static TRASH_OVERRIDE: RwLock<Option<PathBuf>> = RwLock::new(None);

/// Redirect all CleanTree "move to Trash" operations into `dir` instead of the macOS
/// Trash. Intended for sandboxed tests and for a future "CleanTree quarantine" setting.
/// Pass `None` to restore the system Trash. The `CLEANTREE_TRASH_DIR` environment
/// variable is honored when no override is set.
pub fn set_trash_override_dir(dir: Option<PathBuf>) {
    if let Ok(mut g) = TRASH_OVERRIDE.write() {
        *g = dir;
    }
}

fn trash_override_dir() -> Option<PathBuf> {
    if let Ok(g) = TRASH_OVERRIDE.read()
        && let Some(d) = g.as_ref()
    {
        return Some(d.clone());
    }
    std::env::var_os("CLEANTREE_TRASH_DIR").map(PathBuf::from)
}

/// Move `path` to the Trash. Returns the location it was moved to when known (only when
/// a trash override directory is active; the macOS Trash location is not reported).
pub fn move_to_trash(path: &Path) -> Result<Option<PathBuf>> {
    if is_protected_path(path) {
        return Err(CoreError::SafetyBlocked(format!(
            "refusing to trash protected path {}",
            path.display()
        )));
    }
    fs::symlink_metadata(path)?;
    if let Some(dir) = trash_override_dir() {
        fs::create_dir_all(&dir)?;
        let name = path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| "item".into());
        let dest = dir.join(format!("{}-{}", short_id(), name));
        match fs::rename(path, &dest) {
            Ok(()) => return Ok(Some(dest)),
            Err(e) if e.raw_os_error() == Some(libc::EXDEV) => {
                verified_copy(path, &dest)?;
                remove_permanently(path)?;
                return Ok(Some(dest));
            }
            Err(e) => return Err(e.into()),
        }
    }
    let mut ctx = trash::TrashContext::default();
    {
        use trash::macos::{DeleteMethod, TrashContextExtMacos};
        ctx.set_delete_method(DeleteMethod::NsFileManager);
    }
    ctx.delete(path).map_err(|e| {
        CoreError::Other(format!("move to Trash failed for {}: {e}", path.display()))
    })?;
    Ok(None)
}

fn remove_permanently(path: &Path) -> Result<()> {
    if is_protected_path(path) {
        return Err(CoreError::SafetyBlocked(format!(
            "refusing to delete {}",
            path.display()
        )));
    }
    let meta = fs::symlink_metadata(path)?;
    if meta.is_dir() {
        fs::remove_dir_all(path)?;
    } else {
        fs::remove_file(path)?;
    }
    Ok(())
}

fn short_id() -> String {
    uuid::Uuid::new_v4().simple().to_string()[..12].to_string()
}

// ---------------------------------------------------------------------------
// BLAKE3 verified copy / move
// ---------------------------------------------------------------------------

/// Statistics from a verified copy.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct CopyStats {
    pub files: u64,
    pub dirs: u64,
    pub symlinks: u64,
    pub bytes: u64,
    /// BLAKE3 over the sorted `(relative path, file hash)` manifest of the copied tree.
    pub manifest_digest: String,
}

const BUF_SIZE: usize = 1 << 20;

/// Stream a file through BLAKE3 and return its hex digest.
pub fn blake3_file_hex(path: &Path) -> Result<String> {
    let mut f = File::open(path)?;
    let mut hasher = blake3::Hasher::new();
    let mut buf = vec![0u8; BUF_SIZE];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher.finalize().to_hex().to_string())
}

/// Compute the manifest digest of an existing tree (same algorithm as [`verified_copy`]).
pub fn tree_manifest_digest(root: &Path) -> Result<String> {
    let mut entries = Vec::new();
    collect_manifest(root, Path::new(""), &mut entries)?;
    Ok(manifest_digest(entries))
}

fn collect_manifest(path: &Path, rel: &Path, out: &mut Vec<(PathBuf, String)>) -> Result<()> {
    let meta = fs::symlink_metadata(path)?;
    let ft = meta.file_type();
    if ft.is_symlink() {
        let target = fs::read_link(path)?;
        out.push((
            rel.to_path_buf(),
            format!(
                "link:{}",
                blake3::hash(target.as_os_str().as_bytes()).to_hex()
            ),
        ));
    } else if ft.is_file() {
        out.push((rel.to_path_buf(), blake3_file_hex(path)?));
    } else if ft.is_dir() {
        if !rel.as_os_str().is_empty() {
            out.push((rel.to_path_buf(), "dir".to_string()));
        }
        let mut names = Vec::new();
        for entry_res in fs::read_dir(path)? {
            names.push(entry_res?.file_name());
        }
        names.sort();
        for n in names {
            collect_manifest(&path.join(&n), &rel.join(&n), out)?;
        }
    }
    Ok(())
}

fn manifest_digest(mut entries: Vec<(PathBuf, String)>) -> String {
    entries.sort();
    let mut h = blake3::Hasher::new();
    for (p, d) in entries {
        h.update(p.as_os_str().as_bytes());
        h.update(b"\0");
        h.update(d.as_bytes());
        h.update(b"\n");
    }
    h.finalize().to_hex().to_string()
}

fn copy_file_verified(src: &Path, dst: &Path) -> Result<(String, u64)> {
    let mut input = File::open(src)?;
    let meta = input.metadata()?;
    let mtime_before = meta.modified().ok();
    let mut out = OpenOptions::new().write(true).create_new(true).open(dst)?;
    let mut hasher = blake3::Hasher::new();
    let mut buf = vec![0u8; BUF_SIZE];
    let mut copied = 0u64;
    loop {
        let n = input.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
        out.write_all(&buf[..n])?;
        copied += n as u64;
    }
    out.flush()?;
    out.sync_all()?;
    let src_digest = hasher.finalize().to_hex().to_string();

    let meta_after = fs::metadata(src)?;
    if copied != meta_after.len() || meta_after.modified().ok() != mtime_before {
        return Err(CoreError::SafetyBlocked(format!(
            "{} changed while it was being copied; nothing was removed",
            src.display()
        )));
    }

    out.set_permissions(meta.permissions())?;
    let mut times = FileTimes::new();
    if let Ok(a) = meta.accessed() {
        times = times.set_accessed(a);
    }
    if let Ok(m) = meta.modified() {
        times = times.set_modified(m);
    }
    if let Ok(c) = meta.created() {
        times = times.set_created(c);
    }
    let _ = out.set_times(times);
    drop(out);

    let dst_digest = blake3_file_hex(dst)?;
    if dst_digest != src_digest {
        return Err(CoreError::SafetyBlocked(format!(
            "BLAKE3 mismatch after copying {} (source {src_digest}, destination {dst_digest}); nothing was removed",
            src.display()
        )));
    }
    Ok((src_digest, copied))
}

fn copy_tree(
    src: &Path,
    dst: &Path,
    rel: &Path,
    stats: &mut CopyStats,
    entries: &mut Vec<(PathBuf, String)>,
) -> Result<()> {
    let meta = fs::symlink_metadata(src)?;
    let ft = meta.file_type();
    if ft.is_symlink() {
        let target = fs::read_link(src)?;
        std::os::unix::fs::symlink(&target, dst)?;
        stats.symlinks += 1;
        entries.push((
            rel.to_path_buf(),
            format!(
                "link:{}",
                blake3::hash(target.as_os_str().as_bytes()).to_hex()
            ),
        ));
    } else if ft.is_file() {
        let (digest, n) = copy_file_verified(src, dst)?;
        stats.files += 1;
        stats.bytes += n;
        entries.push((rel.to_path_buf(), digest));
    } else if ft.is_dir() {
        fs::create_dir(dst)?;
        stats.dirs += 1;
        if !rel.as_os_str().is_empty() {
            entries.push((rel.to_path_buf(), "dir".to_string()));
        }
        let mut names = Vec::new();
        for entry_res in fs::read_dir(src)? {
            names.push(entry_res?.file_name());
        }
        names.sort();
        for n in names {
            copy_tree(&src.join(&n), &dst.join(&n), &rel.join(&n), stats, entries)?;
        }
        fs::set_permissions(dst, meta.permissions())?;
        if let Ok(f) = File::open(dst) {
            let mut times = FileTimes::new();
            if let Ok(m) = meta.modified() {
                times = times.set_modified(m);
            }
            if let Ok(a) = meta.accessed() {
                times = times.set_accessed(a);
            }
            let _ = f.set_times(times);
        }
    } else {
        return Err(CoreError::SafetyBlocked(format!(
            "{} is a special file (socket/fifo/device) and cannot be copied",
            src.display()
        )));
    }
    Ok(())
}

fn rename_no_clobber(from: &Path, to: &Path) -> Result<()> {
    let f = CString::new(from.as_os_str().as_bytes())
        .map_err(|_| CoreError::InvalidInput("NUL in path".into()))?;
    let t = CString::new(to.as_os_str().as_bytes())
        .map_err(|_| CoreError::InvalidInput("NUL in path".into()))?;
    // SAFETY: both pointers are valid NUL-terminated C strings.
    let rc = unsafe { libc::renamex_np(f.as_ptr(), t.as_ptr(), libc::RENAME_EXCL) };
    if rc != 0 {
        return Err(CoreError::Io(std::io::Error::last_os_error()));
    }
    Ok(())
}

/// Copy `src` (file, directory tree, or symlink) to `dst` with streaming BLAKE3
/// verification of every file. The copy is staged next to `dst` and atomically renamed
/// into place only after every file verified. `dst` must not exist. The source is never
/// modified.
pub fn verified_copy(src: &Path, dst: &Path) -> Result<CopyStats> {
    fs::symlink_metadata(src)?;
    if fs::symlink_metadata(dst).is_ok() {
        return Err(CoreError::SafetyBlocked(format!(
            "destination {} already exists",
            dst.display()
        )));
    }
    if path_is_within(dst, src) {
        return Err(CoreError::SafetyBlocked(
            "destination is inside the source".into(),
        ));
    }
    let parent = dst
        .parent()
        .ok_or_else(|| CoreError::InvalidInput("destination has no parent".into()))?;
    fs::create_dir_all(parent)?;
    let name = dst
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    let staging = parent.join(format!(".{name}.cleantree-partial-{}", short_id()));

    let mut stats = CopyStats::default();
    let mut entries = Vec::new();
    let res = copy_tree(src, &staging, Path::new(""), &mut stats, &mut entries)
        .and_then(|_| rename_no_clobber(&staging, dst));
    if let Err(e) = res {
        // Only our own partial staging copy is removed.
        if let Ok(m) = fs::symlink_metadata(&staging) {
            if m.is_dir() {
                let _ = fs::remove_dir_all(&staging);
            } else {
                let _ = fs::remove_file(&staging);
            }
        }
        return Err(e);
    }
    stats.manifest_digest = manifest_digest(entries);
    Ok(stats)
}

/// Verified copy followed by moving the source to the Trash (only after a 100% BLAKE3
/// match). Returns the copy stats and the Trash location when known.
pub fn verified_move(src: &Path, dst: &Path) -> Result<(CopyStats, Option<PathBuf>)> {
    if is_protected_path(src) {
        return Err(CoreError::SafetyBlocked(format!(
            "refusing to move protected path {}",
            src.display()
        )));
    }
    let stats = verified_copy(src, dst)?;
    let audit = tree_manifest_digest(dst)?;
    if audit != stats.manifest_digest {
        return Err(CoreError::SafetyBlocked(format!(
            "post-copy audit of {} failed; source left untouched",
            dst.display()
        )));
    }
    let fresh_src = tree_manifest_digest(src)?;
    if fresh_src != stats.manifest_digest {
        return Err(CoreError::SafetyBlocked(format!(
            "source {} changed during copy/audit; aborting Trash removal so both copies stay inspectable",
            src.display()
        )));
    }
    let trashed = move_to_trash(src).map_err(|e| {
        CoreError::Other(format!(
            "copy to {} verified, but moving the source to Trash failed ({e}); both copies exist",
            dst.display()
        ))
    })?;
    Ok((stats, trashed))
}

// ---------------------------------------------------------------------------
// SQLite journal
// ---------------------------------------------------------------------------

/// Open (and initialize) the CleanTree SQLite journal.
pub fn open_db(db_path: &Path) -> Result<Connection> {
    if let Some(parent) = db_path.parent()
        && !parent.as_os_str().is_empty()
    {
        #[cfg(unix)]
        {
            if !parent.exists() {
                fs::DirBuilder::new()
                    .recursive(true)
                    .mode(0o700)
                    .create(parent)?;
            }
        }
        #[cfg(not(unix))]
        fs::create_dir_all(parent)?;
    }
    let conn = Connection::open(db_path)?;
    conn.busy_timeout(std::time::Duration::from_secs(5))?;
    conn.execute_batch(
        "PRAGMA journal_mode=WAL;
         CREATE TABLE IF NOT EXISTS transactions (
             id TEXT PRIMARY KEY,
             created_at TEXT NOT NULL,
             status TEXT NOT NULL,
             summary TEXT NOT NULL,
             record_json TEXT NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE INDEX IF NOT EXISTS idx_transactions_created ON transactions(created_at);
         CREATE TABLE IF NOT EXISTS parked_projects (
             id TEXT PRIMARY KEY,
             name TEXT NOT NULL,
             external_path TEXT NOT NULL,
             record_json TEXT NOT NULL,
             updated_at TEXT NOT NULL
         );
         CREATE INDEX IF NOT EXISTS idx_parked_external ON parked_projects(external_path);",
    )?;
    Ok(conn)
}

fn status_str(s: TransactionStatus) -> &'static str {
    match s {
        TransactionStatus::Completed => "completed",
        TransactionStatus::PartiallyFailed => "partially_failed",
        TransactionStatus::Failed => "failed",
        TransactionStatus::Undone => "undone",
    }
}

/// Insert or replace a transaction record in the journal.
pub fn persist_transaction(db_path: &Path, rec: &TransactionRecord) -> Result<()> {
    let conn = open_db(db_path)?;
    let json = serde_json::to_string(rec).map_err(|e| CoreError::Other(e.to_string()))?;
    conn.execute(
        "INSERT INTO transactions (id, created_at, status, summary, record_json, updated_at)
         VALUES (?1, ?2, ?3, ?4, ?5, ?6)
         ON CONFLICT(id) DO UPDATE SET status=excluded.status, summary=excluded.summary,
             record_json=excluded.record_json, updated_at=excluded.updated_at",
        params![
            rec.id,
            rec.created_at,
            status_str(rec.status),
            rec.summary,
            json,
            now_rfc3339()
        ],
    )?;
    Ok(())
}

/// Load one transaction by id.
pub fn load_transaction(db_path: &Path, id: &str) -> Result<TransactionRecord> {
    let conn = open_db(db_path)?;
    let json: Option<String> = conn
        .query_row(
            "SELECT record_json FROM transactions WHERE id = ?1",
            params![id],
            |r| r.get(0),
        )
        .optional()?;
    let json = json.ok_or_else(|| CoreError::NotFound(format!("transaction {id}")))?;
    serde_json::from_str(&json)
        .map_err(|e| CoreError::Other(format!("corrupt transaction record: {e}")))
}

/// All journaled transactions, newest first.
pub fn list_transactions(db_path: &Path) -> Result<Vec<TransactionRecord>> {
    let conn = open_db(db_path)?;
    let mut stmt =
        conn.prepare("SELECT record_json FROM transactions ORDER BY created_at DESC, rowid DESC")?;
    let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
    let mut out = Vec::new();
    for row in rows {
        let json = row?;
        match serde_json::from_str(&json) {
            Ok(rec) => out.push(rec),
            Err(e) => tracing::warn!("skipping corrupt transaction row: {e}"),
        }
    }
    Ok(out)
}

// ---------------------------------------------------------------------------
// Dry-run validation
// ---------------------------------------------------------------------------

#[derive(Debug, Default)]
struct TreeStats {
    files: u64,
    bytes: u64,
    symlinks: u64,
    special: u64,
    prproj: u64,
    apple_double: Vec<PathBuf>,
    apple_double_bytes: u64,
}

fn tree_stats(root: &Path) -> TreeStats {
    let mut s = TreeStats::default();
    for e in walkdir::WalkDir::new(root)
        .follow_links(false)
        .into_iter()
        .filter_map(|e| e.ok())
    {
        let ft = e.file_type();
        let name = e.file_name().to_string_lossy();
        if ft.is_symlink() {
            s.symlinks += 1;
        } else if ft.is_file() {
            s.files += 1;
            let len = e.metadata().map(|m| m.len()).unwrap_or(0);
            s.bytes += len;
            if name.to_ascii_lowercase().ends_with(".prproj") {
                s.prproj += 1;
            }
            if name.starts_with("._") {
                s.apple_double.push(e.path().to_path_buf());
                s.apple_double_bytes += len;
            }
        } else if !ft.is_dir() {
            s.special += 1;
        }
    }
    s
}

struct Validated {
    op: DryRunOperation,
    hard_block: Option<String>,
    soft_block: Option<String>,
    /// (device, needed bytes, free bytes) for destination space aggregation.
    space: Option<(u64, u64, u64)>,
    apple_double_files: Vec<PathBuf>,
    prune_main_repo: Option<PathBuf>,
}

impl Validated {
    fn blocked(&self, force: bool) -> Option<String> {
        if let Some(h) = &self.hard_block {
            return Some(h.clone());
        }
        if !force {
            return self
                .soft_block
                .as_ref()
                .map(|s| format!("{s} (execute with force=true to override)"));
        }
        None
    }
}

fn is_reclaim(a: ActionKind) -> bool {
    matches!(
        a,
        ActionKind::MoveToTrash
            | ActionKind::PermanentDelete
            | ActionKind::CleanAppleDouble
            | ActionKind::ApfsCloneDedup
            | ActionKind::PruneWorktree
            | ActionKind::Hibernate
    )
}

fn is_copy_like(a: ActionKind) -> bool {
    matches!(
        a,
        ActionKind::VerifiedCopy
            | ActionKind::VerifiedMove
            | ActionKind::OffloadDirect
            | ActionKind::OffloadSymlinkStub
    )
}

fn validate_item(item: &CollectorItem) -> Validated {
    let a = item.action;
    let src = &item.source_path;
    let mut op = DryRunOperation {
        item_id: item.id.clone(),
        action: a,
        source_path: src.clone(),
        destination_path: item.destination_path.clone(),
        bytes_affected: 0,
        is_destructive: matches!(
            a,
            ActionKind::MoveToTrash
                | ActionKind::PermanentDelete
                | ActionKind::CleanAppleDouble
                | ActionKind::PruneWorktree
                | ActionKind::Hibernate
                | ActionKind::ApfsCloneDedup
        ),
        uses_trash: matches!(
            a,
            ActionKind::MoveToTrash
                | ActionKind::CleanAppleDouble
                | ActionKind::PruneWorktree
                | ActionKind::Hibernate
                | ActionKind::VerifiedMove
                | ActionKind::OffloadDirect
                | ActionKind::OffloadSymlinkStub
        ),
        verifies_blake3: is_copy_like(a) || a == ActionKind::ApfsCloneDedup,
        warnings: Vec::new(),
        blocked_reason: None,
    };
    let mut v = Validated {
        op: op.clone(),
        hard_block: None,
        soft_block: None,
        space: None,
        apple_double_files: Vec::new(),
        prune_main_repo: None,
    };
    macro_rules! hard {
        ($($t:tt)*) => {{ v.hard_block = Some(format!($($t)*)); v.op = op; return v; }};
    }

    if !src.is_absolute() {
        hard!("source path must be absolute");
    }
    if is_protected_path(src) {
        hard!(
            "{} is a protected system, home, or volume-root location",
            src.display()
        );
    }
    if path_has_git_component(src) {
        hard!("paths inside .git are internal repository data and are never modified directly");
    }
    let src_meta = match fs::symlink_metadata(src) {
        Ok(m) => m,
        Err(_) => hard!("source {} does not exist", src.display()),
    };

    if matches!(
        a,
        ActionKind::Rehydrate | ActionKind::TravelMirrorSync | ActionKind::TravelMirrorReconcile
    ) {
        hard!("{a:?} runs through its dedicated projects.* method, not the Collector");
    }

    let stats = if src_meta.is_dir() {
        tree_stats(src)
    } else {
        let mut s = TreeStats::default();
        if src_meta.file_type().is_symlink() {
            s.symlinks = 1
        } else {
            s.files = 1;
            s.bytes = src_meta.len();
        }
        if src
            .file_name()
            .map(|n| n.to_string_lossy().starts_with("._"))
            .unwrap_or(false)
        {
            s.apple_double.push(src.clone());
            s.apple_double_bytes = src_meta.len();
        }
        s
    };
    op.bytes_affected = stats.bytes;

    // Git worktree / repo awareness.
    let git_marker = src.join(".git");
    let is_repo_root = src_meta.is_dir() && fs::symlink_metadata(&git_marker).is_ok();
    let dirty_count = if is_repo_root {
        crate::git::uncommitted_count(src)
    } else {
        None
    };

    match a {
        ActionKind::MoveToTrash => {
            if let Some(n) = dirty_count.filter(|n| *n > 0) {
                op.warnings.push(format!(
                    "This Git checkout has {n} uncommitted changes. They go to the Trash with the folder."
                ));
            }
        }
        ActionKind::PermanentDelete => {
            op.warnings
                .push("Permanent delete bypasses the Trash and cannot be undone.".into());
            v.soft_block = Some("permanent delete requires explicit confirmation".into());
            if let Some(n) = dirty_count.filter(|n| *n > 0) {
                op.warnings.push(format!(
                    "This Git checkout has {n} uncommitted changes that will be lost."
                ));
            }
        }
        ActionKind::CleanAppleDouble => {
            if src_meta.is_file() && stats.apple_double.is_empty() {
                hard!("{} is not a ._ AppleDouble file", src.display());
            }
            op.bytes_affected = stats.apple_double_bytes;
            v.apple_double_files = stats.apple_double.clone();
            if v.apple_double_files.is_empty() {
                op.warnings
                    .push("No ._ AppleDouble files were found.".into());
            }
        }
        ActionKind::Hibernate => {
            if !src_meta.is_dir() {
                hard!("hibernate needs a project folder");
            }
            op.bytes_affected = crate::offload::regenerable_dirs(src)
                .iter()
                .map(|(_, b)| *b)
                .sum();
        }
        ActionKind::PruneWorktree => {
            if !src_meta.is_dir() || !git_marker.exists() {
                hard!("{} is not a Git worktree", src.display());
            }
            if git_marker.is_dir() {
                hard!(
                    "{} is a main checkout (its .git is a directory); only linked worktrees can be pruned",
                    src.display()
                );
            }
            match crate::git::verify_linked_worktree_for_prune(src) {
                Ok(main_repo) => {
                    v.prune_main_repo = Some(main_repo);
                }
                Err(err) => {
                    hard!("{err}");
                }
            }
            match dirty_count {
                Some(n) if n > 0 => {
                    v.soft_block = Some(format!("worktree has {n} uncommitted changes"));
                }
                None => {
                    hard!(
                        "Could not verify git working-tree status for {}; refusing to prune fail-open",
                        src.display()
                    );
                }
                _ => {}
            }
            match crate::git::orphaned_commit_count(src) {
                Some(n) if n > 0 => {
                    v.soft_block = Some(format!(
                        "detached HEAD has {n} commits that are on no branch or remote and would be lost"
                    ));
                }
                None => {
                    v.soft_block = Some(
                        "Could not verify whether HEAD commits are reachable from a branch or remote."
                            .into(),
                    );
                }
                _ => {}
            }
            if let Some(n) = crate::git::unpushed_commit_count(src).filter(|n| *n > 0) {
                op.warnings.push(format!(
                    "{n} commits are not pushed to any remote. They stay on the local branch after pruning."
                ));
            }
        }
        ActionKind::ApfsCloneDedup => {
            let Some(dst) = item.destination_path.clone() else {
                hard!("APFS clone dedup needs destination_path (the duplicate to replace)");
            };
            if !dst.is_absolute() || is_protected_path(&dst) || path_has_git_component(&dst) {
                hard!(
                    "duplicate path {} is protected or inside .git",
                    dst.display()
                );
            }
            let dmeta = match fs::symlink_metadata(&dst) {
                Ok(m) => m,
                Err(_) => hard!("duplicate {} does not exist", dst.display()),
            };
            if !src_meta.file_type().is_file() || !dmeta.file_type().is_file() {
                hard!("APFS clone dedup only works on regular files");
            }
            if src_meta.dev() != dmeta.dev() {
                hard!("files are on different volumes; clones only work within one APFS volume");
            }
            if src_meta.ino() == dmeta.ino() {
                hard!("both paths are the same file (hard link)");
            }
            if src_meta.len() != dmeta.len() {
                hard!("files differ in size and are not duplicates");
            }
            match probe_volume(src) {
                Ok(p) if p.fs_type == FileSystemType::Apfs => {}
                Ok(p) => hard!("volume is {} (APFS required for clonefile)", p.fs_raw_name),
                Err(e) => hard!("could not probe volume: {e}"),
            }
            op.bytes_affected = dmeta.len();
        }
        _ => {}
    }

    if is_copy_like(a) {
        let Some(dst) = item.destination_path.clone() else {
            hard!("{a:?} needs a destination_path");
        };
        if !dst.is_absolute() || dst.components().any(|c| matches!(c, Component::ParentDir)) {
            hard!("destination must be an absolute path without ..");
        }
        if is_protected_path(&dst) || path_has_git_component(&dst) {
            hard!("destination {} is a protected location", dst.display());
        }
        if fs::symlink_metadata(&dst).is_ok() {
            hard!(
                "destination {} already exists; CleanTree never overwrites",
                dst.display()
            );
        }
        if path_is_within(&dst, src) {
            hard!("destination is inside the source");
        }
        if stats.special > 0 {
            hard!(
                "source contains {} special files (sockets/fifos/devices) that cannot be copied",
                stats.special
            );
        }
        let Some(anchor) = nearest_existing_ancestor(&dst) else {
            hard!("destination volume is not mounted");
        };
        if anchor != dst.parent().map(Path::to_path_buf).unwrap_or_default() {
            op.warnings.push(format!(
                "Missing destination folders will be created under {}.",
                anchor.display()
            ));
        }
        match probe_volume(&dst) {
            Ok(dprobe) => {
                v.space = Some((dprobe.device, stats.bytes, dprobe.free_bytes));
                if !dprobe.supports_symlinks() {
                    op.warnings.push(format!(
                        "Destination is {}: no symlinks, POSIX permissions, or extended attributes; macOS will create ._ AppleDouble files.",
                        dprobe.fs_raw_name
                    ));
                    if stats.symlinks > 0 {
                        hard!(
                            "source contains {} symlinks that cannot be stored on {} ({})",
                            stats.symlinks,
                            dprobe.fs_raw_name,
                            dprobe.mount_point.display()
                        );
                    }
                }
            }
            Err(e) => hard!("could not inspect destination volume: {e}"),
        }
        if a == ActionKind::OffloadSymlinkStub {
            match probe_volume(src.parent().unwrap_or(Path::new("/"))) {
                Ok(sp) if !fs_supports_symlinks(&sp.fs_raw_name) => {
                    hard!(
                        "the source volume is {} and cannot hold a symlink stub",
                        sp.fs_raw_name
                    );
                }
                Err(e) => hard!("could not inspect source volume: {e}"),
                _ => {}
            }
            if stats.prproj > 0 {
                op.warnings.push(format!(
                    "Found {} Premiere .prproj file(s). Premiere stores absolute media paths and may resolve through the symlink inconsistently; prefer a direct offload and relink media in Premiere.",
                    stats.prproj
                ));
            }
        }
        if let Some(n) = dirty_count.filter(|n| *n > 0) {
            op.warnings.push(format!(
                "Git checkout has {n} uncommitted changes; they are copied as-is."
            ));
        }
    }

    v.op = op;
    v
}

/// Validate every Collector item without touching disk and produce a Dry-Run plan.
pub fn build_dry_run_plan(items: &[CollectorItem]) -> Result<DryRunPlan> {
    let validated = validate_all(items);
    let mut plan = DryRunPlan {
        plan_id: uuid::Uuid::new_v4().to_string(),
        created_at: now_rfc3339(),
        operations: Vec::new(),
        total_bytes_reclaimed: 0,
        total_bytes_moved: 0,
        warnings: Vec::new(),
        blockers: Vec::new(),
        can_execute: false,
    };
    for v in validated {
        let mut op = v.op.clone();
        op.blocked_reason = v.blocked(false);
        if let Some(b) = &op.blocked_reason {
            plan.blockers
                .push(format!("{}: {b}", op.source_path.display()));
        } else if is_reclaim(op.action) {
            plan.total_bytes_reclaimed += op.bytes_affected;
        } else if is_copy_like(op.action) {
            plan.total_bytes_moved += op.bytes_affected;
        }
        for w in &op.warnings {
            plan.warnings
                .push(format!("{}: {w}", op.source_path.display()));
        }
        plan.operations.push(op);
    }
    if items.is_empty() {
        plan.blockers.push("The Collector is empty.".into());
    }
    plan.can_execute = plan.blockers.is_empty();
    Ok(plan)
}

fn canonical_path_for_conflict(p: &Path) -> PathBuf {
    let Some(anc) = nearest_existing_ancestor(p) else {
        return p.to_path_buf();
    };
    let canon_anc = fs::canonicalize(&anc).unwrap_or_else(|_| anc.clone());
    let tail = p.strip_prefix(&anc).unwrap_or(Path::new(""));
    canon_anc.join(tail)
}

fn paths_overlap(a: &Path, b: &Path) -> bool {
    a == b || path_is_within(a, b) || path_is_within(b, a)
}

fn validate_all(items: &[CollectorItem]) -> Vec<Validated> {
    let mut validated: Vec<Validated> = items.iter().map(validate_item).collect();

    let canon_srcs: Vec<PathBuf> = items
        .iter()
        .map(|i| canonical_path_for_conflict(&i.source_path))
        .collect();
    let canon_dsts: Vec<Option<PathBuf>> = items
        .iter()
        .map(|i| i.destination_path.as_deref().map(canonical_path_for_conflict))
        .collect();

    let mut seen_mut_targets = std::collections::HashSet::new();
    let mut conflict_blocks: Vec<Option<String>> = vec![None; items.len()];

    for (idx, item) in items.iter().enumerate() {
        if validated[idx].hard_block.is_some() {
            continue;
        }
        // APFS clone dedup mutates `destination_path` while treating `source_path` as a read-only keeper;
        // multiple duplicates sharing one keeper must be allowed as long as duplicate targets are distinct.
        let mut_target = if item.action == ActionKind::ApfsCloneDedup {
            canon_dsts[idx].clone().unwrap_or_else(|| canon_srcs[idx].clone())
        } else {
            canon_srcs[idx].clone()
        };
        if !seen_mut_targets.insert(mut_target) {
            conflict_blocks[idx] = Some(
                "the same target appears more than once in the Collector".into(),
            );
        }
    }

    for (a_idx, a) in items.iter().enumerate() {
        if validated[a_idx].hard_block.is_some() || conflict_blocks[a_idx].is_some() {
            continue;
        }
        let a_destroys_src = matches!(
            a.action,
            ActionKind::MoveToTrash
                | ActionKind::PermanentDelete
                | ActionKind::VerifiedMove
                | ActionKind::OffloadDirect
                | ActionKind::OffloadSymlinkStub
                | ActionKind::PruneWorktree
                | ActionKind::Hibernate
                | ActionKind::CleanAppleDouble
        );
        let a_mut_target = if a.action == ActionKind::ApfsCloneDedup {
            canon_dsts[a_idx].as_deref()
        } else if a_destroys_src {
            Some(canon_srcs[a_idx].as_path())
        } else {
            None
        };

        for (b_idx, b) in items.iter().enumerate() {
            if a_idx == b_idx
                || validated[b_idx].hard_block.is_some()
                || conflict_blocks[b_idx].is_some()
            {
                continue;
            }
            if let Some(kill_a) = a_mut_target {
                if paths_overlap(kill_a, &canon_srcs[b_idx]) {
                    let keepers_distinct_clone_pair = a.action == ActionKind::Hibernate
                        && b.action == ActionKind::Hibernate
                        && canon_srcs[a_idx] != canon_srcs[b_idx];
                    if !keepers_distinct_clone_pair {
                        conflict_blocks[b_idx] = Some(format!(
                            "batch conflict: overlaps or shares an ancestor with another queued operation ({})",
                            a.label
                        ));
                        continue;
                    }
                }
                if let Some(dst_b) = canon_dsts[b_idx].as_deref()
                    && (dst_b == kill_a || path_is_within(dst_b, kill_a) || path_is_within(kill_a, dst_b))
                {
                    conflict_blocks[b_idx] = Some(format!(
                        "batch conflict: destination {} is destroyed or moved by queued operation ({})",
                        b.destination_path
                            .as_ref()
                            .map(|p| p.display().to_string())
                            .unwrap_or_default(),
                        a.label
                    ));
                    continue;
                }
            }
            if let (Some(dst_a), Some(dst_b)) = (canon_dsts[a_idx].as_deref(), canon_dsts[b_idx].as_deref())
                && paths_overlap(dst_a, dst_b)
            {
                conflict_blocks[b_idx] = Some(format!(
                    "batch conflict: overlapping destination paths with queued operation ({})",
                    a.label
                ));
            }
        }
    }

    for (v, msg) in validated.iter_mut().zip(conflict_blocks) {
        if let Some(reason) = msg
            && v.hard_block.is_none()
        {
            v.hard_block = Some(reason);
        }
    }

    // Aggregate destination space per device (5% headroom).
    let mut per_dev: BTreeMap<u64, (u64, u64)> = BTreeMap::new();
    for v in validated.iter().filter(|v| v.hard_block.is_none()) {
        if let Some((dev, need, free)) = v.space {
            let e = per_dev.entry(dev).or_insert((0, free));
            e.0 += need;
        }
    }
    for v in validated.iter_mut().filter(|v| v.hard_block.is_none()) {
        if let Some((dev, _, _)) = v.space {
            let (need, free) = per_dev[&dev];
            if !has_space_with_headroom(need, free) {
                v.hard_block = Some(format!(
                    "destination volume needs {} bytes (+{}% headroom) but only {free} bytes are free",
                    need,
                    (FREE_SPACE_HEADROOM * 100.0) as u32
                ));
            }
        }
    }
    validated
}

// ---------------------------------------------------------------------------
// Execution
// ---------------------------------------------------------------------------

struct OpOutcome {
    bytes: u64,
    recipes: Vec<UndoRecipe>,
}

fn recipe(
    action: ActionKind,
    src: &Path,
    moved: Option<PathBuf>,
    link: Option<PathBuf>,
    notes: impl Into<String>,
) -> UndoRecipe {
    UndoRecipe {
        action,
        original_source: src.to_path_buf(),
        moved_destination: moved,
        created_symlink: link,
        notes: notes.into(),
    }
}

fn execute_one(v: &Validated, db_path: &Path) -> Result<OpOutcome> {
    let op = &v.op;
    let src = &op.source_path;
    match op.action {
        ActionKind::MoveToTrash => {
            let loc = move_to_trash(src)?;
            let notes = if loc.is_some() {
                "Moved to CleanTree trash folder."
            } else {
                "Moved to the macOS Trash; use Finder to restore."
            };
            Ok(OpOutcome {
                bytes: op.bytes_affected,
                recipes: vec![recipe(op.action, src, loc, None, notes)],
            })
        }
        ActionKind::PermanentDelete => {
            remove_permanently(src)?;
            Ok(OpOutcome {
                bytes: op.bytes_affected,
                recipes: vec![recipe(
                    op.action,
                    src,
                    None,
                    None,
                    "Permanently deleted; not recoverable.",
                )],
            })
        }
        ActionKind::CleanAppleDouble => {
            let mut bytes = 0;
            for f in &v.apple_double_files {
                let len = fs::symlink_metadata(f).map(|m| m.len()).unwrap_or(0);
                move_to_trash(f)?;
                bytes += len;
            }
            Ok(OpOutcome {
                bytes,
                recipes: vec![recipe(
                    op.action,
                    src,
                    None,
                    None,
                    format!(
                        "Trashed {} ._ AppleDouble files.",
                        v.apple_double_files.len()
                    ),
                )],
            })
        }
        ActionKind::VerifiedCopy => {
            let dst = op
                .destination_path
                .clone()
                .ok_or_else(|| CoreError::InvalidInput("missing destination".into()))?;
            let stats = verified_copy(src, &dst)?;
            Ok(OpOutcome {
                bytes: stats.bytes,
                recipes: vec![recipe(
                    op.action,
                    src,
                    Some(dst),
                    None,
                    format!("blake3-manifest={}", stats.manifest_digest),
                )],
            })
        }
        ActionKind::VerifiedMove | ActionKind::OffloadDirect | ActionKind::OffloadSymlinkStub => {
            let dst = op
                .destination_path
                .clone()
                .ok_or_else(|| CoreError::InvalidInput("missing destination".into()))?;
            let (stats, trashed) = verified_move(src, &dst)?;
            let mut link = None;
            if op.action == ActionKind::OffloadSymlinkStub {
                std::os::unix::fs::symlink(&dst, src).map_err(|e| {
                    CoreError::Other(format!(
                        "data is safely at {} but creating the symlink stub failed: {e}",
                        dst.display()
                    ))
                })?;
                link = Some(src.clone());
            }
            if matches!(
                op.action,
                ActionKind::OffloadDirect | ActionKind::OffloadSymlinkStub
            ) {
                crate::offload::register_parked_project(db_path, src, &dst, link.is_some())?;
            }
            let mut notes = format!("blake3-manifest={}", stats.manifest_digest);
            if let Some(t) = &trashed {
                notes.push_str(&format!("; source-trash={}", t.display()));
            }
            Ok(OpOutcome {
                bytes: stats.bytes,
                recipes: vec![recipe(op.action, src, Some(dst), link, notes)],
            })
        }
        ActionKind::PruneWorktree => {
            let loc = move_to_trash(src)?;
            if let Some(main) = &v.prune_main_repo {
                let _ = crate::git::run_git(main, &["worktree", "prune"]);
            }
            Ok(OpOutcome {
                bytes: op.bytes_affected,
                recipes: vec![recipe(
                    op.action,
                    src,
                    loc,
                    None,
                    "Worktree folder moved to Trash and git worktree metadata pruned. The branch is kept; recreate with `git worktree add`.",
                )],
            })
        }
        ActionKind::ApfsCloneDedup => {
            let dst = op
                .destination_path
                .clone()
                .ok_or_else(|| CoreError::InvalidInput("missing duplicate path".into()))?;
            let bytes = clone_dedup(src, &dst)?;
            Ok(OpOutcome {
                bytes,
                recipes: vec![recipe(
                    op.action,
                    src,
                    Some(dst),
                    None,
                    "Duplicate replaced by an APFS clone with identical content; no undo needed.",
                )],
            })
        }
        ActionKind::Hibernate => {
            let m = crate::offload::hibernate_project(src)?;
            Ok(OpOutcome {
                bytes: m.stripped_bytes,
                recipes: vec![recipe(
                    op.action,
                    src,
                    None,
                    None,
                    format!("Rehydrate with: {}", m.rebuild_commands.join("; ")),
                )],
            })
        }
        other => Err(CoreError::InvalidInput(format!(
            "{other:?} is not supported by the Collector"
        ))),
    }
}

/// Replace `duplicate` with an APFS copy-on-write clone of `keeper` after a BLAKE3 match.
pub fn clone_dedup(keeper: &Path, duplicate: &Path) -> Result<u64> {
    crate::apfs::apfs_clone_dedup_file(keeper, duplicate)
}

/// Re-validate and execute Collector items, journaling the result (with undo recipes).
pub fn execute_dry_run_plan(req: &ExecutePlanRequest, db_path: &Path) -> Result<TransactionRecord> {
    if req.items.is_empty() {
        return Err(CoreError::InvalidInput("no items to execute".into()));
    }
    let validated = validate_all(&req.items);
    let mut operations = Vec::new();
    let mut recipes = Vec::new();
    let mut errors = Vec::new();
    let (mut ok, mut reclaimed, mut moved) = (0usize, 0u64, 0u64);

    for v in &validated {
        let mut op = v.op.clone();
        if let Some(b) = v.blocked(req.force) {
            op.blocked_reason = Some(b.clone());
            errors.push(format!("{}: blocked: {b}", op.source_path.display()));
            operations.push(op);
            continue;
        }
        match execute_one(v, db_path) {
            Ok(out) => {
                ok += 1;
                if is_reclaim(op.action) {
                    reclaimed += out.bytes
                } else {
                    moved += out.bytes
                }
                op.bytes_affected = out.bytes;
                recipes.extend(out.recipes);
            }
            Err(e) => {
                errors.push(format!("{}: {e}", op.source_path.display()));
                op.blocked_reason = Some(e.to_string());
            }
        }
        operations.push(op);
    }

    let status = if errors.is_empty() {
        TransactionStatus::Completed
    } else if ok > 0 {
        TransactionStatus::PartiallyFailed
    } else {
        TransactionStatus::Failed
    };
    let undoable = recipes.iter().any(recipe_is_reversible);
    let rec = TransactionRecord {
        id: uuid::Uuid::new_v4().to_string(),
        created_at: now_rfc3339(),
        status,
        summary: format!(
            "{ok} of {} operations succeeded (plan {}); {reclaimed} bytes reclaimed, {moved} bytes moved",
            validated.len(),
            req.plan_id
        ),
        bytes_reclaimed: reclaimed,
        bytes_moved: moved,
        operations,
        undoable,
        undo_recipe: recipes,
        error: if errors.is_empty() {
            None
        } else {
            Some(errors.join("\n"))
        },
    };
    persist_transaction(db_path, &rec)?;
    Ok(rec)
}

fn recipe_is_reversible(r: &UndoRecipe) -> bool {
    match r.action {
        ActionKind::VerifiedMove
        | ActionKind::OffloadDirect
        | ActionKind::OffloadSymlinkStub
        | ActionKind::VerifiedCopy => r.moved_destination.is_some(),
        ActionKind::MoveToTrash => r.moved_destination.is_some(),
        _ => false,
    }
}

fn manifest_from_notes(notes: &str) -> Option<&str> {
    notes
        .split(';')
        .map(str::trim)
        .find_map(|p| p.strip_prefix("blake3-manifest="))
}

fn undo_one(r: &UndoRecipe, db_path: &Path) -> Result<()> {
    let dst = r
        .moved_destination
        .as_ref()
        .ok_or_else(|| CoreError::Other("no destination recorded".into()))?;
    match r.action {
        ActionKind::VerifiedCopy => {
            if let Some(expected) = manifest_from_notes(&r.notes)
                && tree_manifest_digest(dst)? != expected
            {
                return Err(CoreError::SafetyBlocked(format!(
                    "copy at {} was modified after the transaction; leaving it in place",
                    dst.display()
                )));
            }
            move_to_trash(dst)?;
        }
        ActionKind::VerifiedMove | ActionKind::OffloadDirect | ActionKind::OffloadSymlinkStub => {
            if let Some(link) = &r.created_symlink {
                let target = fs::read_link(link).map_err(|_| {
                    CoreError::SafetyBlocked(format!(
                        "{} is no longer a CleanTree symlink stub",
                        link.display()
                    ))
                })?;
                if &target != dst {
                    return Err(CoreError::SafetyBlocked(format!(
                        "symlink {} points to {}, not {}",
                        link.display(),
                        target.display(),
                        dst.display()
                    )));
                }
            } else if fs::symlink_metadata(&r.original_source).is_ok() {
                return Err(CoreError::SafetyBlocked(format!(
                    "{} exists again; refusing to overwrite it",
                    r.original_source.display()
                )));
            }
            if !dst.exists() {
                return Err(CoreError::NotFound(format!(
                    "{} is not available (plug in the external drive before undoing)",
                    dst.display()
                )));
            }
            let src_parent = r
                .original_source
                .parent()
                .ok_or_else(|| CoreError::InvalidInput("original source has no parent".into()))?;
            fs::create_dir_all(src_parent)?;
            let orig_name = r
                .original_source
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_else(|| "restored".into());
            let restore_staging =
                src_parent.join(format!(".{orig_name}.cleantree-restore-{}", short_id()));
            let stats = verified_copy(dst, &restore_staging)?;
            let audit_dst = match tree_manifest_digest(dst) {
                Ok(d) => d,
                Err(err) => {
                    let _ = if fs::symlink_metadata(&restore_staging)
                        .map(|m| m.is_dir())
                        .unwrap_or(false)
                    {
                        fs::remove_dir_all(&restore_staging)
                    } else {
                        fs::remove_file(&restore_staging)
                    };
                    return Err(err);
                }
            };
            if audit_dst != stats.manifest_digest {
                let _ = if fs::symlink_metadata(&restore_staging)
                    .map(|m| m.is_dir())
                    .unwrap_or(false)
                {
                    fs::remove_dir_all(&restore_staging)
                } else {
                    fs::remove_file(&restore_staging)
                };
                return Err(CoreError::SafetyBlocked(format!(
                    "{} changed during restore; symlink stub left intact",
                    dst.display()
                )));
            }
            // Remove the symlink stub only after the restored copy is verified complete on disk.
            if let Some(link) = &r.created_symlink {
                fs::remove_file(link)?;
            }
            rename_no_clobber(&restore_staging, &r.original_source)?;
            move_to_trash(dst).map_err(|e| {
                CoreError::Other(format!(
                    "restored to {} successfully, but moving {} to Trash failed ({e}); both copies exist",
                    r.original_source.display(),
                    dst.display()
                ))
            })?;
            if r.action != ActionKind::VerifiedMove {
                crate::offload::delete_parked_by_external_path(db_path, dst)?;
            }
        }
        ActionKind::MoveToTrash => {
            if fs::symlink_metadata(&r.original_source).is_ok() {
                return Err(CoreError::SafetyBlocked(format!(
                    "{} exists again",
                    r.original_source.display()
                )));
            }
            match fs::rename(dst, &r.original_source) {
                Ok(()) => {}
                Err(e) if e.raw_os_error() == Some(libc::EXDEV) => {
                    verified_move(dst, &r.original_source)?;
                }
                Err(e) => return Err(e.into()),
            }
        }
        other => {
            return Err(CoreError::Other(format!(
                "{other:?} cannot be undone automatically"
            )));
        }
    }
    Ok(())
}

/// Reverse every reversible operation of a transaction (newest first) and mark it Undone.
pub fn undo_transaction(transaction_id: &str, db_path: &Path) -> Result<TransactionRecord> {
    let mut rec = load_transaction(db_path, transaction_id)?;
    if rec.status == TransactionStatus::Undone {
        return Err(CoreError::InvalidInput(format!(
            "transaction {transaction_id} was already undone"
        )));
    }
    if !rec.undoable {
        return Err(CoreError::InvalidInput(format!(
            "transaction {transaction_id} has no automatically reversible operations"
        )));
    }
    let mut errors = Vec::new();
    let mut remaining = Vec::new();
    for r in rec.undo_recipe.iter().rev() {
        if !recipe_is_reversible(r) {
            remaining.push(r.clone());
            continue;
        }
        if let Err(e) = undo_one(r, db_path) {
            errors.push(format!("{}: {e}", r.original_source.display()));
            remaining.push(r.clone());
        }
    }
    remaining.reverse();
    if errors.is_empty() {
        rec.status = TransactionStatus::Undone;
        rec.undoable = false;
        rec.summary = format!("Undone: {}", rec.summary);
        rec.error = None;
        persist_transaction(db_path, &rec)?;
        Ok(rec)
    } else {
        rec.undo_recipe = remaining;
        rec.undoable = rec.undo_recipe.iter().any(recipe_is_reversible);
        rec.error = Some(format!("undo incomplete:\n{}", errors.join("\n")));
        persist_transaction(db_path, &rec)?;
        Err(CoreError::Other(rec.error.clone().unwrap_or_default()))
    }
}
