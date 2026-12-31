//! Talking to a Jupyter kernel, wherever it runs.

pub mod env;
mod local;
pub mod picks;
mod process;
pub mod pyenv;
pub mod spec;
mod wire;

use anyhow::Result;
use serde_json::{Value, json};
use spec::KernelSpec;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;
use tokio::sync::mpsc;
pub use wire::Message;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Channel {
    Shell,
    IoPub,
    Stdin,
    Control,
}

#[derive(Debug)]
pub enum KernelEventKind {
    Msg(Channel, Message),
    /// the kernel is gone, and why
    Died(String),
}

#[derive(Debug)]
pub struct KernelEvent {
    pub nb: String,
    pub generation: u64,
    pub kind: KernelEventKind,
}

/// Where a kernel's messages go, tagged with the notebook and the start they belong to
/// (events of an earlier kernel can still be in the queue after a restart).
#[derive(Clone)]
pub struct Events {
    pub tx: mpsc::UnboundedSender<KernelEvent>,
    pub nb: String,
    pub generation: u64,
}

impl Events {
    /// False once nobody listens any more.
    fn send(&self, kind: KernelEventKind) -> bool {
        self.tx
            .send(KernelEvent {
                nb: self.nb.clone(),
                generation: self.generation,
                kind,
            })
            .is_ok()
    }
}

/// A running kernel. Dropping it kills the kernel and everything it started.
pub struct KernelConn {
    /// content of its `kernel_info_reply`
    pub info: Value,
    session: String,
    link: local::Local,
}

impl KernelConn {
    /// Start a kernel process and wait until it answers. From then on every message
    /// is forwarded to `events`.
    pub async fn launch(spec: &KernelSpec, cwd: &Path, events: Events) -> Result<KernelConn> {
        let session = uuid::Uuid::new_v4().to_string();
        let (link, info) = local::launch(spec, cwd, &session, events).await?;
        Ok(KernelConn {
            info,
            session,
            link,
        })
    }

    fn send(
        &self,
        channel: Channel,
        msg_type: &str,
        content: Value,
        parent: Option<&Value>,
    ) -> Result<String> {
        let msg = Message::new(&self.session, msg_type, content, parent);
        let id = msg.id().to_string();
        self.link.send(channel, &msg)?;
        Ok(id)
    }

    /// Run code. The caller sends one cell at a time and decides what an error stops, so
    /// the kernel must not drop requests by itself.
    pub fn execute(&self, code: &str) -> Result<String> {
        self.send(
            Channel::Shell,
            "execute_request",
            json!({
                "code": code, "silent": false, "store_history": true,
                "user_expressions": {}, "allow_stdin": true, "stop_on_error": false,
            }),
            None,
        )
    }

    pub fn complete(&self, code: &str, cursor: u64) -> Result<String> {
        let content = json!({"code": code, "cursor_pos": cursor});
        self.send(Channel::Shell, "complete_request", content, None)
    }

    pub fn inspect(&self, code: &str, cursor: u64) -> Result<String> {
        let content = json!({"code": code, "cursor_pos": cursor, "detail_level": 0});
        self.send(Channel::Shell, "inspect_request", content, None)
    }

    /// Answer an `input_request`, given its header.
    pub fn input_reply(&self, value: &str, request: &Value) -> Result<()> {
        let content = json!({ "value": value });
        self.send(Channel::Stdin, "input_reply", content, Some(request))?;
        Ok(())
    }

    pub fn interrupt(&self) -> Result<()> {
        if !self.link.interrupt() {
            self.send(Channel::Control, "interrupt_request", json!({}), None)?;
        }
        Ok(())
    }

    /// Ask the kernel to exit, and kill whatever is left after `grace`. The returned
    /// future resolves when it is gone; the kernel stops whether or not it is awaited.
    pub fn stop(self: Arc<Self>, grace: Duration) -> impl Future<Output = ()> + Send + 'static {
        let content = json!({ "restart": false });
        let _ = self.send(Channel::Control, "shutdown_request", content, None);
        let gone = self.link.stop(grace);
        let stopping = tokio::spawn(async move {
            gone.await;
            drop(self); // not earlier: the request still has to go out
        });
        async {
            let _ = stopping.await;
        }
    }
}
