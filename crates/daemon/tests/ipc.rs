use cleantree_daemon::{Daemon, Paths, SYSTEM_CHECK_EJECT, call, rpc};
use cleantree_protocol::{methods::*, *};
use serde_json::json;
use std::{fs, os::unix::fs::PermissionsExt, path::Path, sync::Arc, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, BufReader},
    net::UnixStream,
};

fn paths(root: &Path) -> Paths {
    Paths {
        data_dir: root.join("state"),
        socket: root.join("ct.sock"),
    }
}

fn serve(daemon: Arc<Daemon>) -> tokio::task::JoinHandle<anyhow::Result<()>> {
    tokio::spawn(async move { daemon.serve().await })
}

#[tokio::test]
#[cfg(target_os = "macos")]
async fn socket_permissions_and_telemetry_round_trip() -> anyhow::Result<()> {
    let temp = tempfile::tempdir()?;
    let paths = paths(temp.path());
    let mount_point = temp.path().join("volume");
    fs::create_dir(&mount_point)?;
    let daemon = Arc::new(Daemon::bind(paths.clone()).await?);
    assert_eq!(
        fs::metadata(daemon.socket_path())?.permissions().mode() & 0o777,
        0o600
    );
    let task = serve(daemon.clone());

    let ping: PingResponse = call(&paths.socket, PING, ()).await?;
    assert_eq!(ping.socket_path, paths.socket.to_str().unwrap());
    assert_eq!(ping.service, "cleantreed");
    assert_eq!(ping.pid, std::process::id());
    let memory: MemoryPressureInfo = call(&paths.socket, SYSTEM_MEMORY, ()).await?;
    assert!(memory.total_ram_bytes > 0);
    assert!(memory.used_ram_bytes <= memory.total_ram_bytes);
    let cached: MemoryPressureInfo = call(&paths.socket, SYSTEM_MEMORY, ()).await?;
    assert_eq!(cached, memory);

    let active: Vec<ActiveJobInfo> = call(&paths.socket, DAEMON_JOBS, ()).await?;
    assert!(active.is_empty());
    let target = VolumeTargetRequest { mount_point };
    let _: Vec<OpenFileLock> = call(&paths.socket, SYSTEM_LOCKS, &target).await?;
    let eject: EjectReadiness = call(&paths.socket, SYSTEM_PREPARE_EJECT, &target).await?;
    assert_eq!(eject.mount_point, target.mount_point);
    assert!(eject.daemon_released, "{}", eject.summary);
    assert!(eject.safe_to_eject, "{}", eject.summary);
    assert_eq!(eject.active_jobs_cancelled, 0);

    let default_profile: ProfilePayload = call(&paths.socket, PROFILE_GET, ()).await?;
    assert_eq!(default_profile.profile, WorkerProfile::SoftwareDeveloper);
    let updated: ProfilePayload = call(
        &paths.socket,
        PROFILE_SET,
        ProfilePayload {
            profile: WorkerProfile::KnowledgeWorker,
        },
    )
    .await?;
    assert_eq!(updated.profile, WorkerProfile::KnowledgeWorker);
    let persisted: ProfilePayload = call(&paths.socket, PROFILE_GET, ()).await?;
    assert_eq!(persisted.profile, WorkerProfile::KnowledgeWorker);

    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    drop(daemon);
    assert!(!paths.socket.exists());
    Ok(())
}

#[tokio::test]
async fn startup_preserves_live_socket_and_regular_file_and_recovers_stale_socket()
-> anyhow::Result<()> {
    let temp = tempfile::tempdir()?;
    let paths = paths(temp.path());
    fs::write(&paths.socket, "do not replace")?;
    assert!(Daemon::bind(paths.clone()).await.is_err());
    assert_eq!(fs::read(&paths.socket)?, b"do not replace");
    fs::remove_file(&paths.socket)?;
    let external = std::os::unix::net::UnixListener::bind(&paths.socket)?;
    assert!(Daemon::bind(paths.clone()).await.is_err());
    assert!(paths.socket.exists());
    drop(external);
    let daemon = Daemon::bind(paths.clone()).await?;
    assert!(Daemon::bind(paths.clone()).await.is_err());
    assert!(paths.socket.exists());
    drop(daemon);
    assert!(!paths.socket.exists());
    Ok(())
}

#[tokio::test]
async fn rpc_framing_and_scan_job_lifecycle() -> anyhow::Result<()> {
    let temp = tempfile::tempdir()?;
    let paths = paths(temp.path());
    let scan_root = temp.path().join("scan");
    fs::create_dir(&scan_root)?;
    fs::write(scan_root.join("fixture"), b"test contents")?;
    let daemon = Arc::new(Daemon::bind(paths.clone()).await?);
    let task = serve(daemon.clone());
    let (reader, mut writer) = UnixStream::connect(&paths.socket).await?.into_split();
    let mut lines = BufReader::new(reader).lines();
    rpc::write_line(
        &mut writer,
        &json!([
            {"jsonrpc": "2.0", "method": "ping"},
            {"jsonrpc": "2.0", "id": "other", "method": "other"},
            {"jsonrpc": "2.0", "id": 3, "method": "scan.start", "params": {}}
        ]),
    )
    .await?;
    let replies: Vec<JsonRpcResponse> = serde_json::from_str(&lines.next_line().await?.unwrap())?;
    assert_eq!(replies.len(), 2);
    assert_eq!(replies[0].id, JsonRpcId::from("other"));
    assert_eq!(
        replies[0].error.as_ref().unwrap().code,
        error_codes::METHOD_NOT_FOUND
    );
    assert_eq!(
        replies[1].error.as_ref().unwrap().code,
        error_codes::INVALID_PARAMS
    );

    let started: ScanStatus = call(
        &paths.socket,
        SCAN_START,
        json!({
            "roots": [&scan_root], "detect_video": false, "detect_apfs_snapshots": false
        }),
    )
    .await?;
    assert_eq!(started.state, ScanJobState::Queued);
    let job = json!({"job_id": started.job_id});
    let finished = tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            let status: ScanStatus = call(&paths.socket, SCAN_STATUS, &job).await?;
            if !matches!(status.state, ScanJobState::Queued | ScanJobState::Running) {
                break Ok::<_, anyhow::Error>(status);
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await??;
    assert_eq!(finished.roots, [scan_root]);
    assert!(finished.finished_at.is_some());
    assert_eq!(finished.state, ScanJobState::Completed, "{:?}", finished.error);
    let result: ScanSummary = call(&paths.socket, SCAN_RESULT, &job).await?;
    assert_eq!(result.scan_id, started.job_id);
    assert_eq!(result.total_files, 1);
    task.abort();
    Ok(())
}

#[tokio::test]
#[cfg(target_os = "macos")]
async fn fsevents_alert_is_saved_and_eject_releases_the_watch() -> anyhow::Result<()> {
    let temp = tempfile::tempdir()?;
    let volume = temp.path().join("volume");
    fs::create_dir(&volume)?;
    let volume = volume.canonicalize()?;
    let paths = paths(temp.path());
    let daemon = Arc::new(Daemon::bind(paths.clone()).await?);
    let task = serve(daemon.clone());
    let _: SetVolumeRoleRequest = call(
        &paths.socket,
        VOLUMES_SET_ROLE,
        SetVolumeRoleRequest {
            mount_point: volume.clone(),
            role: VolumeRole::ActiveProjects,
        },
    )
    .await?;
    let target = VolumeTargetRequest {
        mount_point: volume.clone(),
    };
    let before: EjectReadiness = call(&paths.socket, SYSTEM_CHECK_EJECT, &target).await?;
    assert!(!before.daemon_released);
    fs::write(volume.join("watched-file"), "watched")?;
    let alert = tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let alerts: Vec<DaemonAlert> = call(&paths.socket, DAEMON_ALERTS, ()).await?;
            if let Some(alert) = alerts
                .into_iter()
                .find(|alert| alert.related_path.as_ref() == Some(&volume))
            {
                break Ok::<_, anyhow::Error>(alert);
            }
            tokio::time::sleep(Duration::from_millis(100)).await;
        }
    })
    .await??;
    assert_eq!(alert.title, "Watched files changed");
    let eject: EjectReadiness = call(&paths.socket, SYSTEM_PREPARE_EJECT, &target).await?;
    assert!(eject.daemon_released, "{}", eject.summary);
    let after: EjectReadiness = call(&paths.socket, SYSTEM_CHECK_EJECT, &target).await?;
    assert!(after.daemon_released, "{}", after.summary);
    task.abort();
    Ok(())
}

#[tokio::test]
async fn txn_execute_rejects_drifted_or_reused_plan_id() -> anyhow::Result<()> {
    let temp = tempfile::tempdir()?;
    let paths = paths(temp.path());
    let src = temp.path().join("source.txt");
    let dst = temp.path().join("copied.txt");
    let other_dst = temp.path().join("drifted.txt");
    fs::write(&src, b"immutable payload")?;

    let daemon = Arc::new(Daemon::bind(paths.clone()).await?);
    let task = serve(daemon.clone());

    let item = CollectorItem {
        id: "copy-1".into(),
        action: ActionKind::VerifiedCopy,
        source_path: src.clone(),
        destination_path: Some(dst.clone()),
        estimated_bytes: 17,
        label: "Copy fixture".into(),
        category: None,
        options: serde_json::Value::Null,
    };
    let plan: DryRunPlan = call(
        &paths.socket,
        TXN_DRY_RUN,
        DryRunRequest {
            items: vec![item.clone()],
        },
    )
    .await?;
    assert!(plan.can_execute);

    // Mutating items after dry-run must be rejected without creating `other_dst`.
    let mut drifted_item = item.clone();
    drifted_item.destination_path = Some(other_dst.clone());
    let drift_err = call::<TransactionRecord>(
        &paths.socket,
        TXN_EXECUTE,
        ExecutePlanRequest {
            plan_id: plan.plan_id.clone(),
            items: vec![drifted_item],
            force: false,
        },
    )
    .await;
    assert!(drift_err.is_err());
    assert!(!other_dst.exists());

    // Re-preview to obtain a fresh single-use plan_id and execute cleanly.
    let plan2: DryRunPlan = call(
        &paths.socket,
        TXN_DRY_RUN,
        DryRunRequest {
            items: vec![item.clone()],
        },
    )
    .await?;
    let record: TransactionRecord = call(
        &paths.socket,
        TXN_EXECUTE,
        ExecutePlanRequest {
            plan_id: plan2.plan_id.clone(),
            items: vec![item.clone()],
            force: false,
        },
    )
    .await?;
    assert_eq!(record.status, TransactionStatus::Completed);
    assert_eq!(fs::read(&dst)?, b"immutable payload");

    // Replaying the same plan_id must be rejected.
    let replay_err = call::<TransactionRecord>(
        &paths.socket,
        TXN_EXECUTE,
        ExecutePlanRequest {
            plan_id: plan2.plan_id,
            items: vec![item],
            force: false,
        },
    )
    .await;
    assert!(replay_err.is_err());

    task.abort();
    Ok(())
}

async fn run_cached_scan(
    socket: &Path,
    root: &Path,
    incremental: bool,
) -> anyhow::Result<ScanSummary> {
    let job: ScanStatus = call(
        socket,
        SCAN_START,
        json!({
            "roots":[root], "incremental":incremental, "max_depth":1, "detect_video":false,
            "detect_apfs_snapshots":false
        }),
    )
    .await?;
    let params = json!({"job_id":job.job_id});
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let status: ScanStatus = call(socket, SCAN_STATUS, &params).await?;
            match status.state {
                ScanJobState::Completed => return call(socket, SCAN_RESULT, &params).await,
                ScanJobState::Queued | ScanJobState::Running => {
                    tokio::time::sleep(Duration::from_millis(10)).await
                }
                _ => anyhow::bail!("scan failed {status:?}"),
            }
        }
    })
    .await?
}

#[tokio::test]
async fn cache_rpc_lifecycle_and_restart() -> anyhow::Result<()> {
    let tmp = tempfile::tempdir()?;
    let paths = paths(tmp.path());
    let socket = &paths.socket;
    let root = tmp.path().canonicalize()?.join("workspace");
    fs::create_dir_all(root.join("nested"))?;
    fs::write(root.join("nested/a.rs"), [2; 8192])?;
    fs::write(root.join("copy.rs"), [2; 8192])?;
    let task = serve(Arc::new(Daemon::bind(paths.clone()).await?));
    assert_eq!(
        call::<CacheStatus>(socket, CACHE_STATUS, ()).await?,
        CacheStatus::default()
    );
    assert!(
        call::<Option<ScanSummary>>(socket, SCAN_LATEST, ())
            .await?
            .is_none()
    );
    assert!(
        call::<Option<DuplicateReport>>(socket, DUPES_LATEST, json!({}))
            .await?
            .is_none()
    );
    assert!(
        call::<Option<GitDiscoverReport>>(socket, GIT_LATEST, ())
            .await?
            .is_none()
    );

    let full = run_cached_scan(socket, &root, false).await?;
    assert!(!full.incremental_used);
    let lookup = json!({"roots":[root]});
    assert_eq!(
        call::<Option<ScanSummary>>(socket, SCAN_LATEST, &lookup).await?,
        Some(full.clone())
    );
    assert!(
        call::<Option<ScanSummary>>(socket, SCAN_LATEST, json!({"roots":[tmp.path()]}))
            .await?
            .is_none()
    );
    let clean = run_cached_scan(socket, &root, true).await?;
    assert!(clean.incremental_used);
    assert_eq!(clean.rescanned_subtrees, 0);
    assert_ne!(clean.scan_id, full.scan_id);
    let dupes: DuplicateReport = call(socket, DUPES_ANALYZE, &lookup).await?;
    assert_eq!(dupes.orphan_duplicates.len(), 1);
    let git: GitDiscoverReport = call(socket, GIT_DISCOVER, &lookup).await?;
    let status: CacheStatus = call(socket, CACHE_STATUS, json!({})).await?;
    assert_eq!(status.cached_roots, std::slice::from_ref(&root));
    assert_eq!(status.watched_roots, std::slice::from_ref(&root));
    assert_eq!(status.last_scan_id, Some(clean.scan_id));
    assert_eq!(status.last_scan_at, Some(clean.scanned_at));
    assert!(status.has_cached_git && status.has_cached_dupes);
    assert_eq!(status.hash_cache_entries, 2);

    fs::write(root.join("nested/new.mov"), [9; 4096])?;
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            let status: CacheStatus = call(socket, CACHE_STATUS, ()).await?;
            if !status.dirty_paths.is_empty() {
                break Ok::<_, anyhow::Error>(());
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
    })
    .await??;
    let updated = run_cached_scan(socket, &root, true).await?;
    assert!(updated.incremental_used);
    assert_eq!(updated.rescanned_subtrees, 1);
    assert_eq!(updated.total_files, 3);
    assert_eq!(
        updated.category_totals.values().sum::<u64>(),
        updated.total_physical_bytes
    );
    task.abort();
    assert!(task.await.unwrap_err().is_cancelled());
    fs::remove_file(root.join("nested/new.mov"))?;
    let task = serve(Arc::new(Daemon::bind(paths.clone()).await?));
    assert_eq!(
        call::<Option<ScanSummary>>(socket, SCAN_LATEST, json!({})).await?,
        Some(updated)
    );
    assert_eq!(
        call::<Option<DuplicateReport>>(socket, DUPES_LATEST, ()).await?,
        Some(dupes)
    );
    assert_eq!(
        call::<Option<GitDiscoverReport>>(socket, GIT_LATEST, json!({})).await?,
        Some(git)
    );
    // No watcher was active during the deletion. A stale "clean" hit would report 3.
    assert_eq!(run_cached_scan(socket, &root, true).await?.total_files, 2);
    task.abort();
    Ok(())
}
