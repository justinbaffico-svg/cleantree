use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::PathBuf;

/// High-level semantic category used for color-coding, sorting, and filtering.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash, Ord, PartialOrd, Default)]
#[serde(rename_all = "snake_case")]
pub enum NodeCategory {
    Code,
    Worktree,
    RegenerableCache,
    VideoProject,
    Media,
    Documents,
    Archive,
    AgentData,
    System,
    #[default]
    Other,
}

/// Parameters for launching a filesystem scan.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ScanRequest {
    #[serde(default)]
    pub incremental: bool,
    pub roots: Vec<PathBuf>,
    #[serde(default = "default_true")]
    pub include_hidden: bool,
    #[serde(default)]
    pub max_depth: Option<usize>,
    #[serde(default = "default_true")]
    pub detect_video: bool,
    #[serde(default = "default_true")]
    pub detect_apfs_snapshots: bool,
}

fn default_true() -> bool {
    true
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ScanJobState {
    Queued,
    Running,
    Completed,
    Cancelled,
    Failed,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ScanStatus {
    pub job_id: String,
    pub state: ScanJobState,
    pub roots: Vec<PathBuf>,
    pub files_scanned: u64,
    pub dirs_scanned: u64,
    pub bytes_scanned: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_path: Option<String>,
    pub started_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub finished_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ScanProgress {
    pub job_id: String,
    pub files_scanned: u64,
    pub dirs_scanned: u64,
    pub bytes_scanned: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub current_path: Option<String>,
}

/// Tree node representing a file or directory with logical vs. physical byte attribution.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct DirNode {
    pub path: PathBuf,
    pub name: String,
    pub logical_bytes: u64,
    pub physical_bytes: u64,
    pub file_count: u64,
    pub dir_count: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub modified_at: Option<String>,
    #[serde(default)]
    pub category: NodeCategory,
    #[serde(default)]
    pub children: Vec<DirNode>,
    #[serde(default)]
    pub badges: Vec<String>,
    #[serde(default)]
    pub is_dir: bool,
    #[serde(default)]
    pub is_symlink: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inode: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hardlink_count: Option<u32>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ApfsSnapshotInfo {
    pub volume_mount: PathBuf,
    pub snapshot_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_at: Option<String>,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum NleKind {
    Premiere,
    FinalCut,
    DaVinci,
    GenericVideo,
}

/// Detected video editing workspace separating irreplaceable footage from regenerable previews/cache.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct VideoProjectInfo {
    pub root: PathBuf,
    pub name: String,
    pub nle_kind: NleKind,
    #[serde(default)]
    pub project_files: Vec<PathBuf>,
    pub media_bytes: u64,
    pub regenerable_cache_bytes: u64,
    #[serde(default)]
    pub cache_paths: Vec<PathBuf>,
    #[serde(default)]
    pub relink_warnings: Vec<String>,
}

/// Private to the scanner and SQLite cache. Never sent in JSON-RPC responses.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ScanPatchMetadata {
    pub request: ScanRequest,
    pub truncated_categories: BTreeMap<PathBuf, BTreeMap<String, u64>>,
    pub hardlink_dirs: std::collections::BTreeSet<PathBuf>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ScanSummary {
    #[serde(default, skip_serializing)]
    pub patch_metadata: Option<ScanPatchMetadata>,
    #[serde(default)]
    pub incremental_used: bool,
    #[serde(default)]
    pub rescanned_subtrees: u64,
    pub scan_id: String,
    pub scanned_at: String,
    pub duration_ms: u64,
    pub roots: Vec<DirNode>,
    pub total_logical_bytes: u64,
    pub total_physical_bytes: u64,
    pub total_files: u64,
    pub total_dirs: u64,
    #[serde(default)]
    pub apfs_snapshots: Vec<ApfsSnapshotInfo>,
    #[serde(default)]
    pub video_projects: Vec<VideoProjectInfo>,
    #[serde(default)]
    pub category_totals: BTreeMap<String, u64>,
    #[serde(default)]
    pub warnings: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct CacheStatus {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_scan_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_scan_at: Option<String>,
    #[serde(default)]
    pub cached_roots: Vec<PathBuf>,
    #[serde(default)]
    pub dirty_paths: Vec<PathBuf>,
    #[serde(default)]
    pub watched_roots: Vec<PathBuf>,
    #[serde(default)]
    pub has_cached_git: bool,
    #[serde(default)]
    pub has_cached_dupes: bool,
    #[serde(default)]
    pub hash_cache_entries: u64,
}
