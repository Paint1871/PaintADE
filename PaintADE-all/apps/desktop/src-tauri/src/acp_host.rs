//! Optional ACP v1 subprocess transport.
//!
//! ACP is deliberately kept as an adapter.  The peer bridge remains the
//! collaboration bus, and callers can fall back to the ordinary PTY when an
//! ACP handshake is unavailable.
//!
//! Responses and notifications are drained but not dispatched — a permission
//! prompt (`session/request_permission`) is not implemented, so providers
//! that require interactive permission grants still need the PTY path.

#![allow(dead_code)]

use std::io::{BufRead, BufReader, Read, Write};
use std::path::Path;
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::{Arc, Mutex};

use paintade_acp::{
    encode_line, initialize, session_cancel, session_new, session_prompt, AgentEnv,
};

/// Request id used for the `session/new` handshake — the reader thread
/// watches for its response to learn the session id.
const SESSION_NEW_ID: u64 = 2;

pub struct AcpProcess {
    child: Child,
    stdin: ChildStdin,
    next_id: u64,
    session_id: Arc<Mutex<Option<String>>>,
}

/// Drain a pipe on its own thread so a chatty or stalled provider can never
/// fill the OS buffer and deadlock the transport. The bytes are discarded
/// unbuffered — a `Take` cap would let the pipe refill and wedge the child.
fn drain_pipe(mut stream: impl Read + Send + 'static) {
    std::thread::Builder::new()
        .name("paintade-acp-drain".into())
        .spawn(move || {
            let _ = std::io::copy(&mut stream, &mut std::io::sink());
        })
        .ok();
}

impl AcpProcess {
    pub fn launch(
        program: &str,
        cwd: &Path,
        mcp_command: &str,
        bridge_dir: &Path,
        identity: &AgentEnv<'_>,
    ) -> Result<Self, String> {
        let mut child = Command::new(program)
            .current_dir(cwd)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            // Same identity surface a PTY provider card gets — the provider's
            // own `paintade` calls must pass the bridge liveness check too.
            .env("PAINTADE_TOKEN", identity.agent_token)
            .env("PAINTADE_AGENT_TOKEN", identity.agent_token)
            .env("PAINTADE_AGENT_ID", identity.agent_id)
            .env("PAINTADE_AGENT_NAME", identity.agent_name)
            .env("PAINTADE_BRIDGE_DIR", bridge_dir)
            .env("PAINTADE_SESSION_PID", identity.session_pid.to_string())
            .env("PAINTADE_SESSION_START", identity.session_start)
            .spawn()
            .map_err(|_| "The ACP provider could not be started.".to_string())?;
        let mut stdin = child
            .stdin
            .take()
            .ok_or_else(|| "The ACP provider has no input channel.".to_string())?;
        let session_id: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
        if let Some(stdout) = child.stdout.take() {
            let slot = session_id.clone();
            std::thread::Builder::new()
                .name("paintade-acp-read".into())
                .spawn(move || {
                    for line in BufReader::new(stdout).lines() {
                        let Ok(line) = line else { break };
                        // The only response consumed today is the session id;
                        // notifications and other results are drained so the
                        // child never wedges on a full pipe.
                        if let Ok(value) = serde_json::from_str::<serde_json::Value>(&line) {
                            if value.get("id").and_then(|id| id.as_u64()) == Some(SESSION_NEW_ID) {
                                if let Some(id) = value
                                    .pointer("/result/sessionId")
                                    .and_then(|id| id.as_str())
                                {
                                    *slot.lock().unwrap_or_else(|e| e.into_inner()) =
                                        Some(id.to_string());
                                }
                            }
                        }
                    }
                })
                .map_err(|_| "The ACP provider could not be started.".to_string())?;
        }
        if let Some(stderr) = child.stderr.take() {
            drain_pipe(stderr);
        }
        let init = encode_line(&initialize(1))
            .map_err(|_| "The ACP initialize request could not be encoded.".to_string())?;
        stdin
            .write_all(&init)
            .and_then(|_| {
                let request = session_new(
                    SESSION_NEW_ID,
                    &cwd.to_string_lossy(),
                    mcp_command,
                    &bridge_dir.to_string_lossy(),
                    identity,
                );
                let data = encode_line(&request).map_err(std::io::Error::other)?;
                stdin.write_all(&data)
            })
            .and_then(|_| stdin.flush())
            .map_err(|_| "The ACP handshake could not be sent.".to_string())?;
        Ok(Self {
            child,
            stdin,
            next_id: 3,
            session_id,
        })
    }

    /// The session id from the `session/new` response, once it arrives.
    pub fn session_id(&self) -> Option<String> {
        self.session_id
            .lock()
            .unwrap_or_else(|e| e.into_inner())
            .clone()
    }

    pub fn prompt(&mut self, session_id: &str, text: &str) -> Result<u64, String> {
        let id = self.next_id;
        self.next_id = self.next_id.saturating_add(1);
        let data = encode_line(&session_prompt(id, session_id, text))
            .map_err(|_| "The ACP prompt could not be encoded.".to_string())?;
        self.stdin
            .write_all(&data)
            .and_then(|_| self.stdin.flush())
            .map_err(|_| "The ACP prompt could not be delivered.".to_string())?;
        Ok(id)
    }

    pub fn cancel(&mut self, session_id: &str) -> Result<u64, String> {
        let id = self.next_id;
        self.next_id = self.next_id.saturating_add(1);
        let data = encode_line(&session_cancel(id, session_id))
            .map_err(|_| "The ACP cancel request could not be encoded.".to_string())?;
        self.stdin
            .write_all(&data)
            .and_then(|_| self.stdin.flush())
            .map_err(|_| "The ACP cancel request could not be sent.".to_string())?;
        Ok(id)
    }
}

impl Drop for AcpProcess {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}
