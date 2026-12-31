//! Remembers which kernel the user picked for which notebook. Not in the notebook: the
//! environments of this machine mean nothing on another one.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

type Picks = BTreeMap<PathBuf, String>;

fn file() -> Option<PathBuf> {
    let dir = dirs::state_dir().or_else(dirs::data_local_dir)?;
    Some(dir.join("lazy-uraynus").join("kernels.json"))
}

fn load(file: &Path) -> Picks {
    let text = std::fs::read(file).unwrap_or_default();
    serde_json::from_slice(&text).unwrap_or_default()
}

pub fn get(notebook: &Path) -> Option<String> {
    load(&file()?).remove(notebook)
}

/// Best effort: a pick that can't be saved still holds for this session.
pub fn set(notebook: &Path, kernel: &str) {
    if let Some(file) = file() {
        let _ = save(&file, notebook, kernel);
    }
}

fn save(file: &Path, notebook: &Path, kernel: &str) -> std::io::Result<()> {
    let mut picks = load(file);
    picks.retain(|path, _| path.exists());
    picks.insert(notebook.to_path_buf(), kernel.to_string());
    if let Some(dir) = file.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let new = file.with_extension(format!("{}.tmp", std::process::id()));
    std::fs::write(&new, serde_json::to_vec_pretty(&picks)?)?;
    std::fs::rename(new, file)
}
