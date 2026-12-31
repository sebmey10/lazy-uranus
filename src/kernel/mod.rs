//! Talking to a Jupyter kernel, wherever it runs.

pub mod env;
mod local;
pub mod picks;
mod process;
pub mod pyenv;
pub mod remote;
pub mod spec;
mod wire;

#[cfg(windows)]
pub use process::win::{accept_ctrl_c, press_ctrl_c};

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
    /// news about the connection, for the user
    Notice(String),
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
    link: Link,
}

enum Link {
    Local(local::Local),
    Remote(remote::Remote),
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
            link: Link::Local(link),
        })
    }

    /// The same with a kernel on a Jupyter server. `restart` clears one that runs already.
    pub async fn connect(
        target: &remote::Target,
        restart: bool,
        events: Events,
    ) -> Result<KernelConn> {
        let session = uuid::Uuid::new_v4().to_string();
        let (link, info) = remote::launch(target, restart, &session, events).await?;
        Ok(KernelConn {
            info,
            session,
            link: Link::Remote(link),
        })
    }

    pub fn is_remote(&self) -> bool {
        matches!(self.link, Link::Remote(_))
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
        match &self.link {
            Link::Local(kernel) => kernel.send(channel, &msg)?,
            Link::Remote(kernel) => kernel.send(channel, &msg)?,
        }
        Ok(id)
    }

    /// Is this the header of a request from here, not from another program on this kernel?
    pub fn asked(&self, header: &Value) -> bool {
        header["session"] == self.session.as_str()
    }

    /// Run code. The caller sends one cell at a time and decides what an error stops, so
    /// the kernel must not drop requests by itself. Without `count` it stays out of the
    /// history, and the next cell gets the number it would have had.
    pub fn execute(&self, code: &str, count: bool) -> Result<String> {
        self.send(
            Channel::Shell,
            "execute_request",
            json!({
                "code": code, "silent": false, "store_history": count,
                "user_expressions": {}, "allow_stdin": true, "stop_on_error": false,
            }),
            None,
        )
    }

    /// The value of an expression, without a trace: no output, no history, no `In[n]`. The
    /// reply's `user_expressions.answer` has it.
    pub fn evaluate(&self, expression: &str) -> Result<String> {
        self.send(
            Channel::Shell,
            "execute_request",
            json!({
                "code": "", "silent": true, "store_history": false,
                "user_expressions": { "answer": expression },
                "allow_stdin": false, "stop_on_error": false,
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
        // ipykernel notices a signal during `await` only when its event loop has something
        // to do: any question will do
        let question = Message::new(&self.session, "kernel_info_request", json!({}), None);
        match &self.link {
            Link::Remote(kernel) => kernel.interrupt(&question),
            Link::Local(kernel) => {
                if !kernel.interrupt(&question)? {
                    self.send(Channel::Control, "interrupt_request", json!({}), None)?;
                }
            }
        }
        Ok(())
    }

    /// Ask the kernel to exit, and kill whatever is left after `grace`. The returned
    /// future resolves when it is gone; the kernel stops whether or not it is awaited.
    pub fn stop(self: Arc<Self>, grace: Duration) -> impl Future<Output = ()> + Send + 'static {
        let stopping = tokio::spawn(async move {
            match &self.link {
                Link::Local(kernel) => {
                    let content = json!({ "restart": false });
                    let _ = self.send(Channel::Control, "shutdown_request", content, None);
                    kernel.stop(grace).await;
                }
                Link::Remote(kernel) => kernel.stop().await,
            }
        });
        async {
            let _ = stopping.await;
        }
    }
}
