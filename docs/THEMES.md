# CleanTree theme packs

CleanTree reads a ZIP containing `theme.json` at the archive root. Start with the [Farmyard example](../themes/examples/farm-theme.zip) or regenerate it with `python3 scripts/generate-sample-theme.py`.

## Theme manifest

Use `schema_version: 1` and a stable `id` such as `farmyard`. Give the theme a `name`, `author`, `version`, `license`, and `description`. Add `light`, `dark`, `copy`, and `icons` objects. CleanTree manages `built_in` and `bundle_dir`.

Set every palette value to a six-digit hex color such as `#457648`. The `light` and `dark` palettes take the same keys.

| Use | Keys |
| --- | --- |
| UI surfaces and accents | `accent`, `surface`, `surface_secondary`, `dock_accent` |
| Files and projects | `code`, `worktree`, `regenerable`, `video`, `media`, `duplicates`, `documents`, `agent_data`, `system`, `other` |
| State and Git | `synced`, `warning`, `danger`, `git_branch` |

The `copy` object supplies UI labels. Use `complexity_simple`, `complexity_explorer`, and `complexity_advanced` for the three complexity tiers. Farmyard calls them **Simple**, **Fields**, and **Full Barnyard Chaos**. Supply action labels with `verb_scan`, `verb_clean_bloat`, `verb_dedup`, `verb_prune_worktree`, `verb_offload`, `verb_wake`, `verb_eject`, `verb_travel_sync`, and `verb_forkit`. Use `collector_title` for the Collector heading.

## Icons

Supply all twelve mappings in `icons`: `app`, `scan`, `rake`, `sweep`, `prune`, `dock`, `travel`, `git_tree`, `video`, `awake`, `forkit`, and `collector`.

- Use `sf:magnifyingglass` to reference an SF Symbol available on the target macOS version.
- Use `asset:icons/scan.svg` to bundle your own icon. Match the filename and case exactly. Bundled icons can be SVG or PNG. Keep SVGs self-contained, with a `viewBox` and local drawing elements, and use artwork you can distribute with the pack.

## Package and test

Keep the ZIP and the total uncompressed content at or below 5 MiB and include at most 64 files. Use relative archive paths. Leave out symlinks, absolute paths, and traversal segments such as `..`. Place `theme.json` and `icons/` directly at the archive root.

Run the daemon with isolated paths and import the pack into that instance.

```sh
theme_test_dir="$(mktemp -d)"
printf '%s\n' "$theme_test_dir"
cleantree --data-dir "$theme_test_dir" daemon run
```

In another terminal, assign `theme_test_dir` the path printed by the first terminal. Then import and list the theme.

```sh
cleantree --data-dir "$theme_test_dir" theme import themes/examples/farm-theme.zip
cleantree --data-dir "$theme_test_dir" theme list
```

Confirm that the import returns `id: "farmyard"` and that Farmyard appears in the theme list. Stop the test daemon with Ctrl+C.
