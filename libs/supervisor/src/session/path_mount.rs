//! Serialized supervisor side of the private descriptor channel.
use super::*;
use goblins_runtime::path_mount::{self, Reply, Request};
use std::os::fd::RawFd;

impl Session {
    fn path_socket(&self) -> Result<RawFd> {
        Ok(self
            .path_control
            .as_ref()
            .ok_or("path helper unavailable")?
            .as_raw_fd())
    }
    fn path_request(
        &mut self,
        request: Request,
        pin: Option<&File>,
        deadline: Instant,
    ) -> Result<Reply> {
        self.cancel.check()?;
        let socket = self.path_socket()?;
        request.send(socket, pin.map(AsRawFd::as_raw_fd))?;
        // Never consume a late reply as the answer to a new operation.
        let channel = self.path_control.take().unwrap();
        loop {
            self.cancel.check()?;
            let left = deadline.saturating_duration_since(Instant::now());
            if left.is_zero() {
                return Err("mount helper timeout".into());
            }
            if unix::readable(socket, left.as_millis().min(100) as i32)? {
                break;
            }
        }
        let reply = path_mount::answer(socket)?;
        self.path_control = Some(channel);
        Ok(reply)
    }
    pub(super) fn launch_paths(
        &mut self,
        binds: &crate::binds::Plan,
        deadline: Instant,
    ) -> Result<()> {
        for (path, pin, readonly) in binds.launch_mounts() {
            let request = Request::Launch {
                path: path.into(),
                hint: hint(pin)?,
                readonly,
            };
            self.path_request(request, Some(pin), deadline)??;
        }
        let uncovered = |base: &Path| {
            !self
                .launch
                .scope
                .iter()
                .flat_map(|s| s.mounts.values())
                .any(|p| base.starts_with(p))
        };
        Request::Finish {
            home: uncovered(&binds.home).then(|| binds.home.clone()),
            tmp: uncovered(Path::new("/tmp")),
        }
        .send(self.path_socket()?, None)?;
        Ok(())
    }
    /// The caller owns policy, validation and record updates. An outer error
    /// may mean a lost reply. Stop the session before publishing any change.
    #[allow(dead_code)]
    pub(crate) fn mount_path(&mut self, path: &Path, pin: &File, readonly: bool) -> Result<Reply> {
        self.path_request(
            Request::Mount {
                path: path.into(),
                hint: hint(pin)?,
                readonly,
            },
            Some(pin),
            Instant::now() + Duration::from_secs(15),
        )
    }
    #[allow(dead_code)]
    pub(crate) fn detach_path(&mut self, path: &Path) -> Result<Reply> {
        self.path_request(
            Request::Detach { path: path.into() },
            None,
            Instant::now() + Duration::from_secs(15),
        )
    }
}
fn hint(pin: &File) -> std::io::Result<PathBuf> {
    fs::read_link(format!("/proc/self/fd/{}", pin.as_raw_fd()))
}
