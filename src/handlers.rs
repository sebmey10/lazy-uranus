//! Requests from Neovim (see docs/PROTOCOL.md).

use crate::kernel::picks;
use crate::kernel::remote::{Server, Target};
use crate::kernel::spec::{self, KernelSpec};
use crate::notebook::{self, Cell, CellKind, Marker, Notebook};
use crate::outputs::drop_middle;
use crate::render;
use crate::run;
use crate::start::{Ending, start_kernel, stop_kernel};
use crate::state::{Doc, KState, Shared, State, cell_payload};
use anyhow::{Context, Result, anyhow};
use serde::Deserialize;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use std::time::Duration;
use tokio::sync::oneshot;

#[derive(Deserialize)]
pub struct Request {
    pub id: Value,
    pub method: String,
    #[serde(default)]
    pub params: Value,
}

fn p_str<'a>(p: &'a Value, k: &str) -> Result<&'a str> {
    p[k].as_str()
        .ok_or_else(|| anyhow!("missing parameter '{k}'"))
}

/// The strings of a list parameter, or `None` if it isn't there.
fn p_list(p: &Value, k: &str) -> Option<Vec<String>> {
    let strings = |v: &Value| v.as_str().unwrap_or("").to_string();
    p[k].as_array().map(|a| a.iter().map(strings).collect())
}

fn markers_from(p: &Value) -> Vec<Marker> {
    let marker = |m: &Value| {
        Some(Marker {
            line: m["line"].as_u64()? as usize,
            id: m["id"].as_str()?.to_string(),
        })
    };
    let list = p["markers"].as_array().into_iter().flatten();
    list.filter_map(marker).collect()
}

/// Answer a request. These are quick; `inspect` and `complete` wait for the kernel and
/// go through [`ask_kernel`].
pub fn handle_request(app: &Shared, req: &Request) -> Result<Value> {
    let p = &req.params;
    let mut guard = app.lock();
    let st = &mut *guard;
    match req.method.as_str() {
        "hello" => Ok(json!({ "version": crate::VERSION })),
        "configure" => Ok(configure(st, p)),
        "open" => open(st, p),

        "sync" | "save" => {
            let doc = st.doc(p_str(p, "nb")?)?;
            let markers = match p_list(p, "lines") {
                Some(lines) => doc.nb.apply_buffer(&lines, &markers_from(p), &doc.comment),
                None => doc.nb.to_buffer(&doc.comment).1,
            };
            if req.method == "save" {
                let path = p["path"].as_str().map(PathBuf::from);
                doc.nb.save(path.as_ref().unwrap_or(&doc.nb.path))?;
            }
            Ok(json!({ "markers": markers }))
        }

        "execute" => {
            let cells = p_list(p, "cells").unwrap_or_default();
            run::execute(app, st, p_str(p, "nb")?, &cells)?;
            Ok(json!(true))
        }

        "interrupt" => {
            run::interrupt(app, st, p_str(p, "nb")?)?;
            Ok(json!(true))
        }

        "kernels" => {
            drop(guard);
            let dir = PathBuf::from(p_str(p, "cwd")?);
            let describe = |s: &KernelSpec| {
                json!({
                    "name": s.name, "display_name": s.display_name, "language": s.language,
                    "source": s.source, "needs_ipykernel": s.needs_ipykernel,
                })
            };
            let specs = spec::discover(&dir);
            Ok(specs.iter().map(describe).collect())
        }

        "start" | "restart" | "set_kernel" => {
            let nb_id = p_str(p, "nb")?;
            let doc = st.doc(nb_id)?;
            if req.method == "set_kernel" {
                let name = p_str(p, "name")?;
                doc.kernel.picked = Some(name.to_string());
                doc.kernel.remote = None;
                picks::set(&doc.nb.path, name);
            }
            if req.method != "start" || doc.kernel.state == KState::Off {
                start_kernel(app, st, nb_id, req.method == "restart");
            }
            Ok(json!(true))
        }

        "shutdown" | "close" => {
            let nb_id = p_str(p, "nb")?;
            if let Some(doc) = st.docs.get_mut(nb_id) {
                let ending = match req.method.as_str() {
                    "close" => Ending::Leave,
                    _ => Ending::Stop,
                };
                stop_kernel(app, doc, nb_id, ending);
                app.out
                    .event("kernel", json!({ "nb": nb_id, "state": "off" }));
            }
            if req.method == "close" {
                st.docs.remove(nb_id);
            }
            Ok(json!(true))
        }

        "clear" => {
            let doc = st.doc(p_str(p, "nb")?)?;
            let only = p_list(p, "cells");
            let ids: Vec<String> = doc.nb.cells.iter().map(|c| c.id.clone()).collect();
            let wanted = |id: &String| only.as_ref().is_none_or(|o| o.contains(id));
            let cleared: Vec<String> = ids.into_iter().filter(wanted).collect();
            for id in &cleared {
                doc.clear_outputs(id);
                if let Some(c) = doc.nb.cell_mut(id) {
                    c.execution_count = None;
                }
            }
            Ok(json!({ "cells": cleared }))
        }

        "input_reply" => {
            let doc = st.doc(p_str(p, "nb")?)?;
            // an answer that comes after the cell was interrupted has nobody to go to
            if let (Some(question), Some(conn)) = (doc.kernel.input.take(), &doc.kernel.conn) {
                conn.input_reply(p["value"].as_str().unwrap_or(""), &question)?;
            }
            Ok(json!(true))
        }

        "output_text" => output_text(st, p),

        "export" => {
            // a plain percent-format script (git-friendly)
            let doc = st.doc(p_str(p, "nb")?)?;
            let (lines, _) = doc.nb.to_buffer(&doc.comment);
            std::fs::write(p_str(p, "path")?, lines.join("\n") + "\n")?;
            Ok(json!(true))
        }

        other => Err(anyhow!("unknown method '{other}'")),
    }
}

fn configure(st: &mut State, p: &Value) -> Value {
    if let Some(n) = p["max_lines"].as_u64() {
        st.render.max_lines = n as usize;
    }
    if let Some(d) = p["image_dir"].as_str() {
        st.render.image_dir = PathBuf::from(d);
    }
    if let Some(blocks) = p.get("blocks") {
        let color = |k: &str| blocks[k].as_str().and_then(render::parse_rgb);
        st.render.blocks = blocks.is_object().then(|| render::Blocks {
            cols: blocks["cols"].as_u64().unwrap_or(80) as u32,
            rows: blocks["rows"].as_u64().unwrap_or(20) as u32,
            page: color("bg").zip(color("fg")),
        });
    }
    if let Some(auto) = p["auto_kernel"].as_bool() {
        st.auto_kernel = auto;
    }
    json!(true)
}

fn open(st: &mut State, p: &Value) -> Result<Value> {
    let path = std::path::absolute(p_str(p, "path")?)?;
    let nb_id = path.to_string_lossy().into_owned();
    if !st.docs.contains_key(&nb_id) || p["reload"] == true {
        let nb = load(&path)?;
        match st.docs.get_mut(&nb_id) {
            Some(doc) => doc.reload(nb),
            None => {
                st.docs.insert(nb_id.clone(), Doc::new(nb));
            }
        }
    }
    let doc = st.docs.get_mut(&nb_id).context("notebook is not open")?;
    if let Some(lines) = p_list(p, "lines") {
        adopt_buffer(doc, &lines, &markers_from(p));
    }
    let (lines, markers) = doc.nb.to_buffer(&doc.comment);
    let language = doc.nb.language();
    // the interpreter that running a cell would use
    let python = match &doc.kernel.spec {
        Some(spec) if doc.kernel.state != KState::Off => spec.python(),
        _ => {
            let specs = spec::discover(&doc.dir());
            let wanted = doc.nb.kernel_name();
            let by_hand = doc.kernel.picked.as_deref();
            spec::by_name(&specs, by_hand)
                .or_else(|| spec::choose(&specs, wanted.as_deref(), &language, st.auto_kernel))
                .and_then(|s| s.python())
        }
    };
    let cells: Vec<Value> = doc
        .nb
        .cells
        .iter()
        .filter(|c| {
            !c.outputs.is_empty() || c.execution_count.is_some() || doc.cell_state(&c.id) != "idle"
        })
        .map(|c| cell_payload(doc, &nb_id, &c.id, &st.render))
        .collect();
    Ok(json!({
        "nb": nb_id, "lines": lines, "markers": markers,
        "language": language, "filetype": notebook::filetype_for(&language), "comment": doc.comment,
        "cells": cells, "python": python,
        "kernel": doc.nb.metadata["kernelspec"]["display_name"],
        "kernel_state": match doc.kernel.state {
            KState::Ready if doc.current.is_some() => "busy",
            KState::Ready => "idle",
            KState::Starting => "starting",
            KState::Off => "off",
        },
    }))
}

fn load(path: &Path) -> Result<Notebook> {
    if std::fs::metadata(path).is_ok_and(|m| m.len() > 0) {
        return Notebook::load(path);
    }
    let path = path.to_path_buf();
    Ok(Notebook::empty(
        path,
        "python3",
        "Python 3 (ipykernel)",
        "python",
    ))
}

/// Take over a buffer the editor already has, after the engine was restarted. Its cells
/// keep their ids, also those that were never saved.
fn adopt_buffer(doc: &mut Doc, lines: &[String], markers: &[Marker]) {
    for m in markers {
        if doc.nb.cell(&m.id).is_none() {
            let mut cell = Cell::new(CellKind::Code, String::new());
            cell.id = m.id.clone();
            doc.nb.cells.push(cell);
        }
    }
    doc.nb.apply_buffer(lines, markers, &doc.comment);
}

/// Everything a cell printed, for a window of its own.
fn output_text(st: &mut State, p: &Value) -> Result<Value> {
    /// Beyond this the editor gets the ends, and the whole text goes to a file.
    const MAX: usize = 4 << 20;
    let opts = st.render.clone();
    let doc = st.doc(p_str(p, "nb")?)?;
    let c = doc.nb.cell(p_str(p, "cell")?).context("no such cell")?;
    let outputs = doc.widgets.as_text(&c.outputs);
    let r = render::render(&outputs, &opts);
    let mut text = render::plain_text(&outputs);
    if text.len() > MAX {
        std::fs::create_dir_all(&opts.image_dir)?;
        let file = opts.image_dir.join(format!("output-{}.txt", c.id));
        std::fs::write(&file, &text)?;
        let note = format!("the middle is left out; all of it is in {}", file.display());
        drop_middle(&mut text, MAX / 2, MAX / 2, &note);
    }
    Ok(json!({ "text": text, "images": r.images, "files": r.files }))
}

/// Use a kernel on a Jupyter server. Without a name: what there is to choose from.
pub async fn connect(app: &Shared, req: &Request) -> Result<Value> {
    let p = &req.params;
    let nb_id = p_str(p, "nb")?;
    let server = Server::parse(p_str(p, "url")?)?;
    let targets = server.targets().await?;
    let Some(name) = p["name"].as_str() else {
        let describe = |t: &Target| {
            json!({
                "name": t.id(), "display_name": t.display_name, "language": t.language,
                "running": t.note,
            })
        };
        let kernels: Value = targets.iter().map(describe).collect();
        return Ok(json!({ "host": server.host(), "kernels": kernels }));
    };
    let target = targets.into_iter().find(|t| t.id() == name);
    let target = target.with_context(|| format!("no kernel '{name}' on {}", server.host()))?;
    let mut st = app.lock();
    st.doc(nb_id)?.kernel.remote = Some(target);
    start_kernel(app, &mut st, nb_id, false);
    Ok(json!(true))
}

/// `inspect` / `complete`: ask the kernel and wait for its answer.
pub async fn ask_kernel(app: &Shared, req: &Request) -> Result<Value> {
    let p = &req.params;
    let nb_id = p_str(p, "nb")?;
    let answer = {
        let mut st = app.lock();
        let doc = st.doc(nb_id)?;
        let conn = doc.kernel.conn.clone();
        let conn = conn.context("kernel is not running — run a cell first")?;
        let code = p["code"].as_str().unwrap_or("");
        let end = code.chars().count() as u64;
        let cursor = p["cursor_pos"].as_u64().unwrap_or(end);
        let msg_id = match req.method.as_str() {
            "inspect" => conn.inspect(code, cursor)?,
            _ => conn.complete(code, cursor)?,
        };
        let (tx, rx) = oneshot::channel();
        doc.kernel.replies.retain(|_, waiting| !waiting.is_closed());
        doc.kernel.replies.insert(msg_id, tx);
        rx
    };
    let content = tokio::time::timeout(Duration::from_secs(10), answer)
        .await
        .context("the kernel is busy")?
        .context("the kernel stopped")?;
    if req.method == "complete" {
        return Ok(content);
    }
    let text = content["data"]["text/plain"].as_str().unwrap_or("");
    let text = render::plain_text(&[json!({ "output_type": "stream", "text": text })]);
    Ok(json!({ "found": content["found"], "text": text }))
}
