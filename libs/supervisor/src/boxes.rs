//! What a BoxLite box keeps on disk while it runs, under
//! `$XDG_CACHE_HOME/goblins/boxes`: the runner unpacks the image there, and the
//! box's own disk grows there. It goes with the goblin, or by `goblins gc`
//! after a crash.
use crate::Result;
use goblins_unix as unix;
use std::{
    ffi::{CString, OsString},
    fs::{self, File},
    os::unix::ffi::{OsStrExt, OsStringExt},
    path::{Path, PathBuf},
    time::{Duration, Instant},
};

/// How long the virtual machine may take to end after its runner.
const END: Duration = Duration::from_secs(5);

pub(crate) fn root(create: bool) -> Result<PathBuf> {
    unix::cache_directory("boxes", create)
}

pub(crate) struct Storage {
    pub path: PathBuf,
    /// Keeps `goblins gc` away.
    _lease: File,
}
impl Storage {
    pub fn create() -> Result<Self> {
        let _gate = crate::cleanup::storage_gate()?;
        let template = root(true)?.join("box-XXXXXX");
        let mut template = CString::new(template.as_os_str().as_bytes())?.into_bytes_with_nul();
        if unsafe { libc::mkdtemp(template.as_mut_ptr().cast()) }.is_null() {
            return Err(std::io::Error::last_os_error().into());
        }
        template.pop();
        let path = PathBuf::from(OsString::from_vec(template));
        let _lease = crate::cleanup::temporary_lease("boxes", &path)?;
        Ok(Self { path, _lease })
    }
    /// Remove everything once the virtual machine is gone, which the end of
    /// the runner alone does not show.
    pub fn remove(self) -> Result<()> {
        // It ends by itself without its runner, unless it hangs.
        if let Some(id) = id(&self.path) {
            let _ = fs::write(cgroup(&id).join("cgroup.kill"), "1");
        }
        let deadline = Instant::now() + END;
        while !ended(&self.path) {
            if Instant::now() >= deadline {
                return Err(format!(
                    "the box in {} is still running; `goblins gc` removes it later",
                    self.path.display()
                )
                .into());
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        remove_cgroup(&self.path);
        crate::scope_storage::remove_tree(&self.path)?;
        Ok(())
    }
}

/// The ID that BoxLite gave the box, which the runner notes before it starts.
/// On a full disk the file may be empty, which would name every box's cgroup.
fn id(directory: &Path) -> Option<String> {
    fs::read_to_string(directory.join("box-id"))
        .ok()
        .filter(|id| !id.is_empty())
}
/// Where BoxLite puts the box's processes, if the user has a systemd manager.
fn cgroup(id: &str) -> PathBuf {
    let uid = unsafe { libc::getuid() };
    format!("/sys/fs/cgroup/user.slice/user-{uid}.slice/user@{uid}.service/boxlite/{id}").into()
}
/// Whether no process of the box in `directory` is left.
pub(crate) fn ended(directory: &Path) -> bool {
    let Some(id) = id(directory) else {
        return true;
    };
    let populated = fs::read_to_string(cgroup(&id).join("cgroup.events"))
        .is_ok_and(|events| events.contains("populated 1"));
    let process = directory.join("home/boxes").join(id).join("shim.pid");
    !populated && !fs::read_to_string(process).is_ok_and(|record| alive(&record))
}
/// Whether the process in BoxLite's record, its ID and start time, still runs.
fn alive(record: &str) -> bool {
    let mut lines = record.lines();
    let (Some(pid), Some(started)) = (lines.next(), lines.next()) else {
        return false;
    };
    fs::read_to_string(format!("/proc/{pid}/stat")).is_ok_and(|stat| {
        let fields: Vec<_> = stat
            .rsplit(')')
            .next()
            .unwrap_or_default()
            .split_whitespace()
            .collect();
        fields.first() != Some(&"Z") && fields.get(19) == Some(&started)
    })
}
/// BoxLite leaves an empty cgroup for every box.
pub(crate) fn remove_cgroup(directory: &Path) {
    if let Some(id) = id(directory) {
        let _ = fs::remove_dir(cgroup(&id));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_box_has_ended_when_the_recorded_process_is_gone() {
        let directory = unix::temp_directory().unwrap();
        assert!(ended(&directory), "it never started");
        fs::write(directory.join("box-id"), "").unwrap();
        assert_eq!(id(&directory), None);
        fs::write(directory.join("box-id"), "test-box").unwrap();
        assert!(ended(&directory), "its machine never started");
        let home = directory.join("home/boxes/test-box");
        fs::create_dir_all(&home).unwrap();
        let stat = fs::read_to_string("/proc/self/stat").unwrap();
        let started = stat.rsplit(')').next().unwrap().split_whitespace().nth(19);
        let record = |started: &str| {
            let record = format!("{}\n{started}\n", std::process::id());
            fs::write(home.join("shim.pid"), record).unwrap();
        };
        record(started.unwrap());
        assert!(!ended(&directory));
        record("1");
        assert!(ended(&directory), "another process has its ID now");
        fs::remove_dir_all(directory).unwrap();
    }
}
