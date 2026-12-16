//! Shared directory-level parallelism. Children are scheduled only after the
//! caller applies its own skip policy. No directory descriptors or recursion
//! frames are held across levels, even on very deep trees.

use super::{RawDirEntry, ScannerBackend, fallback};
use rayon::prelude::*;
use std::path::Path;

pub(crate) fn root_entry(path: &Path) -> std::io::Result<RawDirEntry> {
    let name = path.file_name().unwrap_or(path.as_os_str()).to_owned();
    fallback::metadata_to_entry(path, name)
}

impl ScannerBackend {
    pub(crate) fn read_dir_on_dev(
        self,
        dir: &Path,
        root_dev: u64,
    ) -> std::io::Result<(u64, Vec<RawDirEntry>)> {
        let expected_dev = (root_dev != 0).then_some(root_dev);
        match self {
            Self::Fallback => fallback::read_dir_entries_on_dev(dir, expected_dev),
            #[cfg(target_os = "macos")]
            Self::Auto | Self::MacOsBulk => {
                super::macos::read_dir_entries_on_dev(dir, expected_dev)
            }
            #[cfg(not(target_os = "macos"))]
            Self::Auto => fallback::read_dir_entries_on_dev(dir, expected_dev),
        }
    }
}

pub(crate) fn same_device(dev: u64, root_dev: u64) -> bool {
    root_dev == 0 || dev == 0 || dev == root_dev
}

/// Best-effort walkers skip unreadable directories and foreign mounts. The
/// reader also checks the device *after* opening, before enumerating entries.
pub(crate) fn children(dir: &Path, root_dev: u64) -> Vec<RawDirEntry> {
    let Ok((_, mut entries)) = ScannerBackend::Auto.read_dir_on_dev(dir, root_dev) else {
        return Vec::new();
    };
    entries.retain(|e| same_device(e.dev, root_dev));
    entries
}

/// The parent index always precedes its children. Popping records from the end
/// lets callers roll up measurements without shared maps or per-file locks.
pub(crate) fn map_tree<T: Send, R: Send>(
    root: T,
    visit: impl Fn(T, &mut Vec<T>) -> R + Sync,
) -> Vec<(Option<usize>, R)> {
    try_map_tree(root, |item, children| {
        Ok::<_, std::convert::Infallible>(visit(item, children))
    })
    .unwrap()
}

pub(crate) fn try_map_tree<T: Send, R: Send, E: Send>(
    root: T,
    visit: impl Fn(T, &mut Vec<T>) -> Result<R, E> + Sync,
) -> Result<Vec<(Option<usize>, R)>, E> {
    // APFS metadata lookups contend heavily at full CPU concurrency. Share
    // this bound across simultaneous scans and across all worktree families.
    static READERS: std::sync::OnceLock<rayon::ThreadPool> = std::sync::OnceLock::new();
    let readers = READERS.get_or_init(|| {
        rayon::ThreadPoolBuilder::new()
            .num_threads(rayon::current_num_threads().min(8))
            .thread_name(|i| format!("cleantree-dir-{i}"))
            .build()
            .expect("directory reader pool")
    });
    readers.install(|| {
        let mut output = Vec::new();
        let mut level = vec![(None, root)];
        let mut batches = Vec::new();
        while !level.is_empty() {
            level
                .par_drain(..)
                .map(|(parent, item)| {
                    let mut children = Vec::new();
                    let result = visit(item, &mut children);
                    (parent, result, children)
                })
                .collect_into_vec(&mut batches);
            for (parent, result, children) in batches.drain(..) {
                let index = output.len();
                output.push((parent, result?));
                level.extend(children.into_iter().map(|child| (Some(index), child)));
            }
        }
        Ok(output)
    })
}
