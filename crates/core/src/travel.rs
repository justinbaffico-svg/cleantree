//! Travel mirrors: a lightweight local Git clone (code + history only, no dependency or
//! build folders) of a project parked on an external drive, so work can continue while
//! the drive is unplugged, plus safe fast-forward reconciliation back to the drive.

use crate::git::{
    GIT_NETWORK_TIMEOUT, current_branch, git_bin, run_command, run_git, run_git_timeout,
};
use crate::offload::{load_parked_project, save_parked_project};
use crate::txn::now_rfc3339;
use crate::{CoreError, Result};
use cleantree_protocol::{ParkedProject, TravelPolicy, TravelSyncRequest, TravelSyncState};
use std::ffi::OsStr;
use std::path::{Path, PathBuf};

fn validate_project_id(id: &str) -> Result<()> {
    if id.is_empty()
        || id.len() > 128
        || id.starts_with('.')
        || !id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
    {
        return Err(CoreError::InvalidInput(format!(
            "invalid project id {id:?}"
        )));
    }
    Ok(())
}

fn mirror_path_for(base: &Path, id: &str) -> PathBuf {
    base.join(id)
}

fn canon(p: &Path) -> PathBuf {
    std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf())
}

fn ref_exists(dir: &Path, r: &str) -> bool {
    run_git(dir, &["rev-parse", "--verify", "-q", r]).is_ok()
}

fn external_branch(external: &Path) -> Result<String> {
    let b = current_branch(external).ok_or_else(|| {
        CoreError::InvalidInput(format!(
            "{} is on a detached HEAD; check out a branch before syncing",
            external.display()
        ))
    })?;
    if b.starts_with('-') {
        return Err(CoreError::InvalidInput("invalid branch name".into()));
    }
    Ok(b)
}

/// Create the mirror (clone) or verify + fetch an existing one.
fn ensure_mirror(external: &Path, mirror: &Path) -> Result<()> {
    if mirror.exists() {
        let origin = run_git(mirror, &["remote", "get-url", "origin"]).map_err(|_| {
            CoreError::SafetyBlocked(format!(
                "{} exists but is not a CleanTree travel mirror",
                mirror.display()
            ))
        })?;
        if canon(Path::new(&origin)) != canon(external) {
            return Err(CoreError::SafetyBlocked(format!(
                "{} mirrors {origin}, not {}",
                mirror.display(),
                external.display()
            )));
        }
        run_git_timeout(mirror, &["fetch", "--quiet", "origin"], GIT_NETWORK_TIMEOUT)?;
        return Ok(());
    }
    if let Some(parent) = mirror.parent() {
        std::fs::create_dir_all(parent)?;
    }
    let args: Vec<&OsStr> = vec![
        OsStr::new("-c"),
        OsStr::new("protocol.ext.allow=never"),
        OsStr::new("clone"),
        OsStr::new("--quiet"),
        OsStr::new("--no-hardlinks"),
        OsStr::new("--"),
        external.as_os_str(),
        mirror.as_os_str(),
    ];
    let out = run_command(
        git_bin(),
        &args,
        None,
        &[("GIT_ALLOW_PROTOCOL", "file")],
        GIT_NETWORK_TIMEOUT,
    )?;
    if !out.success {
        return Err(CoreError::Git(format!(
            "travel mirror clone failed: {}",
            out.stderr.trim()
        )));
    }
    Ok(())
}

/// Make sure `refs/heads/<branch>` exists in the mirror (tracking origin).
fn ensure_local_branch(mirror: &Path, branch: &str) -> Result<()> {
    let local = format!("refs/heads/{branch}");
    if !ref_exists(mirror, &local) {
        let remote = format!("refs/remotes/origin/{branch}");
        if !ref_exists(mirror, &remote) {
            return Err(CoreError::NotFound(format!(
                "branch {branch} not found in the external repository"
            )));
        }
        run_git(mirror, &["update-ref", &local, &remote])?;
    }
    Ok(())
}

/// (local-only commits, external-only commits) for `branch`.
fn ahead_behind(mirror: &Path, branch: &str) -> Result<(u32, u32)> {
    let out = run_git(
        mirror,
        &[
            "rev-list",
            "--left-right",
            "--count",
            &format!("refs/heads/{branch}...refs/remotes/origin/{branch}"),
        ],
    )?;
    let mut it = out
        .split_whitespace()
        .map(|v| v.parse::<u32>().unwrap_or(0));
    Ok((it.next().unwrap_or(0), it.next().unwrap_or(0)))
}

fn state_from(local: u32, external: u32) -> TravelSyncState {
    match (local, external) {
        (0, 0) => TravelSyncState::Synced,
        (l, 0) => TravelSyncState::LocalAhead { commits: l },
        (0, e) => TravelSyncState::ExternalAhead { commits: e },
        (l, e) => TravelSyncState::Diverged {
            local_commits: l,
            external_commits: e,
        },
    }
}

fn uncommitted_count_strict(dir: &Path) -> Option<u32> {
    let out = run_git(dir, &["status", "--porcelain=v2", "--untracked-files=all"]).ok()?;
    Some(
        out.lines()
            .filter(|l| !l.starts_with('#') && !l.is_empty())
            .count() as u32,
    )
}

/// Fast-forward the mirror's branch to the external tip (never touches a dirty checkout).
fn fast_forward_mirror(mirror: &Path, branch: &str) -> bool {
    let remote = format!("refs/remotes/origin/{branch}");
    let Ok(remote_oid) = run_git(mirror, &["rev-parse", "--verify", &remote]) else {
        return false;
    };
    if current_branch(mirror).as_deref() == Some(branch) {
        if uncommitted_count_strict(mirror).unwrap_or(1) > 0 {
            return false;
        }
        run_git(
            mirror,
            &["merge", "--ff-only", "--no-overwrite-ignore", "--quiet", &remote_oid],
        )
        .is_ok()
    } else {
        let local = format!("refs/heads/{branch}");
        let Ok(old) = run_git(mirror, &["rev-parse", "--verify", &local]) else {
            return false;
        };
        if run_git(mirror, &["merge-base", "--is-ancestor", &old, &remote_oid]).is_err() {
            return false;
        }
        // update-ref with the exact old value as compare-and-swap after verifying ancestry.
        run_git(mirror, &["update-ref", &local, &remote_oid, &old]).is_ok()
    }
}

fn mark_offline(mut p: ParkedProject, db_path: &Path) -> Result<ParkedProject> {
    p.is_online = false;
    p.travel_sync_state = TravelSyncState::ExternalOffline;
    save_parked_project(db_path, &p)?;
    Ok(p)
}

/// Create or refresh the travel mirror for a parked project and record its sync state.
/// Returns `ExternalOffline` (not an error) when the drive is unplugged.
pub fn sync_travel_mirror(
    req: &TravelSyncRequest,
    mirror_base_dir: &Path,
    db_path: &Path,
) -> Result<ParkedProject> {
    validate_project_id(&req.project_id)?;
    let mut p = load_parked_project(db_path, &req.project_id)?;
    let policy = req.policy.unwrap_or(match p.travel_policy {
        TravelPolicy::Off => TravelPolicy::GitMirror,
        other => other,
    });
    match policy {
        TravelPolicy::Off => {
            p.travel_policy = TravelPolicy::Off;
            save_parked_project(db_path, &p)?;
            return Ok(p);
        }
        TravelPolicy::FullPinned => {
            return Err(CoreError::InvalidInput(
                "the full_pinned travel policy is not implemented yet; use git_mirror".into(),
            ));
        }
        TravelPolicy::GitMirror => p.travel_policy = TravelPolicy::GitMirror,
    }
    if !p.external_path.exists() {
        return mark_offline(p, db_path);
    }
    let external = p.external_path.clone();
    if run_git(&external, &["rev-parse", "--git-dir"]).is_err() {
        return Err(CoreError::InvalidInput(format!(
            "{} is not a Git repository",
            external.display()
        )));
    }
    let branch = external_branch(&external)?;
    let mirror = mirror_path_for(mirror_base_dir, &p.id);
    ensure_mirror(&external, &mirror)?;
    ensure_local_branch(&mirror, &branch)?;

    let (mut local, mut ext) = ahead_behind(&mirror, &branch)?;
    if local == 0 && ext > 0 && fast_forward_mirror(&mirror, &branch) {
        (local, ext) = ahead_behind(&mirror, &branch)?;
    }
    let mut state = state_from(local, ext);
    let ext_dirty = uncommitted_count_strict(&external).unwrap_or(1) > 0;
    if ext_dirty && !matches!(state, TravelSyncState::Diverged { .. }) {
        state = TravelSyncState::DirtyExternal;
    }
    p.is_online = true;
    p.travel_mirror_path = Some(mirror);
    p.travel_sync_state = state;
    p.last_synced_at = Some(now_rfc3339());
    save_parked_project(db_path, &p)?;
    Ok(p)
}

/// Bring travel-mirror commits back to the external drive by fast-forward only. Refuses
/// (and records the state) when the external checkout is dirty or history diverged.
pub fn reconcile_travel_mirror(
    project_id: &str,
    mirror_base_dir: &Path,
    db_path: &Path,
) -> Result<ParkedProject> {
    validate_project_id(project_id)?;
    let mut p = load_parked_project(db_path, project_id)?;
    if !p.external_path.exists() {
        mark_offline(p, db_path)?;
        return Err(CoreError::SafetyBlocked(
            "the external drive is not mounted; plug it in to reconcile".into(),
        ));
    }
    let external = p.external_path.clone();
    let mirror = p
        .travel_mirror_path
        .clone()
        .unwrap_or_else(|| mirror_path_for(mirror_base_dir, &p.id));
    if !mirror.exists() {
        return Err(CoreError::NotFound(format!(
            "no travel mirror at {}; run a travel sync first",
            mirror.display()
        )));
    }
    let branch = external_branch(&external)?;
    ensure_mirror(&external, &mirror)?;
    ensure_local_branch(&mirror, &branch)?;
    let (local, ext) = ahead_behind(&mirror, &branch)?;
    let ext_dirty = uncommitted_count_strict(&external).unwrap_or(1) > 0;
    p.is_online = true;
    p.travel_mirror_path = Some(mirror.clone());

    let state = state_from(local, ext);
    match state {
        TravelSyncState::Diverged {
            local_commits,
            external_commits,
        } => {
            p.travel_sync_state = state;
            save_parked_project(db_path, &p)?;
            return Err(CoreError::SafetyBlocked(format!(
                "travel mirror and drive diverged ({local_commits} local vs {external_commits} external commits). Nothing was changed. Merge manually: git -C {} pull origin {branch}, then reconcile again.",
                crate::git::shell_quote(&mirror.display().to_string())
            )));
        }
        TravelSyncState::LocalAhead { .. } => {
            if ext_dirty {
                p.travel_sync_state = TravelSyncState::DirtyExternal;
                save_parked_project(db_path, &p)?;
                return Err(CoreError::SafetyBlocked(format!(
                    "{} has uncommitted changes; commit or stash them on the drive before reconciling",
                    external.display()
                )));
            }
            if current_branch(&external).as_deref() != Some(branch.as_str()) {
                return Err(CoreError::SafetyBlocked(
                    "external branch changed during reconcile".into(),
                ));
            }
            let refspec = format!("refs/heads/{branch}");
            run_git_timeout(
                &external,
                &[
                    OsStr::new("fetch"),
                    OsStr::new("--quiet"),
                    OsStr::new("--"),
                    mirror.as_os_str(),
                    OsStr::new(&refspec),
                ],
                GIT_NETWORK_TIMEOUT,
            )?;
            let fetched_oid = run_git(&external, &["rev-parse", "--verify", "FETCH_HEAD"])?;
            if run_git(&external, &["merge-base", "--is-ancestor", "HEAD", &fetched_oid]).is_err() {
                return Err(CoreError::SafetyBlocked(
                    "fetched travel commit is not a fast-forward descendant of external HEAD".into(),
                ));
            }
            if uncommitted_count_strict(&external).unwrap_or(1) > 0
                || current_branch(&external).as_deref() != Some(branch.as_str())
            {
                return Err(CoreError::SafetyBlocked(
                    "external repository changed concurrently before merge".into(),
                ));
            }
            run_git(
                &external,
                &["merge", "--ff-only", "--no-overwrite-ignore", "--quiet", &fetched_oid],
            )?;
            run_git_timeout(
                &mirror,
                &["fetch", "--quiet", "origin"],
                GIT_NETWORK_TIMEOUT,
            )?;
        }
        TravelSyncState::ExternalAhead { .. } => {
            fast_forward_mirror(&mirror, &branch);
        }
        _ => {}
    }
    let (local, ext) = ahead_behind(&mirror, &branch)?;
    let mut state = state_from(local, ext);
    if uncommitted_count_strict(&external).unwrap_or(1) > 0
        && !matches!(state, TravelSyncState::Diverged { .. })
    {
        state = TravelSyncState::DirtyExternal;
    }
    p.travel_sync_state = state;
    p.last_synced_at = Some(now_rfc3339());
    save_parked_project(db_path, &p)?;
    Ok(p)
}
