use anyhow::{Context, anyhow};
use chrono::Utc;
use cleantree_protocol::{EjectReadiness, MemoryPressureInfo, MemoryPressureLevel, OpenFileLock};
use std::{
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::Mutex,
    time::{Duration, Instant},
};

pub fn read_memory_pressure() -> anyhow::Result<MemoryPressureInfo> {
    static CACHE: Mutex<Option<(Instant, MemoryPressureInfo)>> = Mutex::new(None);
    let mut cache = CACHE.lock().unwrap();
    if let Some((sampled, info)) = cache.as_ref()
        && sampled.elapsed() < Duration::from_secs(5)
    {
        return Ok(info.clone());
    }

    let sample = sample_memory()?;
    *cache = Some((Instant::now(), sample.clone()));
    Ok(sample)
}

fn sample_memory() -> anyhow::Result<MemoryPressureInfo> {
    let sysctl = command_output("/usr/sbin/sysctl", &["-n", "hw.memsize", "vm.swapusage"])?;
    let (memory, swap) = sysctl
        .split_once('\n')
        .context("sysctl returned no swap data")?;
    let vm_stat = command_output("/usr/bin/vm_stat", &[])?;
    parse_memory(memory.trim().parse()?, swap, &vm_stat)
}

fn command_output(program: &str, args: &[&str]) -> anyhow::Result<String> {
    let output = Command::new(program)
        .args(args)
        .env("LC_ALL", "C")
        .output()
        .with_context(|| format!("Running {program}"))?;
    anyhow::ensure!(
        output.status.success(),
        "{program} exited with {}",
        output.status
    );
    Ok(String::from_utf8(output.stdout)?)
}

fn parse_memory(total: u64, swap: &str, vm_stat: &str) -> anyhow::Result<MemoryPressureInfo> {
    anyhow::ensure!(total > 0, "Invalid system memory size");
    let (_, header) = vm_stat
        .split_once("page size of ")
        .context("Missing vm_stat page size")?;
    let page_size: u64 = header
        .split_whitespace()
        .next()
        .context("Missing page size value")?
        .parse()?;
    let pages = |name: &str| -> anyhow::Result<u64> {
        let value = vm_stat
            .lines()
            .filter_map(|line| line.split_once(':'))
            .find_map(|(key, value)| (key == name).then_some(value))
            .with_context(|| format!("Missing vm_stat field {name}"))?;
        let count: u64 = value.trim().trim_end_matches('.').parse()?;
        Ok(count.saturating_mul(page_size))
    };
    let wired_bytes = pages("Pages wired down")?;
    let compressed_bytes = pages("Pages occupied by compressor")?;
    let used = pages("Pages active")?
        .saturating_add(wired_bytes)
        .saturating_add(compressed_bytes);
    let free = pages("Pages free")?
        .saturating_add(pages("Pages inactive")?)
        .saturating_add(pages("Pages speculative").unwrap_or(0));
    let free_percent = free as f64 / total as f64;
    let pressure_level = if free_percent < 0.05 {
        MemoryPressureLevel::Critical
    } else if free_percent < 0.15 {
        MemoryPressureLevel::Warning
    } else {
        MemoryPressureLevel::Nominal
    };

    Ok(MemoryPressureInfo {
        total_ram_bytes: total,
        used_ram_bytes: used.min(total),
        free_ram_bytes: free.min(total),
        wired_bytes,
        compressed_bytes,
        swap_used_bytes: swap_bytes(swap, "used")?,
        swap_total_bytes: swap_bytes(swap, "total")?,
        pressure_level,
        sampled_at: Utc::now().to_rfc3339(),
    })
}

fn swap_bytes(output: &str, key: &str) -> anyhow::Result<u64> {
    let (_, rest) = output
        .split_once(&format!("{key} ="))
        .with_context(|| format!("Missing swap {key}"))?;
    let value = rest
        .split_whitespace()
        .next()
        .context("Missing swap value")?;
    let suffix = value.chars().last().context("Empty swap value")?;
    let unit = match suffix {
        'B' => 1,
        'K' => 1024,
        'M' => 1024 * 1024,
        'G' => 1024 * 1024 * 1024,
        _ => return Err(anyhow!("Unknown swap size unit: {suffix}")),
    };
    Ok((value[..value.len() - 1].parse::<f64>()? * f64::from(unit)) as u64)
}

pub async fn find_open_locks(mount_point: &Path) -> Vec<OpenFileLock> {
    check_open_locks(mount_point).await.entries
}

struct LockCheck {
    entries: Vec<OpenFileLock>,
    incomplete: Option<String>,
}

fn is_exact_mount_point(path: &Path) -> bool {
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        let Ok(c_path) = std::ffi::CString::new(path.as_os_str().as_bytes()) else {
            return false;
        };
        let mut st: libc::statfs = unsafe { std::mem::zeroed() };
        if unsafe { libc::statfs(c_path.as_ptr(), &mut st) } != 0 {
            return false;
        }
        let mnt_on = unsafe { std::ffi::CStr::from_ptr(st.f_mntonname.as_ptr()) };
        let mnt_path = Path::new(std::ffi::OsStr::from_bytes(mnt_on.to_bytes()));
        normalized_path(mnt_path) == normalized_path(path)
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        false
    }
}

async fn check_open_locks(mount_point: &Path) -> LockCheck {
    let exact_mount = is_exact_mount_point(mount_point);
    let mut cmd = tokio::process::Command::new("/usr/sbin/lsof");
    if exact_mount {
        cmd.args(["-F0pcnLfa", "+f", "--"]);
    } else {
        cmd.args(["-F0pcnLfa", "+D"]);
    }
    let output = tokio::time::timeout(
        Duration::from_secs(3),
        cmd.arg(mount_point)
            .env("LC_ALL", "C")
            .stdin(Stdio::null())
            .kill_on_drop(true)
            .output(),
    )
    .await;
    match output {
        Ok(Ok(output)) => {
            // lsof exits 1 with no diagnostics when it finds no matching open files.
            let complete = output.stderr.is_empty()
                && (output.status.success()
                    || (output.status.code() == Some(1) && output.stdout.is_empty()));
            LockCheck {
                entries: parse_lsof(&output.stdout),
                incomplete: (!complete).then(|| {
                    "Open-file inspection was incomplete (lsof reported a warning or error).".into()
                }),
            }
        }
        failure => LockCheck {
            entries: Vec::new(),
            incomplete: Some(match failure {
                Err(_) => "Open-file inspection timed out.".into(),
                Ok(Err(error)) => format!("Open-file inspection is unavailable: {error}."),
                _ => unreachable!(),
            }),
        },
    }
}

fn parse_lsof(output: &[u8]) -> Vec<OpenFileLock> {
    use std::os::unix::ffi::OsStrExt;
    let mut locks = Vec::new();
    let mut pid = None;
    let mut process = String::new();
    let mut user = String::new();
    let mut mode = String::new();
    for field in output.split(|byte| *byte == 0) {
        let field = field.strip_prefix(b"\n").unwrap_or(field);
        let Some((&tag, data)) = field.split_first() else {
            continue;
        };
        match tag {
            b'p' => {
                pid = String::from_utf8_lossy(data).parse::<u32>().ok();
                process.clear();
                user.clear();
                mode.clear();
            }
            b'c' => process = String::from_utf8_lossy(data).into_owned(),
            b'L' => user = String::from_utf8_lossy(data).into_owned(),
            b'f' => mode.clear(),
            b'a' => mode = String::from_utf8_lossy(data).into_owned(),
            b'n' => {
                if let Some(pid) = pid {
                    locks.push(OpenFileLock {
                        pid,
                        process_name: process.clone(),
                        user: user.clone(),
                        path: PathBuf::from(std::ffi::OsStr::from_bytes(data)),
                        fd_mode: mode.clone(),
                    });
                }
            }
            _ => {}
        }
    }
    locks
}

pub(crate) fn paths_overlap(a: &Path, b: &Path) -> bool {
    a.starts_with(b) || b.starts_with(a)
}

pub(crate) fn normalized_path(path: &Path) -> PathBuf {
    path.canonicalize()
        .or_else(|_| std::path::absolute(path))
        .unwrap_or_else(|_| path.to_path_buf())
}

/// Inspect readiness without cancelling jobs, releasing watchers, or checkpointing the database.
pub async fn check_eject(mount_point: PathBuf, db_path: PathBuf) -> EjectReadiness {
    inspect_eject(mount_point, db_path, false, 0, Vec::new()).await
}

pub(crate) async fn inspect_eject(
    mount_point: PathBuf,
    db_path: PathBuf,
    daemon_released: bool,
    active_jobs_cancelled: u32,
    mut issues: Vec<String>,
) -> EjectReadiness {
    use cleantree_protocol::TravelSyncState;
    let mount = normalized_path(&mount_point);
    let project_mount = mount.clone();
    let parked = tokio::task::spawn_blocking(move || -> anyhow::Result<_> {
        Ok(crate::core::offload::list_parked_projects_read_only(&db_path)?
            .into_iter()
            .filter(|project| normalized_path(&project.volume_mount) == project_mount)
            .filter(|project| project.travel_policy != cleantree_protocol::TravelPolicy::Off)
            .filter(|project| {
                matches!(
                    project.travel_sync_state,
                    TravelSyncState::LocalAhead { .. }
                        | TravelSyncState::ExternalAhead { .. }
                        | TravelSyncState::Diverged { .. }
                        | TravelSyncState::DirtyExternal
                )
            })
            .map(|project| project.name)
            .collect())
    });
    let locks = check_open_locks(&mount).await;
    if let Some(reason) = locks.incomplete {
        issues.push(reason);
    }
    let dirty_travel_mirrors = match parked.await {
        Ok(Ok(mirrors)) => mirrors,
        result => {
            let reason = match result {
                Ok(Err(error)) => error.to_string(),
                Err(error) => error.to_string(),
                Ok(Ok(_)) => unreachable!(),
            };
            issues.push(format!("Travel mirror status is unavailable: {reason}."));
            Vec::new()
        }
    };
    if !dirty_travel_mirrors.is_empty() {
        issues.push(format!(
            "{} travel mirror(s) require attention.",
            dirty_travel_mirrors.len()
        ));
    }
    if !locks.entries.is_empty() {
        issues.push(format!("{} open file lock(s) found.", locks.entries.len()));
    }
    if !daemon_released {
        issues.push("Daemon jobs and watches have not been released for this check.".into());
    }
    let safe_to_eject = issues.is_empty();
    let summary = if safe_to_eject {
        "Daemon resources released. No open file locks or pending travel changes were found.".into()
    } else {
        issues.join(" ")
    };
    EjectReadiness {
        volume_name: mount_point
            .file_name()
            .unwrap_or(mount_point.as_os_str())
            .to_string_lossy()
            .into_owned(),
        mount_point,
        daemon_released,
        blocking_processes: locks.entries,
        dirty_travel_mirrors,
        active_jobs_cancelled,
        safe_to_eject,
        summary,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_vm_stat_page_size_and_swap_units() -> anyhow::Result<()> {
        let vm_stat = "Mach Virtual Memory Statistics: (page size of 16384 bytes)\n\
            Pages free: 10.\nPages inactive: 20.\nPages speculative: 0.\nPages active: 40.\n\
            Pages wired down: 20.\nPages occupied by compressor: 10.\n";
        let swap = "total = 2.00G  used = 128.00M  free = 1920.00M";
        let info = parse_memory(100 * 16384, swap, vm_stat)?;
        assert_eq!(info.used_ram_bytes, 70 * 16384);
        assert_eq!(info.free_ram_bytes, 30 * 16384);
        assert_eq!(info.wired_bytes, 20 * 16384);
        assert_eq!(info.compressed_bytes, 10 * 16384);
        assert_eq!(info.swap_total_bytes, 2 * 1024 * 1024 * 1024);
        assert_eq!(info.swap_used_bytes, 128 * 1024 * 1024);
        assert_eq!(info.pressure_level, MemoryPressureLevel::Nominal);
        assert_eq!(
            parse_memory(300 * 16384, swap, vm_stat)?.pressure_level,
            MemoryPressureLevel::Warning
        );
        assert_eq!(
            parse_memory(1000 * 16384, swap, vm_stat)?.pressure_level,
            MemoryPressureLevel::Critical
        );
        Ok(())
    }

    #[test]
    fn parses_lsof_records_and_preserves_newlines_in_paths() {
        let files = parse_lsof(
            b"p10\0cFinder\0Lme\0\nf1\0ar\0n/a\nfile\0\nf2\0aw\0n/b\0\np20\0cgit\0\nfcwd\0n/c\0\n",
        );
        assert_eq!(files.len(), 3);
        assert_eq!(files[0].path, Path::new("/a\nfile"));
        assert_eq!(files[0].fd_mode, "r");
        assert_eq!(files[1].fd_mode, "w");
        assert_eq!(files[2].pid, 20);
        assert!(files[2].user.is_empty());
        assert!(files[2].fd_mode.is_empty());
    }
}
