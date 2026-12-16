use serde::{Deserialize, Serialize};
use serde_json::Value;

/// JSON-RPC 2.0 request/response identifier.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(untagged)]
pub enum JsonRpcId {
    Number(i64),
    String(String),
    Null,
}

/// JSON-RPC 2.0 request envelope.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct JsonRpcRequest {
    pub jsonrpc: String,
    pub id: JsonRpcId,
    pub method: String,
    #[serde(default)]
    pub params: Value,
}

impl JsonRpcRequest {
    pub fn new(id: impl Into<JsonRpcId>, method: impl Into<String>, params: Value) -> Self {
        Self {
            jsonrpc: "2.0".to_string(),
            id: id.into(),
            method: method.into(),
            params,
        }
    }
}

impl From<i64> for JsonRpcId {
    fn from(v: i64) -> Self {
        Self::Number(v)
    }
}

impl From<String> for JsonRpcId {
    fn from(v: String) -> Self {
        Self::String(v)
    }
}

impl From<&str> for JsonRpcId {
    fn from(v: &str) -> Self {
        Self::String(v.to_string())
    }
}

/// JSON-RPC 2.0 error object.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct JsonRpcError {
    pub code: i64,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub data: Option<Value>,
}

/// JSON-RPC 2.0 response envelope.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct JsonRpcResponse {
    pub jsonrpc: String,
    pub id: JsonRpcId,
    #[serde(
        default,
        deserialize_with = "present_result",
        skip_serializing_if = "Option::is_none"
    )]
    pub result: Option<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub error: Option<JsonRpcError>,
}

// A successful lookup may explicitly return null. Only a missing key means no result.
fn present_result<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<Value>, D::Error> {
    Value::deserialize(d).map(Some)
}

impl JsonRpcResponse {
    pub fn ok(id: JsonRpcId, result: Value) -> Self {
        Self {
            jsonrpc: "2.0".to_string(),
            id,
            result: Some(result),
            error: None,
        }
    }

    pub fn err(id: JsonRpcId, code: i64, message: impl Into<String>, data: Option<Value>) -> Self {
        Self {
            jsonrpc: "2.0".to_string(),
            id,
            result: None,
            error: Some(JsonRpcError {
                code,
                message: message.into(),
                data,
            }),
        }
    }
}

/// JSON-RPC 2.0 notification envelope (no `id`).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct JsonRpcNotification {
    pub jsonrpc: String,
    pub method: String,
    #[serde(default)]
    pub params: Value,
}

impl JsonRpcNotification {
    pub fn new(method: impl Into<String>, params: Value) -> Self {
        Self {
            jsonrpc: "2.0".to_string(),
            method: method.into(),
            params,
        }
    }
}

/// Standard JSON-RPC 2.0 error codes.
pub mod error_codes {
    pub const PARSE_ERROR: i64 = -32700;
    pub const INVALID_REQUEST: i64 = -32600;
    pub const METHOD_NOT_FOUND: i64 = -32601;
    pub const INVALID_PARAMS: i64 = -32602;
    pub const INTERNAL_ERROR: i64 = -32603;
    pub const SAFETY_BLOCKED: i64 = -32001;
    pub const NOT_FOUND: i64 = -32002;
}

/// Canonical RPC method names shared between `cleantreed` and all clients.
pub mod methods {
    pub const PING: &str = "ping";
    pub const VOLUMES_LIST: &str = "volumes.list";
    pub const VOLUMES_SET_ROLE: &str = "volumes.set_role";
    pub const VOLUMES_FORMAT_SWAP_PLAN: &str = "volumes.format_swap_plan";
    pub const SCAN_LATEST: &str = "scan.latest";
    pub const GIT_LATEST: &str = "git.latest";
    pub const DUPES_LATEST: &str = "dupes.latest";
    pub const CACHE_STATUS: &str = "cache.status";
    pub const SCAN_START: &str = "scan.start";
    pub const SCAN_STATUS: &str = "scan.status";
    pub const SCAN_RESULT: &str = "scan.result";
    pub const DUPES_ANALYZE: &str = "dupes.analyze";
    pub const GIT_DISCOVER: &str = "git.discover";
    pub const GIT_REFRESH_GITHUB: &str = "git.refresh_github";
    pub const GIT_FORKIT_PREVIEW: &str = "git.forkit_preview";
    pub const GIT_FORKIT_CLONE: &str = "git.forkit_clone";
    pub const GIT_HYGIENE_ANALYZE: &str = "git.hygiene_analyze";
    pub const GIT_APPLY_GITIGNORE: &str = "git.apply_gitignore";
    pub const PROFILE_GET: &str = "profile.get";
    pub const PROFILE_SET: &str = "profile.set";
    pub const TXN_DRY_RUN: &str = "txn.dry_run";
    pub const TXN_EXECUTE: &str = "txn.execute";
    pub const TXN_HISTORY: &str = "txn.history";
    pub const TXN_UNDO: &str = "txn.undo";
    pub const PROJECTS_LIST_PARKED: &str = "projects.list_parked";
    pub const PROJECTS_TRAVEL_SYNC: &str = "projects.travel_sync";
    pub const PROJECTS_TRAVEL_RECONCILE: &str = "projects.travel_reconcile";
    pub const PROJECTS_REHYDRATE: &str = "projects.rehydrate";
    pub const SYSTEM_MEMORY: &str = "system.memory";
    pub const SYSTEM_LOCKS: &str = "system.locks";
    pub const SYSTEM_PREPARE_EJECT: &str = "system.prepare_eject";
    pub const THEMES_LIST: &str = "themes.list";
    pub const THEMES_IMPORT_ZIP: &str = "themes.import_zip";
    pub const DAEMON_JOBS: &str = "daemon.jobs";
    pub const DAEMON_ALERTS: &str = "daemon.alerts";

    // Server-push notifications
    pub const NOTIFY_SCAN_PROGRESS: &str = "scan.progress";
    pub const NOTIFY_DAEMON_ALERT: &str = "daemon.alert";
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct PingResponse {
    pub service: String,
    pub version: String,
    pub pid: u32,
    pub socket_path: String,
    pub uptime_secs: u64,
}
