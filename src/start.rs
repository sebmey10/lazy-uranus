//! Starting a notebook's kernel in the background.

use crate::events::send_execute;
use crate::kernel::{KernelConn, KernelEvent, env, spec};
use crate::state::{KState, Out, Shared, kernel_payload, notebook_dir};
use serde_json::json;
use std::sync::Arc;
use tokio::sync::mpsc;

/// Make sure a Python notebook has an environment with ipykernel before its kernel
/// starts (see `kernel/env.rs`). Progress and failures are reported as events.
pub async fn prepare_env(shared: &Shared, out: &Out, nb_id: &str) {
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
pub fn start_kernel(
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
