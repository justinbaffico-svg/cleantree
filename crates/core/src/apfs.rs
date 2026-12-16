use crate::{CoreError, Result};
use cleantree_protocol::{ApfsSnapshotInfo, FileSystemType, VolumeInfo, VolumeRole};
use std::collections::{BTreeMap, HashSet};
use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Component, Path, PathBuf};
use std::process::Command;

#[cfg(target_os = "macos")]
use std::ffi::{CStr, CString};
#[cfg(unix)]
use std::os::unix::ffi::OsStrExt;
#[cfg(unix)]
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};

const HASH_BUF_SIZE: usize = 65_536;
const PARTIAL_HASH_CHUNK: u64 = 16_384;

#[cfg(target_os = "macos")]
const CLONE_NOFOLLOW: u32 = 0x0001;

#[cfg(target_os = "macos")]
unsafe extern "C" {
    fn clonefile(src: *const libc::c_char, dst: *const libc::c_char, flags: u32) -> libc::c_int;
}

/// Enumerate mounted volumes on this machine, skipping virtual/system-internal mounts
/// and enriching each volume with filesystem capabilities, warnings, and diskutil metadata.
pub fn list_volumes() -> Result<Vec<VolumeInfo>> {
    #[cfg(target_os = "macos")]
    {
        list_volumes_macos()
    }
    #[cfg(not(target_os = "macos"))]
    {
        Ok(vec![detect_volume_capabilities(Path::new("/"))?])
    }
}

/// Inspect a specific mount point (or path residing on a volume) and return its
/// normalized filesystem capabilities, space usage, warnings, and recommendations.
pub fn detect_volume_capabilities(mount_point: &Path) -> Result<VolumeInfo> {
    if !mount_point.exists() {
        return Err(CoreError::NotFound(format!(
            "Mount point does not exist: {}",
            mount_point.display()
        )));
    }

    #[cfg(target_os = "macos")]
    {
        let stat = statfs_path(mount_point)?;
        Ok(build_volume_info_from_statfs(&stat))
    }

    #[cfg(not(target_os = "macos"))]
    {
        let name = mount_point
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| "Root".to_string());
        Ok(VolumeInfo {
            mount_point: mount_point.to_path_buf(),
            name,
            device_node: None,
            fs_type: FileSystemType::Other,
            fs_raw_name: "unknown".to_string(),
            total_bytes: 0,
            used_bytes: 0,
            free_bytes: 0,
            purgeable_bytes: None,
            is_internal: true,
            is_removable: false,
            supports_clonefile: false,
            supports_symlinks: true,
            supports_hardlinks: true,
            supports_posix_perms: true,
            role: VolumeRole::Unassigned,
            warnings: Vec::new(),
            recommended_uses: Vec::new(),
            apple_double_count: None,
        })
    }
}

/// List APFS local Time Machine / system snapshots on `mount_point` by safely invoking
/// `/usr/bin/tmutil listlocalsnapshots <mount_point>` via argv (never via a shell).
pub fn list_apfs_local_snapshots(mount_point: &Path) -> Result<Vec<ApfsSnapshotInfo>> {
    #[cfg(not(target_os = "macos"))]
    {
        let _ = mount_point;
        return Ok(Vec::new());
    }

    #[cfg(target_os = "macos")]
    {
        if !mount_point.exists() {
            return Err(CoreError::NotFound(format!(
                "Mount point does not exist: {}",
                mount_point.display()
            )));
        }
        // Only APFS volumes have APFS local snapshots.
        if !is_path_on_apfs(mount_point) {
            return Ok(Vec::new());
        }

        let output = Command::new("/usr/bin/tmutil")
            .arg("listlocalsnapshots")
            .arg(mount_point)
            .output();

        let output = match output {
            Ok(out) => out,
            Err(err) => {
                tracing::debug!(
                    "tmutil listlocalsnapshots unavailable for {}: {err}",
                    mount_point.display()
                );
                return Ok(Vec::new());
            }
        };

        if !output.status.success() {
            // Non-zero exit happens on volumes without TM local snapshots or restricted mounts.
            return Ok(Vec::new());
        }

        let stdout = String::from_utf8_lossy(&output.stdout);
        Ok(parse_tmutil_snapshots(&stdout, mount_point))
    }
}

/// Parse stdout of `tmutil listlocalsnapshots <mount>` into structured `ApfsSnapshotInfo` records.
pub fn parse_tmutil_snapshots(stdout: &str, mount_point: &Path) -> Vec<ApfsSnapshotInfo> {
    let mut snapshots = Vec::new();
    for raw_line in stdout.lines() {
        let line = raw_line.trim();
        if line.is_empty()
            || line.starts_with("Snapshots for")
            || line.starts_with("No local snapshots")
            || line.contains("does not support")
        {
            continue;
        }
        let created_at = extract_tmutil_timestamp(line);
        snapshots.push(ApfsSnapshotInfo {
            volume_mount: mount_point.to_path_buf(),
            snapshot_name: line.to_string(),
            created_at,
        });
    }
    snapshots
}

fn extract_tmutil_timestamp(snapshot_name: &str) -> Option<String> {
    // Typical format: com.apple.TimeMachine.2026-04-14-123456.local
    // or com.apple.TimeMachine.2026-04-14-123456
    for segment in snapshot_name.split('.') {
        let bytes = segment.as_bytes();
        // YYYY-MM-DD-HHMMSS => 17 bytes
        if bytes.len() == 17
            && bytes[4] == b'-'
            && bytes[7] == b'-'
            && bytes[10] == b'-'
            && bytes[0..4].iter().all(|b| b.is_ascii_digit())
            && bytes[5..7].iter().all(|b| b.is_ascii_digit())
            && bytes[8..10].iter().all(|b| b.is_ascii_digit())
            && bytes[11..17].iter().all(|b| b.is_ascii_digit())
        {
            let year = &segment[0..4];
            let month = &segment[5..7];
            let day = &segment[8..10];
            let hour = &segment[11..13];
            let min = &segment[13..15];
            let sec = &segment[15..17];
            return Some(format!("{year}-{month}-{day}T{hour}:{min}:{sec}Z"));
        }
    }
    None
}

/// Safely deduplicate `target` against `source` using APFS Copy-on-Write `clonefile(2)`.
///
/// Safety invariants enforced before any filesystem mutation:
/// 1. Neither `source` nor `target` (raw or canonical) has a `.git` path component.
/// 2. Both `source` and `target` are regular files via `symlink_metadata` (symlinks rejected).
/// 3. Canonical paths are distinct AND they do not already share `(st_dev, st_ino)`.
/// 4. Both files reside on the same device (`st_dev`) and that volume is APFS.
/// 5. Both files have identical byte length AND identical full BLAKE3 cryptographic digests.
/// 6. Clones `source` to a sibling temp file `.cleantree_cow_<uuid>`, atomically renames over
///    `target`, and cleans up the temp file on any error.
pub fn apfs_clone_dedup_file(source: &Path, target: &Path) -> Result<u64> {
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (source, target);
        return Err(CoreError::SafetyBlocked(
            "APFS clonefile deduplication is only supported on macOS".into(),
        ));
    }

    #[cfg(target_os = "macos")]
    {
        if path_contains_git_component(source) || path_contains_git_component(target) {
            return Err(CoreError::SafetyBlocked(
                "Refusing to clone-dedup files inside a .git directory".into(),
            ));
        }

        let src_meta = std::fs::symlink_metadata(source).map_err(|e| {
            CoreError::NotFound(format!("Source file unreadable ({}): {e}", source.display()))
        })?;
        let dst_meta = std::fs::symlink_metadata(target).map_err(|e| {
            CoreError::NotFound(format!("Target file unreadable ({}): {e}", target.display()))
        })?;

        if src_meta.file_type().is_symlink() || !src_meta.file_type().is_file() {
            return Err(CoreError::SafetyBlocked(format!(
                "Source must be a regular file (not a symlink or directory): {}",
                source.display()
            )));
        }
        if dst_meta.file_type().is_symlink() || !dst_meta.file_type().is_file() {
            return Err(CoreError::SafetyBlocked(format!(
                "Target must be a regular file (not a symlink or directory): {}",
                target.display()
            )));
        }

        let canon_src = std::fs::canonicalize(source)?;
        let canon_dst = std::fs::canonicalize(target)?;

        if path_contains_git_component(&canon_src) || path_contains_git_component(&canon_dst) {
            return Err(CoreError::SafetyBlocked(
                "Refusing to clone-dedup canonical paths inside a .git directory".into(),
            ));
        }

        if canon_src == canon_dst {
            return Err(CoreError::SafetyBlocked(
                "Source and target resolve to the exact same path".into(),
            ));
        }

        if src_meta.dev() != dst_meta.dev() {
            return Err(CoreError::SafetyBlocked(
                "Source and target reside on different devices/volumes; APFS clonefile requires the same APFS volume".into(),
            ));
        }

        if src_meta.ino() == dst_meta.ino() {
            return Err(CoreError::SafetyBlocked(
                "Source and target are already hardlinks to the same inode".into(),
            ));
        }

        if dst_meta.nlink() != 1 {
            return Err(CoreError::SafetyBlocked(format!(
                "Target has {} hardlinks (expected 1); refusing to clone-dedup hardlinked target: {}",
                dst_meta.nlink(),
                target.display()
            )));
        }

        if !is_path_on_apfs(&canon_src) || !is_path_on_apfs(&canon_dst) {
            return Err(CoreError::SafetyBlocked(
                "Volume does not support APFS clonefile (Copy-on-Write)".into(),
            ));
        }

        if src_meta.len() != dst_meta.len() {
            return Err(CoreError::SafetyBlocked(format!(
                "File length mismatch ({} vs {} bytes); refusing to clone-dedup",
                src_meta.len(),
                dst_meta.len()
            )));
        }

        let src_hash = blake3_file(&canon_src)?;
        let dst_hash = blake3_file(&canon_dst)?;
        if src_hash != dst_hash {
            return Err(CoreError::SafetyBlocked(
                "BLAKE3 digest mismatch between source and target; refusing to clone-dedup".into(),
            ));
        }

        let target_parent = target.parent().ok_or_else(|| {
            CoreError::InvalidInput(format!(
                "Target file has no parent directory: {}",
                target.display()
            ))
        })?;

        let tmp_name = format!(".cleantree_cow_{}", uuid::Uuid::new_v4().simple());
        let tmp_path = target_parent.join(tmp_name);

        let src_c = path_to_cstring(&canon_src)?;
        let tmp_c = path_to_cstring(&tmp_path)?;

        let rc = unsafe { clonefile(src_c.as_ptr(), tmp_c.as_ptr(), CLONE_NOFOLLOW) };
        if rc != 0 {
            let io_err = std::io::Error::last_os_error();
            let _ = std::fs::remove_file(&tmp_path);
            return Err(CoreError::Io(io_err));
        }

        // Verify cloned temporary copy matches the expected source BLAKE3 digest.
        match blake3_file(&tmp_path) {
            Ok(tmp_hash) if tmp_hash == src_hash => {}
            Ok(_) => {
                let _ = std::fs::remove_file(&tmp_path);
                return Err(CoreError::SafetyBlocked(
                    "Source file changed concurrently during clonefile; aborting".into(),
                ));
            }
            Err(err) => {
                let _ = std::fs::remove_file(&tmp_path);
                return Err(err);
            }
        }

        // Re-verify target metadata right before rename to close TOCTOU races.
        let fresh_dst_meta = match std::fs::symlink_metadata(target) {
            Ok(meta) => meta,
            Err(err) => {
                let _ = std::fs::remove_file(&tmp_path);
                return Err(CoreError::Io(err));
            }
        };
        if fresh_dst_meta.file_type().is_symlink()
            || !fresh_dst_meta.file_type().is_file()
            || fresh_dst_meta.dev() != dst_meta.dev()
            || fresh_dst_meta.ino() != dst_meta.ino()
            || fresh_dst_meta.len() != dst_meta.len()
            || fresh_dst_meta.nlink() != dst_meta.nlink()
            || fresh_dst_meta.ctime() != dst_meta.ctime()
            || fresh_dst_meta.ctime_nsec() != dst_meta.ctime_nsec()
        {
            let _ = std::fs::remove_file(&tmp_path);
            return Err(CoreError::SafetyBlocked(format!(
                "Target file changed concurrently before atomic rename; aborting clone-dedup: {}",
                target.display()
            )));
        }

        if let Err(err) = std::fs::rename(&tmp_path, target) {
            let _ = std::fs::remove_file(&tmp_path);
            return Err(CoreError::Io(err));
        }

        Ok(src_meta.len())
    }
}

fn open_hash_input(path: &Path) -> std::io::Result<File> {
    let mut options = File::options();
    options.read(true);
    #[cfg(target_os = "macos")]
    return options
        .custom_flags(libc::O_NOFOLLOW_ANY)
        .open(crate::scanner::macos::path_for_open(path));
    #[cfg(not(target_os = "macos"))]
    options.custom_flags(libc::O_NOFOLLOW).open(path)
}

/// Compute a streaming 64 KiB buffered BLAKE3 hex digest for a file.
pub fn blake3_file(path: &Path) -> Result<String> {
    let mut file = open_hash_input(path)?;
    let mut hasher = blake3::Hasher::new();
    let mut buf = [0u8; HASH_BUF_SIZE];
    loop {
        let n = file.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    Ok(hasher.finalize().to_hex().to_string())
}

/// Compute a fast Tier-2 partial BLAKE3 digest over `(file_size, first 16 KiB, last 16 KiB)`.
pub fn blake3_partial_file(path: &Path, file_size: u64) -> Result<String> {
    let mut file = open_hash_input(path)?;
    let mut hasher = blake3::Hasher::new();
    hasher.update(&file_size.to_le_bytes());

    let mut buf = [0u8; PARTIAL_HASH_CHUNK as usize];
    let head_target = (file_size.min(PARTIAL_HASH_CHUNK)) as usize;
    read_up_to(&mut file, &mut buf[..head_target], &mut hasher)?;

    if file_size > PARTIAL_HASH_CHUNK {
        let tail_start = file_size.saturating_sub(PARTIAL_HASH_CHUNK);
        file.seek(SeekFrom::Start(tail_start))?;
        let tail_target = (file_size - tail_start) as usize;
        read_up_to(&mut file, &mut buf[..tail_target], &mut hasher)?;
    }

    Ok(hasher.finalize().to_hex().to_string())
}

fn read_up_to(file: &mut File, buf: &mut [u8], hasher: &mut blake3::Hasher) -> Result<()> {
    let mut filled = 0;
    while filled < buf.len() {
        let n = file.read(&mut buf[filled..])?;
        if n == 0 {
            break;
        }
        filled += n;
    }
    hasher.update(&buf[..filled]);
    Ok(())
}

/// Returns true if any component of `path` is `.git` (ASCII case-insensitive).
pub fn path_contains_git_component(path: &Path) -> bool {
    path.components().any(|c| match c {
        Component::Normal(seg) => seg.to_string_lossy().eq_ignore_ascii_case(".git"),
        _ => false,
    })
}

/// Fast `statfs(2)` lookup returning the mount point path for any filesystem path.
pub fn volume_mount_for_path(path: &Path) -> Option<PathBuf> {
    #[cfg(target_os = "macos")]
    {
        let stat = statfs_path(path).ok()?;
        let mnt = c_char_array_to_string(&stat.f_mntonname);
        if mnt.is_empty() {
            None
        } else {
            Some(PathBuf::from(mnt))
        }
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        Some(PathBuf::from("/"))
    }
}

/// Fast `statfs(2)` check returning whether `path` resides on an APFS volume.
pub fn is_path_on_apfs(path: &Path) -> bool {
    #[cfg(target_os = "macos")]
    {
        if let Ok(stat) = statfs_path(path) {
            let fs = c_char_array_to_string(&stat.f_fstypename);
            return fs.eq_ignore_ascii_case("apfs");
        }
        false
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        false
    }
}

/// Fast `statfs(2)` lookup returning the normalized `FileSystemType` for `path`.
pub fn fs_type_for_path(path: &Path) -> FileSystemType {
    #[cfg(target_os = "macos")]
    {
        if let Ok(stat) = statfs_path(path) {
            let raw = c_char_array_to_string(&stat.f_fstypename);
            let normalized = normalize_fs_type(&raw);
            if normalized != FileSystemType::Other {
                return normalized;
            }
            // macOS 13+ may mount ExFAT via UserFS (`lifs`); confirm with diskutil if needed.
            if raw.eq_ignore_ascii_case("lifs") {
                let mnt = c_char_array_to_string(&stat.f_mntonname);
                if let Some(plist) = query_diskutil_plist(Path::new(&mnt))
                    && let Some(fs_type) = plist
                        .get("FilesystemType")
                        .or_else(|| plist.get("FilesystemName"))
                        .and_then(|v| v.as_str())
                {
                    return normalize_fs_type(fs_type);
                }
            }
        }
        FileSystemType::Other
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = path;
        FileSystemType::Other
    }
}

pub fn normalize_fs_type(raw: &str) -> FileSystemType {
    let lower = raw.trim().to_ascii_lowercase();
    if lower == "apfs" || lower.contains("apfs") {
        FileSystemType::Apfs
    } else if lower == "exfat" || lower.contains("exfat") {
        FileSystemType::ExFat
    } else if lower == "hfs" || lower.contains("hfs") {
        FileSystemType::HfsPlus
    } else if lower == "smbfs" || lower == "smb" || lower.contains("cifs") {
        FileSystemType::Smb
    } else {
        FileSystemType::Other
    }
}

#[cfg(target_os = "macos")]
fn path_to_cstring(path: &Path) -> Result<CString> {
    CString::new(path.as_os_str().as_bytes())
        .map_err(|e| CoreError::InvalidInput(format!("Path contains NUL byte: {e}")))
}

#[cfg(target_os = "macos")]
fn statfs_path(path: &Path) -> Result<libc::statfs> {
    let c_path = path_to_cstring(path)?;
    let mut stat: libc::statfs = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::statfs(c_path.as_ptr(), &mut stat) };
    if rc != 0 {
        return Err(CoreError::Io(std::io::Error::last_os_error()));
    }
    Ok(stat)
}

#[cfg(target_os = "macos")]
fn c_char_array_to_string(buf: &[libc::c_char]) -> String {
    let cstr = unsafe { CStr::from_ptr(buf.as_ptr()) };
    cstr.to_string_lossy().into_owned()
}

#[cfg(target_os = "macos")]
fn list_volumes_macos() -> Result<Vec<VolumeInfo>> {
    let count = unsafe { libc::getfsstat(std::ptr::null_mut(), 0, libc::MNT_NOWAIT) };
    if count < 0 {
        return Err(CoreError::Io(std::io::Error::last_os_error()));
    }
    let capacity = (count as usize).saturating_add(8);
    let mut entries: Vec<libc::statfs> = vec![unsafe { std::mem::zeroed() }; capacity];
    let bufsize = (entries.len() * std::mem::size_of::<libc::statfs>()) as libc::c_int;
    let actual = unsafe { libc::getfsstat(entries.as_mut_ptr(), bufsize, libc::MNT_NOWAIT) };
    if actual < 0 {
        return Err(CoreError::Io(std::io::Error::last_os_error()));
    }
    entries.truncate(actual as usize);

    let has_root = entries
        .iter()
        .any(|st| c_char_array_to_string(&st.f_mntonname) == "/");

    use rayon::prelude::*;
    let mut mounts = Vec::new();
    let mut seen_mounts: HashSet<PathBuf> = HashSet::new();
    let mut skipped_mounts: HashSet<PathBuf> = HashSet::new();

    for st in &entries {
        let mnt = c_char_array_to_string(&st.f_mntonname);
        let fstype = c_char_array_to_string(&st.f_fstypename);

        if should_skip_mount(&mnt, &fstype, st.f_flags, has_root) {
            skipped_mounts.insert(PathBuf::from(&mnt));
            continue;
        }

        let effective_mount = if mnt == "/System/Volumes/Data" && !has_root {
            PathBuf::from("/")
        } else {
            PathBuf::from(&mnt)
        };

        if !seen_mounts.insert(effective_mount.clone()) {
            continue;
        }

        mounts.push((*st, effective_mount));
    }

    // Also include any mounted directories under /Volumes that didn't show up via getfsstat.
    if let Ok(read_dir) = std::fs::read_dir("/Volumes") {
        for entry in read_dir.flatten() {
            let path = entry.path();
            let Ok(meta) = std::fs::symlink_metadata(&path) else {
                continue;
            };
            if meta.file_type().is_symlink() || !meta.is_dir() {
                continue;
            }
            if seen_mounts.contains(&path) || skipped_mounts.contains(&path) {
                continue;
            }
            if let Ok(st) = statfs_path(&path) {
                let actual_mnt = c_char_array_to_string(&st.f_mntonname);
                let actual_fstype = c_char_array_to_string(&st.f_fstypename);
                if actual_mnt == path.to_string_lossy()
                    && !should_skip_mount(&actual_mnt, &actual_fstype, st.f_flags, has_root)
                    && seen_mounts.insert(path.clone())
                {
                    mounts.push((st, path));
                }
            }
        }
    }

    // Resolve and de-duplicate mounts before starting any diskutil processes.
    let mut volumes: Vec<_> = mounts
        .into_par_iter()
        .map(|(stat, mount)| {
            let mut info = build_volume_info_from_statfs(&stat);
            info.mount_point = mount;
            info
        })
        .collect();

    // Sort internal root volume first, then alphabetically by name.
    volumes.sort_by(|a, b| {
        let a_root = a.mount_point == Path::new("/");
        let b_root = b.mount_point == Path::new("/");
        b_root
            .cmp(&a_root)
            .then_with(|| b.is_internal.cmp(&a.is_internal))
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });

    Ok(volumes)
}

#[cfg(target_os = "macos")]
pub fn should_skip_mount(mount_point: &str, fs_type: &str, flags: u32, has_root: bool) -> bool {
    let fs_lower = fs_type.to_ascii_lowercase();
    if matches!(
        fs_lower.as_str(),
        "devfs" | "autofs" | "nullfs" | "fdesc" | "volfs" | "mtmfs" | "procfs" | "tmpfs"
    ) {
        return true;
    }

    if mount_point == "/System/Volumes/Data" {
        // macOS marks /System/Volumes/Data MNT_DONTBROWSE, so evaluate it before the flag check.
        // Keep only if `/` wasn't already listed; otherwise `/` represents Macintosh HD.
        return has_root;
    }

    if (flags & libc::MNT_DONTBROWSE as u32) != 0 {
        return true;
    }

    const SKIP_PREFIXES: &[&str] = &[
        "/dev",
        "/System/Volumes",
        "/private/var/vm",
        "/Library/Developer/CoreSimulator",
        "/Volumes/.timemachine",
        "/Volumes/Recovery",
    ];
    if SKIP_PREFIXES
        .iter()
        .any(|prefix| mount_point == *prefix || mount_point.starts_with(&format!("{prefix}/")))
    {
        return true;
    }

    if mount_point.contains("com.apple.TimeMachine.") {
        return true;
    }

    false
}

#[cfg(target_os = "macos")]
fn build_volume_info_from_statfs(stat: &libc::statfs) -> VolumeInfo {
    let mount_str = c_char_array_to_string(&stat.f_mntonname);
    let mount_point = PathBuf::from(&mount_str);
    let raw_fs_from_statfs = c_char_array_to_string(&stat.f_fstypename);
    let device_from_statfs = c_char_array_to_string(&stat.f_mntfromname);

    let block_size = u64::from(stat.f_bsize);
    let mut total_bytes = stat.f_blocks.saturating_mul(block_size);
    let mut free_bytes = stat.f_bavail.saturating_mul(block_size);

    // The sealed root and its Data volume are independent queries.
    let query = || query_diskutil_plist(&mount_point);
    let data = Path::new("/System/Volumes/Data");
    let (plist, data_plist) = if mount_str == "/" && data.exists() {
        rayon::join(query, || query_diskutil_plist(data))
    } else {
        (query(), None)
    };

    let mut fs_raw_name = raw_fs_from_statfs.clone();
    if let Some(ref p) = plist
        && let Some(diskutil_fs) = p
            .get("FilesystemType")
            .or_else(|| p.get("FilesystemName"))
            .and_then(|v| v.as_str())
        && (fs_raw_name.eq_ignore_ascii_case("lifs") || fs_raw_name.is_empty())
    {
        fs_raw_name = diskutil_fs.to_string();
    }

    let fs_type = normalize_fs_type(&fs_raw_name);

    if let Some(ref p) = plist {
        if let Some(container_size) = p.get("APFSContainerSize").and_then(|v| v.as_u64())
            && container_size > 0
        {
            total_bytes = container_size;
        }
        if let Some(container_free) = p.get("APFSContainerFree").and_then(|v| v.as_u64())
            && (free_bytes == 0 || mount_str == "/")
        {
            free_bytes = container_free;
        }
    }

    let used_bytes = total_bytes.saturating_sub(free_bytes);

    let purgeable_bytes = plist
        .as_ref()
        .and_then(|p| p.get("PurgeableSpace").and_then(|v| v.as_u64()))
        .or_else(|| {
            data_plist
                .as_ref()
                .and_then(|p| p.get("PurgeableSpace").and_then(|v| v.as_u64()))
        });

    let name = plist
        .as_ref()
        .and_then(|p| p.get("VolumeName").and_then(|v| v.as_str()))
        .filter(|s| !s.is_empty())
        .map(|s| s.to_string())
        .unwrap_or_else(|| {
            if mount_str == "/" || mount_str == "/System/Volumes/Data" {
                "Macintosh HD".to_string()
            } else {
                mount_point
                    .file_name()
                    .map(|n| n.to_string_lossy().into_owned())
                    .unwrap_or_else(|| mount_str.clone())
            }
        });

    let device_node = plist
        .as_ref()
        .and_then(|p| p.get("DeviceNode").and_then(|v| v.as_str()))
        .map(|s| s.to_string())
        .or(if device_from_statfs.is_empty() {
            None
        } else {
            Some(device_from_statfs)
        });

    let is_internal = plist
        .as_ref()
        .and_then(|p| p.get("Internal").and_then(|v| v.as_bool()))
        .unwrap_or_else(|| mount_str == "/" || mount_str == "/System/Volumes/Data");

    let is_removable = plist
        .as_ref()
        .and_then(|p| {
            p.get("RemovableMediaOrExternalDevice")
                .or_else(|| p.get("RemovableMedia"))
                .or_else(|| p.get("Removable"))
                .and_then(|v| v.as_bool())
        })
        .unwrap_or(!is_internal);

    let (supports_clonefile, supports_symlinks, supports_hardlinks, supports_posix_perms) =
        capabilities_for_fs(fs_type);

    let (warnings, recommended_uses) =
        advisories_for_volume(fs_type, is_internal, is_removable, &mount_str);

    let role = if mount_str == "/" || mount_str == "/System/Volumes/Data" {
        VolumeRole::System
    } else {
        VolumeRole::Unassigned
    };

    let apple_double_count = if mount_str != "/" && !is_internal {
        quick_count_apple_double(&mount_point)
    } else {
        None
    };

    VolumeInfo {
        mount_point,
        name,
        device_node,
        fs_type,
        fs_raw_name,
        total_bytes,
        used_bytes,
        free_bytes,
        purgeable_bytes,
        is_internal,
        is_removable,
        supports_clonefile,
        supports_symlinks,
        supports_hardlinks,
        supports_posix_perms,
        role,
        warnings,
        recommended_uses,
        apple_double_count,
    }
}

/// Return `(supports_clonefile, supports_symlinks, supports_hardlinks, supports_posix_perms)`
/// for a normalized filesystem type.
pub fn capabilities_for_fs(fs_type: FileSystemType) -> (bool, bool, bool, bool) {
    match fs_type {
        FileSystemType::Apfs => (true, true, true, true),
        FileSystemType::HfsPlus => (false, true, true, true),
        FileSystemType::ExFat => (false, false, false, false),
        FileSystemType::Smb => (false, true, false, false),
        FileSystemType::Other => (false, true, false, true),
    }
}

fn advisories_for_volume(
    fs_type: FileSystemType,
    is_internal: bool,
    is_removable: bool,
    mount_point: &str,
) -> (Vec<String>, Vec<String>) {
    let mut warnings = Vec::new();
    let mut recommended_uses = Vec::new();

    match fs_type {
        FileSystemType::Apfs => {
            if is_internal && (mount_point == "/" || mount_point == "/System/Volumes/Data") {
                recommended_uses.push("macOS system volume & active development".to_string());
                recommended_uses
                    .push("Git worktrees & instant Copy-on-Write deduplication".to_string());
            } else {
                recommended_uses
                    .push("Active Git repos, worktrees, and symlink-offloaded projects".to_string());
                recommended_uses
                    .push("APFS Copy-on-Write deduplication & video editing projects".to_string());
            }
        }
        FileSystemType::ExFat => {
            warnings.push(
                "ExFAT lacks POSIX permissions, symbolic links, hardlinks, and APFS Copy-on-Write (clonefile)."
                    .to_string(),
            );
            warnings.push(
                "macOS creates AppleDouble (._*) metadata clutter on ExFAT drives; avoid storing active Git worktrees or symlink stubs here."
                    .to_string(),
            );
            recommended_uses.push("Cross-platform (macOS + Windows) media transfer".to_string());
            recommended_uses.push("Cold archive copies & raw camera footage transport".to_string());
        }
        FileSystemType::HfsPlus => {
            warnings.push(
                "HFS+ does not support APFS Copy-on-Write (clonefile) instant deduplication."
                    .to_string(),
            );
            recommended_uses.push("Legacy macOS backups and media storage".to_string());
        }
        FileSystemType::Smb => {
            warnings.push(
                "Network SMB volume: APFS clonefile is unavailable and metadata operations are slower."
                    .to_string(),
            );
            recommended_uses.push("Shared team archive & remote backup storage".to_string());
        }
        FileSystemType::Other => {
            warnings.push(
                "Non-APFS filesystem: Copy-on-Write deduplication is unavailable.".to_string(),
            );
            if is_removable {
                recommended_uses.push("External file transfer".to_string());
            }
        }
    }

    (warnings, recommended_uses)
}

#[cfg(target_os = "macos")]
fn quick_count_apple_double(mount_point: &Path) -> Option<u64> {
    const MAX_ENTRIES_CHECKED: usize = 512;
    let Ok(rd) = std::fs::read_dir(mount_point) else {
        return None;
    };
    let mut count = 0u64;
    for entry in rd.flatten().take(MAX_ENTRIES_CHECKED) {
        let name = entry.file_name();
        let bytes = name.as_bytes();
        if bytes.len() > 2 && bytes.starts_with(b"._") {
            count += 1;
        }
    }
    Some(count)
}

#[derive(Debug, Clone)]
pub(crate) enum PlistValue {
    String(String),
    Integer(i64),
    Bool(bool),
}

impl PlistValue {
    pub(crate) fn as_str(&self) -> Option<&str> {
        match self {
            Self::String(s) => Some(s.as_str()),
            _ => None,
        }
    }

    pub(crate) fn as_u64(&self) -> Option<u64> {
        match self {
            Self::Integer(v) if *v >= 0 => Some(*v as u64),
            _ => None,
        }
    }

    pub(crate) fn as_bool(&self) -> Option<bool> {
        match self {
            Self::Bool(b) => Some(*b),
            _ => None,
        }
    }
}

#[cfg(target_os = "macos")]
fn query_diskutil_plist(mount_point: &Path) -> Option<BTreeMap<String, PlistValue>> {
    let output = Command::new("/usr/sbin/diskutil")
        .args(["info", "-plist"])
        .arg(mount_point)
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let xml = String::from_utf8_lossy(&output.stdout);
    Some(parse_diskutil_plist_xml(&xml))
}

/// Parse top-level `<dict>` key-value entries from Apple XML plist output (`diskutil info -plist`).
pub(crate) fn parse_diskutil_plist_xml(xml: &str) -> BTreeMap<String, PlistValue> {
    let mut map = BTreeMap::new();
    let mut depth: i32 = 0;
    let mut current_key: Option<String> = None;

    for raw_line in xml.lines() {
        let line = raw_line.trim();
        if line == "<dict>" || line == "<array>" {
            depth += 1;
            if depth > 1 {
                // Entering nested container: clear top-level key so nested values don't bind to it.
                current_key = None;
            }
            continue;
        }
        if line == "</dict>" || line == "</array>" {
            depth = (depth - 1).max(0);
            continue;
        }
        if depth != 1 {
            continue;
        }

        if let Some(key) = extract_tag_text(line, "key") {
            current_key = Some(key);
            continue;
        }

        if let Some(key) = current_key.take() {
            if let Some(s) = extract_tag_text(line, "string") {
                map.insert(key, PlistValue::String(unescape_xml(&s)));
            } else if let Some(int_str) = extract_tag_text(line, "integer") {
                if let Ok(v) = int_str.parse::<i64>() {
                    map.insert(key, PlistValue::Integer(v));
                }
            } else if line == "<true/>" {
                map.insert(key, PlistValue::Bool(true));
            } else if line == "<false/>" {
                map.insert(key, PlistValue::Bool(false));
            }
        }
    }

    map
}

fn extract_tag_text(line: &str, tag: &str) -> Option<String> {
    let open = format!("<{tag}>");
    let close = format!("</{tag}>");
    if line.starts_with(&open) && line.ends_with(&close) && line.len() >= open.len() + close.len() {
        Some(line[open.len()..line.len() - close.len()].to_string())
    } else {
        None
    }
}

fn unescape_xml(s: &str) -> String {
    s.replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn plist_parser_handles_top_level_and_ignores_nested_dicts() {
        let xml = r#"<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<dict>
	<key>VolumeName</key>
	<string>SSD &amp; Media</string>
	<key>Internal</key>
	<false/>
	<key>RemovableMediaOrExternalDevice</key>
	<true/>
	<key>APFSContainerSize</key>
	<integer>2000000000000</integer>
	<key>SMARTDeviceSpecificKeysMayVaryNotGuaranteed</key>
	<dict>
		<key>VolumeName</key>
		<string>NestedShouldBeIgnored</string>
		<key>TEMPERATURE</key>
		<integer>300</integer>
	</dict>
	<key>FilesystemType</key>
	<string>exfat</string>
</dict>
</plist>"#;

        let map = parse_diskutil_plist_xml(xml);
        assert_eq!(map.get("VolumeName").and_then(|v| v.as_str()), Some("SSD & Media"));
        assert_eq!(map.get("Internal").and_then(|v| v.as_bool()), Some(false));
        assert_eq!(
            map.get("RemovableMediaOrExternalDevice").and_then(|v| v.as_bool()),
            Some(true)
        );
        assert_eq!(
            map.get("APFSContainerSize").and_then(|v| v.as_u64()),
            Some(2_000_000_000_000)
        );
        assert_eq!(map.get("FilesystemType").and_then(|v| v.as_str()), Some("exfat"));
        assert!(!map.contains_key("TEMPERATURE"));
    }
}
