#![cfg(target_os = "macos")]

use super::{RawDirEntry, fallback};
use std::borrow::Cow;
use std::ffi::{CString, OsString};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::Path;

// Constants from macOS <sys/attr.h> and <sys/vnode.h>
const ATTR_BIT_MAP_COUNT: u16 = 5;

const ATTR_CMN_NAME: u32 = 0x0000_0001;
const ATTR_CMN_DEVID: u32 = 0x0000_0002;
const ATTR_CMN_OBJTYPE: u32 = 0x0000_0008;
const ATTR_CMN_CRTIME: u32 = 0x0000_0200;
const ATTR_CMN_MODTIME: u32 = 0x0000_0400;
const ATTR_CMN_FLAGS: u32 = 0x0004_0000;
pub(super) const SF_DATALESS: u32 = 0x4000_0000;
const ATTR_CMN_FILEID: u32 = 0x0200_0000;
const ATTR_CMN_ERROR: u32 = 0x2000_0000;
const ATTR_CMN_RETURNED_ATTRS: u32 = 0x8000_0000;

const ATTR_FILE_LINKCOUNT: u32 = 0x0000_0001;
const ATTR_FILE_DATALENGTH: u32 = 0x0000_0200;
const ATTR_FILE_ALLOCSIZE: u32 = 0x0000_0004;

// enum vtype from <sys/vnode.h>
const VREG: u32 = 1;
const VDIR: u32 = 2;
const VLNK: u32 = 5;

// 64 KiB 8-byte aligned bulk attribute buffer
const BULK_BUF_U64_LEN: usize = 8192;

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
struct AttrList {
    bitmapcount: u16,
    reserved: u16,
    commonattr: u32,
    volattr: u32,
    dirattr: u32,
    fileattr: u32,
    forkattr: u32,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
struct AttributeSet {
    commonattr: u32,
    volattr: u32,
    dirattr: u32,
    fileattr: u32,
    forkattr: u32,
}

unsafe extern "C" {
    fn getattrlistbulk(
        dirfd: libc::c_int,
        attr_list: *mut AttrList,
        attr_buf: *mut libc::c_void,
        attr_buf_size: libc::size_t,
        options: u64,
    ) -> libc::c_int;
}

struct OwnedFd(libc::c_int);

impl Drop for OwnedFd {
    fn drop(&mut self) {
        if self.0 >= 0 {
            unsafe {
                libc::close(self.0);
            }
        }
    }
}

/// Resolve only Darwin's system-managed temporary directory aliases so
/// O_NOFOLLOW_ANY can reject links in every other component of the open.
pub(crate) fn path_for_open(path: &Path) -> Cow<'_, Path> {
    if path.starts_with("/var") || path.starts_with("/tmp") {
        Cow::Owned(Path::new("/private").join(path.strip_prefix("/").unwrap()))
    } else {
        Cow::Borrowed(path)
    }
}

/// Fast native macOS directory reader backed by `getattrlistbulk(2)`.
///
/// Decodes `ATTR_CMN_RETURNED_ATTRS` strictly bit-by-bit in `<sys/attr.h>` canonical order
/// with full bounds checks on every offset. Gracefully handles attribute omissions (such as on
/// ExFAT or non-regular entries) by falling back per-entry to `symlink_metadata`, and falls back
/// to portable `read_dir` + `symlink_metadata` if `getattrlistbulk` fails with `ENOTSUP`/`EINVAL`.
pub fn read_dir_entries(dir: &Path) -> std::io::Result<Vec<RawDirEntry>> {
    read_dir_entries_on_dev(dir, None).map(|(_, entries)| entries)
}

/// Same as `read_dir_entries`, returning `(dir_dev, entries)` and aborting immediately
/// without descending if `expected_dev` is provided and differs from the opened directory's `st_dev`.
pub fn read_dir_entries_on_dev(
    dir: &Path,
    expected_dev: Option<u64>,
) -> std::io::Result<(u64, Vec<RawDirEntry>)> {
    let c_path = CString::new(path_for_open(dir).as_os_str().as_bytes())
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidInput, e))?;

    let raw_fd = unsafe {
        libc::open(
            c_path.as_ptr(),
            libc::O_RDONLY | libc::O_DIRECTORY | libc::O_NOFOLLOW_ANY | libc::O_CLOEXEC,
        )
    };
    if raw_fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    let dirfd = OwnedFd(raw_fd);

    let fallback_dev = {
        let mut st: libc::stat = unsafe { std::mem::zeroed() };
        if unsafe { libc::fstat(dirfd.0, &mut st) } != 0 {
            return Err(std::io::Error::last_os_error());
        }
        st.st_dev as i64 as u64
    };

    if let Some(root_dev) = expected_dev
        && root_dev != 0
        && fallback_dev != 0
        && fallback_dev != root_dev
    {
        return Ok((fallback_dev, Vec::new()));
    }

    // Reuse a single aligned buffer per reader instead of allocating and
    // zeroing 64 KiB for every directory, including empty ones.
    thread_local! {
        static BUFFER: std::cell::RefCell<Vec<u64>> = std::cell::RefCell::new(vec![0; BULK_BUF_U64_LEN]);
    }
    BUFFER.with_borrow_mut(|buf| read_bulk_entries(dir, expected_dev, dirfd, fallback_dev, buf))
}

fn read_bulk_entries(
    dir: &Path,
    expected_dev: Option<u64>,
    dirfd: OwnedFd,
    fallback_dev: u64,
    aligned_buf: &mut [u64],
) -> std::io::Result<(u64, Vec<RawDirEntry>)> {
    let mut attr_list = AttrList {
        bitmapcount: ATTR_BIT_MAP_COUNT,
        reserved: 0,
        commonattr: ATTR_CMN_RETURNED_ATTRS
            | ATTR_CMN_ERROR
            | ATTR_CMN_NAME
            | ATTR_CMN_DEVID
            | ATTR_CMN_OBJTYPE
            | ATTR_CMN_CRTIME
            | ATTR_CMN_MODTIME
            | ATTR_CMN_FLAGS
            | ATTR_CMN_FILEID,
        volattr: 0,
        dirattr: 0,
        fileattr: ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH,
        forkattr: 0,
    };

    let buf_byte_len = std::mem::size_of_val(aligned_buf);
    let mut entries = Vec::new();

    loop {
        let ret = unsafe {
            getattrlistbulk(
                dirfd.0,
                &mut attr_list,
                aligned_buf.as_mut_ptr() as *mut libc::c_void,
                buf_byte_len,
                0,
            )
        };

        if ret == 0 {
            break;
        }

        if ret < 0 {
            let err = std::io::Error::last_os_error();
            let raw_errno = err.raw_os_error().unwrap_or(0);
            if matches!(
                raw_errno,
                libc::ENOTSUP | libc::EOPNOTSUPP | libc::EINVAL | libc::ENOSYS | libc::ERANGE
            ) {
                drop(dirfd);
                return fallback::read_dir_entries_on_dev(dir, expected_dev);
            }
            return Err(err);
        }

        let buf_bytes: &[u8] =
            unsafe { std::slice::from_raw_parts(aligned_buf.as_ptr() as *const u8, buf_byte_len) };

        let mut offset = 0usize;
        for _ in 0..(ret as usize) {
            if offset + 4 > buf_bytes.len() {
                break;
            }
            let entry_len = read_u32_ne(buf_bytes, offset).unwrap_or(0) as usize;
            if entry_len < 4 + std::mem::size_of::<AttributeSet>()
                || offset.saturating_add(entry_len) > buf_bytes.len()
            {
                // Defensively bail out of a malformed record without panicking or OOB reads.
                break;
            }
            let entry_buf = &buf_bytes[offset..offset + entry_len];
            offset += entry_len;

            if let Some(parsed) = decode_bulk_entry(entry_buf, dir, fallback_dev) {
                entries.push(parsed);
            }
        }
    }

    Ok((fallback_dev, entries))
}

fn decode_bulk_entry(entry_buf: &[u8], dir: &Path, fallback_dev: u64) -> Option<RawDirEntry> {
    let mut pos = 4usize; // skip leading u32 entry_len

    // 1. ATTR_CMN_RETURNED_ATTRS is always first in the entry buffer.
    let returned = AttributeSet {
        commonattr: read_u32_advance(entry_buf, &mut pos)?,
        volattr: read_u32_advance(entry_buf, &mut pos)?,
        dirattr: read_u32_advance(entry_buf, &mut pos)?,
        fileattr: read_u32_advance(entry_buf, &mut pos)?,
        forkattr: read_u32_advance(entry_buf, &mut pos)?,
    };

    // 2. ATTR_CMN_ERROR (if present) immediately follows ATTR_CMN_RETURNED_ATTRS.
    let mut entry_error: u32 = 0;
    if returned.commonattr & ATTR_CMN_ERROR != 0 {
        entry_error = read_u32_advance(entry_buf, &mut pos)?;
    }

    // 3. Remaining common attributes in <sys/attr.h> canonical ascending bit order:
    //    NAME (0x1) -> DEVID (0x2) -> OBJTYPE (0x8) -> CRTIME (0x200) -> MODTIME (0x400) -> FLAGS -> FILEID (0x2000000)
    let mut name_bytes: Option<&[u8]> = None;
    if returned.commonattr & ATTR_CMN_NAME != 0 {
        let attrref_pos = pos;
        let data_offset = read_i32_advance(entry_buf, &mut pos)?;
        let attr_len = read_u32_advance(entry_buf, &mut pos)? as usize;

        let name_start = attrref_pos.checked_add_signed(data_offset as isize)?;
        let name_end = name_start.checked_add(attr_len)?;
        if name_end > entry_buf.len() {
            return None;
        }
        let raw_slice = &entry_buf[name_start..name_end];
        let trimmed = raw_slice.split(|&b| b == 0).next().unwrap_or(raw_slice);
        name_bytes = Some(trimmed);
    }

    let raw_name = name_bytes?;
    if raw_name.is_empty() || raw_name == b"." || raw_name == b".." {
        return None;
    }

    let name_os = OsString::from_vec(raw_name.to_vec());
    let name_display = String::from_utf8_lossy(raw_name).into_owned();

    // If per-entry error occurred, try symlink_metadata fallback for this entry.
    if entry_error != 0 {
        return fallback::metadata_to_entry(&dir.join(&name_os), name_os).ok();
    }

    let mut dev = fallback_dev;
    if returned.commonattr & ATTR_CMN_DEVID != 0 {
        let raw_dev = read_i32_advance(entry_buf, &mut pos)?;
        dev = raw_dev as i64 as u64;
    }

    let mut obj_type: Option<u32> = None;
    if returned.commonattr & ATTR_CMN_OBJTYPE != 0 {
        obj_type = Some(read_u32_advance(entry_buf, &mut pos)?);
    }

    let mut created_at: Option<(i64, u32)> = None;
    if returned.commonattr & ATTR_CMN_CRTIME != 0 {
        created_at = Some(read_timespec_advance(entry_buf, &mut pos)?);
    }

    let mut modified_at: Option<(i64, u32)> = None;
    if returned.commonattr & ATTR_CMN_MODTIME != 0 {
        modified_at = Some(read_timespec_advance(entry_buf, &mut pos)?);
    }

    let flags = if returned.commonattr & ATTR_CMN_FLAGS != 0 {
        Some(read_u32_advance(entry_buf, &mut pos)?)
    } else {
        None
    };

    let mut inode: Option<u64> = None;
    if returned.commonattr & ATTR_CMN_FILEID != 0 {
        inode = Some(read_u64_advance(entry_buf, &mut pos)?);
    }

    // 4. File attributes in <sys/attr.h> canonical ascending bit order:
    //    LINKCOUNT (0x1) -> ALLOCSIZE (0x4) -> DATALENGTH (0x200)
    let mut hardlink_count: Option<u32> = None;
    if returned.fileattr & ATTR_FILE_LINKCOUNT != 0 {
        hardlink_count = Some(read_u32_advance(entry_buf, &mut pos)?);
    }

    let mut alloc_size: Option<u64> = None;
    if returned.fileattr & ATTR_FILE_ALLOCSIZE != 0 {
        let raw = read_i64_advance(entry_buf, &mut pos)?;
        alloc_size = Some(u64::try_from(raw).unwrap_or(0));
    }

    // stat.st_size (and BLAKE3) cover only the data fork. TOTALSIZE also
    // includes the resource fork, which would incorrectly split size buckets.
    let mut data_size: Option<u64> = None;
    if returned.fileattr & ATTR_FILE_DATALENGTH != 0 {
        let raw = read_i64_advance(entry_buf, &mut pos)?;
        data_size = Some(u64::try_from(raw).unwrap_or(0));
    }

    let Some(vtype) = obj_type else {
        return fallback::metadata_to_entry(&dir.join(&name_os), name_os).ok();
    };

    match vtype {
        VDIR => Some(RawDirEntry {
            name_os,
            name_display,
            is_dir: true,
            is_file: false,
            is_symlink: false,
            is_dataless: false,
            logical_bytes: 0,
            physical_bytes: 0,
            dev,
            inode: inode.unwrap_or(0),
            hardlink_count: hardlink_count.unwrap_or(1),
            created_at,
            modified_at,
        }),
        VREG => {
            // If filesystem (e.g., ExFAT or network FS) omitted size or fileid, fall back cleanly.
            let (Some(logical), Some(physical), Some(ino), Some(links), Some(flags), Some(mtime)) = (
                data_size,
                alloc_size,
                inode,
                hardlink_count,
                flags,
                modified_at,
            ) else {
                return fallback::metadata_to_entry(&dir.join(&name_os), name_os).ok();
            };
            Some(RawDirEntry {
                name_os,
                name_display,
                is_dir: false,
                is_file: true,
                is_symlink: false,
                is_dataless: flags & SF_DATALESS != 0,
                logical_bytes: logical,
                physical_bytes: physical,
                dev,
                inode: ino,
                hardlink_count: links,
                created_at,
                modified_at: Some(mtime),
            })
        }
        VLNK => {
            // Symlinks don't carry ATTR_FILE_* in getattrlistbulk; use symlink_metadata for parity.
            fallback::metadata_to_entry(&dir.join(&name_os), name_os).ok()
        }
        _ => Some(RawDirEntry {
            name_os,
            name_display,
            is_dir: false,
            is_file: false,
            is_symlink: false,
            is_dataless: false,
            logical_bytes: 0,
            physical_bytes: 0,
            dev,
            inode: inode.unwrap_or(0),
            hardlink_count: hardlink_count.unwrap_or(1),
            created_at,
            modified_at,
        }),
    }
}

#[inline]
fn read_u32_ne(buf: &[u8], offset: usize) -> Option<u32> {
    let slice = buf.get(offset..offset + 4)?;
    let arr: [u8; 4] = slice.try_into().ok()?;
    Some(u32::from_ne_bytes(arr))
}

#[inline]
fn read_u32_advance(buf: &[u8], pos: &mut usize) -> Option<u32> {
    let v = read_u32_ne(buf, *pos)?;
    *pos += 4;
    Some(v)
}

#[inline]
fn read_i32_advance(buf: &[u8], pos: &mut usize) -> Option<i32> {
    let slice = buf.get(*pos..*pos + 4)?;
    let arr: [u8; 4] = slice.try_into().ok()?;
    *pos += 4;
    Some(i32::from_ne_bytes(arr))
}

#[inline]
fn read_u64_advance(buf: &[u8], pos: &mut usize) -> Option<u64> {
    let slice = buf.get(*pos..*pos + 8)?;
    let arr: [u8; 8] = slice.try_into().ok()?;
    *pos += 8;
    Some(u64::from_ne_bytes(arr))
}

#[inline]
fn read_i64_advance(buf: &[u8], pos: &mut usize) -> Option<i64> {
    let slice = buf.get(*pos..*pos + 8)?;
    let arr: [u8; 8] = slice.try_into().ok()?;
    *pos += 8;
    Some(i64::from_ne_bytes(arr))
}

#[inline]
fn read_timespec_advance(buf: &[u8], pos: &mut usize) -> Option<(i64, u32)> {
    let size = std::mem::size_of::<libc::timespec>();
    let end = pos.checked_add(size)?;
    if end > buf.len() {
        return None;
    }
    let ts: libc::timespec =
        unsafe { std::ptr::read_unaligned(buf.as_ptr().add(*pos) as *const libc::timespec) };
    *pos = end;
    let nsec = if (0..1_000_000_000).contains(&ts.tv_nsec) {
        ts.tv_nsec as u32
    } else {
        0
    };
    Some((ts.tv_sec as i64, nsec))
}
