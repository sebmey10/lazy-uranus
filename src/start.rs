//! A notebook's kernel coming and going: start, restart, stop.

use crate::kernel::pyenv;
use crate::kernel::remote::Target;
use crate::kernel::spec::{self, KernelSpec};
use crate::kernel::{Events, KernelConn, env};
use crate::run::{cancel_all, send_next};
use crate::state::{App, Doc, KState, Shared, State, kernel_payload};
use anyhow::Result;
use serde_json::json;
use std::path::Path;
use std::sync::Arc;
use std::time::Duration;

/// How long a kernel gets to exit by itself (`atexit` handlers, a logger's last upload).
const GRACE: Duration = Duration::from_secs(2);

/// ipykernel loads debugpy, which has `breakpoint()` do nothing while no debugger is attached.
/// Python's own stops, and asks what to do with `input()`.
const BREAKPOINT_STOPS: &str =
    "(lambda sys: setattr(sys, 'breakpointhook', sys.__breakpointhook__))(__import__('sys'))";

type Gone = std::pin::Pin<Box<dyn Future<Output = ()> + Send>>;

#[derive(Clone, Copy, PartialEq)]
pub enum Ending {
    Stop,
    /// The user leaves the notebook. A kernel on a server goes on without us.
    Leave,
}

/// Stop the notebook's kernel, or its start. Cells that were running or waiting are
/// aborted. Returns a future that resolves when the kernel's process is gone.
pub fn stop_kernel(app: &App, doc: &mut Doc, nb_id: &str, ending: Ending) -> Option<Gone> {
    let kernel = &mut doc.kernel;
    if let Some(task) = kernel.starting.take() {
        task.abort();
    }
    kernel.state = KState::Off;
    kernel.replies.clear();
    kernel.input = None;
    let conn = kernel.conn.take();
    let busy = doc.current.is_some();
    cancel_all(app, doc, nb_id);
    let conn = conn.filter(|c| ending == Ending::Stop || !c.is_remote())?;
    if busy {
        // a busy kernel can't exit; this also lets `with` and `finally` blocks finish
        let _ = conn.interrupt();
    }
    Some(Box::pin(conn.stop(GRACE)))
}

/// Start a kernel for the notebook in the background, after stopping the one it has. With
/// `restart`, a kernel on a server that isn't ours to stop is told to start afresh.
pub fn start_kernel(app: &Shared, st: &mut State, nb_id: &str, restart: bool) {
    st.generation += 1;
    let generation = st.generation;
    let Some(doc) = st.docs.get_mut(nb_id) else {
        return;
    };
    let old = stop_kernel(app, doc, nb_id, Ending::Stop);
    doc.kernel.state = KState::Starting;
    doc.kernel.generation = generation;
    let start = Start {
        app: app.clone(),
        nb_id: nb_id.to_string(),
        generation,
        restart,
    };
    let task = tokio::spawn(async move {
        if let Some(gone) = old {
            gone.await; // its GPU memory is needed again
        }
        if let Err(e) = start.run().await {
            start.failed(&e);
        }
    });
    doc.kernel.starting = Some(task.abort_handle());
}

struct Start {
    app: Shared,
    nb_id: String,
    generation: u64,
    restart: bool,
}

impl Start {
    /// Do something with the notebook, unless it was closed or this start was superseded.
    fn with<T>(&self, f: impl FnOnce(&mut Doc, bool) -> T) -> Option<T> {
        let mut st = self.app.lock();
        let auto = st.auto_kernel;
        let doc = st.docs.get_mut(&self.nb_id)?;
        (doc.kernel.generation == self.generation && doc.kernel.state == KState::Starting)
            .then(|| f(doc, auto))
    }

    fn event(&self, state: &str, message: &str) {
        let nb = &self.nb_id;
        let params = json!({ "nb": nb, "state": state, "message": message });
        self.app.out.event("kernel", params);
    }

    async fn run(&self) -> Result<()> {
        let remote = self.with(|doc, _| doc.kernel.remote.clone()).flatten();
        let spec = match &remote {
            Some(target) => Some(remote_spec(target)),
            None => self.choose().await?,
        };
        let Some(spec) = spec else {
            return Ok(());
        };
        let ready = self.with(|doc, _| {
            doc.kernel.spec = Some(spec.clone());
            let starting = kernel_payload(&self.nb_id, doc, "starting");
            self.app.out.event("kernel", starting);
            doc.dir()
        });
        let Some(dir) = ready else {
            return Ok(());
        };
        let events = Events {
            tx: self.app.events.clone(),
            nb: self.nb_id.clone(),
            generation: self.generation,
        };
        let conn = match &remote {
            Some(target) => KernelConn::connect(target, self.restart, events).await?,
            None => KernelConn::launch(&spec, &dir, events).await?,
        };
        if remote.is_none() && spec.is_python() {
            let _ = conn.evaluate(BREAKPOINT_STOPS);
        }
        env::gpu().await; // asked for when the engine started: known by now
        self.with(|doc, _| {
            let recorded = remote.as_ref().map(|t| t.display_name.as_str());
            record_kernel(doc, &spec, &conn, recorded);
            doc.kernel.conn = Some(Arc::new(conn));
            doc.kernel.state = KState::Ready;
            doc.kernel.starting = None;
            send_next(&self.app, doc, &self.nb_id);
        });
        Ok(())
    }

    fn failed(&self, e: &anyhow::Error) {
        self.with(|doc, _| {
            let name = doc.kernel.spec.as_ref().map(|s| s.display_name.as_str());
            let name = name.unwrap_or("a kernel");
            self.event("dead", &format!("Could not start {name}: {e:#}"));
            doc.kernel.state = KState::Off;
            doc.kernel.starting = None;
            cancel_all(&self.app, doc, &self.nb_id);
        });
    }

    /// Find the kernel for this notebook, preparing a Python environment if there is none
    /// to use. `None` if this start is over, for want of a kernel or otherwise.
    async fn choose(&self) -> Result<Option<KernelSpec>> {
        // A uv project may need two steps (sync, then ipykernel); never loop forever.
        for _ in 0..4 {
            let wants = self.with(|doc, auto| {
                let picked = doc.kernel.picked.clone();
                (
                    doc.dir(),
                    doc.nb.language(),
                    doc.nb.kernel_name(),
                    picked,
                    auto,
                )
            });
            let Some((dir, language, wanted, picked, auto)) = wants else {
                return Ok(None);
            };
            let found = {
                let dir = dir.clone();
                tokio::task::spawn_blocking(move || spec::discover(&dir)).await?
            };
            let by_hand = spec::by_name(&found, picked.as_deref());
            if by_hand.is_none() && picked.is_some() {
                let gone = "The kernel picked for this notebook is gone: using the default one.";
                self.app.out.log("warn", gone);
                self.with(|doc, _| doc.kernel.picked = None);
            }
            let plan = match &by_hand {
                _ if !auto => None,
                // picking an environment without ipykernel is asking for it
                Some(spec) => spec
                    .prefix
                    .clone()
                    .filter(|_| spec.needs_ipykernel)
                    .map(env::Plan::InstallInto),
                None if language == "python" => env::plan(&dir, &found, wanted.as_deref()),
                None => None,
            };
            if let Some(plan) = plan {
                self.event("preparing", &plan.describe());
                env::prepare(&plan).await?;
                continue;
            }
            let picked = by_hand.is_some();
            let chosen =
                by_hand.or_else(|| spec::choose(&found, wanted.as_deref(), &language, false));
            if let Some(chosen) = chosen {
                if !picked && let Some(note) = passed_over(&dir, &found, &chosen) {
                    self.app.out.log("warn", note);
                }
                return Ok(Some(chosen));
            }
            break;
        }
        self.with(|doc, _| {
            let language = doc.nb.language();
            let message = format!(
                "No Jupyter kernel found for {language}. Install one (for Python: :Uraynus install-kernel), then run the cell again."
            );
            self.event("missing", &message);
            doc.kernel.state = KState::Off;
            doc.kernel.starting = None;
            cancel_all(&self.app, doc, &self.nb_id);
        });
        Ok(None)
    }
}

fn remote_spec(target: &Target) -> KernelSpec {
    KernelSpec {
        name: target.name.clone(),
        display_name: format!("{} on {}", target.display_name, target.server.host()),
        language: target.language.clone(),
        source: "remote",
        ..Default::default()
    }
}

/// Why the notebook doesn't get the environment the user may expect.
fn passed_over(dir: &Path, found: &[KernelSpec], chosen: &KernelSpec) -> Option<String> {
    if !chosen.is_python() || chosen.source == "project" {
        return None;
    }
    let instead = &chosen.display_name;
    if let Some(broken) = pyenv::broken_venv(dir) {
        let broken = broken.display();
        return Some(format!(
            "{broken} has lost its Python, so this notebook runs on {instead}. Create it again to use it."
        ));
    }
    let bare = found
        .iter()
        .take_while(|s| s.name != chosen.name)
        .find(|s| s.needs_ipykernel && s.source != "other")?;
    let (name, prefix) = (&bare.display_name, bare.prefix.as_ref()?.display());
    Some(format!(
        "{name} has no ipykernel, so this notebook runs on {instead}. To use it: conda install -p {prefix} ipykernel"
    ))
}

/// Note the kernel in the notebook the way Jupyter does. An environment, ours too, is only
/// known on this machine, so it goes in as plain "python3".
fn record_kernel(doc: &mut Doc, spec: &KernelSpec, conn: &KernelConn, name: Option<&str>) {
    if let Some(info) = conn.info.get("language_info") {
        doc.nb.metadata["language_info"] = info.clone();
    }
    let (name, display_name) = if spec.is_env() || spec.source == "managed" {
        ("python3", "Python 3 (ipykernel)")
    } else {
        let display_name = name.unwrap_or(&spec.display_name); // without the server
        (spec.name.as_str(), display_name)
    };
    doc.nb.metadata["kernelspec"] = json!({
        "name": name, "display_name": display_name, "language": spec.language,
    });
}
