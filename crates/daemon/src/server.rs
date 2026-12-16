use crate::{Paths, core, rpc, state::StateDb, telemetry, watcher::RootWatcher};
use anyhow::{Context, ensure};
use chrono::Utc;
use cleantree_protocol::{error_codes::*, methods::*, *};
use serde::{Deserialize, Serialize, de::DeserializeOwned};
use serde_json::Value;
use std::{
    collections::HashMap,
    fs::{self, File, OpenOptions, Permissions},
    io::ErrorKind,
    os::{
        fd::AsRawFd,
        unix::fs::{DirBuilderExt, FileTypeExt, MetadataExt, OpenOptionsExt, PermissionsExt},
    },
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncBufReadExt, BufReader},
    net::{UnixListener, UnixStream},
    sync::watch,
    task::JoinSet,
};

// Local CLI extensions alongside the shared protocol methods.
pub const PROJECTS_OFFLOAD: &str = "projects.offload";
pub const SYSTEM_CHECK_EJECT: &str = "system.check_eject";

#[derive(Debug, Serialize, Deserialize)]
pub struct OffloadRequest {
    pub source: PathBuf,
    pub destination: PathBuf,
    pub symlink: bool,
    pub hibernate: bool,
    pub apply: bool,
}

pub struct Daemon {
    listener: UnixListener,
    endpoint: SocketFile,
    state: Arc<DaemonState>,
}

struct SocketFile {
    path: PathBuf,
    identity: (u64, u64),
    _lock: File,
}

impl Drop for SocketFile {
    fn drop(&mut self) {
        if fs::symlink_metadata(&self.path).is_ok_and(|meta| {
            meta.file_type().is_socket() && (meta.dev(), meta.ino()) == self.identity
        }) {
            let _ = fs::remove_file(&self.path);
        }
    }
}

struct StoredPlan {
    items_json: Value,
    created_at: Instant,
}

struct DaemonState {
    paths: Paths,
    started: Instant,
    db: Arc<StateDb>,
    jobs: Mutex<HashMap<String, Job>>,
    watcher: Mutex<Option<RootWatcher>>,
    // Per-mount eject tombstones & live op paths prevent races without blocking unrelated RPCs.
    ejecting_mounts: Mutex<HashMap<PathBuf, Instant>>,
    active_ops: Mutex<HashMap<String, Vec<PathBuf>>>,
    pending_plans: Mutex<HashMap<String, StoredPlan>>,
}

struct Job {
    status: ScanStatus,
    normalized_roots: Vec<PathBuf>,
    cancel: Arc<AtomicBool>,
    finished: watch::Receiver<bool>,
}

impl Job {
    fn active(&self) -> bool {
        matches!(
            self.status.state,
            ScanJobState::Queued | ScanJobState::Running
        )
    }
}

impl Daemon {
    pub async fn bind(paths: Paths) -> anyhow::Result<Self> {
        let (listener, endpoint) = bind_socket(&paths.socket).await?;
        for dir in [&paths.data_dir, &paths.themes(), &paths.mirrors()] {
            private_dir(dir)?;
        }
        let db = Arc::new(StateDb::open(&paths.db())?);
        let configured = db.active_roots()?;
        let mut watcher = match RootWatcher::start(db.clone(), &paths.data_dir) {
            Ok(watcher) => Some(watcher),
            Err(error) => {
                tracing::warn!(%error, "File watching is unavailable");
                None
            }
        };
        if let Some(watcher) = &mut watcher {
            for root in configured.into_iter().filter(|root| root.is_dir()) {
                if let Err(error) = watcher.watch(&telemetry::normalized_path(&root)) {
                    tracing::warn!(path = %root.display(), %error, "Could not restore watch");
                }
            }
        }
        Ok(Self {
            listener,
            endpoint,
            state: Arc::new(DaemonState {
                paths,
                started: Instant::now(),
                db,
                jobs: Mutex::new(HashMap::new()),
                watcher: Mutex::new(watcher),
                ejecting_mounts: Mutex::new(HashMap::new()),
                active_ops: Mutex::new(HashMap::new()),
                pending_plans: Mutex::new(HashMap::new()),
            }),
        })
    }

    pub fn socket_path(&self) -> &Path {
        &self.endpoint.path
    }

    pub async fn serve(&self) -> anyhow::Result<()> {
        let mut clients = JoinSet::new();
        loop {
            tokio::select! {
                accepted = self.listener.accept() => {
                    let (stream, _) = match accepted {
                        Ok(pair) => pair,
                        Err(error) => {
                            tracing::warn!(%error, "Socket accept failed; retrying briefly");
                            tokio::time::sleep(Duration::from_millis(50)).await;
                            continue;
                        }
                    };
                    // Also validate peer UID to cover the short bind-to-chmod interval.
                    if stream.peer_cred().is_ok_and(|cred| cred.uid() == current_uid()) {
                        let state = self.state.clone();
                        clients.spawn(async move {
                            if let Err(error) = serve_client(stream, state).await {
                                tracing::debug!(%error, "Daemon client disconnected");
                            }
                        });
                    }
                }
                Some(result) = clients.join_next() => {
                    if let Err(error) = result {
                        tracing::warn!(%error, "Daemon client task failed");
                    }
                }
            }
        }
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        for job in self.state.jobs.lock().unwrap().values() {
            job.cancel.store(true, Ordering::Relaxed);
        }
    }
}

fn private_dir(path: &Path) -> std::io::Result<()> {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path)
}

fn current_uid() -> u32 {
    // SAFETY: geteuid takes no arguments and returns the process's effective UID.
    unsafe { libc::geteuid() }
}

async fn bind_socket(path: &Path) -> anyhow::Result<(UnixListener, SocketFile)> {
    let parent = path
        .parent()
        .context("Socket path requires a parent directory")?;
    private_dir(parent)?;
    let mut lock_path = path.as_os_str().to_os_string();
    lock_path.push(".lock");
    let lock = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(lock_path)?;
    ensure!(
        lock.metadata()?.is_file() && lock.metadata()?.uid() == current_uid(),
        "Invalid daemon socket lock file"
    );
    // SAFETY: lock owns a valid descriptor throughout this call and the daemon lifetime.
    if unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == -1 {
        return Err(std::io::Error::last_os_error()).context("Daemon socket is already locked");
    }

    match fs::symlink_metadata(path) {
        Ok(meta) => {
            ensure!(
                meta.file_type().is_socket() && meta.uid() == current_uid(),
                "Refusing to replace existing path {}",
                path.display()
            );
            match tokio::time::timeout(Duration::from_secs(1), UnixStream::connect(path)).await {
                Ok(Err(error)) if error.kind() == ErrorKind::ConnectionRefused => {
                    let current = fs::symlink_metadata(path)?;
                    ensure!(
                        (current.dev(), current.ino()) == (meta.dev(), meta.ino()),
                        "Daemon socket changed during startup"
                    );
                    fs::remove_file(path)?;
                }
                Ok(Err(error)) => {
                    return Err(error).context("Could not verify stale daemon socket");
                }
                _ => anyhow::bail!("Daemon socket {} may already be listening", path.display()),
            }
        }
        Err(error) if error.kind() == ErrorKind::NotFound => {}
        Err(error) => return Err(error.into()),
    }

    let listener =
        UnixListener::bind(path).with_context(|| format!("Binding {}", path.display()))?;
    let permissions = fs::set_permissions(path, Permissions::from_mode(0o600));
    let meta = fs::symlink_metadata(path)?;
    let endpoint = SocketFile {
        path: path.to_path_buf(),
        identity: (meta.dev(), meta.ino()),
        _lock: lock,
    };
    permissions?;
    Ok((listener, endpoint))
}

async fn serve_client(stream: UnixStream, state: Arc<DaemonState>) -> anyhow::Result<()> {
    let (reader, mut writer) = stream.into_split();
    let mut reader = BufReader::new(reader);
    let mut line = Vec::new();
    while rpc::read_request(&mut reader, &mut line).await? != 0 {
        match rpc::parse_line(&line) {
            Ok(Value::Array(batch)) if !batch.is_empty() => {
                let mut responses = Vec::new();
                for message in batch {
                    if let Some(response) = handle_request(&state, message).await {
                        responses.push(response);
                    }
                }
                if !responses.is_empty() {
                    rpc::write_line(&mut writer, &responses).await?;
                }
            }
            Ok(message) => {
                if let Some(response) = handle_request(&state, message).await {
                    rpc::write_line(&mut writer, &response).await?;
                }
            }
            Err(error) => rpc::write_line(&mut writer, &error.response()).await?,
        }
    }
    Ok(())
}

/// Send a typed RPC request and decode the corresponding response.
pub async fn call<T: DeserializeOwned>(
    socket: &Path,
    method: &str,
    params: impl Serialize,
) -> anyhow::Result<T> {
    let stream = UnixStream::connect(socket)
        .await
        .with_context(|| format!("Connecting to cleantreed at {}", socket.display()))?;
    ensure!(
        stream.peer_cred()?.uid() == current_uid(),
        "Daemon peer UID differs from the current user"
    );
    let (reader, mut writer) = stream.into_split();
    let request = JsonRpcRequest::new(1_i64, method, serde_json::to_value(params)?);
    rpc::write_line(&mut writer, &request).await?;
    let mut lines = BufReader::new(reader).lines();
    while let Some(line) = lines.next_line().await? {
        let message: Value = serde_json::from_str(&line)?;
        if message.get("id").is_none() {
            continue;
        }
        let response: JsonRpcResponse = serde_json::from_value(message)?;
        ensure!(
            response.jsonrpc == "2.0" && response.id == request.id,
            "Unexpected daemon response"
        );
        if let Some(error) = response.error {
            anyhow::bail!("{} ({}): {}", method, error.code, error.message);
        }
        return Ok(serde_json::from_value(
            response.result.context("Missing daemon result")?,
        )?);
    }
    anyhow::bail!("Daemon disconnected before responding to {method}")
}

struct Failure {
    code: i64,
    message: String,
}

impl Failure {
    fn new(code: i64, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
        }
    }
}

impl<E: Into<anyhow::Error>> From<E> for Failure {
    fn from(error: E) -> Self {
        let error = error.into();
        let code = match error.downcast_ref::<core::CoreError>() {
            Some(core::CoreError::SafetyBlocked(_)) => SAFETY_BLOCKED,
            Some(core::CoreError::InvalidInput(_)) => INVALID_PARAMS,
            Some(core::CoreError::NotFound(_)) => NOT_FOUND,
            _ => INTERNAL_ERROR,
        };
        Self::new(code, format!("{error:#}"))
    }
}

fn decode<T: DeserializeOwned>(value: Value) -> Result<T, Failure> {
    serde_json::from_value(value).map_err(|error| Failure::new(INVALID_PARAMS, error.to_string()))
}

fn encode(value: impl Serialize) -> Result<Value, Failure> {
    Ok(serde_json::to_value(value)?)
}

#[derive(Deserialize)]
struct JobRequest {
    job_id: String,
}

async fn handle_request(state: &Arc<DaemonState>, message: Value) -> Option<JsonRpcResponse> {
    let request = match rpc::parse_request(message) {
        Ok(request) => request,
        Err(error) => return Some(error.response()),
    };
    let result = dispatch(state, &request.method, request.params).await;
    request.id.map(|id| match result {
        Ok(value) => JsonRpcResponse::ok(id, value),
        Err(error) => JsonRpcResponse::err(id, error.code, error.message, None),
    })
}

struct ActiveOpGuard {
    state: Arc<DaemonState>,
    id: String,
}

impl Drop for ActiveOpGuard {
    fn drop(&mut self) {
        self.state.active_ops.lock().unwrap().remove(&self.id);
    }
}

fn active_ops_touch(state: &DaemonState, mount: &Path) -> bool {
    state
        .active_ops
        .lock()
        .unwrap()
        .values()
        .flatten()
        .any(|p| telemetry::paths_overlap(p, mount))
}

fn check_not_ejecting(state: &DaemonState, paths: &[PathBuf]) -> Result<(), Failure> {
    if paths.is_empty() {
        return Ok(());
    }
    let mut tombstones = state.ejecting_mounts.lock().unwrap();
    tombstones.retain(|_, ts| ts.elapsed() < Duration::from_secs(30));
    for path in paths {
        let norm = telemetry::normalized_path(path);
        if tombstones
            .keys()
            .any(|mount| telemetry::paths_overlap(&norm, mount))
        {
            return Err(Failure::new(
                SAFETY_BLOCKED,
                format!("Volume {} is currently preparing to eject", path.display()),
            ));
        }
    }
    Ok(())
}

fn extract_touched_paths(method: &str, params: &Value) -> Vec<PathBuf> {
    let mut out = Vec::new();
    match method {
        SCAN_START | DUPES_ANALYZE | GIT_DISCOVER | GIT_REFRESH_GITHUB => {
            if let Some(roots) = params.get("roots").and_then(|v| v.as_array()) {
                for r in roots {
                    if let Some(s) = r.as_str() {
                        out.push(PathBuf::from(s));
                    }
                }
            }
        }
        GIT_FORKIT_CLONE => {
            if let Some(p) = params.get("target_parent_dir").and_then(|v| v.as_str()) {
                out.push(PathBuf::from(p));
            }
        }
        TXN_EXECUTE => {
            if let Some(items) = params.get("items").and_then(|v| v.as_array()) {
                for item in items {
                    if let Some(s) = item.get("source_path").and_then(|v| v.as_str()) {
                        out.push(PathBuf::from(s));
                    }
                    if let Some(d) = item.get("destination_path").and_then(|v| v.as_str()) {
                        out.push(PathBuf::from(d));
                    }
                }
            }
        }
        PROJECTS_OFFLOAD => {
            if let Some(s) = params.get("source").and_then(|v| v.as_str()) {
                out.push(PathBuf::from(s));
            }
            if let Some(d) = params.get("destination").and_then(|v| v.as_str()) {
                out.push(PathBuf::from(d));
            }
        }
        PROJECTS_REHYDRATE => {
            if let Some(p) = params.get("project_path").and_then(|v| v.as_str()) {
                out.push(PathBuf::from(p));
            }
        }
        VOLUMES_SET_ROLE => {
            if let Some(p) = params.get("mount_point").and_then(|v| v.as_str()) {
                out.push(PathBuf::from(p));
            }
        }
        PROJECTS_TRAVEL_SYNC | PROJECTS_TRAVEL_RECONCILE => {
            if let Some(id) = params.get("project_id").and_then(|v| v.as_str()) {
                out.push(PathBuf::from(format!("/.cleantree-project-id/{id}")));
            }
        }
        _ => {}
    }
    out
}

async fn dispatch(state: &Arc<DaemonState>, method: &str, params: Value) -> Result<Value, Failure> {
    if method == SYSTEM_PREPARE_EJECT {
        let request: VolumeTargetRequest = decode(params)?;
        return encode(prepare_eject(state, request.mount_point).await);
    }

    let mut touched = extract_touched_paths(method, &params);
    if matches!(method, GIT_DISCOVER | GIT_REFRESH_GITHUB) {
        touched = core::git::discovery_roots(&touched).into_keys().collect();
    }
    if matches!(method, PROJECTS_TRAVEL_SYNC | PROJECTS_TRAVEL_RECONCILE)
        && let Some(id) = params.get("project_id").and_then(|v| v.as_str())
        && let Ok(p) = core::offload::load_parked_project(&state.paths.db(), id)
    {
        touched.push(p.external_path);
    }
    check_not_ejecting(state, &touched)?;

    let op_guard = if !touched.is_empty() && method != SCAN_START {
        let op_id = uuid::Uuid::new_v4().to_string();
        let norm_paths: Vec<PathBuf> = touched
            .iter()
            .map(|p| telemetry::normalized_path(p))
            .collect();
        state.active_ops.lock().unwrap().insert(op_id.clone(), norm_paths);
        Some(ActiveOpGuard {
            state: state.clone(),
            id: op_id,
        })
    } else {
        None
    };

    let result = match method {
        SCAN_START => start_scan(state, decode(params)?),
        SYSTEM_LOCKS => {
            let request: VolumeTargetRequest = decode(params)?;
            encode(
                telemetry::find_open_locks(&telemetry::normalized_path(&request.mount_point)).await,
            )
        }
        SYSTEM_CHECK_EJECT => {
            let request: VolumeTargetRequest = decode(params)?;
            let mount = telemetry::normalized_path(&request.mount_point);
            let jobs = state
                .jobs
                .lock()
                .unwrap()
                .values()
                .any(|job| job_touches(job, &mount));
            let watches = state
                .watcher
                .lock()
                .unwrap()
                .as_ref()
                .is_some_and(|watcher| watcher.touches(&mount));
            let active_op = active_ops_touch(state, &mount);
            let released =
                !jobs && !watches && !active_op && !holds_daemon_paths(state, &mount);
            encode(
                telemetry::inspect_eject(
                    request.mount_point,
                    state.paths.db(),
                    released,
                    0,
                    Vec::new(),
                )
                .await,
            )
        }
        _ => {
            let state = state.clone();
            let method = method.to_owned();
            tokio::task::spawn_blocking(move || dispatch_sync(&state, &method, params)).await?
        }
    };
    drop(op_guard);
    result
}

fn dispatch_sync(state: &DaemonState, method: &str, params: Value) -> Result<Value, Failure> {
    let paths = &state.paths;
    let db = &state.db;
    match method {
        PING => encode(PingResponse {
            service: "cleantreed".into(),
            version: env!("CARGO_PKG_VERSION").into(),
            pid: std::process::id(),
            socket_path: paths.socket.to_string_lossy().into_owned(),
            uptime_secs: state.started.elapsed().as_secs(),
        }),
        VOLUMES_LIST => encode(db.volumes()?),
        VOLUMES_SET_ROLE => {
            let req: SetVolumeRoleRequest = decode(params)?;
            let root = telemetry::normalized_path(&req.mount_point);
            let mut watcher = state.watcher.lock().unwrap();
            db.set_volume_role(&root, req.role)?;
            if let Some(watcher) = watcher.as_mut() {
                let result = if req.role == VolumeRole::ActiveProjects && root.is_dir() {
                    watcher.watch(&root)
                } else {
                    watcher.unwatch(&root)
                };
                if let Err(error) = result {
                    tracing::warn!(path = %root.display(), %error, "Could not update volume watch");
                }
            }
            encode(SetVolumeRoleRequest {
                mount_point: root,
                role: req.role,
            })
        }
        VOLUMES_FORMAT_SWAP_PLAN => encode(core::drive_planner::build_format_swap_plan(
            &decode(params)?,
            &db.volumes()?,
        )?),
        SCAN_STATUS => {
            let req: JobRequest = decode(params)?;
            let jobs = state.jobs.lock().unwrap();
            let job = jobs
                .get(&req.job_id)
                .ok_or_else(|| Failure::new(NOT_FOUND, "Unknown scan job"))?;
            encode(&job.status)
        }
        SCAN_RESULT => {
            let req: JobRequest = decode(params)?;
            if let Some(result) = db.scan_result(&req.job_id)? {
                return encode(result);
            }
            let jobs = state.jobs.lock().unwrap();
            let reason = jobs
                .get(&req.job_id)
                .map(|job| {
                    job.status
                        .error
                        .as_deref()
                        .unwrap_or("Scan result is not available")
                })
                .unwrap_or("Unknown scan job");
            Err(Failure::new(NOT_FOUND, reason))
        }
        SCAN_LATEST => {
            #[derive(Deserialize, Default)]
            struct Lookup {
                roots: Option<Vec<PathBuf>>,
            }
            let lookup = decode::<Option<Lookup>>(params)?.unwrap_or_default();
            encode(db.latest_scan(lookup.roots.as_deref())?)
        }
        GIT_LATEST => encode(db.load_report::<GitDiscoverReport>("git")?),
        DUPES_LATEST => encode(db.load_report::<DuplicateReport>("dupes")?),
        CACHE_STATUS => {
            let mut status = CacheStatus {
                has_cached_git: db.has_report("git")?,
                has_cached_dupes: db.has_report("dupes")?,
                hash_cache_entries: db.hash_cache_count()?,
                ..CacheStatus::default()
            };
            if let Some(header) = db.latest_header(None)? {
                status.last_scan_id = Some(header.id);
                status.last_scan_at = Some(header.at);
                status.cached_roots = header.roots;
            }
            if let Some(watcher) = state.watcher.lock().unwrap().as_ref() {
                status.watched_roots = watcher.watched_roots();
                status.dirty_paths = watcher.dirty_paths();
            }
            encode(status)
        }
        DUPES_ANALYZE => {
            let req: DupesAnalyzeRequest = decode(params)?;
            let report = core::dedup::analyze_duplicates_with_cache(&req, &[], Some(&**db))?;
            if let Err(error) = db.store_report("dupes", &report) {
                tracing::warn!(%error, "Could not persist duplicate report");
            }
            encode(report)
        }
        GIT_DISCOVER | GIT_REFRESH_GITHUB => {
            let mut req: GitDiscoverRequest = if params.is_null() {
                GitDiscoverRequest::default()
            } else {
                decode(params)?
            };
            req.include_github |= method == GIT_REFRESH_GITHUB;
            let report = core::git::discover_git_repos(&req)?;
            if let Err(error) = db.store_report("git", &report) {
                tracing::warn!(%error, "Could not persist Git report");
            }
            encode(report)
        }
        GIT_FORKIT_PREVIEW | GIT_FORKIT_CLONE => {
            let mut req: ForkItRequest = decode(params)?;
            let ctx = core::git::ForkItContext {
                mirror_base_dir: paths.mirrors(),
                db_path: paths.db(),
            };
            if method == GIT_FORKIT_PREVIEW || req.dry_run {
                req.dry_run = true;
                encode(core::git::forkit_preview_with(&req, &ctx)?)
            } else {
                encode(core::git::forkit_execute_with(&req, &ctx)?)
            }
        }
        GIT_HYGIENE_ANALYZE => {
            let req: GitHygieneRequest = decode(params)?;
            encode(core::git::analyze_git_hygiene(&req.repo_path, req.profile)?)
        }
        GIT_APPLY_GITIGNORE => {
            let req: GitApplyGitignoreRequest = decode(params)?;
            encode(core::git::apply_profile_gitignore(
                &req.repo_path,
                req.profile,
                req.dry_run,
            )?)
        }
        PROFILE_GET => encode(ProfilePayload {
            profile: db.worker_profile()?,
        }),
        PROFILE_SET => {
            let req: ProfilePayload = decode(params)?;
            db.set_worker_profile(req.profile)?;
            encode(req)
        }
        TXN_DRY_RUN => {
            let req: DryRunRequest = decode(params)?;
            let plan = core::txn::build_dry_run_plan(&req.items)?;
            let items_json = serde_json::to_value(&req.items)?;
            let mut pending = state.pending_plans.lock().unwrap();
            pending.retain(|_, v| v.created_at.elapsed() < Duration::from_secs(3600));
            if pending.len() >= 32
                && let Some(oldest_id) = pending
                    .iter()
                    .max_by_key(|(_, v)| v.created_at.elapsed())
                    .map(|(k, _)| k.clone())
            {
                pending.remove(&oldest_id);
            }
            pending.insert(
                plan.plan_id.clone(),
                StoredPlan {
                    items_json,
                    created_at: Instant::now(),
                },
            );
            encode(plan)
        }
        TXN_EXECUTE => {
            let req: ExecutePlanRequest = decode(params)?;
            let req_items_json = serde_json::to_value(&req.items)?;
            let stored = state
                .pending_plans
                .lock()
                .unwrap()
                .remove(&req.plan_id)
                .ok_or_else(|| {
                    Failure::new(
                        INVALID_PARAMS,
                        "Unknown, expired, or already-executed plan_id; run dry-run again",
                    )
                })?;
            if stored.created_at.elapsed() >= Duration::from_secs(3600) {
                return Err(Failure::new(
                    INVALID_PARAMS,
                    "Dry-run plan expired; run dry-run again",
                ));
            }
            if stored.items_json != req_items_json {
                return Err(Failure::new(
                    INVALID_PARAMS,
                    "Collector items changed after dry-run preview; run dry-run again",
                ));
            }
            encode(core::txn::execute_dry_run_plan(&req, &paths.db())?)
        }
        TXN_HISTORY => encode(core::txn::list_transactions(&paths.db())?),
        TXN_UNDO => {
            let req: UndoRequest = decode(params)?;
            encode(core::txn::undo_transaction(
                &req.transaction_id,
                &paths.db(),
            )?)
        }
        PROJECTS_LIST_PARKED => encode(core::offload::list_parked_projects_read_only(&paths.db())?),
        PROJECTS_TRAVEL_SYNC => encode(core::travel::sync_travel_mirror(
            &decode(params)?,
            &paths.mirrors(),
            &paths.db(),
        )?),
        PROJECTS_TRAVEL_RECONCILE => {
            let req: TravelSyncRequest = decode(params)?;
            let reconciled = core::travel::reconcile_travel_mirror(
                &req.project_id,
                &paths.mirrors(),
                &paths.db(),
            )?;
            if req
                .policy
                .is_some_and(|policy| policy != reconciled.travel_policy)
            {
                if reconciled.travel_sync_state != TravelSyncState::Synced {
                    return Err(Failure::new(
                        SAFETY_BLOCKED,
                        "Reconciliation must finish before changing the mirror policy",
                    ));
                }
                encode(core::travel::sync_travel_mirror(
                    &req,
                    &paths.mirrors(),
                    &paths.db(),
                )?)
            } else {
                encode(reconciled)
            }
        }
        PROJECTS_REHYDRATE => encode(core::offload::rehydrate_project(&decode(params)?)?),
        PROJECTS_OFFLOAD => {
            let req: OffloadRequest = decode(params)?;
            if req.apply {
                encode(core::offload::offload_project(
                    &req.source,
                    &req.destination,
                    req.symlink,
                    req.hibernate,
                    &paths.db(),
                )?)
            } else {
                let item = CollectorItem {
                    id: uuid::Uuid::new_v4().to_string(),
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
                encode(core::txn::build_dry_run_plan(&[item])?)
            }
        }
        SYSTEM_MEMORY => encode(telemetry::read_memory_pressure()?),
        THEMES_LIST => encode(core::theme::list_all_themes(&paths.themes())?),
        THEMES_IMPORT_ZIP => {
            let req: ImportThemeZipRequest = decode(params)?;
            encode(core::theme::import_theme_zip(
                &req.zip_path,
                &paths.themes(),
            )?)
        }
        DAEMON_JOBS => {
            let jobs = state.jobs.lock().unwrap();
            let mut active: Vec<_> = jobs
                .values()
                .filter(|job| job.active())
                .map(|job| ActiveJobInfo {
                    job_id: job.status.job_id.clone(),
                    kind: "scan".into(),
                    description: format!("Scanning {} root(s)", job.status.roots.len()),
                    progress: None,
                    cancellable: true,
                    started_at: job.status.started_at.clone(),
                })
                .collect();
            active.sort_by(|a, b| {
                a.started_at
                    .cmp(&b.started_at)
                    .then(a.job_id.cmp(&b.job_id))
            });
            encode(active)
        }
        DAEMON_ALERTS => encode(db.alerts()?),
        _ => Err(Failure::new(
            METHOD_NOT_FOUND,
            format!("Unknown method: {method}"),
        )),
    }
}

fn start_scan(state: &Arc<DaemonState>, req: ScanRequest) -> Result<Value, Failure> {
    if req.roots.is_empty() {
        return Err(Failure::new(
            INVALID_PARAMS,
            "Specify at least one scan root",
        ));
    }
    let job_id = uuid::Uuid::new_v4().to_string();
    let status = ScanStatus {
        job_id: job_id.clone(),
        state: ScanJobState::Queued,
        roots: req.roots.clone(),
        files_scanned: 0,
        dirs_scanned: 0,
        bytes_scanned: 0,
        current_path: None,
        started_at: Utc::now().to_rfc3339(),
        finished_at: None,
        error: None,
    };
    let cancel = Arc::new(AtomicBool::new(false));
    let (finished, receiver) = watch::channel(false);
    {
        let mut jobs = state.jobs.lock().unwrap();
        while jobs.len() >= 64 {
            let oldest_finished = jobs
                .iter()
                .filter(|(_, job)| !job.active())
                .min_by(|a, b| a.1.status.started_at.cmp(&b.1.status.started_at))
                .map(|(k, _)| k.clone());
            if let Some(old_id) = oldest_finished {
                jobs.remove(&old_id);
            } else {
                break;
            }
        }
        jobs.insert(
            job_id.clone(),
            Job {
                status: status.clone(),
                normalized_roots: req
                    .roots
                    .iter()
                    .map(|path| telemetry::normalized_path(path))
                    .collect(),
                cancel: cancel.clone(),
                finished: receiver,
            },
        );
    }
    let state = state.clone();
    tokio::spawn(async move {
        let worker_state = state.clone();
        let worker_id = job_id.clone();
        let worker_cancel = cancel.clone();
        let result =
            tokio::task::spawn_blocking(move || {
                worker_state
                    .jobs
                    .lock()
                    .unwrap()
                    .get_mut(&worker_id)
                    .unwrap()
                    .status
                    .state = ScanJobState::Running;
                let progress = |event: ScanProgress| {
                    let mut jobs = worker_state.jobs.lock().unwrap();
                    let status = &mut jobs.get_mut(&worker_id).unwrap().status;
                    status.files_scanned = event.files_scanned;
                    status.dirs_scanned = event.dirs_scanned;
                    status.bytes_scanned = event.bytes_scanned;
                    status.current_path = event.current_path;
                };
                if req.roots.iter().any(|r| core::has_symlink_component(r)) {
                    anyhow::bail!("Refusing to watch or scan a symlink");
                }
                let previous = if req.incremental {
                    match worker_state.db.latest_scan(Some(&req.roots)) {
                        Ok(cached) => cached,
                        Err(error) => {
                            tracing::warn!(%error, "Scan cache unavailable, running a full scan");
                            None
                        }
                    }
                } else {
                    None
                };
                if worker_cancel.load(Ordering::Relaxed) {
                    anyhow::bail!("Scan cancelled");
                }
                let dirty = worker_state
                    .watcher
                    .lock()
                    .unwrap()
                    .as_mut()
                    .map(|w| {
                        w.begin_scan(
                            &req.roots,
                            previous.as_ref().map(|s| s.scan_id.as_str()),
                            &worker_id,
                        )
                    })
                    .unwrap_or_else(|| req.roots.clone());
                let mut summary = if let Some(previous) = previous {
                    core::scanner::patch_scan_summary(
                        &previous,
                        &req,
                        &dirty,
                        &worker_cancel,
                        Some(&progress),
                    )?
                } else {
                    core::scanner::scan_paths_cancellable(&req, &worker_cancel, Some(&progress))?
                };
                if !worker_cancel.load(Ordering::Relaxed) {
                    summary.scan_id = worker_id.clone();
                    worker_state.db.store_scan(&worker_id, &summary)?;
                    if let Some(watcher) = worker_state.watcher.lock().unwrap().as_mut()
                        && !worker_cancel.load(Ordering::Relaxed)
                    {
                        watcher.watch_scan_roots(&req.roots);
                    }
                }
                Ok::<_, anyhow::Error>(summary)
            })
            .await;
        let mut jobs = state.jobs.lock().unwrap();
        let job = jobs.get_mut(&job_id).unwrap();
        let status = &mut job.status;
        status.finished_at = Some(Utc::now().to_rfc3339());
        status.current_path = None;
        if cancel.load(Ordering::Relaxed) {
            status.state = ScanJobState::Cancelled;
        } else {
            let result = result.map_err(anyhow::Error::from).and_then(|r| r);
            match result {
                Ok(summary) => {
                    status.state = ScanJobState::Completed;
                    status.files_scanned = summary.total_files;
                    status.dirs_scanned = summary.total_dirs;
                    status.bytes_scanned = summary.total_logical_bytes;
                }
                Err(error) => {
                    status.state = ScanJobState::Failed;
                    status.error = Some(error.to_string());
                }
            }
        }
        finished.send_replace(true);
    });
    encode(status)
}

fn job_touches(job: &Job, mount: &Path) -> bool {
    job.active()
        && job
            .normalized_roots
            .iter()
            .any(|root| telemetry::paths_overlap(root, mount))
}

fn holds_daemon_paths(state: &DaemonState, mount: &Path) -> bool {
    [&state.paths.data_dir, &state.paths.socket]
        .iter()
        .any(|path| telemetry::normalized_path(path).starts_with(mount))
}

struct EjectTombstoneGuard<'a> {
    state: &'a DaemonState,
    mount: PathBuf,
}

impl Drop for EjectTombstoneGuard<'_> {
    fn drop(&mut self) {
        self.state.ejecting_mounts.lock().unwrap().remove(&self.mount);
    }
}

async fn prepare_eject(state: &DaemonState, mount_point: PathBuf) -> EjectReadiness {
    let mount = telemetry::normalized_path(&mount_point);
    state
        .ejecting_mounts
        .lock()
        .unwrap()
        .insert(mount.clone(), Instant::now());
    let _tombstone = EjectTombstoneGuard {
        state,
        mount: mount.clone(),
    };
    let mut stopping: Vec<_> = state
        .jobs
        .lock()
        .unwrap()
        .values()
        .filter(|job| job_touches(job, &mount))
        .map(|job| {
            job.cancel.store(true, Ordering::Relaxed);
            job.finished.clone()
        })
        .collect();

    let released_jobs = tokio::time::timeout(Duration::from_secs(3), async {
        let mut cancelled = 0;
        for job in &mut stopping {
            if job.wait_for(|finished| *finished).await.is_ok() {
                cancelled += 1;
            }
        }
        cancelled
    })
    .await;
    let mut issues = state
        .watcher
        .lock()
        .unwrap()
        .as_mut()
        .map(|watcher| watcher.release_mount(&mount))
        .unwrap_or_default();
    let cancelled = released_jobs.unwrap_or_else(|_| {
        issues.push("Some scans are still stopping.".into());
        stopping.iter().filter(|job| *job.borrow()).count() as u32
    });
    if active_ops_touch(state, &mount) {
        issues.push("Another CleanTree operation is active on this volume; try again shortly.".into());
    }
    if holds_daemon_paths(state, &mount) {
        issues.push("The daemon stores its state or socket on this volume.".into());
    }
    let db = state.db.clone();
    let db_on_target_mount = telemetry::paths_overlap(&telemetry::normalized_path(&state.paths.db()), &mount);
    match tokio::task::spawn_blocking(move || db.checkpoint()).await {
        Ok(Ok(())) => {}
        Ok(Err(error)) if db_on_target_mount => {
            issues.push(format!("Could not flush daemon state: {error}."));
        }
        Err(error) if db_on_target_mount => {
            issues.push(format!("Could not flush daemon state: {error}."));
        }
        Ok(Err(error)) => tracing::debug!(%error, "WAL checkpoint skipped/non-fatal on unrelated eject"),
        Err(error) => tracing::debug!(%error, "WAL checkpoint join error on unrelated eject"),
    }
    telemetry::inspect_eject(
        mount_point,
        state.paths.db(),
        issues.is_empty(),
        cancelled,
        issues,
    )
    .await
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn eject_cancels_and_awaits_only_scans_touching_the_target() -> anyhow::Result<()> {
        let temp = tempfile::tempdir()?;
        let volume = temp.path().join("volume");
        let unrelated = temp.path().join("unrelated");
        fs::create_dir(&volume)?;
        fs::create_dir(&unrelated)?;
        let paths = Paths {
            data_dir: temp.path().join("state"),
            socket: temp.path().join("ct.sock"),
        };
        let daemon = Daemon::bind(paths).await?;
        let insert = |id: &str, root: &Path| {
            let (finished, receiver) = watch::channel(false);
            let cancel = Arc::new(AtomicBool::new(false));
            let root = telemetry::normalized_path(root);
            daemon.state.jobs.lock().unwrap().insert(
                id.into(),
                Job {
                    status: ScanStatus {
                        job_id: id.into(),
                        state: ScanJobState::Running,
                        roots: vec![root.clone()],
                        files_scanned: 0,
                        dirs_scanned: 0,
                        bytes_scanned: 0,
                        current_path: None,
                        started_at: Utc::now().to_rfc3339(),
                        finished_at: None,
                        error: None,
                    },
                    normalized_roots: vec![root],
                    cancel: cancel.clone(),
                    finished: receiver,
                },
            );
            (cancel, finished)
        };
        let (affected, finished) = insert("affected", &volume);
        let (unaffected, _unrelated_job) = insert("unrelated", &unrelated);
        let state = daemon.state.clone();
        let worker = tokio::spawn(async move {
            while !affected.load(Ordering::Relaxed) {
                tokio::time::sleep(Duration::from_millis(10)).await;
            }
            {
                let mut jobs = state.jobs.lock().unwrap();
                jobs.get_mut("affected").unwrap().status.state = ScanJobState::Cancelled;
            }
            finished.send_replace(true);
        });
        let report = prepare_eject(&daemon.state, volume).await;
        assert!(report.daemon_released, "{}", report.summary);
        assert_eq!(report.active_jobs_cancelled, 1);
        assert!(!unaffected.load(Ordering::Relaxed));
        tokio::time::timeout(Duration::from_secs(1), worker).await??;
        Ok(())
    }
}
