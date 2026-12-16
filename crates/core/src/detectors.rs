use crate::apfs;
use crate::scanner::{RawDirEntry, walk};
use crate::{CoreError, Result};
use chrono::{DateTime, Utc};
use cleantree_protocol::{
    BloatItem, BloatKind, FileSystemType, NleKind, NodeCategory, SafetyRating, VideoProjectInfo,
};
use rayon::prelude::*;
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::ffi::OsStr;
use std::path::{Path, PathBuf};

#[cfg(unix)]
use std::os::unix::ffi::OsStrExt;

const PREMIERE_CACHE_DIR_NAMES: &[&str] = &[
    "Adobe Premiere Pro Video Previews",
    "Adobe Premiere Pro Audio Previews",
    "Video Previews",
    "Audio Previews",
    "Media Cache",
    "Media Cache Files",
    "Peak Files",
    "Adobe Premiere Pro Auto-Save",
];

const NLE_EXTRA_CACHE_DIR_NAMES: &[&str] = &[
    "Render Files",
    "Transcoded Media",
    "CacheClip",
    "ProxyMedia",
];

const VIDEO_MEDIA_EXTENSIONS: &[&str] = &[
    "mp4", "mov", "mxf", "braw", "r3d", "mkv", "avi", "mts", "m2ts", "crm", "ari", "prores",
];

const AUDIO_MEDIA_EXTENSIONS: &[&str] = &["wav", "aif", "aiff", "flac", "mp3", "m4a", "aac"];

const PREMIERE_CACHE_FILE_EXTENSIONS: &[&str] = &["pek", "cfa"];

/// Minimum total bytes for a folder without an NLE project file to qualify as a GenericVideo project
/// (alternatively >= 3 video files of any size).
const GENERIC_VIDEO_MIN_BYTES: u64 = 50 * 1024 * 1024;
const GENERIC_VIDEO_MIN_FILE_COUNT: usize = 3;

/// Report only outermost bloat items. Their contents still contribute to size.
pub fn detect_bloat_items(roots: &[PathBuf]) -> Result<Vec<BloatItem>> {
    let mut items = Vec::new();
    for root in roots {
        validate_detector_root(root)?;
        collect_with_bloat(root, &mut items, |_, _, _, _| None::<()>);
    }
    sort_bloat(&mut items);
    Ok(items)
}

pub(crate) fn sort_bloat(items: &mut Vec<BloatItem>) {
    let mut seen = HashSet::new();
    items.retain(|item| seen.insert(item.path.clone()));
    items.sort_by(|a, b| {
        b.physical_bytes
            .cmp(&a.physical_bytes)
            .then_with(|| b.logical_bytes.cmp(&a.logical_bytes))
            .then_with(|| a.path.cmp(&b.path))
    });
}

#[derive(Default)]
struct Measurement {
    logical: u64,
    physical: u64,
    modified: Option<(i64, u32)>,
    links: Vec<((u64, u64), u64)>,
}

impl Measurement {
    fn add(&mut self, entry: &RawDirEntry) {
        self.modified = self.modified.max(entry.modified_at);
        if entry.is_file {
            self.logical = self.logical.saturating_add(entry.logical_bytes);
            if entry.hardlink_count > 1 {
                self.links
                    .push(((entry.dev, entry.inode), entry.physical_bytes));
            } else {
                self.physical = self.physical.saturating_add(entry.physical_bytes);
            }
        }
    }

    fn merge(&mut self, child: Self) {
        self.logical = self.logical.saturating_add(child.logical);
        self.physical = self.physical.saturating_add(child.physical);
        self.modified = self.modified.max(child.modified);
        self.links.extend(child.links);
    }

    fn item(mut self, path: PathBuf, spec: BloatSpec) -> BloatItem {
        let mut seen = HashSet::new();
        for (key, bytes) in self.links {
            if seen.insert(key) {
                self.physical = self.physical.saturating_add(bytes);
            }
        }
        BloatItem {
            id: deterministic_bloat_id(&path),
            parent_project: infer_parent_project(&path),
            path,
            kind: spec.kind,
            safety: spec.safety,
            description: spec.description,
            rebuild_hint: spec.rebuild_hint,
            logical_bytes: self.logical,
            physical_bytes: self.physical,
            modified_at: self
                .modified
                .and_then(|(s, ns)| format_unix_timestamp_rfc3339(s, ns)),
        }
    }
}

/// Share one listing between the duplicate-file collector and bloat detector.
/// Returning None prunes the visitor independently of bloat detection, e.g.
/// HOME/Library may contain DerivedData even though it is excluded from hashing.
pub(crate) fn collect_with_bloat<T: Send>(
    root: &Path,
    items: &mut Vec<BloatItem>,
    visit: impl Fn(&Path, &RawDirEntry, usize, &[RawDirEntry]) -> Option<T> + Sync,
) -> Vec<T> {
    let Ok(entry) = walk::root_entry(root) else {
        return Vec::new();
    };
    if entry.is_file {
        if let Some(spec) = classify_bloat_file(&entry.name_os) {
            let mut m = Measurement::default();
            m.add(&entry);
            items.push(m.item(root.to_owned(), spec));
        }
        return visit(root, &entry, 0, &[]).into_iter().collect();
    }
    if !entry.is_dir || entry.name_os == ".git" {
        return Vec::new();
    }
    struct Listing<T> {
        result: Option<T>,
        singles: Vec<BloatItem>,
        marked: Option<(PathBuf, BloatSpec)>,
        size: Measurement,
    }

    let dev = entry.dev;
    let task = (root.to_owned(), entry, 0, false, true);
    let mut rows = walk::map_tree(task, |(dir, entry, depth, inside, visiting), children| {
        let spec = if inside {
            None
        } else {
            classify_bloat_dir(&dir, &entry.name_os)
        };
        let measuring = inside || spec.is_some();
        let mut size = Measurement::default();
        let mut singles = Vec::new();
        if measuring {
            size.add(&entry);
        }
        let entries = walk::children(&dir, dev);
        let result = if visiting {
            visit(&dir, &entry, depth, &entries)
        } else {
            None
        };
        for child in entries {
            if child.is_dir {
                if measuring || child.name_os != ".git" {
                    children.push((
                        dir.join(&child.name_os),
                        child,
                        depth + 1,
                        measuring,
                        result.is_some(),
                    ));
                }
            } else if measuring {
                size.add(&child);
            } else if child.is_file
                && let Some(spec) = classify_bloat_file(&child.name_os)
            {
                let mut m = Measurement::default();
                m.add(&child);
                singles.push(m.item(dir.join(child.name_os), spec));
            }
        }
        Listing {
            result,
            singles,
            marked: spec.map(|s| (dir, s)),
            size,
        }
    });
    let mut results = Vec::new();
    while let Some((parent, listing)) = rows.pop() {
        let Listing {
            result,
            singles,
            marked,
            size,
        } = listing;
        if let Some(value) = result {
            results.push(value);
        }
        items.extend(singles);
        if let Some((dir, spec)) = marked {
            items.push(size.item(dir, spec));
        } else if let Some(i) = parent {
            rows[i].1.size.merge(size);
        }
    }
    results
}

/// Detect video editing workspaces (Premiere `.prproj`, Final Cut `.fcpxbundle`, DaVinci `.drp`,
/// or folders containing heavy raw video footage), separating irreplaceable media bytes from
/// regenerable caches/previews and emitting relink/ExFAT/symlink warnings.
pub fn detect_video_projects(roots: &[PathBuf]) -> Result<Vec<VideoProjectInfo>> {
    let mut candidates = VideoCandidates::default();
    for root in roots {
        validate_detector_root(root)?;
        if let Ok(entry) = walk::root_entry(root) {
            candidates.collect_subtree(root, &entry);
        }
    }
    Ok(candidates.inspect())
}

fn validate_detector_root(root: &Path) -> Result<()> {
    if crate::has_symlink_component(root) {
        return Err(CoreError::SafetyBlocked(format!(
            "Symlink in detector root {}",
            root.display()
        )));
    }
    if !root.exists() {
        return Err(CoreError::NotFound(format!(
            "Root path does not exist: {}",
            root.display()
        )));
    }
    Ok(())
}

/// Sparse results from a directory listing. Only project markers and direct
/// video counts survive, even when the scan's display tree is truncated.
#[derive(Default)]
pub(crate) struct VideoCandidates {
    nle: BTreeMap<PathBuf, (NleKind, Vec<PathBuf>)>,
    footage: BTreeMap<PathBuf, (usize, u64)>,
}

impl VideoCandidates {
    /// Returns whether discovery should continue into this entry.
    pub(crate) fn observe(&mut self, parent: &Path, entry: &RawDirEntry) -> bool {
        let name = entry.name_display.as_str();
        let kind = if entry.is_dir {
            if matches!(name, ".git" | "node_modules" | ".venv" | "DerivedData")
                || is_video_cache_dir_name(name)
            {
                return false;
            }
            if !has_ext_ascii(name, "fcpbundle") && !has_ext_ascii(name, "fcpxbundle") {
                return true;
            }
            NleKind::FinalCut
        } else if !entry.is_file {
            return false;
        } else if has_ext_ascii(name, "prproj") {
            NleKind::Premiere
        } else if has_ext_ascii(name, "drp") {
            NleKind::DaVinci
        } else {
            if is_video_media_file(name) {
                let stats = self.footage.entry(parent.to_owned()).or_default();
                stats.0 += 1;
                stats.1 = stats.1.saturating_add(entry.logical_bytes);
            }
            return false;
        };
        self.add_project(parent.to_owned(), kind, vec![parent.join(&entry.name_os)]);
        false
    }

    fn add_project(&mut self, root: PathBuf, kind: NleKind, files: Vec<PathBuf>) {
        let slot = self.nle.entry(root).or_insert_with(|| (kind, Vec::new()));
        if kind == NleKind::Premiere {
            slot.0 = kind;
        }
        slot.1.extend(files);
    }

    pub(crate) fn merge(&mut self, other: Self) {
        for (root, (kind, files)) in other.nle {
            self.add_project(root, kind, files);
        }
        for (root, (count, bytes)) in other.footage {
            let stats = self.footage.entry(root).or_default();
            stats.0 += count;
            stats.1 = stats.1.saturating_add(bytes);
        }
    }

    pub(crate) fn collect_subtree(&mut self, root: &Path, entry: &RawDirEntry) {
        if !self.observe(root.parent().unwrap_or(root), entry) {
            return;
        }
        for (_, found) in walk::map_tree(root.to_owned(), |dir, children| {
            let mut local = Self::default();
            for child in walk::children(&dir, entry.dev) {
                if local.observe(&dir, &child) {
                    children.push(dir.join(child.name_os));
                }
            }
            local
        }) {
            self.merge(found);
        }
    }

    pub(crate) fn inspect(self) -> Vec<VideoProjectInfo> {
        struct CandidateRoot {
            root: PathBuf,
            nle_kind: NleKind,
            project_files: Vec<PathBuf>,
        }
        let mut nle_candidates: Vec<CandidateRoot> = Vec::new();
        let Self {
            nle: nle_root_map,
            footage: folder_video_stats,
        } = self;

        // Deduplicate nested NLE roots (keep outermost project root).
        let mut nle_roots_sorted: Vec<(PathBuf, NleKind, Vec<PathBuf>)> = nle_root_map
            .into_iter()
            .map(|(root, (kind, files))| (root, kind, files))
            .collect();
        nle_roots_sorted.sort_by_key(|(r, _, _)| r.components().count());

        let mut claimed_roots: Vec<PathBuf> = Vec::new();
        for (root, kind, files) in nle_roots_sorted {
            if let Some(existing) = nle_candidates
                .iter_mut()
                .find(|c| root.starts_with(&c.root))
            {
                existing.project_files.extend(files);
            } else {
                claimed_roots.push(root.clone());
                nle_candidates.push(CandidateRoot {
                    root,
                    nle_kind: kind,
                    project_files: files,
                });
            }
        }

        // Add GenericVideo folders that are not inside any claimed NLE project root.
        for (folder, (count, bytes)) in folder_video_stats {
            if bytes < GENERIC_VIDEO_MIN_BYTES && count < GENERIC_VIDEO_MIN_FILE_COUNT {
                continue;
            }
            if claimed_roots.iter().any(|r| folder.starts_with(r)) {
                continue;
            }
            // Avoid double-reporting nested generic video folders.
            if nle_candidates.iter().any(|c| folder.starts_with(&c.root)) {
                continue;
            }
            claimed_roots.push(folder.clone());
            nle_candidates.push(CandidateRoot {
                root: folder,
                nle_kind: NleKind::GenericVideo,
                project_files: Vec::new(),
            });
        }

        let mut projects: Vec<_> = nle_candidates
            .into_par_iter()
            .filter(|c| !crate::has_symlink_component(&c.root))
            .map(|c| inspect_video_project(&c.root, c.nle_kind, c.project_files))
            .collect();

        projects.sort_by(|a, b| {
            let total_b = b.media_bytes.saturating_add(b.regenerable_cache_bytes);
            let total_a = a.media_bytes.saturating_add(a.regenerable_cache_bytes);
            total_b.cmp(&total_a).then_with(|| a.root.cmp(&b.root))
        });

        projects
    }
}

fn inspect_video_project(
    root: &Path,
    nle_kind: NleKind,
    mut project_files: Vec<PathBuf>,
) -> VideoProjectInfo {
    project_files.sort();
    project_files.dedup();

    #[derive(Default)]
    struct Inspection {
        media: u64,
        cache: u64,
        paths: Vec<PathBuf>,
        symlinks: bool,
        autosave: bool,
        apple_double: bool,
    }
    let mut media_bytes = 0u64;
    let mut regenerable_cache_bytes = 0u64;
    let mut cache_paths = BTreeSet::new();
    let mut has_symlinks = false;
    let mut has_autosave = false;
    let mut has_apple_double = false;
    if let Ok(entry) = walk::root_entry(root)
        && entry.is_dir
    {
        let results = walk::map_tree((root.to_owned(), false), |(dir, cache), children| {
            let mut result = Inspection::default();
            for item in walk::children(&dir, entry.dev) {
                let name = &item.name_display;
                if item.is_dir {
                    if !cache && name == ".git" {
                        continue;
                    }
                    let path = dir.join(item.name_os);
                    let is_cache = cache || is_video_cache_dir_name(name);
                    if !cache && is_cache {
                        result.autosave |=
                            name.eq_ignore_ascii_case("Adobe Premiere Pro Auto-Save");
                        result.paths.push(path.clone());
                    }
                    children.push((path, is_cache));
                } else if cache {
                    if item.is_file {
                        result.cache = result.cache.saturating_add(item.logical_bytes);
                    }
                } else if item.is_symlink {
                    result.symlinks = true;
                } else if item.is_file {
                    result.apple_double |= name.starts_with("._") && name.len() > 2;
                    if is_premiere_cache_file(name) {
                        result.cache = result.cache.saturating_add(item.logical_bytes);
                        result.paths.push(dir.join(item.name_os));
                    } else if is_video_media_file(name) || is_audio_media_file(name) {
                        result.media = result.media.saturating_add(item.logical_bytes);
                    }
                }
            }
            result
        });
        for (_, result) in results {
            media_bytes = media_bytes.saturating_add(result.media);
            regenerable_cache_bytes = regenerable_cache_bytes.saturating_add(result.cache);
            cache_paths.extend(result.paths);
            has_symlinks |= result.symlinks;
            has_autosave |= result.autosave;
            has_apple_double |= result.apple_double;
        }
    }

    let mut relink_warnings = Vec::new();
    match nle_kind {
        NleKind::Premiere => {
            relink_warnings.push(
                "Premiere Pro (.prproj) stores absolute/relative media references; moving footage separately will trigger 'Link Media' prompts on next open."
                    .to_string(),
            );
        }
        NleKind::FinalCut => {
            relink_warnings.push(
                "Final Cut Pro (.fcpxbundle) libraries may reference external media; move the library together with external footage or consolidate first."
                    .to_string(),
            );
        }
        NleKind::DaVinci => {
            relink_warnings.push(
                "DaVinci Resolve project files require relinking media pools if footage paths change."
                    .to_string(),
            );
        }
        NleKind::GenericVideo => {
            relink_warnings.push(
                "Video footage folder: verify no external NLE project (.prproj/.drp/.fcpxbundle) references these clips before moving."
                    .to_string(),
            );
        }
    }

    if apfs::fs_type_for_path(root) == FileSystemType::ExFat {
        relink_warnings.push(
            "Located on an ExFAT volume: no APFS Copy-on-Write or symlink support; macOS may leave ._ AppleDouble sidecars alongside footage."
                .to_string(),
        );
    }

    if has_symlinks {
        relink_warnings.push(
            "Project contains symbolic links; moving across drives or onto ExFAT can break linked media assets."
                .to_string(),
        );
    }

    if has_autosave {
        relink_warnings.push(
            "Contains Adobe Premiere Pro Auto-Save backups; review before cleaning if you need recent project history."
                .to_string(),
        );
    }

    if has_apple_double {
        relink_warnings.push(
            "Contains macOS AppleDouble (._*) sidecar files that can be safely pruned.".to_string(),
        );
    }

    let name = root
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| root.display().to_string());

    VideoProjectInfo {
        root: root.to_path_buf(),
        name,
        nle_kind,
        project_files,
        media_bytes,
        regenerable_cache_bytes,
        cache_paths: cache_paths.into_iter().collect(),
        relink_warnings,
    }
}

struct BloatSpec {
    kind: BloatKind,
    safety: SafetyRating,
    description: String,
    rebuild_hint: String,
}

fn classify_bloat_dir(path: &Path, name: &OsStr) -> Option<BloatSpec> {
    let name_str = name.to_string_lossy();

    if name_str == "node_modules" {
        let rebuild_hint = detect_js_package_manager_hint(path.parent());
        return Some(BloatSpec {
            kind: BloatKind::NodeModules,
            safety: SafetyRating::Safe,
            description: "JavaScript/TypeScript dependencies (node_modules); fully regenerable from package.json and lockfile.".into(),
            rebuild_hint,
        });
    }

    if name_str == "target" {
        if let Some(parent) = path.parent()
            && has_file(parent, "Cargo.toml")
        {
            return Some(BloatSpec {
                kind: BloatKind::CargoTarget,
                safety: SafetyRating::Safe,
                description: "Rust Cargo build cache (target/); fully regenerable by recompiling the crate or workspace.".into(),
                rebuild_hint: "cargo build".into(),
            });
        }
        return None;
    }

    if name_str == ".venv"
        || (name_str == "venv" && is_python_venv_dir(path))
        || name_str == "__pycache__"
        || name_str == ".pytest_cache"
        || name_str == ".mypy_cache"
        || name_str == ".ruff_cache"
    {
        let (description, rebuild_hint) = if name_str == ".venv" || name_str == "venv" {
            (
                "Python virtual environment; regenerable from pyproject.toml or requirements.txt."
                    .into(),
                "python3 -m venv .venv && pip install -r requirements.txt".into(),
            )
        } else {
            (
                format!(
                    "Python cache directory ({name_str}); automatically regenerated on next run."
                ),
                "Regenerated automatically by Python".into(),
            )
        };
        return Some(BloatSpec {
            kind: BloatKind::PythonVenv,
            safety: SafetyRating::Safe,
            description,
            rebuild_hint,
        });
    }

    if matches!(
        name_str.as_ref(),
        ".next" | ".nuxt" | ".turbo" | ".svelte-kit" | ".parcel-cache" | ".vite"
    ) {
        let rebuild_hint = detect_js_build_hint(path.parent());
        return Some(BloatSpec {
            kind: BloatKind::NextBuild,
            safety: SafetyRating::Safe,
            description: format!(
                "Web framework build cache ({name_str}); fully regenerable by rebuilding the app."
            ),
            rebuild_hint,
        });
    }

    if name_str == "DerivedData" && is_xcode_derived_data(path) {
        return Some(BloatSpec {
            kind: BloatKind::XcodeDerivedData,
            safety: SafetyRating::Safe,
            description: "Xcode intermediate build artifacts and symbol indexes (DerivedData); automatically rebuilt by Xcode.".into(),
            rebuild_hint: "Rebuilt automatically on next Xcode build".into(),
        });
    }

    // AI agent cache paths: ~/.t3/caches, ~/.codex/cache, ~/.claude/file-history
    if let Some(parent_name) = path
        .parent()
        .and_then(|p| p.file_name())
        .map(|n| n.to_string_lossy())
    {
        if parent_name == ".t3" && name_str == "caches" {
            return Some(BloatSpec {
                kind: BloatKind::AgentCache,
                safety: SafetyRating::Safe,
                description: "T3 Code local cache (~/.t3/caches); safely regenerable on demand."
                    .into(),
                rebuild_hint: "Regenerated automatically by T3 Code".into(),
            });
        }
        if parent_name == ".codex" && name_str == "cache" {
            return Some(BloatSpec {
                kind: BloatKind::AgentCache,
                safety: SafetyRating::Safe,
                description:
                    "Codex CLI local cache (~/.codex/cache); safely regenerable on demand.".into(),
                rebuild_hint: "Regenerated automatically by Codex CLI".into(),
            });
        }
        if parent_name == ".claude" && name_str == "file-history" {
            return Some(BloatSpec {
                kind: BloatKind::AgentCache,
                safety: SafetyRating::Review,
                description: "Claude Code historical file edit snapshots (~/.claude/file-history); review before pruning if you need past rollbacks.".into(),
                rebuild_hint: "Historical snapshots only; new sessions recreate as needed".into(),
            });
        }
    }

    if PREMIERE_CACHE_DIR_NAMES
        .iter()
        .any(|d| d.eq_ignore_ascii_case(&name_str))
    {
        let is_autosave = name_str.eq_ignore_ascii_case("Adobe Premiere Pro Auto-Save");
        return Some(BloatSpec {
            kind: BloatKind::PremiereCache,
            safety: if is_autosave {
                SafetyRating::Review
            } else {
                SafetyRating::Safe
            },
            description: if is_autosave {
                "Adobe Premiere Pro Auto-Save backup folder; review before deleting if you rely on older project revisions.".into()
            } else {
                format!(
                    "Adobe Premiere Pro regenerable cache/previews ({name_str}); safely rebuilt when reopening the project."
                )
            },
            rebuild_hint: if is_autosave {
                "Keep latest .prproj before pruning old auto-saves".into()
            } else {
                "Rebuilt automatically by Premiere Pro on project open".into()
            },
        });
    }

    None
}

fn classify_bloat_file(name: &OsStr) -> Option<BloatSpec> {
    #[cfg(unix)]
    let is_apple_double = {
        let bytes = name.as_bytes();
        bytes.len() > 2 && bytes.starts_with(b"._")
    };
    #[cfg(not(unix))]
    let is_apple_double = {
        let s = name.to_string_lossy();
        s.len() > 2 && s.starts_with("._")
    };

    if is_apple_double {
        return Some(BloatSpec {
            kind: BloatKind::AppleDouble,
            safety: SafetyRating::Safe,
            description:
                "macOS AppleDouble resource-fork metadata sidecar (._*); commonly left on ExFAT/FAT drives."
                    .into(),
            rebuild_hint: "Safe to delete; macOS recreates Finder metadata if needed".into(),
        });
    }

    let name_str = name.to_string_lossy();
    if is_premiere_cache_file(&name_str) {
        return Some(BloatSpec {
            kind: BloatKind::PremiereCache,
            safety: SafetyRating::Safe,
            description: format!(
                "Adobe Premiere Pro audio peak/conformed cache file ({name_str}); automatically regenerated on project open."
            ),
            rebuild_hint: "Rebuilt automatically by Premiere Pro".into(),
        });
    }

    None
}

fn detect_js_package_manager_hint(parent: Option<&Path>) -> String {
    if let Some(dir) = parent {
        if has_file(dir, "pnpm-lock.yaml") {
            return "pnpm install".into();
        }
        if has_file(dir, "bun.lockb") || has_file(dir, "bun.lock") {
            return "bun install".into();
        }
        if has_file(dir, "yarn.lock") {
            return "yarn install".into();
        }
    }
    "npm install".into()
}

fn detect_js_build_hint(parent: Option<&Path>) -> String {
    if let Some(dir) = parent {
        if has_file(dir, "pnpm-lock.yaml") {
            return "pnpm build".into();
        }
        if has_file(dir, "bun.lockb") || has_file(dir, "bun.lock") {
            return "bun run build".into();
        }
        if has_file(dir, "yarn.lock") {
            return "yarn build".into();
        }
    }
    "npm run build".into()
}

fn has_file(dir: &Path, name: &str) -> bool {
    dir.join(name).symlink_metadata().is_ok_and(|m| m.is_file())
}

fn is_python_venv_dir(path: &Path) -> bool {
    let bin = path.join("bin");
    let scripts = path.join("Scripts");
    // Virtual environments commonly link their interpreter. The presence of
    // that entry is enough, without resolving it or a symlinked bin directory.
    has_file(path, "pyvenv.cfg")
        || (bin.symlink_metadata().is_ok_and(|m| m.is_dir())
            && (bin.join("python").symlink_metadata().is_ok()
                || bin.join("python3").symlink_metadata().is_ok()))
        || (scripts.symlink_metadata().is_ok_and(|m| m.is_dir())
            && has_file(&scripts, "python.exe"))
}

fn is_xcode_derived_data(path: &Path) -> bool {
    let parent_is_xcode = path
        .parent()
        .and_then(|p| p.file_name())
        .map(|n| n.to_string_lossy().eq_ignore_ascii_case("Xcode"))
        .unwrap_or(false);
    parent_is_xcode
        || path
            .join("ModuleCache.noindex")
            .symlink_metadata()
            .is_ok_and(|m| m.is_dir())
        || has_file(path, "info.plist")
}

fn is_video_cache_dir_name(name: &str) -> bool {
    PREMIERE_CACHE_DIR_NAMES
        .iter()
        .chain(NLE_EXTRA_CACHE_DIR_NAMES.iter())
        .any(|d| d.eq_ignore_ascii_case(name))
}

fn is_premiere_cache_file(name: &str) -> bool {
    PREMIERE_CACHE_FILE_EXTENSIONS
        .iter()
        .any(|ext| has_ext_ascii(name, ext))
}

pub(crate) fn is_video_media_file(name: &str) -> bool {
    name.rsplit_once('.').is_some_and(|(stem, found)| {
        !stem.is_empty()
            && VIDEO_MEDIA_EXTENSIONS
                .iter()
                .any(|ext| found.eq_ignore_ascii_case(ext))
    })
}

fn is_audio_media_file(name: &str) -> bool {
    AUDIO_MEDIA_EXTENSIONS
        .iter()
        .any(|ext| has_ext_ascii(name, ext))
}

fn has_ext_ascii(name: &str, ext: &str) -> bool {
    match name.rsplit_once('.') {
        Some((stem, found)) if !stem.is_empty() => found.eq_ignore_ascii_case(ext),
        _ => false,
    }
}

fn infer_parent_project(path: &Path) -> Option<String> {
    path.parent()
        .and_then(|p| p.file_name())
        .map(|n| n.to_string_lossy().into_owned())
        .filter(|s| !s.is_empty())
}

fn deterministic_bloat_id(path: &Path) -> String {
    #[cfg(unix)]
    let bytes = path.as_os_str().as_bytes();
    #[cfg(not(unix))]
    let owned = path.to_string_lossy().into_owned();
    #[cfg(not(unix))]
    let bytes = owned.as_bytes();

    let hash = blake3::hash(bytes).to_hex();
    format!("bloat-{}", &hash[..12])
}

pub(crate) fn format_unix_timestamp_rfc3339(secs: i64, nsecs: u32) -> Option<String> {
    DateTime::<Utc>::from_timestamp(secs, nsecs).map(|dt| dt.to_rfc3339())
}

/// Semantic category and badges for a directory based on its name and immediate marker files.
pub(crate) fn classify_directory_semantics(
    path: &Path,
    name: &str,
    listing: Option<&[RawDirEntry]>,
) -> (Option<NodeCategory>, Vec<String>) {
    let mut badges = Vec::new();
    let os_name = OsStr::new(name);

    if let Some(spec) = classify_bloat_dir(path, os_name) {
        badges.push("regenerable".to_string());
        match spec.kind {
            BloatKind::AgentCache => return (Some(NodeCategory::AgentData), badges),
            BloatKind::PremiereCache => {
                badges.push("premiere_cache".to_string());
                return (Some(NodeCategory::RegenerableCache), badges);
            }
            _ => return (Some(NodeCategory::RegenerableCache), badges),
        }
    }

    if matches!(
        name,
        ".t3" | ".codex" | ".claude" | ".cursor" | ".antigravity" | ".gemini"
    ) {
        badges.push("agent_data".to_string());
        return (Some(NodeCategory::AgentData), badges);
    }

    if has_ext_ascii(name, "fcpbundle") || has_ext_ascii(name, "fcpxbundle") {
        badges.push("video_project".to_string());
        return (Some(NodeCategory::VideoProject), badges);
    }

    // Full scans already have the listing, including hidden entries. Patching
    // an ancestor only needs the marker, not another directory read.
    let marker = match listing {
        Some(entries) => entries
            .iter()
            .find(|e| e.name_os == ".git")
            .map(|e| (e.is_file, e.is_dir)),
        None => path
            .join(".git")
            .symlink_metadata()
            .ok()
            .map(|m| (m.is_file(), m.is_dir())),
    };
    match marker {
        Some((true, _)) => {
            badges.push("git_worktree".to_owned());
            return (Some(NodeCategory::Worktree), badges);
        }
        Some((_, true)) => {
            badges.push("git_repo".to_owned());
            return (Some(NodeCategory::Code), badges);
        }
        _ => {}
    }

    (None, badges)
}

/// Semantic category and badges for a regular file or symlink based on its name/extension.
pub(crate) fn classify_file_semantics(name: &str) -> (NodeCategory, Vec<String>) {
    let mut badges = Vec::new();

    if name.len() > 2 && name.starts_with("._") {
        badges.push("apple_double".to_string());
        badges.push("regenerable".to_string());
        return (NodeCategory::RegenerableCache, badges);
    }

    if name == ".DS_Store" || is_premiere_cache_file(name) {
        badges.push("regenerable".to_string());
        return (NodeCategory::RegenerableCache, badges);
    }

    if has_ext_ascii(name, "prproj") || has_ext_ascii(name, "drp") || has_ext_ascii(name, "fcpxml")
    {
        badges.push("video_project".to_string());
        return (NodeCategory::VideoProject, badges);
    }

    let ext = name
        .rsplit_once('.')
        .map(|(_, e)| e.to_ascii_lowercase())
        .unwrap_or_default();

    let cat = match ext.as_str() {
        // Code & configuration
        "rs" | "ts" | "tsx" | "js" | "jsx" | "mjs" | "cjs" | "py" | "go" | "swift" | "c" | "cc"
        | "cpp" | "h" | "hpp" | "m" | "mm" | "java" | "kt" | "kts" | "rb" | "php" | "sh"
        | "zsh" | "bash" | "toml" | "yaml" | "yml" | "json" | "jsonc" | "html" | "css" | "scss"
        | "sql" | "graphql" | "proto" | "md" | "mdx" | "lock" | "xml" | "gradle" | "cmake" => {
            NodeCategory::Code
        }
        // Media (video, audio, images, design)
        "mp4" | "mov" | "mxf" | "braw" | "r3d" | "mkv" | "avi" | "mts" | "m2ts" | "crm" | "ari"
        | "prores" | "wav" | "aif" | "aiff" | "flac" | "mp3" | "m4a" | "aac" | "ogg" | "png"
        | "jpg" | "jpeg" | "heic" | "heif" | "webp" | "gif" | "tiff" | "tif" | "bmp" | "svg"
        | "raw" | "cr2" | "cr3" | "nef" | "arw" | "dng" | "psd" | "ai" | "fig" | "sketch" => {
            NodeCategory::Media
        }
        // Documents
        "pdf" | "doc" | "docx" | "xls" | "xlsx" | "ppt" | "pptx" | "pages" | "numbers" | "key"
        | "txt" | "rtf" | "csv" | "tsv" | "epub" | "odt" | "ods" => NodeCategory::Documents,
        // Archives & disk images
        "zip" | "tar" | "gz" | "tgz" | "bz2" | "xz" | "7z" | "rar" | "dmg" | "iso" | "pkg"
        | "zst" | "lz4" => NodeCategory::Archive,
        // Regenerable intermediates
        "pyc" | "pyo" | "o" | "obj" | "d" | "rlib" | "rmeta" | "bc" | "tsbuildinfo" => {
            NodeCategory::RegenerableCache
        }
        // System & binaries
        "dylib" | "so" | "dll" | "exe" | "kext" | "plist" | "framework" => NodeCategory::System,
        _ => NodeCategory::Other,
    };

    (cat, badges)
}

pub(crate) fn category_key(cat: NodeCategory) -> &'static str {
    match cat {
        NodeCategory::Code => "code",
        NodeCategory::Worktree => "worktree",
        NodeCategory::RegenerableCache => "regenerable_cache",
        NodeCategory::VideoProject => "video_project",
        NodeCategory::Media => "media",
        NodeCategory::Documents => "documents",
        NodeCategory::Archive => "archive",
        NodeCategory::AgentData => "agent_data",
        NodeCategory::System => "system",
        NodeCategory::Other => "other",
    }
}
