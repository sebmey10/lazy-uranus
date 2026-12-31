//! Which kernels exist, and which one a notebook should get: installed kernelspecs (like
//! `jupyter kernelspec list`) and Python environments that Jupyter doesn't know about.

use super::pyenv::{self, Origin, PyEnv};
use serde::Deserialize;
use std::collections::HashMap;
use std::path::{Path, PathBuf};

#[derive(Debug, Clone, Default)]
pub struct KernelSpec {
    pub name: String,
    pub display_name: String,
    pub language: String,
    pub argv: Vec<String>,
    pub env: HashMap<String, String>,
    pub interrupt_mode: String,
    pub resource_dir: PathBuf,
    /// where it came from, for the kernel menu
    pub source: &'static str,
    /// the Python environment it runs in, if any
    pub prefix: Option<PathBuf>,
    /// an environment that has yet to get ipykernel
    pub needs_ipykernel: bool,
}

impl KernelSpec {
    pub fn is_python(&self) -> bool {
        self.language.eq_ignore_ascii_case("python")
    }

    /// An environment found on disk rather than an installed kernelspec.
    pub fn is_env(&self) -> bool {
        self.name.starts_with("env:")
    }

    /// The interpreter a Python kernel runs on, so language servers resolve the same imports.
    pub fn python(&self) -> Option<String> {
        let exe = self.argv.first().filter(|_| self.is_python())?;
        if Path::new(exe).is_absolute() {
            return Some(exe.clone());
        }
        which(exe).map(|p| p.to_string_lossy().into_owned())
    }

    fn for_python(name: String, display_name: String, python: &Path, source: &'static str) -> Self {
        KernelSpec {
            name,
            display_name,
            language: "python".into(),
            argv: vec![
                python.to_string_lossy().into_owned(),
                "-m".into(),
                "ipykernel_launcher".into(),
                "-f".into(),
                "{connection_file}".into(),
            ],
            interrupt_mode: "signal".into(),
            source,
            prefix: pyenv::prefix_of(python),
            ..Default::default()
        }
    }

    fn for_env(env: &PyEnv) -> Self {
        let source = match env.origin {
            Origin::Project => "project",
            Origin::Active => "active",
            Origin::Other => "other",
        };
        let name = format!("env:{}", env.prefix.display());
        KernelSpec {
            needs_ipykernel: !env.has_ipykernel,
            ..Self::for_python(name, env.label(), &env.python, source)
        }
    }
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

pub fn which(name: &str) -> Option<PathBuf> {
    let file = if cfg!(windows) {
        format!("{name}.exe")
    } else {
        name.to_string()
    };
    let path = std::env::var_os("PATH")?;
    std::env::split_paths(&path)
        .map(|d| d.join(&file))
        .find(|p| p.is_file())
}

/// Jupyter's data directories, in its own order.
fn data_dirs(envs: &[PyEnv]) -> Vec<(PathBuf, &'static str)> {
    let mut dirs: Vec<(PathBuf, &'static str)> = Vec::new();
    if let Some(jp) = std::env::var_os("JUPYTER_PATH") {
        dirs.extend(std::env::split_paths(&jp).map(|p| (p, "JUPYTER_PATH")));
    }
    for env in envs.iter().filter(|e| e.origin != Origin::Other) {
        dirs.push((env.prefix.join("share").join("jupyter"), "env"));
    }
    if let Some(home) = dirs::home_dir() {
        let user = if cfg!(target_os = "macos") {
            home.join("Library").join("Jupyter")
        } else if cfg!(windows) {
            let roaming = dirs::config_dir().unwrap_or(home);
            // where `pip install --user` puts them
            dirs.push((roaming.join("Python").join("share").join("jupyter"), "user"));
            roaming.join("jupyter")
        } else {
            dirs::data_dir().unwrap_or(home).join("jupyter")
        };
        dirs.push((user, "user"));
    }
    if let Some(python) = pyenv::on_path() {
        let real = std::fs::canonicalize(&python).unwrap_or(python);
        if let Some(prefix) = pyenv::base_prefix(&real) {
            dirs.push((prefix.join("share").join("jupyter"), "env"));
        }
    }
    if cfg!(windows) {
        if let Some(pd) = std::env::var_os("PROGRAMDATA") {
            dirs.push((PathBuf::from(pd).join("jupyter"), "system"));
        }
    } else {
        for d in ["/usr/local/share", "/usr/share", "/opt/homebrew/share"] {
            dirs.push((Path::new(d).join("jupyter"), "system"));
        }
    }
    dirs
}

fn load_spec(dir: &Path, source: &'static str) -> Option<KernelSpec> {
    let raw = std::fs::read_to_string(dir.join("kernel.json")).ok()?;
    let kj: KernelJson = serde_json::from_str(&raw).ok()?;
    let mut argv = kj.argv;
    let program = argv.first_mut()?;
    // jupyter_client replaces a bare "python" with the env's own interpreter.
    if matches!(program.as_str(), "python" | "python3") {
        // dir = <prefix>/share/jupyter/kernels/<name>
        let own = dir.ancestors().nth(4).and_then(pyenv::python_in);
        if let Some(python) = own.or_else(pyenv::on_path) {
            *program = python.to_string_lossy().into_owned();
        }
    }
    let program = PathBuf::from(program.as_str());
    if program.is_absolute() && !program.exists() {
        return None; // left behind by an environment that was deleted
    }
    let language = if kj.language.is_empty() {
        "python".into()
    } else {
        kj.language
    };
    Some(KernelSpec {
        name: dir.file_name()?.to_string_lossy().to_lowercase(),
        display_name: kj.display_name,
        language,
        argv,
        env: kj.env,
        interrupt_mode: kj.interrupt_mode.unwrap_or_else(|| "signal".into()),
        resource_dir: dir.to_path_buf(),
        source,
        prefix: pyenv::prefix_of(&program),
        needs_ipykernel: false,
    })
}

/// All kernels for a notebook in `cwd`, best match first.
pub fn discover(cwd: &Path) -> Vec<KernelSpec> {
    let envs = pyenv::find(cwd);
    let mut specs: Vec<KernelSpec> = Vec::new();
    let of = |origin| {
        envs.iter()
            .filter(move |e| e.origin == origin)
            .map(KernelSpec::for_env)
    };
    specs.extend(of(Origin::Project));
    specs.extend(of(Origin::Active));
    for (dir, source) in data_dirs(&envs) {
        let mut entries: Vec<PathBuf> = std::fs::read_dir(dir.join("kernels"))
            .into_iter()
            .flatten()
            .flatten()
            .map(|e| e.path())
            .collect();
        entries.sort();
        for spec in entries.iter().filter_map(|e| load_spec(e, source)) {
            // an environment's own "python3" is the environment itself
            let known = specs.iter().any(|s| {
                s.name == spec.name
                    || spec.name == "python3" && s.prefix.is_some() && s.prefix == spec.prefix
            });
            if !known {
                specs.push(spec);
            }
        }
    }
    // A Python that has ipykernel but no kernelspec, the case for `apt install`.
    if !specs.iter().any(|s| s.name == "python3")
        && let Some(python) = pyenv::on_path()
        && !specs.iter().any(|s| Path::new(&s.argv[0]) == python)
        && pyenv::base_has_ipykernel(&python)
    {
        let label = "Python 3 (ipykernel)".into();
        specs.push(KernelSpec::for_python(
            "python3".into(),
            label,
            &python,
            "path",
        ));
    }
    // The environment lazy-uraynus prepared itself (see env.rs).
    let managed = super::env::managed_dir();
    if let Some(python) = pyenv::python_in(&managed)
        && pyenv::has_ipykernel(&managed)
    {
        let label = "Python (lazy-uraynus)".into();
        specs.push(KernelSpec::for_python(
            "lazy-uraynus".into(),
            label,
            &python,
            "managed",
        ));
    }
    specs.extend(of(Origin::Other));
    specs
}

/// The kernel picked by hand, if it is still there.
pub fn by_name(specs: &[KernelSpec], name: Option<&str>) -> Option<KernelSpec> {
    specs
        .iter()
        .find(|s| Some(s.name.as_str()) == name)
        .cloned()
}

/// Pick a kernel for a notebook that asks for `wanted` (its kernelspec name) in `language`.
///
/// A notebook names the kernel of the machine it was made on. That name counts when it is
/// installed here or is the name of an environment here; "python3" only means "Python".
/// Then a Python notebook gets the best environment for where it is. With `can_install`,
/// a venv without ipykernel is fine too: it will get it.
pub fn choose(
    specs: &[KernelSpec],
    wanted: Option<&str>,
    language: &str,
    can_install: bool,
) -> Option<KernelSpec> {
    let usable = |s: &&KernelSpec| {
        !s.needs_ipykernel || can_install && s.prefix.as_deref().is_some_and(pyenv::is_venv)
    };
    let wanted = wanted.unwrap_or("").to_lowercase();
    let generic = matches!(wanted.as_str(), "" | "python" | "python3");
    let env_name = wanted
        .strip_prefix("conda-env-")
        .and_then(|w| w.strip_suffix("-py"))
        .unwrap_or(&wanted);
    let named = |s: &&KernelSpec| {
        let env = s.prefix.as_deref().and_then(Path::file_name);
        s.name == wanted || s.is_env() && env.is_some_and(|n| n.eq_ignore_ascii_case(env_name))
    };
    let by_name = specs.iter().find(|s| !generic && usable(s) && named(s));
    let by_language = || {
        specs
            .iter()
            .find(|s| s.language.eq_ignore_ascii_case(language) && s.source != "other" && usable(s))
    };
    by_name.or_else(by_language).cloned()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn spec(name: &str, language: &str, source: &'static str) -> KernelSpec {
        KernelSpec {
            name: name.into(),
            language: language.into(),
            source,
            prefix: name.strip_prefix("env:").map(PathBuf::from),
            ..Default::default()
        }
    }

    fn chosen(specs: &[KernelSpec], wanted: &str, language: &str) -> Option<String> {
        choose(specs, Some(wanted), language, false).map(|s| s.name)
    }

    #[test]
    fn choices() {
        let specs = vec![
            spec("env:/x/.venv", "python", "project"),
            spec("python3", "python", "user"),
            spec("my-llm", "python", "user"),
            spec("julia-1.10", "julia", "user"),
            spec("env:/conda/envs/rl", "python", "other"),
        ];
        // "python3" is any Python: the project's own is best
        assert_eq!(
            chosen(&specs, "python3", "python").as_deref(),
            Some("env:/x/.venv")
        );
        assert_eq!(
            chosen(&specs, "my-llm", "python").as_deref(),
            Some("my-llm")
        );
        // the names Jupyter gives conda environments
        assert_eq!(
            chosen(&specs, "conda-env-rl-py", "python").as_deref(),
            Some("env:/conda/envs/rl")
        );
        // a kernel from another machine
        assert_eq!(
            chosen(&specs, "julia-1.9", "julia").as_deref(),
            Some("julia-1.10")
        );
        // never run a notebook in the wrong language
        assert_eq!(chosen(&specs, "ir", "R"), None);
        // an unrelated environment is never picked by itself
        assert_eq!(chosen(&specs[4..], "python3", "python"), None);
    }

    #[test]
    fn a_project_without_ipykernel_waits_for_the_install() {
        let dir = std::env::temp_dir().join(format!("uraynus-{}", uuid::Uuid::new_v4()));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("pyvenv.cfg"), "").unwrap();
        let mut project = spec(&format!("env:{}", dir.display()), "python", "project");
        project.needs_ipykernel = true;
        let specs = vec![project.clone(), spec("python3", "python", "user")];
        let pick = |install| choose(&specs, Some("python3"), "python", install).unwrap();
        assert_eq!(pick(true).name, project.name);
        assert_eq!(pick(false).name, "python3");
    }
}
