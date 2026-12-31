//! Messages from kernels: outputs, execution state, input requests.

use crate::kernel::{Channel, KernelConn, KernelEvent, KernelEventKind};
use crate::state::{
    Doc, KState, Out, Shared, cell_payload, finish_execution, kernel_payload, mark_dirty,
};
use crate::{notebook, render};
use serde_json::{Value, json};

pub fn send_execute(doc: &mut Doc, conn: &KernelConn, cell_id: &str) {
    let Some(cell) = doc.nb.cell(cell_id) else {
        return;
    };
    let code = cell.source.clone();
    if let Ok(msg_id) = conn.execute(&code) {
        doc.running.insert(msg_id, cell_id.to_string());
    }
}

/// Append an output following the nbformat conventions (stream merging, \r collapse).
pub fn push_output(outputs: &mut Vec<Value>, mut out: Value) {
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

pub async fn handle_kernel_event(shared: &Shared, out: &Out, ev: KernelEvent) {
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
