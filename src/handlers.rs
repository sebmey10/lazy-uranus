//! Requests from Neovim (see docs/PROTOCOL.md).

use crate::kernel::picks;
use crate::kernel::remote::{Server, Target};
use crate::kernel::spec::{self, KernelSpec};
use crate::notebook::{self, Marker, Notebook};
use crate::recovery::{self, Recovery};
use crate::render;
use crate::run;
use crate::start::{Ending, start_kernel, stop_kernel};
use crate::state::{Doc, KState, Shared, State, cell_payload};
use anyhow::{Context, Result, anyhow};
use serde::Deserialize;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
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
            if req.method == "save" {
                run::show_changes(app, st); // or it looks like it came after the save
            }
            let doc = st.doc(p_str(p, "nb")?)?;
            let markers = match p_list(p, "lines") {
                Some(lines) => doc.nb.apply_buffer(&lines, &markers_from(p), &doc.comment),
                None => doc.nb.to_buffer(&doc.comment).1,
            };
            doc.recovery.synced();
            if req.method == "save" {
                save(doc, p)?;
            }
            Ok(json!({ "markers": markers }))
        }

        "changed_on_disk" => {
            let doc = st.doc(p_str(p, "nb")?)?;
            Ok(json!(doc.nb.changed_on_disk()))
        }

        // another program gave the file a new name; the kernel goes on
        "moved" => {
            let path = std::path::absolute(p_str(p, "path")?)?;
            let doc = st.doc(p_str(p, "nb")?)?;
            follow_to(doc, &path);
            doc.nb.path = path;
            Ok(json!(true))
        }

        // the buffer as it is right now, for the recovery copy only
        "snapshot" => {
            let doc = st.doc(p_str(p, "nb")?)?;
            let lines = p_list(p, "lines").context("missing parameter 'lines'")?;
            doc.recovery.draft(lines, markers_from(p));
            Ok(json!(true))
        }

        // the user doesn't want the unsaved changes that were found on open
        "discard_recovery" => {
            st.doc(p_str(p, "nb")?)?.recovery.forget_found();
            Ok(json!(true))
        }

        // nor those made since: the buffer was closed without saving
        "drop_changes" => {
            let doc = st.doc(p_str(p, "nb")?)?;
            doc.recovery.drop_changes(&doc.nb);
            Ok(json!(true))
        }

        "execute" => {
            let cells = p_list(p, "cells").unwrap_or_default();
            run::execute(app, st, p_str(p, "nb")?, &cells)?;
            Ok(json!(true))
        }

        "execute_code" => {
            run::execute_code(app, st, p_str(p, "nb")?, p_str(p, "code")?)?;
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
                    "path": s.prefix.clone().or_else(|| s.python().map(PathBuf::from)),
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

        "shutdown" | "disconnect" | "close" => {
            let nb_id = p_str(p, "nb")?;
            if let Some(doc) = st.docs.get_mut(nb_id) {
                let ending = match req.method.as_str() {
                    "shutdown" => Ending::Stop,
                    _ => Ending::Leave,
                };
                if req.method == "disconnect" {
                    doc.kernel.remote = None;
                    doc.kernel.spec = None;
                }
                stop_kernel(app, doc, nb_id, ending);
                app.out
                    .event("kernel", json!({ "nb": nb_id, "state": "off" }));
            }
            if req.method == "close"
                && let Some(mut doc) = st.docs.remove(nb_id)
            {
                doc.recovery.drop_changes(&doc.nb);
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

        "maths" => {
            let one = |source: String| render::maths(&source);
            let sources = p_list(p, "sources").unwrap_or_default();
            Ok(sources.into_iter().map(one).collect())
        }

        "export" => {
            // a plain percent-format script (git-friendly)
            let doc = st.doc(p_str(p, "nb")?)?;
            let path = Path::new(p_str(p, "path")?);
            doc.nb.export(path, &doc.comment, p["force"] == true)?;
            Ok(json!(true))
        }

        other => Err(anyhow!("unknown method '{other}'")),
    }
}

/// Answers with the outputs that look different now.
fn configure(st: &mut State, p: &Value) -> Value {
    if let Some(auto) = p["auto_kernel"].as_bool() {
        st.auto_kernel = auto;
    }
    let before = st.render.clone();
    st.render.configure(p);
    if st.render == before {
        return json!([]);
    }
    let opts = &st.render;
    let cells = st.docs.iter().flat_map(|(nb_id, doc)| {
        let cells = doc.nb.cells.iter().filter(|c| !c.outputs.is_empty());
        cells.map(move |c| cell_payload(doc, nb_id, &c.id, opts))
    });
    cells.collect()
}

fn open(st: &mut State, p: &Value) -> Result<Value> {
    let path = std::path::absolute(p_str(p, "path")?)?;
    let nb_id = id_for(st, &path);
    let mut found = None;
    if !st.docs.contains_key(&nb_id) || p["reload"] == true {
        let nb = load(&path)?;
        match st.docs.get_mut(&nb_id) {
            Some(doc) => doc.reload(nb),
            None => {
                let doc = Doc::new(nb);
                if p["recover"] != true {
                    found = doc.recovery.find(&doc.nb, &doc.comment);
                }
                st.docs.insert(nb_id.clone(), doc);
            }
        }
    }
    let doc = st.docs.get_mut(&nb_id).context("notebook is not open")?;
    if p["recover"] == true {
        doc.recovery.restore(&mut doc.nb)?;
        doc.comment = notebook::comment_for(&doc.nb.language()).to_string();
    }
    // a buffer the editor already has, after the engine was restarted
    if let Some(lines) = p_list(p, "lines") {
        doc.nb.apply_buffer(&lines, &markers_from(p), &doc.comment);
        doc.recovery.synced();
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
    let is_busy = |id: &str| matches!(doc.cell_state(id), "running" | "queued");
    let selection = doc.nb.selection.iter().filter(|c| is_busy(&c.id));
    let cells: Vec<Value> = doc
        .nb
        .known_cells()
        .filter(|c| {
            !c.outputs.is_empty() || c.execution_count.is_some() || doc.cell_state(&c.id) != "idle"
        })
        .chain(selection)
        .map(|c| cell_payload(doc, &nb_id, &c.id, &st.render))
        .collect();
    let folds = doc.nb.cells.iter();
    let folds: serde_json::Map<_, _> = folds
        .filter_map(|c| Some((c.id.clone(), json!(c.folded()?))))
        .collect();
    Ok(json!({
        "nb": nb_id, "lines": lines, "markers": markers, "folds": folds,
        "language": language, "filetype": notebook::filetype_for(&language), "comment": doc.comment,
        "cells": cells, "python": python,
        "notice": doc.nb.notice, "recovery": found, "in_use": doc.recovery.other(),
        "kernel": doc.nb.metadata["kernelspec"]["display_name"],
        "kernel_state": match doc.kernel.state {
            KState::Ready if doc.current.is_some() => "busy",
            KState::Ready => "idle",
            KState::Starting => "starting",
            KState::Off => "off",
        },
    }))
}

/// A notebook keeps the id it was opened with, also when `:saveas` moved it elsewhere.
fn id_for(st: &State, path: &Path) -> String {
    if let Some((id, _)) = st.docs.iter().find(|(_, d)| d.nb.path == path) {
        return id.clone();
    }
    let mut id = path.to_string_lossy().into_owned();
    while st.docs.contains_key(&id) {
        id.push('+');
    }
    id
}

fn save(doc: &mut Doc, p: &Value) -> Result<()> {
    let old = doc.nb.path.clone();
    let path = p["path"].as_str().map_or(old.clone(), PathBuf::from);
    doc.nb
        .save(&path, p["force"] == true, p["rename"] == true)?;
    if path == old {
        doc.recovery.saved(&doc.nb);
    } else if doc.nb.path != old {
        follow_to(doc, &path);
    }
    Ok(())
}

/// The recovery copy goes by the file's name.
fn follow_to(doc: &mut Doc, path: &Path) {
    doc.recovery.saved(&doc.nb);
    doc.recovery = Recovery::start(recovery::dir().as_deref(), path);
    doc.recovery.saved(&doc.nb);
}

fn load(path: &Path) -> Result<Notebook> {
    if std::fs::metadata(path).is_ok_and(|m| m.len() > 0) {
        return Notebook::load(path);
    }
    Ok(Notebook::empty(path.to_path_buf()))
}

/// Everything a cell printed, for a window of its own.
fn output_text(st: &mut State, p: &Value) -> Result<Value> {
    /// Beyond this the editor gets the ends, and the whole text goes to a file.
    const MAX: usize = 4 << 20;
    let opts = st.render.clone();
    let doc = st.doc(p_str(p, "nb")?)?;
    let c = doc.nb.cell(p_str(p, "cell")?).context("no such cell")?;
    let mut all = render::everything(&doc.widgets.as_text(&c.outputs), &opts);
    if all.size() > MAX {
        std::fs::create_dir_all(&opts.image_dir)?;
        // named like the pictures there, so it is cleaned up like them
        let text = all.text();
        let name = hex::encode(Sha256::digest(text.as_bytes()));
        let file = opts.image_dir.join(format!("{}.txt", &name[..40]));
        std::fs::write(&file, text)?;
        let note = format!("the middle is left out; all of it is in {}", file.display());
        all.drop_middle(MAX / 2, &note);
    }
    Ok(json!({ "lines": all.lines, "images": all.images, "files": all.files }))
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
    Ok(json!({ "found": content["found"], "text": render::plain(text) }))
}
