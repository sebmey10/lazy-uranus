//! A kernel process on this machine, talked to over ZeroMQ.

use super::process::{self, Group};
use super::spec::KernelSpec;
use super::wire::{self, Message, Signer};
use super::{Channel, Events, KernelEventKind, env, pyenv};
use anyhow::{Context, Result, anyhow, bail};
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::process::{ExitStatus, Stdio};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tokio::io::AsyncReadExt;
use tokio::process::{Child, ChildStderr, Command};
use tokio::sync::{mpsc, oneshot, watch};
use tokio::task::AbortHandle;
use tokio::time::{Instant, sleep, timeout};
use zeromq::prelude::*;
use zeromq::{DealerSocket, SocketOptions, SubSocket, ZmqMessage};

const STARTUP_TIMEOUT: Duration = Duration::from_secs(120);

/// How long to wait for an answer before connecting afresh.
const PATIENCE: Duration = Duration::from_secs(5);

pub struct Local {
    signer: Signer,
    shell: mpsc::UnboundedSender<ZmqMessage>,
    control: mpsc::UnboundedSender<ZmqMessage>,
    stdin: mpsc::UnboundedSender<ZmqMessage>,
    /// tells the task that owns the process to stop it, within this time
    stop: Mutex<Option<oneshot::Sender<Duration>>>,
    gone: watch::Receiver<bool>,
    readers: Vec<AbortHandle>,
    #[cfg(unix)]
    interrupts: Option<Arc<Group>>,
    #[cfg(windows)]
    interrupts: Option<(u32, Arc<process::win::InterruptEvent>)>,
}

impl Drop for Local {
    fn drop(&mut self) {
        for task in &self.readers {
            task.abort();
        }
    }
}

impl Local {
    pub fn send(&self, channel: Channel, msg: &Message) -> Result<()> {
        let queue = match channel {
            Channel::Control => &self.control,
            Channel::Stdin => &self.stdin,
            Channel::Shell | Channel::IoPub => &self.shell,
        };
        queue
            .send(wire::encode(&self.signer, msg)?)
            .map_err(|_| anyhow!("the kernel is gone"))
    }

    /// Interrupt the kernel, and send it a message after that. False when it wants an
    /// `interrupt_request` message instead.
    pub fn interrupt(&self, then: &Message) -> Result<bool> {
        let Some(target) = &self.interrupts else {
            return Ok(false);
        };
        #[cfg(unix)]
        {
            target.interrupt();
            self.send(Channel::Shell, then)?;
        }
        #[cfg(windows)]
        {
            let (pid, event) = target.clone();
            let then = wire::encode(&self.signer, then)?;
            let shell = self.shell.clone();
            tokio::spawn(async move {
                if !process::win::ctrl_c(pid).await {
                    event.set();
                }
                let _ = shell.send(then);
            });
        }
        Ok(true)
    }

    /// Resolves when the process is gone.
    pub async fn stop(&self, grace: Duration) {
        if let Some(stop) = self.stop.lock().unwrap().take() {
            let _ = stop.send(grace);
        }
        let _ = self.gone.clone().wait_for(|gone| *gone).await;
    }
}

/// The file that tells a kernel where to listen. It holds the key that lets a client run
/// code, so only the user may read it, and it goes as soon as the kernel is up.
struct ConnectionFile(PathBuf);

impl ConnectionFile {
    fn write(conn: &Value) -> Result<Self> {
        let dir = dirs::runtime_dir()
            .or_else(dirs::data_local_dir)
            .unwrap_or_else(std::env::temp_dir)
            .join("lazy-uraynus");
        std::fs::create_dir_all(&dir)?;
        remove_old_files(&dir);
        let path = dir.join(format!("kernel-{}.json", uuid::Uuid::new_v4().simple()));
        let mut options = std::fs::OpenOptions::new();
        options.write(true).create_new(true);
        #[cfg(unix)]
        std::os::unix::fs::OpenOptionsExt::mode(&mut options, 0o600);
        let file = options
            .open(&path)
            .with_context(|| format!("could not write {}", path.display()))?;
        serde_json::to_writer_pretty(file, conn)?;
        Ok(ConnectionFile(path))
    }
}

/// Files of engines that were killed while a kernel was starting.
fn remove_old_files(dir: &Path) {
    let old = |entry: &std::fs::DirEntry| {
        let age = entry.metadata().and_then(|m| m.modified());
        let age = age.ok().and_then(|t| t.elapsed().ok());
        age.is_some_and(|age| age > 2 * STARTUP_TIMEOUT)
    };
    let entries = std::fs::read_dir(dir).into_iter().flatten().flatten();
    for entry in entries.filter(old) {
        if entry.file_name().to_string_lossy().starts_with("kernel-") {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

impl Drop for ConnectionFile {
    fn drop(&mut self) {
        let removed = std::fs::remove_file(&self.0);
        if cfg!(windows) && removed.is_err() {
            // open at this moment: in a kernel that is just being ended, or a virus scanner
            let path = self.0.clone();
            std::thread::spawn(move || {
                for _ in 0..50 {
                    std::thread::sleep(Duration::from_millis(100));
                    if std::fs::remove_file(&path).is_ok() {
                        return;
                    }
                }
            });
        }
    }
}

/// The last few KB a kernel wrote to stderr, to explain why it died.
#[derive(Clone, Default)]
struct Tail(Arc<Mutex<Vec<u8>>>);

impl Tail {
    const KEEP: usize = 4000;

    fn follow(&self, mut stderr: ChildStderr) {
        let tail = self.clone();
        tokio::spawn(async move {
            let mut chunk = [0u8; 4096];
            while let Ok(n @ 1..) = stderr.read(&mut chunk).await {
                let mut kept = tail.0.lock().unwrap();
                kept.extend_from_slice(&chunk[..n]);
                if kept.len() > 2 * Self::KEEP {
                    let cut = kept.len() - Self::KEEP;
                    kept.drain(..cut);
                }
            }
        });
    }

    fn forget(&self) {
        self.0.lock().unwrap().clear();
    }

    /// Wait until it says that another program was faster to take one of its ports.
    async fn port_is_taken(&self) {
        while !port_is_taken(&String::from_utf8_lossy(&self.0.lock().unwrap())) {
            sleep(Duration::from_millis(100)).await;
        }
    }

    fn text(&self) -> String {
        let kept = self.0.lock().unwrap();
        let text = String::from_utf8_lossy(&kept);
        let lines: Vec<&str> = text.trim().lines().collect();
        lines[lines.len().saturating_sub(15)..].join("\n")
    }

    /// `why`, followed by what the kernel had to say.
    fn explain(&self, why: &str) -> String {
        format!("{why}\n{}", self.text()).trim_end().to_string()
    }
}

fn describe_exit(status: std::io::Result<ExitStatus>) -> String {
    let Ok(status) = status else {
        return "stopped".into();
    };
    #[cfg(unix)]
    if let Some(signal) = std::os::unix::process::ExitStatusExt::signal(&status) {
        return match signal {
            libc::SIGKILL => "was killed, most likely because the machine ran out of memory".into(),
            libc::SIGSEGV => "crashed (segmentation fault)".into(),
            libc::SIGABRT => "crashed (abort)".into(),
            other => format!("was stopped by signal {other}"),
        };
    }
    match status.code() {
        // what Windows ends a program with
        Some(code) if code as u32 == 0xC000_0005 => "crashed (segmentation fault)".into(),
        Some(code) if code as u32 == 0xC000_00FD => "crashed (stack overflow)".into(),
        Some(code) if code as u32 == 0xC000_0409 => "crashed (abort)".into(),
        Some(code) => format!("exited with code {code}"),
        None => "stopped".into(),
    }
}

fn free_ports<const N: usize>() -> Result<[u16; N]> {
    // Hold all listeners at once so the ports are distinct.
    let mut held = Vec::with_capacity(N);
    let mut ports = [0; N];
    for port in &mut ports {
        let listener = std::net::TcpListener::bind("127.0.0.1:0")?;
        *port = listener.local_addr()?.port();
        held.push(listener);
    }
    Ok(ports)
}

async fn connect_dealer(port: u16, identity: &str) -> Result<DealerSocket> {
    let mut opts = SocketOptions::default();
    let identity = zeromq::util::PeerIdentity::try_from(identity.as_bytes().to_vec())
        .map_err(|e| anyhow!("{e}"))?;
    opts.peer_identity(identity);
    let mut socket = DealerSocket::with_options(opts);
    socket.connect(&format!("tcp://127.0.0.1:{port}")).await?;
    Ok(socket)
}

fn writer<S: SocketSend + Send + 'static>(mut socket: S) -> mpsc::UnboundedSender<ZmqMessage> {
    let (tx, mut rx) = mpsc::unbounded_channel();
    tokio::spawn(async move {
        while let Some(msg) = rx.recv().await {
            if socket.send(msg).await.is_err() {
                break;
            }
        }
    });
    tx
}

fn reader<S: SocketRecv + Send + 'static>(
    mut socket: S,
    channel: Channel,
    signer: Signer,
    events: Events,
) -> AbortHandle {
    tokio::spawn(async move {
        loop {
            match socket.recv().await {
                Ok(raw) => {
                    if let Ok(msg) = wire::decode(&signer, raw)
                        && !events.send(KernelEventKind::Msg(channel, msg))
                    {
                        return;
                    }
                }
                // the socket reconnects by itself
                Err(_) => sleep(Duration::from_millis(100)).await,
            }
        }
    })
    .abort_handle()
}

/// In the words of Linux and macOS, or of ZeroMQ on Windows.
fn port_is_taken(error: &str) -> bool {
    error.contains("ddress already in use") || error.contains("ddress in use")
}

/// Start a kernel and wait until it answers. Returns the link and its kernel info.
pub async fn launch(
    spec: &KernelSpec,
    cwd: &Path,
    session: &str,
    events: Events,
) -> Result<(Local, Value)> {
    // The ports are free when we look, but another program can take one before the
    // kernel does. Then the kernel says so and exits: try again with other ports.
    for _ in 0..3 {
        match try_launch(spec, cwd, session, events.clone()).await {
            Err(e) if port_is_taken(&format!("{e:#}")) => {}
            done => return done,
        }
    }
    try_launch(spec, cwd, session, events).await
}

async fn try_launch(
    spec: &KernelSpec,
    cwd: &Path,
    session: &str,
    events: Events,
) -> Result<(Local, Value)> {
    let [shell_port, iopub_port, stdin_port, control_port, hb_port] = free_ports()?;
    let key = uuid::Uuid::new_v4().simple().to_string();
    let file = ConnectionFile::write(&json!({
        "shell_port": shell_port, "iopub_port": iopub_port, "stdin_port": stdin_port,
        "control_port": control_port, "hb_port": hb_port, "ip": "127.0.0.1", "key": key,
        "transport": "tcp", "signature_scheme": "hmac-sha256", "kernel_name": spec.name,
    }))?;
    let mut cmd = command(spec, cwd, &file.0)?;
    let by_signal = spec.interrupt_mode != "message";
    #[cfg(windows)]
    let event = process::win::InterruptEvent::new().filter(|_| by_signal);
    #[cfg(windows)]
    if let Some(event) = &event {
        cmd.env("JPY_INTERRUPT_EVENT", event.value());
    }
    let (mut child, group) = process::spawn(&mut cmd)?;
    let group = Arc::new(group);
    let tail = Tail::default();
    if let Some(stderr) = child.stderr.take() {
        tail.follow(stderr);
    }

    let signer = Signer::new(&key);
    let connect = async |attempt: usize| {
        // The kernel finds our stdin by the name of our shell, and ignores a second one of the
        // same name.
        let identity = format!("{session}-{attempt}");
        let shell = connect_dealer(shell_port, &identity).await?;
        let stdin = connect_dealer(stdin_port, &identity).await?;
        let control = connect_dealer(control_port, &identity).await?;
        let mut iopub = SubSocket::new();
        iopub
            .connect(&format!("tcp://127.0.0.1:{iopub_port}"))
            .await?;
        iopub.subscribe("").await?;
        let (shell_tx, mut shell_rx) = shell.split();
        let shell_tx = writer(shell_tx);
        let info = handshake(&signer, session, &shell_tx, &mut shell_rx, &mut iopub).await?;
        Ok::<_, anyhow::Error>((shell_tx, shell_rx, stdin, control, iopub, info))
    };
    // Until the kernel is there, one of its ports can belong to another program for a moment
    // (a second engine that looks for free ports). Then nobody ever answers: connect afresh.
    let connected = async {
        for attempt in 0.. {
            match timeout(PATIENCE, connect(attempt)).await {
                Ok(Ok(link)) => return Some(link),
                Ok(Err(_)) => sleep(Duration::from_millis(100)).await,
                Err(_) => {}
            }
        }
        None
    };
    let (shell_tx, shell_rx, stdin, control, iopub, info) = tokio::select! {
        ready = timeout(STARTUP_TIMEOUT, connected) => ready
            .ok()
            .flatten()
            .with_context(|| tail.explain("it did not answer in time"))?,
        status = child.wait() => {
            sleep(Duration::from_millis(100)).await; // for the last of its stderr
            bail!(tail.explain(&format!("it {}", describe_exit(status))));
        }
        // it wants to exit then, but can hang on the way out
        () = tail.port_is_taken() => bail!(tail.explain("one of its ports is taken")),
    };
    drop(file);
    tail.forget(); // warnings about its start don't explain a death later on

    let (stdin_tx, stdin_rx) = stdin.split();
    let (control_tx, control_rx) = control.split();
    let read = |channel| (channel, signer.clone(), events.clone());
    let (a, b, c, d) = (
        read(Channel::Shell),
        read(Channel::IoPub),
        read(Channel::Stdin),
        read(Channel::Control),
    );
    let readers = vec![
        reader(shell_rx, a.0, a.1, a.2),
        reader(iopub, b.0, b.1, b.2),
        reader(stdin_rx, c.0, c.1, c.2),
        reader(control_rx, d.0, d.1, d.2),
    ];

    let (stop_tx, stop_rx) = oneshot::channel();
    let (gone_tx, gone) = watch::channel(false);
    #[cfg(unix)]
    let interrupts = by_signal.then(|| group.clone());
    #[cfg(windows)]
    let interrupts = child.id().zip(event.map(Arc::new));
    tokio::spawn(own(child, group, stop_rx, gone_tx, tail, events));
    let local = Local {
        signer,
        shell: shell_tx,
        control: writer(control_tx),
        stdin: writer(stdin_tx),
        stop: Mutex::new(Some(stop_tx)),
        gone,
        readers,
        interrupts,
    };
    Ok((local, info))
}

fn command(spec: &KernelSpec, cwd: &Path, connection_file: &Path) -> Result<Command> {
    let file = connection_file.to_string_lossy();
    let resources = spec.resource_dir.to_string_lossy();
    let mut argv = spec.argv.iter().map(|arg| {
        arg.replace("{connection_file}", &file)
            .replace("{resource_dir}", &resources)
    });
    let program = argv
        .next()
        .with_context(|| format!("kernelspec '{}' has an empty argv", spec.name))?;
    let mut cmd = Command::new(program);
    cmd.args(argv)
        .current_dir(cwd)
        .envs(env::kernel_env())
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::piped());
    if let Some(prefix) = &spec.prefix {
        activate(&mut cmd, prefix);
    }
    cmd.envs(&spec.env);
    // ipykernel watches its parent and exits with it.
    #[cfg(unix)]
    cmd.env("JPY_PARENT_PID", std::process::id().to_string());
    #[cfg(windows)]
    if let Some(handle) = process::win::parent_handle() {
        cmd.env("JPY_PARENT_PID", handle);
    }
    Ok(cmd)
}

/// What an environment's activate script does: `!pip`, `!python` and the programs that
/// packages install are then those of the kernel's own environment.
fn activate(cmd: &mut Command, prefix: &Path) {
    let bin: &[&str] = if cfg!(windows) {
        &["Scripts", "", r"Library\bin"]
    } else {
        &["bin"]
    };
    let mut path: Vec<PathBuf> = bin.iter().map(|b| prefix.join(b)).collect();
    if let Some(rest) = std::env::var_os("PATH") {
        path.extend(std::env::split_paths(&rest));
    }
    if let Ok(path) = std::env::join_paths(path) {
        cmd.env("PATH", path);
    }
    let (set, unset) = if pyenv::is_venv(prefix) {
        ("VIRTUAL_ENV", "CONDA_PREFIX")
    } else {
        ("CONDA_PREFIX", "VIRTUAL_ENV")
    };
    cmd.env(set, prefix)
        .env_remove(unset)
        .env_remove("PYTHONHOME");
}

/// Wait for a `kernel_info_reply` *and* a first iopub message: only then is the
/// subscription live, and no output of the first cell can be missed.
async fn handshake(
    signer: &Signer,
    session: &str,
    shell_tx: &mpsc::UnboundedSender<ZmqMessage>,
    shell_rx: &mut (impl SocketRecv + Send),
    iopub: &mut SubSocket,
) -> Result<Value> {
    let mut info = None;
    let mut iopub_live = false;
    loop {
        let ask = Message::new(session, "kernel_info_request", json!({}), None);
        let _ = shell_tx.send(wire::encode(signer, &ask)?);
        let next_try = Instant::now() + Duration::from_millis(1500);
        while Instant::now() < next_try {
            tokio::select! {
                Ok(raw) = shell_rx.recv(), if info.is_none() => {
                    // any reply will do: an earlier attempt may answer late
                    if let Ok(msg) = wire::decode(signer, raw)
                        && msg.msg_type() == "kernel_info_reply"
                    {
                        info = Some(msg.content);
                    }
                }
                Ok(_) = iopub.recv(), if !iopub_live => iopub_live = true,
                _ = sleep(Duration::from_millis(100)) => {}
            }
            if iopub_live && let Some(info) = &info {
                return Ok(Value::clone(info));
            }
        }
    }
}

/// Own the process until it dies by itself or is told to stop.
async fn own(
    mut child: Child,
    group: Arc<Group>,
    stop: oneshot::Receiver<Duration>,
    gone: watch::Sender<bool>,
    tail: Tail,
    events: Events,
) {
    tokio::select! {
        status = child.wait() => {
            group.kill();
            sleep(Duration::from_millis(100)).await; // for the last of its stderr
            let why = describe_exit(status);
            // after a kill, stderr has nothing to do with it
            let why = if why.starts_with("was killed") { why } else { tail.explain(&why) };
            events.send(KernelEventKind::Died(why));
        }
        grace = stop => {
            let _ = timeout(grace.unwrap_or_default(), child.wait()).await;
            // what the kernel started (DataLoader workers, servers, ...) goes with it
            group.kill();
            let _ = child.wait().await;
        }
    }
    gone.send_replace(true);
}
