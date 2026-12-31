//! Putting a notebook on disk without ever damaging the file that is already there.

use anyhow::{Context, Result, bail};
use sha2::{Digest, Sha256};
use std::fs::{self, File, Metadata, OpenOptions};
use std::io::{self, Seek, Write};
use std::path::{Path, PathBuf};
use std::time::SystemTime;

/// What a file looked like when we last read or wrote it.
#[derive(Debug, Clone, PartialEq)]
pub struct Stamp {
    len: u64,
    modified: Option<SystemTime>,
    hash: [u8; 32],
}

impl Stamp {
    pub fn of(path: &Path, content: &[u8]) -> Option<Self> {
        let meta = fs::metadata(path).ok()?;
        Some(Stamp {
            len: meta.len(),
            modified: meta.modified().ok(),
            hash: Sha256::digest(content).into(),
        })
    }

    /// Does the file hold something else now? (A `touch` doesn't count.)
    pub fn differs(&self, path: &Path, meta: &Metadata) -> bool {
        if meta.len() == self.len && meta.modified().ok() == self.modified {
            return false;
        }
        fs::read(path).is_ok_and(|now| Sha256::digest(&now)[..] != self.hash)
    }
}

/// Refuse to write over something the user may not know about. `known` is what we last
/// saw at this path.
pub fn check(path: &Path, known: Option<&Stamp>) -> Result<()> {
    let Ok(meta) = fs::metadata(path) else {
        return Ok(());
    };
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    if meta.permissions().readonly() {
        bail!("{name} is read-only (add ! to write it anyway)");
    }
    match known {
        Some(stamp) if stamp.differs(path, &meta) => bail!(
            "{name} was changed on disk by another program since you opened it (:w! writes yours over it, :e! loads the other one)"
        ),
        None if meta.len() > 0 => bail!("{name} already exists (add ! to replace it)"),
        _ => Ok(()),
    }
}

/// Write a file so that at every moment either the old or the new content is there.
///
/// Usually that is a temporary file renamed over the old one. When a rename would break
/// something (hard links, another owner) or isn't possible (read-only folder, or on Windows
/// a file that another program has open), the file is written in place, and put back if that fails half-way. Symlinks are followed.
pub fn write(path: &Path, content: &[u8]) -> Result<()> {
    let path = &follow_links(path);
    if let Some(dir) = path.parent()
        && !dir.as_os_str().is_empty()
    {
        fs::create_dir_all(dir).with_context(|| format!("creating {}", dir.display()))?;
    }
    let old = fs::metadata(path).ok();
    if old.as_ref().is_none_or(can_be_replaced)
        && let Ok((tmp, file)) = temp_file(path, old.is_some())
    {
        let done = fill(file, content, old.as_ref()).and_then(|()| replace(&tmp, path));
        if done.is_err() {
            let _ = fs::remove_file(&tmp);
        }
        if !done.as_ref().is_err_and(is_open_elsewhere) {
            return done.with_context(|| format!("writing {}", path.display()));
        }
    }
    let locked = old.map(|m| m.permissions()).filter(|p| p.readonly());
    if let Some(perms) = &locked {
        let _ = make_writable(path, perms.clone()); // ours, or it fails right below
    }
    let done = write_in_place(path, content);
    if let Some(perms) = locked {
        let _ = fs::set_permissions(path, perms);
    }
    done.with_context(|| format!("writing {}", path.display()))
}

fn make_writable(path: &Path, mut perms: fs::Permissions) -> io::Result<()> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        perms.set_mode(perms.mode() | 0o200);
    }
    #[cfg(not(unix))]
    #[allow(clippy::permissions_set_readonly_false)] // the warning is about Unix
    perms.set_readonly(false);
    fs::set_permissions(path, perms)
}

/// The file a chain of symlinks ends at, also when that file doesn't exist yet.
fn follow_links(path: &Path) -> PathBuf {
    let mut at = path.to_path_buf();
    for _ in 0..40 {
        let Ok(target) = fs::read_link(&at) else {
            break;
        };
        at = at.parent().unwrap_or(Path::new("")).join(target);
    }
    at
}

#[cfg(unix)]
fn can_be_replaced(old: &Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    // SAFETY: these two have no preconditions and cannot fail
    let (user, group) = unsafe { (libc::geteuid(), libc::getegid()) };
    old.is_file() && old.nlink() == 1 && old.uid() == user && old.gid() == group
}
#[cfg(not(unix))]
fn can_be_replaced(old: &Metadata) -> bool {
    old.is_file()
}

/// A new file next to `path`. `private`: only the user can read it.
fn temp_file(path: &Path, private: bool) -> io::Result<(PathBuf, File)> {
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    let tmp = path.with_file_name(format!(".{name}.uraynus-{}.tmp", std::process::id()));
    let _ = fs::remove_file(&tmp); // of an engine that was killed; or a link to elsewhere
    let mut opts = OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    if private {
        std::os::unix::fs::OpenOptionsExt::mode(&mut opts, 0o600);
    }
    #[cfg(not(unix))]
    let _ = private;
    let file = opts.open(&tmp)?;
    Ok((tmp, file))
}

fn fill(mut file: File, content: &[u8], old: Option<&Metadata>) -> io::Result<()> {
    file.write_all(content)?;
    if cfg!(unix)
        && let Some(old) = old
    {
        file.set_permissions(old.permissions())?;
    }
    file.sync_all()
}

#[cfg(unix)]
fn replace(tmp: &Path, path: &Path) -> io::Result<()> {
    fs::rename(tmp, path)?;
    // make the rename itself survive a power cut
    if let Some(dir) = path.parent().and_then(|d| File::open(d).ok()) {
        let _ = dir.sync_all();
    }
    Ok(())
}

/// Windows refuses to replace a read-only file, or one that another program has open: often
/// just for a moment (a virus scanner, a backup tool).
#[cfg(not(unix))]
fn replace(tmp: &Path, path: &Path) -> io::Result<()> {
    if let Ok(meta) = fs::metadata(path)
        && meta.permissions().readonly()
    {
        make_writable(path, meta.permissions())?;
    }
    let mut tries = 0;
    while let Err(e) = fs::rename(tmp, path) {
        tries += 1;
        if tries == 5 {
            return Err(e);
        }
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    Ok(())
}

/// Can Windows not replace the file because another program has it open? Most programs let
/// others write to it all the same.
fn is_open_elsewhere(e: &io::Error) -> bool {
    const ACCESS_DENIED: i32 = 5;
    const SHARING_VIOLATION: i32 = 32;
    cfg!(windows) && matches!(e.raw_os_error(), Some(ACCESS_DENIED | SHARING_VIOLATION))
}

fn write_in_place(path: &Path, content: &[u8]) -> io::Result<()> {
    let old = if path.exists() {
        fs::read(path)?
    } else {
        Vec::new()
    };
    // no truncation up front: the old blocks stay ours, so putting it back can't run
    // out of space
    let mut file = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .open(path)?;
    let mut put = |bytes: &[u8]| {
        file.rewind()?;
        file.write_all(bytes)?;
        file.set_len(bytes.len() as u64)?;
        file.sync_all()
    };
    put(content).inspect_err(|_| {
        let _ = put(&old);
    })
}

/// Write a file in our own state folder, readable by the user only.
pub fn write_private(path: &Path, content: &[u8]) -> io::Result<()> {
    let (tmp, mut file) = temp_file(path, true)?;
    let done = file
        .write_all(content)
        .and_then(|()| fs::rename(&tmp, path));
    if done.is_err() {
        let _ = fs::remove_file(&tmp);
        return done;
    }
    // on its way to the disk without making anyone wait
    std::thread::spawn(move || file.sync_all());
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Dir(PathBuf);
    impl Dir {
        fn new() -> Self {
            let d = std::env::temp_dir().join(format!("uraynus-disk-{}", uuid::Uuid::new_v4()));
            fs::create_dir_all(&d).unwrap();
            Dir(d)
        }
        fn file(&self, name: &str, content: &str) -> PathBuf {
            fs::write(self.0.join(name), content).unwrap();
            self.0.join(name)
        }
        fn names(&self) -> Vec<String> {
            let mut n: Vec<String> = fs::read_dir(&self.0)
                .unwrap()
                .map(|e| e.unwrap().file_name().into_string().unwrap())
                .collect();
            n.sort();
            n
        }
    }
    impl Drop for Dir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn new_and_existing_files_are_written_without_leftovers() {
        let d = Dir::new();
        let p = d.0.join("new/a.ipynb");
        write(&p, b"one").unwrap();
        write(&p, b"two").unwrap();
        assert_eq!(fs::read_to_string(&p).unwrap(), "two");
        assert_eq!(fs::read_dir(p.parent().unwrap()).unwrap().count(), 1);
    }

    #[test]
    fn a_failed_write_leaves_the_old_file_alone() {
        let d = Dir::new();
        fs::create_dir(d.0.join("a.ipynb")).unwrap(); // a folder can't be written to
        assert!(write(&d.0.join("a.ipynb"), b"x").is_err());
        assert_eq!(d.names(), ["a.ipynb"]);
    }

    #[test]
    fn changes_by_others_are_noticed() {
        let d = Dir::new();
        let p = d.file("a.ipynb", "one");
        let stamp = Stamp::of(&p, b"one").unwrap();
        check(&p, Some(&stamp)).unwrap();
        // (the clock of a file system has steps of up to 16 ms, so the times are set by hand)
        let write_later = |content: &str| {
            fs::write(&p, content).unwrap();
            let file = File::options().write(true).open(&p).unwrap();
            let later = SystemTime::now() + std::time::Duration::from_secs(5);
            file.set_modified(later).unwrap();
        };
        write_later("one"); // the same content: nothing to lose
        check(&p, Some(&stamp)).unwrap();
        write_later("two");
        let e = check(&p, Some(&stamp)).unwrap_err().to_string();
        assert!(e.contains("changed on disk"), "{e}");
        // a file we never read
        let e = check(&p, None).unwrap_err().to_string();
        assert!(e.contains("already exists"), "{e}");
        check(&d.file("empty.ipynb", ""), None).unwrap();
        check(&d.0.join("missing.ipynb"), None).unwrap();
    }

    #[cfg(windows)]
    #[test]
    fn a_file_that_is_open_elsewhere_is_written_if_that_is_allowed() {
        use std::os::windows::fs::OpenOptionsExt;
        const READ: u32 = 1;
        const WRITE: u32 = 2;
        let d = Dir::new();
        let p = d.file("a.ipynb", "a longer text");
        let open = |others_may: u32| File::options().read(true).share_mode(others_may).open(&p);
        let reader = open(READ | WRITE).unwrap(); // Python, most editors
        write(&p, b"new").unwrap();
        drop(reader);
        assert_eq!(fs::read_to_string(&p).unwrap(), "new");
        let owner = open(READ).unwrap();
        assert!(write(&p, b"no").is_err());
        drop(owner);
        assert_eq!(fs::read_to_string(&p).unwrap(), "new");
        assert_eq!(d.names(), ["a.ipynb"]);
    }

    #[cfg(unix)]
    #[test]
    fn links_modes_and_long_names_survive() {
        use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
        let d = Dir::new();
        // symlink, also through a relative one, also dangling
        let real = d.file("real.ipynb", "old");
        fs::set_permissions(&real, fs::Permissions::from_mode(0o640)).unwrap();
        symlink("real.ipynb", d.0.join("link.ipynb")).unwrap();
        write(&d.0.join("link.ipynb"), b"new").unwrap();
        assert!(d.0.join("link.ipynb").is_symlink());
        assert_eq!(fs::read_to_string(&real).unwrap(), "new");
        assert_eq!(fs::metadata(&real).unwrap().mode() & 0o777, 0o640);
        symlink("later.ipynb", d.0.join("dangling.ipynb")).unwrap();
        write(&d.0.join("dangling.ipynb"), b"x").unwrap();
        assert!(d.0.join("dangling.ipynb").is_symlink());
        assert_eq!(fs::read_to_string(d.0.join("later.ipynb")).unwrap(), "x");
        // hard link: both names keep showing the same file
        fs::hard_link(&real, d.0.join("twin.ipynb")).unwrap();
        write(&real, b"both").unwrap();
        assert_eq!(fs::read_to_string(d.0.join("twin.ipynb")).unwrap(), "both");
        // no room in the name for a temporary file's suffix
        let long = d.file(&format!("{}.ipynb", "n".repeat(249)), "a longer text");
        write(&long, b"short").unwrap();
        assert_eq!(fs::read_to_string(&long).unwrap(), "short");
        assert!(d.names().iter().all(|n| !n.contains(".tmp")));
    }

    #[cfg(unix)]
    #[test]
    fn read_only_files_need_force() {
        use std::os::unix::fs::{MetadataExt, PermissionsExt};
        let d = Dir::new();
        let p = d.file("a.ipynb", "one");
        let stamp = Stamp::of(&p, b"one");
        fs::set_permissions(&p, fs::Permissions::from_mode(0o444)).unwrap();
        assert!(
            check(&p, stamp.as_ref())
                .unwrap_err()
                .to_string()
                .contains("read-only")
        );
        write(&p, b"two").unwrap(); // what :w! does
        assert_eq!(fs::read_to_string(&p).unwrap(), "two");
        assert_eq!(fs::metadata(&p).unwrap().mode() & 0o777, 0o444);
        // the same in place, where it has to be made writable first (root always can)
        fs::hard_link(&p, d.0.join("twin.ipynb")).unwrap();
        write(&p, b"three").unwrap();
        assert_eq!(fs::read_to_string(d.0.join("twin.ipynb")).unwrap(), "three");
        assert_eq!(fs::metadata(&p).unwrap().mode() & 0o777, 0o444);
    }
}
