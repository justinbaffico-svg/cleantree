use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// Normalized filesystem family for a mounted volume.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash)]
#[serde(rename_all = "snake_case")]
pub enum FileSystemType {
    Apfs,
    ExFat,
    HfsPlus,
    Smb,
    Other,
}

/// User-assigned operational role for a drive.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq, Hash, Default)]
#[serde(rename_all = "snake_case")]
pub enum VolumeRole {
    System,
    ActiveProjects,
    BackupVault,
    TravelScratch,
    #[default]
    Unassigned,
}

/// Metadata and capability flags for a mounted macOS volume.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct VolumeInfo {
    pub mount_point: PathBuf,
    pub name: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device_node: Option<String>,
    pub fs_type: FileSystemType,
    pub fs_raw_name: String,
    pub total_bytes: u64,
    pub used_bytes: u64,
    pub free_bytes: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub purgeable_bytes: Option<u64>,
    pub is_internal: bool,
    pub is_removable: bool,
    pub supports_clonefile: bool,
    pub supports_symlinks: bool,
    pub supports_hardlinks: bool,
    pub supports_posix_perms: bool,
    #[serde(default)]
    pub role: VolumeRole,
    #[serde(default)]
    pub warnings: Vec<String>,
    #[serde(default)]
    pub recommended_uses: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub apple_double_count: Option<u64>,
}

/// Request to persist a role assignment for a volume.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct SetVolumeRoleRequest {
    pub mount_point: PathBuf,
    pub role: VolumeRole,
}

/// Single step in a guided Drive Format-Swap checklist.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct FormatSwapStep {
    pub step_number: u32,
    pub title: String,
    pub description: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub command_preview: Option<String>,
    pub verified: bool,
    pub requires_manual_action: bool,
}

/// Request to generate a non-destructive pre-reformat migration & swap plan.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DriveFormatSwapRequest {
    pub source_mount: PathBuf,
    pub staging_mount: PathBuf,
    #[serde(default)]
    pub target_fs: Option<FileSystemType>,
}

/// Guided checklist for migrating data off a volume before reformatting via Disk Utility.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct DriveFormatSwapPlan {
    pub source_mount: PathBuf,
    pub source_name: String,
    pub source_fs: FileSystemType,
    pub target_fs: FileSystemType,
    pub staging_mount: PathBuf,
    pub staging_name: String,
    pub file_count: u64,
    pub total_bytes: u64,
    pub staging_free_bytes: u64,
    pub has_sufficient_space: bool,
    pub estimated_minutes: u32,
    #[serde(default)]
    pub verified_steps: Vec<FormatSwapStep>,
    #[serde(default)]
    pub warnings: Vec<String>,
    pub disk_utility_handoff_note: String,
}
