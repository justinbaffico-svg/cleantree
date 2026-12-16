use crate::scan::NodeCategory;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::path::PathBuf;

/// All file and repository mutations supported by the CleanTree Transaction Engine.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum ActionKind {
    MoveToTrash,
    PermanentDelete,
    VerifiedMove,
    VerifiedCopy,
    ApfsCloneDedup,
    OffloadDirect,
    OffloadSymlinkStub,
    Hibernate,
    Rehydrate,
    PruneWorktree,
    CleanAppleDouble,
    TravelMirrorSync,
    TravelMirrorReconcile,
}

/// Staged item inside the Collector basket prior to Dry-Run and Execution.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct CollectorItem {
    pub id: String,
    pub action: ActionKind,
    pub source_path: PathBuf,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub destination_path: Option<PathBuf>,
    pub estimated_bytes: u64,
    pub label: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub category: Option<NodeCategory>,
    #[serde(default)]
    pub options: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct DryRunRequest {
    pub items: Vec<CollectorItem>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DryRunOperation {
    pub item_id: String,
    pub action: ActionKind,
    pub source_path: PathBuf,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub destination_path: Option<PathBuf>,
    pub bytes_affected: u64,
    pub is_destructive: bool,
    pub uses_trash: bool,
    pub verifies_blake3: bool,
    #[serde(default)]
    pub warnings: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub blocked_reason: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DryRunPlan {
    pub plan_id: String,
    pub created_at: String,
    pub operations: Vec<DryRunOperation>,
    pub total_bytes_reclaimed: u64,
    pub total_bytes_moved: u64,
    #[serde(default)]
    pub warnings: Vec<String>,
    #[serde(default)]
    pub blockers: Vec<String>,
    pub can_execute: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct ExecutePlanRequest {
    pub plan_id: String,
    #[serde(default)]
    pub items: Vec<CollectorItem>,
    #[serde(default)]
    pub force: bool,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum TransactionStatus {
    Completed,
    PartiallyFailed,
    Failed,
    Undone,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct UndoRecipe {
    pub action: ActionKind,
    pub original_source: PathBuf,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub moved_destination: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_symlink: Option<PathBuf>,
    pub notes: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TransactionRecord {
    pub id: String,
    pub created_at: String,
    pub status: TransactionStatus,
    pub summary: String,
    pub bytes_reclaimed: u64,
    pub bytes_moved: u64,
    #[serde(default)]
    pub operations: Vec<DryRunOperation>,
    pub undoable: bool,
    #[serde(default)]
    pub undo_recipe: Vec<UndoRecipe>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct UndoRequest {
    pub transaction_id: String,
}

#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Default)]
#[serde(rename_all = "snake_case")]
pub enum TravelPolicy {
    #[default]
    Off,
    GitMirror,
    FullPinned,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum TravelSyncState {
    Synced,
    LocalAhead { commits: u32 },
    ExternalAhead { commits: u32 },
    Diverged { local_commits: u32, external_commits: u32 },
    DirtyExternal,
    Unsynced,
    ExternalOffline,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct HibernateManifest {
    pub created_at: String,
    #[serde(default)]
    pub stripped_dirs: Vec<PathBuf>,
    pub stripped_bytes: u64,
    #[serde(default)]
    pub rebuild_commands: Vec<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ParkedProject {
    pub id: String,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub local_stub_path: Option<PathBuf>,
    pub external_path: PathBuf,
    pub volume_name: String,
    pub volume_mount: PathBuf,
    pub is_online: bool,
    pub is_hibernated: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub hibernate_manifest: Option<HibernateManifest>,
    #[serde(default)]
    pub travel_policy: TravelPolicy,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub travel_mirror_path: Option<PathBuf>,
    pub travel_sync_state: TravelSyncState,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_synced_at: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct TravelSyncRequest {
    pub project_id: String,
    #[serde(default)]
    pub policy: Option<TravelPolicy>,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RehydrateRequest {
    pub project_path: PathBuf,
    #[serde(default)]
    pub execute_commands: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct RehydrateResult {
    pub project_path: PathBuf,
    pub commands: Vec<String>,
    pub executed: bool,
    pub output: String,
}
