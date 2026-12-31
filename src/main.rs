//! `uraynus` — the engine behind lazy-uraynus.
//!
//! Neovim starts this process once and talks to it with newline-delimited JSON on
//! stdin/stdout:
//!   request : {"id": 1, "method": "open", "params": {...}}
//!   response: {"id": 1, "result": ...}  |  {"id": 1, "error": "message"}
//!   event   : {"event": "cell", "params": {...}}

mod events;
mod handlers;
mod kernel;
mod notebook;
mod render;
mod start;
mod state;

use anyhow::Result;
use events::handle_kernel_event;
use handlers::{Request, handle_request, reply};
use kernel::{KernelConn, KernelEvent, env, spec};
use serde_json::json;
use state::{Out, Shared, State, cell_payload};
use std::collections::HashMap;
use std::sync::Arc;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::sync::{Mutex, mpsc};

const VERSION: &str = env!("CARGO_PKG_VERSION");

#[tokio::main(flavor = "multi_thread", worker_threads = 2)]
async fn main() -> Result<()> {
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|a| a == "--version" || a == "-V") {
        println!("uraynus {VERSION}");
        return Ok(());
    }
    if args.iter().any(|a| a == "--gpu") {
        println!("{}", env::gpu().await.unwrap_or_else(|| "none".into()));
        return Ok(());
    }
    if args.iter().any(|a| a == "--kernels") {
        for s in spec::discover(&std::env::current_dir()?) {
            println!(
                "{:<28} {:<10} {:<8} {}",
                s.name, s.language, s.source, s.display_name
            );
        }
        return Ok(());
    }

    let (out_tx, mut out_rx) = mpsc::unbounded_channel::<String>();
    let out = Out(out_tx);
    let writer = tokio::spawn(async move {
        let mut stdout = tokio::io::stdout();
        while let Some(line) = out_rx.recv().await {
            if stdout.write_all(line.as_bytes()).await.is_err()
                || stdout.write_all(b"\n").await.is_err()
            {
                break;
            }
            let _ = stdout.flush().await;
        }
    });

    let image_dir = dirs::cache_dir()
        .unwrap_or_else(std::env::temp_dir)
        .join("lazy-uraynus")
        .join("outputs");
    let shared: Shared = Arc::new(Mutex::new(State {
        docs: HashMap::new(),
        replies: HashMap::new(),
        generation: 0,
        render: render::Opts {
            max_lines: 40,
            image_dir,
            blocks: None,
        },
        specs_cache: HashMap::new(),
        auto_kernel: true,
        dirty: Vec::new(),
    }));

    let (ev_tx, mut ev_rx) = mpsc::unbounded_channel::<KernelEvent>();
    {
        let shared = shared.clone();
        let out = out.clone();
        tokio::spawn(async move {
            while let Some(ev) = ev_rx.recv().await {
                handle_kernel_event(&shared, &out, ev).await;
            }
        });
    }

    // Coalesce streaming output: at most one update per cell every 30 ms.
    {
        let shared = shared.clone();
        let out = out.clone();
        tokio::spawn(async move {
            let mut tick = tokio::time::interval(std::time::Duration::from_millis(30));
            loop {
                tick.tick().await;
                let mut st = shared.lock().await;
                if st.dirty.is_empty() {
                    continue;
                }
                let dirty = std::mem::take(&mut st.dirty);
                for (nb, cell) in dirty {
                    let running = st
                        .docs
                        .get(&nb)
                        .is_some_and(|d| d.running.values().any(|c| *c == cell));
                    if running {
                        out.event("cell", cell_payload(&st, &nb, &cell, "running"));
                    }
                }
            }
        });
    }

    let (line_tx, mut line_rx) = mpsc::unbounded_channel::<String>();
    tokio::spawn(async move {
        let mut lines = BufReader::new(tokio::io::stdin()).lines();
        while let Ok(Some(l)) = lines.next_line().await {
            if line_tx.send(l).is_err() {
                break;
            }
        }
    });
    let shutdown = shutdown_signal();
    tokio::pin!(shutdown);
    loop {
        let line = tokio::select! {
            l = line_rx.recv() => match l { Some(l) => l, None => break },
            _ = &mut shutdown => break,
        };
        if line.trim().is_empty() {
            continue;
        }
        let req: Request = match serde_json::from_str(&line) {
            Ok(r) => r,
            Err(e) => {
                out.event(
                    "log",
                    json!({"level": "error", "message": format!("bad request: {e}")}),
                );
                continue;
            }
        };
        // inspect / complete wait on the kernel: don't block the request loop
        if matches!(req.method.as_str(), "inspect" | "complete") {
            let (shared, out, ev_tx) = (shared.clone(), out.clone(), ev_tx.clone());
            tokio::spawn(async move {
                let res = handle_request(&shared, &out, &ev_tx, &req).await;
                reply(&out, &req, res);
            });
            continue;
        }
        let res = handle_request(&shared, &out, &ev_tx, &req).await;
        reply(&out, &req, res);
    }

    // Neovim exited (stdin closed or SIGTERM): stop every kernel, then exit right away
    // (the blocking stdin reader would otherwise keep the runtime alive).
    let conns: Vec<Arc<KernelConn>> = {
        let mut st = shared.lock().await;
        st.docs
            .values_mut()
            .filter_map(|d| d.kernel.conn.take())
            .collect()
    };
    env::stop_preparing();
    for c in &conns {
        c.request_shutdown();
    }
    if !conns.is_empty() {
        tokio::time::sleep(std::time::Duration::from_millis(400)).await;
    }
    for c in &conns {
        c.kill_now();
    }
    drop(out);
    tokio::time::sleep(std::time::Duration::from_millis(50)).await;
    writer.abort();
    std::process::exit(0);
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
