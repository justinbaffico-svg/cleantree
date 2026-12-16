//! Project offload to external drives (BLAKE3-verified, journaled, undoable), symlink
//! stubs, the parked-projects registry, and hibernate / rehydrate of regenerable folders.

use crate::drive_planner::probe_volume;
use crate::txn::{is_protected_path, move_to_trash, now_rfc3339, open_db, path_has_git_component};
use crate::{CoreError, Result};
use cleantree_protocol::{
    ActionKind, CollectorItem, ExecutePlanRequest, HibernateManifest, ParkedProject,
    RehydrateRequest, RehydrateResult, TransactionStatus, TravelPolicy, TravelSyncState,
};
use rusqlite::{OptionalExtension, params};
use std::io::Read;
use std::path::{Component, Path, PathBuf};
use std::time::Duration;

/// File name of the hibernate manifest written at a project root.
pub const HIBERNATE_MANIFEST: &str = ".cleantree-hibernate.json";

/// Exact rebuild commands CleanTree is willing to execute (optionally prefixed with
/// `cd <relative-subdir> && `). Anything else in a manifest is shown but never run.
pub const ALLOWED_REBUILD_COMMANDS: &[&str] = &[
    "npm ci",
    "npm install",
    "pnpm install --frozen-lockfile",
    "yarn install --frozen-lockfile",
    "bun install",
    "cargo fetch",
    "uv sync",
    "pip install -r requirements.txt",
];

const REHYDRATE_TIMEOUT: Duration = Duration::from_secs(30 * 60);

// ---------------------------------------------------------------------------
// Parked-project registry (SQLite)
// ---------------------------------------------------------------------------

fn refresh_online(mut p: ParkedProject) -> ParkedProject {
    p.is_online = p.external_path.exists();
    p
}

/// Insert or replace a parked project record.
pub fn save_parked_project(db_path: &Path, p: &ParkedProject) -> Result<()> {
    let conn = open_db(db_path)?;
    let json = serde_json::to_string(p).map_err(|e| CoreError::Other(e.to_string()))?;
    conn.execute(
        "INSERT INTO parked_projects (id, name, external_path, record_json, updated_at)
         VALUES (?1, ?2, ?3, ?4, ?5)
         ON CONFLICT(id) DO UPDATE SET name=excluded.name, external_path=excluded.external_path,
             record_json=excluded.record_json, updated_at=excluded.updated_at",
        params![
            p.id,
            p.name,
            p.external_path.to_string_lossy(),
            json,
            now_rfc3339()
        ],
    )?;
    Ok(())
}

/// Load one parked project (with a live `is_online` check).
pub fn load_parked_project(db_path: &Path, id: &str) -> Result<ParkedProject> {
    let conn = open_db(db_path)?;
    let json: Option<String> = conn
        .query_row(
            "SELECT record_json FROM parked_projects WHERE id = ?1",
            params![id],
            |r| r.get(0),
        )
        .optional()?;
    let json = json.ok_or_else(|| CoreError::NotFound(format!("parked project {id}")))?;
    let p: ParkedProject = serde_json::from_str(&json)
        .map_err(|e| CoreError::Other(format!("corrupt parked project: {e}")))?;
    Ok(refresh_online(p))
}

fn find_by_external_path(db_path: &Path, external: &Path) -> Result<Option<ParkedProject>> {
    let conn = open_db(db_path)?;
    let json: Option<String> = conn
        .query_row(
            "SELECT record_json FROM parked_projects WHERE external_path = ?1",
            params![external.to_string_lossy()],
            |r| r.get(0),
        )
        .optional()?;
    Ok(json
        .and_then(|j| serde_json::from_str(&j).ok())
        .map(refresh_online))
}

/// Remove parked-project rows for an external path (used by undo).
pub fn delete_parked_by_external_path(db_path: &Path, external: &Path) -> Result<()> {
    let conn = open_db(db_path)?;
    conn.execute(
        "DELETE FROM parked_projects WHERE external_path = ?1",
        params![external.to_string_lossy()],
    )?;
    Ok(())
}

/// Register (or refresh) a parked project after its data moved to `external`.
pub fn register_parked_project(
    db_path: &Path,
    original: &Path,
    external: &Path,
    stub: bool,
) -> Result<ParkedProject> {
    let probe = probe_volume(external)?;
    let existing = find_by_external_path(db_path, external)?;
    let manifest = read_manifest(external).ok();
    let p = ParkedProject {
        id: existing
            .as_ref()
            .map(|e| e.id.clone())
            .unwrap_or_else(|| uuid::Uuid::new_v4().to_string()),
        name: original
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .unwrap_or_else(|| "project".into()),
        local_stub_path: stub.then(|| original.to_path_buf()),
        external_path: external.to_path_buf(),
        volume_name: probe.volume_name(),
        volume_mount: probe.mount_point.clone(),
        is_online: true,
        is_hibernated: manifest.is_some(),
        hibernate_manifest: manifest,
        travel_policy: existing
            .as_ref()
            .map(|e| e.travel_policy)
            .unwrap_or(TravelPolicy::Off),
        travel_mirror_path: existing.as_ref().and_then(|e| e.travel_mirror_path.clone()),
        travel_sync_state: existing
            .map(|e| e.travel_sync_state)
            .unwrap_or(TravelSyncState::Unsynced),
        last_synced_at: None,
    };
    save_parked_project(db_path, &p)?;
    Ok(p)
}

/// All parked projects, with `is_online` computed from whether the drive path exists now.
pub fn list_parked_projects(db_path: &Path) -> Result<Vec<ParkedProject>> {
    let conn = open_db(db_path)?;
    query_parked_projects(&conn)
}

/// Read-only variant of `list_parked_projects` that never creates or writes `db_path` or a WAL file.
pub fn list_parked_projects_read_only(db_path: &Path) -> Result<Vec<ParkedProject>> {
    if !db_path.exists() {
        return Ok(Vec::new());
    }
    let conn = rusqlite::Connection::open_with_flags(
        db_path,
        rusqlite::OpenFlags::SQLITE_OPEN_READ_ONLY,
    )?;
    let has_table: bool = conn
        .query_row(
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='parked_projects'",
            [],
            |_| Ok(true),
        )
        .unwrap_or(false);
    if !has_table {
        return Ok(Vec::new());
    }
    query_parked_projects(&conn)
}

fn query_parked_projects(conn: &rusqlite::Connection) -> Result<Vec<ParkedProject>> {
    let mut stmt =
        conn.prepare("SELECT record_json FROM parked_projects ORDER BY name COLLATE NOCASE, id")?;
    let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
    let mut out = Vec::new();
    for row in rows {
        match serde_json::from_str::<ParkedProject>(&row?) {
            Ok(p) => out.push(refresh_online(p)),
            Err(e) => tracing::warn!("skipping corrupt parked project row: {e}"),
        }
    }
    Ok(out)
}

// ---------------------------------------------------------------------------
// Offload
// ---------------------------------------------------------------------------

/// Move a project to an external drive with BLAKE3 verification. Optionally hibernates
/// first and leaves a symlink stub at the original location. The move is journaled as a
/// transaction (undoable through `txn::undo_transaction`) and the project is registered
/// in the parked-projects table.
pub fn offload_project(
    source: &Path,
    dest: &Path,
    symlink_stub: bool,
    hibernate: bool,
    db_path: &Path,
) -> Result<ParkedProject> {
    let meta = std::fs::symlink_metadata(source)
        .map_err(|_| CoreError::NotFound(format!("{} does not exist", source.display())))?;
    if meta.file_type().is_symlink() {
        return Err(CoreError::SafetyBlocked(format!(
            "{} is already a symlink (offloaded?)",
            source.display()
        )));
    }
    if !meta.is_dir() {
        return Err(CoreError::InvalidInput(
            "offload expects a project folder".into(),
        ));
    }
    let item = CollectorItem {
        id: "offload".into(),
        action: if symlink_stub {
            ActionKind::OffloadSymlinkStub
        } else {
            ActionKind::OffloadDirect
        },
        source_path: source.to_path_buf(),
        destination_path: Some(dest.to_path_buf()),
        estimated_bytes: 0,
        label: format!("Offload {}", source.display()),
        category: None,
        options: serde_json::Value::Null,
    };
    let plan = crate::txn::build_dry_run_plan(std::slice::from_ref(&item))?;
    if !plan.can_execute {
        return Err(CoreError::SafetyBlocked(plan.blockers.join("; ")));
    }
    for w in &plan.warnings {
        tracing::warn!("offload: {w}");
    }

    // Execute the BLAKE3-verified move BEFORE hibernating so any destination failure
    // leaves the local copy completely intact.
    let rec = crate::txn::execute_dry_run_plan(
        &ExecutePlanRequest {
            plan_id: plan.plan_id.clone(),
            items: vec![item],
            force: false,
        },
        db_path,
    )?;
    if rec.status != TransactionStatus::Completed {
        return Err(CoreError::Other(
            rec.error.unwrap_or_else(|| "offload failed".into()),
        ));
    }
    let manifest = if hibernate {
        Some(hibernate_project(dest)?)
    } else {
        None
    };
    let mut p = find_by_external_path(db_path, dest)?.ok_or_else(|| {
        CoreError::Other("offload completed but the project was not registered".into())
    })?;
    if let Some(m) = manifest.filter(|m| !m.stripped_dirs.is_empty()) {
        p.is_hibernated = true;
        p.hibernate_manifest = Some(m);
    }
    save_parked_project(db_path, &p)?;
    Ok(refresh_online(p))
}

// ---------------------------------------------------------------------------
// Hibernate / rehydrate
// ---------------------------------------------------------------------------

fn has(dir: &Path, name: &str) -> bool {
    dir.join(name).symlink_metadata().is_ok_and(|m| !m.is_symlink())
}

/// `true` when `dir` is a regenerable build/dependency folder (with sanity guards so that a
/// folder merely *named* `target` or `venv` is not misclassified).
pub fn is_regenerable_dir(dir: &Path) -> bool {
    let Some(name) = dir.file_name().map(|n| n.to_string_lossy().into_owned()) else {
        return false;
    };
    let parent = dir.parent().unwrap_or(Path::new("/"));
    match name.as_str() {
        "node_modules" | "DerivedData" => true,
        "target" => has(parent, "Cargo.toml") || has(dir, "CACHEDIR.TAG"),
        ".venv" | "venv" => has(dir, "pyvenv.cfg"),
        ".next" => has(parent, "package.json"),
        _ => false,
    }
}

fn dir_bytes(p: &Path) -> u64 {
    walkdir::WalkDir::new(p)
        .follow_links(false)
        .into_iter()
        .filter_map(|e| e.ok())
        .filter(|e| e.file_type().is_file())
        .filter_map(|e| e.metadata().ok())
        .map(|m| m.len())
        .sum()
}

/// Regenerable folders inside a project (outermost only) with their logical sizes.
pub fn regenerable_dirs(project: &Path) -> Vec<(PathBuf, u64)> {
    let mut out = Vec::new();
    let mut it = walkdir::WalkDir::new(project)
        .follow_links(false)
        .max_depth(6)
        .into_iter();
    while let Some(entry) = it.next() {
        let Ok(e) = entry else { continue };
        if !e.file_type().is_dir() || e.depth() == 0 {
            continue;
        }
        if e.file_name() == ".git" {
            it.skip_current_dir();
            continue;
        }
        if is_regenerable_dir(e.path()) {
            out.push((e.path().to_path_buf(), dir_bytes(e.path())));
            it.skip_current_dir();
        }
    }
    out
}

fn safe_rel(rel: &Path) -> Option<String> {
    let s = rel.to_str()?;
    (!s.is_empty()
        && s.chars()
            .all(|c| c.is_ascii_alphanumeric() || "._/-".contains(c))
        && !s.contains(".."))
    .then(|| s.to_string())
}

fn rebuild_command_for(stripped: &Path, project: &Path) -> Option<String> {
    let name = stripped.file_name()?.to_string_lossy().into_owned();
    let parent = stripped.parent()?;
    let cmd = match name.as_str() {
        "node_modules" => {
            if has(parent, "pnpm-lock.yaml") {
                "pnpm install --frozen-lockfile"
            } else if has(parent, "yarn.lock") {
                "yarn install --frozen-lockfile"
            } else if has(parent, "bun.lockb") || has(parent, "bun.lock") {
                "bun install"
            } else if has(parent, "package-lock.json") {
                "npm ci"
            } else if has(parent, "package.json") {
                "npm install"
            } else {
                return None;
            }
        }
        "target" if has(parent, "Cargo.toml") => "cargo fetch",
        ".venv" | "venv" => {
            if has(parent, "pyproject.toml") {
                "uv sync"
            } else if has(parent, "requirements.txt") {
                "pip install -r requirements.txt"
            } else {
                return None;
            }
        }
        _ => return None,
    };
    let rel = parent.strip_prefix(project).ok()?;
    if rel.as_os_str().is_empty() {
        Some(cmd.to_string())
    } else {
        Some(format!("cd {} && {cmd}", safe_rel(rel)?))
    }
}

fn read_manifest(project: &Path) -> Result<HibernateManifest> {
    let path = project.join(HIBERNATE_MANIFEST);
    let f = std::fs::File::open(&path).map_err(|_| {
        CoreError::NotFound(format!("no {HIBERNATE_MANIFEST} in {}", project.display()))
    })?;
    let mut s = String::new();
    f.take(1 << 20).read_to_string(&mut s)?;
    serde_json::from_str(&s)
        .map_err(|e| CoreError::InvalidInput(format!("invalid hibernate manifest: {e}")))
}

fn write_manifest(project: &Path, m: &HibernateManifest) -> Result<()> {
    let tmp = project.join(format!(
        "{HIBERNATE_MANIFEST}.tmp-{}",
        &uuid::Uuid::new_v4().simple().to_string()[..8]
    ));
    let json = serde_json::to_vec_pretty(m).map_err(|e| CoreError::Other(e.to_string()))?;
    std::fs::write(&tmp, json)?;
    std::fs::rename(&tmp, project.join(HIBERNATE_MANIFEST))?;
    Ok(())
}

/// Move regenerable dependency/build folders to the Trash, record how to rebuild them in
/// `.cleantree-hibernate.json`, and return the manifest.
pub fn hibernate_project(project_path: &Path) -> Result<HibernateManifest> {
    if !project_path.is_absolute()
        || is_protected_path(project_path)
        || path_has_git_component(project_path)
    {
        return Err(CoreError::SafetyBlocked(format!(
            "{} cannot be hibernated",
            project_path.display()
        )));
    }
    let meta = std::fs::symlink_metadata(project_path)?;
    if !meta.is_dir() {
        return Err(CoreError::InvalidInput(
            "hibernate expects a project folder".into(),
        ));
    }
    let dirs = regenerable_dirs(project_path);
    let mut manifest = read_manifest(project_path).unwrap_or(HibernateManifest {
        created_at: now_rfc3339(),
        stripped_dirs: Vec::new(),
        stripped_bytes: 0,
        rebuild_commands: Vec::new(),
    });
    for (dir, _) in &dirs {
        if let Some(cmd) = rebuild_command_for(dir, project_path)
            && !manifest.rebuild_commands.contains(&cmd)
        {
            manifest.rebuild_commands.push(cmd);
        }
    }
    if !dirs.is_empty() {
        // Persist recovery instructions before removing the first directory.
        write_manifest(project_path, &manifest)?;
    }
    for (dir, bytes) in dirs {
        let rel = dir.strip_prefix(project_path).unwrap_or(&dir).to_path_buf();
        if !manifest.stripped_dirs.contains(&rel) {
            manifest.stripped_dirs.push(rel);
        }
        manifest.stripped_bytes += bytes;
        write_manifest(project_path, &manifest)?;
        move_to_trash(&dir)?;
    }
    Ok(manifest)
}

/// Parse a manifest command into (relative working dir, argv) if it is allow-listed.
pub fn parse_allowed_command(cmd: &str) -> Option<(Option<PathBuf>, Vec<String>)> {
    let (dir, rest) = match cmd.strip_prefix("cd ") {
        Some(r) => {
            let (d, c) = r.split_once(" && ")?;
            let p = PathBuf::from(d);
            if p.is_absolute()
                || p.components().any(|c| !matches!(c, Component::Normal(_)))
                || safe_rel(&p).is_none()
            {
                return None;
            }
            (Some(p), c)
        }
        None => (None, cmd),
    };
    if !ALLOWED_REBUILD_COMMANDS.contains(&rest) {
        return None;
    }
    Some((dir, rest.split_whitespace().map(str::to_string).collect()))
}

/// Read `.cleantree-hibernate.json` and return its rebuild commands; run them only when
/// `execute_commands` is true (allow-listed commands only, argv execution, no shell).
pub fn rehydrate_project(req: &RehydrateRequest) -> Result<RehydrateResult> {
    let project = &req.project_path;
    if !project.is_absolute() || !project.is_dir() {
        return Err(CoreError::InvalidInput(format!(
            "{} is not a project folder",
            project.display()
        )));
    }
    let manifest = read_manifest(project)?;
    let mut parsed_commands = Vec::with_capacity(manifest.rebuild_commands.len());
    for cmd in &manifest.rebuild_commands {
        let parsed = parse_allowed_command(cmd).ok_or_else(|| {
            CoreError::SafetyBlocked(format!("refusing to run non-allow-listed command {cmd:?}"))
        })?;
        parsed_commands.push((cmd, parsed));
    }
    let mut result = RehydrateResult {
        project_path: project.clone(),
        commands: manifest.rebuild_commands.clone(),
        executed: false,
        output: String::new(),
    };
    if !req.execute_commands {
        return Ok(result);
    }
    let root = std::fs::canonicalize(project)?;
    let mut output = String::new();
    for (cmd, (dir, argv)) in parsed_commands {
        let cwd = match dir {
            Some(d) => {
                let c = std::fs::canonicalize(root.join(d))?;
                if !c.starts_with(&root) {
                    return Err(CoreError::SafetyBlocked(format!(
                        "{cmd:?} escapes the project folder"
                    )));
                }
                c
            }
            None => root.clone(),
        };
        let out =
            crate::git::run_command(&argv[0], &argv[1..], Some(&cwd), &[], REHYDRATE_TIMEOUT)?;
        output.push_str(&format!("$ {cmd}\n{}{}", out.stdout, out.stderr));
        if !out.success {
            return Err(CoreError::Other(format!("{cmd:?} failed:\n{output}")));
        }
    }
    let _ = std::fs::remove_file(root.join(HIBERNATE_MANIFEST));
    result.executed = true;
    result.output = output;
    Ok(result)
}
