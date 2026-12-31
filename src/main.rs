//! `uraynus` — the engine behind lazy-uraynus.
//!
//! Neovim starts this process once and talks to it with newline-delimited JSON on
//! stdin/stdout:
//!   request : {"id": 1, "method": "open", "params": {...}}
//!   response: {"id": 1, "result": ...}  |  {"id": 1, "error": "message"}
//!   event   : {"event": "cell", "params": {...}}

mod events;
mod explore;
mod handlers;
mod kernel;
mod notebook;
mod outputs;
mod pictures;
mod recovery;
mod render;
mod run;
mod start;
mod state;
mod widgets;

use anyhow::{Result, anyhow};
use handlers::{Request, ask_kernel, connect, handle_request};
use kernel::{KernelEvent, env, spec};
use serde_json::{Value, json};
use state::{App, Out, Shared, State};
use std::collections::HashMap;
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::PathBuf;
use std::time::Duration;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::mpsc;

const VERSION: &str = env!("CARGO_PKG_VERSION");

#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() -> Result<()> {
    match std::env::args().nth(1).as_deref() {
        Some("--version" | "-V") => println!("uraynus {VERSION}"),
        Some("--gpu") => println!("{}", env::gpu().await.unwrap_or_else(|| "none".into())),
        Some("--kernels") => {
            for s in spec::discover(&std::env::current_dir()?) {
                println!(
                    "{:<28} {:<10} {:<8} {}",
                    s.name, s.language, s.source, s.display_name
                );
            }
        }
        #[cfg(windows)]
        Some("--ctrl-c") => {
            let pid = std::env::args().nth(2).and_then(|pid| pid.parse().ok());
            let pressed = pid.is_some_and(kernel::press_ctrl_c);
            std::process::exit(i32::from(!pressed));
        }
        Some("--folders") => {
            println!(
                "Python environment made by the plugin\t{}",
                env::managed_dir().display()
            );
            println!("pictures and HTML output\t{}", output_dir().display());
            if let Some(dir) = recovery::dir() {
                println!("copies of unsaved changes\t{}", dir.display());
            }
        }
        _ => serve().await,
    }
    Ok(())
}

/// Pictures, HTML and long texts from cells, for viewers outside Neovim.
fn output_dir() -> PathBuf {
    dirs::cache_dir()
        .unwrap_or_else(std::env::temp_dir)
        .join("lazy-uraynus")
        .join("outputs")
}

async fn serve() {
    #[cfg(windows)]
    kernel::accept_ctrl_c();
    let (out, out_rx) = Out::new();
    let writer = tokio::spawn(write_lines(out.clone(), out_rx));
    let image_dir = output_dir();
    // what cells print is nobody else's business; a failure shows when something is written
    let _ = recovery::make_private_dir(&image_dir);
    let render = render::Opts {
        max_lines: 40,
        image_dir,
        ..render::Opts::default()
    };
    let cache = render.clone();
    std::thread::spawn(move || cache.clean_cache());
    let state = State {
        docs: HashMap::new(),
        generation: 0,
        render,
        auto_kernel: true,
    };
    let (events_tx, events) = mpsc::unbounded_channel();
    let app = App::new(state, out, events_tx);
    tokio::spawn(env::gpu()); // takes a moment: have it ready for the first kernel
    tokio::spawn(run::ticker(app.clone()));
    tokio::spawn(kernel_events(app.clone(), events));
    tokio::spawn(keep_copies(app.clone()));

    tokio::select! {
        _ = requests(&app) => {} // Neovim closed our stdin
        _ = shutdown_signal() => {}
    }
    stop_everything(&app).await;
    let _ = tokio::time::timeout(Duration::from_millis(50), writer).await;
    // Not a return: the blocking stdin reader would keep the runtime alive.
    std::process::exit(0);
}

/// Copies of notebooks with unsaved changes, for after a crash.
async fn keep_copies(app: Shared) {
    if let Some(dir) = recovery::dir() {
        recovery::clean_up(&dir);
    }
    loop {
        tokio::time::sleep(Duration::from_secs(1)).await;
        let due = |doc: &mut state::Doc| doc.recovery.due(&doc.nb, &doc.comment);
        let copies: Vec<_> = app.lock().docs.values_mut().filter_map(due).collect();
        for copy in copies {
            let _ = tokio::task::spawn_blocking(|| copy.write()).await;
        }
    }
}

async fn write_lines(out: Out, mut lines: mpsc::UnboundedReceiver<String>) {
    let mut stdout = tokio::io::stdout();
    while let Some(mut line) = lines.recv().await {
        line.push('\n');
        let written = stdout.write_all(line.as_bytes()).await;
        if written.is_err() || stdout.flush().await.is_err() {
            break;
        }
        out.sent_one();
    }
}

async fn kernel_events(app: Shared, mut events: mpsc::UnboundedReceiver<KernelEvent>) {
    while let Some(event) = events.recv().await {
        let handle = || events::handle_kernel_event(&app, &mut app.lock(), event);
        // a bug in here must not cost the user a trained model
        let _ = catch_unwind(AssertUnwindSafe(handle));
    }
}

async fn requests(app: &Shared) {
    let mut stdin = BufReader::new(tokio::io::stdin());
    let mut bytes = Vec::new();
    while let Ok(1..) = stdin.read_until(b'\n', &mut bytes).await {
        // a buffer can hold bytes that are not UTF-8
        let line = String::from_utf8_lossy(&bytes).into_owned();
        bytes.clear();
        let req: Request = match serde_json::from_str(&line) {
            Ok(req) => req,
            Err(_) if line.trim().is_empty() => continue,
            Err(e) => {
                app.out.log("error", format!("bad request: {e}"));
                continue;
            }
        };
        if matches!(
            req.method.as_str(),
            "inspect" | "complete" | "connect" | "explore"
        ) {
            // waits for somebody else: the next requests go on
            let app = app.clone();
            tokio::spawn(async move {
                let answer = match req.method.as_str() {
                    "connect" => connect(&app, &req).await,
                    "explore" => explore::explore(&app, &req).await,
                    _ => ask_kernel(&app, &req).await,
                };
                reply(&app.out, req.id, answer);
            });
            continue;
        }
        if matches!(req.method.as_str(), "picture" | "for_terminal") {
            // takes a moment, or waits for a web server
            let app = app.clone();
            tokio::task::spawn_blocking(move || {
                let work = || pictures::answer(&app, &req.method, &req.params);
                let answer = catch_unwind(AssertUnwindSafe(work))
                    .unwrap_or_else(|_| Err(anyhow!("can't read this picture")));
                reply(&app.out, req.id, answer);
            });
            continue;
        }
        let answer = catch_unwind(AssertUnwindSafe(|| handle_request(app, &req)))
            .unwrap_or_else(|_| Err(anyhow!("'{}' failed (a bug in the engine)", req.method)));
        reply(&app.out, req.id, answer);
    }
}

fn reply(out: &Out, id: Value, answer: Result<Value>) {
    match answer {
        Ok(result) => out.send(json!({ "id": id, "result": result })),
        Err(e) => out.send(json!({ "id": id, "error": format!("{e:#}") })),
    }
}

/// Neovim is gone: stop every kernel. Whatever doesn't stop in time dies with us.
async fn stop_everything(app: &Shared) {
    let kernels: Vec<_> = {
        let mut st = app.lock();
        // What is unsaved now wasn't given up: Neovim crashed or was killed.
        let copy = |doc: &mut state::Doc| doc.recovery.keep(&doc.nb, &doc.comment);
        st.docs.values_mut().for_each(copy);
        let docs = std::mem::take(&mut st.docs);
        docs.into_iter()
            .filter_map(|(nb_id, mut doc)| {
                start::stop_kernel(app, &mut doc, &nb_id, start::Ending::Leave)
            })
            .collect()
    };
    let all_gone = async {
        for gone in kernels {
            gone.await;
        }
    };
    let _ = tokio::time::timeout(Duration::from_millis(1200), all_gone).await;
}

async fn shutdown_signal() {
    #[cfg(unix)]
    {
        use tokio::signal::unix::{SignalKind, signal};
        let (Ok(mut term), Ok(mut hup)) = (
            signal(SignalKind::terminate()),
            signal(SignalKind::hangup()),
        ) else {
            return std::future::pending().await;
        };
        tokio::select! {
            _ = term.recv() => {}
            _ = hup.recv() => {}
        }
    }
    #[cfg(not(unix))]
    {
        let _ = tokio::signal::ctrl_c().await;
    }
}
