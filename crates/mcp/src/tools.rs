use crate::{core, protocol::*};
use cleantree_daemon::{Paths, SYSTEM_CHECK_EJECT, call, telemetry};
use serde_json::{Value, json};

#[derive(Clone, Copy)]
pub(super) enum Tool {
    Volumes,
    Scan,
    Worktrees,
    Duplicates,
    Eject,
    DryRun,
    Travel,
    ForkIt,
    GitHygiene,
}

impl Tool {
    pub(super) const ALL: [Self; 9] = [
        Self::Volumes,
        Self::Scan,
        Self::Worktrees,
        Self::Duplicates,
        Self::Eject,
        Self::DryRun,
        Self::Travel,
        Self::ForkIt,
        Self::GitHygiene,
    ];

    pub(super) fn name(self) -> &'static str {
        match self {
            Self::Volumes => "cleantree_list_volumes",
            Self::Scan => "cleantree_scan_path",
            Self::Worktrees => "cleantree_list_worktrees",
            Self::Duplicates => "cleantree_find_duplicates",
            Self::Eject => "cleantree_check_eject",
            Self::DryRun => "cleantree_dry_run_plan",
            Self::Travel => "cleantree_travel_status",
            Self::ForkIt => "cleantree_forkit_preview",
            Self::GitHygiene => "cleantree_git_hygiene",
        }
    }

    pub(super) fn description(self) -> Value {
        let path_list = || json!({"type": "array", "items": {"type": "string"}});
        let string = || json!({"type": "string"});
        let boolean = || json!({"type": "boolean"});
        let unsigned = || json!({"type": "integer", "minimum": 0});
        let (description, properties, required): (_, _, &[&str]) = match self {
            Self::Volumes => ("List mounted volumes and their roles.", json!({}), &[]),
            Self::Scan => (
                "Scan paths for disk usage.",
                json!({
                    "roots": path_list(), "include_hidden": boolean(), "max_depth": unsigned(),
                    "detect_video": boolean(), "detect_apfs_snapshots": boolean()
                }),
                &["roots"],
            ),
            Self::Worktrees => (
                "Discover Git repositories and worktrees.",
                json!({
                    "roots": path_list(), "include_github": boolean()
                }),
                &[],
            ),
            Self::Duplicates => (
                "Analyze duplicate files under the supplied roots.",
                json!({
                    "roots": path_list(), "min_file_size_bytes": unsigned(), "worktree_roots": path_list()
                }),
                &["roots"],
            ),
            Self::Eject => (
                "Inspect open files and travel state without preparing or ejecting the volume.",
                json!({
                    "mount_point": string()
                }),
                &["mount_point"],
            ),
            Self::DryRun => (
                "Preview a collector plan without applying its actions.",
                json!({
                    "items": {"type": "array", "items": {
                        "type": "object",
                        "properties": {
                            "id": string(), "action": {"type": "string", "enum": [
                                "move_to_trash", "permanent_delete", "verified_move", "verified_copy",
                                "apfs_clone_dedup", "offload_direct", "offload_symlink_stub", "hibernate",
                                "rehydrate", "prune_worktree", "clean_apple_double",
                                "travel_mirror_sync", "travel_mirror_reconcile"
                            ]}, "source_path": string(), "destination_path": string(), "estimated_bytes": unsigned(),
                            "label": string(), "category": string(), "options": {}
                        },
                        "required": ["id", "action", "source_path", "estimated_bytes", "label"]
                    }}
                }),
                &["items"],
            ),
            Self::Travel => (
                "List travel mirror status for parked projects.",
                json!({}),
                &[],
            ),
            Self::ForkIt => (
                "Preview a repository clone and setup without cloning or forking.",
                json!({
                    "repo_url": string(), "target_parent_dir": string(), "folder_name": string(),
                    "fork_on_github": boolean(), "create_local_symlink_at": string(),
                    "travel_policy": {"type": "string", "enum": ["off", "git_mirror", "full_pinned"]},
                    "worker_profile": {"type": "string", "enum": ["software_developer", "knowledge_worker", "media_marketing"]}
                }),
                &["repo_url", "target_parent_dir"],
            ),
            Self::GitHygiene => (
                "Inspect repository binary bloat and recommend profile-tailored .gitignore rules without modifying files.",
                json!({
                    "repo_path": string(),
                    "profile": {"type": "string", "enum": ["software_developer", "knowledge_worker", "media_marketing"]}
                }),
                &["repo_path"],
            ),
        };
        json!({
            "name": self.name(),
            "description": description,
            "inputSchema": {"type": "object", "properties": properties, "required": required},
            "annotations": {"readOnlyHint": true}
        })
    }

    pub(super) async fn run(self, paths: &Paths, args: Value) -> anyhow::Result<Value> {
        anyhow::ensure!(args.is_object(), "Tool arguments must be an object");
        match self {
            Self::Volumes => {
                if let Some(volumes) = daemon_read(paths, methods::VOLUMES_LIST, ()).await? {
                    return Ok(volumes);
                }
            }
            Self::Travel => {
                if let Some(projects) =
                    daemon_read(paths, methods::PROJECTS_LIST_PARKED, ()).await?
                {
                    return Ok(projects);
                }
            }
            Self::Eject => {
                let req: VolumeTargetRequest = serde_json::from_value(args)?;
                if let Some(report) = daemon_read(paths, SYSTEM_CHECK_EJECT, &req).await? {
                    return Ok(report);
                }
                return Ok(serde_json::to_value(
                    telemetry::check_eject(req.mount_point, paths.db()).await,
                )?);
            }
            _ => {}
        }
        let paths = paths.clone();
        tokio::task::spawn_blocking(move || self.run_core(&paths, args)).await?
    }

    fn run_core(self, paths: &Paths, args: Value) -> anyhow::Result<Value> {
        Ok(match self {
            Self::Volumes => {
                serde_json::to_value(cleantree_daemon::state::volumes_read_only(&paths.db())?)?
            }
            Self::Scan => {
                let req: ScanRequest = serde_json::from_value(args)?;
                anyhow::ensure!(!req.roots.is_empty(), "Specify at least one scan root");
                serde_json::to_value(core::scanner::scan_paths(&req, None)?)?
            }
            Self::Worktrees => serde_json::to_value(core::git::discover_git_repos(
                &serde_json::from_value(args)?,
            )?)?,
            Self::Duplicates => {
                let req: DupesAnalyzeRequest = serde_json::from_value(args)?;
                anyhow::ensure!(
                    !req.roots.is_empty(),
                    "Specify at least one duplicate search root"
                );
                serde_json::to_value(core::dedup::analyze_duplicates(&req, &req.worktree_roots)?)?
            }
            Self::DryRun => {
                let req: DryRunRequest = serde_json::from_value(args)?;
                serde_json::to_value(core::txn::build_dry_run_plan(&req.items)?)?
            }
            Self::Travel => {
                let db = paths.db();
                serde_json::to_value(core::offload::list_parked_projects_read_only(&db)?)?
            }
            Self::ForkIt => {
                let mut req: ForkItRequest = serde_json::from_value(args)?;
                req.dry_run = true;
                let ctx = core::git::ForkItContext {
                    mirror_base_dir: paths.mirrors(),
                    db_path: paths.db(),
                };
                serde_json::to_value(core::git::forkit_preview_with(&req, &ctx)?)?
            }
            Self::GitHygiene => {
                let req: GitHygieneRequest = serde_json::from_value(args)?;
                serde_json::to_value(core::git::analyze_git_hygiene(&req.repo_path, req.profile)?)?
            }
            Self::Eject => unreachable!("Handled asynchronously by the eject checker"),
        })
    }
}

pub(super) async fn themes(paths: &Paths) -> anyhow::Result<Value> {
    if let Some(themes) = daemon_read(paths, methods::THEMES_LIST, ()).await? {
        return Ok(themes);
    }
    let themes = paths.themes();
    tokio::task::spawn_blocking(move || {
        Ok(serde_json::to_value(core::theme::list_all_themes(
            &themes,
        )?)?)
    })
    .await?
}

async fn daemon_read(
    paths: &Paths,
    method: &str,
    params: impl serde::Serialize,
) -> anyhow::Result<Option<Value>> {
    match call(&paths.socket, method, params).await {
        Ok(result) => Ok(Some(result)),
        Err(error)
            if error.downcast_ref::<std::io::Error>().is_some_and(|cause| {
                matches!(
                    cause.kind(),
                    std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused
                )
            }) =>
        {
            Ok(None)
        }
        Err(error) => Err(error),
    }
}
