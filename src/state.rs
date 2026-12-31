//! What the engine knows: open notebooks, their kernels, and the events sent about them.

use crate::kernel::spec::{self, KernelSpec};
use crate::kernel::{KernelConn, env};
use crate::notebook::Notebook;
use crate::render;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tokio::sync::{Mutex, mpsc, oneshot};

#[derive(Clone)]
pub struct Out(pub mpsc::UnboundedSender<String>);

impl Out {
    pub fn send(&self, v: Value) {
        let _ = self.0.send(v.to_string());
    }
    pub fn event(&self, name: &str, params: Value) {
        self.send(json!({ "event": name, "params": params }));
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
pub enum KState {
    Starting,
    Ready,
    Dead,
}

pub struct KernelSlot {
    pub state: KState,
    pub generation: u64,
    pub conn: Option<Arc<KernelConn>>,
    pub spec: Option<KernelSpec>,
    /// cells waiting for the kernel to come up
    pub queue: Vec<String>,
    pub last_input_request: Option<Value>,
}

pub struct Doc {
    pub nb: Notebook,
    pub comment: String,
    pub kernel: KernelSlot,
    /// msg_id -> cell id for running executions
    pub running: HashMap<String, String>,
    /// msg_id -> final state, for executions whose execute_reply arrived but
    /// whose iopub `idle` has not yet (late outputs still belong to the cell)
    pub replied: HashMap<String, &'static str>,
    /// msg_ids whose iopub `idle` arrived before their execute_reply
    pub idled: Vec<String>,
}

/// An execution is over once both its execute_reply (shell) and its
/// `status: idle` (iopub) arrived: the two sockets are not ordered.
pub fn finish_execution(st: &mut State, out: &Out, nb_id: &str, msg_id: &str, state: &str) {
    let Some(doc) = st.docs.get_mut(nb_id) else {
        return;
    };
    doc.replied.remove(msg_id);
    doc.idled.retain(|m| m != msg_id);
    let Some(cid) = doc.running.remove(msg_id) else {
        return;
    };
    if let Some(c) = doc.nb.cell_mut(&cid) {
        c.extra.remove("_uraynus_clear_wait");
    }
    let idle = doc.running.is_empty() && doc.kernel.queue.is_empty();
    st.dirty.retain(|(n, c)| !(n == nb_id && c == &cid));
    out.event("cell", cell_payload(st, nb_id, &cid, state));
    if idle {
        let doc = st.docs.get(nb_id).unwrap();
        out.event("kernel", kernel_payload(nb_id, doc, "idle"));
    }
}

pub struct State {
    pub docs: HashMap<String, Doc>,
    pub replies: HashMap<String, oneshot::Sender<Value>>,
    pub generation: u64,
    pub render: render::Opts,
    /// kernels found per notebook directory (each project has its own envs)
    pub specs_cache: HashMap<PathBuf, Vec<KernelSpec>>,
    /// prepare a Python environment by itself when none is usable (`auto_kernel`)
    pub auto_kernel: bool,
    /// cells with new output not yet sent to the editor (flushed every 30 ms)
    pub dirty: Vec<(String, String)>,
}

pub fn mark_dirty(st: &mut State, nb: &str, cell: &str) {
    if !st.dirty.iter().any(|(n, c)| n == nb && c == cell) {
        st.dirty.push((nb.to_string(), cell.to_string()));
    }
}

pub type Shared = Arc<Mutex<State>>;

pub fn notebook_dir(nb: &Notebook) -> PathBuf {
    nb.path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .map(Path::to_path_buf)
        .unwrap_or_else(|| std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")))
}

pub fn cell_payload(st: &State, nb_id: &str, cell_id: &str, cell_state: &str) -> Value {
    let Some(c) = st.docs.get(nb_id).and_then(|d| d.nb.cell(cell_id)) else {
        return Value::Null;
    };
    let r = render::render(&c.outputs, &st.render);
    json!({
        "nb": nb_id, "cell": cell_id, "state": cell_state,
        "count": c.execution_count, "rendered": r,
    })
}

pub fn kernel_payload(nb_id: &str, doc: &Doc, state: &str) -> Value {
    let spec = doc.kernel.spec.as_ref();
    json!({
        "nb": nb_id, "state": state,
        "name": spec.map(|s| s.name.clone()),
        "display_name": spec.map(|s| s.display_name.clone()),
        "gpu": env::gpu_known(),
        "python": spec.and_then(spec_python),
    })
}

/// The interpreter a Python kernel runs on, so language servers resolve the same imports.
pub fn spec_python(spec: &KernelSpec) -> Option<String> {
    let exe = spec.argv.first()?;
    if !spec.language.eq_ignore_ascii_case("python") {
        return None;
    }
    if Path::new(exe).is_absolute() {
        return Some(exe.clone());
    }
    spec::which(exe).map(|p| p.to_string_lossy().into_owned())
}

impl State {
    pub fn specs(&mut self, cwd: &Path, refresh: bool) -> Vec<KernelSpec> {
        if refresh || !self.specs_cache.contains_key(cwd) {
            self.specs_cache
                .insert(cwd.to_path_buf(), spec::discover(cwd));
        }
        self.specs_cache.get(cwd).cloned().unwrap_or_default()
    }
}
