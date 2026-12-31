//! Finding Python environments the way each tool lays them out on disk. Only files are
//! looked at, no Python or tool is started, so this is fast enough for opening a notebook.

use std::ffi::OsStr;
use std::path::{Path, PathBuf};

/// Why we know about an environment, in order of preference.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Origin {
    /// belongs to the notebook's project
    Project,
    /// activated in the shell Neovim was started from, or the home directory's own
    Active,
    /// just exists on this machine: offered in the kernel menu, never picked by itself
    Other,
}

#[derive(Debug, Clone)]
pub struct PyEnv {
    pub prefix: PathBuf,
    pub python: PathBuf,
    pub origin: Origin,
    /// what the user calls it: the project's folder, or the environment's own name
    pub name: String,
    pub has_ipykernel: bool,
}

impl PyEnv {
    fn new(prefix: PathBuf, origin: Origin) -> Option<Self> {
        let python = python_in(&prefix)?;
        Some(PyEnv {
            name: env_name(&prefix),
            has_ipykernel: has_ipykernel(&prefix),
            python,
            origin,
            prefix,
        })
    }

    /// "Python 3.12 · llm-course"
    pub fn label(&self) -> String {
        let version = python_version(&self.prefix).map(|v| format!(" {v}"));
        format!("Python{} · {}", version.unwrap_or_default(), self.name)
    }
}

/// A venv, which pip can install into without surprises (a conda env is not one).
pub fn is_venv(prefix: &Path) -> bool {
    prefix.join("pyvenv.cfg").is_file()
}

pub fn is_conda(prefix: &Path) -> bool {
    prefix.join("conda-meta").is_dir()
}

/// The interpreter of an environment. A venv whose base Python is gone has none.
pub fn python_in(prefix: &Path) -> Option<PathBuf> {
    let candidates = if cfg!(windows) {
        [
            prefix.join("Scripts").join("python.exe"),
            prefix.join("python.exe"),
        ]
    } else {
        [prefix.join("bin/python3"), prefix.join("bin/python")]
    };
    candidates.into_iter().find(|p| p.is_file())
}

/// The environment an interpreter belongs to, if it is one (not a system Python).
pub fn prefix_of(python: &Path) -> Option<PathBuf> {
    let bin = python.parent()?;
    [Some(bin), bin.parent()]
        .into_iter()
        .flatten()
        .find(|dir| is_venv(dir) || is_conda(dir))
        .map(Path::to_path_buf)
}

/// This machine's own Python: the one on PATH, on Windows also one that isn't there. A
/// pyenv shim is only a script that picks one: skip it.
pub fn on_path() -> Option<PathBuf> {
    let path = std::env::var_os("PATH")?;
    let mut dirs = std::env::split_paths(&path).filter(|dir| !dir.ends_with("shims"));
    if cfg!(windows) {
        let (apps, dirs): (Vec<_>, Vec<_>) = dirs.partition(|dir| dir.ends_with("WindowsApps"));
        return dirs
            .into_iter()
            .chain(windows_installs())
            .chain(
                apps.into_iter()
                    .filter(|dir| !store_pythons(dir).is_empty()),
            )
            .map(|dir| dir.join("python.exe"))
            .find(|p| p.is_file());
    }
    dirs.find_map(|dir| {
        let named = |name| Some(dir.join(name)).filter(|p| p.is_file());
        named("python3").or_else(|| named("python"))
    })
}

/// Where the installers from python.org put Python, newest first. They leave PATH alone
/// unless a box is ticked.
fn windows_installs() -> Vec<PathBuf> {
    let programs = env_path("ProgramFiles");
    let local = dirs::data_local_dir();
    let mut found: Vec<PathBuf> = [
        local.as_ref().map(|d| d.join("Programs").join("Python")),
        local.map(|d| d.join("Python")),
        programs,
    ]
    .iter()
    .flatten()
    .flat_map(|d| subdirs(d))
    .filter(|d| minor_version(&file_name(d)).is_some())
    .collect();
    found.sort_by_key(|d| std::cmp::Reverse(minor_version(&file_name(d))));
    found
}

/// 13 for `Python313`, `python313.dll` and `pythoncore-3.13-64`.
fn minor_version(name: &str) -> Option<u32> {
    let name = name.to_lowercase();
    let rest = name.strip_prefix("python")?;
    let rest = rest.strip_prefix("core-").unwrap_or(rest);
    let rest = rest.strip_prefix('3')?.trim_start_matches('.');
    let end = rest.find(|c: char| !c.is_ascii_digit());
    rest[..end.unwrap_or(rest.len())].parse().ok()
}

/// The Pythons from the Microsoft Store, which have a folder next to their `python.exe`.
/// Without one, that program only opens the Store.
fn store_pythons(apps: &Path) -> Vec<String> {
    let names = subdirs(apps).into_iter().map(|d| file_name(&d));
    names
        .filter(|n| n.starts_with("PythonSoftwareFoundation."))
        .collect()
}

fn env_name(prefix: &Path) -> String {
    const GENERIC: &[&str] = &["venv", "env", "default", "conda"];
    let name = |p: &Path| {
        p.file_name()
            .map(|n| n.to_string_lossy().trim_start_matches('.').to_string())
            .unwrap_or_default()
    };
    // `.venv`, `.pixi/envs/default`, …: the project's folder says more
    prefix
        .ancestors()
        .map(name)
        .find(|n| !GENERIC.contains(&n.as_str()) && n != "envs" && n != "pixi")
        .filter(|n| !n.is_empty())
        .unwrap_or_else(|| name(prefix))
}

/// The `lib/python3.*` folders of an environment (one, normally).
fn lib_dirs(prefix: &Path) -> Vec<PathBuf> {
    if cfg!(windows) {
        return vec![prefix.join("Lib")];
    }
    subdirs(&prefix.join("lib"))
        .into_iter()
        .filter(|d| file_name(d).starts_with("python3"))
        .collect()
}

fn python_version(prefix: &Path) -> Option<String> {
    let config = std::fs::read_to_string(prefix.join("pyvenv.cfg")).unwrap_or_default();
    let from_config = config.lines().find_map(|l| {
        let (key, value) = l.split_once('=')?;
        let version = value.trim();
        key.trim().starts_with("version").then(|| {
            let mut parts = version.split('.');
            format!(
                "{}.{}",
                parts.next().unwrap_or(""),
                parts.next().unwrap_or("")
            )
        })
    });
    from_config.or_else(|| {
        lib_dirs(prefix)
            .iter()
            .find_map(|d| file_name(d).strip_prefix("python").map(String::from))
            .filter(|v| v.contains('.'))
    })
}

/// Is ipykernel importable by the Python of this environment?
pub fn has_ipykernel(prefix: &Path) -> bool {
    let installed = |packages: PathBuf| packages.join("ipykernel").is_dir();
    if lib_dirs(prefix)
        .into_iter()
        .any(|lib| installed(lib.join("site-packages")))
    {
        return true;
    }
    let config = std::fs::read_to_string(prefix.join("pyvenv.cfg")).unwrap_or_default();
    let setting = |key: &str| {
        config.lines().find_map(|l| {
            let (k, v) = l.split_once('=')?;
            (k.trim() == key).then(|| v.trim())
        })
    };
    // a venv made with --system-site-packages also sees its base Python's packages
    setting("include-system-site-packages") == Some("true")
        && setting("home").is_some_and(|dir| {
            let python = if cfg!(windows) {
                "python.exe"
            } else {
                "python3"
            };
            base_has_ipykernel(&Path::new(dir).join(python))
        })
}

/// The folder a system Python is installed in: `/usr` for `/usr/bin/python3`, but
/// `C:\Python312` for `C:\Python312\python.exe`.
pub fn base_prefix(python: &Path) -> Option<&Path> {
    let dir = python.parent()?;
    if cfg!(windows) {
        Some(dir)
    } else {
        dir.parent()
    }
}

/// The same for a system Python, which has more places to look in.
pub fn base_has_ipykernel(python: &Path) -> bool {
    let real = real_path(python);
    let prefixes = [python, &real].map(base_prefix);
    let mut libs: Vec<PathBuf> = prefixes
        .into_iter()
        .flatten()
        .flat_map(|prefix| {
            let mut libs = lib_dirs(prefix);
            libs.push(prefix.join("lib/python3")); // Debian
            libs
        })
        .collect();
    libs.extend(user_libs(&real));
    libs.iter().any(|lib| {
        ["site-packages", "dist-packages"]
            .iter()
            .any(|p| lib.join(p).join("ipykernel").is_dir())
    })
}

/// Where `pip install --user` puts packages for this Python. pip does that by itself when it
/// may not write to the Python's own folder.
fn user_libs(python: &Path) -> Vec<PathBuf> {
    if cfg!(windows) {
        let dir = python.parent().unwrap_or(python);
        let roaming = dirs::config_dir().map(|d| d.join("Python"));
        let of_version = files(dir)
            .iter()
            .filter(|f| f.extension() == Some(OsStr::new("dll")))
            .find_map(|dll| minor_version(&file_name(dll)))
            .and_then(|minor| Some(roaming?.join(format!("Python3{minor}"))));
        let store = store_pythons(dir).into_iter().flat_map(|app| {
            let packages = dirs::data_local_dir().unwrap_or_default().join("Packages");
            subdirs(&packages.join(app).join("LocalCache").join("local-packages"))
        });
        return of_version.into_iter().chain(store).collect();
    }
    let (Some(home), name) = (dirs::home_dir(), file_name(python)) else {
        return Vec::new();
    };
    if cfg!(target_os = "macos") {
        let version = name.trim_start_matches("python");
        return vec![home.join("Library/Python").join(version).join("lib/python")];
    }
    vec![home.join(".local/lib").join(name)]
}

/// Where a path leads once every link is followed. Windows answers with `\\?\C:\…`, which not
/// every program understands.
pub fn real_path(path: &Path) -> PathBuf {
    let Ok(real) = std::fs::canonicalize(path) else {
        return path.to_path_buf();
    };
    match real.to_str().and_then(|p| p.strip_prefix(r"\\?\")) {
        Some(plain) if !plain.starts_with("UNC") => PathBuf::from(plain),
        _ => real,
    }
}

fn file_name(p: &Path) -> String {
    p.file_name()
        .unwrap_or_default()
        .to_string_lossy()
        .into_owned()
}

fn files(dir: &Path) -> Vec<PathBuf> {
    let entries = std::fs::read_dir(dir).into_iter().flatten().flatten();
    let mut found: Vec<PathBuf> = entries.map(|e| e.path()).collect();
    found.sort();
    found
}

fn subdirs(dir: &Path) -> Vec<PathBuf> {
    let mut found = files(dir);
    found.retain(|p| p.is_dir());
    found
}

fn env_path(name: &str) -> Option<PathBuf> {
    std::env::var_os(name)
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
}

/// Every environment worth knowing about for a notebook in `cwd`, best first.
pub fn find(cwd: &Path) -> Vec<PyEnv> {
    let home = dirs::home_dir();
    let mut found: Vec<PyEnv> = Vec::new();
    let mut add = |prefix: PathBuf, origin| {
        if !found.iter().any(|e| e.prefix == prefix) {
            found.extend(PyEnv::new(prefix, origin));
        }
    };
    // A `~/.venv` is nobody's project: stop below the home directory.
    for dir in cwd
        .ancestors()
        .take_while(|d| Some(*d) != home.as_deref() && d.parent().is_some())
    {
        for prefix in project_envs(dir) {
            add(prefix, Origin::Project);
        }
    }
    for var in ["VIRTUAL_ENV", "CONDA_PREFIX"] {
        if let Some(prefix) = env_path(var) {
            add(prefix, Origin::Active);
        }
    }
    if let Some(prefix) = on_path().and_then(|python| prefix_of(&python)) {
        add(prefix, Origin::Active);
    }
    for prefix in home.iter().flat_map(|home| project_envs(home)) {
        add(prefix, Origin::Active);
    }
    for prefix in home.iter().flat_map(|home| elsewhere(home)) {
        add(prefix, Origin::Other);
    }
    found
}

/// A project venv whose Python was removed or upgraded away.
pub fn broken_venv(cwd: &Path) -> Option<PathBuf> {
    cwd.ancestors()
        .flat_map(|dir| [".venv", "venv"].map(|name| dir.join(name)))
        .find(|prefix| is_venv(prefix) && python_in(prefix).is_none())
}

/// Environments of the project in `dir`.
fn project_envs(dir: &Path) -> Vec<PathBuf> {
    let mut envs = Vec::new();
    if let Some(custom) = env_path("UV_PROJECT_ENVIRONMENT")
        && dir.join("pyproject.toml").is_file()
    {
        envs.push(dir.join(custom));
    }
    for name in [".venv", "venv", ".env", "env", ".conda"] {
        let prefix = dir.join(name);
        if is_venv(&prefix) || is_conda(&prefix) {
            envs.push(prefix);
        }
    }
    let pixi = dir.join(".pixi").join("envs");
    envs.push(pixi.join("default"));
    envs.extend(subdirs(&pixi));
    envs.extend(poetry_envs(dir));
    envs.extend(pipenv_env(dir));
    envs.extend(pyenv_env(dir));
    envs.extend(conda_env_of(dir));
    envs
}

/// Poetry keeps `<name>-<hash of the project's path>-py3.12` in its cache.
fn poetry_envs(dir: &Path) -> Vec<PathBuf> {
    let project = std::fs::read_to_string(dir.join("pyproject.toml")).unwrap_or_default();
    if !project.contains("[tool.poetry") && !dir.join("poetry.lock").is_file() {
        return Vec::new();
    }
    let store = env_path("POETRY_VIRTUALENVS_PATH").or_else(|| {
        let cache = env_path("POETRY_CACHE_DIR").or_else(|| {
            let cache = dirs::cache_dir()?.join("pypoetry");
            Some(if cfg!(windows) {
                cache.join("Cache")
            } else {
                cache
            })
        })?;
        Some(cache.join("virtualenvs"))
    });
    let mark = format!("-{}-py", poetry_hash(dir));
    store
        .iter()
        .flat_map(|s| subdirs(s))
        .filter(|p| file_name(p).contains(&mark))
        .collect()
}

fn poetry_hash(dir: &Path) -> String {
    use base64::Engine;
    use sha2::Digest;
    let real = real_path(dir);
    let path = real.to_string_lossy();
    let path = if cfg!(windows) {
        path.to_lowercase()
    } else {
        path.into_owned()
    };
    let digest = sha2::Sha256::digest(path.as_bytes());
    base64::engine::general_purpose::URL_SAFE.encode(digest)[..8].to_string()
}

fn virtualenvs_home() -> Option<PathBuf> {
    env_path("WORKON_HOME").or_else(|| Some(dirs::home_dir()?.join(".virtualenvs")))
}

/// Pipenv notes the project's path in a `.project` file inside the environment.
fn pipenv_env(dir: &Path) -> Option<PathBuf> {
    if !dir.join("Pipfile").is_file() {
        return None;
    }
    [
        env_path("WORKON_HOME"),
        dirs::data_local_dir().map(|d| d.join("virtualenvs")),
        dirs::home_dir().map(|d| d.join(".local/share/virtualenvs")),
    ]
    .into_iter()
    .flatten()
    .flat_map(|store| subdirs(&store))
    .find(|env| {
        std::fs::read_to_string(env.join(".project")).is_ok_and(|p| Path::new(p.trim()) == dir)
    })
}

fn pyenv_root() -> Option<PathBuf> {
    env_path("PYENV_ROOT").or_else(|| Some(dirs::home_dir()?.join(".pyenv")))
}

/// `.python-version` names a pyenv virtualenv (or a plain pyenv Python).
fn pyenv_env(dir: &Path) -> Option<PathBuf> {
    let text = std::fs::read_to_string(dir.join(".python-version")).ok()?;
    let name = text.lines().next()?.trim();
    if name.is_empty() || Path::new(name).file_name() != Some(OsStr::new(name)) {
        return None;
    }
    Some(pyenv_root()?.join("versions").join(name))
}

/// `environment.yml` names the project's conda environment.
fn conda_env_of(dir: &Path) -> Option<PathBuf> {
    let text = ["environment.yml", "environment.yaml"]
        .iter()
        .find_map(|f| std::fs::read_to_string(dir.join(f)).ok())?;
    let name = text.lines().find_map(|l| l.strip_prefix("name:"))?;
    let name = name.trim().trim_matches(['"', '\'']);
    conda_envs(&dirs::home_dir()?)
        .into_iter()
        .find(|p| file_name(p) == name)
}

/// conda, mamba and micromamba list every environment they make in one file.
fn conda_envs(home: &Path) -> Vec<PathBuf> {
    std::fs::read_to_string(home.join(".conda/environments.txt"))
        .unwrap_or_default()
        .lines()
        .map(|l| PathBuf::from(l.trim()))
        .filter(|p| is_conda(p))
        .collect()
}

fn elsewhere(home: &Path) -> Vec<PathBuf> {
    let mut envs = conda_envs(home);
    for store in [
        virtualenvs_home(),
        pyenv_root().map(|r| r.join("versions")),
        Some(home.to_path_buf()),
    ]
    .into_iter()
    .flatten()
    {
        envs.extend(subdirs(&store).into_iter().filter(|p| is_venv(p)));
    }
    envs
}

#[cfg(test)]
mod version_tests {
    #[test]
    fn versions_in_names() {
        let versions = [
            ("Python313", Some(13)),
            ("Python39-32", Some(9)),
            ("pythoncore-3.14-64", Some(14)),
            ("python312.dll", Some(12)),
            ("python3.dll", None),
            ("Launcher", None),
        ];
        for (name, minor) in versions {
            assert_eq!(super::minor_version(name), minor, "{name}");
        }
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;

    fn fake_env(prefix: &Path, marker: &str, ipykernel: bool) {
        std::fs::create_dir_all(prefix.join("bin")).unwrap();
        std::fs::write(prefix.join("bin/python3"), "").unwrap();
        std::fs::create_dir_all(prefix.join("lib/python3.12/site-packages")).unwrap();
        if marker == "venv" {
            std::fs::write(prefix.join("pyvenv.cfg"), "version = 3.12.4\n").unwrap();
        } else {
            std::fs::create_dir_all(prefix.join("conda-meta")).unwrap();
        }
        if ipykernel {
            std::fs::create_dir_all(prefix.join("lib/python3.12/site-packages/ipykernel")).unwrap();
        }
    }

    fn project(tag: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!(
            "uraynus pyenv {tag} {}",
            uuid::Uuid::new_v4().simple()
        ));
        std::fs::create_dir_all(dir.join("notebooks")).unwrap();
        dir
    }

    fn first(dir: &Path) -> PyEnv {
        find(&dir.join("notebooks")).into_iter().next().unwrap()
    }

    #[test]
    fn finds_a_venv_above_the_notebook() {
        let dir = project("venv");
        fake_env(&dir.join(".venv"), "venv", true);
        let env = first(&dir);
        assert_eq!(env.prefix, dir.join(".venv"));
        assert_eq!(env.origin, Origin::Project);
        assert!(env.has_ipykernel && is_venv(&env.prefix));
        assert_eq!(env.label(), format!("Python 3.12 · {}", file_name(&dir)));
    }

    #[test]
    fn finds_pixi() {
        let dir = project("pixi");
        fake_env(&dir.join(".pixi/envs/default"), "conda", false);
        let env = first(&dir);
        assert_eq!(env.prefix, dir.join(".pixi/envs/default"));
        assert!(!env.has_ipykernel && !is_venv(&env.prefix));
        assert_eq!(env.name, file_name(&dir));
    }

    #[test]
    fn a_venv_with_a_deleted_python_is_no_environment() {
        let dir = project("broken");
        fake_env(&dir.join(".venv"), "venv", true);
        std::fs::remove_file(dir.join(".venv/bin/python3")).unwrap();
        std::os::unix::fs::symlink("/nowhere/python3", dir.join(".venv/bin/python3")).unwrap();
        assert!(!find(&dir).iter().any(|e| e.prefix == dir.join(".venv")));
    }

    #[test]
    fn poetry_hash_is_poetrys() {
        // base64.urlsafe_b64encode(sha256(b"/nonexistent/demo").digest())[:8]
        assert_eq!(poetry_hash(Path::new("/nonexistent/demo")), "CG2borzv");
    }
}
