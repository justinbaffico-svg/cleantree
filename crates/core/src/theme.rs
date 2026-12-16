//! Theme packs: the two built-in presets (`clean`, `orchard`), custom themes on disk, and a
//! strictly validated `.zip` importer.

use crate::{CoreError, Result};
use cleantree_protocol::{ThemeCopy, ThemeIcons, ThemePack, ThemePalette};
use std::collections::HashSet;
use std::io::Read;
use std::path::{Component, Path, PathBuf};

pub const THEME_SCHEMA_VERSION: u32 = 1;
pub const MAX_ZIP_ENTRIES: usize = 64;
pub const MAX_ZIP_TOTAL_BYTES: u64 = 5 * 1024 * 1024;
pub const MAX_ZIP_ENTRY_BYTES: u64 = 1024 * 1024;
const MAX_TEXT_LEN: usize = 200;

#[allow(clippy::too_many_arguments)]
fn palette(c: [&str; 18]) -> ThemePalette {
    let s = |i: usize| c[i].to_string();
    ThemePalette {
        accent: s(0),
        surface: s(1),
        surface_secondary: s(2),
        code: s(3),
        worktree: s(4),
        regenerable: s(5),
        video: s(6),
        media: s(7),
        duplicates: s(8),
        documents: s(9),
        agent_data: s(10),
        system: s(11),
        other: s(12),
        synced: s(13),
        warning: s(14),
        danger: s(15),
        git_branch: s(16),
        dock_accent: s(17),
    }
}

fn copy(c: [&str; 13]) -> ThemeCopy {
    let s = |i: usize| c[i].to_string();
    ThemeCopy {
        complexity_simple: s(0),
        complexity_explorer: s(1),
        complexity_advanced: s(2),
        verb_scan: s(3),
        verb_clean_bloat: s(4),
        verb_dedup: s(5),
        verb_prune_worktree: s(6),
        verb_offload: s(7),
        verb_wake: s(8),
        verb_eject: s(9),
        verb_travel_sync: s(10),
        verb_forkit: s(11),
        collector_title: s(12),
    }
}

fn icons(c: [&str; 12]) -> ThemeIcons {
    let s = |i: usize| format!("sf:{}", c[i]);
    ThemeIcons {
        app: s(0),
        scan: s(1),
        rake: s(2),
        sweep: s(3),
        prune: s(4),
        dock: s(5),
        travel: s(6),
        git_tree: s(7),
        video: s(8),
        awake: s(9),
        forkit: s(10),
        collector: s(11),
    }
}

/// The two built-in presets: `clean` (macOS Storage look) and `orchard` (forest & harbor).
pub fn built_in_themes() -> Vec<ThemePack> {
    // Field order: accent, surface, surface_secondary, code, worktree, regenerable, video,
    // media, duplicates, documents, agent_data, system, other, synced, warning, danger,
    // git_branch, dock_accent.
    let clean = ThemePack {
        schema_version: THEME_SCHEMA_VERSION,
        id: "clean".into(),
        name: "Clean".into(),
        author: "CleanTree".into(),
        version: "1.0.0".into(),
        license: "MIT OR Apache-2.0".into(),
        description: "Calm, familiar colors in the style of macOS Storage settings, with plain-language labels.".into(),
        built_in: true,
        bundle_dir: None,
        light: palette([
            "#007AFF", "#FFFFFF", "#F2F2F7", "#007AFF", "#5856D6", "#FFCC00", "#FF2D55", "#AF52DE", "#FF9500",
            "#34C759", "#5AC8FA", "#8E8E93", "#C7C7CC", "#34C759", "#FF9500", "#FF3B30", "#30B0C7", "#007AFF",
        ]),
        dark: palette([
            "#0A84FF", "#1C1C1E", "#2C2C2E", "#0A84FF", "#5E5CE6", "#FFD60A", "#FF375F", "#BF5AF2", "#FF9F0A",
            "#30D158", "#64D2FF", "#98989D", "#48484A", "#30D158", "#FF9F0A", "#FF453A", "#40C8E0", "#0A84FF",
        ]),
        copy: copy([
            "Simple",
            "Explorer",
            "Advanced",
            "Scan",
            "Clean Up",
            "Remove Duplicates",
            "Remove Worktree",
            "Move to External Drive",
            "Bring Back",
            "Prepare to Eject",
            "Sync Travel Copy",
            "Clone from GitHub",
            "Review Queue",
        ]),
        icons: icons([
            "internaldrive",
            "magnifyingglass",
            "doc.on.doc",
            "trash",
            "scissors",
            "externaldrive",
            "airplane",
            "arrow.triangle.branch",
            "film",
            "bolt.fill",
            "square.and.arrow.down",
            "tray.full",
        ]),
    };
    let orchard = ThemePack {
        schema_version: THEME_SCHEMA_VERSION,
        id: "orchard".into(),
        name: "Orchard".into(),
        author: "CleanTree".into(),
        version: "1.0.0".into(),
        license: "MIT OR Apache-2.0".into(),
        description: "Forest greens, bark, autumn leaves and a harbor-blue dock. Tend your repos like an orchard.".into(),
        built_in: true,
        bundle_dir: None,
        light: palette([
            "#2DA44E", "#FBF8F1", "#F1EADB", "#2F6B3A", "#6B8E23", "#D9A21B", "#C2410C", "#8C5A3C", "#E07A2F",
            "#5F8D4E", "#3B7A78", "#7A6F64", "#B5A894", "#2DA44E", "#D97706", "#B42318", "#216E39", "#2F5D8A",
        ]),
        dark: palette([
            "#3FB950", "#161B14", "#1F261C", "#57A773", "#9BC25B", "#E8B931", "#F07A3E", "#B07D5B", "#F59E5B",
            "#7FB069", "#5FB3AE", "#8B8178", "#4A4A3F", "#3FB950", "#F0A030", "#F85149", "#56D364", "#58A6D6",
        ]),
        copy: copy([
            "Simple",
            "Explorer",
            "Full Chaos",
            "Survey the Orchard",
            "Sweep Fallen Leaves",
            "Rake Duplicates",
            "Prune Branches",
            "Dock to SSD",
            "Sail Home",
            "Cast Off",
            "Pack a Travel Sapling",
            "ForkIt onto a Drive",
            "Leaf Basket",
        ]),
        icons: icons([
            "tree.fill",
            "binoculars.fill",
            "leaf.arrow.triangle.circlepath",
            "leaf.fill",
            "scissors",
            "ferry.fill",
            "sailboat.fill",
            "tree",
            "film.stack",
            "sun.max.fill",
            "fork.knife.circle.fill",
            "basket.fill",
        ]),
    };
    vec![clean, orchard]
}

// ---------------------------------------------------------------------------
// Validation
// ---------------------------------------------------------------------------

pub fn is_valid_theme_id(id: &str) -> bool {
    !id.is_empty()
        && id.len() <= 64
        && id
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_')
}

pub fn is_valid_hex_color(s: &str) -> bool {
    s.len() == 7 && s.starts_with('#') && s[1..].chars().all(|c| c.is_ascii_hexdigit())
}

fn palette_colors(p: &ThemePalette) -> [(&'static str, &str); 18] {
    [
        ("accent", &p.accent),
        ("surface", &p.surface),
        ("surface_secondary", &p.surface_secondary),
        ("code", &p.code),
        ("worktree", &p.worktree),
        ("regenerable", &p.regenerable),
        ("video", &p.video),
        ("media", &p.media),
        ("duplicates", &p.duplicates),
        ("documents", &p.documents),
        ("agent_data", &p.agent_data),
        ("system", &p.system),
        ("other", &p.other),
        ("synced", &p.synced),
        ("warning", &p.warning),
        ("danger", &p.danger),
        ("git_branch", &p.git_branch),
        ("dock_accent", &p.dock_accent),
    ]
}

fn icon_values(i: &ThemeIcons) -> [&str; 12] {
    [
        &i.app,
        &i.scan,
        &i.rake,
        &i.sweep,
        &i.prune,
        &i.dock,
        &i.travel,
        &i.git_tree,
        &i.video,
        &i.awake,
        &i.forkit,
        &i.collector,
    ]
}

fn copy_values(c: &ThemeCopy) -> [&str; 13] {
    [
        &c.complexity_simple,
        &c.complexity_explorer,
        &c.complexity_advanced,
        &c.verb_scan,
        &c.verb_clean_bloat,
        &c.verb_dedup,
        &c.verb_prune_worktree,
        &c.verb_offload,
        &c.verb_wake,
        &c.verb_eject,
        &c.verb_travel_sync,
        &c.verb_forkit,
        &c.collector_title,
    ]
}

fn valid_icon_file_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    !name.is_empty()
        && name.len() <= 100
        && !name.starts_with('.')
        && name
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || "._-".contains(c))
        && (lower.ends_with(".svg") || lower.ends_with(".png"))
}

/// Validate a theme pack. `asset_exists(file_name)` reports whether `icons/<file_name>` is
/// part of the bundle.
pub fn validate_theme(t: &ThemePack, asset_exists: &dyn Fn(&str) -> bool) -> Result<()> {
    let bad = |m: String| Err(CoreError::InvalidInput(format!("theme: {m}")));
    if t.schema_version != THEME_SCHEMA_VERSION {
        return bad(format!(
            "unsupported schema_version {} (expected 1)",
            t.schema_version
        ));
    }
    if !is_valid_theme_id(&t.id) {
        return bad(format!(
            "invalid id {:?} (letters, digits, '-' and '_' only)",
            t.id
        ));
    }
    for (field, v) in [
        ("name", &t.name),
        ("author", &t.author),
        ("version", &t.version),
        ("license", &t.license),
        ("description", &t.description),
    ] {
        if v.chars().count() > MAX_TEXT_LEN * 4 || v.chars().any(|c| c.is_control() && c != '\n') {
            return bad(format!("{field} is too long or has control characters"));
        }
    }
    if t.name.trim().is_empty() {
        return bad("name is required".into());
    }
    for (mode, p) in [("light", &t.light), ("dark", &t.dark)] {
        for (k, v) in palette_colors(p) {
            if !is_valid_hex_color(v) {
                return bad(format!("{mode}.{k} = {v:?} is not a #RRGGBB color"));
            }
        }
    }
    for v in copy_values(&t.copy) {
        if v.trim().is_empty()
            || v.chars().count() > MAX_TEXT_LEN
            || v.chars().any(char::is_control)
        {
            return bad(format!(
                "copy label {v:?} must be 1-{MAX_TEXT_LEN} printable characters"
            ));
        }
    }
    for v in icon_values(&t.icons) {
        if let Some(sym) = v.strip_prefix("sf:") {
            if sym.is_empty()
                || sym.len() > 100
                || !sym.chars().all(|c| c.is_ascii_alphanumeric() || c == '.')
            {
                return bad(format!("invalid SF Symbol icon {v:?}"));
            }
        } else if let Some(file) = v.strip_prefix("asset:icons/") {
            if !valid_icon_file_name(file) {
                return bad(format!("invalid icon asset {v:?}"));
            }
            if !asset_exists(file) {
                return bad(format!("icon asset {v:?} is missing from the theme bundle"));
            }
        } else {
            return bad(format!("icon {v:?} must start with sf: or asset:icons/"));
        }
    }
    Ok(())
}

// ---------------------------------------------------------------------------
// Custom themes on disk
// ---------------------------------------------------------------------------

fn load_theme_dir(dir: &Path) -> Result<ThemePack> {
    let json_path = dir.join("theme.json");
    let meta = std::fs::symlink_metadata(&json_path)?;
    if !meta.is_file() || meta.len() > MAX_ZIP_ENTRY_BYTES {
        return Err(CoreError::InvalidInput(
            "theme.json missing or too large".into(),
        ));
    }
    let bytes = std::fs::read(&json_path)?;
    let mut t: ThemePack = serde_json::from_slice(&bytes)
        .map_err(|e| CoreError::InvalidInput(format!("theme.json: {e}")))?;
    let icons_dir = dir.join("icons");
    validate_theme(&t, &|f| {
        std::fs::symlink_metadata(icons_dir.join(f))
            .map(|m| m.is_file())
            .unwrap_or(false)
    })?;
    t.built_in = false;
    t.bundle_dir = Some(dir.to_path_buf());
    Ok(t)
}

/// Built-in themes followed by every valid custom theme in `custom_themes_dir/<id>/theme.json`.
/// Invalid folders are skipped.
pub fn list_all_themes(custom_themes_dir: &Path) -> Result<Vec<ThemePack>> {
    let mut themes = built_in_themes();
    let reserved: HashSet<String> = themes.iter().map(|t| t.id.clone()).collect();
    let Ok(rd) = std::fs::read_dir(custom_themes_dir) else {
        return Ok(themes);
    };
    let mut custom = Vec::new();
    for entry in rd.filter_map(|e| e.ok()) {
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') || !entry.file_type().map(|t| t.is_dir()).unwrap_or(false) {
            continue;
        }
        match load_theme_dir(&entry.path()) {
            Ok(t) if t.id == name && !reserved.contains(&t.id) => custom.push(t),
            Ok(t) => tracing::warn!("skipping theme folder {name}: id {:?} does not match", t.id),
            Err(e) => tracing::warn!("skipping invalid theme folder {name}: {e}"),
        }
    }
    custom.sort_by(|a, b| {
        a.name
            .to_lowercase()
            .cmp(&b.name.to_lowercase())
            .then(a.id.cmp(&b.id))
    });
    themes.extend(custom);
    Ok(themes)
}

// ---------------------------------------------------------------------------
// ZIP import
// ---------------------------------------------------------------------------

enum Allowed {
    ThemeJson,
    Icon(String),
    Dir,
}

fn zerr(m: impl Into<String>) -> CoreError {
    CoreError::Zip(m.into())
}

fn check_entry_name(raw: &str) -> Result<()> {
    if raw.is_empty()
        || raw.contains('\\')
        || raw.contains('\0')
        || raw.starts_with('/')
        || raw.contains(':')
    {
        return Err(zerr(format!("unsafe entry name {raw:?}")));
    }
    let path = Path::new(raw);
    if path
        .components()
        .any(|c| !matches!(c, Component::Normal(_)))
        || raw.split('/').any(|s| s == "..")
    {
        return Err(zerr(format!("path traversal in entry {raw:?}")));
    }
    Ok(())
}

fn classify_entry(raw: &str, is_dir: bool) -> Result<(String, Allowed)> {
    check_entry_name(raw)?;
    let trimmed = raw.trim_end_matches('/').to_string();
    if is_dir {
        return Ok((trimmed, Allowed::Dir));
    }
    Ok((
        trimmed.clone(),
        match trimmed.as_str() {
            "theme.json" => Allowed::ThemeJson,
            _ => {
                let parts: Vec<&str> = trimmed.split('/').collect();
                if parts.len() == 2 && parts[0] == "icons" && valid_icon_file_name(parts[1]) {
                    Allowed::Icon(parts[1].to_string())
                } else {
                    return Err(zerr(format!(
                        "entry {raw:?} is not allowed (only theme.json and icons/*.svg|png)"
                    )));
                }
            }
        },
    ))
}

fn check_icon_bytes(name: &str, data: &[u8]) -> Result<()> {
    if name.to_ascii_lowercase().ends_with(".png") {
        if !data.starts_with(b"\x89PNG\r\n\x1a\n") {
            return Err(zerr(format!("{name} is not a PNG image")));
        }
    } else {
        let text =
            std::str::from_utf8(data).map_err(|_| zerr(format!("{name} is not UTF-8 SVG")))?;
        let lower = text.to_ascii_lowercase();
        if !lower.contains("<svg") {
            return Err(zerr(format!("{name} is not an SVG image")));
        }
        for bad in [
            "<script",
            "javascript:",
            "<foreignobject",
            "<!entity",
            "onload=",
            "onclick=",
            "href=\"http",
            "href='http",
        ] {
            if lower.contains(bad) {
                return Err(zerr(format!(
                    "{name} contains disallowed SVG content ({bad})"
                )));
            }
        }
    }
    Ok(())
}

/// Import a theme `.zip` with strict validation, extracting atomically into
/// `custom_themes_dir/<id>/`. A single top-level wrapper folder is tolerated.
pub fn import_theme_zip(zip_path: &Path, custom_themes_dir: &Path) -> Result<ThemePack> {
    let file = std::fs::File::open(zip_path)?;
    if file.metadata()?.len() > MAX_ZIP_TOTAL_BYTES * 2 {
        return Err(zerr("zip file is too large"));
    }
    let mut archive =
        zip::ZipArchive::new(file).map_err(|e| zerr(format!("not a valid zip: {e}")))?;
    if archive.len() > MAX_ZIP_ENTRIES {
        return Err(zerr(format!(
            "zip has {} entries (max {MAX_ZIP_ENTRIES})",
            archive.len()
        )));
    }

    // First pass: names only, to detect an optional single wrapper folder.
    let mut names = Vec::new();
    for i in 0..archive.len() {
        let f = archive.by_index_raw(i).map_err(|e| zerr(e.to_string()))?;
        names.push(f.name().to_string());
    }
    let prefix = {
        let firsts: HashSet<&str> = names
            .iter()
            .map(|n| n.split('/').next().unwrap_or(""))
            .collect();
        let has_root_json = names.iter().any(|n| n == "theme.json");
        if !has_root_json && firsts.len() == 1 && names.iter().all(|n| n.contains('/')) {
            firsts.into_iter().next().map(|p| format!("{p}/"))
        } else {
            None
        }
    };

    let mut theme_json: Option<Vec<u8>> = None;
    let mut icons: Vec<(String, Vec<u8>)> = Vec::new();
    let mut seen = HashSet::new();
    let mut total = 0u64;
    for i in 0..archive.len() {
        let mut f = archive.by_index(i).map_err(|e| zerr(e.to_string()))?;
        let raw = f.name().to_string();
        if let Some(mode) = f.unix_mode()
            && (mode & 0o170000) == 0o120000
        {
            return Err(zerr(format!("symlink entry {raw:?} is not allowed")));
        }
        if f.is_symlink() {
            return Err(zerr(format!("symlink entry {raw:?} is not allowed")));
        }
        let rel = match &prefix {
            Some(p) => match raw.strip_prefix(p.as_str()) {
                Some("") => continue,
                Some(r) => r.to_string(),
                None => return Err(zerr(format!("unexpected entry {raw:?}"))),
            },
            None => raw.clone(),
        };
        check_entry_name(&raw)?; // the full (wrapped) path must be safe too
        let (name, kind) = classify_entry(&rel, f.is_dir())?;
        if !seen.insert(name.clone()) {
            return Err(zerr(format!("duplicate entry {name:?}")));
        }
        if let Allowed::Dir = kind {
            if name != "icons" {
                return Err(zerr(format!("folder {name:?} is not allowed")));
            }
            continue;
        }
        let declared = f.size();
        if declared > MAX_ZIP_ENTRY_BYTES {
            return Err(zerr(format!("{name} is larger than 1 MiB")));
        }
        total += declared;
        if total > MAX_ZIP_TOTAL_BYTES {
            return Err(zerr("theme is larger than 5 MiB uncompressed"));
        }
        let mut data = Vec::with_capacity(declared as usize);
        (&mut f)
            .take(MAX_ZIP_ENTRY_BYTES + 1)
            .read_to_end(&mut data)
            .map_err(|e| zerr(e.to_string()))?;
        if data.len() as u64 > MAX_ZIP_ENTRY_BYTES || data.len() as u64 != declared {
            return Err(zerr(format!("{name}: size does not match its header")));
        }
        match kind {
            Allowed::ThemeJson => theme_json = Some(data),
            Allowed::Icon(icon) => {
                check_icon_bytes(&icon, &data)?;
                icons.push((icon, data));
            }
            Allowed::Dir => {}
        }
    }

    let json = theme_json.ok_or_else(|| zerr("theme.json is missing"))?;
    let mut theme: ThemePack = serde_json::from_slice(&json)
        .map_err(|e| CoreError::InvalidInput(format!("theme.json: {e}")))?;
    let icon_names: HashSet<String> = icons.iter().map(|(n, _)| n.clone()).collect();
    validate_theme(&theme, &|f| icon_names.contains(f))?;
    if built_in_themes().iter().any(|b| b.id == theme.id) {
        return Err(CoreError::InvalidInput(format!(
            "theme id {:?} is reserved for a built-in theme",
            theme.id
        )));
    }
    theme.built_in = false;
    theme.bundle_dir = None;

    // Atomic extraction: stage in a hidden sibling folder, then rename into place.
    std::fs::create_dir_all(custom_themes_dir)?;
    let suffix = &uuid::Uuid::new_v4().simple().to_string()[..12];
    let staging = custom_themes_dir.join(format!(".import-{suffix}"));
    let write_all = || -> Result<()> {
        std::fs::create_dir(&staging)?;
        let normalized =
            serde_json::to_vec_pretty(&theme).map_err(|e| CoreError::Other(e.to_string()))?;
        std::fs::write(staging.join("theme.json"), normalized)?;
        if !icons.is_empty() {
            std::fs::create_dir(staging.join("icons"))?;
            for (n, d) in &icons {
                std::fs::write(staging.join("icons").join(n), d)?;
            }
        }
        Ok(())
    };
    if let Err(e) = write_all() {
        let _ = std::fs::remove_dir_all(&staging);
        return Err(e);
    }
    let final_dir: PathBuf = custom_themes_dir.join(&theme.id);
    let backup = custom_themes_dir.join(format!(".replaced-{suffix}"));
    let had_old = std::fs::symlink_metadata(&final_dir).is_ok();
    if had_old {
        if std::fs::symlink_metadata(&final_dir)?
            .file_type()
            .is_symlink()
        {
            let _ = std::fs::remove_dir_all(&staging);
            return Err(CoreError::SafetyBlocked(format!(
                "{} is a symlink",
                final_dir.display()
            )));
        }
        std::fs::rename(&final_dir, &backup)?;
    }
    if let Err(e) = std::fs::rename(&staging, &final_dir) {
        if had_old {
            let _ = std::fs::rename(&backup, &final_dir);
        }
        let _ = std::fs::remove_dir_all(&staging);
        return Err(e.into());
    }
    if had_old {
        let _ = std::fs::remove_dir_all(&backup);
    }
    theme.bundle_dir = Some(final_dir);
    Ok(theme)
}
