//! Launching and talking to a Jupyter kernel over ZeroMQ.

pub mod env;
pub mod spec;
pub mod wire;

use anyhow::{Context, Result, anyhow, bail};
use serde_json::{Value, json};
use spec::KernelSpec;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, BufReader};
use tokio::sync::{mpsc, oneshot};
use tokio::time::{Instant, timeout};
use wire::{Message, Signer};
use zeromq::prelude::*;
use zeromq::{DealerSocket, SocketOptions, SubSocket, ZmqMessage};

/// Windows kernels are interrupted through an inheritable Win32 event whose handle is
/// passed in `JPY_INTERRUPT_EVENT` (what jupyter_client does).
#[cfg(windows)]
mod win {
    use windows_sys::Win32::Foundation::{CloseHandle, HANDLE};
    use windows_sys::Win32::Security::SECURITY_ATTRIBUTES;
    use windows_sys::Win32::System::Threading::{CreateEventW, SetEvent};

    pub struct InterruptEvent(HANDLE);
    // SAFETY: a Win32 event handle may be used from any thread.
    unsafe impl Send for InterruptEvent {}
    unsafe impl Sync for InterruptEvent {}

    impl InterruptEvent {
        pub fn new() -> Option<Self> {
            let sa = SECURITY_ATTRIBUTES {
                nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
                lpSecurityDescriptor: std::ptr::null_mut(),
                bInheritHandle: 1,
            };
            // SAFETY: valid attributes pointer, unnamed auto-reset event.
            let h = unsafe { CreateEventW(&sa, 0, 0, std::ptr::null()) };
            if h.is_null() {
                None
            } else {
                Some(InterruptEvent(h))
            }
        }
        pub fn handle_value(&self) -> usize {
            self.0 as usize
        }
        pub fn set(&self) {
            // SAFETY: handle is owned and valid until drop.
            unsafe {
                SetEvent(self.0);
            }
        }
    }

    impl Drop for InterruptEvent {
        fn drop(&mut self) {
            // SAFETY: we own the handle.
            unsafe {
                CloseHandle(self.0);
            }
        }
    }
}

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
    Died(String),
}

#[derive(Debug)]
pub struct KernelEvent {
    pub nb: String,
    pub generation: u64,
    pub kind: KernelEventKind,
}

pub struct KernelConn {
    #[cfg_attr(not(unix), allow(dead_code))]
    pub spec: KernelSpec,
    pub kernel_info: Value,
    session: String,
    signer: Signer,
    shell_tx: mpsc::UnboundedSender<ZmqMessage>,
    control_tx: mpsc::UnboundedSender<ZmqMessage>,
    stdin_tx: mpsc::UnboundedSender<ZmqMessage>,
    #[cfg_attr(not(unix), allow(dead_code))]
    pid: Option<u32>,
    kill_tx: Mutex<Option<oneshot::Sender<()>>>,
    #[cfg(windows)]
    interrupt_event: Option<win::InterruptEvent>,
}

fn free_ports(n: usize) -> Result<Vec<u16>> {
    // Hold all listeners at once so the ports are distinct.
    let ls: Vec<std::net::TcpListener> = (0..n)
        .map(|_| std::net::TcpListener::bind("127.0.0.1:0"))
        .collect::<std::io::Result<_>>()?;
    Ok(ls
        .iter()
        .map(|l| l.local_addr().map(|a| a.port()).unwrap_or(0))
        .collect())
}

fn runtime_dir() -> PathBuf {
    let d = std::env::temp_dir().join("lazy-uraynus");
    let _ = std::fs::create_dir_all(&d);
    d
}

/// Kill everything left in a kernel's process group (it was started with `process_group(0)`,
/// so the group id is the kernel's pid). Harmless when the group is already empty.
fn kill_group(pid: Option<u32>) {
    #[cfg(unix)]
    if let Some(pid) = pid {
        // SAFETY: kill(2) on the process group we created for the kernel.
        unsafe {
            libc::kill(-(pid as i32), libc::SIGKILL);
        }
    }
    #[cfg(not(unix))]
    let _ = pid;
}

fn sender_task<S: SocketSend + Send + 'static>(mut sock: S) -> mpsc::UnboundedSender<ZmqMessage> {
    let (tx, mut rx) = mpsc::unbounded_channel::<ZmqMessage>();
    tokio::spawn(async move {
        while let Some(m) = rx.recv().await {
            if sock.send(m).await.is_err() {
                break;
            }
        }
    });
    tx
}

fn recv_task<S: SocketRecv + Send + 'static>(
    mut sock: S,
    channel: Channel,
    signer: Signer,
    nb: String,
    generation: u64,
    events: mpsc::UnboundedSender<KernelEvent>,
) {
    tokio::spawn(async move {
        while let Ok(raw) = sock.recv().await {
            if let Ok(msg) = wire::decode(&signer, raw) {
                let ev = KernelEvent {
                    nb: nb.clone(),
                    generation,
                    kind: KernelEventKind::Msg(channel, msg),
                };
                if events.send(ev).is_err() {
                    break;
                }
            }
        }
    });
}

async fn connect_dealer(endpoint: &str, identity: &[u8]) -> Result<DealerSocket> {
    let mut opts = SocketOptions::default();
    opts.peer_identity(zeromq::util::PeerIdentity::try_from(identity).map_err(|e| anyhow!("{e}"))?);
    let mut s = DealerSocket::with_options(opts);
    s.connect(endpoint)
        .await
        .with_context(|| format!("connect {endpoint}"))?;
    Ok(s)
}

impl KernelConn {
    /// Start a kernel process, connect all channels, and wait until it answers
    /// `kernel_info_request`. Afterwards every message is forwarded to `events`.
    pub async fn launch(
        spec: KernelSpec,
        cwd: &Path,
        nb: String,
        generation: u64,
        events: mpsc::UnboundedSender<KernelEvent>,
    ) -> Result<KernelConn> {
        let ports = free_ports(5)?;
        let key = uuid::Uuid::new_v4().simple().to_string();
        let session = uuid::Uuid::new_v4().to_string();
        let conn_file =
            runtime_dir().join(format!("kernel-{}.json", uuid::Uuid::new_v4().simple()));
        let ip = "127.0.0.1";
        let conn = json!({
            "shell_port": ports[0], "iopub_port": ports[1], "stdin_port": ports[2],
            "control_port": ports[3], "hb_port": ports[4], "ip": ip, "key": key,
            "transport": "tcp", "signature_scheme": "hmac-sha256", "kernel_name": spec.name,
        });
        std::fs::write(&conn_file, serde_json::to_vec_pretty(&conn)?)?;

        let cf = conn_file.to_string_lossy().into_owned();
        let rd = spec.resource_dir.to_string_lossy().into_owned();
        let argv: Vec<String> = spec
            .argv
            .iter()
            .map(|a| {
                a.replace("{connection_file}", &cf)
                    .replace("{resource_dir}", &rd)
            })
            .collect();
        if argv.is_empty() {
            bail!("kernelspec '{}' has an empty argv", spec.name);
        }
        let mut cmd = tokio::process::Command::new(&argv[0]);
        cmd.args(&argv[1..])
            .current_dir(cwd)
            .envs(env::kernel_env())
            .envs(&spec.env)
            .env("JPY_SESSION_NAME", cwd.to_string_lossy().as_ref())
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::piped())
            .kill_on_drop(true);
        #[cfg(unix)]
        {
            // Own process group: a Ctrl-C in the editor's terminal must not hit the kernel.
            cmd.process_group(0);
            // ipykernel exits by itself if this process dies (it polls its parent).
            cmd.env("JPY_PARENT_PID", std::process::id().to_string());
        }
        #[cfg(windows)]
        let interrupt_event = win::InterruptEvent::new();
        #[cfg(windows)]
        if let Some(ev) = &interrupt_event {
            cmd.env("JPY_INTERRUPT_EVENT", ev.handle_value().to_string());
        }
        let mut child = cmd.spawn().with_context(|| {
            format!(
                "failed to start kernel '{}' ({})",
                spec.display_name, argv[0]
            )
        })?;
        let pid = child.id();

        // Keep the tail of stderr so we can explain startup failures.
        let stderr_tail = Arc::new(Mutex::new(String::new()));
        if let Some(err) = child.stderr.take() {
            let tail = stderr_tail.clone();
            tokio::spawn(async move {
                let mut lines = BufReader::new(err).lines();
                while let Ok(Some(l)) = lines.next_line().await {
                    let mut t = tail.lock().unwrap();
                    t.push_str(&l);
                    t.push('\n');
                    if t.len() > 8000 {
                        let cut = t.len() - 4000;
                        let cut = (cut..t.len()).find(|i| t.is_char_boundary(*i)).unwrap_or(0);
                        t.drain(..cut);
                    }
                }
            });
        }

        let signer = Signer::new(&key);
        let ep = |p: u16| format!("tcp://{ip}:{p}");
        let identity = session.as_bytes().to_vec();

        let setup = async {
            let shell = connect_dealer(&ep(ports[0]), &identity).await?;
            let stdin = connect_dealer(&ep(ports[2]), &identity).await?;
            let control = connect_dealer(&ep(ports[3]), &identity).await?;
            let mut iopub = SubSocket::new();
            iopub
                .connect(&ep(ports[1]))
                .await
                .context("connect iopub")?;
            iopub.subscribe("").await?;
            Ok::<_, anyhow::Error>((shell, stdin, control, iopub))
        };

        // Race socket setup against the kernel process exiting early.
        let fail = |why: String, tail: &Arc<Mutex<String>>| {
            let t = tail.lock().unwrap().trim().to_string();
            if t.is_empty() {
                anyhow!(why)
            } else {
                anyhow!("{why}\n{t}")
            }
        };
        let (shell, stdin, control, mut iopub) = tokio::select! {
            r = timeout(Duration::from_secs(60), setup) => match r {
                Ok(Ok(s)) => s,
                Ok(Err(e)) => return Err(fail(format!("{e:#}"), &stderr_tail)),
                Err(_) => return Err(fail("timed out connecting to kernel".into(), &stderr_tail)),
            },
            st = child.wait() => {
                tokio::time::sleep(Duration::from_millis(100)).await;
                return Err(fail(format!("kernel exited during startup ({})", st.map(|s| s.to_string()).unwrap_or_default()), &stderr_tail));
            }
        };

        let (shell_send, mut shell_recv) = shell.split();
        let (stdin_send, stdin_recv) = stdin.split();
        let (control_send, control_recv) = control.split();
        let shell_tx = sender_task(shell_send);

        // Handshake: kernel_info_reply on shell AND at least one iopub message, so we
        // know the SUB socket is live before any execution output is published.
        let deadline = Instant::now() + Duration::from_secs(90);
        let mut info: Option<Value> = None;
        let mut iopub_ok = false;
        while info.is_none() || !iopub_ok {
            if Instant::now() > deadline {
                return Err(fail(
                    "kernel did not respond to kernel_info_request".into(),
                    &stderr_tail,
                ));
            }
            if let Ok(Some(st)) = child.try_wait() {
                tokio::time::sleep(Duration::from_millis(100)).await;
                return Err(fail(
                    format!("kernel exited during startup ({st})"),
                    &stderr_tail,
                ));
            }
            let (m, _) = wire::encode(&signer, &session, "kernel_info_request", json!({}), None)?;
            let _ = shell_tx.send(m);
            let round = Instant::now() + Duration::from_millis(1500);
            while Instant::now() < round && (info.is_none() || !iopub_ok) {
                tokio::select! {
                    r = timeout(Duration::from_millis(100), shell_recv.recv()) => {
                        if let Ok(Ok(raw)) = r
                            && let Ok(msg) = wire::decode(&signer, raw) {
                                // any reply will do: an earlier attempt may answer late
                                if msg.msg_type() == "kernel_info_reply" {
                                    info = Some(msg.content);
                                }
                            }
                    }
                    r = timeout(Duration::from_millis(100), iopub.recv()) => {
                        if let Ok(Ok(_)) = r { iopub_ok = true; }
                    }
                }
            }
        }

        recv_task(
            shell_recv,
            Channel::Shell,
            signer.clone(),
            nb.clone(),
            generation,
            events.clone(),
        );
        recv_task(
            iopub,
            Channel::IoPub,
            signer.clone(),
            nb.clone(),
            generation,
            events.clone(),
        );
        recv_task(
            stdin_recv,
            Channel::Stdin,
            signer.clone(),
            nb.clone(),
            generation,
            events.clone(),
        );
        recv_task(
            control_recv,
            Channel::Control,
            signer.clone(),
            nb.clone(),
            generation,
            events.clone(),
        );

        // Watch the process; report death, or kill on request.
        let (kill_tx, kill_rx) = oneshot::channel::<()>();
        {
            let events = events.clone();
            let nb = nb.clone();
            let tail = stderr_tail.clone();
            let cf = conn_file.clone();
            tokio::spawn(async move {
                tokio::select! {
                    st = child.wait() => {
                        kill_group(pid);
                        tokio::time::sleep(Duration::from_millis(50)).await;
                        let t = tail.lock().unwrap().lines().rev().take(15).collect::<Vec<_>>().into_iter().rev().collect::<Vec<_>>().join("\n");
                        let why = format!("kernel died ({})\n{}", st.map(|s| s.to_string()).unwrap_or_default(), t);
                        let _ = events.send(KernelEvent { nb, generation, kind: KernelEventKind::Died(why) });
                    }
                    _ = kill_rx => {
                        // polite first, then force
                        if timeout(Duration::from_secs(2), child.wait()).await.is_err() {
                            let _ = child.kill().await;
                        }
                        // whatever the kernel started (DataLoader workers, servers, ...) goes too
                        kill_group(pid);
                    }
                }
                let _ = std::fs::remove_file(cf);
            });
        }

        Ok(KernelConn {
            spec,
            kernel_info: info.unwrap_or(Value::Null),
            session,
            signer,
            shell_tx,
            control_tx: sender_task(control_send),
            stdin_tx: sender_task(stdin_send),
            pid,
            kill_tx: Mutex::new(Some(kill_tx)),
            #[cfg(windows)]
            interrupt_event,
        })
    }

    fn send(
        &self,
        tx: &mpsc::UnboundedSender<ZmqMessage>,
        msg_type: &str,
        content: Value,
        parent: Option<&Value>,
    ) -> Result<String> {
        let (m, id) = wire::encode(&self.signer, &self.session, msg_type, content, parent)?;
        tx.send(m).map_err(|_| anyhow!("kernel channel closed"))?;
        Ok(id)
    }

    pub fn shell(&self, msg_type: &str, content: Value) -> Result<String> {
        self.send(&self.shell_tx, msg_type, content, None)
    }

    pub fn execute(&self, code: &str) -> Result<String> {
        self.shell(
            "execute_request",
            json!({
                "code": code, "silent": false, "store_history": true,
                "user_expressions": {}, "allow_stdin": true, "stop_on_error": true,
            }),
        )
    }

    pub fn input_reply(&self, value: &str, parent: &Value) -> Result<()> {
        self.send(
            &self.stdin_tx,
            "input_reply",
            json!({ "value": value }),
            Some(parent),
        )?;
        Ok(())
    }

    pub fn interrupt(&self) -> Result<()> {
        #[cfg(unix)]
        if self.spec.interrupt_mode != "message"
            && let Some(pid) = self.pid
        {
            // SAFETY: plain kill(2) on the kernel's pid.
            unsafe {
                libc::kill(pid as i32, libc::SIGINT);
            }
            return Ok(());
        }
        #[cfg(windows)]
        if let Some(ev) = &self.interrupt_event {
            ev.set();
            return Ok(());
        }
        self.send(&self.control_tx, "interrupt_request", json!({}), None)?;
        Ok(())
    }

    /// Send `shutdown_request` only (the caller kills the process later).
    pub fn request_shutdown(&self) {
        let _ = self.send(
            &self.control_tx,
            "shutdown_request",
            json!({ "restart": false }),
            None,
        );
    }

    /// Kill the kernel and everything it spawned, immediately.
    pub fn kill_now(&self) {
        #[cfg(unix)]
        if let Some(pid) = self.pid {
            // SAFETY: kill(2) on the kernel's own process group (it was started with process_group(0)).
            unsafe {
                libc::kill(-(pid as i32), libc::SIGKILL);
            }
        }
        if let Some(k) = self.kill_tx.lock().unwrap().take() {
            let _ = k.send(());
        }
    }

    /// Ask the kernel to exit, then make sure the process is gone.
    pub fn shutdown(&self) {
        let _ = self.send(
            &self.control_tx,
            "shutdown_request",
            json!({ "restart": false }),
            None,
        );
        if let Some(k) = self.kill_tx.lock().unwrap().take() {
            let _ = k.send(());
        }
    }
}

impl Drop for KernelConn {
    fn drop(&mut self) {
        self.shutdown();
    }
}
