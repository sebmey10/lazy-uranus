//! Running cells: one at a time, in order, until done, failed, interrupted or cancelled.

use crate::kernel::KernelConn;
use crate::notebook::{Cell, CellKind, SELECTION};
use crate::start::{Ending, start_kernel, stop_kernel};
use crate::state::{
    App, Doc, Interrupt, KState, Run, Shared, State, Waiting, cell_payload, kernel_payload,
};
use serde_json::{Value, json};
use std::time::{Duration, Instant};

fn cell_event(app: &App, nb_id: &str, cell: &str, state: &str) {
    let params = json!({ "nb": nb_id, "cell": cell, "state": state });
    app.out.event("cell", params);
}

/// Queue cells, and get the kernel going if it isn't.
pub fn execute(app: &Shared, st: &mut State, nb_id: &str, cells: &[String]) -> anyhow::Result<()> {
    let doc = st.doc(nb_id)?;
    for id in cells {
        let runnable = |c: &&Cell| c.kind == CellKind::Code && !c.source.trim().is_empty();
        let Some(cell) = doc.nb.cell(id).filter(runnable) else {
            continue;
        };
        let code = cell.source.clone();
        // running a waiting cell again only means its newer code
        if let Some(waiting) = doc.queue.iter_mut().find(|w| w.cell == *id) {
            waiting.code = code;
            continue;
        }
        doc.queue.push_back(Waiting {
            cell: id.clone(),
            code,
        });
        if doc.running_cell() != Some(id) {
            cell_event(app, nb_id, id, "queued");
        }
    }
    run_queue(app, st, nb_id)
}

/// Run code that isn't a cell: a selection, a line. Its events and output are those of a
/// cell called "selection".
pub fn execute_code(app: &Shared, st: &mut State, nb_id: &str, code: &str) -> anyhow::Result<()> {
    let doc = st.doc(nb_id)?;
    if doc.running_cell() == Some(SELECTION) || doc.queue.iter().any(|w| w.cell == SELECTION) {
        anyhow::bail!("the last selection is still running");
    }
    let mut cell = Cell::new(CellKind::Code, code.to_string());
    cell.id = SELECTION.to_string();
    doc.nb.selection = Some(cell);
    doc.queue.push_back(Waiting {
        cell: SELECTION.to_string(),
        code: code.to_string(),
    });
    cell_event(app, nb_id, SELECTION, "queued");
    run_queue(app, st, nb_id)
}

fn run_queue(app: &Shared, st: &mut State, nb_id: &str) -> anyhow::Result<()> {
    let doc = st.doc(nb_id)?;
    match doc.kernel.state {
        KState::Ready => send_next(app, doc, nb_id),
        KState::Starting => {}
        KState::Off if !doc.queue.is_empty() => start_kernel_keeping_queue(app, st, nb_id),
        KState::Off => {}
    }
    Ok(())
}

fn start_kernel_keeping_queue(app: &Shared, st: &mut State, nb_id: &str) {
    let queue = st.docs.get_mut(nb_id).map(|d| std::mem::take(&mut d.queue));
    start_kernel(app, st, nb_id, false);
    if let (Some(doc), Some(queue)) = (st.docs.get_mut(nb_id), queue) {
        doc.queue = queue;
    }
}

/// Give the kernel its next cell, if it is free.
pub fn send_next(app: &App, doc: &mut Doc, nb_id: &str) {
    if doc.current.is_some() {
        return;
    }
    let Some(conn) = doc.kernel.conn.clone() else {
        return;
    };
    while let Some(next) = doc.queue.pop_front() {
        let is_cell = next.cell != SELECTION;
        if is_cell && !doc.nb.cells.iter().any(|c| c.id == next.cell) {
            // deleted while it waited; undo can bring it back
            cell_event(app, nb_id, &next.cell, "idle");
            continue;
        }
        let Ok(msg_id) = conn.execute(&next.code, is_cell) else {
            // the kernel just died; the event that says so cleans up
            doc.queue.push_front(next);
            return;
        };
        doc.runs.retain(|_, run| run.cell != next.cell);
        doc.runs.insert(msg_id.clone(), Run::new(next.cell));
        doc.current = Some(msg_id);
        app.wake.notify_one();
        return;
    }
    app.out.event("kernel", kernel_payload(nb_id, doc, "idle"));
}

/// Take every waiting cell out of the queue.
pub fn cancel_queue(app: &App, doc: &mut Doc, nb_id: &str) {
    for waiting in std::mem::take(&mut doc.queue) {
        // a cell can wait to run again while it runs
        if doc.running_cell() != Some(&waiting.cell) {
            cell_event(app, nb_id, &waiting.cell, "aborted");
        }
    }
}

/// The kernel is going away: nothing runs, nothing waits.
pub fn cancel_all(app: &App, doc: &mut Doc, nb_id: &str) {
    cancel_queue(app, doc, nb_id);
    let running = doc.running_cell().map(String::from);
    doc.current = None;
    doc.runs.clear();
    if let Some(cell) = running {
        cell_event(app, nb_id, &cell, "aborted");
    }
}

/// The current execution is over.
pub fn finish(app: &App, st: &mut State, nb_id: &str, state: &'static str) {
    let Some(doc) = st.docs.get_mut(nb_id) else {
        return;
    };
    let Some(run) = doc.current.take().and_then(|id| doc.runs.get_mut(&id)) else {
        return;
    };
    run.state = state;
    let cell = run.cell.clone();
    doc.kernel.input = None;
    doc.dirty.remove(&cell);
    let mut payload = cell_payload(doc, nb_id, &cell, &st.render);
    payload["state"] = json!(state); // even if it already waits to run again
    app.out.event("cell", payload);
    if state == "error" && !may_fail(doc, &cell) {
        cancel_queue(app, doc, nb_id);
    } else if doc.queue.iter().any(|w| w.cell == cell) {
        cell_event(app, nb_id, &cell, "queued");
    }
    send_next(app, doc, nb_id);
}

/// Does the rest go on when this fails? Jupyter has a tag for a cell that shows an error on
/// purpose, and a selection is only a look at something.
fn may_fail(doc: &Doc, cell: &str) -> bool {
    if cell == SELECTION {
        return true;
    }
    let tags = doc
        .nb
        .cell(cell)
        .and_then(|c| c.extra.get("metadata")?.get("tags")?.as_array());
    tags.is_some_and(|tags| tags.iter().any(|t| t == "raises-exception"))
}

/// Stop: whatever the notebook is doing, it ends up idle.
pub fn interrupt(app: &App, st: &mut State, nb_id: &str) -> anyhow::Result<()> {
    let doc = st.doc(nb_id)?;
    if doc.kernel.state == KState::Starting {
        // nothing of value is lost: give up on the start (or the installation)
        stop_kernel(app, doc, nb_id, Ending::Stop);
        app.out.event("kernel", kernel_payload(nb_id, doc, "off"));
        return Ok(());
    }
    cancel_queue(app, doc, nb_id);
    let Some(run) = doc.current.as_ref().and_then(|id| doc.runs.get_mut(id)) else {
        return Ok(());
    };
    run.interrupt = Interrupt::Wanted;
    if let Some(conn) = &doc.kernel.conn {
        deliver_interrupt(conn, run);
    }
    Ok(())
}

/// A kernel ignores an interrupt that comes before it runs the cell, so wait for that.
fn deliver_interrupt(conn: &KernelConn, run: &mut Run) {
    const SETTLE: Duration = Duration::from_millis(100);
    if run.interrupt == Interrupt::Wanted && run.started.is_some_and(|t| t.elapsed() > SETTLE) {
        let _ = conn.interrupt();
        run.interrupt = Interrupt::Sent(Instant::now());
    }
}

/// Called every now and then while something runs: what depends on time.
pub fn check_runs(app: &App, st: &mut State) {
    let mut over = Vec::new();
    for (nb_id, doc) in &mut st.docs {
        let Some(run) = doc.current.as_ref().and_then(|id| doc.runs.get_mut(id)) else {
            continue;
        };
        if let Some(conn) = &doc.kernel.conn {
            deliver_interrupt(conn, run);
        }
        if let Interrupt::Sent(at) = run.interrupt
            && at.elapsed() > Duration::from_secs(5)
        {
            run.interrupt = Interrupt::Ignored;
            app.out.log(
                "warn",
                "The cell takes no notice of the interrupt. Interrupt again, or restart the kernel to end it for sure.",
            );
        }
        if let Some(state) = lost_half(run) {
            over.push((nb_id.clone(), state));
        }
    }
    for (nb_id, state) in over {
        finish(app, st, &nb_id, state);
    }
}

/// The final state of an execution whose other half never comes: a kernel that sends no
/// `idle`, or no reply (ipykernel, when interrupted at a bad moment).
fn lost_half(run: &Run) -> Option<&'static str> {
    const PATIENCE: Duration = Duration::from_secs(3);
    let quiet = run.last_message.elapsed() > PATIENCE;
    match (run.reply, run.idle) {
        (Some((state, at)), None) if quiet && at.elapsed() > PATIENCE => Some(state),
        (None, Some(at)) if at.elapsed() > PATIENCE => match run.interrupt {
            Interrupt::None => Some("done"),
            _ => Some("error"),
        },
        _ => None,
    }
}

/// Send the editor what changed.
pub fn show_changes(app: &App, st: &mut State) {
    let State { docs, render, .. } = st;
    for (nb_id, doc) in docs {
        for cell in std::mem::take(&mut doc.dirty) {
            let payload = cell_payload(doc, nb_id, &cell, render);
            if payload != Value::Null {
                app.out.event("cell", payload);
            }
        }
    }
}

/// Coalesces streaming output, and keeps an eye on what runs.
pub async fn ticker(app: Shared) {
    const FRAME: Duration = Duration::from_millis(30);
    loop {
        let has_work = |d: &Doc| d.current.is_some() || !d.dirty.is_empty();
        let busy = app.lock().docs.values().any(has_work);
        if busy {
            let _ = tokio::time::timeout(Duration::from_millis(200), app.wake.notified()).await;
        } else {
            app.wake.notified().await;
        }
        tokio::time::sleep(FRAME).await;
        let start = Instant::now();
        if !app.out.is_behind() {
            show_changes(&app, &mut app.lock());
        }
        check_runs(&app, &mut app.lock());
        // drawing never takes more than a fifth of the time
        tokio::time::sleep(start.elapsed() * 4).await;
    }
}
