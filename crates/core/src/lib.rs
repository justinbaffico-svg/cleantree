//! Core CleanTree storage, Git/worktree, deduplication, and safe transaction engine.

pub use cleantree_protocol as protocol;

pub mod apfs;
pub mod dedup;
pub mod detectors;
pub mod drive_planner;
pub mod error;
pub mod git;
pub mod offload;
pub mod scanner;
pub mod theme;
pub mod travel;
pub mod txn;

pub use error::{CoreError, Result};

/// WalkDir's link policy only covers entries below a root. Check user-supplied
/// paths component by component before handing them to a filesystem walker.
pub fn has_symlink_component(path: &std::path::Path) -> bool {
    let mut current = std::path::PathBuf::new();
    for part in path.components() {
        current.push(part);
        // Darwin's standard temporary directory aliases are system-managed.
        #[cfg(target_os = "macos")]
        if current == std::path::Path::new("/var") || current == std::path::Path::new("/tmp") {
            continue;
        }
        if current.symlink_metadata().is_ok_and(|m| m.is_symlink()) {
            return true;
        }
    }
    false
}

#[cfg(test)]
mod tests {
    #[test]
    fn core_smoke() {
        assert_eq!(super::protocol::methods::PING, "ping");
    }
}
