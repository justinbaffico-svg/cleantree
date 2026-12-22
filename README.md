<h1 align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/github/cleantree-dark.svg">
    <img src="docs/github/cleantree-light.svg" width="100%" alt="CleanTree · Local-first storage management for macOS">
  </picture>
</h1>

<p align="center">
  Find duplicates, review Git worktrees, and verify project copies before clearing space on your Mac.
</p>

<p align="center">
  <strong><a href="https://github.com/justinbaffico-svg/cleantree/releases/latest">Latest release</a></strong>
  &nbsp; · &nbsp; <a href="#quick-start">Quick start</a>
  &nbsp; · &nbsp; <a href="#key-features">Key features</a>
  &nbsp; · &nbsp; <a href="https://baffico.me/projects/cleantree/">Project page</a>
</p>

[![CleanTree’s APFS overview compares 682.4 GB on disk with 819.7 GB reported and breaks down space by category and project.](docs/screenshots/ui-overview.jpg)](docs/screenshots/ui-overview.jpg)

<table>
  <tr>
    <td width="33%" valign="top">
      <a href="docs/screenshots/ui-worktrees.jpg"><img src="docs/screenshots/ui-worktrees.jpg" width="100%" alt="Worktrees grouped by repository with Safe to Prune, Push First, and Dirty Uncommitted verdicts"></a><br>
      <strong>Git &amp; worktrees</strong><br>
      Spot unpushed commits and local edits before pruning.
    </td>
    <td width="33%" valign="top">
      <a href="docs/screenshots/ui-dedup-ssd.jpg"><img src="docs/screenshots/ui-dedup-ssd.jpg" width="100%" alt="BLAKE3 duplicate matches and an SSD offload beside the Dry-Run plan"></a><br>
      <strong>Duplicates &amp; SSDs</strong><br>
      Compare exact matches and preview a move to another drive.
    </td>
    <td width="33%" valign="top">
      <a href="docs/screenshots/ui-cli-mcp.jpg"><img src="docs/screenshots/ui-cli-mcp.jpg" width="100%" alt="Terminal scan and worktree output alongside the nine read-only MCP tools"></a><br>
      <strong>CLI &amp; MCP</strong><br>
      Script a storage audit or let a coding agent inspect a plan.
    </td>
  </tr>
</table>

## Key features

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/github/cleanup-dark.svg">
  <img src="docs/github/cleanup-light.svg" width="100%" alt="Scan, stage in the Leaf Basket, and review an immutable Dry-Run. Removals default to Trash. Cross-drive moves use BLAKE3 verification. SQLite records undo steps.">
</picture>

Stage changes in the **Leaf Basket** (called **Review Queue** in the Clean theme). Each Dry-Run locks in a single-use plan. Change the selection and you’ll need a new preview. Removals default to Trash. For cross-drive moves, CleanTree checks the copy against a fresh BLAKE3 manifest of the source before moving the originals to Trash. SQLite stores undo instructions.

- **Measure disk usage.** Compare logical file sizes with physical APFS storage, including sparse files, clones, and snapshots. See which projects, caches, and media use the most space.
- **Review Git worktrees.** Group linked worktrees with their main checkout, find duplicate clones, and hand unfinished work to a CLI or coding agent. **ForkIt** can fork or clone a GitHub URL directly onto an SSD with an optional symlink stub and Travel Mirror.
- **Sort duplicates.** Separate worktree siblings and rebuildable caches from exact copies and near-duplicate folders. Opt into APFS copy-on-write deduplication to keep both paths.
- **Move projects off your Mac.** **Hibernate** strips rebuildable folders and saves the commands **Rehydrate** can use to restore them. A lightweight **Travel Mirror** lets you keep coding with the SSD unplugged.
- **Prepare to unplug.** Keep Awake runs during transfers and can be set from the menu bar or main window. Check RAM and swap pressure, open files, and mirror status before ejecting.

<details>
<summary><strong>Scanner, duplicate detection, and drive safeguards</strong></summary>

The native scanner uses `getattrlistbulk(2)` on macOS with a portable `symlink_metadata` fallback. It respects mount boundaries, counts hard-linked physical blocks once per `(st_dev, st_ino)`, and retains deep subtree totals even with `--max-depth`.

| Duplicate class | How CleanTree handles it |
| --- | --- |
| Worktree siblings | Groups related checkouts so you can review Git state before pruning. |
| Regenerable caches and AppleDouble files | Identifies rebuildable output and `._*` metadata files separately from project originals. |
| Exact cross-drive and orphan duplicates | Uses a three-stage parallel BLAKE3 pipeline and skips cloud-evicted `SF_DATALESS` files. Optional `clonefile(2)` deduplication works on the same APFS volume. |
| Near-duplicate folders | Compares multisets of file hashes using Jaccard similarity. |

Assign a drive to **Active Projects**, **Backup Vault**, or **Media Scratch**. The read-only **Format-Swap Migration Checklist** checks for 5% capacity headroom and never formats a drive. Hibernate records allow-listed Rehydrate commands. Travel Mirrors support `git_mirror`.

Keep Awake uses `IOPMAssertionCreateWithProperties` with hardware-backed timeouts. Safe Eject uses `lsof +f` for sub-second open-file checks, coordinates with `DiskArbitration`, and releases `FSEvents` watches before unmounting.

</details>

<details>
<summary><strong>Worker profiles, Git verdicts, and themes</strong></summary>

Worker profiles tailor Safe-Win rankings, binary bloat detection, and non-destructive `.gitignore` recommendations.

| Profile | What to look for |
| --- | --- |
| Developer (`dev`) | Rebuildable `node_modules`, `target/`, `.venv`, and `DerivedData` folders. |
| Knowledge worker (`knowledge`) | Large media files that can stay outside Git. |
| Media creator (`media`) | Keep `.prproj` files and scripts tracked. Review raw footage and caches for offload, and check Premiere and Final Cut media links before moving files. |

The scanner tags agent data in `.t3`, `.codex`, `.claude`, `.cursor`, `.antigravity`, and `.gemini`. The Git & GitHub Command Center shows `Active Main`, `Safe to Prune`, `Push First`, and `Dirty Uncommitted` verdicts with one-click CLI and agent catch-up handoffs.

Choose **Simple**, **Explorer**, or **Advanced**. Orchard calls Advanced **Full Chaos** and the Farmyard example calls it **Full Barnyard Chaos**. Customize **Clean** or **Orchard**, or drag in a custom `.zip` theme pack. See the [theme guide](docs/THEMES.md) and [sample Farmyard pack](themes/examples/farm-theme.zip).

</details>

## Requirements

- macOS 14.0 (Sonoma) or later on Apple Silicon or Intel.
- For source builds, use Rust (Edition 2024, verified with Rust 1.96.0), Xcode with Swift 6 (verified with Swift 6.2.3), and Python 3 for the bundle scripts.
- Optional GitHub CLI (`gh`) for pull request status and GitHub forking with ForkIt.

## Quick start

### Build and run the macOS app

From the repository root, build the bundle, verify its signature, and launch it.

```sh
bash scripts/bundle-app.sh
codesign --verify --deep --strict dist/CleanTree.app
open dist/CleanTree.app
```

The script builds optimized versions of `CleanTreeApp`, `cleantree`, and `cleantreed`, generates `AppIcon.icns` from the [Tree-Trunk Rake artwork](assets/cleantree-icon-squircle.png), and embeds the CLI and daemon in `Contents/Helpers/`. It ad-hoc signs `dist/CleanTree.app`.

### CLI and daemon

<details>
<summary><strong>Build the Rust workspace, inspect drives and repositories, and start the daemon</strong></summary>

Run the examples you need from the repository root. Substitute your own paths and repository for `~/Personal`, `/Volumes/MySSD`, and `owner/repo`.

```sh
# Build Rust binaries
cargo build --workspace

# Inspect drives and filesystem capabilities
cargo run -p cleantree-cli -- drives --json

# Scan folders (accurate subtree totals even with --max-depth)
cargo run -p cleantree-cli -- scan ~/Personal --max-depth 2

# Discover Git repositories, worktrees, and duplicate clones
cargo run -p cleantree-cli -- worktrees --roots ~/Personal

# Inspect Worker Profile repository hygiene
cargo run -p cleantree-cli -- git-hygiene ~/Personal/my-notes --profile knowledge

# Preview ForkIt clone onto an external SSD (safe dry-run by default)
cargo run -p cleantree-cli -- forkit owner/repo --to /Volumes/MySSD/Projects --profile dev

# Check open-file locks and travel mirror readiness before ejecting
cargo run -p cleantree-cli -- eject-check /Volumes/MySSD --json

# Run background daemon manually or manage LaunchAgent
cargo run -p cleantree-daemon
```

</details>

### Read-only MCP server

`cleantree mcp` runs locally over stdio. Each of its nine tools declares `readOnlyHint: true`. None can call daemon RPCs that change files or execute a plan.

<details>
<summary><strong>Configure your MCP client and browse all nine tools</strong></summary>

Add this JSON to your client’s MCP configuration. It assumes you moved `CleanTree.app` to `/Applications`. If you kept the build in place, set `command` to the absolute path to `dist/CleanTree.app/Contents/Helpers/cleantree`.

```json
{
  "mcpServers": {
    "cleantree": {
      "command": "/Applications/CleanTree.app/Contents/Helpers/cleantree",
      "args": ["mcp"]
    }
  }
}
```

| Tool | What it inspects |
| --- | --- |
| `cleantree_list_volumes` | Mounted drives and their roles |
| `cleantree_scan_path` | Disk usage under selected paths |
| `cleantree_list_worktrees` | Git repositories and linked worktrees |
| `cleantree_find_duplicates` | Duplicate files under selected roots |
| `cleantree_check_eject` | Open files and travel state without ejecting |
| `cleantree_dry_run_plan` | Proposed actions without executing them |
| `cleantree_travel_status` | Travel Mirrors for parked projects |
| `cleantree_forkit_preview` | Proposed fork, clone, and setup steps |
| `cleantree_git_hygiene` | Binary bloat and profile-specific `.gitignore` suggestions |

</details>

## Testing

Start at the repository root. Destructive and transaction tests run exclusively in isolated `tempfile` sandboxes with Trash redirected via `CLEANTREE_TRASH_DIR`.

```sh
# Rust unit + integration tests & strict lints
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings

# Swift unit tests + live daemon integration suite
cd apps/macos
swift test
CLEANTREE_INTEGRATION=1 swift test --filter Integration
```

## Documentation

- [Architecture & Safety Invariants](docs/ARCHITECTURE.md)
- [Theme Pack Format & Packaging Guide](docs/THEMES.md) · [Example theme](themes/examples/farm-theme.zip)

Dual-licensed under **[MIT](./LICENSE-MIT)** ([LICENSE-MIT](LICENSE-MIT)) or **[Apache-2.0](./LICENSE-APACHE)** ([LICENSE-APACHE](LICENSE-APACHE)).

Built by **Justin Baffico** · [baffico.me](https://baffico.me/) · [@Justin_Baffico](https://x.com/Justin_Baffico)
