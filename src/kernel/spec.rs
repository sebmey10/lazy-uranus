//! Kernelspec discovery, mirroring `jupyter kernelspec list`, plus
//! automatic detection of project virtualenvs so things "just work".

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, HashMap};
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct KernelSpec {
    pub name: String,
    pub display_name: String,
    pub language: String,
    pub argv: Vec<String>,
    #[serde(default)]
    pub env: HashMap<String, String>,
    #[serde(default)]
    pub interrupt_mode: String,
    #[serde(default)]
    pub resource_dir: PathBuf,
    /// Where it came from: "venv", "user", "system", ...
    #[serde(default)]
    pub source: String,
}

#[derive(Deserialize)]
struct KernelJson {
    argv: Vec<String>,
    display_name: String,
    #[serde(default)]
    language: String,
    #[serde(default)]
    env: HashMap<String, String>,
    #[serde(default)]
    interrupt_mode: Option<String>,
}

fn exe(name: &str) -> String {
    if cfg!(windows) {
        format!("{name}.exe")
    } else {
        name.to_string()
    }
}

/// The interpreter inside an environment prefix (venv / conda / sys.prefix).
pub fn prefix_python(prefix: &Path) -> Option<PathBuf> {
    let candidates = if cfg!(windows) {
        vec![
            prefix.join("python.exe"),
            prefix.join("Scripts").join("python.exe"),
        ]
    } else {
        vec![
            prefix.join("bin").join("python3"),
            prefix.join("bin").join("python"),
        ]
    };
    candidates.into_iter().find(|p| p.is_file())
}

pub fn which(name: &str) -> Option<PathBuf> {
    let path = std::env::var_os("PATH")?;
    std::env::split_paths(&path)
        .map(|d| d.join(exe(name)))
        .find(|p| p.is_file())
}

/// Project virtualenvs: `$VIRTUAL_ENV`, then `.venv` / `venv` / … searched upward from `cwd`.
pub fn project_venvs(cwd: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    if let Some(v) = std::env::var_os("VIRTUAL_ENV") {
        out.push(PathBuf::from(v));
    }
    let mut dir = Some(cwd);
    while let Some(d) = dir {
        for name in [".venv", "venv", ".env", "env"] {
            let p = d.join(name);
            if prefix_python(&p).is_some() && p.join("pyvenv.cfg").is_file() {
                out.push(p);
            }
        }
        dir = d.parent();
    }
    out.dedup();
    out
}

/// Project virtualenvs plus the active conda environment.
pub fn project_envs(cwd: &Path) -> Vec<PathBuf> {
    let mut out = project_venvs(cwd);
    if let Some(c) = std::env::var_os("CONDA_PREFIX") {
        out.push(PathBuf::from(c));
    }
    out.dedup();
    out
}

fn data_dirs(cwd: &Path) -> Vec<(PathBuf, &'static str)> {
    let mut dirs: Vec<(PathBuf, &'static str)> = Vec::new();
    if let Some(jp) = std::env::var_os("JUPYTER_PATH") {
        for p in std::env::split_paths(&jp) {
            dirs.push((p, "JUPYTER_PATH"));
        }
    }
    for env in project_envs(cwd) {
        dirs.push((env.join("share").join("jupyter"), "venv"));
    }
    // user data dir
    if let Some(home) = dirs::home_dir() {
        if cfg!(target_os = "macos") {
            dirs.push((home.join("Library").join("Jupyter"), "user"));
        } else if cfg!(windows) {
            if let Some(a) = std::env::var_os("APPDATA") {
                dirs.push((PathBuf::from(a).join("jupyter"), "user"));
            }
        } else {
            let base = std::env::var_os("XDG_DATA_HOME")
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join(".local").join("share"));
            dirs.push((base.join("jupyter"), "user"));
        }
    }
    // sys.prefix of the python on PATH
    for py in ["python3", "python"] {
        if let Some(p) = which(py) {
            let p = std::fs::canonicalize(&p).unwrap_or(p);
            if let Some(prefix) = p.parent().and_then(|b| b.parent()) {
                dirs.push((prefix.join("share").join("jupyter"), "env"));
            }
        }
    }
    if cfg!(windows) {
        if let Some(pd) = std::env::var_os("PROGRAMDATA") {
            dirs.push((PathBuf::from(pd).join("jupyter"), "system"));
        }
    } else {
        dirs.push((PathBuf::from("/usr/local/share/jupyter"), "system"));
        dirs.push((PathBuf::from("/usr/share/jupyter"), "system"));
        dirs.push((PathBuf::from("/opt/homebrew/share/jupyter"), "system"));
    }
    let mut seen = std::collections::HashSet::new();
    dirs.retain(|(p, _)| seen.insert(p.clone()));
    dirs
}

fn load_spec(dir: &Path, source: &str) -> Option<KernelSpec> {
    let raw = std::fs::read_to_string(dir.join("kernel.json")).ok()?;
    let kj: KernelJson = serde_json::from_str(&raw).ok()?;
    let mut argv = kj.argv;
    // jupyter_client replaces a bare "python" with the env's own interpreter.
    if let Some(first) = argv.first_mut()
        && matches!(first.as_str(), "python" | "python3")
    {
        // dir = <prefix>/share/jupyter/kernels/<name>
        let prefix = dir.ancestors().nth(4);
        if let Some(py) = prefix.and_then(prefix_python) {
            *first = py.to_string_lossy().into_owned();
        } else if let Some(py) = which("python3").or_else(|| which("python")) {
            *first = py.to_string_lossy().into_owned();
        }
    }
    Some(KernelSpec {
        name: dir.file_name()?.to_string_lossy().to_lowercase(),
        display_name: kj.display_name,
        language: if kj.language.is_empty() {
            "python".into()
        } else {
            kj.language
        },
        argv,
        env: kj.env,
        interrupt_mode: kj.interrupt_mode.unwrap_or_else(|| "signal".into()),
        resource_dir: dir.to_path_buf(),
        source: source.into(),
    })
}

pub fn has_ipykernel(python: &Path) -> bool {
    std::process::Command::new(python)
        .args(["-c", "import ipykernel"])
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::null())
        .stderr(std::process::Stdio::null())
        .status()
        .map(|s| s.success())
        .unwrap_or(false)
}

fn python_spec(name: &str, display: &str, python: &Path, source: &str) -> KernelSpec {
    KernelSpec {
        name: name.into(),
        display_name: display.into(),
        language: "python".into(),
        argv: vec![
            python.to_string_lossy().into_owned(),
            "-m".into(),
            "ipykernel_launcher".into(),
            "-f".into(),
            "{connection_file}".into(),
        ],
        env: HashMap::new(),
        interrupt_mode: "signal".into(),
        resource_dir: PathBuf::new(),
        source: source.into(),
    }
}

/// All kernels, best match first. Project virtualenvs with ipykernel come first
/// so `import mypackage` just works inside a project.
pub fn discover(cwd: &Path) -> Vec<KernelSpec> {
    let mut specs: BTreeMap<String, KernelSpec> = BTreeMap::new();
    let mut order: Vec<String> = Vec::new();
    let push =
        |s: KernelSpec, specs: &mut BTreeMap<String, KernelSpec>, order: &mut Vec<String>| {
            if !specs.contains_key(&s.name) {
                order.push(s.name.clone());
                specs.insert(s.name.clone(), s);
            }
        };

    for env in project_envs(cwd) {
        if let Some(py) = prefix_python(&env)
            && has_ipykernel(&py)
        {
            let label = env
                .file_name()
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default();
            let parent = env
                .parent()
                .and_then(|p| p.file_name())
                .map(|n| n.to_string_lossy().into_owned())
                .unwrap_or_default();
            let disp = format!("Python ({parent}/{label})");
            push(
                python_spec(&format!("venv:{}", env.display()), &disp, &py, "venv"),
                &mut specs,
                &mut order,
            );
        }
    }

    for (dir, source) in data_dirs(cwd) {
        let kdir = dir.join("kernels");
        let Ok(rd) = std::fs::read_dir(&kdir) else {
            continue;
        };
        let mut entries: Vec<_> = rd.flatten().map(|e| e.path()).collect();
        entries.sort();
        for e in entries {
            if let Some(s) = load_spec(&e, source) {
                push(s, &mut specs, &mut order);
            }
        }
    }

    // Fallback: a python on PATH that has ipykernel but no installed kernelspec.
    if !specs.contains_key("python3") {
        for py in ["python3", "python"] {
            if let Some(p) = which(py)
                && has_ipykernel(&p)
            {
                push(
                    python_spec("python3", "Python 3 (ipykernel)", &p, "path"),
                    &mut specs,
                    &mut order,
                );
                break;
            }
        }
    }

    // Last resort: the environment lazy-uraynus prepared itself (see env.rs).
    let managed = super::env::managed_dir();
    if let Some(py) = prefix_python(&managed)
        && has_ipykernel(&py)
    {
        push(
            python_spec("lazy-uraynus", "Python (lazy-uraynus)", &py, "managed"),
            &mut specs,
            &mut order,
        );
    }

    order.into_iter().filter_map(|n| specs.remove(&n)).collect()
}

/// Pick a kernel: an exact requested name, then (for python notebooks) a project venv,
/// then a spec whose name / language matches the notebook, then anything.
pub fn choose(
    specs: &[KernelSpec],
    wanted: Option<&str>,
    language: Option<&str>,
) -> Option<KernelSpec> {
    if let Some(w) = wanted
        && let Some(s) = specs.iter().find(|s| s.name == w.to_lowercase())
    {
        // A notebook asking for the generic "python3" should still prefer the project venv.
        if w == "python3"
            && let Some(v) = specs.iter().find(|s| s.source == "venv")
        {
            return Some(v.clone());
        }
        return Some(s.clone());
    }
    let lang = language.map(|l| l.to_lowercase()).or_else(|| {
        wanted.map(|w| {
            if w.starts_with("python") {
                "python".to_string()
            } else {
                w.to_lowercase()
            }
        })
    });
    if let Some(lang) = lang
        && let Some(s) = specs.iter().find(|s| s.language.to_lowercase() == lang)
    {
        return Some(s.clone());
    }
    specs.first().cloned()
}

#[cfg(test)]
mod tests {
    use super::*;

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

    #[test]
    fn choose_prefers_venv_for_python3() {
        let specs = vec![
            spec("venv:/x/.venv", "python", "venv"),
            spec("python3", "python", "user"),
            spec("julia-1.10", "julia", "user"),
        ];
        assert_eq!(
            choose(&specs, Some("python3"), None).unwrap().name,
            "venv:/x/.venv"
        );
        assert_eq!(
            choose(&specs, Some("julia-1.10"), None).unwrap().name,
            "julia-1.10"
        );
        assert_eq!(
            choose(&specs, Some("ir"), Some("julia")).unwrap().name,
            "julia-1.10"
        );
    }
}
