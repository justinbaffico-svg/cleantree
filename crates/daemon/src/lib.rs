//! CleanTree background daemon and Unix socket client.

pub use cleantree_core as core;
pub use cleantree_protocol as protocol;

pub mod launchd;
pub mod rpc;
mod server;
pub mod state;
pub mod telemetry;
mod watcher;

pub use server::{Daemon, OffloadRequest, PROJECTS_OFFLOAD, SYSTEM_CHECK_EJECT, call};

use std::{env, path::PathBuf};

#[derive(Debug, Clone)]
pub struct Paths {
    pub data_dir: PathBuf,
    pub socket: PathBuf,
}

impl Paths {
    /// Explicit arguments take precedence over environment variables and defaults.
    pub fn resolve(socket: Option<PathBuf>, data_dir: Option<PathBuf>) -> anyhow::Result<Self> {
        let data_dir = match data_dir.or_else(|| env::var_os("CLEANTREE_DATA_DIR").map(Into::into))
        {
            Some(path) => std::path::absolute(path)?,
            None => home_dir()?.join("Library/Application Support/CleanTree"),
        };
        let socket = socket
            .or_else(|| env::var_os("CLEANTREE_SOCKET").map(Into::into))
            .unwrap_or_else(|| data_dir.join("cleantreed.sock"));
        Ok(Self {
            data_dir,
            socket: std::path::absolute(socket)?,
        })
    }

    pub fn db(&self) -> PathBuf {
        self.data_dir.join("state.db")
    }

    pub fn themes(&self) -> PathBuf {
        self.data_dir.join("themes")
    }

    pub fn mirrors(&self) -> PathBuf {
        self.data_dir.join("travel-mirrors")
    }
}

fn home_dir() -> anyhow::Result<PathBuf> {
    env::var_os("HOME")
        .filter(|path| !path.is_empty())
        .map(PathBuf::from)
        .ok_or_else(|| anyhow::anyhow!("HOME is unavailable; specify --data-dir"))
}

pub async fn run(paths: Paths) -> anyhow::Result<()> {
    let daemon = Daemon::bind(paths).await?;
    let mut terminate = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())?;
    tokio::select! {
        result = daemon.serve() => result,
        result = tokio::signal::ctrl_c() => Ok(result?),
        _ = terminate.recv() => Ok(()),
    }
}
