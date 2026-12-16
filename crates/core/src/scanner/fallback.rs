use super::RawDirEntry;
use std::ffi::OsString;
use std::path::Path;
use std::time::{SystemTime, UNIX_EPOCH};

#[cfg(unix)]
use std::os::unix::fs::MetadataExt;

/// Portable directory reader using `std::fs::read_dir` + `std::fs::symlink_metadata`.
/// Never follows symlinks and safely preserves non-UTF8 or special-character filenames.
pub fn read_dir_entries(dir: &Path) -> std::io::Result<Vec<RawDirEntry>> {
    read_dir_entries_on_dev(dir, None).map(|(_, entries)| entries)
}

/// Same as `read_dir_entries`, returning `(dir_dev, entries)` and returning empty entries
/// immediately if `expected_dev` differs from the directory's `st_dev`.
pub fn read_dir_entries_on_dev(
    dir: &Path,
    expected_dev: Option<u64>,
) -> std::io::Result<(u64, Vec<RawDirEntry>)> {
    let dir_meta = std::fs::symlink_metadata(dir)?;
    if !dir_meta.is_dir() {
        return Err(std::io::ErrorKind::NotADirectory.into());
    }
    #[cfg(unix)]
    let dir_dev = dir_meta.dev();
    #[cfg(not(unix))]
    let dir_dev = 0u64;

    if let Some(root_dev) = expected_dev
        && root_dev != 0
        && dir_dev != 0
        && dir_dev != root_dev
    {
        return Ok((dir_dev, Vec::new()));
    }

    let mut entries = Vec::new();
    for entry_res in std::fs::read_dir(dir)? {
        let entry = match entry_res {
            Ok(e) => e,
            Err(_) => continue,
        };
        let name_os = entry.file_name();
        let path = entry.path();
        match metadata_to_entry(&path, name_os) {
            Ok(raw) => entries.push(raw),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => continue,
            Err(_) => continue,
        }
    }
    Ok((dir_dev, entries))
}

/// Inspect a single filesystem path via `symlink_metadata` (never following symlinks)
/// and convert it into a `RawDirEntry`.
pub fn metadata_to_entry(path: &Path, name_os: OsString) -> std::io::Result<RawDirEntry> {
    let meta = std::fs::symlink_metadata(path)?;
    let ft = meta.file_type();
    let is_symlink = ft.is_symlink();
    let is_dir = !is_symlink && ft.is_dir();
    let is_file = !is_symlink && ft.is_file();

    let (logical_bytes, physical_bytes) = if is_dir {
        (0, 0)
    } else if is_file || is_symlink {
        let logical = meta.len();
        #[cfg(unix)]
        let physical = meta.blocks().saturating_mul(512);
        #[cfg(not(unix))]
        let physical = if is_file { logical } else { 0 };
        (logical, physical)
    } else {
        (0, 0)
    };

    #[cfg(unix)]
    let (dev, inode, hardlink_count) = (
        meta.dev(),
        meta.ino(),
        u32::try_from(meta.nlink()).unwrap_or(u32::MAX),
    );
    #[cfg(not(unix))]
    let (dev, inode, hardlink_count) = (0u64, 0u64, 1u32);

    let created_at = meta.created().ok().map(system_time_to_unix_pair);
    let modified_at = meta.modified().ok().map(system_time_to_unix_pair);
    let name_display = name_os.to_string_lossy().into_owned();

    Ok(RawDirEntry {
        name_os,
        name_display,
        is_dir,
        is_file,
        is_symlink,
        #[cfg(target_os = "macos")]
        is_dataless: std::os::darwin::fs::MetadataExt::st_flags(&meta) & super::macos::SF_DATALESS
            != 0,
        #[cfg(not(target_os = "macos"))]
        is_dataless: false,
        logical_bytes,
        physical_bytes,
        dev,
        inode,
        hardlink_count,
        created_at,
        modified_at,
    })
}

pub(crate) fn system_time_to_unix_pair(time: SystemTime) -> (i64, u32) {
    match time.duration_since(UNIX_EPOCH) {
        Ok(dur) => (dur.as_secs() as i64, dur.subsec_nanos()),
        Err(err) => {
            let dur = err.duration();
            let secs = -(dur.as_secs() as i64);
            if dur.subsec_nanos() == 0 {
                (secs, 0)
            } else {
                (secs - 1, 1_000_000_000 - dur.subsec_nanos())
            }
        }
    }
}
