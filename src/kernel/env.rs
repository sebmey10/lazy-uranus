//! Zero-setup Python: when no usable kernel exists yet, prepare one, and notice
//! the machine's GPU so kernels use it sensibly.
//!
//! The rules, in order (only for Python notebooks the user didn't pin a kernel for):
//! 1. A project venv without ipykernel → install ipykernel into it.
//! 2. A uv project (`uv.lock`) without a venv → `uv sync`, then rule 1.
//! 3. No Python kernel anywhere → create lazy-uraynus' own environment with ipykernel
//!    and the usual data / ML basics.

use super::spec::{self, KernelSpec};
use anyhow::{Result, anyhow, bail};
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Mutex;
use std::time::Duration;
use tokio::sync::OnceCell;

/// Packages for lazy-uraynus' own environment (rule 3).
const MANAGED_PACKAGES: &[&str] = &["ipykernel", "numpy", "pandas", "matplotlib"];

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Plan {
    /// Install ipykernel into this environment prefix.
    InstallInto(PathBuf),
    /// Run `uv sync` in this uv project directory.
    UvSync(PathBuf),
    /// Create lazy-uraynus' own environment.
    Managed,
}

impl Plan {
    /// One line for the user while the plan runs.
    pub fn describe(&self) -> String {
        match self {
            Plan::InstallInto(env) => {
                format!("Installing ipykernel into {} (one time)…", short(env))
            }
            Plan::UvSync(dir) => format!(
                "Creating the project environment (uv sync in {})…",
                short(dir)
            ),
            Plan::Managed => format!(
                "No Python kernel found: setting one up in {} (one time)…",
                short(&managed_dir())
            ),
        }
    }
}

fn short(p: &Path) -> String {
    let s = p.to_string_lossy().into_owned();
    match dirs::home_dir() {
        Some(h) if p.starts_with(&h) => s.replacen(&*h.to_string_lossy(), "~", 1),
        _ => s,
    }
}

/// Where lazy-uraynus keeps its own Python environment.
pub fn managed_dir() -> PathBuf {
    dirs::data_dir()
        .unwrap_or_else(std::env::temp_dir)
        .join("lazy-uraynus")
        .join("python")
}

/// The nearest directory at or above `cwd` that holds `uv.lock` and `pyproject.toml`.
fn uv_project(cwd: &Path) -> Option<PathBuf> {
    cwd.ancestors()
        .find(|d| d.join("uv.lock").is_file() && d.join("pyproject.toml").is_file())
        .map(Path::to_path_buf)
}

/// What to do so a Python notebook in `cwd` gets a kernel, or `None` if `specs`
/// already has the right one.
pub fn plan(cwd: &Path, specs: &[KernelSpec]) -> Option<Plan> {
    if specs.iter().any(|s| s.source == "venv") {
        return None; // a project env with ipykernel: nothing to do
    }
    if let Some(env) = spec::project_venvs(cwd).into_iter().next() {
        return Some(Plan::InstallInto(env));
    }
    if let Some(dir) = uv_project(cwd)
        && spec::which("uv").is_some()
    {
        return Some(Plan::UvSync(dir));
    }
    if !specs
        .iter()
        .any(|s| s.language.eq_ignore_ascii_case("python"))
    {
        return Some(Plan::Managed);
    }
    None
}

/// Carry out a plan. Errors carry the tail of the tool's output.
pub async fn prepare(plan: &Plan) -> Result<()> {
    // One preparation at a time: two notebooks must not install into the same env at once.
    static LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let _guard = LOCK.lock().await;

    let uv = spec::which("uv");
    match plan {
        Plan::InstallInto(env) => {
            let py = spec::prefix_python(env)
                .ok_or_else(|| anyhow!("no python in {}", env.display()))?;
            if spec::has_ipykernel(&py) {
                return Ok(()); // another notebook just did it
            }
            install(uv.as_deref(), &py, &["ipykernel"]).await
        }
        Plan::UvSync(dir) => run(uv.as_deref().unwrap_or(Path::new("uv")), &["sync"], dir).await,
        Plan::Managed => {
            let dir = managed_dir();
            if spec::prefix_python(&dir).is_none() {
                std::fs::create_dir_all(dir.parent().unwrap_or(&dir))?;
                let d = dir.to_string_lossy().into_owned();
                let here = std::env::temp_dir();
                match (
                    &uv,
                    spec::which("python3").or_else(|| spec::which("python")),
                ) {
                    // uv also downloads a Python when the machine has none
                    (Some(uv), _) => run(uv, &["venv", "--seed", &d], &here).await?,
                    (None, Some(py)) => run(&py, &["-m", "venv", &d], &here).await?,
                    (None, None) => bail!(
                        "No Python found. Install uv (https://docs.astral.sh/uv/) or Python 3, then run the cell again."
                    ),
                }
            }
            let py = spec::prefix_python(&dir)
                .ok_or_else(|| anyhow!("could not create {}", dir.display()))?;
            install(uv.as_deref(), &py, MANAGED_PACKAGES).await
        }
    }
}

async fn install(uv: Option<&Path>, python: &Path, packages: &[&str]) -> Result<()> {
    let py = python.to_string_lossy().into_owned();
    let here = std::env::temp_dir();
    match uv {
        Some(uv) => {
            let mut args = vec!["pip", "install", "--python", py.as_str()];
            args.extend_from_slice(packages);
            run(uv, &args, &here).await
        }
        None => {
            let mut args = vec!["-m", "pip", "install"];
            args.extend_from_slice(packages);
            run(python, &args, &here).await
        }
    }
}

/// Process group of the preparation command in flight, so quitting Neovim stops it.
static RUNNING: Mutex<Option<u32>> = Mutex::new(None);

async fn run(program: &Path, args: &[&str], cwd: &Path) -> Result<()> {
    let mut cmd = tokio::process::Command::new(program);
    cmd.args(args)
        .current_dir(cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    #[cfg(unix)]
    cmd.process_group(0);
    let child = cmd
        .spawn()
        .map_err(|e| anyhow!("could not run {}: {e}", program.display()))?;
    *RUNNING.lock().unwrap() = child.id();
    let out = child.wait_with_output().await;
    *RUNNING.lock().unwrap() = None;
    let out = out?;
    if out.status.success() {
        return Ok(());
    }
    let text =
        String::from_utf8_lossy(&out.stderr).into_owned() + &String::from_utf8_lossy(&out.stdout);
    let tail: Vec<&str> = text.lines().rev().take(12).collect();
    let tail: Vec<&str> = tail.into_iter().rev().collect();
    bail!(
        "`{} {}` failed ({})\n{}",
        program.display(),
        args.join(" "),
        out.status,
        tail.join("\n")
    )
}

/// Stop a preparation that is still running (called when the engine exits).
pub fn stop_preparing() {
    #[cfg(unix)]
    if let Some(pid) = RUNNING.lock().unwrap().take() {
        // SAFETY: kill(2) on the process group we created for the command.
        unsafe {
            libc::kill(-(pid as i32), libc::SIGKILL);
        }
    }
}

// ─────────────────────────── GPU ───────────────────────────

static GPU: OnceCell<Option<String>> = OnceCell::const_new();

/// The machine's GPU, e.g. "NVIDIA GeForce RTX 4070 (12 GB)". Detected once.
pub async fn gpu() -> Option<String> {
    GPU.get_or_init(detect_gpu).await.clone()
}

/// The GPU if it has been detected already (never blocks).
pub fn gpu_known() -> Option<String> {
    GPU.get().cloned().flatten()
}

async fn detect_gpu() -> Option<String> {
    let nvidia = tokio::process::Command::new("nvidia-smi")
        .args([
            "--query-gpu=name,memory.total",
            "--format=csv,noheader,nounits",
        ])
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true)
        .output();
    // A broken driver can make nvidia-smi hang: don't wait for it forever.
    if let Ok(Ok(out)) = tokio::time::timeout(Duration::from_secs(5), nvidia).await
        && out.status.success()
        && let Some(gpu) = parse_nvidia_smi(&String::from_utf8_lossy(&out.stdout))
    {
        return Some(gpu);
    }
    if cfg!(all(target_os = "macos", target_arch = "aarch64")) {
        return Some("Apple GPU (Metal)".into());
    }
    None
}

/// `NVIDIA GeForce RTX 4070, 12282` (one line per GPU) → `NVIDIA GeForce RTX 4070 (12 GB)`.
fn parse_nvidia_smi(text: &str) -> Option<String> {
    let gpus: Vec<&str> = text.lines().filter(|l| !l.trim().is_empty()).collect();
    let (name, mib) = gpus.first()?.rsplit_once(',')?;
    let mut label = name.trim().to_string();
    if let Ok(mib) = mib.trim().parse::<f64>() {
        label = format!("{label} ({:.0} GB)", mib / 1024.0);
    }
    if gpus.len() > 1 {
        label = format!("{}× {label}", gpus.len());
    }
    Some(label)
}

/// Environment for every kernel: deep-learning frameworks take GPU memory as they
/// need it instead of grabbing it all up front, and `uv pip install torch` inside a
/// notebook picks the build that matches the machine's GPU. Settings the user
/// already has are left alone.
pub fn kernel_env() -> Vec<(&'static str, &'static str)> {
    [
        ("TF_FORCE_GPU_ALLOW_GROWTH", "true"),
        ("XLA_PYTHON_CLIENT_PREALLOCATE", "false"),
        ("UV_TORCH_BACKEND", "auto"),
    ]
    .into_iter()
    .filter(|(k, _)| std::env::var_os(k).is_none())
    .collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    fn spec(name: &str, lang: &str, source: &str) -> KernelSpec {
        KernelSpec {
            name: name.into(),
            display_name: name.into(),
            language: lang.into(),
            argv: vec![],
            env: HashMap::new(),
            interrupt_mode: "signal".into(),
            resource_dir: PathBuf::new(),
            source: source.into(),
        }
    }

    fn tempdir(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!(
            "uraynus-env-{tag}-{}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn nvidia_smi_output() {
        assert_eq!(
            parse_nvidia_smi("NVIDIA GeForce RTX 4070, 12282\n").as_deref(),
            Some("NVIDIA GeForce RTX 4070 (12 GB)")
        );
        assert_eq!(
            parse_nvidia_smi("NVIDIA A100-SXM4-80GB, 81920\nNVIDIA A100-SXM4-80GB, 81920\n")
                .as_deref(),
            Some("2× NVIDIA A100-SXM4-80GB (80 GB)")
        );
        assert_eq!(parse_nvidia_smi(""), None);
    }

    #[test]
    fn plan_leaves_a_ready_project_alone() {
        let d = tempdir("ready");
        let specs = vec![spec("venv:/x/.venv", "python", "venv")];
        assert_eq!(plan(&d, &specs), None);
    }

    #[test]
    fn plan_uv_project_without_venv() {
        // Only meaningful where uv is installed (it is in CI and dev setups).
        if spec::which("uv").is_none() || std::env::var_os("VIRTUAL_ENV").is_some() {
            return;
        }
        let d = tempdir("uv");
        std::fs::write(d.join("pyproject.toml"), "[project]\nname='x'\n").unwrap();
        std::fs::write(d.join("uv.lock"), "").unwrap();
        let sub = d.join("notebooks");
        std::fs::create_dir_all(&sub).unwrap();
        let specs = vec![spec("python3", "python", "user")];
        assert_eq!(plan(&sub, &specs), Some(Plan::UvSync(d.clone())));
    }

    #[test]
    fn plan_falls_back_to_managed_env() {
        if std::env::var_os("VIRTUAL_ENV").is_some() {
            return;
        }
        let d = tempdir("none");
        assert_eq!(plan(&d, &[]), Some(Plan::Managed));
        // an existing Python kernel (even a global one) is used as is
        assert_eq!(plan(&d, &[spec("python3", "python", "user")]), None);
        // a Julia kernel alone doesn't help a Python notebook
        assert_eq!(
            plan(&d, &[spec("julia-1.10", "julia", "user")]),
            Some(Plan::Managed)
        );
    }
}
