<p align="center">
  <img src="assets/cleantree-icon-squircle.png" alt="CleanTree Tree-Trunk Rake Logo" width="128" height="128" />
</p>

# CleanTree

**[Project Page on baffico.me](https://baffico.me/projects/cleantree/)** · **[Latest Release](https://github.com/justinbaffico-svg/cleantree/releases/latest)** · **[MIT](./LICENSE-MIT) / [Apache-2.0](./LICENSE-APACHE)**

**Safe, local-first macOS storage, Git worktree, duplicate, and external-SSD manager.**

CleanTree helps developers, knowledge workers, and video/media creators reclaim disk space across their internal Mac SSD and external drives without guessing what is safe to delete, accidentally pruning unpushed Git worktrees, or breaking Premiere/Final Cut media links.

Dual-licensed under **MIT** ([LICENSE-MIT](LICENSE-MIT)) or **Apache-2.0** ([LICENSE-APACHE](LICENSE-APACHE)).

---

## Key Features

- **Fast Native macOS Disk Scanner:** Uses `getattrlistbulk(2)` on macOS (with portable `symlink_metadata` fallback), tracks APFS logical vs. physical (sparse/clone/snapshot) bytes, deduplicates hardlink `(st_dev, st_ino)` physical blocks, respects mount boundaries, and preserves deep subtree totals across `--max-depth` queries.
- **Git & GitHub Command Center:** Groups main checkouts and linked worktrees into repository families (tagging `.t3`, `.codex`, `.claude`, `.cursor`, `.antigravity`, and `.gemini` agent trees), flags duplicate clones, assigns safety verdicts (`Active Main`, `Safe to Prune`, `Push First`, `Dirty Uncommitted`), provides 1-click CLI/agent catch-up handoffs, and includes **ForkIt** to fork/clone a GitHub URL directly onto an external SSD with an optional symlink stub and Travel Mirror.
- **Worker Profiles (`dev` / `knowledge` / `media`):** Tailors Safe-Win rankings, binary bloat detection, and non-destructive `.gitignore` recommendations so knowledge workers keep heavy media out of Git, video editors keep `.prproj`/scripts tracked while offloading raw footage caches, and software engineers catch `node_modules` / `target/` / `.venv` / `DerivedData`.
- **4-Class Duplicate & Bloat Engine:** Separates **Worktree Siblings**, **Regenerable Caches & `._*` AppleDouble Files**, **Exact Cross-Drive/Orphan Duplicates** (3-tier parallel BLAKE3 pipeline skipping macOS `SF_DATALESS` cloud-evicted files + opt-in **APFS Copy-on-Write `clonefile(2)`** deduplication), and **Near-Duplicate Folders** (Jaccard file-hash multiset similarity).
- **External SSD Consolidator, Offload & Travel Mirrors:** Role-based drive management (`Active Projects`, `Backup Vault`, `Media Scratch`), verified project offload with optional symlink stubs and **Hibernate** (strips regenerable build folders while recording allow-listed **Rehydrate** rebuild commands), lightweight **Travel Mirrors** (`git_mirror`) to keep coding while the SSD is unplugged, and a read-only **Format-Swap Migration Checklist** (with 5% capacity headroom check; never auto-formats).
- **Safe Transaction Engine:** Stages actions in a Collector basket (`Leaf Basket` / `Review Queue`), binds a single-use immutable Dry-Run plan, defaults to Trash-first removal, copies across drives via streaming BLAKE3 + post-copy manifest verification before source removal, and journals undo recipes in SQLite.
- **Built-in Keep Awake & Safe Eject:** Menu Bar & main-window **Keep Awake** (`IOPMAssertionCreateWithProperties` with hardware-backed timeouts and auto-awake during active transfers), real-time RAM/swap pressure, sub-second `lsof +f` open-file inspection, and `DiskArbitration` + `FSEvents` release before unmount.
- **3 Progressive Complexity Levels & Custom Theme Packs:** Switch between **Simple**, **Explorer**, and **Advanced** (themed **Full Chaos** / **Full Barnyard Chaos**), customize built-in **Clean** or **Orchard** themes, or drag-and-drop custom `.zip` theme packs (see [docs/THEMES.md](docs/THEMES.md) and [themes/examples/farm-theme.zip](themes/examples/farm-theme.zip)).
- **Scriptable CLI & Read-Only MCP Server:** Full `cleantree` CLI and `cleantree mcp` stdio server exposing 9 strictly read-only inspection/preview tools to AI coding agents.

---

## Requirements

- macOS 14.0 (Sonoma) or later on Apple Silicon or Intel
- Rust toolchain (Edition 2024; verified with Rust 1.96.0)
- Xcode / Swift 6 toolchain (verified with Swift 6.2.3)
- Optional: GitHub CLI (`gh`) for PR status enrichment and **ForkIt** GitHub forking

---

## Quick Start

### 1. Build & Run the Native macOS App Bundle

```sh
bash scripts/bundle-app.sh
codesign --verify --deep --strict dist/CleanTree.app
open dist/CleanTree.app
```

`bundle-app.sh` compiles optimized release binaries (`cleantree`, `cleantreed`, `CleanTreeApp`), generates `AppIcon.icns` from the Tree-Trunk Rake artwork, embeds the CLI and daemon under `Contents/Helpers/`, and ad-hoc signs `dist/CleanTree.app`.

### 2. CLI & Daemon Usage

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

### 3. Read-Only MCP Server for Coding Agents

Configure `cleantree mcp` as a local stdio MCP server:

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

Every MCP tool carries `readOnlyHint: true` and has no access to mutating daemon RPCs:

- `cleantree_list_volumes`
- `cleantree_scan_path`
- `cleantree_list_worktrees`
- `cleantree_find_duplicates`
- `cleantree_check_eject`
- `cleantree_dry_run_plan`
- `cleantree_travel_status`
- `cleantree_forkit_preview`
- `cleantree_git_hygiene`

---

## Testing

```sh
# Rust unit + integration tests & strict lints
cargo test --workspace
cargo clippy --workspace --all-targets -- -D warnings

# Swift unit tests + live daemon integration suite
cd apps/macos
swift test
CLEANTREE_INTEGRATION=1 swift test --filter Integration
```

All destructive and transaction tests execute exclusively inside isolated `tempfile` sandboxes with a redirected Trash directory (`CLEANTREE_TRASH_DIR`).

---

## Documentation

- [Architecture & Safety Invariants](docs/ARCHITECTURE.md)
- [Theme Pack Format & Packaging Guide](docs/THEMES.md)
- Licenses: [MIT](LICENSE-MIT) | [Apache-2.0](LICENSE-APACHE)

---

Built by **Justin Baffico** ([baffico.me](https://baffico.me/) · [@Justin_Baffico](https://x.com/Justin_Baffico)).
