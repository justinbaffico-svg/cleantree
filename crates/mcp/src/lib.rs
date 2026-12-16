//! Local newline-delimited stdio MCP server for CleanTree.

pub use cleantree_core as core;
pub use cleantree_protocol as protocol;

mod tools;

use cleantree_daemon::{Paths, rpc};
use protocol::{JsonRpcResponse, error_codes::*};
use serde::Deserialize;
use serde_json::{Value, json};
use std::path::PathBuf;
use tokio::io::{AsyncBufRead, AsyncWrite, BufReader};
use tools::Tool;

pub async fn run_mcp_stdio(data_dir: PathBuf) -> anyhow::Result<()> {
    run_mcp_stdio_with_paths(Paths::resolve(None, Some(data_dir))?).await
}

pub async fn run_mcp_stdio_with_paths(paths: Paths) -> anyhow::Result<()> {
    serve(
        paths,
        BufReader::new(tokio::io::stdin()),
        tokio::io::stdout(),
    )
    .await
}

/// Run the same protocol over any async line-oriented input and output streams.
pub async fn serve(
    paths: Paths,
    mut input: impl AsyncBufRead + Unpin,
    mut output: impl AsyncWrite + Unpin,
) -> anyhow::Result<()> {
    let mut line = Vec::new();
    while rpc::read_request(&mut input, &mut line).await? != 0 {
        if let Some(response) = handle_mcp_message(&paths, &line).await {
            rpc::write_line(&mut output, &response).await?;
        }
    }
    Ok(())
}

pub async fn handle_mcp_message(paths: &Paths, line: &[u8]) -> Option<Value> {
    match rpc::parse_line(line) {
        Ok(Value::Array(batch)) if !batch.is_empty() => {
            let mut responses = Vec::new();
            for message in batch {
                if let Some(response) = handle_request(paths, message).await {
                    responses.push(response);
                }
            }
            (!responses.is_empty()).then(|| json!(responses))
        }
        Ok(message) => handle_request(paths, message)
            .await
            .map(|response| json!(response)),
        Err(error) => Some(json!(error.response())),
    }
}

async fn handle_request(paths: &Paths, message: Value) -> Option<JsonRpcResponse> {
    let request = match rpc::parse_request(message) {
        Ok(request) => request,
        Err(error) => return Some(error.response()),
    };
    let id = request.id?;
    Some(
        match dispatch(paths, &request.method, request.params).await {
            Ok(result) => JsonRpcResponse::ok(id, result),
            Err((code, message)) => JsonRpcResponse::err(id, code, message, None),
        },
    )
}

type DispatchResult = Result<Value, (i64, String)>;

#[derive(Deserialize)]
struct ToolCall {
    name: String,
    #[serde(default = "empty_object")]
    arguments: Value,
}

#[derive(Deserialize)]
struct ResourceRequest {
    uri: String,
}

fn empty_object() -> Value {
    json!({})
}

async fn dispatch(paths: &Paths, method: &str, params: Value) -> DispatchResult {
    const VOLUMES: &str = "cleantree://volumes";
    const THEMES: &str = "cleantree://themes";

    match method {
        "initialize" => {
            let version = match params.get("protocolVersion").and_then(Value::as_str) {
                Some("2024-11-05") => "2024-11-05",
                Some(_) => "2025-03-26",
                None => return Err((INVALID_PARAMS, "Missing protocolVersion".into())),
            };
            Ok(json!({
                "protocolVersion": version,
                "capabilities": {"tools": {}, "resources": {}},
                "serverInfo": {"name": "cleantree", "version": env!("CARGO_PKG_VERSION")}
            }))
        }
        "ping" => Ok(json!({})),
        "tools/list" => Ok(json!({"tools": Tool::ALL.map(Tool::description)})),
        "tools/call" => {
            let request: ToolCall = serde_json::from_value(params)
                .map_err(|error| (INVALID_PARAMS, error.to_string()))?;
            let tool = Tool::ALL
                .into_iter()
                .find(|tool| tool.name() == request.name)
                .ok_or_else(|| (INVALID_PARAMS, format!("Unknown tool: {}", request.name)))?;
            Ok(match tool.run(paths, request.arguments).await {
                Ok(result) => {
                    json!({"content": [{"type": "text", "text": result.to_string()}], "isError": false})
                }
                Err(error) => {
                    json!({"content": [{"type": "text", "text": format!("{error:#}")}], "isError": true})
                }
            })
        }
        "resources/list" => Ok(json!({"resources": [
            {"uri": VOLUMES, "name": "CleanTree volumes", "mimeType": "application/json"},
            {"uri": THEMES, "name": "CleanTree themes", "mimeType": "application/json"}
        ]})),
        "resources/read" => {
            let request: ResourceRequest = serde_json::from_value(params)
                .map_err(|error| (INVALID_PARAMS, error.to_string()))?;
            let content = match request.uri.as_str() {
                VOLUMES => Tool::Volumes.run(paths, empty_object()).await,
                THEMES => tools::themes(paths).await,
                uri => return Err((NOT_FOUND, format!("Unknown resource: {uri}"))),
            }
            .map_err(|error| (INTERNAL_ERROR, format!("{error:#}")))?;
            Ok(json!({"contents": [{
                "uri": request.uri, "mimeType": "application/json", "text": content.to_string()
            }]}))
        }
        _ => Err((METHOD_NOT_FOUND, format!("Unknown method: {method}"))),
    }
}
