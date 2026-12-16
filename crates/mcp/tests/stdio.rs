use cleantree_daemon::Paths;
use cleantree_mcp::{handle_mcp_message, serve};
use serde_json::{Value, json};
use std::path::Path;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};

fn paths(root: &Path) -> Paths {
    Paths {
        data_dir: root.join("state"),
        socket: root.join("mcp.sock"),
    }
}

#[tokio::test]
async fn stdio_initializes_and_lists_all_read_only_tools() -> anyhow::Result<()> {
    let temp = tempfile::tempdir()?;
    let paths = paths(temp.path());
    let (mut input, server_input) = tokio::io::duplex(8192);
    let (server_output, output) = tokio::io::duplex(65536);
    let task = tokio::spawn(serve(
        paths.clone(),
        BufReader::new(server_input),
        server_output,
    ));
    let mut lines = BufReader::new(output).lines();
    for request in [
        json!({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2024-11-05"}}),
        json!({"jsonrpc": "2.0", "method": "notifications/initialized"}),
        json!({"jsonrpc": "2.0", "id": "tools", "method": "tools/list"}),
        json!({"jsonrpc": "2.0", "id": 3, "method": "resources/list"}),
    ] {
        input.write_all(format!("{request}\n").as_bytes()).await?;
    }
    input.shutdown().await?;
    let init: Value = serde_json::from_str(&lines.next_line().await?.unwrap())?;
    assert_eq!(init["id"], 1);
    assert_eq!(init["result"]["protocolVersion"], "2024-11-05");
    assert_eq!(
        init["result"]["capabilities"],
        json!({"tools": {}, "resources": {}})
    );
    let list: Value = serde_json::from_str(&lines.next_line().await?.unwrap())?;
    assert_eq!(list["id"], "tools");
    let list = list["result"]["tools"].as_array().unwrap();
    let names: Vec<_> = list
        .iter()
        .map(|tool| tool["name"].as_str().unwrap())
        .collect();
    assert_eq!(
        names,
        [
            "cleantree_list_volumes",
            "cleantree_scan_path",
            "cleantree_list_worktrees",
            "cleantree_find_duplicates",
            "cleantree_check_eject",
            "cleantree_dry_run_plan",
            "cleantree_travel_status",
            "cleantree_forkit_preview",
            "cleantree_git_hygiene",
        ]
    );
    assert!(
        list.iter()
            .all(|tool| tool["annotations"]["readOnlyHint"] == true)
    );
    let resources: Value = serde_json::from_str(&lines.next_line().await?.unwrap())?;
    let uris: Vec<_> = resources["result"]["resources"]
        .as_array()
        .unwrap()
        .iter()
        .map(|resource| resource["uri"].as_str().unwrap())
        .collect();
    assert_eq!(uris, ["cleantree://volumes", "cleantree://themes"]);
    assert!(lines.next_line().await?.is_none());
    task.await??;
    assert!(!paths.data_dir.exists());
    Ok(())
}

#[tokio::test]
async fn dry_run_and_forkit_preview_leave_files_and_clone_destination_untouched()
-> anyhow::Result<()> {
    let temp = tempfile::tempdir()?;
    let paths = paths(temp.path());
    let file = temp.path().join("fixture.txt");
    std::fs::write(&file, "preserve me")?;
    let target = temp.path().join("target");
    std::fs::create_dir(&target)?;

    for (name, args) in [
        (
            "cleantree_dry_run_plan",
            json!({"items": [{
                "id": "preview-delete", "action": "permanent_delete", "source_path": file,
                "estimated_bytes": 11, "label": "Fixture"
            }]}),
        ),
        (
            "cleantree_forkit_preview",
            json!({
                "repo_url": "https://github.com/example/clean-tree-fixture.git",
                "target_parent_dir": target, "folder_name": "preview-only",
                "create_local_symlink_at": temp.path().join("link"),
                "worker_profile": "knowledge_worker",
                "dry_run": false
            }),
        ),
        (
            "cleantree_git_hygiene",
            json!({
                "repo_path": temp.path(),
                "profile": "knowledge_worker"
            }),
        ),
    ] {
        let message = json!({"jsonrpc": "2.0", "id": 1, "method": "tools/call",
            "params": {"name": name, "arguments": args}});
        let response = handle_mcp_message(&paths, message.to_string().as_bytes())
            .await
            .unwrap();
        assert_eq!(response["id"], 1);
        assert_ne!(response["result"]["isError"], true, "{response}");
        let text = response["result"]["content"][0]["text"].as_str().unwrap();
        let result: Value = serde_json::from_str(text)?;
        if name == "cleantree_forkit_preview" {
            assert_eq!(result["executed"], false);
            assert_eq!(
                result["destination_path"],
                json!(target.join("preview-only"))
            );
        } else if name == "cleantree_dry_run_plan" {
            assert_eq!(result["operations"][0]["item_id"], "preview-delete");
            assert_eq!(result["operations"][0]["is_destructive"], true);
        } else {
            assert_eq!(result["profile"], "knowledge_worker");
        }
    }
    assert_eq!(std::fs::read_to_string(file)?, "preserve me");
    assert!(target.read_dir()?.next().is_none());
    assert!(!temp.path().join("link").exists());
    assert!(!paths.data_dir.exists());
    Ok(())
}

#[tokio::test]
async fn negotiates_supported_version_and_reports_json_rpc_errors() -> anyhow::Result<()> {
    let temp = tempfile::tempdir()?;
    let paths = paths(temp.path());
    let init = handle_mcp_message(&paths, br#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26"}}"#).await.unwrap();
    assert_eq!(init["result"]["protocolVersion"], "2025-03-26");
    let error = handle_mcp_message(&paths, b"{").await.unwrap();
    assert_eq!(error["id"], Value::Null);
    assert_eq!(error["error"]["code"], -32700);
    let unknown = handle_mcp_message(&paths, br#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"cleantree_forkit_clone"}}"#).await.unwrap();
    assert_eq!(unknown["error"]["code"], -32602);
    Ok(())
}
