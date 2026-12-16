use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// Category of automatically detected regenerable artifact.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum BloatKind {
    NodeModules,
    CargoTarget,
    PythonVenv,
    NextBuild,
    XcodeDerivedData,
    PremiereCache,
    AppleDouble,
    AgentCache,
    Other,
}

/// Plain-English safety assessment for cleaning an artifact.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum SafetyRating {
    Safe,
    Review,
    Caution,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct BloatItem {
    pub id: String,
    pub path: PathBuf,
    pub kind: BloatKind,
    pub safety: SafetyRating,
    pub description: String,
    pub rebuild_hint: String,
    pub logical_bytes: u64,
    pub physical_bytes: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub modified_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_project: Option<String>,
}

/// Class 1: Expected file duplication across linked Git worktree siblings.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WorktreeSiblingGroup {
    pub canonical_repo: String,
    pub repo_name: String,
    pub worktree_paths: Vec<PathBuf>,
    pub shared_tracked_bytes: u64,
    pub duplicated_untracked_bytes: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DuplicateFileEntry {
    pub path: PathBuf,
    pub volume_mount: PathBuf,
    pub in_git_repo: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub modified_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_at: Option<String>,
    pub logical_bytes: u64,
    pub physical_bytes: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inode: Option<u64>,
}

/// Class 3: Exact byte-for-byte duplicate files outside git-worktree expected overlap.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ExactDuplicateGroup {
    pub group_id: String,
    pub blake3_hash: String,
    pub file_size: u64,
    pub reclaimable_bytes: u64,
    pub apfs_clone_eligible: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub apfs_volume_mount: Option<PathBuf>,
    pub cross_drive: bool,
    pub files: Vec<DuplicateFileEntry>,
}

/// Class 4: Near-duplicate folders (e.g., recovery copies or renamed project backups).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct NearDuplicateFolderPair {
    pub folder_a: PathBuf,
    pub folder_b: PathBuf,
    pub jaccard_similarity: f64,
    pub shared_bytes: u64,
    pub folder_a_bytes: u64,
    pub folder_b_bytes: u64,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DupesAnalyzeRequest {
    pub roots: Vec<PathBuf>,
    #[serde(default = "default_min_size")]
    pub min_file_size_bytes: u64,
    #[serde(default)]
    pub worktree_roots: Vec<PathBuf>,
}

fn default_min_size() -> u64 {
    4096
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct DuplicateReport {
    pub generated_at: String,
    pub scanned_roots: Vec<PathBuf>,
    #[serde(default)]
    pub worktree_siblings: Vec<WorktreeSiblingGroup>,
    #[serde(default)]
    pub regenerable_bloat: Vec<BloatItem>,
    #[serde(default)]
    pub orphan_duplicates: Vec<ExactDuplicateGroup>,
    #[serde(default)]
    pub near_duplicate_folders: Vec<NearDuplicateFolderPair>,
    pub total_reclaimable_bloat_bytes: u64,
    pub total_reclaimable_duplicate_bytes: u64,
}
