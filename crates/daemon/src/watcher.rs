use crate::{
    state::StateDb,
    telemetry::{normalized_path, paths_overlap},
};
use chrono::Utc;
use cleantree_protocol::DaemonAlert;
use notify::{EventKind, RecommendedWatcher, RecursiveMode, Watcher};
use std::{
    collections::{HashMap, HashSet},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};
use tokio::{sync::mpsc, task::JoinHandle};

pub(crate) struct RootWatcher {
    watcher: RecommendedWatcher,
    roots: Arc<Mutex<HashSet<PathBuf>>>,
    dirty_dirs: Arc<Mutex<HashSet<PathBuf>>>,
    // Only a continuously watched scan can safely reuse a clean subtree.
    baselines: HashMap<PathBuf, String>,
    overflow: Arc<AtomicBool>,
    worker: JoinHandle<()>,
}

impl RootWatcher {
    pub(crate) fn start(db: Arc<StateDb>, state_dir: &Path) -> notify::Result<Self> {
        let (tx, mut rx) = mpsc::channel::<notify::Result<notify::Event>>(512);
        let overflow = Arc::new(AtomicBool::new(false));
        let lost = overflow.clone();
        let watcher = RecommendedWatcher::new(
            move |event| {
                if tx.try_send(event).is_err() {
                    lost.store(true, Ordering::Release);
                }
            },
            notify::Config::default().with_follow_symlinks(false),
        )?;
        let dirty_dirs = Arc::new(Mutex::new(HashSet::new()));
        let dirty = dirty_dirs.clone();
        let lost = overflow.clone();
        let roots = Arc::new(Mutex::new(HashSet::<PathBuf>::new()));
        let active = roots.clone();
        let state_dir = normalized_path(state_dir);
        let worker = tokio::spawn(async move {
            let debounce = Duration::from_secs(2);
            let mut tick = tokio::time::interval(Duration::from_millis(250));
            let mut pending = HashMap::<PathBuf, Instant>::new();
            loop {
                tokio::select! {
                    event = rx.recv() => match event {
                        Some(Ok(event)) if !matches!(event.kind, EventKind::Access(_)) => {
                            let active = active.lock().unwrap();
                            let mut dirty = dirty.lock().unwrap();
                            if event.need_rescan() {
                                dirty.extend(active.iter().cloned());
                            }
                            for path in event.paths {
                                if path.starts_with(&state_dir) { continue; }
                                for root in active.iter().filter(|r| path.starts_with(r)) {
                                    pending.insert(root.clone(), Instant::now());
                                    if dirty.contains(root) { continue; }
                                    // FSEvents paths are absolute under normalized roots. Do not
                                    // canonicalize the leaf: it may be a deleted file or symlink.
                                    let dir = if path == *root || path.symlink_metadata().is_ok_and(|m| m.is_dir()) {
                                        path.as_path()
                                    } else {
                                        path.parent().unwrap_or(root)
                                    };
                                    dirty.insert(dir.to_owned());
                                    if dirty.len() > 200 && dirty.iter().filter(|d| d.starts_with(root)).count() > 200 {
                                        dirty.retain(|d| !d.starts_with(root));
                                        dirty.insert(root.clone());
                                    }
                                }
                            }
                        }
                        Some(Err(error)) => {
                            lost.store(true, Ordering::Release);
                            tracing::warn!(%error, "Filesystem watcher error");
                        }
                        Some(Ok(_)) => {}
                        None => break,
                    },
                    _ = tick.tick() => {
                        let active = active.lock().unwrap();
                        pending.retain(|root, last_event| {
                            if !active.contains(root) {
                                return false;
                            }
                            if last_event.elapsed() < debounce {
                                return true;
                            }
                            let alert = DaemonAlert {
                                id: uuid::Uuid::new_v4().to_string(),
                                level: "info".into(),
                                title: "Watched files changed".into(),
                                message: format!("Files changed under {}. Run a fresh scan for updated totals.", root.display()),
                                created_at: Utc::now().to_rfc3339(),
                                related_path: Some(root.clone()),
                            };
                            if let Err(error) = db.store_alert(&alert) {
                                tracing::warn!(%error, "Could not save filesystem alert");
                            }
                            false
                        });
                    }
                }
            }
        });
        Ok(Self {
            watcher,
            dirty_dirs,
            baselines: HashMap::new(),
            overflow,
            roots,
            worker,
        })
    }

    pub(crate) fn watched_roots(&self) -> Vec<PathBuf> {
        let mut paths: Vec<_> = self.roots.lock().unwrap().iter().cloned().collect();
        paths.sort();
        paths
    }

    fn recover_overflow(&self) {
        if self.overflow.swap(false, Ordering::AcqRel) {
            let roots = self.watched_roots();
            self.dirty_dirs.lock().unwrap().extend(roots);
        }
    }

    pub(crate) fn dirty_paths(&self) -> Vec<PathBuf> {
        self.recover_overflow();
        let mut paths: Vec<_> = self.dirty_dirs.lock().unwrap().iter().cloned().collect();
        paths.sort();
        paths
    }

    pub(crate) fn take_dirty_for_roots(&self, roots: &[PathBuf]) -> Vec<PathBuf> {
        self.recover_overflow();
        let mut dirty = self.dirty_dirs.lock().unwrap();
        let mut taken = Vec::new();
        for root in roots {
            let root = normalized_path(root);
            let start = taken.len();
            dirty.retain(|path| {
                if paths_overlap(path, &root) {
                    taken.push(if path.starts_with(&root) {
                        path.clone()
                    } else {
                        root.clone()
                    });
                    false
                } else {
                    true
                }
            });
            if taken.len() - start > 200 {
                taken.truncate(start);
                taken.push(root);
            }
        }
        taken
    }

    pub(crate) fn watch_scan_roots(&mut self, roots: &[PathBuf]) {
        let home = std::env::var_os("HOME").map(|h| normalized_path(Path::new(&h)));
        for path in roots {
            if crate::core::has_symlink_component(path) {
                continue;
            }
            let root = normalized_path(path);
            if root == Path::new("/") || Some(&root) == home.as_ref() || !root.is_dir() {
                continue;
            }
            if let Err(error) = self.watch(&root) {
                tracing::warn!(%error, path = %root.display(), "Could not watch scan root");
            }
        }
    }

    pub(crate) fn begin_scan(
        &mut self,
        roots: &[PathBuf],
        previous: Option<&str>,
        job: &str,
    ) -> Vec<PathBuf> {
        let roots: Vec<_> = roots.iter().map(|p| normalized_path(p)).collect();
        let mut dirty = self.take_dirty_for_roots(&roots);
        for root in &roots {
            if previous.is_none() || self.baselines.get(root).map(String::as_str) != previous {
                dirty.push(root.clone());
            }
        }
        // Invalidate overlapping snapshots before draining their changes. On
        // failure the new id cannot match any stored scan, forcing a refresh.
        self.baselines
            .retain(|p, _| !roots.iter().any(|r| paths_overlap(p, r)));
        self.watch_scan_roots(&roots);
        let active = self.roots.lock().unwrap();
        for root in roots {
            if active.contains(&root) {
                self.baselines.insert(root, job.to_owned());
            }
        }
        dirty
    }

    pub(crate) fn watch(&mut self, root: &Path) -> notify::Result<()> {
        let mut roots = self.roots.lock().unwrap();
        if !roots.contains(root) {
            self.watcher.watch(root, RecursiveMode::Recursive)?;
            roots.insert(root.to_path_buf());
        }
        Ok(())
    }

    pub(crate) fn unwatch(&mut self, root: &Path) -> notify::Result<()> {
        let mut roots = self.roots.lock().unwrap();
        if roots.contains(root) {
            match self.watcher.unwatch(root) {
                Ok(()) => {}
                Err(error) if matches!(error.kind, notify::ErrorKind::WatchNotFound) => {}
                Err(error) => return Err(error),
            }
            roots.remove(root);
            self.baselines.remove(root);
            self.dirty_dirs
                .lock()
                .unwrap()
                .retain(|p| !p.starts_with(root));
        }
        Ok(())
    }

    pub(crate) fn touches(&self, mount: &Path) -> bool {
        self.roots
            .lock()
            .unwrap()
            .iter()
            .any(|root| paths_overlap(root, mount))
    }

    pub(crate) fn release_mount(&mut self, mount: &Path) -> Vec<String> {
        let roots: Vec<_> = self
            .roots
            .lock()
            .unwrap()
            .iter()
            .filter(|root| paths_overlap(root, mount))
            .cloned()
            .collect();
        self.dirty_dirs
            .lock()
            .unwrap()
            .retain(|p| !paths_overlap(p, mount));
        self.baselines.retain(|p, _| !paths_overlap(p, mount));
        roots
            .into_iter()
            .filter_map(|root| {
                self.unwatch(&root)
                    .err()
                    .map(|error| format!("Could not release watch on {}: {error}.", root.display()))
            })
            .collect()
    }
}

impl Drop for RootWatcher {
    fn drop(&mut self) {
        self.worker.abort();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[tokio::test]
    async fn dirty_drain_is_scoped_bounded_and_cleared_on_eject() -> anyhow::Result<()> {
        let tmp = tempfile::tempdir()?;
        let state = tmp.path().canonicalize()?;
        let root = state.join("workspace");
        let other = state.join("other");
        std::fs::create_dir(&root)?;
        std::fs::create_dir(&other)?;
        let db = Arc::new(StateDb::open(&state.join("state.db"))?);
        let mut watcher = RootWatcher::start(db, &state)?;
        watcher.watch_scan_roots(&[root.clone(), other.clone()]);
        {
            let mut dirty = watcher.dirty_dirs.lock().unwrap();
            dirty.extend((0..201).map(|n| root.join(n.to_string())));
            dirty.insert(other.clone());
        }
        assert_eq!(
            watcher.take_dirty_for_roots(std::slice::from_ref(&root)),
            [root]
        );
        assert_eq!(watcher.dirty_paths(), std::slice::from_ref(&other));
        assert!(watcher.release_mount(&other).is_empty());
        assert!(watcher.dirty_paths().is_empty());
        assert!(!watcher.touches(&other));
        Ok(())
    }
}
