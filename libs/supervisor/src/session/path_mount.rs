//! Serialized supervisor side of the private descriptor channel.
use super::*;
use crate::binds::Action;
use goblins_runtime::binds::Change;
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
        // A detach may be rolling back a failed Docker commit during
        // shutdown. Give cleanup its bounded deadline even then.
        let check = || {
            if matches!(request, Request::Detach { .. }) {
                Ok(())
            } else {
                self.cancel.check()
            }
        };
        check()?;
        let socket = self.path_socket()?;
        request.send(socket, pin.map(AsRawFd::as_raw_fd))?;
        // Never consume a late reply as the answer to a new operation.
        let channel = self.path_control.take().unwrap();
        loop {
            check()?;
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
        for (path, pin, readonly, revocable) in binds.launch_mounts() {
            let request = Request::Launch {
                path: path.into(),
                hint: hint(pin)?,
                readonly,
                revocable,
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
        Request::Stage {
            home: uncovered(&binds.home).then(|| binds.home.clone()),
            tmp: uncovered(Path::new("/tmp")),
        }
        .send(self.path_socket()?, None)?;
        // Install standalone approvals under runtime rules. For paths
        // already needed at launch, verify the same pin before release.
        let mut failed = std::collections::BTreeSet::new();
        for (path, pin, install) in binds.inherited_runtime() {
            let hint = hint(pin)?;
            let request = match install {
                Some(readonly) => Request::Mount {
                    path: path.into(),
                    hint,
                    readonly,
                },
                None => Request::Verify {
                    path: path.into(),
                    hint,
                },
            };
            if let Err(reason) = self.path_request(request, Some(pin), deadline)? {
                if !self.replay_inherited {
                    return Err(reason.into());
                }
                failed.insert(path.to_owned());
                self.skipped_paths
                    .push(goblins_runtime::history::Skipped::new(
                        &path.to_string_lossy(),
                        &reason,
                    ));
            }
        }
        if !failed.is_empty() {
            let (next, detach) = binds.refused_runtime(&failed, &mut self.skipped_paths)?;
            for path in detach {
                self.path_request(Request::Detach { path }, None, deadline)??;
            }
            self.binds = Some(Arc::new(next));
        }
        let mut replay = std::mem::take(&mut self.replay_paths);
        replay.sort_by(|a, b| a.path.cmp(&b.path));
        for grant in replay {
            let change = Change::Grant {
                path: grant.path.clone(),
                readonly: grant.readonly,
            };
            if let Err(reason) = self.change_path(change, Some(&grant.source_path))? {
                self.skipped_paths
                    .push(goblins_runtime::history::Skipped::new(
                        &grant.path.to_string_lossy(),
                        &reason,
                    ));
            }
        }
        Request::Finish.send(self.path_socket()?, None)?;
        Ok(())
    }
    pub(crate) fn change_path(&mut self, change: Change, expected: Option<&Path>) -> Result<Reply> {
        self.apply_path(change, expected, None, None)
    }
    pub(crate) fn grant_pin(&self, path: &Path) -> Result<goblins_runtime::Fd> {
        self.binds
            .as_ref()
            .ok_or("session not started")?
            .grant_pin(path)
    }
    pub(crate) fn apply_path(
        &mut self,
        change: Change,
        expected: Option<&Path>,
        owner: Option<&str>,
        pin: Option<goblins_runtime::Fd>,
    ) -> Result<Reply> {
        let path = change.path();
        let prepare = || -> Result<_> {
            path_mount::check(path)?;
            let mut private = self.private_paths()?;
            if let Some(scope) = &self.launch.scope {
                private.extend(scope.mounts.values().cloned());
            }
            if self.launch.allow_nix {
                private.push(crate::evaluator::daemon_socket()?);
            }
            self.binds.as_ref().ok_or("session not started")?.changed(
                &change,
                &private,
                expected,
                owner,
                pin.map(|fd| File::from(OwnedFd::from(fd))),
            )
        };
        let (next, action) = match prepare() {
            Ok(plan) => plan,
            Err(e) => return Ok(Err(e.to_string())),
        };
        let reply = match action {
            Action::Mount(pin, readonly) if self.docker_enabled() => {
                let scope = self.scope.clone().ok_or("scope membership lost")?;
                let grant =
                    crate::scope_docker::Part::Grant(pin.try_clone()?, path.into(), readonly);
                if let Err(e) = scope.reserve_docker(grant, &self.cancel) {
                    return Ok(Err(e.to_string()));
                }
                let mounted = self.mount_path(path, &pin, readonly);
                if !matches!(mounted, Ok(Ok(()))) {
                    scope.finish_docker(false)?;
                    return mounted;
                }
                let ready = self.cancel.check();
                let finished = scope.finish_docker(ready.is_ok());
                if let Err(e) = ready.and(finished) {
                    self.detach_path(path)??;
                    return Ok(Err(format!("Docker grant failed: {e}")));
                }
                Ok(())
            }
            Action::Mount(pin, readonly) => self.mount_path(path, &pin, readonly)?,
            Action::Verify(pin) => self.path_request(
                Request::Verify {
                    path: path.to_path_buf(),
                    hint: hint(&pin)?,
                },
                Some(&pin),
                Instant::now() + Duration::from_secs(15),
            )?,
            Action::Detach(paths) => {
                for (index, target) in paths.iter().enumerate() {
                    if let Err(reason) = self.detach_path(target)? {
                        let error = format!("cannot detach {}: {reason}", target.display());
                        if index != 0 {
                            // A partially detached tree cannot publish the old
                            // snapshot or safely reconstruct its original pins.
                            return Err(format!("partial propagated revoke: {error}").into());
                        }
                        return Ok(Err(error));
                    }
                }
                Ok(())
            }
            Action::Keep => Ok(()),
        };
        match reply {
            Ok(()) => {
                self.binds = Some(Arc::new(next));
                Ok(Ok(()))
            }
            Err(e) => {
                let resolved = next
                    .grants()
                    .into_iter()
                    .find(|g| g.path == *path)
                    .map(|g| g.source_path);
                Ok(Err(format!(
                    "{}: {e} (resolved path {})",
                    path.display(),
                    resolved.as_deref().unwrap_or(path).display()
                )))
            }
        }
    }
    /// The caller owns policy, validation and record updates. An outer error
    /// may mean a lost reply. Stop the session before publishing any change.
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
