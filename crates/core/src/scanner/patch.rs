use super::*;

/// Apply directory invalidations to a cached scan. The same recursion and
/// filesystem boundary as a full scan are used at the original tree depth.
pub fn patch_scan_summary(
    previous: &ScanSummary,
    req: &ScanRequest,
    dirty_paths: &[PathBuf],
    cancel: &AtomicBool,
    on_progress: Option<ProgressCallback<'_>>,
) -> Result<ScanSummary> {
    check_cancelled(cancel)?;
    let started = Instant::now();
    let full = || scan_paths_cancellable(req, cancel, on_progress);
    let canonical = |roots: &[PathBuf]| -> Option<Vec<PathBuf>> {
        let mut paths: Vec<_> = roots
            .iter()
            .map(|r| {
                if crate::has_symlink_component(r) {
                    None
                } else {
                    r.canonicalize().ok()
                }
            })
            .collect::<Option<_>>()?;
        paths.sort();
        Some(paths)
    };
    let cached: Vec<_> = previous.roots.iter().map(|n| n.path.clone()).collect();
    let Some(requested) = canonical(&req.roots) else {
        return full();
    };
    if canonical(&cached).as_ref() != Some(&requested) {
        return full();
    }
    if previous.patch_metadata.as_ref().is_some_and(|m| {
        let old = &m.request;
        old.max_depth != req.max_depth
            || old.include_hidden != req.include_hidden
            || old.detect_video != req.detect_video
            || old.detect_apfs_snapshots != req.detect_apfs_snapshots
    }) {
        return full();
    }

    let mut next = previous.clone();
    let id = uuid::Uuid::new_v4().to_string();
    let mut ctx = ScanContext::new(&id, req, ScannerBackend::Auto, cancel, on_progress);
    // Video projects can enclose the invalidation. Refresh those roots below.
    ctx.detect_video = false;
    let mut changed = BTreeSet::new();
    let mut sorted: Vec<_> = dirty_paths.iter().collect();
    sorted.sort();
    for node in &mut next.roots {
        let canon = node.path.canonicalize()?;
        let mut targets = BTreeSet::new();
        let root = fallback::metadata_to_entry(&node.path, node.name.clone().into())?;
        let mut last: Option<&Path> = None;
        for &dirty in &sorted {
            if last.is_some_and(|p| dirty.starts_with(p)) {
                continue;
            }
            check_cancelled(cancel)?;
            let relative = dirty
                .strip_prefix(&node.path)
                .or_else(|_| dirty.strip_prefix(&canon))
                .or_else(|_| {
                    req.roots
                        .iter()
                        .find_map(|r| {
                            let rel = dirty.strip_prefix(r).ok()?;
                            (r.canonicalize().ok()? == canon).then_some(rel)
                        })
                        .ok_or(())
                });
            let Ok(rel) = relative else { continue };
            if rel
                .components()
                .any(|c| matches!(c, std::path::Component::ParentDir))
            {
                continue;
            }
            last = Some(dirty);
            let mut current = &*node;
            for component in rel.iter() {
                let Some(child) = current
                    .children
                    .iter()
                    .find(|n| n.is_dir && n.path.file_name() == Some(component))
                else {
                    break;
                };
                // Stop before any replaced directory, symlink, or missing path.
                if !fallback::metadata_to_entry(&child.path, child.name.clone().into())
                    .is_ok_and(|m| m.is_dir && m.dev == root.dev && Some(m.inode) == child.inode)
                {
                    break;
                }
                current = child;
            }
            targets.insert(current.path.clone());
        }
        if targets.is_empty() {
            continue;
        }
        // Missing attribution in legacy truncated scans, or hardlinks spanning
        // changed and unchanged subtrees, require global block accounting.
        if previous.patch_metadata.as_ref().is_none_or(|m| {
            m.hardlink_dirs
                .iter()
                .any(|d| d.ancestors().any(|a| targets.contains(a)))
        }) {
            return full();
        }
        ctx.current_root_dev = root.dev;
        if !root.is_dir || !node.is_dir || Some(root.inode) != node.inode {
            targets.insert(node.path.clone());
        }
        let ancestors: HashSet<_> = targets.iter().flat_map(|p| p.ancestors().skip(1)).collect();
        patch_node(node, 0, None, &targets, &ancestors, &mut ctx, &mut changed)?;
    }

    if !changed.is_empty() {
        if !ctx.seen_hardlinks.is_empty() {
            return full();
        }
        let meta = next.patch_metadata.as_mut().unwrap();
        meta.truncated_categories
            .retain(|p, _| !p.ancestors().any(|a| changed.contains(a)));
        meta.truncated_categories
            .append(&mut ctx.truncated_categories);
        ctx.category_totals.clear();
        next.total_files = 0;
        next.total_dirs = 0;
        next.total_logical_bytes = 0;
        next.total_physical_bytes = 0;
        for root in &next.roots {
            next.total_logical_bytes = next.total_logical_bytes.saturating_add(root.logical_bytes);
            next.total_physical_bytes = next
                .total_physical_bytes
                .saturating_add(root.physical_bytes);
            next.total_files += root.file_count;
            next.total_dirs += root.dir_count + u64::from(root.is_dir);
            count_categories(root, meta, &mut ctx);
        }
        next.category_totals = std::mem::take(&mut ctx.category_totals);
        if req.detect_video {
            let mut roots = BTreeSet::new();
            for path in &changed {
                let project = previous
                    .video_projects
                    .iter()
                    .find(|p| path.starts_with(&p.root));
                roots.insert(project.map(|p| &p.root).unwrap_or(path).clone());
            }
            next.video_projects
                .retain(|p| !p.root.ancestors().any(|a| roots.contains(a)));
            next.video_projects.extend(detectors::detect_video_projects(
                &roots.into_iter().collect::<Vec<_>>(),
            )?);
            next.video_projects.sort_by_key(|p| {
                (
                    std::cmp::Reverse(p.media_bytes.saturating_add(p.regenerable_cache_bytes)),
                    p.root.clone(),
                )
            });
        }
        if req.detect_apfs_snapshots {
            next.apfs_snapshots = collect_apfs_snapshots(&req.roots, &mut ctx.warnings);
        }
        next.warnings.append(&mut ctx.warnings);
        ctx.emit_progress_now(None);
    }
    check_cancelled(cancel)?;
    next.scan_id = id;
    next.scanned_at = Utc::now().to_rfc3339();
    next.duration_ms = started.elapsed().as_millis() as u64;
    next.incremental_used = true;
    next.rescanned_subtrees = changed.len() as u64;
    Ok(next)
}

fn count_categories(node: &DirNode, meta: &ScanPatchMetadata, ctx: &mut ScanContext<'_>) {
    if !node.is_dir {
        ctx.record_category_bytes(node.category, node.physical_bytes);
    } else if let Some(counts) = meta.truncated_categories.get(&node.path) {
        for (key, bytes) in counts {
            *ctx.category_totals.entry(key.clone()).or_default() += bytes;
        }
    } else {
        for child in &node.children {
            count_categories(child, meta, ctx);
        }
    }
}

fn patch_node(
    node: &mut DirNode,
    depth: usize,
    inherited: Option<NodeCategory>,
    targets: &BTreeSet<PathBuf>,
    ancestors: &HashSet<&Path>,
    ctx: &mut ScanContext<'_>,
    changed: &mut BTreeSet<PathBuf>,
) -> Result<()> {
    check_cancelled(ctx.cancel)?;
    let entry = fallback::metadata_to_entry(&node.path, node.name.clone().into())?;
    if targets.contains(&node.path) {
        changed.insert(node.path.clone());
        *node = if depth == 0 {
            scan_root_entry(&node.path, ctx)?
        } else if entry.is_dir && entry.dev == ctx.current_root_dev {
            scan_dir(&node.path, entry, depth, inherited, ctx)?
        } else {
            return Err(CoreError::SafetyBlocked(
                "Subtree changed during scan".into(),
            ));
        };
        return Ok(());
    }
    if !entry.is_dir || entry.dev != ctx.current_root_dev {
        return Err(CoreError::SafetyBlocked(
            "Ancestor changed during scan".into(),
        ));
    }
    let (own, _) = detectors::classify_directory_semantics(&node.path, &node.name, None);
    let inherited_child = child_category(own, inherited);
    node.logical_bytes = 0;
    node.physical_bytes = 0;
    node.file_count = 0;
    node.dir_count = 0;
    let mut created = entry.created_at;
    let mut modified = entry.modified_at;
    let mut weights = BTreeMap::new();
    for child in &mut node.children {
        if targets.contains(&child.path) || ancestors.contains(child.path.as_path()) {
            patch_node(
                child,
                depth + 1,
                inherited_child,
                targets,
                ancestors,
                ctx,
                changed,
            )?;
        }
        node.logical_bytes = node.logical_bytes.saturating_add(child.logical_bytes);
        node.physical_bytes = node.physical_bytes.saturating_add(child.physical_bytes);
        node.file_count += child.file_count;
        node.dir_count += child.dir_count + u64::from(child.is_dir);
        created = min_ts(created, parse_ts(&child.created_at));
        modified = max_ts(modified, parse_ts(&child.modified_at));
        let weight = child.logical_bytes.max(child.physical_bytes);
        if weight > 0 {
            let slot = weights.entry(child.category).or_insert(0u64);
            *slot = slot.saturating_add(weight);
        }
    }
    sort_children(&mut node.children);
    node.created_at = created.and_then(|(s, n)| detectors::format_unix_timestamp_rfc3339(s, n));
    node.modified_at = modified.and_then(|(s, n)| detectors::format_unix_timestamp_rfc3339(s, n));
    node.category = own
        .or_else(|| {
            node.badges
                .iter()
                .any(|b| b == "video_project")
                .then_some(NodeCategory::VideoProject)
        })
        .or(inherited)
        .unwrap_or_else(|| dominant_child_category(&weights));
    Ok(())
}

fn parse_ts(value: &Option<String>) -> Option<(i64, u32)> {
    let dt = chrono::DateTime::parse_from_rfc3339(value.as_ref()?).ok()?;
    Some((dt.timestamp(), dt.timestamp_subsec_nanos()))
}
