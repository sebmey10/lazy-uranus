//! `uraynus` — the engine behind lazy-uraynus.
//!
//! Neovim starts this process once and talks to it with newline-delimited JSON on
//! stdin/stdout:
//!   request : {"id": 1, "method": "open", "params": {...}}
//!   response: {"id": 1, "result": ...}  |  {"id": 1, "error": "message"}
//!   event   : {"event": "cell", "params": {...}}

mod kernel;
mod notebook;
mod recovery;
mod render;

use anyhow::{Context, Result, anyhow};
use kernel::env;
use kernel::spec::{self, KernelSpec};
use kernel::{Channel, KernelConn, KernelEvent, KernelEventKind};
use notebook::{Marker, Notebook};
use recovery::Recovery;
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{Mutex, mpsc, oneshot};

const VERSION: &str = env!("CARGO_PKG_VERSION");

#[derive(Clone)]
struct Out(mpsc::UnboundedSender<String>);

impl Out {
    fn send(&self, v: Value) {
        let _ = self.0.send(v.to_string());
    }
    fn event(&self, name: &str, params: Value) {
        self.send(json!({ "event": name, "params": params }));
    }
}

#[derive(Debug, Clone, Copy, PartialEq)]
enum KState {
    Starting,
    Ready,
    Dead,
}

struct KernelSlot {
    state: KState,
    generation: u64,
    conn: Option<Arc<KernelConn>>,
    spec: Option<KernelSpec>,
    /// cells waiting for the kernel to come up
    queue: Vec<String>,
    last_input_request: Option<Value>,
}

struct Doc {
    nb: Notebook,
    comment: String,
    recovery: Recovery,
    kernel: KernelSlot,
    /// msg_id -> cell id for running executions
    running: HashMap<String, String>,
    /// msg_id -> final state, for executions whose execute_reply arrived but
    /// whose iopub `idle` has not yet (late outputs still belong to the cell)
    replied: HashMap<String, &'static str>,
    /// msg_ids whose iopub `idle` arrived before their execute_reply
    idled: Vec<String>,
}

/// An execution is over once both its execute_reply (shell) and its
/// `status: idle` (iopub) arrived: the two sockets are not ordered.
fn finish_execution(st: &mut State, out: &Out, nb_id: &str, msg_id: &str, state: &str) {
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

struct State {
    docs: HashMap<String, Doc>,
    replies: HashMap<String, oneshot::Sender<Value>>,
    generation: u64,
    render: render::Opts,
    /// kernels found per notebook directory (each project has its own envs)
    specs_cache: HashMap<PathBuf, Vec<KernelSpec>>,
    /// prepare a Python environment by itself when none is usable (`auto_kernel`)
    auto_kernel: bool,
    /// cells with new output not yet sent to the editor (flushed every 30 ms)
    dirty: Vec<(String, String)>,
}

fn mark_dirty(st: &mut State, nb: &str, cell: &str) {
    if !st.dirty.iter().any(|(n, c)| n == nb && c == cell) {
        st.dirty.push((nb.to_string(), cell.to_string()));
    }
}

type Shared = Arc<Mutex<State>>;

#[derive(Deserialize)]
struct Request {
    id: Value,
    method: String,
    #[serde(default)]
    params: Value,
}

fn p_str<'a>(p: &'a Value, k: &str) -> Result<&'a str> {
    p[k].as_str()
        .ok_or_else(|| anyhow!("missing parameter '{k}'"))
}

fn markers_from(p: &Value) -> Vec<Marker> {
    p["markers"]
        .as_array()
        .map(|a| {
            a.iter()
                .filter_map(|m| {
                    Some(Marker {
                        line: m["line"].as_u64()? as usize,
                        id: m["id"].as_str()?.to_string(),
                    })
                })
                .collect()
        })
        .unwrap_or_default()
}

fn lines_from(p: &Value) -> Option<Vec<String>> {
    p["lines"].as_array().map(|a| {
        a.iter()
            .map(|l| l.as_str().unwrap_or("").to_string())
            .collect()
    })
}

fn notebook_dir(nb: &Notebook) -> PathBuf {
    nb.path
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
        .map(Path::to_path_buf)
        .unwrap_or_else(|| std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")))
}

fn cell_payload(st: &State, nb_id: &str, cell_id: &str, cell_state: &str) -> Value {
    let Some(c) = st.docs.get(nb_id).and_then(|d| d.nb.cell(cell_id)) else {
        return Value::Null;
    };
    let r = render::render(&c.outputs, &st.render);
    json!({
        "nb": nb_id, "cell": cell_id, "state": cell_state,
        "count": c.execution_count, "rendered": r,
    })
}

fn kernel_payload(nb_id: &str, doc: &Doc, state: &str) -> Value {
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
fn spec_python(spec: &KernelSpec) -> Option<String> {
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
    fn specs(&mut self, cwd: &Path, refresh: bool) -> Vec<KernelSpec> {
        if refresh || !self.specs_cache.contains_key(cwd) {
            self.specs_cache
                .insert(cwd.to_path_buf(), spec::discover(cwd));
        }
        self.specs_cache.get(cwd).cloned().unwrap_or_default()
    }
}

/// Make sure a Python notebook has an environment with ipykernel before its kernel
/// starts (see `kernel/env.rs`). Progress and failures are reported as events.
async fn prepare_env(shared: &Shared, out: &Out, nb_id: &str) {
    // A uv project may need two steps (sync, then ipykernel); never loop forever.
    for _ in 0..3 {
        let (plan, cwd) = {
            let mut st = shared.lock().await;
            if !st.auto_kernel {
                return;
            }
            let Some(doc) = st.docs.get(nb_id) else {
                return;
            };
            if !doc.nb.language().eq_ignore_ascii_case("python") {
                return;
            }
            let cwd = notebook_dir(&doc.nb);
            let specs = st.specs(&cwd, false);
            (env::plan(&cwd, &specs), cwd)
        };
        let Some(plan) = plan else {
            return;
        };
        out.event(
            "kernel",
            json!({"nb": nb_id, "state": "preparing", "message": plan.describe()}),
        );
        let res = env::prepare(&plan).await;
        let mut st = shared.lock().await;
        st.specs(&cwd, true);
        if let Err(e) = res {
            out.event(
                "log",
                json!({"level": "error", "message": format!("lazy-uraynus could not prepare a Python environment: {e:#}")}),
            );
            return;
        }
    }
}

/// Start (or restart) the kernel for a notebook in the background.
fn start_kernel(
    shared: Shared,
    out: Out,
    events: mpsc::UnboundedSender<KernelEvent>,
    nb_id: String,
    wanted: Option<String>,
) {
    tokio::spawn(async move {
        env::gpu().await; // detected once, shown with the kernel status
        if wanted.is_none() {
            // a kernel the user picked by hand is used as is
            prepare_env(&shared, &out, &nb_id).await;
        }
        let (spec, cwd, generation) = {
            let mut st = shared.lock().await;
            st.generation += 1;
            let generation = st.generation;
            let Some(doc) = st.docs.get(&nb_id) else {
                return;
            };
            let cwd = notebook_dir(&doc.nb);
            let lang = doc.nb.language();
            let wanted = wanted
                .or_else(|| doc.kernel.spec.as_ref().map(|s| s.name.clone()))
                .or_else(|| doc.nb.kernel_name());
            let specs = st.specs(&cwd, false);
            let mut chosen = spec::choose(&specs, wanted.as_deref(), Some(&lang));
            if chosen.is_none() {
                // maybe something was installed since we last looked
                let specs = st.specs(&cwd, true);
                chosen = spec::choose(&specs, wanted.as_deref(), Some(&lang));
            }
            let doc = st.docs.get_mut(&nb_id).unwrap();
            if let Some(old) = doc.kernel.conn.take() {
                old.shutdown();
            }
            doc.kernel.generation = generation;
            doc.kernel.state = KState::Starting;
            doc.kernel.spec = chosen.clone();
            doc.running.clear();
            out.event("kernel", kernel_payload(&nb_id, doc, "starting"));
            match chosen {
                Some(s) => (s, cwd, generation),
                None => {
                    doc.kernel.state = KState::Dead;
                    let queued = std::mem::take(&mut doc.kernel.queue);
                    out.event(
                        "kernel",
                        json!({
                            "nb": nb_id, "state": "missing",
                            "message": format!("No Jupyter kernel found for '{lang}'. Install one for it (for Python: :Uraynus install-kernel), then run the cell again."),
                        }),
                    );
                    for c in queued {
                        out.event("cell", json!({"nb": nb_id, "cell": c, "state": "idle"}));
                    }
                    return;
                }
            }
        };

        let res = KernelConn::launch(spec.clone(), &cwd, nb_id.clone(), generation, events).await;
        let mut st = shared.lock().await;
        let Some(doc) = st.docs.get_mut(&nb_id) else {
            return;
        };
        if doc.kernel.generation != generation {
            return; // superseded by a newer restart / shutdown
        }
        match res {
            Ok(conn) => {
                // record language_info like Jupyter does
                if let Some(li) = conn.kernel_info.get("language_info") {
                    doc.nb.metadata["language_info"] = li.clone();
                }
                let venv = spec.source == "venv";
                doc.nb.metadata["kernelspec"] = json!({
                    "name": if venv { "python3".to_string() } else { spec.name.clone() },
                    "display_name": if venv { "Python 3 (ipykernel)".to_string() } else { spec.display_name.clone() },
                    "language": spec.language,
                });
                let conn = Arc::new(conn);
                doc.kernel.conn = Some(conn.clone());
                doc.kernel.state = KState::Ready;
                out.event("kernel", kernel_payload(&nb_id, doc, "idle"));
                let queue = std::mem::take(&mut doc.kernel.queue);
                for cell in queue {
                    send_execute(doc, &conn, &cell);
                }
            }
            Err(e) => {
                doc.kernel.state = KState::Dead;
                let queued = std::mem::take(&mut doc.kernel.queue);
                out.event(
                    "kernel",
                    json!({
                        "nb": nb_id, "state": "dead", "name": spec.name, "display_name": spec.display_name,
                        "message": format!("Could not start kernel {}: {e:#}", spec.display_name),
                    }),
                );
                for c in queued {
                    out.event("cell", json!({"nb": nb_id, "cell": c, "state": "idle"}));
                }
            }
        }
    });
}

fn send_execute(doc: &mut Doc, conn: &KernelConn, cell_id: &str) {
    let Some(cell) = doc.nb.cell(cell_id) else {
        return;
    };
    let code = cell.source.clone();
    if let Ok(msg_id) = conn.execute(&code) {
        doc.running.insert(msg_id, cell_id.to_string());
    }
}

/// Append an output following the nbformat conventions (stream merging, \r collapse).
fn push_output(outputs: &mut Vec<Value>, mut out: Value) {
    if out["output_type"] == "stream" {
        let text = notebook::join_source(&out["text"]);
        if let Some(last) = outputs.last_mut()
            && last["output_type"] == "stream"
            && last["name"] == out["name"]
        {
            let merged = format!("{}{}", notebook::join_source(&last["text"]), text);
            last["text"] = Value::String(render::collapse_cr(&merged));
            return;
        }
        out["text"] = Value::String(render::collapse_cr(&text));
    }
    outputs.push(out);
}

async fn handle_kernel_event(shared: &Shared, out: &Out, ev: KernelEvent) {
    let mut guard = shared.lock().await;
    let st = &mut *guard;
    let nb_id = ev.nb.clone();
    let Some(doc) = st.docs.get_mut(&nb_id) else {
        return;
    };
    if doc.kernel.generation != ev.generation {
        return;
    }
    let (channel, m) = match ev.kind {
        KernelEventKind::Died(why) => {
            if doc.kernel.conn.is_none() {
                // we stopped it ourselves (engine exit): not a crash to report
                return;
            }
            doc.kernel.state = KState::Dead;
            doc.kernel.conn = None;
            doc.replied.clear();
            doc.idled.clear();
            let running: Vec<String> = doc.running.drain().map(|(_, c)| c).collect();
            out.event(
                "kernel",
                json!({"nb": nb_id, "state": "dead", "message": why}),
            );
            for c in running {
                out.event("cell", json!({"nb": nb_id, "cell": c, "state": "idle"}));
            }
            return;
        }
        KernelEventKind::Msg(ch, m) => (ch, m),
    };
    let parent = m.parent_id().to_string();

    // replies someone is awaiting (inspect, complete, ...)
    if channel == Channel::Shell && m.msg_type() != "execute_reply" {
        if let Some(tx) = st.replies.remove(&parent) {
            let _ = tx.send(m.content.clone());
        }
        return;
    }
    let cell_id = doc.running.get(&parent).cloned();

    match (channel, m.msg_type()) {
        (Channel::IoPub, "status") => {
            let state = m.content["execution_state"].as_str().unwrap_or("");
            // only report busy/idle for real executions (not kernel_info, inspect, ...)
            if cell_id.is_some() && state == "busy" {
                // a kernel that never sent idle for an earlier request: it is over now
                let stale: Vec<(String, &'static str)> = doc
                    .replied
                    .iter()
                    .filter(|(k, _)| **k != parent)
                    .map(|(k, v)| (k.clone(), *v))
                    .collect();
                out.event("kernel", kernel_payload(&nb_id, doc, state));
                for (mid, fin) in stale {
                    finish_execution(st, out, &nb_id, &mid, fin);
                }
            } else if cell_id.is_some() && state == "idle" {
                if let Some(fin) = doc.replied.get(&parent).copied() {
                    finish_execution(st, out, &nb_id, &parent, fin);
                } else {
                    doc.idled.push(parent.clone());
                }
            }
        }
        (Channel::IoPub, "execute_input") => {
            if let Some(cid) = &cell_id {
                let count = m.content["execution_count"].as_i64();
                if let Some(c) = doc.nb.cell_mut(cid) {
                    c.execution_count = count;
                    c.outputs.clear();
                }
                out.event("cell", cell_payload(st, &nb_id, cid, "running"));
            }
        }
        (Channel::IoPub, t @ ("stream" | "display_data" | "execute_result" | "error")) => {
            let Some(cid) = cell_id else { return };
            let mut o = m.content.clone();
            o["output_type"] = json!(t);
            let display_id = m.content["transient"]["display_id"]
                .as_str()
                .map(String::from);
            if let Some(obj) = o.as_object_mut() {
                obj.remove("transient");
                if t == "error" {
                    obj.retain(|k, _| {
                        matches!(k.as_str(), "output_type" | "ename" | "evalue" | "traceback")
                    });
                }
            }
            if (t == "display_data" || t == "execute_result") && o.get("metadata").is_none() {
                o["metadata"] = json!({});
            }
            if let Some(did) = &display_id {
                o["metadata"]["uraynus_display_id"] = json!(did);
            }
            if let Some(c) = doc.nb.cell_mut(&cid) {
                if c.extra.remove("_uraynus_clear_wait").is_some() {
                    c.outputs.clear();
                }
                push_output(&mut c.outputs, o);
            }
            mark_dirty(st, &nb_id, &cid);
        }
        (Channel::IoPub, "update_display_data") => {
            let Some(did) = m.content["transient"]["display_id"].as_str() else {
                return;
            };
            let running: Vec<String> = doc.running.values().cloned().collect();
            let mut touched = Vec::new();
            doc.nb.revision += 1;
            for c in doc.nb.cells.iter_mut() {
                for o in c.outputs.iter_mut() {
                    if o["metadata"]["uraynus_display_id"] == did {
                        o["data"] = m.content["data"].clone();
                        if let Some(md) = m.content.get("metadata").and_then(|v| v.as_object()) {
                            for (k, v) in md {
                                o["metadata"][k] = v.clone();
                            }
                        }
                        if !touched.contains(&c.id) {
                            touched.push(c.id.clone());
                        }
                    }
                }
            }
            for cid in touched {
                let state = if running.contains(&cid) {
                    "running"
                } else {
                    "done"
                };
                out.event("cell", cell_payload(st, &nb_id, &cid, state));
            }
        }
        (Channel::IoPub, "clear_output") => {
            let Some(cid) = cell_id else { return };
            let wait = m.content["wait"].as_bool().unwrap_or(false);
            if let Some(c) = doc.nb.cell_mut(&cid) {
                if wait {
                    c.extra.insert("_uraynus_clear_wait".into(), json!(true));
                } else {
                    c.outputs.clear();
                }
            }
            if !wait {
                mark_dirty(st, &nb_id, &cid);
            }
        }
        (Channel::Shell, "execute_reply") => {
            let Some(cid) = cell_id else {
                return;
            };
            let status = m.content["status"].as_str().unwrap_or("ok").to_string();
            if let Some(c) = doc.nb.cell_mut(&cid) {
                if let Some(n) = m.content["execution_count"].as_i64() {
                    c.execution_count = Some(n);
                }
                // `?obj` / `obj??` help comes back as a "page" payload
                if let Some(payloads) = m.content["payload"].as_array() {
                    for p in payloads {
                        if p["source"] == "page" {
                            push_output(
                                &mut c.outputs,
                                json!({"output_type": "display_data", "data": p["data"].clone(), "metadata": {}}),
                            );
                        }
                    }
                }
            }
            let state: &'static str = match status.as_str() {
                "error" => "error",
                "aborted" => "aborted",
                _ => "done",
            };
            if doc.idled.contains(&parent) {
                finish_execution(st, out, &nb_id, &parent, state);
            } else {
                doc.replied.insert(parent.clone(), state);
                mark_dirty(st, &nb_id, &cid);
            }
        }
        (Channel::Stdin, "input_request") => {
            doc.kernel.last_input_request = Some(m.header.clone());
            out.event(
                "input_request",
                json!({
                    "nb": nb_id, "cell": cell_id,
                    "prompt": m.content["prompt"], "password": m.content["password"].as_bool().unwrap_or(false),
                }),
            );
        }
        _ => {}
    }
}

async fn handle_request(
    shared: &Shared,
    out: &Out,
    events: &mpsc::UnboundedSender<KernelEvent>,
    req: &Request,
) -> Result<Value> {
    let p = &req.params;
    match req.method.as_str() {
        "hello" => Ok(json!({ "version": VERSION })),

        "configure" => {
            let mut st = shared.lock().await;
            if let Some(n) = p["max_lines"].as_u64() {
                st.render.max_lines = n as usize;
            }
            if let Some(d) = p["image_dir"].as_str() {
                st.render.image_dir = PathBuf::from(d);
            }
            if p["blocks"].is_object() {
                let c = p["blocks"]["cols"].as_u64().unwrap_or(80) as u32;
                let r = p["blocks"]["rows"].as_u64().unwrap_or(20) as u32;
                let color = |k: &str| p["blocks"][k].as_str().and_then(render::parse_rgb);
                st.render.blocks = Some(render::Blocks {
                    cols: c,
                    rows: r,
                    page: color("bg").zip(color("fg")),
                });
            } else if p.get("blocks").is_some() {
                st.render.blocks = None;
            }
            if let Some(b) = p["auto_kernel"].as_bool() {
                st.auto_kernel = b;
            }
            Ok(json!(true))
        }

        "open" => {
            let path = PathBuf::from(p_str(p, "path")?);
            let path = if path.is_absolute() {
                path
            } else {
                std::env::current_dir()?.join(path)
            };
            let mut st = shared.lock().await;
            // a notebook keeps the id it was opened with, also after :saveas
            let open_as = st.docs.iter().find(|(_, d)| d.nb.path == path);
            let nb_id = open_as.map(|(id, _)| id.clone()).unwrap_or_else(|| {
                let mut id = path.to_string_lossy().into_owned();
                while st.docs.contains_key(&id) {
                    id.push('+');
                }
                id
            });
            let mut found = None;
            if !st.docs.contains_key(&nb_id) || p["reload"].as_bool().unwrap_or(false) {
                let mut nb = if path.exists() && std::fs::metadata(&path)?.len() > 0 {
                    Notebook::load(&path)?
                } else {
                    let cwd = path.parent().map(Path::to_path_buf).unwrap_or_default();
                    let specs = st.specs(&cwd, false);
                    match spec::choose(
                        &specs,
                        Some(p["kernel"].as_str().unwrap_or("python3")),
                        None,
                    ) {
                        Some(s) if s.source != "venv" => {
                            Notebook::empty(path.clone(), &s.name, &s.display_name, &s.language)
                        }
                        _ => Notebook::empty(
                            path.clone(),
                            "python3",
                            "Python 3 (ipykernel)",
                            "python",
                        ),
                    }
                };
                let recover = p["recover"].as_bool().unwrap_or(false);
                let (kernel, mut recovery, first) = match st.docs.remove(&nb_id) {
                    Some(d) => (d.kernel, d.recovery, false),
                    None => (
                        KernelSlot {
                            state: KState::Dead,
                            generation: 0,
                            conn: None,
                            spec: None,
                            queue: vec![],
                            last_input_request: None,
                        },
                        Recovery::start(recovery::dir().as_deref(), &path),
                        true,
                    ),
                };
                recovery.drop_changes(&nb);
                let restored = match recover {
                    true => recovery.restore(&mut nb),
                    false => Ok(()),
                };
                let comment = notebook::comment_for(&nb.language()).to_string();
                if first && !recover {
                    found = recovery.find(&nb, &comment);
                }
                st.docs.insert(
                    nb_id.clone(),
                    Doc {
                        nb,
                        comment,
                        recovery,
                        kernel,
                        running: HashMap::new(),
                        replied: HashMap::new(),
                        idled: Vec::new(),
                    },
                );
                restored?;
            }
            let doc = st.docs.get(&nb_id).unwrap();
            let (cwd, lang, wanted) = (
                notebook_dir(&doc.nb),
                doc.nb.language(),
                doc.nb.kernel_name(),
            );
            // the kernel that running a cell would start
            let specs = st.specs(&cwd, false);
            let python = spec::choose(&specs, wanted.as_deref(), Some(&lang))
                .as_ref()
                .and_then(spec_python);
            let doc = st.docs.get(&nb_id).unwrap();
            let (lines, markers) = doc.nb.to_buffer(&doc.comment);
            let ids: Vec<String> = doc
                .nb
                .cells
                .iter()
                .filter(|c| !c.outputs.is_empty() || c.execution_count.is_some())
                .map(|c| c.id.clone())
                .collect();
            let cells: Vec<Value> = ids
                .iter()
                .map(|id| cell_payload(&st, &nb_id, id, "idle"))
                .collect();
            Ok(json!({
                "nb": nb_id, "lines": lines, "markers": markers,
                "language": lang, "filetype": notebook::filetype_for(&lang), "comment": doc.comment,
                "cells": cells, "python": python,
                "notice": doc.nb.notice, "recovery": found, "in_use": doc.recovery.other(),
                "kernel": doc.nb.metadata["kernelspec"]["display_name"],
                "kernel_state": match doc.kernel.state { KState::Ready => "idle", KState::Starting => "starting", KState::Dead => "off" },
            }))
        }

        "sync" | "save" => {
            let nb_id = p_str(p, "nb")?;
            let mut st = shared.lock().await;
            let doc = st.docs.get_mut(nb_id).context("notebook is not open")?;
            let markers = match lines_from(p) {
                Some(lines) => {
                    let comment = doc.comment.clone();
                    doc.nb.apply_buffer(&lines, &markers_from(p), &comment)
                }
                None => doc.nb.to_buffer(&doc.comment).1,
            };
            doc.recovery.synced();
            if req.method == "save" {
                let path = p["path"]
                    .as_str()
                    .map(PathBuf::from)
                    .unwrap_or_else(|| doc.nb.path.clone());
                let flag = |k: &str| p[k].as_bool().unwrap_or(false);
                let own = path == doc.nb.path;
                doc.nb.save(&path, flag("force"), flag("rename"))?;
                if own || flag("rename") {
                    doc.recovery.saved(&doc.nb);
                }
                if !own && flag("rename") {
                    doc.recovery = Recovery::start(recovery::dir().as_deref(), &path);
                }
            }
            Ok(json!({ "markers": markers }))
        }

        // what is in the buffer right now, for crash recovery only
        "snapshot" => {
            let mut st = shared.lock().await;
            let doc = st.docs.get_mut(p_str(p, "nb")?);
            let doc = doc.context("notebook is not open")?;
            let lines = lines_from(p).context("missing parameter 'lines'")?;
            doc.recovery.draft(lines, markers_from(p));
            Ok(json!(true))
        }

        // the user doesn't want the changes found on open / the unsaved ones made since
        "discard_recovery" | "drop_changes" => {
            let mut st = shared.lock().await;
            let doc = st.docs.get_mut(p_str(p, "nb")?);
            let doc = doc.context("notebook is not open")?;
            if req.method == "drop_changes" {
                doc.recovery.drop_changes(&doc.nb);
            } else {
                doc.recovery.forget_found();
            }
            Ok(json!(true))
        }

        "execute" => {
            let nb_id = p_str(p, "nb")?.to_string();
            let cells: Vec<String> = p["cells"]
                .as_array()
                .map(|a| {
                    a.iter()
                        .filter_map(|v| v.as_str().map(String::from))
                        .collect()
                })
                .unwrap_or_default();
            let mut need_start = false;
            {
                let mut guard = shared.lock().await;
                let st = &mut *guard;
                let doc = st.docs.get_mut(&nb_id).context("notebook is not open")?;
                let queued: Vec<String> = cells
                    .into_iter()
                    .filter(|cid| {
                        doc.nb.cell(cid).is_some_and(|c| {
                            c.kind == notebook::CellKind::Code && !c.source.trim().is_empty()
                        })
                    })
                    .collect();
                for cid in &queued {
                    match (doc.kernel.state, doc.kernel.conn.clone()) {
                        (KState::Ready, Some(conn)) => send_execute(doc, &conn, cid),
                        (KState::Starting, _) => doc.kernel.queue.push(cid.clone()),
                        _ => {
                            doc.kernel.queue.push(cid.clone());
                            // mark Starting right away so further requests queue instead of spawning another
                            doc.kernel.state = KState::Starting;
                            need_start = true;
                        }
                    }
                }
                for cid in &queued {
                    out.event("cell", cell_payload(st, &nb_id, cid, "queued"));
                }
            }
            if need_start {
                start_kernel(shared.clone(), out.clone(), events.clone(), nb_id, None);
            }
            Ok(json!(true))
        }

        "kernels" => {
            let mut st = shared.lock().await;
            let cwd = p["cwd"]
                .as_str()
                .map(PathBuf::from)
                .unwrap_or_else(|| std::env::current_dir().unwrap_or_default());
            let specs = st.specs(&cwd, true);
            Ok(json!(
                specs
                    .iter()
                    .map(|s| json!({
                        "name": s.name, "display_name": s.display_name, "language": s.language,
                        "source": s.source, "argv0": s.argv.first(),
                    }))
                    .collect::<Vec<_>>()
            ))
        }

        "start" | "restart" | "set_kernel" => {
            let nb_id = p_str(p, "nb")?.to_string();
            {
                let mut st = shared.lock().await;
                let doc = st.docs.get_mut(&nb_id).context("notebook is not open")?;
                if req.method == "start" && doc.kernel.state != KState::Dead {
                    return Ok(json!(true));
                }
                doc.kernel.state = KState::Starting;
                doc.kernel.queue.clear();
                for c in doc.nb.cells.iter_mut() {
                    c.extra.remove("_uraynus_clear_wait");
                }
                doc.replied.clear();
                doc.idled.clear();
                let running: Vec<String> = doc.running.drain().map(|(_, c)| c).collect();
                for c in running {
                    out.event("cell", json!({"nb": nb_id, "cell": c, "state": "idle"}));
                }
            }
            start_kernel(
                shared.clone(),
                out.clone(),
                events.clone(),
                nb_id,
                p["name"].as_str().map(String::from),
            );
            Ok(json!(true))
        }

        "interrupt" => {
            let nb_id = p_str(p, "nb")?;
            let mut st = shared.lock().await;
            let doc = st.docs.get_mut(nb_id).context("notebook is not open")?;
            // drop queued-but-not-started cells, like Jupyter
            for c in std::mem::take(&mut doc.kernel.queue) {
                out.event("cell", json!({"nb": nb_id, "cell": c, "state": "idle"}));
            }
            if let Some(conn) = &doc.kernel.conn {
                conn.interrupt()?;
            }
            Ok(json!(true))
        }

        "shutdown" | "close" => {
            let nb_id = p_str(p, "nb")?;
            let mut st = shared.lock().await;
            st.generation += 1;
            let generation = st.generation;
            if let Some(doc) = st.docs.get_mut(nb_id) {
                doc.kernel.generation = generation; // ignore any late events / pending start
                if let Some(conn) = doc.kernel.conn.take() {
                    conn.shutdown();
                }
                doc.kernel.state = KState::Dead;
                doc.kernel.queue.clear();
                doc.replied.clear();
                doc.idled.clear();
                for (_, c) in doc.running.drain() {
                    out.event("cell", json!({"nb": nb_id, "cell": c, "state": "idle"}));
                }
                out.event("kernel", json!({"nb": nb_id, "state": "off"}));
            }
            if req.method == "close"
                && let Some(mut doc) = st.docs.remove(nb_id)
            {
                if p["keep"].as_bool().unwrap_or(false) {
                    doc.recovery.keep(&doc.nb, &doc.comment);
                } else {
                    doc.recovery.drop_changes(&doc.nb);
                }
            }
            Ok(json!(true))
        }

        "clear" => {
            let nb_id = p_str(p, "nb")?;
            let mut st = shared.lock().await;
            let doc = st.docs.get_mut(nb_id).context("notebook is not open")?;
            let only: Option<Vec<String>> = p["cells"].as_array().map(|a| {
                a.iter()
                    .filter_map(|v| v.as_str().map(String::from))
                    .collect()
            });
            let mut cleared = Vec::new();
            doc.nb.revision += 1;
            for c in doc.nb.cells.iter_mut() {
                if only.as_ref().is_none_or(|o| o.contains(&c.id)) {
                    c.outputs.clear();
                    c.execution_count = None;
                    cleared.push(c.id.clone());
                }
            }
            Ok(json!({ "cells": cleared }))
        }

        "input_reply" => {
            let nb_id = p_str(p, "nb")?;
            let st = shared.lock().await;
            let doc = st.docs.get(nb_id).context("notebook is not open")?;
            let conn = doc.kernel.conn.as_ref().context("kernel is not running")?;
            let parent = doc.kernel.last_input_request.clone().unwrap_or(json!({}));
            conn.input_reply(p["value"].as_str().unwrap_or(""), &parent)?;
            Ok(json!(true))
        }

        "inspect" | "complete" => {
            let nb_id = p_str(p, "nb")?;
            let rx = {
                let mut st = shared.lock().await;
                let doc = st.docs.get(nb_id).context("notebook is not open")?;
                let conn = doc
                    .kernel
                    .conn
                    .clone()
                    .context("kernel is not running — run a cell first")?;
                let code = p["code"].as_str().unwrap_or("");
                let pos = p["cursor_pos"]
                    .as_u64()
                    .unwrap_or(code.chars().count() as u64);
                let msg_id = if req.method == "inspect" {
                    conn.shell(
                        "inspect_request",
                        json!({"code": code, "cursor_pos": pos, "detail_level": 0}),
                    )?
                } else {
                    conn.shell("complete_request", json!({"code": code, "cursor_pos": pos}))?
                };
                let (tx, rx) = oneshot::channel();
                st.replies.insert(msg_id, tx);
                rx
            };
            let content = tokio::time::timeout(std::time::Duration::from_secs(10), rx)
                .await
                .context("kernel did not answer (is it busy?)")??;
            if req.method == "inspect" {
                let text = content["data"]["text/plain"].as_str().unwrap_or("");
                let lines: Vec<String> = render::ansi_lines(text, "")
                    .into_iter()
                    .map(|l| l.into_iter().map(|c| c.0).collect())
                    .collect();
                Ok(json!({ "found": content["found"], "text": lines.join("\n") }))
            } else {
                Ok(content)
            }
        }

        "output_text" => {
            let nb_id = p_str(p, "nb")?;
            let st = shared.lock().await;
            let doc = st.docs.get(nb_id).context("notebook is not open")?;
            let c = doc.nb.cell(p_str(p, "cell")?).context("no such cell")?;
            let opts = render::Opts {
                max_lines: 0,
                ..st.render.clone()
            };
            let r = render::render(&c.outputs, &opts);
            Ok(
                json!({ "text": render::plain_text(&c.outputs), "images": r.images, "files": r.files }),
            )
        }

        "export" => {
            // Export as a plain percent-format script (git-friendly).
            let nb_id = p_str(p, "nb")?;
            let st = shared.lock().await;
            let doc = st.docs.get(nb_id).context("notebook is not open")?;
            let force = p["force"].as_bool().unwrap_or(false);
            doc.nb
                .export(Path::new(p_str(p, "path")?), &doc.comment, force)?;
            Ok(json!(true))
        }

        other => Err(anyhow!("unknown method '{other}'")),
    }
}

fn reply(out: &Out, req: &Request, res: Result<Value>) {
    match res {
        Ok(v) => out.send(json!({ "id": req.id, "result": v })),
        Err(e) => out.send(json!({ "id": req.id, "error": format!("{e:#}") })),
    }
}

#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|a| a == "--version" || a == "-V") {
        println!("uraynus {VERSION}");
        return Ok(());
    }
    if args.iter().any(|a| a == "--gpu") {
        println!("{}", env::gpu().await.unwrap_or_else(|| "none".into()));
        return Ok(());
    }
    if args.iter().any(|a| a == "--kernels") {
        for s in spec::discover(&std::env::current_dir()?) {
            println!(
                "{:<28} {:<10} {:<8} {}",
                s.name, s.language, s.source, s.display_name
            );
        }
        return Ok(());
    }

    let (out_tx, mut out_rx) = mpsc::unbounded_channel::<String>();
    let out = Out(out_tx);
    let writer = tokio::spawn(async move {
        let mut stdout = tokio::io::stdout();
        while let Some(line) = out_rx.recv().await {
            if stdout.write_all(line.as_bytes()).await.is_err()
                || stdout.write_all(b"\n").await.is_err()
            {
                break;
            }
            let _ = stdout.flush().await;
        }
    });

    let image_dir = dirs::cache_dir()
        .unwrap_or_else(std::env::temp_dir)
        .join("lazy-uraynus")
        .join("outputs");
    let shared: Shared = Arc::new(Mutex::new(State {
        docs: HashMap::new(),
        replies: HashMap::new(),
        generation: 0,
        render: render::Opts {
            max_lines: 40,
            image_dir,
            blocks: None,
        },
        specs_cache: HashMap::new(),
        auto_kernel: true,
        dirty: Vec::new(),
    }));

    let (ev_tx, mut ev_rx) = mpsc::unbounded_channel::<KernelEvent>();
    {
        let shared = shared.clone();
        let out = out.clone();
        tokio::spawn(async move {
            while let Some(ev) = ev_rx.recv().await {
                handle_kernel_event(&shared, &out, ev).await;
            }
        });
    }

    // Coalesce streaming output: at most one update per cell every 30 ms.
    {
        let shared = shared.clone();
        let out = out.clone();
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(std::time::Duration::from_millis(30));
            loop {
                tick.tick().await;
                let mut st = shared.lock().await;
                if st.dirty.is_empty() {
                    continue;
                }
                let dirty = std::mem::take(&mut st.dirty);
                for (nb, cell) in dirty {
                    let running = st
                        .docs
                        .get(&nb)
                        .is_some_and(|d| d.running.values().any(|c| *c == cell));
                    if running {
                        out.event("cell", cell_payload(&st, &nb, &cell, "running"));
                    }
                }
            }
        });
    }

    // Keep a copy of unsaved changes.
    {
        let shared = shared.clone();
        tokio::spawn(async move {
            if let Some(dir) = recovery::dir() {
                recovery::clean_up(&dir);
            }
            let mut tick = tokio::time::interval(std::time::Duration::from_secs(1));
            loop {
                tick.tick().await;
                for doc in shared.lock().await.docs.values_mut() {
                    doc.recovery.tick(&doc.nb, &doc.comment);
                }
            }
        });
    }

    let (line_tx, mut line_rx) = mpsc::unbounded_channel::<String>();
    tokio::spawn(async move {
        let mut lines = BufReader::new(tokio::io::stdin()).lines();
        while let Ok(Some(l)) = lines.next_line().await {
            if line_tx.send(l).is_err() {
                break;
            }
        }
    });
    let shutdown = shutdown_signal();
    tokio::pin!(shutdown);
    loop {
        let line = tokio::select! {
            l = line_rx.recv() => match l { Some(l) => l, None => break },
            _ = &mut shutdown => break,
        };
        if line.trim().is_empty() {
            continue;
        }
        let req: Request = match serde_json::from_str(&line) {
            Ok(r) => r,
            Err(e) => {
                out.event(
                    "log",
                    json!({"level": "error", "message": format!("bad request: {e}")}),
                );
                continue;
            }
        };
        // inspect / complete wait on the kernel: don't block the request loop
        if matches!(req.method.as_str(), "inspect" | "complete") {
            let (shared, out, ev_tx) = (shared.clone(), out.clone(), ev_tx.clone());
            tokio::spawn(async move {
                let res = handle_request(&shared, &out, &ev_tx, &req).await;
                reply(&out, &req, res);
            });
            continue;
        }
        let res = handle_request(&shared, &out, &ev_tx, &req).await;
        reply(&out, &req, res);
    }

    // Neovim exited (stdin closed or SIGTERM): stop every kernel, then exit right away
    // (the blocking stdin reader would otherwise keep the runtime alive).
    let conns: Vec<Arc<KernelConn>> = {
        // what is still unsaved here wasn't given up: Neovim crashed or was killed
        let mut docs = std::mem::take(&mut shared.lock().await.docs);
        docs.values_mut()
            .filter_map(|d| {
                d.recovery.keep(&d.nb, &d.comment);
                d.kernel.conn.take()
            })
            .collect()
    };
    env::stop_preparing();
    for c in &conns {
        c.request_shutdown();
    }
    if !conns.is_empty() {
        tokio::time::sleep(std::time::Duration::from_millis(400)).await;
    }
    for c in &conns {
        c.kill_now();
    }
    drop(out);
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    writer.abort();
    std::process::exit(0);
}

async fn shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let (Ok(mut term), Ok(mut hup)) = (
            signal(SignalKind::terminate()),
            signal(SignalKind::hangup()),
        ) else {
            return std::future::pending().await;
        };
        tokio::select! {
            _ = term.recv() => {}
            _ = hup.recv() => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}
