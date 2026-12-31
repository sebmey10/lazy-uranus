//! Process groups that never outlive the engine.
//!
//! Everything the engine starts (kernels, environment setup) gets its own process group on
//! Unix, or its own job object on Windows, so that whatever *it* starts (DataLoader
//! workers, servers, compilers) can be stopped with it. If the engine itself is killed,
//! a tiny shell waiting on a pipe kills the group; on Windows the system does it when
//! the last handle to the job closes. A process that deliberately leaves the group
//! (`setsid`, a daemon) is left alone.

use anyhow::{Context, Result};
use tokio::process::{Child, Command};

/// Owns a process group: dropping it kills everything in it.
pub struct Group {
    #[cfg(unix)]
    pgid: i32,
    #[cfg(unix)]
    _guard: Option<Guard>,
    #[cfg(windows)]
    job: win::Job,
}

/// Start `cmd` as the leader of a new group.
pub fn spawn(cmd: &mut Command) -> Result<(Child, Group)> {
    let program = cmd.as_std().get_program().to_string_lossy().into_owned();
    cmd.kill_on_drop(true);
    // A group or console of its own: also keeps a Ctrl-C in the editor's terminal away.
    #[cfg(unix)]
    cmd.process_group(0);
    #[cfg(windows)]
    cmd.creation_flags(win::CREATE_NO_WINDOW);
    #[cfg(unix)]
    let guard = Guard::new(); // first: this process can be killed at any moment
    let child = cmd
        .spawn()
        .with_context(|| format!("could not run {program}"))?;
    #[cfg(unix)]
    let group = Group::new(&child, guard.ok())?;
    #[cfg(windows)]
    let group = Group::new(&child)?;
    Ok((child, group))
}

#[cfg(unix)]
impl Group {
    fn new(child: &Child, mut guard: Option<Guard>) -> Result<Self> {
        let pgid = child.id().context("the process is already gone")? as i32;
        if let Some(guard) = &mut guard {
            guard.say(&pgid.to_string());
        }
        Ok(Group {
            pgid,
            _guard: guard,
        })
    }

    pub fn interrupt(&self) {
        self.signal(libc::SIGINT);
    }

    pub fn kill(&self) {
        self.signal(libc::SIGKILL);
    }

    fn signal(&self, signal: i32) {
        // SAFETY: plain kill(2) on the process group created in `spawn`.
        unsafe {
            libc::kill(-self.pgid, signal);
        }
    }
}

/// A shell that is told about a group and kills it when our end of its stdin closes
/// without a word, which is what happens when the engine dies.
#[cfg(unix)]
struct Guard(std::process::Child);

#[cfg(unix)]
impl Guard {
    fn new() -> std::io::Result<Self> {
        use std::os::unix::process::CommandExt;
        use std::process::Stdio;
        std::process::Command::new("/bin/sh")
            .args([
                "-c",
                r#"trap "" INT TERM HUP; read -r group && { read -r _ || kill -9 "-$group"; }"#,
                "notebook-kernel-guard",
            ])
            .current_dir("/")
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .process_group(0)
            .spawn()
            .map(Guard)
    }

    fn say(&mut self, line: &str) {
        use std::io::Write;
        if let Some(stdin) = &mut self.0.stdin {
            let _ = writeln!(stdin, "{line}");
        }
    }
}

#[cfg(unix)]
impl Drop for Guard {
    fn drop(&mut self) {
        self.say("");
        let _ = self.0.wait(); // closes its stdin
    }
}

#[cfg(unix)]
impl Drop for Group {
    fn drop(&mut self) {
        self.kill();
    }
}

#[cfg(windows)]
impl Group {
    fn new(child: &Child) -> Result<Self> {
        let job = win::Job::new().context("could not create a job object")?;
        if let Some(handle) = child.raw_handle() {
            job.assign(handle);
        }
        Ok(Group { job })
    }

    pub fn kill(&self) {
        self.job.terminate();
    }
}

/// The few Win32 calls needed to do on Windows what jupyter_client does.
#[cfg(windows)]
pub mod win {
    use std::os::windows::io::RawHandle;
    use windows_sys::Win32::Foundation::{
        CloseHandle, DUPLICATE_SAME_ACCESS, DuplicateHandle, HANDLE,
    };
    use windows_sys::Win32::Security::SECURITY_ATTRIBUTES;
    use windows_sys::Win32::System::Console::{
        AttachConsole, CTRL_C_EVENT, FreeConsole, GenerateConsoleCtrlEvent, SetConsoleCtrlHandler,
    };
    use windows_sys::Win32::System::JobObjects::{
        AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
        SetInformationJobObject, TerminateJobObject,
    };
    use windows_sys::Win32::System::Threading::{
        CreateEventW, DETACHED_PROCESS, GetCurrentProcess, SetEvent,
    };

    /// A console of its own that nobody sees.
    pub use windows_sys::Win32::System::Threading::CREATE_NO_WINDOW;

    /// Programs started from here can be interrupted. Neovim turns Ctrl-C off for us, and
    /// that is inherited.
    pub fn accept_ctrl_c() {
        // SAFETY: no handler, just the flag of this process.
        unsafe {
            SetConsoleCtrlHandler(None, 0);
        }
    }

    /// The other end of `ctrl_c`: press the keys in the console of a process. Only a process
    /// without a console of its own can do that, and it must not stop itself.
    pub fn press_ctrl_c(pid: u32) -> bool {
        // SAFETY: plain calls without pointers.
        unsafe {
            FreeConsole();
            AttachConsole(pid) != 0
                && SetConsoleCtrlHandler(None, 1) != 0
                && GenerateConsoleCtrlEvent(CTRL_C_EVENT, 0) != 0
        }
    }

    /// Interrupt a process, and what it runs, the way Ctrl-C in a terminal does. Unlike
    /// Jupyter's event this also ends a `time.sleep` or a `!command`.
    pub async fn ctrl_c(pid: u32) -> bool {
        let Ok(engine) = std::env::current_exe() else {
            return false;
        };
        let mut cmd = tokio::process::Command::new(engine);
        cmd.args(["--ctrl-c", &pid.to_string()])
            .creation_flags(DETACHED_PROCESS)
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
        cmd.status().await.is_ok_and(|status| status.success())
    }

    /// A handle we own, closed on drop.
    struct Handle(HANDLE);
    // SAFETY: Win32 handles may be used from any thread.
    unsafe impl Send for Handle {}
    unsafe impl Sync for Handle {}

    impl Handle {
        fn new(handle: HANDLE) -> Option<Self> {
            (!handle.is_null()).then_some(Handle(handle))
        }
    }

    impl Drop for Handle {
        fn drop(&mut self) {
            // SAFETY: we own the handle and close it once.
            unsafe {
                CloseHandle(self.0);
            }
        }
    }

    /// A job whose processes all die when its last handle closes, also when this
    /// process is killed.
    pub struct Job(Handle);

    impl Job {
        pub fn new() -> Option<Self> {
            // SAFETY: null attributes and name are allowed.
            let job = Handle::new(unsafe { CreateJobObjectW(std::ptr::null(), std::ptr::null()) })?;
            // SAFETY: a plain C struct for which all zeroes means "no limits".
            let mut limits: JOBOBJECT_EXTENDED_LIMIT_INFORMATION = unsafe { std::mem::zeroed() };
            limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
            // SAFETY: the pointer and the size describe `limits`.
            let ok = unsafe {
                SetInformationJobObject(
                    job.0,
                    JobObjectExtendedLimitInformation,
                    std::ptr::from_ref(&limits).cast(),
                    std::mem::size_of_val(&limits) as u32,
                )
            };
            (ok != 0).then_some(Job(job))
        }

        pub fn assign(&self, process: RawHandle) {
            // SAFETY: both handles are valid; a failure only means no cleanup by the job.
            unsafe {
                AssignProcessToJobObject(self.0.0, process as HANDLE);
            }
        }

        pub fn terminate(&self) {
            // SAFETY: the job handle is ours.
            unsafe {
                TerminateJobObject(self.0.0, 1);
            }
        }
    }

    /// An event the kernel waits on to be interrupted (`JPY_INTERRUPT_EVENT`), for when it
    /// has no console.
    pub struct InterruptEvent(Handle);

    impl InterruptEvent {
        pub fn new() -> Option<Self> {
            let inheritable = SECURITY_ATTRIBUTES {
                nLength: std::mem::size_of::<SECURITY_ATTRIBUTES>() as u32,
                lpSecurityDescriptor: std::ptr::null_mut(),
                bInheritHandle: 1,
            };
            // SAFETY: valid attributes, an unnamed auto-reset event.
            Handle::new(unsafe { CreateEventW(&inheritable, 0, 0, std::ptr::null()) })
                .map(InterruptEvent)
        }

        /// The value to pass in the environment.
        pub fn value(&self) -> String {
            (self.0.0 as usize).to_string()
        }

        pub fn set(&self) {
            // SAFETY: the event handle is ours.
            unsafe {
                SetEvent(self.0.0);
            }
        }
    }

    /// An inheritable handle to this process, for `JPY_PARENT_PID`: ipykernel waits on it
    /// and exits when we do. Made once and kept for as long as we live.
    pub fn parent_handle() -> Option<String> {
        static HANDLE: std::sync::OnceLock<Option<usize>> = std::sync::OnceLock::new();
        HANDLE
            .get_or_init(|| {
                let mut copy: HANDLE = std::ptr::null_mut();
                // SAFETY: duplicates our own pseudo handle into this process.
                let ok = unsafe {
                    let me = GetCurrentProcess();
                    DuplicateHandle(me, me, me, &mut copy, 0, 1, DUPLICATE_SAME_ACCESS)
                };
                (ok != 0).then_some(copy as usize)
            })
            .map(|handle| handle.to_string())
    }
}

#[cfg(all(test, target_os = "linux"))]
mod tests {
    use super::*;

    fn alive(pid: i32) -> bool {
        // a zombie counts as gone: only its parent has yet to notice
        std::fs::read_to_string(format!("/proc/{pid}/stat")).is_ok_and(|s| !s.contains(") Z "))
    }

    #[tokio::test]
    async fn dropping_a_group_kills_grandchildren() {
        use tokio::io::{AsyncBufReadExt, BufReader};
        let mut cmd = Command::new("/bin/sh");
        cmd.args(["-c", "sleep 60 & echo $!; wait"])
            .stdout(std::process::Stdio::piped());
        let (mut child, group) = spawn(&mut cmd).unwrap();
        let mut lines = BufReader::new(child.stdout.take().unwrap()).lines();
        let sleeper: i32 = lines.next_line().await.unwrap().unwrap().parse().unwrap();
        assert!(alive(sleeper));
        drop(group);
        let _ = child.wait().await;
        for _ in 0..50 {
            if !alive(sleeper) {
                return;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        panic!("the grandchild survived");
    }
}
