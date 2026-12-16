use crate::drive::FileSystemType;
use crate::txn::TravelPolicy;
use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// Plain-English safety verdict for a Git checkout or worktree.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum WorktreeVerdict {
    SafeToPrune,
    PushFirst,
    DirtyUncommitted,
    ActiveMain,
}

/// Safe copyable CLI snippets and pre-seeded coding-agent prompt to resolve drift.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HandoffCommands {
    pub catch_up_main_cli: String,
    pub push_branch_cli: String,
    pub safe_prune_cli: String,
    pub agent_prompt: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct WorktreeInfo {
    pub path: PathBuf,
    pub is_main: bool,
    pub is_agent_worktree: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub agent_source: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub branch: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub head_sha: Option<String>,
    pub is_dirty: bool,
    pub uncommitted_count: u32,
    pub ahead_of_main: u32,
    pub behind_of_main: u32,
    pub ahead_of_origin: u32,
    pub behind_of_origin: u32,
    pub has_github_remote: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub github_pr_number: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub github_pr_state: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub github_pr_url: Option<String>,
    pub logical_bytes: u64,
    pub physical_bytes: u64,
    pub regenerable_bytes: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_commit_at: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_modified_at: Option<String>,
    pub verdict: WorktreeVerdict,
    pub verdict_reason: String,
    pub handoff_commands: HandoffCommands,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RepoFamily {
    pub canonical_id: String,
    pub display_name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub remote_url: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub root_commit_sha: Option<String>,
    pub default_branch: String,
    pub total_logical_bytes: u64,
    pub total_physical_bytes: u64,
    #[serde(default)]
    pub duplicate_clone_paths: Vec<PathBuf>,
    #[serde(default)]
    pub worktrees: Vec<WorktreeInfo>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq, Default)]
pub struct GitDiscoverRequest {
    #[serde(default)]
    pub roots: Vec<PathBuf>,
    #[serde(default)]
    pub include_github: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GitDiscoverReport {
    pub discovered_at: String,
    pub scanned_roots: Vec<PathBuf>,
    #[serde(default)]
    pub families: Vec<RepoFamily>,
    pub total_repo_bytes: u64,
    pub total_prunable_bytes: u64,
}

/// User workflow persona tailoring Git hygiene, overview priorities, and ForkIt defaults.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash, Default)]
#[serde(rename_all = "snake_case")]
pub enum WorkerProfile {
    #[default]
    SoftwareDeveloper,
    KnowledgeWorker,
    MediaMarketing,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ProfilePayload {
    pub profile: WorkerProfile,
}

/// Request to analyze a repository's `.gitignore` & binary footprint for a worker profile.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GitHygieneRequest {
    pub repo_path: PathBuf,
    #[serde(default)]
    pub profile: WorkerProfile,
}

/// Profile-tailored recommendation to keep Git fast and lean without losing media.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GitHygieneRecommendation {
    pub repo_path: PathBuf,
    pub profile: WorkerProfile,
    pub heavy_binary_bytes: u64,
    #[serde(default)]
    pub heavy_binary_paths: Vec<PathBuf>,
    #[serde(default)]
    pub suggested_gitignore_entries: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub suggested_media_offload_dir: Option<PathBuf>,
    pub summary: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GitApplyGitignoreRequest {
    pub repo_path: PathBuf,
    #[serde(default)]
    pub profile: WorkerProfile,
    #[serde(default = "default_dry_run_true")]
    pub dry_run: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct GitApplyGitignoreResult {
    pub gitignore_path: PathBuf,
    #[serde(default)]
    pub added_entries: Vec<String>,
    pub preview_block: String,
    pub applied: bool,
}

/// Request to preview or execute a ForkIt GitHub-to-drive clone & setup workflow.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ForkItRequest {
    pub repo_url: String,
    pub target_parent_dir: PathBuf,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub folder_name: Option<String>,
    #[serde(default)]
    pub fork_on_github: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub create_local_symlink_at: Option<PathBuf>,
    #[serde(default)]
    pub travel_policy: TravelPolicy,
    #[serde(default)]
    pub worker_profile: Option<WorkerProfile>,
    #[serde(default = "default_dry_run_true")]
    pub dry_run: bool,
}

fn default_dry_run_true() -> bool {
    true
}

/// Preview or result of a ForkIt GitHub-to-drive setup workflow.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ForkItResult {
    pub repo_url: String,
    pub normalized_url: String,
    pub repo_name: String,
    pub destination_path: PathBuf,
    pub target_volume_mount: PathBuf,
    pub target_fs_type: FileSystemType,
    #[serde(default)]
    pub warnings: Vec<String>,
    pub executed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_symlink: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub travel_mirror_path: Option<PathBuf>,
    pub handoff_commands: HandoffCommands,
}
