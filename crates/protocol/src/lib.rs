//! Canonical JSON-RPC 2.0 wire types and method identifiers shared across
//! `cleantree-core`, `cleantreed`, `cleantree-mcp`, `cleantree-cli`, and `CleanTree.app`.

pub mod dedup;
pub mod drive;
pub mod git;
pub mod ipc;
pub mod scan;
pub mod system;
pub mod theme;
pub mod txn;

pub use dedup::*;
pub use drive::*;
pub use git::*;
pub use ipc::*;
pub use scan::*;
pub use system::*;
pub use theme::*;
pub use txn::*;
