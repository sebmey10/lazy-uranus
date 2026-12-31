//! Messages from kernels: outputs, execution state, questions to the user.

use crate::kernel::{Channel, KernelConn, KernelEvent, KernelEventKind, Message};
use crate::outputs;
use crate::run::{cancel_all, finish};
use crate::state::{App, Doc, KState, State, cell_payload, kernel_payload};
use serde_json::{Value, json};
use std::sync::Arc;
use std::time::{Duration, Instant};

pub fn handle_kernel_event(app: &App, st: &mut State, ev: KernelEvent) {
    let nb_id = ev.nb.as_str();
    let Some(doc) = st.docs.get_mut(nb_id) else {
        return;
    };
    if doc.kernel.generation != ev.generation || doc.kernel.conn.is_none() {
        return; // from a kernel we have already let go
    }
    match ev.kind {
        KernelEventKind::Died(why) => died(app, st, nb_id, &why),
        KernelEventKind::Notice(text) => app.out.log("warn", text),
        KernelEventKind::Msg(Channel::IoPub, m) => iopub(app, st, nb_id, &m),
        KernelEventKind::Msg(Channel::Shell, m) => {
            if let Some(waiting) = doc.kernel.replies.remove(m.parent_id()) {
                let _ = waiting.send(m.content);
            } else if m.msg_type() == "execute_reply" {
                execute_reply(app, st, nb_id, &m);
            }
        }
        KernelEventKind::Msg(Channel::Stdin, m) => {
            if m.msg_type() == "input_request" {
                let cell = doc.runs.get(m.parent_id()).map(|r| r.cell.as_str());
                let password = m.content["password"] == true;
                let question = json!({
                    "nb": nb_id, "cell": cell, "prompt": m.content["prompt"], "password": password,
                });
                app.out.event("input_request", question);
                doc.kernel.input = Some(m.header);
            }
        }
        KernelEventKind::Msg(Channel::Control, _) => {}
    }
}

/// The kernel is gone by itself: say so in the cell that was running, too.
fn died(app: &App, st: &mut State, nb_id: &str, why: &str) {
    let State { docs, render, .. } = st;
    let Some(doc) = docs.get_mut(nb_id) else {
        return;
    };
    if let Some(conn) = doc.kernel.conn.take() {
        drop(conn.stop(Duration::ZERO)); // a server would keep a dead one
    }
    doc.kernel.state = KState::Off;
    doc.kernel.replies.clear();
    doc.kernel.input = None;
    let message = format!("The kernel {why}");
    let running = doc.running_cell().map(String::from);
    if let Some(cell) = running {
        let error = json!({
            "output_type": "error", "ename": "DeadKernelError", "evalue": message, "traceback": [],
        });
        add_output(doc, &cell, error);
        let mut payload = cell_payload(doc, nb_id, &cell, render);
        payload["state"] = json!("error");
        app.out.event("cell", payload);
        doc.dirty.remove(&cell); // or it would be shown once more, as a cell nobody ran
        doc.current = None;
    }
    cancel_all(app, doc, nb_id);
    let params = json!({ "nb": nb_id, "state": "dead", "message": message });
    app.out.event("kernel", params);
}

fn add_output(doc: &mut Doc, cell: &str, output: Value) {
    if let Some(c) = doc.nb.cell_mut(cell) {
        outputs::push(&mut c.outputs, output);
        doc.dirty.insert(cell.to_string());
    }
}

/// `clear_output(wait=True)` clears when the next output comes.
fn clear_if_asked(doc: &mut Doc, msg_id: &str) {
    if let Some(run) = doc.runs.get_mut(msg_id)
        && std::mem::take(&mut run.clear_next)
    {
        let cell = run.cell.clone();
        doc.clear_outputs(&cell);
    }
}

/// The execution a message belongs to. A thread that a cell left running prints under
/// whatever the kernel was asked last, also when that was a completion or a question about
/// variables: its output goes to the cell that ran last.
fn run_of(doc: &Doc, m: &Message) -> String {
    let id = m.parent_id();
    let is_output = matches!(
        m.msg_type(),
        "stream" | "display_data" | "execute_result" | "error"
    );
    let ours = |conn: &Arc<KernelConn>| conn.asked(&m.parent_header);
    if is_output && !doc.runs.contains_key(id) && doc.kernel.conn.as_ref().is_some_and(ours) {
        let last = doc.runs.iter().max_by_key(|(_, run)| run.started);
        return last.map(|(id, _)| id.clone()).unwrap_or_default();
    }
    id.to_string()
}

fn iopub(app: &App, st: &mut State, nb_id: &str, m: &Message) {
    let Some(doc) = st.docs.get_mut(nb_id) else {
        return;
    };
    let msg_id = &run_of(doc, m);
    match m.msg_type() {
        "update_display_data" => {
            update_display(doc, m);
            app.wake.notify_one();
            return;
        }
        t @ ("comm_open" | "comm_msg" | "comm_close") => {
            doc.dirty.extend(doc.widgets.on_comm(t, &m.content));
            app.wake.notify_one();
            return;
        }
        _ => {}
    }
    // Everything else belongs to an execution. (Others: completion, a second client.)
    let Some(run) = doc.runs.get_mut(msg_id) else {
        return;
    };
    run.last_message = Instant::now();
    let cell = run.cell.clone();
    match m.msg_type() {
        "status" if doc.current.as_deref() == Some(msg_id) => {
            if m.content["execution_state"] == "busy" {
                app.out.event("kernel", kernel_payload(nb_id, doc, "busy"));
            } else if m.content["execution_state"] == "idle" {
                run.idle = Some(Instant::now());
                if let Some((state, _)) = run.reply {
                    finish(app, st, nb_id, state);
                }
            }
        }
        "execute_input" => {
            run.started = Some(Instant::now());
            doc.clear_outputs(&cell);
            if let Some(c) = doc.nb.cell_mut(&cell) {
                c.execution_count = m.content["execution_count"].as_i64();
            }
            app.out
                .event("cell", cell_payload(doc, nb_id, &cell, &st.render));
            app.wake.notify_one();
        }
        t @ ("stream" | "display_data" | "execute_result" | "error") => {
            let output = outputs::from_message(t, &m.content);
            app.wake.notify_one();
            if let Some(cells) = doc.widgets.capture(msg_id, &output) {
                doc.dirty.extend(cells);
                return;
            }
            clear_if_asked(doc, msg_id);
            doc.widgets.displayed(&output, &cell);
            add_output(doc, &cell, output);
            if let Some(id) = m.content["transient"]["display_id"].as_str()
                && let Some(c) = doc.nb.cell(&cell)
            {
                let place = (cell, c.outputs.len() - 1);
                doc.displays.entry(id.to_string()).or_default().push(place);
            }
        }
        "clear_output" => {
            if let Some(cells) = doc.widgets.clear_captured(msg_id) {
                doc.dirty.extend(cells);
                app.wake.notify_one();
            } else if m.content["wait"] == true {
                run.clear_next = true;
            } else {
                doc.clear_outputs(&cell);
                doc.dirty.insert(cell);
                app.wake.notify_one();
            }
        }
        _ => {}
    }
}

/// `display(…, display_id=…).update(…)`: the display changes wherever it is shown, also
/// in cells that finished long ago.
fn update_display(doc: &mut Doc, m: &Message) {
    let id = m.content["transient"]["display_id"].as_str().unwrap_or("");
    let Doc {
        displays,
        nb,
        dirty,
        ..
    } = doc;
    for (cell, index) in displays.get(id).into_iter().flatten() {
        let output = nb
            .cell_mut(cell)
            .and_then(|c| c.outputs.get_mut(*index))
            .filter(|o| o["data"].is_object());
        if let Some(output) = output {
            output["data"] = m.content["data"].clone();
            output["metadata"] = m.content["metadata"].clone();
            dirty.insert(cell.clone());
        }
    }
}

fn execute_reply(app: &App, st: &mut State, nb_id: &str, m: &Message) {
    let Some(doc) = st.docs.get_mut(nb_id) else {
        return;
    };
    if doc.current.as_deref() != Some(m.parent_id()) {
        return;
    }
    let Some(run) = doc.runs.get_mut(m.parent_id()) else {
        return;
    };
    let state = match m.content["status"].as_str() {
        Some("error") => "error",
        // bash_kernel says "abort" for a cell that was interrupted: that one did run
        Some("aborted" | "abort") if run.started.is_none() => "aborted",
        Some("aborted" | "abort") => "error",
        _ => "done",
    };
    run.reply = Some((state, Instant::now()));
    let idle = run.idle.is_some();
    let cell = run.cell.clone();
    if let Some(count) = m.content["execution_count"].as_i64()
        && let Some(c) = doc.nb.cell_mut(&cell)
    {
        c.execution_count = Some(count);
    }
    // `?obj` / `obj??` help comes back as a "page" payload
    for page in m.content["payload"].as_array().into_iter().flatten() {
        if page["source"] == "page" {
            let help = json!({
                "output_type": "display_data", "data": page["data"], "metadata": {},
            });
            add_output(doc, &cell, help);
        }
    }
    if idle {
        finish(app, st, nb_id, state);
    }
}
