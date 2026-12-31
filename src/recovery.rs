//! Crash recovery: while a notebook has unsaved changes, a copy of it (outputs included)
//! is kept in `<state dir>/lazy-uraynus/recovery/`. Saving or closing the notebook
//! removes the copy; one that is still there on the next open is offered to the user.
//!
//! Next to it lies a lock file, held as long as the notebook is open, which also tells
//! whether another Neovim is editing the same file.

use crate::notebook::{Marker, Notebook, write_private};
use anyhow::Result;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::fs::{self, File, TryLockError};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

/// The shortest time between two copies. Big notebooks wait longer: copying never takes
/// more than a few percent of the engine's time.
const PAUSE: Duration = Duration::from_secs(2);
const PAUSE_PER_COST: u32 = 30;

/// Copies nobody asked for in this time are thrown away.
const MAX_AGE: Duration = Duration::from_secs(90 * 24 * 3600);

/// The buffer's lines and markers.
type Draft = (Vec<String>, Vec<Marker>);

/// Keeps a copy that is being written from outliving a save.
#[derive(Default)]
struct Gate {
    /// Goes up when the copies made so far are of no use any more.
    round: u64,
    /// How long the last copy took to write.
    cost: Duration,
}

pub struct Recovery {
    /// Where our copy goes; `None` when there is no usable state directory.
    file: Option<PathBuf>,
    lock: Option<File>,
    /// Another process has this notebook open: its pid, or 0 when unknown.
    other: Option<u32>,
    /// Buffer text newer than the notebook model, and whether it still has to be copied.
    draft: Option<Draft>,
    draft_is_new: bool,
    /// The notebook revision that is on disk, here or in the notebook itself.
    kept: u64,
    last: Instant,
    gate: Arc<Mutex<Gate>>,
    /// Off once the user has thrown the changes away, until there are new ones.
    active: bool,
    /// The changes found on open are in the notebook now.
    restored: bool,
}

fn enter(gate: &Mutex<Gate>) -> MutexGuard<'_, Gate> {
    gate.lock().unwrap_or_else(PoisonError::into_inner)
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
            gate: Arc::default(),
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

    /// Put the changes found on open, if any, back into the notebook. Their copy stays
    /// until the notebook is saved.
    pub fn restore(&mut self, nb: &mut Notebook) -> Result<()> {
        let found = self.file.as_deref().map(found_file);
        if let Some(found) = found.filter(|f| f.exists()) {
            nb.restore(Notebook::load(&found)?);
            self.active = true;
            self.restored = true;
        }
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
        let mut gate = enter(&self.gate);
        gate.round += 1;
        if let Some(file) = &self.file {
            let _ = fs::remove_file(file);
        }
    }

    /// Called every now and then: what to copy, if the notebook changed.
    pub fn due(&mut self, nb: &Notebook, comment: &str) -> Option<Copy> {
        let cost = enter(&self.gate).cost;
        let waited = self.last.elapsed() >= PAUSE.max(cost * PAUSE_PER_COST);
        waited.then(|| self.copy(nb, comment)).flatten()
    }

    /// Copy the notebook now if it changed.
    pub fn keep(&mut self, nb: &Notebook, comment: &str) {
        if let Some(copy) = self.copy(nb, comment) {
            copy.write();
        }
    }

    fn copy(&mut self, nb: &Notebook, comment: &str) -> Option<Copy> {
        let file = self.file.clone()?;
        if !self.active || (!self.draft_is_new && self.kept == nb.revision) {
            return None;
        }
        self.kept = nb.revision;
        self.draft_is_new = false;
        self.last = Instant::now();
        Some(Copy {
            nb: nb.clone(),
            draft: self.draft.clone(),
            comment: comment.to_string(),
            file,
            round: enter(&self.gate).round,
            gate: self.gate.clone(),
        })
    }
}

/// A copy that is about to be written. That takes a moment for a big notebook, so it
/// happens while the engine goes on.
pub struct Copy {
    nb: Notebook,
    draft: Option<Draft>,
    comment: String,
    file: PathBuf,
    round: u64,
    gate: Arc<Mutex<Gate>>,
}

impl Copy {
    pub fn write(mut self) {
        let mut gate = enter(&self.gate);
        if gate.round != self.round {
            return; // saved or closed since
        }
        let start = Instant::now();
        if let Some((lines, markers)) = &self.draft {
            self.nb.apply_buffer(lines, markers, &self.comment);
        }
        if let Ok(text) = self.nb.to_copy() {
            // best effort: a full disk must not get in the way of working
            let _ = write_private(&self.file, text.as_bytes());
        }
        gate.cost = start.elapsed();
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

pub fn make_private_dir(dir: &Path) -> std::io::Result<()> {
    let mut b = fs::DirBuilder::new();
    b.recursive(true);
    #[cfg(unix)]
    std::os::unix::fs::DirBuilderExt::mode(&mut b, 0o700);
    b.create(dir)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A state folder and a notebook with one cell, in a folder of its own.
    struct Desk(PathBuf);
    impl Desk {
        fn new() -> Self {
            let d = std::env::temp_dir().join(format!("uraynus-rec-{}", uuid::Uuid::new_v4()));
            fs::create_dir_all(&d).unwrap();
            fs::write(
                d.join("a.ipynb"),
                r#"{"cells":[{"cell_type":"code","execution_count":null,"metadata":{},"outputs":[],"source":["x"]}],"metadata":{},"nbformat":4,"nbformat_minor":4}"#,
            )
            .unwrap();
            Desk(d)
        }
        fn open(&self) -> (Notebook, Recovery) {
            let path = self.0.join("a.ipynb");
            let nb = Notebook::load(&path).unwrap();
            let r = Recovery::start(Some(&self.0.join("state")), &path);
            (nb, r)
        }
        fn copies(&self) -> usize {
            fs::read_dir(self.0.join("state"))
                .unwrap()
                .filter(|e| e.as_ref().unwrap().path().extension().unwrap() == "ipynb")
                .count()
        }
    }
    impl Drop for Desk {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    fn typed(r: &mut Recovery, text: &str) {
        r.draft(vec!["# %%".into(), text.into()], vec![]);
    }

    #[test]
    fn a_crash_loses_nothing() {
        let d = Desk::new();
        let (nb, mut r) = d.open();
        assert_eq!(r.find(&nb, "#"), None);
        r.keep(&nb, "#");
        assert_eq!(d.copies(), 0); // nothing changed yet
        typed(&mut r, "y");
        r.keep(&nb, "#");
        drop((nb, r)); // crash

        let (mut nb, mut r) = d.open();
        let before = nb.to_string().unwrap();
        let found = r.find(&nb, "#").unwrap();
        assert_eq!(found["lines"], json!(["# %%", "y"]));
        assert_eq!(found["saved_since"], false);
        // new work before the user has answered doesn't replace what was found
        typed(&mut r, "z");
        r.keep(&nb, "#");
        assert_eq!(d.copies(), 2);
        r.restore(&mut nb).unwrap();
        assert_eq!(nb.to_string().unwrap(), before.replace("\"x\"", "\"y\""));
        r.synced();
        let path = nb.path.clone();
        nb.save(&path, false, false).unwrap();
        r.saved(&nb);
        assert_eq!(d.copies(), 0);
    }

    #[test]
    fn outputs_after_typing_keep_the_typed_text() {
        let d = Desk::new();
        let (mut nb, mut r) = d.open();
        typed(&mut r, "y");
        r.keep(&nb, "#");
        let id = nb.cells[0].id.clone();
        nb.cell_mut(&id).unwrap().execution_count = Some(5);
        r.keep(&nb, "#");
        drop((nb, r));
        let (nb, r) = d.open();
        assert_eq!(r.find(&nb, "#").unwrap()["lines"], json!(["# %%", "y"]));
    }

    #[test]
    fn a_copy_in_the_making_does_not_outlive_a_save() {
        let d = Desk::new();
        let (nb, mut r) = d.open();
        typed(&mut r, "y");
        r.last = Instant::now() - PAUSE;
        let copy = r.due(&nb, "#").unwrap();
        r.saved(&nb);
        copy.write();
        assert_eq!(d.copies(), 0);
        assert!(r.due(&nb, "#").is_none());
    }

    #[test]
    fn closing_and_declining_leave_nothing_behind() {
        let d = Desk::new();
        let (nb, mut r) = d.open();
        typed(&mut r, "y");
        r.keep(&nb, "#");
        r.drop_changes(&nb); // :q!
        r.keep(&nb, "#"); // the engine's last act
        assert_eq!(d.copies(), 0);
        typed(&mut r, "y");
        r.keep(&nb, "#");
        drop((nb, r));
        let (nb, mut r) = d.open();
        assert!(r.find(&nb, "#").is_some());
        r.saved(&nb); // "ask me later" survives a save of other work
        assert_eq!(d.copies(), 1);
        r.forget_found();
        assert_eq!(d.copies(), 0);
        assert_eq!(r.find(&nb, "#"), None);
    }

    #[test]
    fn changes_that_were_undone_are_not_offered() {
        let d = Desk::new();
        let (nb, mut r) = d.open();
        typed(&mut r, "x");
        r.keep(&nb, "#");
        drop((nb, r));
        let (nb, r) = d.open();
        assert_eq!(r.find(&nb, "#"), None);
        assert_eq!(d.copies(), 0);
    }

    #[test]
    fn a_second_editor_is_noticed_and_has_its_own_copy() {
        let d = Desk::new();
        let (nb, mut one) = d.open();
        assert_eq!(one.other(), None);
        typed(&mut one, "one");
        one.keep(&nb, "#");
        let (nb2, mut two) = d.open();
        assert!(two.other().is_some());
        assert_eq!(two.find(&nb2, "#"), None); // that is not a crash
        typed(&mut two, "two");
        two.keep(&nb2, "#");
        assert_eq!(d.copies(), 2);
        drop((one, two));
        let (nb, r) = d.open();
        assert_eq!(r.other(), None);
        assert_eq!(r.find(&nb, "#").unwrap()["lines"][1], "one");
    }

    #[cfg(unix)]
    #[test]
    fn copies_are_private() {
        use std::os::unix::fs::MetadataExt;
        let d = Desk::new();
        let (nb, mut r) = d.open();
        typed(&mut r, "secret");
        r.keep(&nb, "#");
        let mode = |p: &Path| fs::metadata(p).unwrap().mode() & 0o777;
        assert_eq!(mode(&d.0.join("state")), 0o700);
        assert_eq!(mode(r.file.as_ref().unwrap()), 0o600);
    }

    #[test]
    fn no_state_folder_is_no_problem() {
        let d = Desk::new();
        let path = d.0.join("a.ipynb");
        let nb = Notebook::load(&path).unwrap();
        for dir in [None, Some(path.join("not a folder"))] {
            let mut r = Recovery::start(dir.as_deref(), &path);
            typed(&mut r, "y");
            r.keep(&nb, "#");
            r.saved(&nb);
            assert_eq!(r.find(&nb, "#"), None);
        }
    }
}
