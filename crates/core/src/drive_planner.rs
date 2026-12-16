//! Volume probing (`statfs(2)`) and the non-destructive Drive Format-Swap planner.
//!
//! Nothing in this module ever formats, erases, or unmounts a disk. The planner
//! only reads the source volume and produces a guided checklist; the erase step
//! is always a manual Disk Utility action performed by the user.

use crate::{CoreError, Result};
use cleantree_protocol::{
    DriveFormatSwapPlan, DriveFormatSwapRequest, FileSystemType, FormatSwapStep, VolumeInfo,
};
use std::ffi::{CStr, CString};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path, PathBuf};

/// Free-space headroom required on top of the bytes to be written (5%).
pub const FREE_SPACE_HEADROOM: f64 = 0.05;

/// Lightweight result of `statfs(2)` for the volume holding a path.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VolumeProbe {
    /// The path that was actually probed (nearest existing ancestor of the input).
    pub probed_path: PathBuf,
    pub mount_point: PathBuf,
    pub fs_raw_name: String,
    pub fs_type: FileSystemType,
    pub total_bytes: u64,
    pub free_bytes: u64,
    /// `st_dev` of the probed path (used for same-volume checks).
    pub device: u64,
}

impl VolumeProbe {
    pub fn supports_symlinks(&self) -> bool {
        fs_supports_symlinks(&self.fs_raw_name)
    }

    pub fn supports_clonefile(&self) -> bool {
        self.fs_type == FileSystemType::Apfs
    }

    /// Human-friendly volume name (last mount component, or "Macintosh HD" for `/`).
    pub fn volume_name(&self) -> String {
        volume_display_name(&self.mount_point)
    }
}

/// Display name for a mount point.
pub fn volume_display_name(mount: &Path) -> String {
    if mount == Path::new("/") {
        return "Macintosh HD".to_string();
    }
    mount
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| mount.display().to_string())
}

/// Map a raw `f_fstypename` value onto the protocol filesystem family.
pub fn fs_type_from_name(raw: &str) -> FileSystemType {
    match raw.to_ascii_lowercase().as_str() {
        "apfs" => FileSystemType::Apfs,
        "exfat" => FileSystemType::ExFat,
        "hfs" | "hfsplus" => FileSystemType::HfsPlus,
        "smbfs" | "afpfs" | "nfs" | "webdav" | "cifs" => FileSystemType::Smb,
        _ => FileSystemType::Other,
    }
}

/// Whether a filesystem (by raw `f_fstypename`) can store POSIX symlinks.
pub fn fs_supports_symlinks(raw: &str) -> bool {
    !matches!(
        raw.to_ascii_lowercase().as_str(),
        "exfat" | "msdos" | "vfat" | "fat32" | "ntfs"
    )
}

/// Whether a filesystem lacks symlink/POSIX-permission support (exFAT, FAT, NTFS read-only).
pub fn fs_is_fat_like(raw: &str) -> bool {
    !fs_supports_symlinks(raw)
}

/// Walk upward from `path` to the nearest existing ancestor (the path itself if it exists).
pub fn nearest_existing_ancestor(path: &Path) -> Option<PathBuf> {
    let mut cur = Some(path);
    while let Some(p) = cur {
        if std::fs::symlink_metadata(p).is_ok() {
            return Some(p.to_path_buf());
        }
        cur = p.parent();
    }
    None
}

/// Probe the volume holding `path` via `statfs(2)`. Non-existent paths are probed at
/// their nearest existing ancestor. Read-only.
pub fn probe_volume(path: &Path) -> Result<VolumeProbe> {
    let existing = nearest_existing_ancestor(path).ok_or_else(|| {
        CoreError::NotFound(format!("no existing ancestor for {}", path.display()))
    })?;
    let c_path = CString::new(existing.as_os_str().as_bytes())
        .map_err(|_| CoreError::InvalidInput("path contains NUL byte".into()))?;
    // SAFETY: zeroed statfs is a valid out-parameter; c_path is NUL-terminated.
    let mut buf: libc::statfs = unsafe { std::mem::zeroed() };
    let rc = unsafe { libc::statfs(c_path.as_ptr(), &mut buf) };
    if rc != 0 {
        return Err(CoreError::Io(std::io::Error::last_os_error()));
    }
    // SAFETY: the kernel NUL-terminates both fixed-size name buffers.
    let fs_raw_name = unsafe { CStr::from_ptr(buf.f_fstypename.as_ptr()) }
        .to_string_lossy()
        .into_owned();
    let mount = unsafe { CStr::from_ptr(buf.f_mntonname.as_ptr()) }
        .to_string_lossy()
        .into_owned();
    let device = std::fs::metadata(&existing)
        .or_else(|_| std::fs::symlink_metadata(&existing))
        .map(|m| m.dev())
        .unwrap_or(0);
    Ok(VolumeProbe {
        probed_path: existing,
        mount_point: PathBuf::from(mount),
        fs_type: fs_type_from_name(&fs_raw_name),
        fs_raw_name,
        total_bytes: buf.f_blocks.saturating_mul(buf.f_bsize as u64),
        free_bytes: buf.f_bavail.saturating_mul(buf.f_bsize as u64),
        device,
    })
}

/// `true` when `free_bytes` covers `needed_bytes` plus the 5% headroom.
pub fn has_space_with_headroom(needed_bytes: u64, free_bytes: u64) -> bool {
    let required = (needed_bytes as f64 * (1.0 + FREE_SPACE_HEADROOM)).ceil() as u64;
    free_bytes >= required
}

/// `true` if `child` is `parent` or lies beneath it (lexical comparison, no symlink resolution).
pub fn path_is_within(child: &Path, parent: &Path) -> bool {
    let c: Vec<Component> = child.components().collect();
    let p: Vec<Component> = parent.components().collect();
    c.len() >= p.len() && c[..p.len()] == p[..]
}

fn find_volume<'a>(volumes: &'a [VolumeInfo], mount: &Path) -> Option<&'a VolumeInfo> {
    volumes.iter().find(|v| v.mount_point == mount)
}

/// Read-only count of files, bytes, and symlinks under a mount (never crosses filesystems).
fn count_tree(root: &Path) -> (u64, u64, u64, u64) {
    let mut files = 0u64;
    let mut bytes = 0u64;
    let mut symlinks = 0u64;
    let mut apple_double = 0u64;
    for entry in walkdir::WalkDir::new(root)
        .follow_links(false)
        .same_file_system(true)
        .into_iter()
        .filter_map(|e| e.ok())
    {
        let ft = entry.file_type();
        if ft.is_symlink() {
            symlinks += 1;
        } else if ft.is_file() {
            files += 1;
            if entry.file_name().to_string_lossy().starts_with("._") {
                apple_double += 1;
            }
            if let Ok(m) = entry.metadata() {
                bytes += m.len();
            }
        }
    }
    (files, bytes, symlinks, apple_double)
}

fn quote(p: &Path) -> String {
    crate::git::shell_quote(&p.display().to_string())
}

/// Build a guided, non-destructive checklist for migrating a volume's data to a staging
/// volume so the user can reformat it in Disk Utility, then restore. Never formats anything.
pub fn build_format_swap_plan(
    req: &DriveFormatSwapRequest,
    volumes: &[VolumeInfo],
) -> Result<DriveFormatSwapPlan> {
    if !req.source_mount.is_absolute() || !req.staging_mount.is_absolute() {
        return Err(CoreError::InvalidInput(
            "mount points must be absolute paths".into(),
        ));
    }
    if req.source_mount == req.staging_mount {
        return Err(CoreError::InvalidInput(
            "source and staging volumes must be different".into(),
        ));
    }
    if path_is_within(&req.staging_mount, &req.source_mount)
        || path_is_within(&req.source_mount, &req.staging_mount)
    {
        return Err(CoreError::InvalidInput(
            "source and staging locations must not be nested inside each other".into(),
        ));
    }
    if req.source_mount == Path::new("/") || req.source_mount.starts_with("/System") {
        return Err(CoreError::SafetyBlocked(
            "the startup/system volume can never be part of a format-swap plan".into(),
        ));
    }
    if !req.source_mount.is_dir() {
        return Err(CoreError::NotFound(format!(
            "source volume {} is not mounted",
            req.source_mount.display()
        )));
    }
    if !req.staging_mount.is_dir() {
        return Err(CoreError::NotFound(format!(
            "staging volume {} is not mounted",
            req.staging_mount.display()
        )));
    }

    let src_info = find_volume(volumes, &req.source_mount);
    let stg_info = find_volume(volumes, &req.staging_mount);
    if let Some(info) = src_info
        && info.is_internal
        && info.role == cleantree_protocol::VolumeRole::System
    {
        return Err(CoreError::SafetyBlocked(
            "the system volume can never be reformatted through CleanTree".into(),
        ));
    }

    let (source_name, source_fs, source_raw) = match src_info {
        Some(v) => (v.name.clone(), v.fs_type, v.fs_raw_name.clone()),
        None => {
            let p = probe_volume(&req.source_mount)?;
            (
                volume_display_name(&req.source_mount),
                p.fs_type,
                p.fs_raw_name,
            )
        }
    };
    let (staging_name, staging_fs, staging_raw, staging_free) = match stg_info {
        Some(v) => (
            v.name.clone(),
            v.fs_type,
            v.fs_raw_name.clone(),
            v.free_bytes,
        ),
        None => {
            let p = probe_volume(&req.staging_mount)?;
            (
                volume_display_name(&req.staging_mount),
                p.fs_type,
                p.fs_raw_name,
                p.free_bytes,
            )
        }
    };
    let target_fs = req.target_fs.unwrap_or(FileSystemType::Apfs);

    let (file_count, total_bytes, symlink_count, apple_double_count) =
        count_tree(&req.source_mount);
    let has_sufficient_space = has_space_with_headroom(total_bytes, staging_free);

    let mut warnings = Vec::new();
    if !has_sufficient_space {
        let needed = (total_bytes as f64 * (1.0 + FREE_SPACE_HEADROOM)).ceil() as u64;
        warnings.push(format!(
            "Staging volume \"{staging_name}\" has {staging_free} bytes free but {needed} bytes are needed (data + 5% headroom). Free up space or pick a larger staging drive before starting."
        ));
    }
    if source_fs == target_fs {
        warnings.push(format!(
            "Source is already {source_raw}; reformatting to the same filesystem only makes sense to repair or wipe the drive."
        ));
    }
    if staging_fs == FileSystemType::Smb {
        warnings.push("Staging on a network share is slow and less reliable; a directly attached drive is recommended.".into());
    }
    if fs_is_fat_like(&staging_raw) {
        warnings.push(format!(
            "Staging volume is {staging_raw}: symlinks, POSIX permissions, and extended attributes cannot be stored there and macOS will add ._ AppleDouble files."
        ));
        if symlink_count > 0 {
            warnings.push(format!(
                "{symlink_count} symlinks on the source cannot be copied to a {staging_raw} staging volume. Use an APFS staging drive to keep them."
            ));
        }
    }
    if apple_double_count > 0 {
        warnings.push(format!(
            "{apple_double_count} ._ AppleDouble files were found on the source; they can be skipped or cleaned after the swap."
        ));
    }
    if target_fs == FileSystemType::Apfs {
        warnings.push(
            "APFS drives are not writable from Windows or most TVs/cameras. Keep an exFAT drive if you need cross-platform access."
                .to_string(),
        );
    }
    if let Some(v) = src_info
        && v.is_internal
    {
        warnings.push(
            "Source is an internal disk. Double-check you selected the correct volume.".into(),
        );
    }

    // Throughput assumption: ~150 MB/s for external USB SSD/HDD mixes. Four passes:
    // copy, BLAKE3 audit, restore, restore audit. Plus a small per-file overhead.
    let bytes_per_sec = 150.0 * 1024.0 * 1024.0;
    let secs = (total_bytes as f64 * 4.0) / bytes_per_sec + file_count as f64 * 0.002;
    let estimated_minutes = ((secs / 60.0).ceil() as u32).max(1);

    let staging_folder = req.staging_mount.join(format!(
        "CleanTree Format Swap - {}",
        sanitize_name(&source_name)
    ));

    let target_label = fs_label(target_fs);
    let verified_steps = vec![
        FormatSwapStep {
            step_number: 1,
            title: format!("Verified copy to \"{staging_name}\""),
            description: format!(
                "CleanTree copies all {file_count} files ({total_bytes} bytes) from \"{source_name}\" into {} using a streaming BLAKE3-verified copy. The source is only read, never modified.",
                staging_folder.display()
            ),
            command_preview: Some(format!("mkdir -p {}", quote(&staging_folder))),
            verified: false,
            requires_manual_action: false,
        },
        FormatSwapStep {
            step_number: 2,
            title: "Zero-diff BLAKE3 audit".into(),
            description: "Every copied file is re-read and hashed on both sides. The swap may only continue when the audit reports zero missing files and zero hash mismatches.".into(),
            command_preview: None,
            verified: false,
            requires_manual_action: false,
        },
        FormatSwapStep {
            step_number: 3,
            title: format!("Erase \"{source_name}\" as {target_label} in Disk Utility (manual)"),
            description: format!(
                "CleanTree never formats drives. Eject any apps using \"{source_name}\", open Disk Utility, select the drive, click Erase, choose {target_label} (GUID Partition Map if erasing the whole disk), and confirm. Double-check the drive name before you click Erase."
            ),
            command_preview: Some(format!(
                "diskutil info {}   # read-only: confirm the device before erasing\nopen -a \"Disk Utility\"",
                quote(&req.source_mount)
            )),
            verified: false,
            requires_manual_action: true,
        },
        FormatSwapStep {
            step_number: 4,
            title: "Restore data and assign the drive role".into(),
            description: "After the reformatted drive mounts again, CleanTree copies the staged data back with BLAKE3 verification, re-audits it, then lets you assign the drive a role (Active Projects, Backup Vault, or Travel Scratch). The staging copy is kept until you remove it.".into(),
            command_preview: None,
            verified: false,
            requires_manual_action: false,
        },
    ];

    let disk_utility_handoff_note = format!(
        "CleanTree will not erase \"{source_name}\". Only continue to Disk Utility after steps 1 and 2 show a zero-diff audit. In Disk Utility choose \"{target_label}\", then come back and run step 4 to restore from \"{staging_name}\"."
    );

    Ok(DriveFormatSwapPlan {
        source_mount: req.source_mount.clone(),
        source_name,
        source_fs,
        target_fs,
        staging_mount: req.staging_mount.clone(),
        staging_name,
        file_count,
        total_bytes,
        staging_free_bytes: staging_free,
        has_sufficient_space,
        estimated_minutes,
        verified_steps,
        warnings,
        disk_utility_handoff_note,
    })
}

fn fs_label(fs: FileSystemType) -> &'static str {
    match fs {
        FileSystemType::Apfs => "APFS",
        FileSystemType::ExFat => "ExFAT",
        FileSystemType::HfsPlus => "Mac OS Extended (Journaled)",
        FileSystemType::Smb => "network share",
        FileSystemType::Other => "the chosen format",
    }
}

fn sanitize_name(name: &str) -> String {
    name.chars()
        .map(|c| {
            if c == '/' || c == ':' || c.is_control() {
                '-'
            } else {
                c
            }
        })
        .collect()
}
