use serde::{Deserialize, Serialize};
use std::path::PathBuf;

/// Color palette for one appearance mode (light or dark) as `#RRGGBB` hex strings.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ThemePalette {
    pub accent: String,
    pub surface: String,
    pub surface_secondary: String,
    pub code: String,
    pub worktree: String,
    pub regenerable: String,
    pub video: String,
    pub media: String,
    pub duplicates: String,
    pub documents: String,
    pub agent_data: String,
    pub system: String,
    pub other: String,
    pub synced: String,
    pub warning: String,
    pub danger: String,
    pub git_branch: String,
    pub dock_accent: String,
}

/// Customizable UI labels and playful/clean action verbs.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ThemeCopy {
    pub complexity_simple: String,
    pub complexity_explorer: String,
    pub complexity_advanced: String,
    pub verb_scan: String,
    pub verb_clean_bloat: String,
    pub verb_dedup: String,
    pub verb_prune_worktree: String,
    pub verb_offload: String,
    pub verb_wake: String,
    pub verb_eject: String,
    pub verb_travel_sync: String,
    pub verb_forkit: String,
    pub collector_title: String,
}

/// Icon mapping values: either `sf:<SF Symbol Name>` or `asset:icons/<filename>.(svg|png)`.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ThemeIcons {
    pub app: String,
    pub scan: String,
    pub rake: String,
    pub sweep: String,
    pub prune: String,
    pub dock: String,
    pub travel: String,
    pub git_tree: String,
    pub video: String,
    pub awake: String,
    pub forkit: String,
    pub collector: String,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ThemePack {
    pub schema_version: u32,
    pub id: String,
    pub name: String,
    pub author: String,
    pub version: String,
    pub license: String,
    pub description: String,
    #[serde(default)]
    pub built_in: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bundle_dir: Option<PathBuf>,
    pub light: ThemePalette,
    pub dark: ThemePalette,
    pub copy: ThemeCopy,
    pub icons: ThemeIcons,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct ImportThemeZipRequest {
    pub zip_path: PathBuf,
}
