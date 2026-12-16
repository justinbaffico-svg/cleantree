use cleantree_daemon::Paths;
use serde_json::{Value, json};
use std::io::Write;
use std::process::{Command, Stdio};

#[tokio::test]
async fn binary_drives_mcp_stdio_and_reports_manual_daemon_status() -> anyhow::Result<()> {
    let temp = tempfile::tempdir()?;
    let paths = Paths {
        data_dir: temp.path().join("daemon-state"),
        socket: temp.path().join("ct.sock"),
    };
    let daemon = cleantree_daemon::Daemon::bind(paths.clone()).await?;
    let task = tokio::spawn(async move { daemon.serve().await });

    let mcp_dir = temp.path().join("mcp-state");
    let output = tokio::task::spawn_blocking(move || -> anyhow::Result<_> {
        let binary = env!("CARGO_BIN_EXE_cleantree");
        let status = Command::new(binary).args(["daemon", "status", "--json"])
            .env("CLEANTREE_DATA_DIR", &paths.data_dir)
            .env("CLEANTREE_SOCKET", &paths.socket).output()?;
        assert!(status.status.success(), "{}", String::from_utf8_lossy(&status.stderr));
        let status: Value = serde_json::from_slice(&status.stdout)?;
        assert_eq!(status["running"], true);
        assert_eq!(status["service"]["socket_path"], json!(paths.socket));

        let mut child = Command::new(binary).arg("mcp")
            .arg("--data-dir").arg(&mcp_dir)
            .env_remove("CLEANTREE_SOCKET")
            .stdin(Stdio::piped()).stdout(Stdio::piped()).stderr(Stdio::piped()).spawn()?;
        child.stdin.take().unwrap().write_all(
            b"{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-03-26\"}}\n",
        )?;
        let output = child.wait_with_output()?;
        assert!(!mcp_dir.exists());
        Ok(output)
    }).await??;
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let initialized: Value = serde_json::from_slice(&output.stdout)?;
    assert_eq!(initialized["id"], 7);
    assert_eq!(initialized["result"]["protocolVersion"], "2025-03-26");
    task.abort();
    Ok(())
}
