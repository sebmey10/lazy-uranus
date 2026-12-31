//! Questions about the user's variables, for the variables panel and the table viewer.
//!
//! They are answered by `explore.py`, which runs inside the kernel as the value of an
//! expression in a silent, empty execution: no names, history or output are left behind,
//! and a kernel on another machine is asked in the same way.

use crate::handlers::Request;
use crate::render;
use crate::state::Shared;
use anyhow::{Context, Result, anyhow, bail};
use serde_json::{Value, json};
use std::hash::{DefaultHasher, Hash, Hasher};
use std::sync::Arc;
use std::time::{Duration, Instant};
use tokio::sync::{Notify, oneshot};

const HELPER: &str = include_str!("explore.py");
const STOPPED: &str = "Stopped.";

/// `explore {nb, what, args?, cell?}`: call the helper's function `what`. With `cell`, only
/// if this kernel ran that cell: its number may belong to another one in a new kernel.
/// `stop` gives up on whatever takes long.
pub async fn explore(app: &Shared, req: &Request) -> Result<Value> {
    let p = &req.params;
    let what = p["what"].as_str().context("missing parameter 'what'")?;
    let nb = p["nb"].as_str().context("missing parameter 'nb'")?;
    let (answer, stop) = {
        let mut st = app.lock();
        let doc = st.doc(nb)?;
        if what == "stop" {
            doc.kernel.stop_asking.notify_waiters();
            return Ok(json!(true));
        }
        let conn = doc.kernel.conn.clone();
        let conn = conn.context("The kernel isn't running yet. Run a cell first.")?;
        if conn.info["language_info"]["name"] != "python" {
            bail!("This works with Python kernels only.");
        }
        // Cells come first: a question would wait behind them, and they behind it.
        // "close" only lets go of memory, and can wait.
        if what != "close" && (doc.current.is_some() || !doc.queue.is_empty()) {
            bail!("The kernel is busy.");
        }
        if let Some(cell) = p["cell"].as_str()
            && !doc.runs.values().any(|run| run.cell == cell)
        {
            bail!("This output is from an earlier kernel. Run the cell again.");
        }
        let msg_id = conn.evaluate(&expression(what, &p["args"]))?;
        let (tx, rx) = oneshot::channel();
        doc.kernel.replies.insert(msg_id, tx);
        (rx, doc.kernel.stop_asking.clone())
    };
    let content = wait(app, nb, answer, stop).await?;
    let value = &content["user_expressions"]["answer"];
    match value["status"].as_str() {
        Some("ok") => {}
        Some(_) if value["ename"] == "KeyboardInterrupt" => bail!(STOPPED),
        Some(_) => {
            let message = value["evalue"].as_str().unwrap_or("");
            bail!(render::plain(message));
        }
        None => bail!("This kernel can't tell about its variables."),
    }
    let answer = &value["data"]["application/json"];
    match answer["error"].as_str() {
        Some(e) => Err(anyhow!(e.to_string())),
        None => Ok(answer["result"].clone()),
    }
}

/// Wait for the kernel's answer. No time limit: sorting a hundred million rows takes a
/// while. `stop` ends it.
async fn wait(
    app: &Shared,
    nb: &str,
    mut answer: oneshot::Receiver<Value>,
    stop: Arc<Notify>,
) -> Result<Value> {
    /// An interrupt that comes before the kernel is at it can get lost, answer and all.
    const SETTLE: Duration = Duration::from_millis(200);
    const PATIENCE: Duration = Duration::from_secs(3);
    let gone = "The kernel stopped.";
    let asked = Instant::now();
    tokio::select! {
        content = &mut answer => return content.context(gone),
        () = stop.notified() => {}
    }
    let left = SETTLE.saturating_sub(asked.elapsed());
    if let Ok(content) = tokio::time::timeout(left, &mut answer).await {
        return content.context(gone);
    }
    if let Some(conn) = &app.lock().doc(nb)?.kernel.conn {
        conn.interrupt()?;
    }
    let content = tokio::time::timeout(PATIENCE, answer).await;
    content.context(STOPPED)?.context(gone)
}

/// Python that calls the helper, and creates it the first time. It is a module that isn't in
/// the user's namespace; its name changes with its text, as a kernel outlives an update.
fn expression(what: &str, args: &Value) -> String {
    let mut hash = DefaultHasher::new();
    HELPER.hash(&mut hash);
    let name = format!("_uraynus_{:016x}", hash.finish());
    let source = json!(HELPER); // a JSON string is a Python string too
    let question = json!(json!({ "what": what, "args": args }).to_string());
    format!(
        "(lambda modules, new: modules.get('{name}') or \
         (__import__('builtins').exec({source}, new.__dict__), modules.update({{'{name}': new}})) and new)\
         (__import__('sys').modules, __import__('types').ModuleType('{name}')).answer({question})"
    )
}
