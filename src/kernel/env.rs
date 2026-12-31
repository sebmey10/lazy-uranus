//! Zero-setup Python: when no usable kernel exists yet, prepare one, and notice
//! the machine's GPU so kernels use it sensibly.
//!
//! The rules, in order (only for Python notebooks the user didn't pin a kernel for):
//! 1. A project venv without ipykernel → install ipykernel into it.
//! 2. A uv project (`uv.lock`) without a venv → `uv sync`, then rule 1.
//! 3. No Python kernel anywhere → create lazy-uraynus' own environment with ipykernel
//!    and the usual data / ML basics.

use super::spec::{self, KernelSpec};
use super::{process, pyenv};
use anyhow::{Result, anyhow, bail};
use sha2::{Digest, Sha256};
use std::fs::{File, TryLockError};
use std::path::{Path, PathBuf};
use std::process::Stdio;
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
    dirs::data_local_dir()
        .unwrap_or_else(std::env::temp_dir)
        .join("lazy-uraynus")
        .join("python")
}

/// Written when everything is installed. Without it another Neovim is still busy with the
/// environment, or was closed half-way.
fn ready_file() -> PathBuf {
    managed_dir().join("lazy-uraynus.ready")
}

/// The Python of our own environment, once it can be used.
pub fn managed_python() -> Option<PathBuf> {
    pyenv::python_in(&managed_dir()).filter(|_| ready_file().is_file())
}

/// Another Neovim may be preparing the same environment: wait until it is done. The lock
/// lasts as long as the file is open.
async fn wait_for_other_engines(plan: &Plan) -> Option<File> {
    let managed = managed_dir();
    let target = match plan {
        Plan::InstallInto(dir) | Plan::UvSync(dir) => dir,
        Plan::Managed => &managed,
    };
    let name = hex::encode(Sha256::digest(target.to_string_lossy().as_bytes()));
    let path = managed.with_file_name(format!("setup-{}.lock", &name[..12]));
    std::fs::create_dir_all(path.parent()?).ok()?;
    let mut options = File::options();
    options.write(true).create(true).truncate(false);
    let file = options.open(path).ok()?;
    while let Err(TryLockError::WouldBlock) = file.try_lock() {
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    Some(file)
}

/// The nearest directory at or above `cwd` that holds `uv.lock` and `pyproject.toml`.
fn uv_project(cwd: &Path) -> Option<PathBuf> {
    cwd.ancestors()
        .find(|d| d.join("uv.lock").is_file() && d.join("pyproject.toml").is_file())
        .map(Path::to_path_buf)
}

/// What to do so a Python notebook in `cwd` that asks for `wanted` gets a kernel, or
/// `None` if `specs` already has the right one.
pub fn plan(cwd: &Path, specs: &[KernelSpec], wanted: Option<&str>) -> Option<Plan> {
    let best = spec::choose(specs, wanted, "python", true);
    let asked_for = |s: &KernelSpec| wanted == Some(s.name.as_str()) && s.name != "python3";
    if !best.as_ref().is_some_and(asked_for)
        && let Some(dir) = uv_project(cwd)
        && !specs.iter().any(|s| {
            s.source == "project" && s.prefix.as_ref().is_some_and(|p| p.starts_with(&dir))
        })
        && spec::which("uv").is_some()
    {
        return Some(Plan::UvSync(dir));
    }
    match best {
        None => Some(Plan::Managed),
        Some(s) if s.needs_ipykernel => s.prefix.map(Plan::InstallInto),
        Some(_) => None,
    }
}

/// Carry out a plan. Errors carry the tail of the tool's output.
pub async fn prepare(plan: &Plan) -> Result<()> {
    // One preparation at a time: two notebooks must not install into the same env at once.
    static LOCK: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());
    let _guard = LOCK.lock().await;
    let _alone = wait_for_other_engines(plan).await;

    let uv = spec::which("uv");
    match plan {
        Plan::InstallInto(env) => {
            let py =
                pyenv::python_in(env).ok_or_else(|| anyhow!("no python in {}", env.display()))?;
            if pyenv::has_ipykernel(env) {
                return Ok(()); // another notebook just did it
            }
            install(uv.as_deref(), &py, &["ipykernel"]).await
        }
        // by now somebody else did it (and syncing again would take ipykernel away)
        Plan::UvSync(dir) if pyenv::python_in(&dir.join(".venv")).is_some() => Ok(()),
        Plan::UvSync(dir) => run(uv.as_deref().unwrap_or(Path::new("uv")), &["sync"], dir).await,
        Plan::Managed if managed_python().is_some() => Ok(()),
        Plan::Managed => {
            let dir = managed_dir();
            if pyenv::python_in(&dir).is_none() {
                let _ = std::fs::remove_dir_all(&dir); // its Python was removed or upgraded away
                let d = dir.to_string_lossy().into_owned();
                let here = std::env::temp_dir();
                // else a pyenv shim; on Windows, else nothing but a program that opens the Store
                let python = pyenv::on_path()
                    .or_else(|| spec::which("python3").filter(|_| cfg!(not(windows))));
                match (&uv, python) {
                    // uv also downloads a Python when the machine has none
                    (Some(uv), _) => run(uv, &["venv", "--seed", &d], &here).await?,
                    (None, Some(py)) => run(&py, &["-m", "venv", &d], &here).await?,
                    (None, None) => bail!(
                        "No Python found. Install uv (https://docs.astral.sh/uv/) or Python 3, then run the cell again."
                    ),
                }
            }
            let py = pyenv::python_in(&dir)
                .ok_or_else(|| anyhow!("could not create {}", dir.display()))?;
            install(uv.as_deref(), &py, MANAGED_PACKAGES).await?;
            Ok(std::fs::write(ready_file(), "")?)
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

async fn run(program: &Path, args: &[&str], cwd: &Path) -> Result<()> {
    let mut cmd = tokio::process::Command::new(program);
    cmd.args(args)
        .current_dir(cwd)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    // `_group` stops the tool and its helpers when this future is dropped (Stop, quit).
    let (child, _group) = process::spawn(&mut cmd)?;
    let out = child.wait_with_output().await?;
    if out.status.success() {
        return Ok(());
    }
    let text =
        String::from_utf8_lossy(&out.stderr).into_owned() + &String::from_utf8_lossy(&out.stdout);
    // uv's words, and pip's
    if ["error sending request", "connection broken by"]
        .iter()
        .any(|sign| text.contains(sign))
    {
        bail!(
            "the packages it needs can't be downloaded: is there a network? Run the cell again once there is.\n(`{} {}`)",
            program.display(),
            args.join(" ")
        );
    }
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
    if cfg!(all(target_os = "macos", target_arch = "aarch64")) {
        return Some("Apple GPU (Metal)".into());
    }
    let nvidia = [
        "--query-gpu=name,memory.total",
        "--format=csv,noheader,nounits",
    ];
    if let Some(text) = ask("nvidia-smi", &nvidia).await
        && let Some(gpu) = parse_nvidia_smi(&text)
    {
        return Some(gpu);
    }
    let amd = ["--showproductname", "--showmeminfo", "vram", "--json"];
    parse_rocm_smi(&ask("rocm-smi", &amd).await?)
}

async fn ask(tool: &str, args: &[&str]) -> Option<String> {
    let mut cmd = tokio::process::Command::new(tool);
    cmd.args(args)
        .stdin(Stdio::null())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    #[cfg(windows)]
    cmd.creation_flags(process::win::CREATE_NO_WINDOW);
    let answer = cmd.output();
    // A broken driver can make these hang: don't wait forever.
    let out = tokio::time::timeout(Duration::from_secs(5), answer).await;
    let out = out.ok()?.ok().filter(|o| o.status.success())?;
    Some(String::from_utf8_lossy(&out.stdout).into_owned())
}

fn gpu_label(count: usize, name: &str, gib: Option<f64>) -> String {
    let count = if count > 1 {
        format!("{count}× ")
    } else {
        String::new()
    };
    let memory = gib.map(|g| format!(" ({g:.0} GB)")).unwrap_or_default();
    format!("{count}{name}{memory}")
}

/// `NVIDIA GeForce RTX 4070, 12282` (one line per GPU) → `NVIDIA GeForce RTX 4070 (12 GB)`.
fn parse_nvidia_smi(text: &str) -> Option<String> {
    let gpus: Vec<&str> = text.lines().filter(|l| !l.trim().is_empty()).collect();
    let (name, mib) = gpus.first()?.rsplit_once(',')?;
    let gib = mib.trim().parse::<f64>().ok().map(|mib| mib / 1024.0);
    Some(gpu_label(gpus.len(), name.trim(), gib))
}

/// `{"card0": {"Card Series": "Radeon RX 7900 XTX", "VRAM Total Memory (B)": "25753026560"}}`
/// (the capitals differ between versions).
fn parse_rocm_smi(text: &str) -> Option<String> {
    let all: serde_json::Map<String, serde_json::Value> = serde_json::from_str(text).ok()?;
    let cards: Vec<_> = all
        .iter()
        .filter(|(name, _)| name.starts_with("card"))
        .collect();
    let card = cards.first()?.1.as_object()?;
    let field = |name: &str| {
        card.iter()
            .find(|(key, _)| key.eq_ignore_ascii_case(name))
            .and_then(|(_, value)| value.as_str())
    };
    let bytes = field("VRAM Total Memory (B)").and_then(|b| b.parse::<f64>().ok());
    let gib = bytes.map(|b| b / f64::from(1 << 30));
    Some(gpu_label(cards.len(), field("Card Series")?, gib))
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
        // MKL's Fortran runtime ends the process at a Ctrl-C
        #[cfg(windows)]
        ("FOR_DISABLE_CONSOLE_CTRL_HANDLER", "1"),
    ]
    .into_iter()
    .filter(|(k, _)| std::env::var_os(k).is_none())
    .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn spec(name: &str, language: &str, source: &'static str) -> KernelSpec {
        KernelSpec {
            name: name.into(),
            language: language.into(),
            source,
            ..Default::default()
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
    fn rocm_smi_output() {
        let json = r#"{"card0": {"VRAM Total Memory (B)": "25753026560",
            "Card Series": "Radeon RX 7900 XTX", "Card Vendor": "AMD"}, "system": {}}"#;
        assert_eq!(
            parse_rocm_smi(json).as_deref(),
            Some("Radeon RX 7900 XTX (24 GB)")
        );
        assert_eq!(parse_rocm_smi("not json"), None);
    }

    #[test]
    fn plan_leaves_a_ready_project_alone() {
        let d = tempdir("ready");
        let specs = vec![spec("env:/x/.venv", "python", "project")];
        assert_eq!(plan(&d, &specs, Some("python3")), None);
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
        assert_eq!(
            plan(&sub, &specs, Some("python3")),
            Some(Plan::UvSync(d.clone()))
        );
    }

    #[test]
    fn plan_falls_back_to_managed_env() {
        if std::env::var_os("VIRTUAL_ENV").is_some() {
            return;
        }
        let d = tempdir("none");
        assert_eq!(plan(&d, &[], Some("python3")), Some(Plan::Managed));
        // an existing Python kernel (even a global one) is used as is
        assert_eq!(
            plan(&d, &[spec("python3", "python", "user")], Some("python3")),
            None
        );
        // a Julia kernel alone doesn't help a Python notebook
        assert_eq!(
            plan(&d, &[spec("julia-1.10", "julia", "user")], Some("python3")),
            Some(Plan::Managed)
        );
    }
}
