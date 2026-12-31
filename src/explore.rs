//! Questions about the user's variables, for the variables panel and the table viewer.
//!
//! They are answered by `explore.py`, which runs inside the kernel as the value of an
//! expression in a silent, empty execution: no names, history or output are left behind,
//! and a kernel on another machine is asked in the same way.

use crate::handlers::Request;
use crate::render;
use crate::state::{Doc, Shared};
use anyhow::{Context, Result, anyhow, bail};
use serde_json::{Value, json};
use std::hash::{DefaultHasher, Hash, Hasher};
use tokio::sync::oneshot;

const HELPER: &str = include_str!("explore.py");

/// `explore {nb, what, args?, cell?}`: call the helper's function `what`. With `cell`, only
/// if this kernel ran that cell: its number may belong to another one in a new kernel.
pub async fn explore(app: &Shared, req: &Request) -> Result<Value> {
    let p = &req.params;
    let what = p["what"].as_str().context("missing parameter 'what'")?;
    let answer = {
        let mut st = app.lock();
        let doc = st.doc(p["nb"].as_str().context("missing parameter 'nb'")?)?;
        if what == "stop" {
            return Ok(json!(stop(doc)));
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
        rx
    };
    // no time limit: sorting a hundred million rows takes a while, and `stop` ends it
    let content = answer.await.context("The kernel stopped.")?;
    let value = &content["user_expressions"]["answer"];
    match value["status"].as_str() {
        Some("ok") => {}
        Some(_) if value["ename"] == "KeyboardInterrupt" => bail!("Stopped."),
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

/// Give up on a question that takes too long. Never touches a running cell.
fn stop(doc: &Doc) -> bool {
    let asking = doc.kernel.replies.values().any(|reply| !reply.is_closed());
    match &doc.kernel.conn {
        Some(conn) if asking && doc.current.is_none() => conn.interrupt().is_ok(),
        _ => false,
    }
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
