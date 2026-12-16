# CleanTree Architecture

CleanTree uses a split local architecture: a **Rust safety-and-storage engine + background daemon**, paired with a **native Swift 6 / SwiftUI / AppKit desktop & Menu Bar UI**.

```text
+-------------------------------------------------------------------+
|  CleanTree.app (Swift 6 / SwiftUI / AppKit, macOS 14+)            |
|  - Simple / Explorer / Advanced views, Sunburst, Treemap, Matrix  |
|  - PowerManager (IOPMAssertion), DiskArbitration, Quick Look      |
+---------------------------------+---------------------------------+
                                  | JSON-RPC 2.0 over 0600 AF_UNIX
                                  | socket (peer UID verified)
+---------------------------------v---------------------------------+
|  cleantreed (crates/daemon)     |  cleantree mcp (crates/mcp)     |
|  - Single-instance flock()      |  - Local stdio MCP server       |
|  - Per-mount eject tombstones   |  - 9 read-only tools            |
|  - FSEvents watch (notify)      |  - Delegates to daemon / core   |
|  - Immutable plan_id registry   |                                 |
|  - SQLite WAL state & journal   |                                 |
+---------------------------------+---------------------------------+
                                  |
+---------------------------------v---------------------------------+
|  cleantree-core (crates/core) + cleantree-protocol                |
|  - macOS getattrlistbulk(2) scanner + fallback                    |
|  - APFS volume/snapshot/clonefile(2) engine                       |
|  - 4-class BLAKE3 + Jaccard duplicate analyzer                    |
|  - Hardened Git worktree/ForkIt/hygiene inspector                 |
|  - Safe Transaction Engine (verified_copy / verified_move / undo) |
|  - Offload, Hibernate/Rehydrate, Travel Mirror, Drive Planner     |
+-------------------------------------------------------------------+
```

## Crates & Modules

| Component | Path | Responsibility |
| --- | --- | --- |
| Wire Schema | [`crates/protocol`](../crates/protocol/src) | Canonical serde-tagged JSON-RPC 2.0 requests, responses, error codes, `WorkerProfile`, `ThemePack`, `DryRunPlan`, and `TransactionRecord` types (mirrored in [`ProtocolModels.swift`](../apps/macos/Sources/CleanTreeKit/ProtocolModels.swift)). |
| Storage Core | [`crates/core`](../crates/core/src) | Scanner (`scanner/`), APFS/volumes (`apfs.rs`), detectors (`detectors.rs`), deduplication (`dedup.rs`), hardened Git & ForkIt (`git.rs`), safe transactions (`txn.rs`), offload/hibernate (`offload.rs`), travel mirrors (`travel.rs`), drive capacity planning (`drive_planner.rs`), and theme ZIP validation (`theme.rs`). |
| Background Daemon | [`crates/daemon`](../crates/daemon/src) | Unix-socket server (`server.rs`), `StateDb` SQLite WAL persistence (`state.rs`), `lsof +f` / `sysctl` / `vm_stat` telemetry (`telemetry.rs`), `FSEvents` directory watcher (`watcher.rs`), and `launchd` plist management (`launchd.rs`). |
| MCP Server | [`crates/mcp`](../crates/mcp/src) | Local stdio MCP server exposing 9 strictly read-only inspection/dry-run tools. |
| CLI | [`crates/cli`](../crates/cli/src) | Command-line client (`cleantree`) talking to `cleantreed` (or falling back read-only when offline). |
| macOS UI Kit & App | [`apps/macos/Sources`](../apps/macos/Sources) | `CleanTreeKit` (`DaemonClient`, `AppState`, `PowerManager`, `VolumeLifecycleMonitor`, `ThemeManager`, `FileOpenHelper`, `AgentHandoff`) and `CleanTreeApp` views. |

## Core Safety Invariants

1. **Zero-trust Dry-Run to Execution binding:**
   `AppState` tracks a monotonic `collectorRevision` and freezes `pendingPlanItems` when requesting `txn.dry_run`. On the server side, `cleantreed` stores single-use immutable plans keyed by `plan_id` and rejects stale, replayed, or modified item batches before invoking `txn::execute_dry_run_plan`.
2. **Batch conflict graph & protected-path checks:**
   `txn::validate_all` canonicalizes existing ancestor paths (catching symlink traversal while permitting CleanTree symlink stubs cleanly), protects `.git` internals (case-insensitively), system directories, mount roots, and `$HOME` roots, allows shared read-only `ApfsCloneDedup` keepers across distinct duplicates, and rejects overlapping destructive/destination paths.
3. **Fail-closed verification & BLAKE3 auditing:**
   - `verified_copy` streams files with BLAKE3, calls `sync_all()`, verifies destination size/mtime, and atomically moves into place with `renamex_np(..., RENAME_EXCL)`.
   - `verified_move` independently hashes both the destination tree and a fresh re-scan of the source tree (propagating every `read_dir` error) before Trashing the source.
   - `apfs_clone_dedup_file` enforces APFS same-volume regular files (`nlink == 1`), non-`.git`, `clonefile(2)` temp verification against `src_hash`, and pre-rename target `(dev, ino, len, nlink, ctime)` revalidation.
4. **Hardened subprocess execution:**
   Every Git invocation runs with argv arrays (no shell), stdin `/dev/null`, bounded timeouts, `GIT_TERMINAL_PROMPT=0`, `GIT_OPTIONAL_LOCKS=0`, `GIT_CONFIG_NOSYSTEM=1`, and `GIT_CONFIG_COUNT=5` overriding `core.fsmonitor=false`, `core.hooksPath=/dev/null`, `protocol.ext.allow=never`, `protocol.fd.allow=never`, and empty `credential.helper`. Unverified `git status` errors fail closed (`DirtyUncommitted`).
5. **macOS volume, cloud & eject safety:**
   - Volume enumeration filters `devfs`/`autofs`, `/Volumes/Recovery`, and `MNT_DONTBROWSE` system mounts consistently across both `getfsstat` and `/Volumes` discovery passes.
   - Duplicate hashing skips `SF_DATALESS` cloud-evicted files so analysis never forces iCloud/FileProvider downloads.
   - `eject-check` / `system.prepare_eject` uses `lsof +f -- <mount>` for sub-second lock detection, cancels scans and releases `FSEvents` watches under per-mount eject tombstones without blocking unrelated RPCs, and unmounts asynchronously via `FileManager.unmountVolume`.
6. **Sandboxed tests:**
   No automated test mutates user directories or real macOS Trash; all filesystem/transaction/theme/git tests run inside `tempfile::tempdir()` with `CLEANTREE_TRASH_DIR`.
