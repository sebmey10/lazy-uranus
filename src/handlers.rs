//! Requests from Neovim (see docs/PROTOCOL.md).

use crate::events::send_execute;
use crate::kernel::KernelEvent;
use crate::kernel::spec;
use crate::notebook::{self, Marker, Notebook};
use crate::render;
use crate::start::start_kernel;
use crate::state::{Doc, KState, KernelSlot, Out, Shared, cell_payload, notebook_dir, spec_python};
use anyhow::{Context, Result, anyhow};
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::HashMap;
use std::path::{Path, PathBuf};
use tokio::sync::{mpsc, oneshot};

#[derive(Deserialize)]
pub struct Request {
    pub id: Value,
    pub method: String,
    #[serde(default)]
    pub params: Value,
}

pub fn p_str<'a>(p: &'a Value, k: &str) -> Result<&'a str> {
    p[k].as_str()
        .ok_or_else(|| anyhow!("missing parameter '{k}'"))
}

pub fn markers_from(p: &Value) -> Vec<Marker> {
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

pub fn lines_from(p: &Value) -> Option<Vec<String>> {
    p["lines"].as_array().map(|a| {
        a.iter()
            .map(|l| l.as_str().unwrap_or("").to_string())
            .collect()
    })
}

pub async fn handle_request(
    shared: &Shared,
    out: &Out,
    events: &mpsc::UnboundedSender<KernelEvent>,
    req: &Request,
) -> Result<Value> {
    let p = &req.params;
    match req.method.as_str() {
        "hello" => Ok(json!({ "version": crate::VERSION })),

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
            let nb_id = path.to_string_lossy().into_owned();
            let mut st = shared.lock().await;
            if !st.docs.contains_key(&nb_id) || p["reload"].as_bool().unwrap_or(false) {
                let nb = if path.exists() && std::fs::metadata(&path)?.len() > 0 {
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
                let comment = notebook::comment_for(&nb.language()).to_string();
                let kernel = match st.docs.remove(&nb_id) {
                    Some(d) => d.kernel,
                    None => KernelSlot {
                        state: KState::Dead,
                        generation: 0,
                        conn: None,
                        spec: None,
                        queue: vec![],
                        last_input_request: None,
                    },
                };
                st.docs.insert(
                    nb_id.clone(),
                    Doc {
                        nb,
                        comment,
                        kernel,
                        running: HashMap::new(),
                        replied: HashMap::new(),
                        idled: Vec::new(),
                    },
                );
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
            if req.method == "save" {
                let path = p["path"]
                    .as_str()
                    .map(PathBuf::from)
                    .unwrap_or_else(|| doc.nb.path.clone());
                doc.nb.save(&path)?;
            }
            Ok(json!({ "markers": markers }))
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
            if req.method == "close" {
                st.docs.remove(nb_id);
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
            let (lines, _) = doc.nb.to_buffer(&doc.comment);
            std::fs::write(p_str(p, "path")?, lines.join("\n") + "\n")?;
            Ok(json!(true))
        }

        other => Err(anyhow!("unknown method '{other}'")),
    }
}

pub fn reply(out: &Out, req: &Request, res: Result<Value>) {
    match res {
        Ok(v) => out.send(json!({ "id": req.id, "result": v })),
        Err(e) => out.send(json!({ "id": req.id, "error": format!("{e:#}") })),
    }
}
