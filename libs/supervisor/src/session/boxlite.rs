//! Starts a goblin in a BoxLite box (docs/specs/BOXLITE.org). The runner takes
//! the place of the mount helper and Bubblewrap: this session watches it, holds
//! its input open and reads from its output when the goblin runs.
use super::*;
use goblins_runtime::config::Boxlite;
use serde_json::json;

/// Unpacking the image takes most of it.
const START: Duration = Duration::from_secs(120);
/// The end of the runner's log, which has the reason for a failed start. The
/// daemon shows 512 characters of an error.
const REASON: usize = 400;

/// Why the box runs without the Docker of its configuration, from the exit code
/// of the program that starts it (packages/box-docker/start.sh).
fn docker_problem(code: &str) -> String {
    let problem = match code {
        "10" => "the group of your user has other members in the box",
        "11" => "its daemon ended",
        "12" => "its daemon did not answer in time",
        // It may have failed before it had a log.
        _ => return "Docker did not start in the box: it could not be set up".into(),
    };
    format!(
        "Docker did not start in the box: {problem}; see /run/goblins/docker-log/dockerd.log there"
    )
}

impl Session {
    /// What a goblin in a box did not get of its scope's and its raid owner's.
    pub(crate) fn left_out(&self) -> Option<String> {
        self.launch.boxlite.as_ref()?;
        let mut left = vec![];
        if let Some(scope) = &self.launch.scope {
            let mut parts = vec!["network"];
            if scope.definition.pid {
                parts.push("processes");
            }
            if scope.definition.docker {
                parts.push("Docker engine");
            }
            left.push(format!("scope '{}' ({})", scope.name, parts.join(", ")));
        }
        // mkGoblin refuses the goblin's own, so these are the scope's.
        if !self.launch.allowed_devices.is_empty() {
            let devices = self.launch.allowed_devices.join(", ");
            left.push(format!("the scope's devices ({devices})"));
        }
        left.extend(self.not_inherited.iter().cloned());
        (!left.is_empty())
            .then(|| format!("left out, because it runs in a box: {}", left.join("; ")))
    }
    pub(super) fn start_box(
        &mut self,
        config: &Boxlite,
        binds: &crate::binds::Plan,
        private: &[PathBuf],
        etc: &[(PathBuf, PathBuf)],
        store: &BTreeSet<PathBuf>,
        terminal: Option<OwnedFd>,
    ) -> Result<()> {
        let storage = crate::boxes::Storage::create()?;
        let directory = storage.path.clone();
        // From here on `stop` removes it.
        self.box_storage = Some(storage);

        let workspace = &self.workspace.as_ref().ok_or("no workspace")?.file;
        let mut grants = vec![(workspace.try_clone()?, PathBuf::from("/workspace"), false)];
        for mount in binds.mounts() {
            grants.push(mount.docker_grant()?);
        }
        for (storage, destination) in self.scope_mounts(binds, private)? {
            grants.push((storage.try_clone()?, destination.into(), false));
        }
        for (source, destination) in etc {
            binds.check_managed(destination)?;
            grants.push((File::open(source)?, destination.clone(), true));
        }
        for (destination, source) in binds.store_links(store) {
            grants.push((File::open(source)?, destination.clone(), true));
        }
        let registration = directory.join("registration");
        let mut dump = Command::new("nix-store");
        fs::write(
            &registration,
            self.command(dump.arg("--dump-db").args(store))? + "\n",
        )?;

        let (input, output) = if let Some(slave) = terminal {
            (slave.try_clone()?, slave)
        } else {
            let (in_r, in_w) = unix::pipe()?;
            let (out_r, out_w) = unix::pipe()?;
            self.input = Some(File::from(in_w));
            self.output = Some(File::from(out_r));
            (in_r, out_w)
        };
        let (init_control, init_peer) = goblins_init::pair()?;
        // Without this end the runner has nothing to ask.
        let host_store = if config.host_nix_cache {
            let log = File::create(self.directory.join("host-store.log"))?;
            let (service, runner) = crate::host_store::HostStore::start(log)?;
            self.host_store = Some(service);
            Some(runner)
        } else {
            None
        };
        let mut argv = vec![self.launch.shell.display().to_string()];
        argv.extend_from_slice(self.arguments.as_ref().unwrap_or(&self.launch.shell_args));
        let cwd = self.launch.cwd.as_deref();
        let description = json!({
            "image": config.image,
            "directory": directory,
            "cpus": config.cpus,
            "memory_mib": config.memory_mib,
            "disk_gb": config.disk_gb,
            "grants": grants.iter().map(|(file, destination, readonly)| json!({
                "fd": file.as_raw_fd(), "destination": destination, "writable": !readonly,
            })).collect::<Vec<_>>(),
            "store_paths": store,
            "registration": registration,
            "control": init_peer.as_raw_fd(),
            "input": input.as_raw_fd(),
            "output": output.as_raw_fd(),
            "request_socket": self.directory.join("request.sock"),
            "guest_agent": config.guest_agent,
            "client": self.launch.client_package,
            "docker": config.docker,
            "nested_virtualization": config.nested_virtualization,
            "host_store": host_store.as_ref().map(AsRawFd::as_raw_fd),
            "argv": argv,
            "cwd": cwd.unwrap_or(Path::new("/workspace")),
            // The image's own tools come last.
            "env": self.environment(binds, None, Some("/bin"))?,
            "home": binds.home,
        });
        let file = directory.join("config.json");
        fs::write(&file, serde_json::to_vec(&description)?)?;

        let log = self.directory.join("helper.log");
        let (lifetime, held) = unix::pipe()?;
        let (reply, ready) = unix::pipe()?;
        let mut command = Command::new(&config.runner);
        command
            .arg("--goblin")
            .arg(file)
            .stdin(Stdio::from(lifetime))
            .stdout(Stdio::from(ready))
            .stderr(File::create(&log)?);
        let mut keep = vec![
            self.leases[0].fd(),
            init_peer.as_raw_fd(),
            input.as_raw_fd(),
            output.as_raw_fd(),
        ];
        keep.extend(host_store.as_ref().map(AsRawFd::as_raw_fd));
        keep.extend(grants.iter().map(|(file, _, _)| file.as_raw_fd()));
        // The runner serves the box's files, so it keeps the higher limit.
        inherit(&mut command, keep, None);
        self.cancel.check()?;
        self.helper = Some(command.spawn()?);
        self.control = Some(init_control);
        self.helper_input = Some(File::from(held));
        // Ours of the descriptors that the runner has now.
        drop((command, init_peer, input, output, grants, host_store));

        let reply = process::helper_line(&mut File::from(reply), START, &self.cancel);
        match reply {
            Ok(line) if line == "READY" || line.starts_with("READY ") => {
                self.box_problem = line.strip_prefix("READY ").map(docker_problem);
                self.event("started", json!({"box": directory}));
                Ok(())
            }
            Ok(line) => Err(format!("the box's runner answered {line:?}").into()),
            Err(error) => {
                self.cancel.check()?;
                let log = process::diagnostic(&log);
                let skipped = log.chars().count().saturating_sub(REASON);
                let reason: String = log.chars().skip(skipped).collect();
                Err(format!("the box did not start ({error}): {}", reason.trim()).into())
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_a_docker_that_got_as_far_as_its_log_points_to_it() {
        for (code, log) in [("1", false), ("10", true), ("11", true), ("12", true)] {
            assert_eq!(docker_problem(code).contains("dockerd.log"), log, "{code}");
        }
    }
}
