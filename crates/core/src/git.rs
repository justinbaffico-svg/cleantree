//! Git repository / worktree discovery, safety verdicts, and the ForkIt clone workflow.
//!
//! All Git access shells out to `/usr/bin/git` with argv arrays (never a shell),
//! `GIT_TERMINAL_PROMPT=0`, `GIT_OPTIONAL_LOCKS=0` (so read-only inspection never takes
//! index locks), `--` before positional URLs/paths, and a bounded timeout.

use crate::drive_planner::{nearest_existing_ancestor, probe_volume};
use crate::scanner::walk;
use crate::{CoreError, Result};
use cleantree_protocol::{
    FileSystemType, ForkItRequest, ForkItResult, GitApplyGitignoreResult, GitDiscoverReport,
    GitDiscoverRequest, GitHygieneRecommendation, HandoffCommands, ParkedProject, RepoFamily,
    TravelPolicy, TravelSyncRequest, TravelSyncState, WorkerProfile, WorktreeInfo, WorktreeVerdict,
};
use rayon::prelude::*;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::OsStr;
use std::io::{Read, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};

// ---------------------------------------------------------------------------
// Safe process execution
// ---------------------------------------------------------------------------

/// Captured output of a bounded child process.
#[derive(Debug, Clone)]
pub struct CmdOutput {
    pub success: bool,
    pub code: Option<i32>,
    pub stdout: String,
    pub stderr: String,
}

/// Default timeout for quick Git inspection commands.
pub const GIT_TIMEOUT: Duration = Duration::from_secs(60);
/// Timeout for clones and fetches.
pub const GIT_NETWORK_TIMEOUT: Duration = Duration::from_secs(30 * 60);

/// Path to the Git binary (`/usr/bin/git`, falling back to `git` on PATH).
pub fn git_bin() -> &'static str {
    if Path::new("/usr/bin/git").exists() {
        "/usr/bin/git"
    } else {
        "git"
    }
}

/// Path to the GitHub CLI if installed.
pub fn gh_bin() -> Option<PathBuf> {
    for p in ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"] {
        if Path::new(p).exists() {
            return Some(PathBuf::from(p));
        }
    }
    let path = std::env::var_os("PATH")?;
    std::env::split_paths(&path)
        .map(|d| d.join("gh"))
        .find(|p| p.is_file())
}

/// Run a program with an argv array (no shell), null stdin, captured output, and a
/// hard timeout (the child is killed when it expires).
pub fn run_command<S: AsRef<OsStr>>(
    program: impl AsRef<OsStr>,
    args: &[S],
    cwd: Option<&Path>,
    envs: &[(&str, &str)],
    timeout: Duration,
) -> Result<CmdOutput> {
    let mut cmd = Command::new(program.as_ref());
    cmd.args(args)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .env("GIT_TERMINAL_PROMPT", "0")
        .env("GIT_OPTIONAL_LOCKS", "0")
        .env("GH_PROMPT_DISABLED", "1")
        .env("GIT_LFS_SKIP_SMUDGE", "1")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .env("GIT_CONFIG_COUNT", "5")
        .env("GIT_CONFIG_KEY_0", "core.fsmonitor")
        .env("GIT_CONFIG_VALUE_0", "false")
        .env("GIT_CONFIG_KEY_1", "core.hooksPath")
        .env("GIT_CONFIG_VALUE_1", "/dev/null")
        .env("GIT_CONFIG_KEY_2", "protocol.ext.allow")
        .env("GIT_CONFIG_VALUE_2", "never")
        .env("GIT_CONFIG_KEY_3", "protocol.fd.allow")
        .env("GIT_CONFIG_VALUE_3", "never")
        .env("GIT_CONFIG_KEY_4", "credential.helper")
        .env("GIT_CONFIG_VALUE_4", "");
    if std::env::var_os("GIT_SSH_COMMAND").is_none() {
        cmd.env("GIT_SSH_COMMAND", "ssh -o BatchMode=yes");
    }
    if let Some(d) = cwd {
        cmd.current_dir(d);
    }
    for (k, v) in envs {
        cmd.env(k, v);
    }
    let mut child = cmd.spawn().map_err(|e| {
        CoreError::Other(format!(
            "failed to start {}: {e}",
            program.as_ref().to_string_lossy()
        ))
    })?;
    let result = capture_output(&mut child, timeout);
    if result.is_err() {
        let _ = child.kill();
        let _ = child.wait();
    }
    match result {
        Err(err) if err.kind() == std::io::ErrorKind::TimedOut => Err(CoreError::Other(format!(
            "{} timed out after {}s",
            program.as_ref().to_string_lossy(),
            timeout.as_secs()
        ))),
        other => Ok(other?),
    }
}

// Drain both pipes on the calling thread. poll wakes on data or EOF, avoiding
// two reader threads and a fixed sleep for every short-lived git command.
fn capture_output(
    child: &mut std::process::Child,
    timeout: Duration,
) -> std::io::Result<CmdOutput> {
    let start = Instant::now();
    let mut stdout = child.stdout.take().expect("piped stdout");
    let mut stderr = child.stderr.take().expect("piped stderr");
    let pipe = |fd| libc::pollfd {
        fd,
        events: libc::POLLIN,
        revents: 0,
    };
    let mut pipes = [pipe(stdout.as_raw_fd()), pipe(stderr.as_raw_fd())];
    let mut output = [Vec::new(), Vec::new()];
    let mut buf = [0u8; 8192];
    let mut backoff = [50, 150, 500, 2000].into_iter();
    let status = loop {
        let remaining = timeout.saturating_sub(start.elapsed());
        if remaining.is_zero() {
            return Err(std::io::ErrorKind::TimedOut.into());
        }
        if pipes.iter().all(|p| p.fd < 0) {
            if let Some(status) = child.try_wait()? {
                break status;
            }
            // A process may close both pipes before exiting.
            std::thread::sleep(
                remaining.min(Duration::from_micros(backoff.next().unwrap_or(5000))),
            );
            continue;
        }
        let millis = remaining.as_millis().clamp(1, i32::MAX as u128) as i32;
        // SAFETY: both descriptors remain owned above, and poll receives
        // exactly the length of the initialized, exclusively borrowed array.
        if unsafe { libc::poll(pipes.as_mut_ptr(), pipes.len() as _, millis) } < 0 {
            let err = std::io::Error::last_os_error();
            if err.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return Err(err);
        }
        for (i, p) in pipes.iter_mut().enumerate() {
            if p.revents == 0 {
                continue;
            }
            let read = if i == 0 {
                stdout.read(&mut buf)
            } else {
                stderr.read(&mut buf)
            };
            match read {
                Ok(0) => p.fd = -1,
                Ok(n) => output[i].extend_from_slice(&buf[..n]),
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
        }
    };
    Ok(CmdOutput {
        success: status.success(),
        code: status.code(),
        stdout: String::from_utf8_lossy(&output[0]).into_owned(),
        stderr: String::from_utf8_lossy(&output[1]).into_owned(),
    })
}

/// `git -C <dir> <args...>` returning trimmed stdout, or `CoreError::Git` on failure.
pub fn run_git<S: AsRef<OsStr>>(dir: &Path, args: &[S]) -> Result<String> {
    run_git_timeout(dir, args, GIT_TIMEOUT)
}

pub fn run_git_timeout<S: AsRef<OsStr>>(
    dir: &Path,
    args: &[S],
    timeout: Duration,
) -> Result<String> {
    let mut full: Vec<&OsStr> = vec![OsStr::new("-C"), dir.as_os_str()];
    full.extend(args.iter().map(|a| a.as_ref()));
    let out = run_command(git_bin(), &full, None, &[], timeout)?;
    if !out.success {
        let argv: Vec<String> = args
            .iter()
            .map(|a| a.as_ref().to_string_lossy().into_owned())
            .collect();
        return Err(CoreError::Git(format!(
            "git {} failed: {}",
            argv.join(" "),
            out.stderr.trim()
        )));
    }
    Ok(out.stdout.trim_end().to_string())
}

fn git_opt<S: AsRef<OsStr>>(dir: &Path, args: &[S]) -> Option<String> {
    run_git(dir, args).ok().filter(|s| !s.is_empty())
}

/// POSIX single-quote a string for copyable shell snippets.
pub fn shell_quote(s: &str) -> String {
    if !s.is_empty()
        && s.chars()
            .all(|c| c.is_ascii_alphanumeric() || "/._-+=:@%,".contains(c))
    {
        return s.to_string();
    }
    format!("'{}'", s.replace('\'', "'\\''"))
}

fn q(p: &Path) -> String {
    shell_quote(&p.display().to_string())
}

// ---------------------------------------------------------------------------
// Small git helpers used across modules
// ---------------------------------------------------------------------------

/// Number of uncommitted entries (staged, unstaged, untracked) or `None` if not a repo.
pub fn uncommitted_count(dir: &Path) -> Option<u32> {
    let out = run_git(dir, &["status", "--porcelain=v2"]).ok()?;
    Some(
        out.lines()
            .filter(|l| !l.starts_with('#') && !l.is_empty())
            .count() as u32,
    )
}

/// Current branch name, or `None` when detached / not a repo.
pub fn current_branch(dir: &Path) -> Option<String> {
    git_opt(dir, &["symbolic-ref", "--short", "-q", "HEAD"])
}

/// Main worktree directory for any (linked) worktree.
pub fn main_worktree_of(dir: &Path) -> Option<PathBuf> {
    let out = run_git(dir, &["worktree", "list", "--porcelain"]).ok()?;
    parse_worktree_list(&out)
        .into_iter()
        .find(|e| !e.bare)
        .map(|e| e.path)
}

/// Positively verify via `git worktree list --porcelain` that `worktree_dir` is a
/// registered, unlocked, non-main linked worktree, returning its main repo path.
pub fn verify_linked_worktree_for_prune(worktree_dir: &Path) -> Result<PathBuf> {
    let canon_target = std::fs::canonicalize(worktree_dir)?;
    let out = run_git(worktree_dir, &["worktree", "list", "--porcelain"]).map_err(|e| {
        CoreError::SafetyBlocked(format!(
            "Could not verify worktree registration for {}: {e}",
            worktree_dir.display()
        ))
    })?;
    let entries = parse_worktree_list(&out);
    let main_path = entries
        .iter()
        .find(|e| !e.bare)
        .map(|e| e.path.clone())
        .ok_or_else(|| {
            CoreError::SafetyBlocked(format!(
                "No main worktree found in git registry for {}",
                worktree_dir.display()
            ))
        })?;
    let canon_main = std::fs::canonicalize(&main_path).unwrap_or_else(|_| main_path.clone());
    if canon_target == canon_main {
        return Err(CoreError::SafetyBlocked(format!(
            "{} is the main worktree checkout and cannot be pruned",
            worktree_dir.display()
        )));
    }
    let matched = entries
        .iter()
        .filter(|e| !e.bare)
        .find(|e| {
            std::fs::canonicalize(&e.path).unwrap_or_else(|_| e.path.clone()) == canon_target
        })
        .ok_or_else(|| {
            CoreError::SafetyBlocked(format!(
                "{} is not registered in `git worktree list` (could be a standalone repo or submodule)",
                worktree_dir.display()
            ))
        })?;
    if matched.locked {
        return Err(CoreError::SafetyBlocked(format!(
            "Worktree {} is locked (`git worktree unlock` first)",
            worktree_dir.display()
        )));
    }
    Ok(main_path)
}

/// Commits reachable from HEAD but from no branch and no remote (lost if a detached
/// worktree is removed).
pub fn orphaned_commit_count(dir: &Path) -> Option<u32> {
    git_opt(
        dir,
        &[
            "rev-list",
            "--count",
            "HEAD",
            "--not",
            "--branches",
            "--remotes",
        ],
    )?
    .parse()
    .ok()
}

/// Commits on HEAD not present on any remote-tracking ref (`None` if the repo has no remotes).
pub fn unpushed_commit_count(dir: &Path) -> Option<u32> {
    git_opt(dir, &["remote"])?;
    git_opt(dir, &["rev-list", "--count", "HEAD", "--not", "--remotes"])?
        .parse()
        .ok()
}

// ---------------------------------------------------------------------------
// Discovery
// ---------------------------------------------------------------------------

fn home() -> Option<PathBuf> {
    std::env::var_os("HOME").map(PathBuf::from)
}

/// Existing default roots: ~/Personal, ~/Projects, ~/Developer, ~/.t3/worktrees, ~/.claude,
/// ~/.codex, ~/.cursor/worktrees, plus real (non-symlink) volumes under /Volumes.
pub fn default_discovery_roots() -> Vec<PathBuf> {
    let mut roots = Vec::new();
    if let Some(h) = home() {
        for sub in [
            "Personal",
            "Projects",
            "Developer",
            ".t3/worktrees",
            ".claude",
            ".codex",
            ".cursor/worktrees",
        ] {
            let p = h.join(sub);
            if !crate::has_symlink_component(&p)
                && std::fs::symlink_metadata(&p)
                    .map(|m| m.is_dir())
                    .unwrap_or(false)
            {
                roots.push(p);
            }
        }
    }
    if let Ok(rd) = std::fs::read_dir("/Volumes") {
        let mut vols: Vec<PathBuf> = rd
            .filter_map(|e| e.ok())
            .filter(|e| {
                e.file_type()
                    .map(|t| t.is_dir() && !t.is_symlink())
                    .unwrap_or(false)
            })
            .map(|e| e.path())
            .collect();
        vols.sort();
        roots.extend(vols);
    }
    roots
}

const SKIP_DIRS: &[&str] = &[
    "node_modules",
    "target",
    ".venv",
    "venv",
    ".next",
    "DerivedData",
    ".Trash",
    ".Trashes",
    ".cache",
    ".npm",
    ".cargo",
    ".rustup",
    "Pods",
    ".build",
    ".gradle",
    ".Spotlight-V100",
    ".fseventsd",
    ".DocumentRevisions-V100",
    ".TemporaryItems",
    "__pycache__",
    "Library",
    "Pictures",
    "Movies",
    "Music",
    "Applications",
    "miniconda3",
    "anaconda3",
    ".nvm",
    ".pyenv",
    ".local",
    ".docker",
    ".orbstack",
    "OrbStack",
    "Virtual Machines.localized",
    "Parallels",
];

const DISCOVERY_MAX_DEPTH: usize = 6;

/// Roots and depth budgets shared by discovery and daemon eject protection.
pub fn discovery_roots(requested: &[PathBuf]) -> BTreeMap<PathBuf, usize> {
    discovery_plan(requested, home(), default_discovery_roots)
}

fn discovery_plan(
    requested: &[PathBuf],
    home: Option<PathBuf>,
    defaults: impl FnOnce() -> Vec<PathBuf>,
) -> BTreeMap<PathBuf, usize> {
    let automatic = requested.is_empty()
        || matches!(requested, [r] if
        !crate::has_symlink_component(r) && home.as_ref().is_some_and(|h| r == h || canon(r) == canon(h)));
    let mut plan = BTreeMap::new();
    if automatic {
        if let Some(home) = home
            && !crate::has_symlink_component(&home)
            && let Ok(children) = std::fs::read_dir(home)
        {
            // Direct children plus their children = depth two relative to HOME.
            for entry in children.flatten() {
                let name = entry.file_name();
                if name != ".git"
                    && !SKIP_DIRS.contains(&name.to_string_lossy().as_ref())
                    && entry.file_type().is_ok_and(|t| t.is_dir())
                {
                    plan.insert(canon(&entry.path()), 1);
                }
            }
        }
        for root in defaults() {
            plan.insert(canon(&root), DISCOVERY_MAX_DEPTH);
        }
    } else {
        for root in requested {
            if !crate::has_symlink_component(root) {
                plan.insert(canon(root), DISCOVERY_MAX_DEPTH);
            }
        }
    }
    plan
}

fn find_repo_dirs(root: &Path, max_depth: usize) -> Vec<PathBuf> {
    let Ok(meta) = root.symlink_metadata() else {
        return Vec::new();
    };
    if !meta.is_dir() || root.file_name().is_some_and(|name| name == ".git") {
        return Vec::new();
    }
    let dev = meta.dev();
    // Discovery only needs d_type and a marker probe, not file sizes.
    walk::map_tree(
        (root.to_owned(), max_depth),
        |(dir, remaining), children| {
            if !dir
                .symlink_metadata()
                .is_ok_and(|m| m.is_dir() && m.dev() == dev)
            {
                return None;
            }
            if dir
                .join(".git")
                .symlink_metadata()
                .is_ok_and(|m| m.is_dir() || m.is_file())
            {
                return Some(dir);
            }
            if remaining > 0
                && let Ok(entries) = std::fs::read_dir(&dir)
            {
                for entry in entries.flatten() {
                    if entry.file_type().is_ok_and(|ft| ft.is_dir()) {
                        let name = entry.file_name();
                        if name != ".git" && !SKIP_DIRS.contains(&name.to_string_lossy().as_ref()) {
                            children.push((entry.path(), remaining - 1));
                        }
                    }
                }
            }
            None
        },
    )
    .into_iter()
    .filter_map(|(_, path)| path)
    .collect()
}

#[derive(Debug, Clone, Default)]
struct WtEntry {
    path: PathBuf,
    head: Option<String>,
    branch: Option<String>,
    bare: bool,
    prunable: bool,
    locked: bool,
}

fn parse_worktree_list(s: &str) -> Vec<WtEntry> {
    let mut out = Vec::new();
    let mut cur: Option<WtEntry> = None;
    for line in s.lines() {
        if let Some(p) = line.strip_prefix("worktree ") {
            if let Some(c) = cur.take() {
                out.push(c);
            }
            cur = Some(WtEntry {
                path: PathBuf::from(p),
                ..Default::default()
            });
        } else if let Some(c) = cur.as_mut() {
            if let Some(h) = line.strip_prefix("HEAD ") {
                c.head = Some(h.to_string());
            } else if let Some(b) = line.strip_prefix("branch ") {
                c.branch = Some(b.strip_prefix("refs/heads/").unwrap_or(b).to_string());
            } else if line == "bare" {
                c.bare = true;
            } else if line.starts_with("prunable") {
                c.prunable = true;
            } else if line == "locked" || line.starts_with("locked ") {
                c.locked = true;
            }
        }
    }
    if let Some(c) = cur {
        out.push(c);
    }
    out
}

#[derive(Debug, Default)]
struct StatusV2 {
    head: Option<String>,
    oid: Option<String>,
    upstream: Option<String>,
    ahead: u32,
    behind: u32,
    changes: u32,
}

fn parse_status_v2(s: &str) -> StatusV2 {
    let mut st = StatusV2::default();
    for line in s.lines() {
        if let Some(v) = line.strip_prefix("# branch.oid ") {
            if v != "(initial)" {
                st.oid = Some(v.to_string());
            }
        } else if let Some(v) = line.strip_prefix("# branch.head ") {
            if v != "(detached)" {
                st.head = Some(v.to_string());
            }
        } else if let Some(v) = line.strip_prefix("# branch.upstream ") {
            st.upstream = Some(v.to_string());
        } else if let Some(v) = line.strip_prefix("# branch.ab ") {
            for part in v.split_whitespace() {
                if let Some(n) = part.strip_prefix('+') {
                    st.ahead = n.parse().unwrap_or(0);
                } else if let Some(n) = part.strip_prefix('-') {
                    st.behind = n.parse().unwrap_or(0);
                }
            }
        } else if !line.starts_with('#') && !line.is_empty() {
            st.changes += 1;
        }
    }
    st
}

/// Normalize a remote URL into `host/owner/repo` (lowercased host, no scheme, user, or `.git`).
pub fn normalize_remote_url(url: &str) -> String {
    let mut s = url.trim().to_string();
    for scheme in ["https://", "http://", "ssh://", "git://", "file://"] {
        if let Some(rest) = s.strip_prefix(scheme) {
            s = rest.to_string();
            break;
        }
    }
    // Strip credentials / ssh user.
    if let Some(at) = s.find('@') {
        let slash = s.find('/').unwrap_or(usize::MAX);
        if at < slash {
            s = s[at + 1..].to_string();
        }
    }
    // scp-like host:path
    if let Some(colon) = s.find(':') {
        let slash = s.find('/').unwrap_or(usize::MAX);
        if colon < slash {
            let (host, path) = s.split_at(colon);
            let path = &path[1..];
            // ssh://host:22/path – drop the numeric port.
            let path = if path.chars().take_while(|c| c.is_ascii_digit()).count() > 0 {
                path.trim_start_matches(|c: char| c.is_ascii_digit())
                    .trim_start_matches('/')
            } else {
                path
            };
            s = format!("{host}/{path}");
        }
    }
    let s = s
        .trim_end_matches('/')
        .trim_end_matches(".git")
        .trim_end_matches('/');
    match s.split_once('/') {
        Some((host, rest)) => format!(
            "{}/{}",
            host.to_ascii_lowercase(),
            rest.to_ascii_lowercase()
        ),
        None => s.to_ascii_lowercase(),
    }
}

/// Infer an AI-agent source from worktree path or branch markers.
pub fn detect_agent_source(path: &Path, branch: Option<&str>) -> Option<String> {
    let p = path.to_string_lossy();
    let markers = [
        ("/.t3/worktrees/", "t3"),
        ("/.claude/worktrees/", "claude"),
        ("/.claude/", "claude"),
        ("/.codex/", "codex"),
        ("/.cursor/worktrees/", "cursor"),
        ("/.cursor/", "cursor"),
    ];
    for (m, src) in markers {
        if p.contains(m) {
            return Some(src.to_string());
        }
    }
    if let Some(b) = branch {
        for (prefix, src) in [
            ("t3/", "t3"),
            ("claude/", "claude"),
            ("codex/", "codex"),
            ("cursor/", "cursor"),
        ] {
            if b.starts_with(prefix) {
                return Some(src.to_string());
            }
        }
    }
    None
}

#[derive(Default)]
struct SizeInfo {
    logical: u64,
    physical: u64,
    regenerable: u64,
    last_modified: Option<(i64, u32)>,
}

impl SizeInfo {
    fn add_blocks(&mut self, bytes: u64, cache: bool) {
        self.physical = self.physical.saturating_add(bytes);
        if cache {
            self.regenerable = self.regenerable.saturating_add(bytes);
        }
    }
}

fn measure_worktree(root: &Path, exclude: &HashSet<PathBuf>) -> SizeInfo {
    let Ok(meta) = root.symlink_metadata() else {
        return SizeInfo::default();
    };
    if !meta.is_dir() {
        return SizeInfo::default();
    }
    let dev = meta.dev();
    let results = walk::map_tree(
        (root.to_owned(), false, false),
        |(dir, inside_cache, in_git), children| {
            let mut size = SizeInfo::default();
            let mut links = Vec::new();
            let entries = walk::children(&dir, dev);
            let nested = dir != root && !inside_cache;
            if nested
                && dir.file_name().is_some_and(|n| n != ".git")
                && entries.iter().any(|e| e.name_os == ".git")
            {
                // Nested repositories are accounted for separately.
                return (size, links);
            }
            let cache = inside_cache || (nested && crate::offload::is_regenerable_dir(&dir));
            for entry in entries {
                let git = in_git || (dir == root && entry.name_os == ".git");
                if entry.is_dir {
                    let path = dir.join(entry.name_os);
                    if cache || !exclude.contains(&path) {
                        children.push((path, cache, git));
                    }
                    continue;
                }
                size.logical = size.logical.saturating_add(entry.logical_bytes);
                if entry.hardlink_count > 1 {
                    links.push((
                        dir.join(entry.name_os),
                        (entry.dev, entry.inode),
                        entry.physical_bytes,
                        cache,
                    ));
                } else {
                    size.add_blocks(entry.physical_bytes, cache);
                }
                if !cache && !git {
                    size.last_modified = size.last_modified.max(entry.modified_at);
                }
            }
            (size, links)
        },
    );
    let mut total = SizeInfo::default();
    let mut hardlinks = Vec::new();
    for (_, (size, links)) in results {
        total.logical = total.logical.saturating_add(size.logical);
        total.physical = total.physical.saturating_add(size.physical);
        total.regenerable = total.regenerable.saturating_add(size.regenerable);
        total.last_modified = total.last_modified.max(size.last_modified);
        hardlinks.extend(links);
    }
    // Attribute a link spanning cache and source directories in stable path order.
    hardlinks.sort_unstable_by(|a, b| a.0.cmp(&b.0));
    let mut seen = HashSet::new();
    for (_, key, bytes, cache) in hardlinks {
        if seen.insert(key) {
            total.add_blocks(bytes, cache);
        }
    }
    total
}

fn canon(p: &Path) -> PathBuf {
    std::fs::canonicalize(p).unwrap_or_else(|_| p.to_path_buf())
}

fn detect_default_branch(dir: &Path) -> String {
    if let Some(r) = git_opt(
        dir,
        &["symbolic-ref", "--short", "-q", "refs/remotes/origin/HEAD"],
    ) {
        return r.strip_prefix("origin/").unwrap_or(&r).to_string();
    }
    for b in ["main", "master", "trunk", "develop"] {
        if git_opt(
            dir,
            &["rev-parse", "--verify", "-q", &format!("refs/heads/{b}")],
        )
        .is_some()
        {
            return b.to_string();
        }
    }
    "main".to_string()
}

fn default_ref(dir: &Path, default_branch: &str) -> Option<(String, String)> {
    [
        format!("refs/heads/{default_branch}"),
        format!("refs/remotes/origin/{default_branch}"),
    ]
    .into_iter()
    .find_map(|r| git_opt(dir, &["rev-parse", "--verify", "-q", &r]).map(|oid| (r, oid)))
}

#[derive(Debug, Clone)]
struct PrInfo {
    number: u64,
    state: String,
    url: String,
}

/// Look up the most recent PR for `branch` via the GitHub CLI. Returns `None` when `gh`
/// is missing, unauthenticated, offline, or there is no PR.
fn github_pr_for_branch(dir: &Path, branch: &str) -> Option<PrInfo> {
    let gh = gh_bin()?;
    let out = run_command(
        &gh,
        &[
            "pr",
            "list",
            "--head",
            branch,
            "--state",
            "all",
            "--limit",
            "1",
            "--json",
            "number,state,url",
        ],
        Some(dir),
        &[],
        Duration::from_secs(20),
    )
    .ok()?;
    if !out.success {
        return None;
    }
    let v: serde_json::Value = serde_json::from_str(&out.stdout).ok()?;
    let first = v.as_array()?.first()?;
    Some(PrInfo {
        number: first.get("number")?.as_u64()?,
        state: first.get("state")?.as_str()?.to_string(),
        url: first.get("url")?.as_str()?.to_string(),
    })
}

struct BranchStats {
    committed: String,
    ahead: u32,
    behind: u32,
}

/// One graph traversal for the family's checked-out branches. Older Git
/// versions without %(ahead-behind), detached HEADs and concurrent branch
/// updates all fall back to the original per-worktree commands.
fn branch_stats(dir: &Path, base_oid: &str, entries: &[WtEntry]) -> HashMap<String, BranchStats> {
    let mut args = vec![
        "for-each-ref".to_owned(),
        format!("--format=%(objectname) %(committerdate:iso-strict) %(ahead-behind:{base_oid})"),
    ];
    args.extend(
        entries
            .iter()
            .filter_map(|e| e.branch.as_ref())
            .map(|b| format!("refs/heads/{b}")),
    );
    if args.len() == 2 {
        return HashMap::new();
    }
    git_opt(dir, &args)
        .unwrap_or_default()
        .lines()
        .filter_map(|line| {
            let mut fields = line.split_whitespace();
            let oid = fields.next()?.to_owned();
            let committed = fields.next()?.to_owned();
            let ahead = fields.next()?.parse().ok()?;
            let behind = fields.next()?.parse().ok()?;
            Some((
                oid,
                BranchStats {
                    committed,
                    ahead,
                    behind,
                },
            ))
        })
        .collect()
}

struct FamilyCtx<'a> {
    main_path: &'a Path,
    default_branch: &'a str,
    resolved_default_ref: Option<String>,
    stats: HashMap<String, BranchStats>,
    has_origin: bool,
    repo_name: &'a str,
}

fn handoff_for(wt: &WorktreeInfo, ctx: &FamilyCtx<'_>, at_risk: u32) -> HandoffCommands {
    let p = q(&wt.path);
    let d = shell_quote(ctx.default_branch);
    let catch_up_main_cli = if wt.is_main {
        if ctx.has_origin {
            format!("git -C {p} pull --ff-only")
        } else {
            format!("git -C {p} status")
        }
    } else if ctx.has_origin {
        format!("git -C {p} fetch origin && git -C {p} merge origin/{d}")
    } else {
        format!("git -C {p} merge {d}")
    };
    let push_branch_cli = match (&wt.branch, ctx.has_origin) {
        (Some(b), true) => format!("git -C {p} push -u origin {}", shell_quote(b)),
        (Some(b), false) => format!(
            "git -C {p} remote add origin <URL> && git -C {p} push -u origin {}",
            shell_quote(b)
        ),
        (None, _) => {
            let short = wt
                .head_sha
                .as_deref()
                .map(|s| &s[..s.len().min(8)])
                .unwrap_or("head");
            let rescue = format!("rescue/{short}");
            if ctx.has_origin {
                format!("git -C {p} switch -c {rescue} && git -C {p} push -u origin {rescue}")
            } else {
                format!("git -C {p} switch -c {rescue}")
            }
        }
    };
    let safe_prune_cli = if wt.is_main {
        "# The main checkout is never pruned.".to_string()
    } else {
        // No --force: git itself refuses to remove a dirty worktree.
        format!("git -C {} worktree remove {p}", q(ctx.main_path))
    };
    let branch_desc = wt
        .branch
        .clone()
        .unwrap_or_else(|| "a detached HEAD".into());
    let mut tasks = Vec::new();
    if wt.uncommitted_count > 0 {
        tasks.push(format!(
            "review the {} uncommitted change(s) and either commit the meaningful work with a clear message or tell me what can be discarded",
            wt.uncommitted_count
        ));
    }
    if at_risk > 0 {
        tasks.push(format!(
            "push the {at_risk} commit(s) that exist only locally"
        ));
    }
    if wt.behind_of_main > 0 && !wt.is_main {
        tasks.push(format!(
            "bring the branch up to date with {} ({} commits behind) by merging, not rebasing",
            ctx.default_branch, wt.behind_of_main
        ));
    }
    if !wt.is_main && wt.github_pr_number.is_none() && wt.ahead_of_main > 0 {
        tasks.push("open a pull request for the branch".to_string());
    }
    if tasks.is_empty() {
        tasks.push("confirm nothing in it is still needed".to_string());
    }
    let agent_prompt = format!(
        "You are working in the Git worktree at {} (repository \"{}\", branch {}, default branch {}). Please {}. Do not force-push, reset, or delete anything. When finished, report whether the worktree is safe to prune with `{}`.",
        wt.path.display(),
        ctx.repo_name,
        branch_desc,
        ctx.default_branch,
        tasks.join("; then "),
        safe_prune_cli
    );
    HandoffCommands {
        catch_up_main_cli,
        push_branch_cli,
        safe_prune_cli,
        agent_prompt,
    }
}

fn build_worktree_info(
    e: &WtEntry,
    is_main: bool,
    ctx: &FamilyCtx<'_>,
    exclude: &HashSet<PathBuf>,
    include_github: bool,
    has_github_remote: bool,
) -> WorktreeInfo {
    let path = e.path.clone();
    let missing = e.prunable || !path.is_dir();
    let mut info = WorktreeInfo {
        path: path.clone(),
        is_main,
        is_agent_worktree: false,
        agent_source: None,
        branch: e.branch.clone(),
        head_sha: e.head.clone(),
        is_dirty: false,
        uncommitted_count: 0,
        ahead_of_main: 0,
        behind_of_main: 0,
        ahead_of_origin: 0,
        behind_of_origin: 0,
        has_github_remote,
        github_pr_number: None,
        github_pr_state: None,
        github_pr_url: None,
        logical_bytes: 0,
        physical_bytes: 0,
        regenerable_bytes: 0,
        last_commit_at: None,
        last_modified_at: None,
        verdict: WorktreeVerdict::SafeToPrune,
        verdict_reason: String::new(),
        handoff_commands: HandoffCommands {
            catch_up_main_cli: String::new(),
            push_branch_cli: String::new(),
            safe_prune_cli: String::new(),
            agent_prompt: String::new(),
        },
    };
    info.agent_source = detect_agent_source(&path, e.branch.as_deref());
    info.is_agent_worktree = info.agent_source.is_some();

    let mut at_risk = 0u32;
    let mut status_check_failed = false;
    if !missing {
        let mut stats = None;
        // Parallelize across checkouts without spawning another index preload
        // thread pool inside each concurrent Git process.
        match run_git(
            &path,
            &[
                "-c",
                "core.preloadIndex=false",
                "status",
                "--porcelain=v2",
                "--branch",
            ],
        ) {
            Ok(s) => {
                let st = parse_status_v2(&s);
                info.uncommitted_count = st.changes;
                info.is_dirty = st.changes > 0;
                if st.head.is_some() {
                    info.branch = st.head.clone();
                }
                if st.oid.is_some() {
                    stats = st.oid.as_ref().and_then(|oid| ctx.stats.get(oid));
                    info.head_sha = st.oid.clone();
                }
                if st.upstream.is_some() {
                    info.ahead_of_origin = st.ahead;
                    info.behind_of_origin = st.behind;
                } else if ctx.has_origin {
                    info.ahead_of_origin = git_opt(
                        &path,
                        &["rev-list", "--count", "HEAD", "--not", "--remotes"],
                    )
                    .and_then(|v| v.parse().ok())
                    .unwrap_or(0);
                }
            }
            Err(_) => {
                // Fail closed when status cannot be inspected cleanly.
                status_check_failed = true;
                info.is_dirty = true;
            }
        }
        let mut on_main_history = false;
        if let Some(stats) = stats {
            info.ahead_of_main = stats.ahead;
            info.behind_of_main = stats.behind;
            info.last_commit_at = Some(stats.committed.clone());
            on_main_history = stats.ahead == 0;
        } else {
            if let Some(dref) = ctx.resolved_default_ref.as_deref()
                && let Some(lr) = git_opt(
                    &path,
                    &[
                        "rev-list",
                        "--left-right",
                        "--count",
                        &format!("{dref}...HEAD"),
                    ],
                )
            {
                let mut parts = lr.split_whitespace();
                info.behind_of_main = parts.next().and_then(|v| v.parse().ok()).unwrap_or(0);
                if let Some(ahead) = parts.next().and_then(|v| v.parse().ok()) {
                    info.ahead_of_main = ahead;
                    on_main_history = ahead == 0;
                }
            }
            info.last_commit_at = git_opt(&path, &["log", "-1", "--format=%cI"]);
        }
        // Only a successful comparison proving HEAD reachable from the
        // default ref can eliminate the separate remote-risk check.
        if !on_main_history {
            let mut args = vec!["rev-list", "--count", "HEAD", "--not", "--remotes"];
            if let Some(dref) = ctx.resolved_default_ref.as_deref() {
                args.push(dref);
            }
            at_risk = git_opt(&path, &args)
                .and_then(|v| v.parse().ok())
                .unwrap_or(0);
        }
        let sz = measure_worktree(&path, exclude);
        info.logical_bytes = sz.logical;
        info.physical_bytes = sz.physical;
        info.regenerable_bytes = sz.regenerable;
        info.last_modified_at = sz
            .last_modified
            .and_then(|(s, ns)| chrono::DateTime::from_timestamp(s, ns))
            .map(|dt| dt.to_rfc3339_opts(chrono::SecondsFormat::Secs, true));

        if include_github
            && has_github_remote
            && let Some(b) = info.branch.as_deref()
            && b != ctx.default_branch
            && let Some(pr) = github_pr_for_branch(&path, b)
        {
            info.github_pr_number = Some(pr.number);
            info.github_pr_state = Some(pr.state);
            info.github_pr_url = Some(pr.url);
        }
    }

    let on_default = info.branch.as_deref() == Some(ctx.default_branch);
    let (verdict, reason) = if is_main || on_default {
        let mut r = format!(
            "This is the main checkout{} and is never pruned.",
            if on_default {
                format!(" on {}", ctx.default_branch)
            } else {
                String::new()
            }
        );
        if info.is_dirty {
            r.push_str(&format!(
                " It has {} uncommitted change(s).",
                info.uncommitted_count
            ));
        }
        if at_risk > 0 && ctx.has_origin {
            r.push_str(&format!(" {at_risk} commit(s) are not pushed yet."));
        }
        (WorktreeVerdict::ActiveMain, r)
    } else if missing {
        (
            WorktreeVerdict::SafeToPrune,
            "The worktree folder no longer exists; Git is only keeping stale metadata. `git worktree prune` cleans it up.".to_string(),
        )
    } else if status_check_failed {
        (
            WorktreeVerdict::DirtyUncommitted,
            "Could not inspect Git working-tree status; treating as dirty so worktree cannot be pruned safely.".to_string(),
        )
    } else if info.is_dirty {
        (
            WorktreeVerdict::DirtyUncommitted,
            format!(
                "Has {} uncommitted change(s). Commit or discard them before removing this worktree.",
                info.uncommitted_count
            ),
        )
    } else if at_risk > 0 {
        let where_ = if ctx.has_origin {
            "on GitHub/origin or"
        } else {
            "on any remote or"
        };
        (
            WorktreeVerdict::PushFirst,
            format!(
                "Clean, but {at_risk} commit(s) exist only here (not {where_} on {}). Push the branch before pruning.",
                ctx.default_branch
            ),
        )
    } else {
        let mut r = if info.ahead_of_main == 0 {
            format!(
                "Clean, and every commit is already on {}.",
                ctx.default_branch
            )
        } else {
            format!(
                "Clean, and its {} commit(s) are pushed to origin.",
                info.ahead_of_main
            )
        };
        if let (Some(n), Some(s)) = (info.github_pr_number, info.github_pr_state.as_deref()) {
            r.push_str(&format!(" PR #{n} is {}.", s.to_ascii_lowercase()));
        }
        r.push_str(" Removing the worktree keeps the branch.");
        (WorktreeVerdict::SafeToPrune, r)
    };
    info.verdict = verdict;
    info.verdict_reason = reason;
    info.handoff_commands = handoff_for(&info, ctx, at_risk);
    info
}

struct FamilyBuild {
    family: RepoFamily,
    norm_remote: Option<String>,
    main_path: PathBuf,
}

/// Discover Git repositories and worktrees under the requested (or default) roots.
/// Strictly read-only.
pub fn discover_git_repos(req: &GitDiscoverRequest) -> Result<GitDiscoverReport> {
    let plan = discovery_roots(&req.roots);
    let mut candidates: Vec<_> = plan
        .par_iter()
        .flat_map_iter(|(root, depth)| find_repo_dirs(root, *depth))
        .collect();
    candidates.sort();
    candidates.dedup();

    // Preserve the first probe for each common directory despite parallel inspection.
    let probes: Vec<_> = candidates
        .par_iter()
        .filter_map(|c| {
            let common = git_opt(
                c,
                &["rev-parse", "--path-format=absolute", "--git-common-dir"],
            )?;
            Some((canon(Path::new(&common)), c.clone()))
        })
        .collect();
    let mut groups = BTreeMap::new();
    for (common, probe) in probes {
        groups.entry(common).or_insert(probe);
    }
    let mut builds: Vec<FamilyBuild> = groups
        .par_iter()
        .filter_map(|(common, probe_dir)| {
            let list = git_opt(probe_dir, &["worktree", "list", "--porcelain"])?;
            let entries: Vec<WtEntry> = parse_worktree_list(&list)
                .into_iter()
                .filter(|e| !crate::has_symlink_component(&e.path))
                .map(|mut e| {
                    e.path = canon(&e.path);
                    e
                })
                .collect();
            let main_idx = entries.iter().position(|e| !e.bare)?;
            let main_path = entries[main_idx].path.clone();
            let run_dir = if main_path.is_dir() {
                main_path.clone()
            } else {
                probe_dir.clone()
            };

            let default_branch = detect_default_branch(&run_dir);
            let remote_url = git_opt(&run_dir, &["remote", "get-url", "origin"]);
            let root_commit = git_opt(&run_dir, &["rev-list", "--max-parents=0", "HEAD"])
                .and_then(|s| s.lines().map(str::to_string).min());
            let norm_remote = remote_url.as_deref().map(normalize_remote_url);
            let has_github_remote = norm_remote
                .as_deref()
                .is_some_and(|r| r.starts_with("github.com/"));
            let display_name = norm_remote
                .as_deref()
                .and_then(|r| r.rsplit('/').next().map(str::to_string))
                .or_else(|| {
                    main_path
                        .file_name()
                        .map(|n| n.to_string_lossy().into_owned())
                })
                .unwrap_or_else(|| "repository".into());

            let exclude: HashSet<PathBuf> = entries
                .iter()
                .filter(|e| !e.bare)
                .map(|e| e.path.clone())
                .collect();
            let default = default_ref(&run_dir, &default_branch);
            let stats = default
                .as_ref()
                .map(|(_, oid)| branch_stats(&run_dir, oid, &entries))
                .unwrap_or_default();
            let ctx = FamilyCtx {
                main_path: &main_path,
                default_branch: &default_branch,
                resolved_default_ref: default.map(|(name, _)| name),
                stats,
                has_origin: remote_url.is_some(),
                repo_name: &display_name,
            };
            let mut worktrees: Vec<WorktreeInfo> = entries
                .par_iter()
                .enumerate()
                .filter(|(_, e)| !e.bare)
                .map(|(i, e)| {
                    build_worktree_info(
                        e,
                        i == main_idx,
                        &ctx,
                        &exclude,
                        req.include_github,
                        has_github_remote,
                    )
                })
                .collect();
            worktrees.sort_by(|a, b| b.is_main.cmp(&a.is_main).then_with(|| a.path.cmp(&b.path)));

            let identity = norm_remote
                .clone()
                .or_else(|| root_commit.as_ref().map(|r| format!("root:{r}")))
                .unwrap_or_else(|| main_path.display().to_string());
            let digest = blake3::hash(common.as_os_str().to_string_lossy().as_bytes()).to_hex();
            let family = RepoFamily {
                canonical_id: format!("{identity}::{}", &digest[..12]),
                display_name,
                remote_url,
                root_commit_sha: root_commit,
                default_branch: default_branch.clone(),
                total_logical_bytes: worktrees.iter().map(|w| w.logical_bytes).sum(),
                total_physical_bytes: worktrees.iter().map(|w| w.physical_bytes).sum(),
                duplicate_clone_paths: Vec::new(),
                worktrees,
            };
            Some(FamilyBuild {
                family,
                norm_remote,
                main_path,
            })
        })
        .collect();

    // Separate (non-linked) clones of the same project: same normalized remote or same root commit.
    let n = builds.len();
    for i in 0..n {
        let mut dups = Vec::new();
        for j in 0..n {
            if i == j {
                continue;
            }
            let same_remote =
                builds[i].norm_remote.is_some() && builds[i].norm_remote == builds[j].norm_remote;
            let same_root = builds[i].family.root_commit_sha.is_some()
                && builds[i].family.root_commit_sha == builds[j].family.root_commit_sha;
            if same_remote || same_root {
                dups.push(builds[j].main_path.clone());
            }
        }
        dups.sort();
        builds[i].family.duplicate_clone_paths = dups;
    }

    let mut families: Vec<RepoFamily> = builds.into_iter().map(|b| b.family).collect();
    families.sort_by(|a, b| {
        a.display_name
            .to_lowercase()
            .cmp(&b.display_name.to_lowercase())
            .then(a.canonical_id.cmp(&b.canonical_id))
    });
    let total_repo_bytes = families.iter().map(|f| f.total_physical_bytes).sum();
    let total_prunable_bytes = families
        .iter()
        .flat_map(|f| f.worktrees.iter())
        .filter(|w| !w.is_main && w.verdict == WorktreeVerdict::SafeToPrune)
        .map(|w| w.physical_bytes)
        .sum();
    Ok(GitDiscoverReport {
        discovered_at: crate::txn::now_rfc3339(),
        scanned_roots: plan.into_keys().collect(),
        families,
        total_repo_bytes,
        total_prunable_bytes,
    })
}

// ---------------------------------------------------------------------------
// ForkIt
// ---------------------------------------------------------------------------

/// Result of validating a user-supplied repository reference.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedRepoUrl {
    pub normalized_url: String,
    pub repo_name: String,
    /// `owner/repo` when the repository is on github.com.
    pub github_slug: Option<String>,
    pub is_local: bool,
}

fn valid_segment(s: &str) -> bool {
    !s.is_empty()
        && s != "."
        && s != ".."
        && !s.starts_with('-')
        && s.chars()
            .all(|c| c.is_ascii_alphanumeric() || "._-~".contains(c))
}

fn valid_host(h: &str) -> bool {
    let (host, port) = match h.split_once(':') {
        Some((a, b)) => (a, Some(b)),
        None => (h, None),
    };
    !host.is_empty()
        && !host.starts_with('-')
        && !host.starts_with('.')
        && host
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '.' || c == '-')
        && port
            .is_none_or(|p| !p.is_empty() && p.len() <= 5 && p.chars().all(|c| c.is_ascii_digit()))
}

fn repo_name_from(last: &str) -> Result<String> {
    let name = last.strip_suffix(".git").unwrap_or(last);
    if !valid_segment(name) {
        return Err(CoreError::InvalidInput(format!(
            "invalid repository name {name:?}"
        )));
    }
    Ok(name.to_string())
}

fn parse_path_segments(path: &str) -> Result<Vec<&str>> {
    let segs: Vec<&str> = path.trim_end_matches('/').split('/').collect();
    if segs.is_empty() || segs.iter().any(|s| !valid_segment(s)) {
        return Err(CoreError::InvalidInput(
            "repository path contains invalid or traversal segments".into(),
        ));
    }
    Ok(segs)
}

/// Validate and normalize a ForkIt repository reference. Accepts
/// `https://github.com/owner/repo[.git]`, `git@github.com:owner/repo.git`, `owner/repo`,
/// other `https://host/path` or `git@host:path` remotes, and absolute local paths /
/// `file:///` URLs. Rejects anything that could be interpreted as a `git` option or a
/// remote-helper transport (`ext::`, `fd::`, ...).
pub fn normalize_repo_url(input: &str) -> Result<ParsedRepoUrl> {
    if input.is_empty() {
        return Err(CoreError::InvalidInput("repository URL is empty".into()));
    }
    if input.len() > 512 {
        return Err(CoreError::InvalidInput("repository URL is too long".into()));
    }
    if input.chars().any(|c| c.is_whitespace() || c.is_control()) {
        return Err(CoreError::InvalidInput(
            "repository URL must not contain whitespace or control characters".into(),
        ));
    }
    if input.starts_with('-') {
        return Err(CoreError::InvalidInput(
            "repository URL must not start with '-'".into(),
        ));
    }
    if input.contains("::") {
        return Err(CoreError::InvalidInput(
            "remote-helper transports such as ext:: are not allowed".into(),
        ));
    }
    if input.contains('\\') || input.contains('%') {
        return Err(CoreError::InvalidInput(
            "repository URL contains unsupported characters".into(),
        ));
    }

    // Local absolute path or file:// URL.
    let local = if let Some(rest) = input.strip_prefix("file://") {
        if !rest.starts_with('/') {
            return Err(CoreError::InvalidInput(
                "file:// URLs must be absolute".into(),
            ));
        }
        Some(rest)
    } else if input.starts_with('/') {
        Some(input)
    } else {
        None
    };
    if let Some(p) = local {
        let path = Path::new(p);
        if path
            .components()
            .any(|c| matches!(c, Component::ParentDir | Component::CurDir))
        {
            return Err(CoreError::InvalidInput(
                "local repository path must not contain . or ..".into(),
            ));
        }
        let last = path
            .file_name()
            .map(|n| n.to_string_lossy().into_owned())
            .ok_or_else(|| CoreError::InvalidInput("local repository path has no name".into()))?;
        return Ok(ParsedRepoUrl {
            normalized_url: p.trim_end_matches('/').to_string(),
            repo_name: repo_name_from(&last)?,
            github_slug: None,
            is_local: true,
        });
    }

    if let Some(rest) = input.strip_prefix("https://") {
        let (host, path) = rest
            .split_once('/')
            .ok_or_else(|| CoreError::InvalidInput("https URL needs a repository path".into()))?;
        if host.contains('@') {
            return Err(CoreError::InvalidInput(
                "credentials in repository URLs are not allowed".into(),
            ));
        }
        if !valid_host(host) {
            return Err(CoreError::InvalidInput(format!("invalid host {host:?}")));
        }
        if path.contains('?') || path.contains('#') || path.contains('%') {
            return Err(CoreError::InvalidInput(
                "query strings and escapes are not allowed in repository URLs".into(),
            ));
        }
        let segs = parse_path_segments(path)?;
        let host_l = host.to_ascii_lowercase();
        if host_l == "github.com" || host_l == "www.github.com" {
            if segs.len() != 2 {
                return Err(CoreError::InvalidInput(
                    "GitHub URLs must look like https://github.com/owner/repo".into(),
                ));
            }
            let name = repo_name_from(segs[1])?;
            return Ok(ParsedRepoUrl {
                normalized_url: format!("https://github.com/{}/{}.git", segs[0], name),
                repo_name: name.clone(),
                github_slug: Some(format!("{}/{}", segs[0], name)),
                is_local: false,
            });
        }
        let name = repo_name_from(segs[segs.len() - 1])?;
        return Ok(ParsedRepoUrl {
            normalized_url: format!("https://{}/{}", host, segs.join("/")),
            repo_name: name,
            github_slug: None,
            is_local: false,
        });
    }

    if input.starts_with("http://") || input.starts_with("git://") {
        return Err(CoreError::InvalidInput(
            "unencrypted http:// and git:// URLs are not allowed; use https or ssh".into(),
        ));
    }

    if let Some(rest) = input.strip_prefix("ssh://") {
        let (userhost, path) = rest
            .split_once('/')
            .ok_or_else(|| CoreError::InvalidInput("ssh URL needs a repository path".into()))?;
        let host = match userhost.rsplit_once('@') {
            Some((user, h)) => {
                if !valid_segment(user) {
                    return Err(CoreError::InvalidInput("invalid ssh user".into()));
                }
                h
            }
            None => userhost,
        };
        if !valid_host(host) {
            return Err(CoreError::InvalidInput(format!(
                "invalid ssh host {host:?}"
            )));
        }
        let segs = parse_path_segments(path)?;
        let name = repo_name_from(segs[segs.len() - 1])?;
        let slug = (host.eq_ignore_ascii_case("github.com") && segs.len() == 2)
            .then(|| format!("{}/{}", segs[0], name));
        return Ok(ParsedRepoUrl {
            normalized_url: format!("ssh://{}/{}", userhost, segs.join("/")),
            repo_name: name,
            github_slug: slug,
            is_local: false,
        });
    }

    // scp-like: user@host:owner/repo(.git)
    if let Some((userhost, path)) = input.split_once(':')
        && let Some((user, host)) = userhost.split_once('@')
    {
        if !valid_segment(user) || !valid_host(host) || host.contains(':') {
            return Err(CoreError::InvalidInput("invalid ssh remote".into()));
        }
        let segs = parse_path_segments(path)?;
        let name = repo_name_from(segs[segs.len() - 1])?;
        let is_gh = host.eq_ignore_ascii_case("github.com");
        if is_gh && segs.len() != 2 {
            return Err(CoreError::InvalidInput(
                "GitHub ssh remotes must look like git@github.com:owner/repo.git".into(),
            ));
        }
        return Ok(ParsedRepoUrl {
            normalized_url: if is_gh {
                format!("git@github.com:{}/{}.git", segs[0], name)
            } else {
                format!("{user}@{host}:{}", segs.join("/"))
            },
            repo_name: name.clone(),
            github_slug: is_gh.then(|| format!("{}/{}", segs[0], name)),
            is_local: false,
        });
    }

    // owner/repo shorthand.
    if let Some((owner, repo)) = input.split_once('/')
        && !repo.contains('/')
        && !owner.is_empty()
        && owner.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')
        && !owner.starts_with('-')
    {
        let name = repo_name_from(repo)?;
        return Ok(ParsedRepoUrl {
            normalized_url: format!("https://github.com/{owner}/{name}.git"),
            repo_name: name.clone(),
            github_slug: Some(format!("{owner}/{name}")),
            is_local: false,
        });
    }

    Err(CoreError::InvalidInput(format!(
        "unsupported repository reference {input:?}; use https://github.com/owner/repo, git@github.com:owner/repo.git, or owner/repo"
    )))
}

/// Validate a destination folder name (no traversal, separators, or option-like names).
pub fn validate_folder_name(name: &str) -> Result<()> {
    if name.is_empty() || name.len() > 255 {
        return Err(CoreError::InvalidInput(
            "folder name must be 1-255 characters".into(),
        ));
    }
    if name.contains("..") || name.contains('/') || name.contains('\\') || name == "." {
        return Err(CoreError::InvalidInput(
            "folder name must not contain '..', '/', or '\\'".into(),
        ));
    }
    if name.starts_with('-') {
        return Err(CoreError::InvalidInput(
            "folder name must not start with '-'".into(),
        ));
    }
    if name.chars().any(|c| c.is_control()) {
        return Err(CoreError::InvalidInput(
            "folder name must not contain control characters".into(),
        ));
    }
    Ok(())
}

/// Where ForkIt persists travel mirrors and parked-project records.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ForkItContext {
    pub mirror_base_dir: PathBuf,
    pub db_path: PathBuf,
}

impl Default for ForkItContext {
    fn default() -> Self {
        let base = crate::txn::default_app_support_dir();
        Self {
            mirror_base_dir: base.join("travel-mirrors"),
            db_path: crate::txn::default_db_path(),
        }
    }
}

fn forkit_project_id(repo_name: &str, dest: &Path) -> String {
    let digest = blake3::hash(dest.as_os_str().to_string_lossy().as_bytes()).to_hex();
    let safe: String = repo_name
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' {
                c
            } else {
                '-'
            }
        })
        .collect();
    format!("forkit-{safe}-{}", &digest[..10])
}

struct ForkItPlan {
    result: ForkItResult,
    blockers: Vec<String>,
    parsed: ParsedRepoUrl,
    project_id: String,
}

fn plan_forkit(req: &ForkItRequest, ctx: &ForkItContext) -> Result<ForkItPlan> {
    let parsed = normalize_repo_url(&req.repo_url)?;
    if !req.target_parent_dir.is_absolute()
        || req
            .target_parent_dir
            .components()
            .any(|c| matches!(c, Component::ParentDir | Component::CurDir))
    {
        return Err(CoreError::InvalidInput(
            "target_parent_dir must be an absolute path without . or ..".into(),
        ));
    }
    let folder = req
        .folder_name
        .clone()
        .unwrap_or_else(|| parsed.repo_name.clone());
    validate_folder_name(&folder)?;
    if req.fork_on_github && parsed.github_slug.is_none() {
        return Err(CoreError::InvalidInput(
            "fork_on_github needs a github.com repository".into(),
        ));
    }
    if let Some(link) = &req.create_local_symlink_at
        && (!link.is_absolute() || link.components().any(|c| matches!(c, Component::ParentDir)))
    {
        return Err(CoreError::InvalidInput(
            "create_local_symlink_at must be an absolute path without ..".into(),
        ));
    }

    let dest = req.target_parent_dir.join(&folder);
    let mut warnings = Vec::new();
    let mut blockers = Vec::new();

    let probe = probe_volume(&req.target_parent_dir)?;
    match probe.fs_type {
        FileSystemType::ExFat => warnings.push(
            "Target drive is exFAT: Git cannot store symlinks or executable bits there, macOS adds ._ AppleDouble files, and file watching is slower. Reformat as APFS for code (see Drive Format-Swap).".into(),
        ),
        FileSystemType::Smb => warnings.push("Target is a network share; Git performance and file locking may be unreliable.".into()),
        FileSystemType::Other if !probe.supports_symlinks() => warnings.push(format!(
            "Target filesystem {} cannot store symlinks or POSIX permissions.",
            probe.fs_raw_name
        )),
        _ => {}
    }
    if std::fs::symlink_metadata(&dest).is_ok() {
        blockers.push(format!("Destination {} already exists.", dest.display()));
    }
    if !req.target_parent_dir.is_dir() {
        warnings.push(format!(
            "{} does not exist yet and will be created.",
            req.target_parent_dir.display()
        ));
    }
    if parsed.is_local && !Path::new(&parsed.normalized_url).exists() {
        blockers.push(format!(
            "Local repository {} does not exist.",
            parsed.normalized_url
        ));
    }
    if req.fork_on_github && gh_bin().is_none() {
        blockers.push("GitHub CLI (gh) is not installed; install it with `brew install gh` and run `gh auth login`.".into());
    }
    if let Some(link) = &req.create_local_symlink_at {
        if std::fs::symlink_metadata(link).is_ok() {
            blockers.push(format!(
                "Symlink location {} already exists.",
                link.display()
            ));
        }
        match nearest_existing_ancestor(link).map(|a| probe_volume(&a)) {
            Some(Ok(lp)) if !lp.supports_symlinks() => blockers.push(format!(
                "{} is on {} which cannot hold symlinks.",
                link.display(),
                lp.fs_raw_name
            )),
            None => blockers.push(format!("{} is not on a mounted volume.", link.display())),
            _ => {}
        }
        if link.parent().is_some_and(|p| !p.is_dir()) {
            blockers.push(format!(
                "Parent folder of {} does not exist.",
                link.display()
            ));
        }
    }
    let project_id = forkit_project_id(&parsed.repo_name, &dest);
    let travel_mirror_path = match req.travel_policy {
        TravelPolicy::Off => None,
        TravelPolicy::GitMirror => Some(ctx.mirror_base_dir.join(&project_id)),
        TravelPolicy::FullPinned => {
            warnings.push(
                "The full_pinned travel policy is not available yet; no travel copy will be made."
                    .into(),
            );
            None
        }
    };
    if probe.mount_point == Path::new("/") && req.travel_policy != TravelPolicy::Off {
        warnings.push("Destination is on the internal drive; a travel mirror is only useful for external drives.".into());
    }
    if let Some(profile) = req.worker_profile {
        warnings.push(format!(
            "Worker profile '{}' will check and add missing profile .gitignore rules on clone.",
            profile_slug(profile)
        ));
    }
    for b in &blockers {
        warnings.push(b.clone());
    }

    let p = q(&dest);
    let handoff_commands = HandoffCommands {
        catch_up_main_cli: format!("git -C {p} pull --ff-only"),
        push_branch_cli: format!("git -C {p} push -u origin HEAD"),
        safe_prune_cli: format!("mv -n {p} ~/.Trash/"),
        agent_prompt: format!(
            "You are working in a fresh clone of {} at {}{}. Read the README, install dependencies with the project's lockfile (no global installs), run the test suite, and summarize how to build and run it. Do not push or change remotes without asking.",
            parsed.normalized_url,
            dest.display(),
            if req.fork_on_github {
                " (origin is my fork, upstream is the original)"
            } else {
                ""
            }
        ),
    };

    Ok(ForkItPlan {
        result: ForkItResult {
            repo_url: req.repo_url.clone(),
            normalized_url: parsed.normalized_url.clone(),
            repo_name: parsed.repo_name.clone(),
            destination_path: dest,
            target_volume_mount: probe.mount_point.clone(),
            target_fs_type: probe.fs_type,
            warnings,
            executed: false,
            created_symlink: None,
            travel_mirror_path,
            handoff_commands,
        },
        blockers,
        parsed,
        project_id,
    })
}

/// Preview a ForkIt clone (validation, volume detection, warnings). Never writes.
pub fn forkit_preview(req: &ForkItRequest) -> Result<ForkItResult> {
    forkit_preview_with(req, &ForkItContext::default())
}

pub fn forkit_preview_with(req: &ForkItRequest, ctx: &ForkItContext) -> Result<ForkItResult> {
    Ok(plan_forkit(req, ctx)?.result)
}

/// Execute a ForkIt clone (only when `dry_run == false`; otherwise returns the preview).
pub fn forkit_execute(req: &ForkItRequest) -> Result<ForkItResult> {
    forkit_execute_with(req, &ForkItContext::default())
}

pub fn forkit_execute_with(req: &ForkItRequest, ctx: &ForkItContext) -> Result<ForkItResult> {
    let plan = plan_forkit(req, ctx)?;
    if req.dry_run {
        return Ok(plan.result);
    }
    if !plan.blockers.is_empty() {
        return Err(CoreError::SafetyBlocked(plan.blockers.join(" ")));
    }
    let mut result = plan.result;
    let dest = result.destination_path.clone();
    std::fs::create_dir_all(&req.target_parent_dir)?;

    let allow = [("GIT_ALLOW_PROTOCOL", "https:ssh:file")];
    let out = if req.fork_on_github {
        let gh = gh_bin().ok_or_else(|| CoreError::Other("GitHub CLI (gh) not found".into()))?;
        let slug = plan.parsed.github_slug.clone().unwrap_or_default();
        let args: Vec<&OsStr> = vec![
            OsStr::new("repo"),
            OsStr::new("fork"),
            OsStr::new(&slug),
            OsStr::new("--clone"),
            OsStr::new("--"),
            dest.as_os_str(),
        ];
        run_command(
            gh,
            &args,
            Some(&req.target_parent_dir),
            &allow,
            GIT_NETWORK_TIMEOUT,
        )?
    } else {
        let mut args: Vec<&OsStr> = vec![
            OsStr::new("-c"),
            OsStr::new("protocol.ext.allow=never"),
            OsStr::new("-c"),
            OsStr::new("protocol.fd.allow=never"),
            OsStr::new("clone"),
        ];
        if plan.parsed.is_local {
            args.push(OsStr::new("--no-hardlinks"));
        }
        args.extend([
            OsStr::new("--"),
            OsStr::new(&plan.parsed.normalized_url),
            dest.as_os_str(),
        ]);
        run_command(
            git_bin(),
            &args,
            Some(&req.target_parent_dir),
            &allow,
            GIT_NETWORK_TIMEOUT,
        )?
    };
    if !out.success || !dest.join(".git").exists() {
        return Err(CoreError::Git(format!(
            "clone failed: {}",
            out.stderr.trim()
        )));
    }
    result.executed = true;

    if let Some(link) = &req.create_local_symlink_at {
        std::os::unix::fs::symlink(&dest, link)?;
        result.created_symlink = Some(link.clone());
    }

    if let Some(profile) = req.worker_profile {
        match apply_profile_gitignore(&dest, profile, false) {
            Ok(applied) if applied.applied => {
                result.warnings.push(format!(
                    "Added {} '{}' .gitignore rules to {}.",
                    applied.added_entries.len(),
                    profile_slug(profile),
                    applied.gitignore_path.display()
                ));
            }
            Ok(_) => {}
            Err(e) => {
                result.warnings.push(format!(
                    "Clone succeeded, but could not update .gitignore for '{}': {e}",
                    profile_slug(profile)
                ));
            }
        }
    }

    if req.travel_policy == TravelPolicy::GitMirror {
        let probe = probe_volume(&dest)?;
        let project = ParkedProject {
            id: plan.project_id.clone(),
            name: result.repo_name.clone(),
            local_stub_path: result.created_symlink.clone(),
            external_path: dest.clone(),
            volume_name: probe.volume_name(),
            volume_mount: probe.mount_point.clone(),
            is_online: true,
            is_hibernated: false,
            hibernate_manifest: None,
            travel_policy: TravelPolicy::GitMirror,
            travel_mirror_path: None,
            travel_sync_state: TravelSyncState::Unsynced,
            last_synced_at: None,
        };
        crate::offload::save_parked_project(&ctx.db_path, &project)?;
        let sync = crate::travel::sync_travel_mirror(
            &TravelSyncRequest {
                project_id: plan.project_id.clone(),
                policy: Some(TravelPolicy::GitMirror),
            },
            &ctx.mirror_base_dir,
            &ctx.db_path,
        );
        match sync {
            Ok(p) => result.travel_mirror_path = p.travel_mirror_path,
            Err(e) => {
                result.travel_mirror_path = None;
                result.warnings.push(format!(
                    "Clone succeeded but the travel mirror could not be created: {e}"
                ));
            }
        }
    }
    Ok(result)
}

// ---------------------------------------------------------------------------
// Worker Profile Git Hygiene
// ---------------------------------------------------------------------------

pub fn profile_slug(profile: WorkerProfile) -> &'static str {
    match profile {
        WorkerProfile::SoftwareDeveloper => "software_developer",
        WorkerProfile::KnowledgeWorker => "knowledge_worker",
        WorkerProfile::MediaMarketing => "media_marketing",
    }
}

fn profile_gitignore_rules(profile: WorkerProfile) -> &'static [&'static str] {
    match profile {
        WorkerProfile::SoftwareDeveloper => &[
            "node_modules/",
            "target/",
            ".venv/",
            "venv/",
            "__pycache__/",
            ".next/",
            ".nuxt/",
            "DerivedData/",
            ".env",
            ".env.*",
            ".DS_Store",
        ],
        WorkerProfile::KnowledgeWorker => &[
            "*.jpg",
            "*.jpeg",
            "*.png",
            "*.heic",
            "*.mp4",
            "*.mov",
            "*.wav",
            "*.aiff",
            "*.m4a",
            "*.psd",
            "*.key",
            "*.pptx",
            "*.zip",
            ".DS_Store",
            "media-offload/",
        ],
        WorkerProfile::MediaMarketing => &[
            "*.mov",
            "*.mp4",
            "*.mxf",
            "*.braw",
            "*.r3d",
            "*.prores",
            "*.pek",
            "*.cfa",
            "Adobe Premiere Pro Video Previews/",
            "Adobe Premiere Pro Audio Previews/",
            "Media Cache/",
            "Media Cache Files/",
            "Peak Files/",
            "Adobe Premiere Pro Auto-Save/",
            "Renders/",
            "Exports/",
            ".DS_Store",
        ],
    }
}

struct GitignoreInspection {
    path: PathBuf,
    identity: Option<(u64, u64)>,
    existing: Option<String>,
    missing: Vec<String>,
}

fn inspect_gitignore_safe(repo_path: &Path, profile: WorkerProfile) -> Result<GitignoreInspection> {
    let repo_meta = std::fs::symlink_metadata(repo_path).map_err(|e| {
        if e.kind() == std::io::ErrorKind::NotFound {
            CoreError::NotFound(format!(
                "Repository path does not exist: {}",
                repo_path.display()
            ))
        } else {
            CoreError::Io(e)
        }
    })?;
    if repo_meta.file_type().is_symlink() || !repo_meta.file_type().is_dir() {
        return Err(CoreError::SafetyBlocked(format!(
            "Repository path must be a real directory (not a symlink): {}",
            repo_path.display()
        )));
    }

    let gitignore_path = repo_path.join(".gitignore");
    let mut existing_identity: Option<(u64, u64)> = None;
    let existing = match std::fs::symlink_metadata(&gitignore_path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.file_type().is_file() {
                return Err(CoreError::SafetyBlocked(format!(
                    "Refusing to follow non-regular or symlinked .gitignore: {}",
                    gitignore_path.display()
                )));
            }
            if meta.nlink() != 1 {
                return Err(CoreError::SafetyBlocked(format!(
                    "Refusing to modify hardlinked .gitignore (nlink={}): {}",
                    meta.nlink(),
                    gitignore_path.display()
                )));
            }
            existing_identity = Some((meta.dev(), meta.ino()));
            let mut file = std::fs::OpenOptions::new()
                .read(true)
                .custom_flags(libc::O_NOFOLLOW)
                .open(&gitignore_path)?;
            let mut content = String::new();
            file.read_to_string(&mut content)?;
            Some(content)
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => return Err(CoreError::Io(e)),
    };
    let existing_lines: HashSet<&str> = existing
        .as_deref()
        .unwrap_or("")
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty() && !line.starts_with('#'))
        .collect();
    let missing: Vec<String> = profile_gitignore_rules(profile)
        .iter()
        .filter(|rule| !existing_lines.contains(**rule))
        .map(|rule| (*rule).to_string())
        .collect();
    Ok(GitignoreInspection {
        path: gitignore_path,
        identity: existing_identity,
        existing,
        missing,
    })
}

fn missing_gitignore_entries(
    repo_path: &Path,
    profile: WorkerProfile,
) -> Result<(PathBuf, Option<String>, Vec<String>)> {
    let ins = inspect_gitignore_safe(repo_path, profile)?;
    Ok((ins.path, ins.existing, ins.missing))
}

fn is_knowledge_heavy_ext(ext: &str) -> bool {
    matches!(
        ext,
        "jpg" | "jpeg" | "png" | "heic" | "mp4" | "mov" | "wav" | "aiff" | "m4a" | "psd" | "key"
            | "pptx" | "zip" | "tif" | "tiff" | "raw" | "cr2" | "nef" | "dng"
    )
}

fn is_media_marketing_footage_ext(ext: &str) -> bool {
    matches!(
        ext,
        "mov" | "mp4" | "mxf" | "braw" | "r3d" | "prores" | "pek" | "cfa" | "wav"
    )
}

fn is_media_cache_or_export_dir(name: &str) -> bool {
    matches!(
        name,
        "Adobe Premiere Pro Video Previews"
            | "Adobe Premiere Pro Audio Previews"
            | "Media Cache"
            | "Media Cache Files"
            | "Peak Files"
            | "Adobe Premiere Pro Auto-Save"
            | "Renders"
            | "Exports"
    )
}

fn is_dev_artifact_dir(name: &str, parent: Option<&Path>) -> bool {
    match name {
        "node_modules" | ".venv" | "venv" | "__pycache__" | ".next" | ".nuxt" | "DerivedData" => {
            true
        }
        "target" => parent.is_some_and(|p| p.join("Cargo.toml").is_file()),
        _ => false,
    }
}

fn sum_dir_bytes(dir: &Path) -> u64 {
    walkdir::WalkDir::new(dir)
        .follow_links(false)
        .into_iter()
        .filter_map(|e| e.ok())
        .filter(|e| !e.file_type().is_dir() && !e.file_type().is_symlink())
        .filter_map(|e| e.metadata().ok())
        .map(|m| m.len())
        .sum()
}

/// Analyze a repository's binary/artifact footprint and `.gitignore` hygiene for a `WorkerProfile`.
pub fn analyze_git_hygiene(
    repo_path: &Path,
    profile: WorkerProfile,
) -> Result<GitHygieneRecommendation> {
    if !repo_path.exists() {
        return Err(CoreError::NotFound(format!(
            "Repository path does not exist: {}",
            repo_path.display()
        )));
    }
    if !repo_path.is_dir() {
        return Err(CoreError::InvalidInput(format!(
            "Repository path is not a directory: {}",
            repo_path.display()
        )));
    }

    const ONE_MIB: u64 = 1024 * 1024;
    const TEN_MIB: u64 = 10 * ONE_MIB;

    let mut heavy_binary_bytes: u64 = 0;
    let mut heavy_binary_paths: Vec<PathBuf> = Vec::new();

    let mut it = walkdir::WalkDir::new(repo_path)
        .follow_links(false)
        .into_iter();
    while let Some(entry_res) = it.next() {
        let Ok(entry) = entry_res else {
            continue;
        };
        if entry.depth() == 0 {
            continue;
        }
        let name = entry.file_name().to_string_lossy();
        if entry.file_type().is_dir() {
            if name == ".git" {
                it.skip_current_dir();
                continue;
            }
            match profile {
                WorkerProfile::SoftwareDeveloper => {
                    if is_dev_artifact_dir(&name, entry.path().parent()) {
                        let bytes = sum_dir_bytes(entry.path());
                        heavy_binary_bytes = heavy_binary_bytes.saturating_add(bytes);
                        heavy_binary_paths.push(entry.path().to_path_buf());
                        it.skip_current_dir();
                        continue;
                    }
                }
                WorkerProfile::MediaMarketing => {
                    if is_media_cache_or_export_dir(&name) {
                        let bytes = sum_dir_bytes(entry.path());
                        heavy_binary_bytes = heavy_binary_bytes.saturating_add(bytes);
                        heavy_binary_paths.push(entry.path().to_path_buf());
                        it.skip_current_dir();
                        continue;
                    }
                }
                WorkerProfile::KnowledgeWorker => {}
            }
            continue;
        }
        if entry.file_type().is_symlink() {
            continue;
        }
        let Ok(meta) = entry.metadata() else {
            continue;
        };
        let len = meta.len();
        let ext = entry
            .path()
            .extension()
            .map(|e| e.to_string_lossy().to_ascii_lowercase())
            .unwrap_or_default();

        let flagged = match profile {
            WorkerProfile::KnowledgeWorker => len >= ONE_MIB && is_knowledge_heavy_ext(&ext),
            WorkerProfile::MediaMarketing => {
                // Keep .prproj, LUTs (.cube), scripts, and text/manifests tracked.
                len >= ONE_MIB && is_media_marketing_footage_ext(&ext)
            }
            WorkerProfile::SoftwareDeveloper => {
                len >= TEN_MIB && matches!(ext.as_str(), "zip" | "tar" | "gz" | "dmg" | "iso" | "bin" | "mp4" | "mov")
            }
        };
        if flagged {
            heavy_binary_bytes = heavy_binary_bytes.saturating_add(len);
            heavy_binary_paths.push(entry.path().to_path_buf());
        }
    }

    heavy_binary_paths.sort();
    let (_, _, suggested_gitignore_entries) = missing_gitignore_entries(repo_path, profile)?;

    let repo_name = repo_path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_else(|| "repo".into());
    let suggested_media_offload_dir = match profile {
        WorkerProfile::KnowledgeWorker if heavy_binary_bytes > 0 => {
            repo_path.parent().map(|p| p.join(format!("{repo_name}-media")))
        }
        WorkerProfile::MediaMarketing if heavy_binary_bytes > 0 => repo_path
            .parent()
            .map(|p| p.join(format!("{repo_name}-footage"))),
        _ => None,
    };

    let heavy_mib = heavy_binary_bytes as f64 / (1024.0 * 1024.0);
    let summary = match profile {
        WorkerProfile::KnowledgeWorker => {
            if heavy_binary_paths.is_empty() && suggested_gitignore_entries.is_empty() {
                "Knowledge Worker hygiene looks clean: text and Markdown stay in Git without heavy binary bloat.".into()
            } else {
                format!(
                    "Knowledge Worker: found {} heavy media/binary items ({heavy_mib:.1} MiB) that would bloat Git; {} .gitignore rules recommended.",
                    heavy_binary_paths.len(),
                    suggested_gitignore_entries.len()
                )
            }
        }
        WorkerProfile::MediaMarketing => {
            if heavy_binary_paths.is_empty() && suggested_gitignore_entries.is_empty() {
                "Media & Marketing hygiene looks clean: project files/scripts stay in Git while footage stays separate.".into()
            } else {
                format!(
                    "Media & Marketing: found {} footage/render/cache items ({heavy_mib:.1} MiB) to keep out of Git (while keeping .prproj/scripts tracked); {} .gitignore rules recommended.",
                    heavy_binary_paths.len(),
                    suggested_gitignore_entries.len()
                )
            }
        }
        WorkerProfile::SoftwareDeveloper => {
            if heavy_binary_paths.is_empty() && suggested_gitignore_entries.is_empty() {
                "Software Developer hygiene looks clean.".into()
            } else {
                format!(
                    "Software Developer: found {} heavy build/archive items ({heavy_mib:.1} MiB); {} .gitignore rules recommended.",
                    heavy_binary_paths.len(),
                    suggested_gitignore_entries.len()
                )
            }
        }
    };

    Ok(GitHygieneRecommendation {
        repo_path: repo_path.to_path_buf(),
        profile,
        heavy_binary_bytes,
        heavy_binary_paths,
        suggested_gitignore_entries,
        suggested_media_offload_dir,
        summary,
    })
}

/// Non-destructively append missing profile-specific `.gitignore` entries inside a delimited
/// `# >>> CleanTree (<profile>) >>>` block without touching existing user rules.
pub fn apply_profile_gitignore(
    repo_path: &Path,
    profile: WorkerProfile,
    dry_run: bool,
) -> Result<GitApplyGitignoreResult> {
    let ins = inspect_gitignore_safe(repo_path, profile)?;
    let (gitignore_path, expected_id, existing, added_entries) =
        (ins.path, ins.identity, ins.existing, ins.missing);
    if added_entries.is_empty() {
        return Ok(GitApplyGitignoreResult {
            gitignore_path,
            added_entries,
            preview_block: String::new(),
            applied: false,
        });
    }
    let slug = profile_slug(profile);
    let preview_block = format!(
        "# >>> CleanTree ({slug}) >>>\n{}\n# <<< CleanTree <<<\n",
        added_entries.join("\n")
    );
    if dry_run {
        return Ok(GitApplyGitignoreResult {
            gitignore_path,
            added_entries,
            preview_block,
            applied: false,
        });
    }
    let mut updated = existing.unwrap_or_default();
    if !updated.is_empty() && !updated.ends_with('\n') {
        updated.push('\n');
    }
    if !updated.is_empty() && !updated.ends_with("\n\n") {
        updated.push('\n');
    }
    updated.push_str(&preview_block);

    let tmp_path = repo_path.join(format!(
        ".gitignore.cleantree.{}.tmp",
        uuid::Uuid::new_v4().simple()
    ));
    {
        let mut tmp_file = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o644)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&tmp_path)?;
        tmp_file.write_all(updated.as_bytes())?;
        tmp_file.sync_all()?;
    }

    // Re-verify .gitignore did not turn into a symlink, hardlink, or different inode before rename.
    let current_id = match std::fs::symlink_metadata(&gitignore_path) {
        Ok(meta) => {
            if meta.file_type().is_symlink() || !meta.file_type().is_file() || meta.nlink() != 1 {
                let _ = std::fs::remove_file(&tmp_path);
                return Err(CoreError::SafetyBlocked(format!(
                    ".gitignore became a symlink or hardlink before write: {}",
                    gitignore_path.display()
                )));
            }
            Some((meta.dev(), meta.ino()))
        }
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
        Err(e) => {
            let _ = std::fs::remove_file(&tmp_path);
            return Err(CoreError::Io(e));
        }
    };
    if current_id != expected_id {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(CoreError::SafetyBlocked(format!(
            ".gitignore changed concurrently while updating: {}",
            gitignore_path.display()
        )));
    }

    if let Err(e) = std::fs::rename(&tmp_path, &gitignore_path) {
        let _ = std::fs::remove_file(&tmp_path);
        return Err(CoreError::Io(e));
    }

    Ok(GitApplyGitignoreResult {
        gitignore_path,
        added_entries,
        preview_block,
        applied: true,
    })
}

#[cfg(test)]
mod discovery_tests {
    use super::*;

    #[test]
    fn automatic_roots_preserve_deep_workspaces_and_limit_other_folders() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        for name in [
            "Library",
            "Pictures",
            "Projects",
            "unusual",
            ".t3/worktrees",
        ] {
            std::fs::create_dir_all(home.join(name)).unwrap();
        }
        std::os::unix::fs::symlink(home.join("Library"), home.join("shortcut")).unwrap();
        let defaults = || vec![home.join("Projects"), home.join(".t3/worktrees")];
        let plan = discovery_plan(&[], Some(home.clone()), defaults);
        assert_eq!(
            plan,
            discovery_plan(std::slice::from_ref(&home), Some(home.clone()), defaults)
        );
        assert_eq!(plan[&home.join("Projects")], DISCOVERY_MAX_DEPTH);
        assert_eq!(plan[&home.join(".t3/worktrees")], DISCOVERY_MAX_DEPTH);
        assert_eq!(plan[&home.join("unusual")], 1);
        assert!(!plan.contains_key(&home.join("Library")));
        assert!(!plan.contains_key(&home.join("Pictures")));
    }
}
