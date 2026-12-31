//! What the engine knows: open notebooks, their kernels, what runs and what waits.

use crate::kernel::remote::Target;
use crate::kernel::spec::KernelSpec;
use crate::kernel::{KernelConn, KernelEvent, env, picks};
use crate::notebook::{self, Notebook};
use crate::recovery::{self, Recovery};
use crate::render;
use crate::widgets::Widgets;
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::Instant;
use tokio::sync::{Notify, mpsc, oneshot};
use tokio::task::AbortHandle;

/// Lines for Neovim. Unbounded, so nothing here ever waits for the editor.
#[derive(Clone)]
pub struct Out {
    lines: mpsc::UnboundedSender<String>,
    unsent: Arc<AtomicUsize>,
}

impl Out {
    pub fn new() -> (Self, mpsc::UnboundedReceiver<String>) {
        let (lines, rx) = mpsc::unbounded_channel();
        let unsent = Arc::default();
        (Out { lines, unsent }, rx)
    }

    pub fn send(&self, v: Value) {
        self.unsent.fetch_add(1, Ordering::Relaxed);
        let _ = self.lines.send(v.to_string());
    }

    pub fn event(&self, name: &str, params: Value) {
        self.send(json!({ "event": name, "params": params }));
    }

    /// Something the user should read.
    pub fn log(&self, level: &str, message: impl AsRef<str>) {
        let message = message.as_ref();
        self.event("log", json!({ "level": level, "message": message }));
    }

    pub fn sent_one(&self) {
        self.unsent.fetch_sub(1, Ordering::Relaxed);
    }

    /// The editor is not keeping up (it may be waiting at a prompt).
    pub fn is_behind(&self) -> bool {
        self.unsent.load(Ordering::Relaxed) > 20
    }
}

/// Shared by every task.
pub struct App {
    state: Mutex<State>,
    pub out: Out,
    pub events: mpsc::UnboundedSender<KernelEvent>,
    /// there is new output to show
    pub wake: Notify,
}

pub type Shared = Arc<App>;

impl App {
    pub fn new(state: State, out: Out, events: mpsc::UnboundedSender<KernelEvent>) -> Shared {
        Arc::new(App {
            state: Mutex::new(state),
            out,
            events,
            wake: Notify::new(),
        })
    }

    /// Never held across an await. A panic elsewhere must not take the kernels down with
    /// it, so a poisoned lock is used as it is.
    pub fn lock(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

pub struct State {
    pub docs: HashMap<String, Doc>,
    pub generation: u64,
    pub render: render::Opts,
    /// prepare a Python environment by itself when none is usable (`auto_kernel`)
    pub auto_kernel: bool,
}

impl State {
    pub fn doc(&mut self, nb: &str) -> anyhow::Result<&mut Doc> {
        self.docs
            .get_mut(nb)
            .ok_or_else(|| anyhow::anyhow!("notebook is not open"))
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum KState {
    Off,
    /// getting an environment ready, or waiting for the kernel to answer
    Starting,
    Ready,
}

pub struct Kernel {
    pub state: KState,
    /// which start the current kernel belongs to; events of earlier ones are ignored
    pub generation: u64,
    pub conn: Option<Arc<KernelConn>>,
    pub spec: Option<KernelSpec>,
    /// the kernel chosen by hand, which stays the choice for this notebook
    pub picked: Option<String>,
    /// the kernel on a Jupyter server to use instead of one here
    pub remote: Option<Target>,
    pub starting: Option<AbortHandle>,
    /// msg_id → who waits for the answer. Dropped with the kernel, so nobody waits for a
    /// kernel that is gone.
    pub replies: HashMap<String, oneshot::Sender<Value>>,
    /// tells who waits for an answer about variables to give up
    pub stop_asking: Arc<Notify>,
    /// header of the `input_request` waiting for an answer
    pub input: Option<Value>,
}

/// A cell waiting for its turn, with its code as it was when the user ran it.
pub struct Waiting {
    pub cell: String,
    pub code: String,
}

/// One execution. It is over once both its `execute_reply` (shell) and its `status: idle`
/// (iopub) arrived: the two sockets are not ordered.
pub struct Run {
    pub cell: String,
    /// as in `cell` events: running, then done / error / aborted
    pub state: &'static str,
    pub reply: Option<(&'static str, Instant)>,
    pub idle: Option<Instant>,
    /// when the kernel got to it
    pub started: Option<Instant>,
    pub last_message: Instant,
    pub interrupt: Interrupt,
    /// `clear_output(wait=True)`: clear when the next output comes
    pub clear_next: bool,
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum Interrupt {
    None,
    /// asked for before the kernel got to the cell
    Wanted,
    Sent(Instant),
    /// sent, and the user knows that the cell takes no notice
    Ignored,
}

impl Run {
    pub fn new(cell: String) -> Self {
        Run {
            cell,
            state: "running",
            reply: None,
            idle: None,
            started: None,
            last_message: Instant::now(),
            interrupt: Interrupt::None,
            clear_next: false,
        }
    }
}

pub struct Doc {
    pub nb: Notebook,
    pub comment: String,
    pub recovery: Recovery,
    pub kernel: Kernel,
    /// Cells go to the kernel one at a time, so stopping only takes emptying this.
    pub queue: VecDeque<Waiting>,
    /// msg_id of the execution in progress
    pub current: Option<String>,
    /// by msg_id: the current execution, and the last one of each cell, whose late output
    /// (from a thread, a background task) still belongs to it
    pub runs: HashMap<String, Run>,
    /// display_id → where it is shown: cell and index of the output
    pub displays: HashMap<String, Vec<(String, usize)>>,
    pub widgets: Widgets,
    /// cells with output the editor hasn't seen
    pub dirty: HashSet<String>,
}

impl Doc {
    pub fn new(nb: Notebook) -> Self {
        Doc {
            comment: notebook::comment_for(&nb.language()).to_string(),
            recovery: Recovery::start(recovery::dir().as_deref(), &nb.path),
            kernel: Kernel {
                state: KState::Off,
                generation: 0,
                conn: None,
                spec: None,
                picked: picks::get(&nb.path),
                remote: None,
                starting: None,
                replies: HashMap::new(),
                stop_asking: Arc::default(),
                input: None,
            },
            nb,
            queue: VecDeque::new(),
            current: None,
            runs: HashMap::new(),
            displays: HashMap::new(),
            widgets: Widgets::default(),
            dirty: HashSet::new(),
        }
    }

    /// Take the notebook as it is on disk now. What runs goes on: its cells keep the
    /// output they have so far. Cells that are gone don't get to run.
    pub fn reload(&mut self, mut nb: Notebook) {
        nb.take_ids(&self.nb);
        let running = self.running_cell().map(String::from);
        if let Some(id) = &running
            && let (Some(old), Some(new)) = (self.nb.cell_mut(id), nb.cell_mut(id))
        {
            new.outputs = std::mem::take(&mut old.outputs);
            new.execution_count = old.execution_count;
        }
        nb.selection = self.nb.selection.take();
        self.queue.retain(|w| nb.cell(&w.cell).is_some());
        for places in self.displays.values_mut() {
            places.retain(|(cell, _)| Some(cell) == running.as_ref());
        }
        self.comment = notebook::comment_for(&nb.language()).to_string();
        self.nb = nb;
        self.recovery.drop_changes(&self.nb);
    }

    pub fn running_cell(&self) -> Option<&str> {
        Some(self.runs.get(self.current.as_ref()?)?.cell.as_str())
    }

    /// The state of a cell as `cell` events name it.
    pub fn cell_state(&self, cell: &str) -> &'static str {
        if self.running_cell() == Some(cell) {
            return "running";
        }
        if self.queue.iter().any(|w| w.cell == cell) {
            return "queued";
        }
        self.runs
            .values()
            .find(|r| r.cell == cell)
            .map_or("idle", |r| r.state)
    }

    /// Empty a cell, for a new run or because the user asked.
    pub fn clear_outputs(&mut self, cell: &str) {
        if let Some(c) = self.nb.cell_mut(cell) {
            c.outputs.clear();
        }
        for places in self.displays.values_mut() {
            places.retain(|(c, _)| c != cell);
        }
        self.displays.retain(|_, places| !places.is_empty());
    }

    pub fn dir(&self) -> PathBuf {
        self.nb
            .path
            .parent()
            .filter(|p| !p.as_os_str().is_empty())
            .map(Path::to_path_buf)
            .unwrap_or_else(|| std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")))
    }
}

/// A `cell` event with the cell's outputs.
pub fn cell_payload(doc: &Doc, nb_id: &str, cell_id: &str, opts: &render::Opts) -> Value {
    let Some(c) = doc.nb.cell(cell_id) else {
        return Value::Null;
    };
    // an output that can't be drawn must not take the engine and its kernels down
    let draw = || render::render(&doc.widgets.as_text(&c.outputs), opts);
    let rendered = std::panic::catch_unwind(std::panic::AssertUnwindSafe(draw));
    json!({
        "nb": nb_id, "cell": cell_id, "state": doc.cell_state(cell_id),
        "count": c.execution_count, "rendered": rendered.unwrap_or_default(),
    })
}

/// A `kernel` event.
pub fn kernel_payload(nb_id: &str, doc: &Doc, state: &str) -> Value {
    let spec = doc.kernel.spec.as_ref();
    json!({
        "nb": nb_id, "state": state,
        "name": spec.map(|s| s.name.clone()),
        "display_name": spec.map(|s| s.display_name.clone()),
        "gpu": env::gpu_known(),
        "python": spec.and_then(KernelSpec::python),
        "remote": doc.kernel.remote.as_ref().map_or(json!(false), |t| json!(t.server.host())),
    })
}
