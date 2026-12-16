//! Shared framing for the Unix socket and MCP stdio transports.

use cleantree_protocol::{JsonRpcId, JsonRpcResponse, error_codes::*};
use serde_json::Value;
use tokio::io::{self, AsyncBufRead, AsyncBufReadExt, AsyncWrite, AsyncWriteExt};

pub struct Request {
    pub id: Option<JsonRpcId>,
    pub method: String,
    pub params: Value,
}

#[derive(Debug)]
pub struct ParseFailure {
    code: i64,
    message: &'static str,
}

impl ParseFailure {
    pub fn response(self) -> JsonRpcResponse {
        JsonRpcResponse::err(JsonRpcId::Null, self.code, self.message, None)
    }
}

pub fn parse_line(line: &[u8]) -> Result<Value, ParseFailure> {
    serde_json::from_slice(line).map_err(|_| ParseFailure {
        code: PARSE_ERROR,
        message: "Invalid JSON",
    })
}

pub fn parse_request(message: Value) -> Result<Request, ParseFailure> {
    let invalid = || ParseFailure {
        code: INVALID_REQUEST,
        message: "Invalid JSON-RPC request",
    };
    let Value::Object(mut fields) = message else {
        return Err(invalid());
    };
    if fields.remove("jsonrpc").as_ref().and_then(Value::as_str) != Some("2.0") {
        return Err(invalid());
    }
    let Some(Value::String(method)) = fields.remove("method") else {
        return Err(invalid());
    };
    let id = fields
        .remove("id")
        .map(serde_json::from_value)
        .transpose()
        .map_err(|_| invalid())?;
    let params = fields.remove("params").unwrap_or(Value::Null);
    if !matches!(params, Value::Null | Value::Array(_) | Value::Object(_)) {
        return Err(invalid());
    }
    Ok(Request { id, method, params })
}

// Limit inbound requests while allowing scan summaries of arbitrary size in responses.
pub async fn read_request(
    reader: &mut (impl AsyncBufRead + Unpin),
    line: &mut Vec<u8>,
) -> io::Result<usize> {
    const LIMIT: u64 = 8 * 1024 * 1024;
    line.clear();
    let count = io::AsyncReadExt::take(reader, LIMIT + 1)
        .read_until(b'\n', line)
        .await?;
    if count as u64 > LIMIT {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "JSON-RPC request exceeds 8 MiB",
        ));
    }
    Ok(count)
}

pub async fn write_line(
    writer: &mut (impl AsyncWrite + Unpin),
    value: &impl serde::Serialize,
) -> anyhow::Result<()> {
    let mut line = serde_json::to_vec(value)?;
    line.push(b'\n');
    writer.write_all(&line).await?;
    writer.flush().await?;
    Ok(())
}
