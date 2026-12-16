use clap::{Parser, Subcommand, ValueEnum};
use cleantree_core as core;
use cleantree_daemon::{OffloadRequest, PROJECTS_OFFLOAD, Paths, call, launchd, state, telemetry};
use cleantree_protocol::{methods::*, *};
use serde_json::Value;
use std::path::{Path, PathBuf};

#[derive(Parser)]
#[command(name = "cleantree", version, about)]
struct Cli {
    /// Emit compact JSON
    #[arg(long, global = true)]
    json: bool,
    /// Daemon socket path (or CLEANTREE_SOCKET)
    #[arg(long, global = true)]
    socket: Option<PathBuf>,
    /// Daemon state directory (or CLEANTREE_DATA_DIR)
    #[arg(long, global = true)]
    data_dir: Option<PathBuf>,
    #[command(subcommand)]
    command: Command,
}

#[derive(Clone, Copy, Debug, ValueEnum)]
enum ProfileArg {
    Dev,
    Knowledge,
    Media,
}

impl From<ProfileArg> for WorkerProfile {
    fn from(value: ProfileArg) -> Self {
        match value {
            ProfileArg::Dev => Self::SoftwareDeveloper,
            ProfileArg::Knowledge => Self::KnowledgeWorker,
            ProfileArg::Media => Self::MediaMarketing,
        }
    }
}

#[derive(Subcommand)]
enum Command {
    /// Scan paths and report disk usage
    Scan {
        #[arg(required = true)]
        paths: Vec<PathBuf>,
        #[arg(long)]
        no_hidden: bool,
        #[arg(long)]
        max_depth: Option<usize>,
    },
    /// List mounted drives and their CleanTree roles
    Drives,
    /// Discover Git repositories and linked worktrees
    Worktrees {
        #[arg(long, num_args = 1..)]
        roots: Vec<PathBuf>,
        #[arg(long)]
        github: bool,
    },
    /// Find duplicate files
    Dupes {
        #[arg(required = true)]
        paths: Vec<PathBuf>,
        #[arg(long, default_value_t = 4096)]
        min_size: u64,
    },
    /// Preview or apply a repository clone and setup
    Forkit {
        repo_url: String,
        #[arg(long)]
        to: PathBuf,
        #[arg(long)]
        name: Option<String>,
        #[arg(long)]
        fork: bool,
        #[arg(long)]
        symlink: Option<PathBuf>,
        #[arg(long, value_enum, default_value = "off")]
        travel: Policy,
        #[arg(long, value_enum)]
        profile: Option<ProfileArg>,
        /// Execute the previewed actions
        #[arg(long)]
        apply: bool,
    },
    /// Analyze repository binary bloat and profile-tailored .gitignore hygiene
    GitHygiene {
        path: PathBuf,
        #[arg(long, value_enum, default_value = "dev")]
        profile: ProfileArg,
        /// Append missing profile .gitignore rules (preview only unless passed)
        #[arg(long)]
        apply_gitignore: bool,
    },
    /// Preview or apply a project offload
    Offload {
        src: PathBuf,
        #[arg(long)]
        to: PathBuf,
        #[arg(long)]
        symlink: bool,
        #[arg(long)]
        hibernate: bool,
        /// Move the project to the destination
        #[arg(long)]
        apply: bool,
    },
    /// Manage travel mirrors for parked projects
    Travel {
        #[command(subcommand)]
        command: TravelCommand,
    },
    /// Release daemon resources and inspect whether a volume can be ejected
    EjectCheck { volume: PathBuf },
    /// List and import theme packs
    Theme {
        #[command(subcommand)]
        command: ThemeCommand,
    },
    /// Run or manage the user LaunchAgent
    Daemon {
        #[command(subcommand)]
        command: DaemonCommand,
    },
    /// Serve the local, read-only MCP interface on stdin/stdout
    Mcp,
}

#[derive(Clone, Copy, Debug, ValueEnum)]
enum Policy {
    Off,
    GitMirror,
    FullPinned,
}

impl From<Policy> for TravelPolicy {
    fn from(value: Policy) -> Self {
        match value {
            Policy::Off => Self::Off,
            Policy::GitMirror => Self::GitMirror,
            Policy::FullPinned => Self::FullPinned,
        }
    }
}

#[derive(Subcommand)]
enum TravelCommand {
    Sync {
        project_id: String,
        #[arg(long, value_enum)]
        policy: Option<Policy>,
    },
    Reconcile {
        project_id: String,
        /// Apply this mirror policy after a successful reconciliation
        #[arg(long, value_enum)]
        policy: Option<Policy>,
    },
    Status,
}

#[derive(Subcommand)]
enum ThemeCommand {
    List,
    Import { zip_path: PathBuf },
}

#[derive(Subcommand)]
enum DaemonCommand {
    Run,
    Status,
    Install,
    Uninstall,
}

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let cli = Cli::parse();
    tracing_subscriber::fmt()
        .with_env_filter(tracing_subscriber::EnvFilter::from_default_env())
        .with_writer(std::io::stderr)
        .init();
    let explicit_socket = cli.socket.is_some();
    let paths = Paths::resolve(cli.socket, cli.data_dir)?;
    if let Some(result) = execute(cli.command, paths, explicit_socket).await? {
        if cli.json {
            println!("{}", serde_json::to_string(&result)?);
        } else {
            println!("{}", serde_json::to_string_pretty(&result)?);
        }
    }
    Ok(())
}

fn absolute_paths(paths: Vec<PathBuf>) -> std::io::Result<Vec<PathBuf>> {
    paths.into_iter().map(std::path::absolute).collect()
}

fn is_daemon_unavailable(error: &anyhow::Error) -> bool {
    error.downcast_ref::<std::io::Error>().is_some_and(|cause| {
        matches!(
            cause.kind(),
            std::io::ErrorKind::NotFound | std::io::ErrorKind::ConnectionRefused
        )
    })
}

async fn call_or_fallback<F, Fut>(
    socket: &Path,
    explicit_socket: bool,
    method: &str,
    params: impl serde::Serialize + Clone,
    fallback: F,
) -> anyhow::Result<Value>
where
    F: FnOnce() -> Fut,
    Fut: std::future::Future<Output = anyhow::Result<Value>>,
{
    match call(socket, method, params).await {
        Ok(value) => Ok(value),
        Err(error) if !explicit_socket && is_daemon_unavailable(&error) => fallback().await,
        Err(error) => Err(error),
    }
}

async fn execute(
    command: Command,
    paths: Paths,
    explicit_socket: bool,
) -> anyhow::Result<Option<Value>> {
    let socket = &paths.socket;
    let result = match command {
        Command::Scan {
            paths: scan_paths_arg,
            no_hidden,
            max_depth,
        } => {
            let req = ScanRequest {
                incremental: false,
                roots: absolute_paths(scan_paths_arg)?,
                include_hidden: !no_hidden,
                max_depth,
                detect_video: true,
                detect_apfs_snapshots: true,
            };
            match scan(socket, req.clone()).await {
                Ok(value) => value,
                Err(error) if !explicit_socket && is_daemon_unavailable(&error) => {
                    tokio::task::spawn_blocking(move || {
                        Ok::<_, anyhow::Error>(serde_json::to_value(
                            core::scanner::scan_paths(&req, None)?,
                        )?)
                    })
                    .await??
                }
                Err(error) => return Err(error),
            }
        }
        Command::Drives => {
            let db = paths.db();
            call_or_fallback(socket, explicit_socket, VOLUMES_LIST, (), move || async move {
                tokio::task::spawn_blocking(move || {
                    Ok(serde_json::to_value(state::volumes_read_only(&db)?)?)
                })
                .await?
            })
            .await?
        }
        Command::Worktrees { roots, github } => {
            let req = GitDiscoverRequest {
                roots: absolute_paths(roots)?,
                include_github: github,
            };
            call_or_fallback(
                socket,
                explicit_socket,
                GIT_DISCOVER,
                req.clone(),
                move || async move {
                    tokio::task::spawn_blocking(move || {
                        Ok(serde_json::to_value(core::git::discover_git_repos(&req)?)?)
                    })
                    .await?
                },
            )
            .await?
        }
        Command::Dupes {
            paths: dup_paths,
            min_size,
        } => {
            let req = DupesAnalyzeRequest {
                roots: absolute_paths(dup_paths)?,
                min_file_size_bytes: min_size,
                worktree_roots: Vec::new(),
            };
            call_or_fallback(
                socket,
                explicit_socket,
                DUPES_ANALYZE,
                req.clone(),
                move || async move {
                    tokio::task::spawn_blocking(move || {
                        Ok(serde_json::to_value(core::dedup::analyze_duplicates(
                            &req,
                            &req.worktree_roots,
                        )?)?)
                    })
                    .await?
                },
            )
            .await?
        }
        Command::Forkit {
            repo_url,
            to,
            name,
            fork,
            symlink,
            travel,
            profile,
            apply,
        } => {
            let request = ForkItRequest {
                repo_url,
                target_parent_dir: std::path::absolute(to)?,
                folder_name: name,
                fork_on_github: fork,
                create_local_symlink_at: symlink.map(std::path::absolute).transpose()?,
                travel_policy: travel.into(),
                worker_profile: profile.map(Into::into),
                dry_run: !apply,
            };
            let method = if apply {
                GIT_FORKIT_CLONE
            } else {
                GIT_FORKIT_PREVIEW
            };
            let ctx = core::git::ForkItContext {
                mirror_base_dir: paths.mirrors(),
                db_path: paths.db(),
            };
            let req_clone = request.clone();
            call_or_fallback(
                socket,
                explicit_socket,
                method,
                request,
                move || async move {
                    tokio::task::spawn_blocking(move || {
                        let out = if apply {
                            core::git::forkit_execute_with(&req_clone, &ctx)?
                        } else {
                            core::git::forkit_preview_with(&req_clone, &ctx)?
                        };
                        Ok(serde_json::to_value(out)?)
                    })
                    .await?
                },
            )
            .await?
        }
        Command::GitHygiene {
            path,
            profile,
            apply_gitignore,
        } => {
            let repo_path = std::path::absolute(path)?;
            let profile: WorkerProfile = profile.into();
            if apply_gitignore {
                let req = GitApplyGitignoreRequest {
                    repo_path: repo_path.clone(),
                    profile,
                    dry_run: false,
                };
                call_or_fallback(
                    socket,
                    explicit_socket,
                    GIT_APPLY_GITIGNORE,
                    req.clone(),
                    move || async move {
                        tokio::task::spawn_blocking(move || {
                            Ok(serde_json::to_value(core::git::apply_profile_gitignore(
                                &req.repo_path,
                                req.profile,
                                req.dry_run,
                            )?)?)
                        })
                        .await?
                    },
                )
                .await?
            } else {
                let req = GitHygieneRequest { repo_path, profile };
                call_or_fallback(
                    socket,
                    explicit_socket,
                    GIT_HYGIENE_ANALYZE,
                    req.clone(),
                    move || async move {
                        tokio::task::spawn_blocking(move || {
                            Ok(serde_json::to_value(core::git::analyze_git_hygiene(
                                &req.repo_path,
                                req.profile,
                            )?)?)
                        })
                        .await?
                    },
                )
                .await?
            }
        }
        Command::Offload {
            src,
            to,
            symlink,
            hibernate,
            apply,
        } => {
            let req = OffloadRequest {
                source: std::path::absolute(src)?,
                destination: std::path::absolute(to)?,
                symlink,
                hibernate,
                apply,
            };
            let db = paths.db();
            match call(socket, PROJECTS_OFFLOAD, &req).await {
                Ok(value) => value,
                Err(error) if !explicit_socket && is_daemon_unavailable(&error) => {
                    tokio::task::spawn_blocking(move || {
                        if req.apply {
                            Ok::<_, anyhow::Error>(serde_json::to_value(
                                core::offload::offload_project(
                                    &req.source,
                                    &req.destination,
                                    req.symlink,
                                    req.hibernate,
                                    &db,
                                )?,
                            )?)
                        } else {
                            let item = CollectorItem {
                                id: "cli-offload-preview".into(),
                                action: if req.symlink {
                                    ActionKind::OffloadSymlinkStub
                                } else {
                                    ActionKind::OffloadDirect
                                },
                                source_path: req.source,
                                destination_path: Some(req.destination),
                                label: if req.hibernate {
                                    "Offload and hibernate".into()
                                } else {
                                    "Offload".into()
                                },
                                estimated_bytes: 0,
                                category: None,
                                options: serde_json::json!({"hibernate": req.hibernate}),
                            };
                            Ok(serde_json::to_value(core::txn::build_dry_run_plan(&[item])?)?)
                        }
                    })
                    .await??
                }
                Err(error) => return Err(error),
            }
        }
        Command::Travel { command } => {
            let mirrors = paths.mirrors();
            let db = paths.db();
            let (method, request) = match command {
                TravelCommand::Status => {
                    return Ok(Some(
                        call_or_fallback(
                            socket,
                            explicit_socket,
                            PROJECTS_LIST_PARKED,
                            (),
                            move || async move {
                                tokio::task::spawn_blocking(move || {
                                    if db.try_exists()? {
                                        Ok(serde_json::to_value(
                                            core::offload::list_parked_projects(&db)?,
                                        )?)
                                    } else {
                                        Ok(Value::Array(Vec::new()))
                                    }
                                })
                                .await?
                            },
                        )
                        .await?,
                    ));
                }
                TravelCommand::Sync { project_id, policy } => (
                    PROJECTS_TRAVEL_SYNC,
                    TravelSyncRequest {
                        project_id,
                        policy: policy.map(Into::into),
                    },
                ),
                TravelCommand::Reconcile { project_id, policy } => (
                    PROJECTS_TRAVEL_RECONCILE,
                    TravelSyncRequest {
                        project_id,
                        policy: policy.map(Into::into),
                    },
                ),
            };
            let req_clone = request.clone();
            let is_sync = method == PROJECTS_TRAVEL_SYNC;
            call_or_fallback(
                socket,
                explicit_socket,
                method,
                request,
                move || async move {
                    tokio::task::spawn_blocking(move || {
                        if is_sync {
                            Ok(serde_json::to_value(core::travel::sync_travel_mirror(
                                &req_clone, &mirrors, &db,
                            )?)?)
                        } else {
                            Ok(serde_json::to_value(
                                core::travel::reconcile_travel_mirror(
                                    &req_clone.project_id,
                                    &mirrors,
                                    &db,
                                )?,
                            )?)
                        }
                    })
                    .await?
                },
            )
            .await?
        }
        Command::EjectCheck { volume } => {
            let mount_point = std::path::absolute(volume)?;
            let req = VolumeTargetRequest {
                mount_point: mount_point.clone(),
            };
            let db = paths.db();
            call_or_fallback(
                socket,
                explicit_socket,
                SYSTEM_PREPARE_EJECT,
                req,
                move || async move { Ok(serde_json::to_value(telemetry::check_eject(mount_point, db).await)?) },
            )
            .await?
        }
        Command::Theme { command } => {
            let themes_dir = paths.themes();
            match command {
                ThemeCommand::List => {
                    call_or_fallback(
                        socket,
                        explicit_socket,
                        THEMES_LIST,
                        (),
                        move || async move {
                            tokio::task::spawn_blocking(move || {
                                Ok(serde_json::to_value(core::theme::list_all_themes(
                                    &themes_dir,
                                )?)?)
                            })
                            .await?
                        },
                    )
                    .await?
                }
                ThemeCommand::Import { zip_path } => {
                    let req = ImportThemeZipRequest {
                        zip_path: std::path::absolute(zip_path)?,
                    };
                    call_or_fallback(
                        socket,
                        explicit_socket,
                        THEMES_IMPORT_ZIP,
                        req.clone(),
                        move || async move {
                            tokio::task::spawn_blocking(move || {
                                Ok(serde_json::to_value(core::theme::import_theme_zip(
                                    &req.zip_path,
                                    &themes_dir,
                                )?)?)
                            })
                            .await?
                        },
                    )
                    .await?
                }
            }
        }
        Command::Daemon { command } => match command {
            DaemonCommand::Run => {
                cleantree_daemon::run(paths).await?;
                return Ok(None);
            }
            DaemonCommand::Status => daemon_status(socket).await?,
            DaemonCommand::Install => serde_json::to_value(launchd::install(
                &std::env::current_exe()?,
                &["daemon", "run"],
                &paths,
            )?)?,
            DaemonCommand::Uninstall => serde_json::to_value(launchd::uninstall()?)?,
        },
        Command::Mcp => {
            cleantree_mcp::run_mcp_stdio_with_paths(paths).await?;
            return Ok(None);
        }
    };
    Ok(Some(result))
}

async fn daemon_status(socket: &Path) -> anyhow::Result<Value> {
    let ping = tokio::time::timeout(
        std::time::Duration::from_secs(1),
        call::<PingResponse>(socket, PING, ()),
    )
    .await;
    let launch_agent = tokio::task::spawn_blocking(launchd::status).await?;
    let (service, connection_error) = match ping {
        Ok(Ok(service)) => (Some(service), None),
        Ok(Err(error)) => (None, Some(format!("{error:#}"))),
        Err(_) => (
            None,
            Some("Daemon socket did not respond within one second".into()),
        ),
    };
    let (agent, launch_agent_error) = match launch_agent {
        Ok(status) => (Some(status), None),
        Err(error) => (None, Some(format!("{error:#}"))),
    };
    Ok(serde_json::json!({
        "running": service.is_some(), "service": service, "connection_error": connection_error,
        "launch_agent": agent, "launch_agent_error": launch_agent_error
    }))
}

async fn scan(socket: &Path, request: ScanRequest) -> anyhow::Result<Value> {
    let mut status: ScanStatus = call(socket, SCAN_START, request).await?;
    let request = serde_json::json!({"job_id": status.job_id});
    loop {
        match status.state {
            ScanJobState::Completed => return call(socket, SCAN_RESULT, request).await,
            ScanJobState::Cancelled => anyhow::bail!("Scan {} was cancelled", status.job_id),
            ScanJobState::Failed => anyhow::bail!(
                "Scan {} failed: {}",
                status.job_id,
                status.error.as_deref().unwrap_or("Unknown error")
            ),
            _ => {}
        }
        tokio::time::sleep(std::time::Duration::from_millis(250)).await;
        status = call(socket, SCAN_STATUS, &request).await?;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use clap::CommandFactory;

    #[test]
    fn clap_configuration_and_help_are_valid() {
        Cli::command().debug_assert();
        let help = Cli::try_parse_from(["cleantree", "--help"]).err().unwrap();
        assert_eq!(help.kind(), clap::error::ErrorKind::DisplayHelp);
        assert!(help.to_string().contains("eject-check"));
    }

    #[test]
    fn scan_options_and_global_overrides_parse() -> anyhow::Result<()> {
        let cli = Cli::try_parse_from([
            "cleantree",
            "--data-dir",
            "scratch",
            "scan",
            "a",
            "b",
            "--no-hidden",
            "--max-depth",
            "3",
            "--json",
            "--socket",
            "socket",
        ])?;
        assert!(cli.json);
        assert_eq!(cli.data_dir.unwrap(), Path::new("scratch"));
        assert_eq!(cli.socket.unwrap(), Path::new("socket"));
        assert!(matches!(cli.command, Command::Scan {
            paths, no_hidden: true, max_depth: Some(3),
        } if paths == [Path::new("a"), Path::new("b")]));
        assert!(Cli::try_parse_from(["cleantree", "scan"]).is_err());
        Ok(())
    }

    #[test]
    fn forkit_and_offload_require_explicit_apply() -> anyhow::Result<()> {
        let preview = Cli::try_parse_from([
            "cleantree",
            "forkit",
            "https://github.com/example/project",
            "--to",
            "drive",
            "--name",
            "project",
            "--fork",
            "--symlink",
            "link",
            "--travel",
            "full-pinned",
        ])?;
        assert!(matches!(
            preview.command,
            Command::Forkit {
                apply: false,
                fork: true,
                symlink: Some(_),
                travel: Policy::FullPinned,
                ..
            }
        ));
        let clone =
            Cli::try_parse_from(["cleantree", "forkit", "repo", "--to", "drive", "--apply"])?;
        assert!(matches!(clone.command, Command::Forkit { apply: true, .. }));
        let preview =
            Cli::try_parse_from(["cleantree", "offload", "src", "--to", "dst", "--hibernate"])?;
        assert!(matches!(
            preview.command,
            Command::Offload {
                apply: false,
                hibernate: true,
                ..
            }
        ));
        let offload = Cli::try_parse_from([
            "cleantree",
            "offload",
            "src",
            "--to",
            "dst",
            "--symlink",
            "--apply",
        ])?;
        assert!(matches!(
            offload.command,
            Command::Offload {
                apply: true,
                symlink: true,
                ..
            }
        ));
        Ok(())
    }

    #[test]
    fn remaining_subcommands_parse() {
        for args in [
            &["drives"][..],
            &["worktrees", "--roots", "a", "b", "--github"],
            &["dupes", "a", "--min-size", "8192"],
            &["git-hygiene", ".", "--profile", "knowledge"],
            &["git-hygiene", ".", "--profile", "media", "--apply-gitignore"],
            &["travel", "status"],
            &["travel", "sync", "p1", "--policy", "git-mirror"],
            &["travel", "reconcile", "p1", "--policy", "off"],
            &["eject-check", "/volume"],
            &["theme", "list"],
            &["theme", "import", "pack.zip"],
            &["daemon", "run"],
            &["daemon", "status"],
            &["daemon", "install"],
            &["daemon", "uninstall"],
            &["mcp"],
        ] {
            assert!(
                Cli::try_parse_from(std::iter::once("cleantree").chain(args.iter().copied()))
                    .is_ok(),
                "{args:?}"
            );
        }
    }
}
