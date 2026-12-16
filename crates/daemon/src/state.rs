use crate::{core, telemetry::normalized_path};
use anyhow::Context;
use chrono::Utc;
use cleantree_protocol::{DaemonAlert, ScanSummary, VolumeInfo, VolumeRole, WorkerProfile};
use core::dedup::{HashCacheProvider, HashEntry, HashKey};
use rusqlite::{Connection, OpenFlags, OptionalExtension, params};
use serde::{Serialize, de::DeserializeOwned};
use std::{
    os::unix::{
        ffi::{OsStrExt, OsStringExt},
        fs::MetadataExt,
    },
    path::{Path, PathBuf},
    sync::Mutex,
    time::Duration,
};

pub struct StateDb(Mutex<Connection>);

#[derive(Debug, Copy, Clone, PartialEq, Eq)]
pub struct FileIdentity {
    pub dev: u64,
    pub ino: u64,
    pub mtime_ns: i64,
    pub size: u64,
}

impl From<&std::fs::Metadata> for FileIdentity {
    fn from(metadata: &std::fs::Metadata) -> Self {
        Self {
            dev: metadata.dev(),
            ino: metadata.ino(),
            mtime_ns: metadata.mtime() * 1_000_000_000 + metadata.mtime_nsec(),
            size: metadata.size(),
        }
    }
}

pub(crate) struct ScanHeader {
    pub id: String,
    pub at: String,
    pub roots: Vec<PathBuf>,
}

const HASH_QUERY: &str =
    "SELECT blake3 FROM hash_cache WHERE path=?1 AND dev=?2 AND ino=?3 AND mtime_ns=?4 AND size=?5";

impl HashCacheProvider for StateDb {
    fn get(&self, path: &Path, dev: u64, ino: u64, mtime_ns: i64, size: u64) -> Option<String> {
        self.cached_hash(
            path,
            FileIdentity {
                dev,
                ino,
                mtime_ns,
                size,
            },
        )
        .ok()
        .flatten()
    }

    fn get_batch(&self, keys: &[HashKey<'_>]) -> Vec<Option<String>> {
        let mut db = self.0.lock().unwrap();
        let Ok(tx) = db.transaction() else {
            return vec![None; keys.len()];
        };
        let Ok(mut stmt) = tx.prepare_cached(HASH_QUERY) else {
            return vec![None; keys.len()];
        };
        keys.iter()
            .map(|&(path, dev, ino, mtime, size)| {
                stmt.query_row(
                    params![
                        path.as_os_str().as_bytes(),
                        dev as i64,
                        ino as i64,
                        mtime,
                        size as i64
                    ],
                    |row| row.get(0),
                )
                .ok()
            })
            .collect()
    }

    fn put_batch(&self, entries: &[HashEntry<'_>]) {
        if let Err(error) = self.store_hashes(entries) {
            tracing::warn!(%error, "Could not cache BLAKE3 digests");
        }
    }
}

impl HashCacheProvider for &StateDb {
    fn get(&self, path: &Path, dev: u64, ino: u64, mtime_ns: i64, size: u64) -> Option<String> {
        (*self).get(path, dev, ino, mtime_ns, size)
    }
    fn get_batch(&self, keys: &[HashKey<'_>]) -> Vec<Option<String>> {
        (*self).get_batch(keys)
    }
    fn put_batch(&self, entries: &[HashEntry<'_>]) {
        (*self).put_batch(entries);
    }
}

impl StateDb {
    pub fn open(path: &Path) -> anyhow::Result<Self> {
        let db = Connection::open(path).with_context(|| format!("Opening {}", path.display()))?;
        db.busy_timeout(Duration::from_secs(2))?;
        db.execute_batch(
            "PRAGMA journal_mode = WAL; PRAGMA foreign_keys = ON;
             CREATE TABLE IF NOT EXISTS hash_cache (
                 path BLOB PRIMARY KEY, dev INTEGER NOT NULL, ino INTEGER NOT NULL,
                 mtime_ns INTEGER NOT NULL, size INTEGER NOT NULL,
                 blake3 TEXT NOT NULL, updated_at TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS volume_roles (
                 mount_point BLOB PRIMARY KEY, role TEXT NOT NULL, updated_at TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS alerts (
                 id TEXT PRIMARY KEY, created_at TEXT NOT NULL, payload TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS scan_cache (
                 job_id TEXT PRIMARY KEY, updated_at TEXT NOT NULL, payload TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS scan_headers (
                 job_id TEXT PRIMARY KEY REFERENCES scan_cache(job_id) ON DELETE CASCADE,
                 scanned_at TEXT NOT NULL, roots TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS report_cache (
                 kind TEXT PRIMARY KEY, updated_at TEXT NOT NULL, payload TEXT NOT NULL
             );
             CREATE TABLE IF NOT EXISTS settings (
                 key TEXT PRIMARY KEY, value TEXT NOT NULL, updated_at TEXT NOT NULL
             );",
        )?;
        Ok(Self(Mutex::new(db)))
    }

    pub fn cached_hash(&self, path: &Path, file: FileIdentity) -> anyhow::Result<Option<String>> {
        Ok(self
            .0
            .lock()
            .unwrap()
            .prepare_cached(HASH_QUERY)?
            .query_row(
                params![
                    path.as_os_str().as_bytes(),
                    file.dev as i64,
                    file.ino as i64,
                    file.mtime_ns,
                    file.size as i64
                ],
                |row| row.get(0),
            )
            .optional()?)
    }

    pub fn store_hash(&self, path: &Path, file: FileIdentity, hash: &str) -> anyhow::Result<()> {
        self.store_hashes(&[(path, file.dev, file.ino, file.mtime_ns, file.size, hash)])
    }

    fn store_hashes(&self, entries: &[HashEntry<'_>]) -> anyhow::Result<()> {
        let mut db = self.0.lock().unwrap();
        let tx = db.transaction()?;
        let now = Utc::now().to_rfc3339();
        {
            let mut stmt = tx.prepare_cached(
                "INSERT INTO hash_cache VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
                 ON CONFLICT(path) DO UPDATE SET dev=excluded.dev, ino=excluded.ino,
                 mtime_ns=excluded.mtime_ns, size=excluded.size, blake3=excluded.blake3,
                 updated_at=excluded.updated_at",
            )?;
            for &(path, dev, ino, mtime_ns, size, hash) in entries {
                stmt.execute(params![
                    path.as_os_str().as_bytes(),
                    dev as i64,
                    ino as i64,
                    mtime_ns,
                    size as i64,
                    hash,
                    now
                ])?;
            }
        }
        Ok(tx.commit()?)
    }

    pub fn hash_cache_count(&self) -> anyhow::Result<u64> {
        Ok(self
            .0
            .lock()
            .unwrap()
            .query_row("SELECT COUNT(*) FROM hash_cache", [], |r| r.get(0))?)
    }

    pub fn store_report<T: Serialize>(&self, kind: &str, report: &T) -> anyhow::Result<()> {
        let payload = serde_json::to_string(report)?;
        self.0.lock().unwrap().execute(
            "INSERT OR REPLACE INTO report_cache VALUES (?1, ?2, ?3)",
            params![kind, Utc::now().to_rfc3339(), payload],
        )?;
        Ok(())
    }

    pub fn load_report<T: DeserializeOwned>(&self, kind: &str) -> anyhow::Result<Option<T>> {
        let payload: Option<String> = self
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT payload FROM report_cache WHERE kind=?1",
                [kind],
                |r| r.get(0),
            )
            .optional()?;
        Ok(payload.map(|s| serde_json::from_str(&s)).transpose()?)
    }

    pub(crate) fn has_report(&self, kind: &str) -> anyhow::Result<bool> {
        Ok(self.0.lock().unwrap().query_row(
            "SELECT EXISTS(SELECT 1 FROM report_cache WHERE kind=?1)",
            [kind],
            |r| r.get(0),
        )?)
    }

    pub fn set_volume_role(&self, mount: &Path, role: VolumeRole) -> anyhow::Result<()> {
        self.0.lock().unwrap().execute(
            "INSERT INTO volume_roles VALUES (?1, ?2, ?3)
             ON CONFLICT(mount_point) DO UPDATE SET role=excluded.role, updated_at=excluded.updated_at",
            params![mount.as_os_str().as_bytes(), serde_json::to_value(role)?.as_str(), Utc::now().to_rfc3339()],
        )?;
        Ok(())
    }

    pub fn active_roots(&self) -> anyhow::Result<Vec<PathBuf>> {
        let db = self.0.lock().unwrap();
        let mut query =
            db.prepare("SELECT mount_point FROM volume_roles WHERE role='active_projects'")?;
        let roots = query
            .query_map([], |row| {
                row.get::<_, Vec<u8>>(0)
                    .map(|bytes| PathBuf::from(std::ffi::OsString::from_vec(bytes)))
            })?
            .collect::<rusqlite::Result<_>>()?;
        Ok(roots)
    }

    pub fn volumes(&self) -> anyhow::Result<Vec<VolumeInfo>> {
        apply_roles(core::apfs::list_volumes()?, &self.0.lock().unwrap())
    }

    pub(crate) fn store_alert(&self, alert: &DaemonAlert) -> anyhow::Result<()> {
        let mut db = self.0.lock().unwrap();
        let tx = db.transaction()?;
        tx.execute(
            "INSERT INTO alerts VALUES (?1, ?2, ?3)",
            params![alert.id, alert.created_at, serde_json::to_string(alert)?],
        )?;
        tx.execute(
            "DELETE FROM alerts WHERE id IN (
                SELECT id FROM alerts ORDER BY created_at DESC, id DESC LIMIT -1 OFFSET 1000
             )",
            [],
        )?;
        Ok(tx.commit()?)
    }

    pub(crate) fn alerts(&self) -> anyhow::Result<Vec<DaemonAlert>> {
        let db = self.0.lock().unwrap();
        let mut query =
            db.prepare("SELECT payload FROM alerts ORDER BY created_at DESC, id DESC")?;
        let mut alerts = Vec::new();
        for payload in query.query_map([], |row| row.get::<_, String>(0))? {
            alerts.push(serde_json::from_str(&payload?)?);
        }
        Ok(alerts)
    }

    pub(crate) fn store_scan(&self, job_id: &str, result: &ScanSummary) -> anyhow::Result<()> {
        #[derive(Serialize)]
        struct StoredScan<'a> {
            #[serde(flatten)]
            summary: &'a ScanSummary,
            patch_metadata: &'a Option<cleantree_protocol::ScanPatchMetadata>,
        }
        let payload = serde_json::to_string(&StoredScan {
            summary: result,
            patch_metadata: &result.patch_metadata,
        })?;
        let roots =
            serde_json::to_string(&result.roots.iter().map(|r| &r.path).collect::<Vec<_>>())?;
        let mut db = self.0.lock().unwrap();
        let tx = db.transaction()?;
        tx.execute(
            "INSERT OR REPLACE INTO scan_cache VALUES (?1, ?2, ?3)",
            params![
                job_id,
                Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Nanos, true),
                payload
            ],
        )?;
        tx.execute(
            "INSERT OR REPLACE INTO scan_headers VALUES (?1, ?2, ?3)",
            params![job_id, result.scanned_at, roots],
        )?;
        tx.execute(
            "DELETE FROM scan_cache WHERE rowid IN (
            SELECT rowid FROM scan_cache ORDER BY updated_at DESC, rowid DESC LIMIT -1 OFFSET 20)",
            [],
        )?;
        Ok(tx.commit()?)
    }

    // Avoid loading large trees for cache.status or non-matching root sets.
    pub(crate) fn latest_header(
        &self,
        roots: Option<&[PathBuf]>,
    ) -> anyhow::Result<Option<ScanHeader>> {
        let rows = {
            let db = self.0.lock().unwrap();
            let mut query = db.prepare("SELECT c.job_id,h.scanned_at,h.roots FROM scan_cache c
                LEFT JOIN scan_headers h ON h.job_id=c.job_id ORDER BY c.updated_at DESC, c.rowid DESC")?;
            query
                .query_map([], |r| {
                    Ok((
                        r.get::<_, String>(0)?,
                        r.get::<_, Option<String>>(1)?,
                        r.get::<_, Option<String>>(2)?,
                    ))
                })?
                .collect::<rusqlite::Result<Vec<_>>>()?
        };
        let canonical = |paths: &[PathBuf]| {
            let mut keys: Vec<_> = paths.iter().map(|p| normalized_path(p)).collect();
            keys.sort();
            keys
        };
        let wanted = roots.filter(|r| !r.is_empty()).map(canonical);
        for (id, at, paths) in rows {
            let header = if let (Some(at), Some(paths)) = (at, paths) {
                ScanHeader {
                    id,
                    at,
                    roots: serde_json::from_str(&paths)?,
                }
            } else if let Some(old) = self.scan_result(&id)? {
                // Backward compatibility with pre-index databases.
                ScanHeader {
                    id,
                    at: old.scanned_at,
                    roots: old.roots.into_iter().map(|r| r.path).collect(),
                }
            } else {
                continue;
            };
            if wanted
                .as_ref()
                .is_none_or(|w| w == &canonical(&header.roots))
            {
                return Ok(Some(header));
            }
        }
        Ok(None)
    }

    pub fn latest_scan(&self, roots: Option<&[PathBuf]>) -> anyhow::Result<Option<ScanSummary>> {
        match self.latest_header(roots)? {
            Some(h) => self.scan_result(&h.id),
            None => Ok(None),
        }
    }

    pub(crate) fn scan_result(&self, job_id: &str) -> anyhow::Result<Option<ScanSummary>> {
        let payload = self
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT payload FROM scan_cache WHERE job_id=?1",
                [job_id],
                |row| row.get::<_, String>(0),
            )
            .optional()?;
        Ok(payload
            .map(|json| serde_json::from_str(&json))
            .transpose()?)
    }

    pub(crate) fn checkpoint(&self) -> anyhow::Result<()> {
        let busy: i64 =
            self.0
                .lock()
                .unwrap()
                .query_row("PRAGMA wal_checkpoint(TRUNCATE)", [], |row| row.get(0))?;
        anyhow::ensure!(busy == 0, "SQLite WAL checkpoint is busy");
        Ok(())
    }

    pub fn worker_profile(&self) -> anyhow::Result<WorkerProfile> {
        let value: Option<String> = self
            .0
            .lock()
            .unwrap()
            .query_row(
                "SELECT value FROM settings WHERE key='worker_profile'",
                [],
                |row| row.get(0),
            )
            .optional()?;
        match value {
            Some(v) => Ok(serde_json::from_str(&v)?),
            None => Ok(WorkerProfile::SoftwareDeveloper),
        }
    }

    pub fn set_worker_profile(&self, profile: WorkerProfile) -> anyhow::Result<()> {
        self.0.lock().unwrap().execute(
            "INSERT INTO settings VALUES ('worker_profile', ?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value=excluded.value, updated_at=excluded.updated_at",
            params![serde_json::to_string(&profile)?, Utc::now().to_rfc3339()],
        )?;
        Ok(())
    }
}

/// Read volume assignments without initializing or writing to the daemon database.
pub fn volumes_read_only(path: &Path) -> anyhow::Result<Vec<VolumeInfo>> {
    let volumes = core::apfs::list_volumes()?;
    if !path.try_exists()? {
        return Ok(volumes);
    }
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)?;
    apply_roles(volumes, &db)
}

fn apply_roles(mut volumes: Vec<VolumeInfo>, db: &Connection) -> anyhow::Result<Vec<VolumeInfo>> {
    let mut query = db.prepare("SELECT role FROM volume_roles WHERE mount_point=?1")?;
    for volume in &mut volumes {
        let role: Option<String> = query
            .query_row([volume.mount_point.as_os_str().as_bytes()], |row| {
                row.get(0)
            })
            .optional()?;
        if let Some(role) = role {
            volume.role = serde_json::from_value(serde_json::Value::String(role))?;
        }
    }
    Ok(volumes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hash_cache_persists_and_invalidates_for_every_identity_field() -> anyhow::Result<()> {
        let temp = tempfile::tempdir()?;
        let path = temp.path().join("asset");
        std::fs::write(&path, "file")?;
        let db_path = temp.path().join("state.db");
        let identity = FileIdentity::from(&std::fs::metadata(&path)?);
        StateDb::open(&db_path)?.store_hash(&path, identity, "digest")?;
        let db = StateDb::open(&db_path)?;
        assert_eq!(db.cached_hash(&path, identity)?.as_deref(), Some("digest"));
        for changed in [
            FileIdentity {
                dev: identity.dev + 1,
                ..identity
            },
            FileIdentity {
                ino: identity.ino + 1,
                ..identity
            },
            FileIdentity {
                mtime_ns: identity.mtime_ns + 1,
                ..identity
            },
            FileIdentity {
                size: identity.size + 1,
                ..identity
            },
        ] {
            assert_eq!(db.cached_hash(&path, changed)?, None);
        }
        Ok(())
    }

    #[test]
    fn batched_hashes_keep_order_and_validate_mixed_warm_and_cold_files() -> anyhow::Result<()> {
        let tmp = tempfile::tempdir()?;
        let root = tmp.path().join("files");
        std::fs::create_dir(&root)?;
        let cache = StateDb::open(&tmp.path().join("hashes.db"))?;
        let payload = vec![7; 512 * 1024];
        let a = root.join("a");
        let b = root.join("b");
        std::fs::write(&a, &payload)?;
        std::fs::write(&b, &payload)?;
        let req = cleantree_protocol::DupesAnalyzeRequest {
            roots: vec![root.clone()],
            min_file_size_bytes: 1,
            worktree_roots: vec![],
        };
        let run = || core::dedup::analyze_duplicates_with_cache(&req, &[], Some(&cache));
        let first = run()?;
        assert_eq!(first.orphan_duplicates.len(), 1);
        let id = FileIdentity::from(&std::fs::metadata(&a)?);
        let canonical = a.canonicalize()?;
        let hit = (canonical.as_path(), id.dev, id.ino, id.mtime_ns, id.size);
        let mut miss = hit;
        miss.3 += 1;
        assert_eq!(
            cache.get_batch(&[miss, hit, miss]),
            vec![
                None,
                Some(first.orphan_duplicates[0].blake3_hash.clone()),
                None
            ]
        );
        let mut collision = payload.clone();
        collision[256 * 1024] = 3;
        std::fs::write(root.join("c"), &collision)?;
        std::fs::write(root.join("d"), &payload)?;
        let second = run()?;
        assert_eq!(second.orphan_duplicates.len(), 1);
        assert_eq!(second.orphan_duplicates[0].files.len(), 3);
        assert_eq!(cache.hash_cache_count()?, 4);
        // Replace the same path with a new inode and test the upsert.
        std::fs::write(root.join("new"), &collision)?;
        std::fs::rename(root.join("new"), &a)?;
        let third = run()?;
        assert_eq!(third.orphan_duplicates.len(), 2);
        assert_eq!(cache.get_batch(&[hit]), vec![None]);
        assert_eq!(cache.hash_cache_count()?, 4);
        assert_eq!(run()?.orphan_duplicates, third.orphan_duplicates);
        Ok(())
    }

    #[test]
    fn volume_roles_survive_reopen_and_can_be_reassigned() -> anyhow::Result<()> {
        let temp = tempfile::tempdir()?;
        let path = temp.path().join("state.db");
        StateDb::open(&path)?.set_volume_role(temp.path(), VolumeRole::ActiveProjects)?;
        let db = StateDb::open(&path)?;
        assert_eq!(db.active_roots()?, vec![temp.path().to_path_buf()]);
        db.set_volume_role(temp.path(), VolumeRole::BackupVault)?;
        assert!(db.active_roots()?.is_empty());
        Ok(())
    }

    #[test]
    fn indexed_scan_history_matches_root_sets_and_prunes_old_rows() -> anyhow::Result<()> {
        let temp = tempfile::tempdir()?;
        let a = temp.path().join("a");
        let b = temp.path().join("b");
        std::fs::create_dir(&a)?;
        std::fs::create_dir(&b)?;
        let db = StateDb::open(&temp.path().join("state.db"))?;
        let mut req = cleantree_protocol::ScanRequest {
            roots: vec![a.clone(), b.clone()],
            incremental: false,
            include_hidden: true,
            max_depth: Some(1),
            detect_video: false,
            detect_apfs_snapshots: false,
        };
        let pair = core::scanner::scan_paths(&req, None)?;
        db.store_scan(&pair.scan_id, &pair)?;
        req.roots.pop();
        let mut single = core::scanner::scan_paths(&req, None)?;
        for n in 1..=19 {
            single.scan_id = n.to_string();
            db.store_scan(&single.scan_id, &single)?;
        }
        assert_eq!(db.latest_scan(None)?, Some(single.clone()));
        let reversed = [b, a];
        assert_eq!(db.latest_scan(Some(&reversed))?, Some(pair));
        single.scan_id = "20".into();
        db.store_scan(&single.scan_id, &single)?;
        assert!(db.latest_scan(Some(&reversed))?.is_none());
        assert_eq!(
            db.0.lock()
                .unwrap()
                .query_row("SELECT count(*) FROM scan_headers", [], |row| row
                    .get::<_, u64>(0))?,
            20
        );
        Ok(())
    }
}
