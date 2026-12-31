//! Crash recovery: while a notebook has unsaved changes, a copy of it (outputs included)
//! is kept in `<state dir>/lazy-uraynus/recovery/`. Saving or closing the notebook
//! removes the copy; one that is still there on the next open is offered to the user.
//!
//! Next to it lies a lock file, held as long as the notebook is open, which also tells
//! whether another Neovim is editing the same file.

use crate::notebook::{Marker, Notebook, write_private};
use anyhow::{Context, Result};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::fs::{self, File, TryLockError};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// The shortest time between two copies. Big notebooks wait longer: copying never takes
/// more than a few percent of the engine's time.
const PAUSE: Duration = Duration::from_secs(2);
const PAUSE_PER_COST: u32 = 30;

/// Copies nobody asked for in this time are thrown away.
const MAX_AGE: Duration = Duration::from_secs(90 * 24 * 3600);

pub struct Recovery {
    /// Where our copy goes; `None` when there is no usable state directory.
    file: Option<PathBuf>,
    lock: Option<File>,
    /// Another process has this notebook open: its pid, or 0 when unknown.
    other: Option<u32>,
    /// Buffer text newer than the notebook model, and whether it still has to be copied.
    draft: Option<(Vec<String>, Vec<Marker>)>,
    draft_is_new: bool,
    /// The notebook revision that is on disk, here or in the notebook itself.
    kept: u64,
    last: Instant,
    cost: Duration,
    /// Off once the user has thrown the changes away, until there are new ones.
    active: bool,
    /// The changes found on open are in the notebook now.
    restored: bool,
}

pub fn dir() -> Option<PathBuf> {
    let base = dirs::state_dir().or_else(dirs::data_local_dir)?;
    Some(base.join("lazy-uraynus").join("recovery"))
}

impl Recovery {
    pub fn start(dir: Option<&Path>, notebook: &Path) -> Self {
        let mut r = Recovery {
            file: None,
            lock: None,
            other: None,
            draft: None,
            draft_is_new: false,
            kept: 0,
            last: Instant::now(),
            cost: Duration::ZERO,
            active: false,
            restored: false,
        };
        let Some(dir) = dir else {
            return r;
        };
        if make_private_dir(dir).is_err() {
            return r;
        }
        // The first Neovim to open a notebook gets the first name, a second one the next.
        for n in 1..10 {
            let file = dir.join(file_name(notebook, n));
            let lock_file = file.with_extension("lock");
            let mut opts = File::options();
            opts.read(true).write(true).create(true).truncate(false);
            let Ok(mut lock) = opts.open(&lock_file) else {
                return r;
            };
            match lock.try_lock() {
                Err(TryLockError::WouldBlock) => {
                    let mut pid = String::new();
                    let _ = lock.read_to_string(&mut pid);
                    r.other.get_or_insert(pid.trim().parse().unwrap_or(0));
                    continue;
                }
                Err(TryLockError::Error(_)) => {} // a file system without locks
                Ok(()) => {
                    let _ = lock.set_len(0);
                    let _ = write!(lock, "{}", std::process::id());
                    r.lock = Some(lock);
                }
            }
            // a copy that is still here was left by a crash: new ones must not replace it
            let _ = fs::rename(&file, found_file(&file));
            r.file = Some(file);
            return r;
        }
        r
    }

    /// Another process that has the notebook open.
    pub fn other(&self) -> Option<u32> {
        self.other
    }

    /// Unsaved changes left behind by a crash, if they differ from the file.
    pub fn find(&self, nb: &Notebook, comment: &str) -> Option<Value> {
        let found = found_file(self.file.as_ref()?);
        let modified = fs::metadata(&found).ok()?.modified().ok()?;
        let copy = Notebook::load(&found).ok()?;
        if copy.same_cells(nb) {
            self.forget_found();
            return None;
        }
        let saved_since = fs::metadata(&nb.path)
            .and_then(|m| m.modified())
            .is_ok_and(|t| t > modified);
        Some(json!({
            "path": found,
            "time": modified.duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs()),
            "saved_since": saved_since,
            "lines": copy.to_buffer(comment).0,
        }))
    }

    /// Put the changes found on open back into the notebook. Their copy stays until the
    /// notebook is saved.
    pub fn restore(&mut self, nb: &mut Notebook) -> Result<()> {
        let file = self.file.as_ref().context("there is no recovery folder")?;
        nb.restore(Notebook::load(&found_file(file)).context("nothing to recover")?);
        self.active = true;
        self.restored = true;
        Ok(())
    }

    /// The user's answer to `find`: no.
    pub fn forget_found(&self) {
        if let Some(file) = &self.file {
            let _ = fs::remove_file(found_file(file));
        }
    }

    /// The buffer's current text, sent while the user types. It doesn't touch the
    /// notebook itself.
    pub fn draft(&mut self, lines: Vec<String>, markers: Vec<Marker>) {
        self.draft = Some((lines, markers));
        self.draft_is_new = true;
        self.active = true;
    }

    /// The notebook itself has the current text now.
    pub fn synced(&mut self) {
        self.draft = None;
        self.draft_is_new = false;
        self.active = true;
    }

    /// Everything is in the notebook file.
    pub fn saved(&mut self, nb: &Notebook) {
        self.drop_changes(nb);
        self.active = true;
        if self.restored {
            self.forget_found();
        }
    }

    /// The user closed the notebook, or reloaded it, without saving.
    pub fn drop_changes(&mut self, nb: &Notebook) {
        self.draft = None;
        self.draft_is_new = false;
        self.kept = nb.revision;
        self.active = false;
        if let Some(file) = &self.file {
            let _ = fs::remove_file(file);
        }
    }

    /// Called every now and then: copies the notebook if it changed.
    pub fn tick(&mut self, nb: &Notebook, comment: &str) {
        if self.last.elapsed() >= PAUSE.max(self.cost * PAUSE_PER_COST) {
            self.keep(nb, comment);
        }
    }

    /// Copy the notebook now if it changed.
    pub fn keep(&mut self, nb: &Notebook, comment: &str) {
        let Some(file) = &self.file else {
            return;
        };
        if !self.active || (!self.draft_is_new && self.kept == nb.revision) {
            return;
        }
        let start = Instant::now();
        let text = match &self.draft {
            Some((lines, markers)) => {
                let mut copy = nb.clone();
                copy.apply_buffer(lines, markers, comment);
                copy.to_string()
            }
            None => nb.to_string(),
        };
        if let Ok(text) = text {
            // best effort: a full disk must not get in the way of working
            let _ = write_private(file, text.as_bytes());
        }
        self.kept = nb.revision;
        self.draft_is_new = false;
        self.last = Instant::now();
        self.cost = start.elapsed();
    }
}

impl Drop for Recovery {
    fn drop(&mut self) {
        if let (Some(lock), Some(file)) = (self.lock.take(), &self.file) {
            drop(lock);
            let _ = fs::remove_file(file.with_extension("lock"));
        }
    }
}

/// Throw away what is too old to matter.
pub fn clean_up(dir: &Path) {
    for entry in fs::read_dir(dir).into_iter().flatten().flatten() {
        let old = entry
            .metadata()
            .and_then(|m| m.modified())
            .is_ok_and(|t| SystemTime::now().duration_since(t).unwrap_or_default() > MAX_AGE);
        if old {
            let _ = fs::remove_file(entry.path());
        }
    }
}

fn found_file(file: &Path) -> PathBuf {
    file.with_extension("found.ipynb")
}

/// `analysis-1f0c93ab52d1.ipynb`: readable, and unique for the notebook's real path.
fn file_name(notebook: &Path, n: u32) -> String {
    let real = fs::canonicalize(notebook).unwrap_or_else(|_| {
        let dir = notebook.parent().and_then(|d| fs::canonicalize(d).ok());
        match (dir, notebook.file_name()) {
            (Some(dir), Some(name)) => dir.join(name),
            _ => notebook.to_path_buf(),
        }
    });
    let hash = hex::encode(Sha256::digest(real.to_string_lossy().as_bytes()));
    let stem = real.file_stem().unwrap_or_default().to_string_lossy();
    let stem: String = stem
        .chars()
        .map(|c| if c.is_alphanumeric() { c } else { '_' })
        .take(40)
        .collect();
    let nth = if n > 1 {
        format!("-{n}")
    } else {
        String::new()
    };
    format!("{stem}-{}{nth}.ipynb", &hash[..12])
}

fn make_private_dir(dir: &Path) -> std::io::Result<()> {
    let mut b = fs::DirBuilder::new();
    b.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut b, 0o700);
    b.create(dir)
}
