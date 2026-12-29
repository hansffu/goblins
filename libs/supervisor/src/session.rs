//! The host worker owns one session, including Nix, roots and private helper
//! pipes. Namespace operations themselves always run in the separate helper.
use crate::Result;
use crate::config::Launch;
use crate::process;
use crate::process::Cancellation as Cancel;
use crate::process::Cancellation;
use crate::seccomp;
use crate::snapshot;
use goblins_protocol::package_name;
use goblins_runtime::Handoff;
use goblins_runtime::WorkingDirectory;
use goblins_runtime::policy::DevShellPolicy;
use goblins_runtime::policy::DevShellSummary;
use goblins_runtime::policy::Policy;
use goblins_runtime::policy::ScopePolicy;
use goblins_unix as unix;
use std::{
    collections::{BTreeMap, BTreeSet},
    fs::{self, File, OpenOptions},
    io::Write,
    os::{
        fd::{AsRawFd, OwnedFd},
        unix::{
            fs::{FileTypeExt, PermissionsExt, symlink},
            net::UnixListener,
            process::CommandExt,
        },
    },
    path::{Path, PathBuf},
    process::{Child, Command, Stdio},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

use goblins_runtime::NIX_PACKAGES;
mod boxlite;
mod path_mount;

fn append_devices(args: &mut Vec<String>, devices: &[String]) -> Result<()> {
    for device in devices {
        let path = Path::new(device);
        if !path.starts_with("/dev")
            || path
                .components()
                .any(|p| p == std::path::Component::ParentDir)
        {
            return Err(
                format!("allowedDevices: expected an absolute path under /dev: {device}").into(),
            );
        }
        let source =
            fs::canonicalize(path).map_err(|e| format!("allowedDevices: {device}: {e}"))?;
        if !source.starts_with("/dev") || !source.metadata()?.file_type().is_char_device() {
            return Err(format!(
                "allowedDevices: {device} must resolve to a character device under /dev"
            )
            .into());
        }
        let source = source
            .to_str()
            .ok_or_else(|| format!("allowedDevices: invalid UTF-8 target for {device}"))?;
        args.extend(["--dev-bind".into(), source.into(), device.clone()]);
    }
    Ok(())
}

fn canonical_store_output(path: &Path) -> bool {
    let name = path.file_name().and_then(|p| p.to_str());
    let Some(name) = name else {
        return false;
    };
    path.as_os_str() == std::ffi::OsStr::new(&format!("/nix/store/{name}"))
        && path.parent() == Some(Path::new("/nix/store"))
        && (34..=211).contains(&name.len())
        && name.as_bytes()[32] == b'-'
        && name.bytes().enumerate().all(|(i, b)| {
            if i < 32 {
                b"0123456789abcdfghijklmnpqrsvwxyz".contains(&b)
            } else {
                b.is_ascii_alphanumeric() || b"+-._?=".contains(&b)
            }
        })
}

/// Pass the descriptors in `keep` to `command`, with this limit on descriptors
/// if there is one, and have the command end with this thread.
pub(crate) fn inherit(
    command: &mut Command,
    keep: Vec<std::os::fd::RawFd>,
    descriptors: Option<libc::rlimit>,
) {
    let parent = unsafe { libc::getpid() };
    unsafe {
        command.pre_exec(move || {
            unix::cvt(libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL))?;
            if libc::getppid() != parent {
                return Err(std::io::Error::from_raw_os_error(libc::ESRCH));
            }
            // The worker may coexist with frontend threads. Only async-signal
            // safe syscalls run between fork and exec; no namespace work here.
            unix::cvt(libc::syscall(libc::SYS_close_range, 3u32, u32::MAX, 4u32) as i32)?;
            for &fd in &keep {
                unix::cvt(libc::fcntl(fd, libc::F_SETFD, 0))?;
            }
            if let Some(limit) = &descriptors {
                unix::cvt(libc::setrlimit(libc::RLIMIT_NOFILE, limit))?;
            }
            Ok(())
        });
    }
}

/// A mount failure that leaves the sandbox's mounts unknown: the helper
/// stopped answering, or an attached Docker engine may lack paths the sandbox
/// now has. Only these stop the session. A mount the helper refused, or one
/// never attempted, leaves every earlier mount recorded in `mounted`.
#[derive(Debug)]
struct Uncertain(Box<dyn std::error::Error + Send + Sync>);
impl std::fmt::Display for Uncertain {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        self.0.fmt(f)
    }
}
impl std::error::Error for Uncertain {}

/// What a launch's configuration allows.
fn policy(launch: &Launch, configuration: &str, run_targets: &[String]) -> Policy {
    Policy {
        configuration: configuration.to_string(),
        description: launch.description.clone(),
        run_targets: run_targets.to_vec(),
        integration: launch.integration.clone(),
        protocol: launch.protocol,
        bypass_permissions: launch.bypass_permissions,
        editor: launch.editor.clone(),
        nix: launch.allow_nix,
        host_commands: launch.host_commands,
        port_requests: launch.ports.requests,
        scope: launch.scope.as_ref().map(|s| ScopePolicy {
            name: s.name.clone(),
            docker: s.definition.docker,
            pid: s.definition.pid,
        }),
        dev_shell: launch.dev_shell.as_ref().map(|d| DevShellPolicy {
            reference: d.reference.clone(),
            path: d.path.clone(),
        }),
        initial_packages: launch.initial_packages.clone(),
        handlers: launch.handlers.clone(),
    }
}
pub(crate) fn containing_store_output(path: &Path) -> Option<PathBuf> {
    let name = path.strip_prefix("/nix/store").ok()?.components().next()?;
    let root = Path::new("/nix/store").join(name);
    canonical_store_output(&root).then_some(root)
}

/// How long a dev shell refresh may evaluate before approval: 10 minutes, or
/// `GOBLINS_EVALUATION_TIMEOUT` seconds in the daemon's environment.
fn evaluation_limit() -> Duration {
    std::env::var("GOBLINS_EVALUATION_TIMEOUT")
        .ok()
        .and_then(|s| s.parse().ok())
        .map_or(Duration::from_secs(600), Duration::from_secs)
}

pub fn store_path(path: &Path) -> Result<PathBuf> {
    if !canonical_store_output(path) {
        return Err("not a canonical store output".into());
    }
    let meta = fs::symlink_metadata(path)?;
    if meta.is_file() || meta.is_dir() {
        return Ok(path.to_path_buf());
    }
    if meta.is_symlink() {
        // A Nix output may itself be a symlink (for example, a package's
        // helper executable output). Bubblewrap follows the source when it is
        // mounted, so permit it only when canonical resolution remains within
        // another well-formed store output. This preserves the host boundary
        // while accepting valid Nix closures.
        let resolved = fs::canonicalize(path)?;
        let root = containing_store_output(&resolved)
            .ok_or("store output symlink resolves outside the Nix store")?;
        let root_meta = fs::symlink_metadata(root)?;
        let resolved_meta = fs::metadata(&resolved)?;
        if (root_meta.is_file() || root_meta.is_dir())
            && (resolved_meta.is_file() || resolved_meta.is_dir())
        {
            return Ok(path.to_path_buf());
        }
    }
    Err("store output must be a regular file, directory, or store-contained symlink".into())
}
use goblins_runtime::{Identity, ResourceLease};
/// The pinned snapshot directory. Its contents live in the resources of the
/// goblin that made it, which every goblin sharing it holds a lease on.
struct SharedWorkspace {
    file: File,
}
/// Host-owned launch capability. Goblins a raid owner runs reuse its opened
/// working directory, never re-resolve host paths or read a caller-selected
/// manifest.
#[derive(Clone)]
pub(crate) struct Inheritance {
    /// This session's ID, which names its directory.
    session: String,
    launch: Arc<Launch>,
    binds: Arc<crate::binds::Plan>,
    workspace: Arc<SharedWorkspace>,
    docker: Arc<AtomicBool>,
    /// This session's configuration key and the configurations it may run.
    configuration: String,
    run_targets: Arc<[String]>,
    /// This session's resources and those it inherited: they stay until
    /// every holder, in this daemon or another process, has let go.
    leases: Arc<[Arc<ResourceLease>]>,
}
impl Inheritance {
    #[cfg(test)]
    pub(crate) fn set_docker(&self, attached: bool) {
        self.docker.store(attached, Ordering::SeqCst);
    }
    /// What a goblin this one runs takes from it: a fresh lease on every
    /// resources directory it holds, its workspace and working directory, its
    /// current dev shell generation and whether Docker is attached.
    pub(crate) fn handoff(&self) -> Result<Handoff> {
        let (delegation, pins) = self.binds.export_paths()?;
        Ok(Handoff {
            delegation,
            pins,
            leases: self
                .leases
                .iter()
                .map(|lease| lease.share())
                .collect::<Result<_>>()?,
            workspace: OwnedFd::from(self.workspace.file.try_clone()?).into(),
            working_directory: self.binds.export_working_directory()?.map(
                |(fd, source, destination)| WorkingDirectory {
                    fd: OwnedFd::from(fd).into(),
                    source,
                    destination,
                },
            ),
            dev_shell: self.launch.dev_shell.clone(),
            docker: self.docker.load(Ordering::SeqCst),
        })
    }
    /// A sandbox's call to the feature `name`, for its handler.
    pub(crate) fn feature_call(
        &self,
        name: &str,
        body: serde_json::Value,
    ) -> Result<goblins_runtime::feature::Call> {
        Ok(goblins_runtime::feature::Call {
            session: self.session.clone(),
            directory: self
                .binds
                .export_working_directory()?
                .map(|(fd, source, _)| (fd, source)),
            options: self.launch.features.get(name).cloned().unwrap_or_default(),
            body,
            cancelled: Arc::default(),
        })
    }
    /// The helper binary, which also supervises host commands.
    pub(crate) fn helper(&self) -> &Path {
        &self.launch.helper
    }
    /// What this session's configuration allows, for the daemon.
    pub(crate) fn policy(&self) -> Policy {
        policy(&self.launch, &self.configuration, &self.run_targets)
    }
    /// The current dev shell generation, if the session has a dev shell.
    pub(crate) fn dev_shell_summary(&self) -> Option<DevShellSummary> {
        self.launch.dev_shell.as_ref().map(|d| DevShellSummary {
            identity: d.identity(),
            generation: d.generation,
            lock: d.lock.clone(),
        })
    }
    pub(crate) fn check_directory(&self, path: &Path) -> Result<()> {
        self.binds.check_directory(path)
    }
    /// The host directory for a host command started at sandbox `path`.
    pub(crate) fn host_directory(&self, path: &Path) -> Result<(File, PathBuf)> {
        self.binds.resolve_shared(path)
    }
}
#[cfg(test)]
impl Inheritance {
    /// Launched in `directory` with these options for a feature.
    pub(crate) fn with_feature(
        mut self,
        directory: &Path,
        name: &str,
        options: serde_json::Value,
    ) -> Self {
        Arc::make_mut(&mut self.launch)
            .features
            .insert(name.into(), options);
        let mut binds = crate::binds::plan(
            &goblins_runtime::binds::Declarations::default(),
            &[],
            &Cancel::default(),
        )
        .unwrap();
        binds.add_working_directory(directory, &[]).unwrap();
        self.binds = Arc::new(binds);
        self
    }
    /// A running session's capability without a sandbox, for controller tests.
    pub(crate) fn fixture(configuration: &str, run_targets: &[&str]) -> Self {
        Self::fixture_in(configuration, run_targets, unix::temp_directory().unwrap())
    }
    /// The same, holding a lease on resources `directory`.
    pub(crate) fn fixture_in(
        configuration: &str,
        run_targets: &[&str],
        directory: PathBuf,
    ) -> Self {
        Self::fixture_leases(configuration, run_targets, vec![directory])
    }
    /// The same, holding a lease on each of `directories`: its own first,
    /// then those it inherited. The first is the workspace.
    pub(crate) fn fixture_leases(
        configuration: &str,
        run_targets: &[&str],
        directories: Vec<PathBuf>,
    ) -> Self {
        let leases: Vec<_> = directories
            .into_iter()
            .map(|d| Arc::new(ResourceLease::new(d).unwrap()))
            .collect();
        let owner = leases[0].clone();
        let launch: Launch = serde_json::from_value(serde_json::json!({
            "shell": "/unused", "posix_shell": "/unused", "helper": "/unused",
            "bwrap": "/unused", "flake": "unused", "client_package": "/unused",
        }))
        .unwrap();
        Self {
            session: session_id(owner.directory()),
            launch: Arc::new(launch),
            binds: Arc::new(
                crate::binds::plan(
                    &goblins_runtime::binds::Declarations::default(),
                    &[],
                    &Cancel::default(),
                )
                .unwrap(),
            ),
            workspace: Arc::new(SharedWorkspace {
                file: File::open(owner.directory()).unwrap(),
            }),
            docker: Arc::default(),
            configuration: configuration.into(),
            run_targets: run_targets.iter().map(|t| t.to_string()).collect(),
            leases: leases.into(),
        }
    }
}
/// The ID in a session's resources directory, `STATE/ID/resources`.
fn session_id(resources: &Path) -> String {
    resources
        .parent()
        .and_then(Path::file_name)
        .map(|id| id.to_string_lossy().into_owned())
        .unwrap_or_default()
}
/// Append to a session directory's diagnostic `events.jsonl`.
use crate::logging::log_event;
/// What a goblin a raid owner runs starts from.
pub(crate) struct Member<'a> {
    pub handoff: Handoff,
    /// The owner's scope, held from the launch's acceptance.
    pub scope: Option<goblins_runtime::Fd>,
    /// The scope the owner is in, which the configuration must be able to join.
    pub owner_scope: Option<&'a str>,
    pub protected_paths: Vec<PathBuf>,
    pub manifest: &'a Path,
    pub configuration: &'a str,
    /// Its complete arguments when launch options were chosen, fixed by the
    /// daemon at acceptance, instead of the configuration's `args`.
    pub arguments: Option<Vec<String>>,
}
/// Recorded grants that resolved, in order, and the names that did not.
pub(crate) type Resolved = (
    Vec<(String, PathBuf)>,
    Vec<goblins_runtime::history::Skipped>,
);
pub struct Session {
    pub directory: PathBuf,
    pub launch: Launch,
    pub mounted: BTreeSet<PathBuf>,
    // The requisites of the rooted initial roots output. Grants and
    // declarations outside this set still acquire their own roots.
    rooted_closure: BTreeSet<PathBuf>,
    pub packages: BTreeMap<String, PathBuf>,
    pub identity: Option<Identity>,
    pub input: Option<File>,
    pub output: Option<File>,
    pub listener: Option<UnixListener>,
    /// The daemon's end of the private channel to this sandbox's goblins-init.
    pub control: Option<OwnedFd>,
    helper: Option<Child>,
    /// The box's disk, removed once the box has ended.
    box_storage: Option<crate::boxes::Storage>,
    /// Reads the host's store for the box, if its configuration asks for that.
    host_store: Option<crate::host_store::HostStore>,
    network: Option<crate::network::Network>,
    /// Configured port mappings, listening once the daemon admitted them;
    /// taken by the event pump when the goblin started (ADR 0023).
    pub(crate) ports: Option<crate::ports::Forwarder>,
    scope: Option<Arc<crate::scope_client::Client>>,
    pub(crate) scope_broker: Option<crate::scope_client::Broker>,
    docker: bool,
    // Shared through inheritance: goblins a raid owner runs start with Docker
    // attached when the owner had it at the time they were created.
    docker_attached: Arc<AtomicBool>,
    docker_inherit_enabled: Option<bool>,
    docker_filesystem: Vec<String>,
    pub exit_code: Option<i32>,
    helper_input: Option<File>,
    path_control: Option<OwnedFd>,
    helper_output: Option<File>,
    cancel: Cancellation,
    /// The leases on this session's resources, its own first, then those it
    /// inherited from its raid owner.
    leases: Vec<Arc<ResourceLease>>,
    binds: Option<Arc<crate::binds::Plan>>,
    // A goblin a raid owner runs opens its own binds at start, sharing only
    // the owner's pinned working directory: its descriptor, host path and
    // where the sandbox sees it.
    inherited_cwd: Option<(File, PathBuf, PathBuf)>,
    delegated: Option<crate::binds::Plan>,
    replaying_paths: bool,
    pub(crate) cwd_record: Option<goblins_protocol::contract::InheritedCwd>,
    workspace: Option<Arc<SharedWorkspace>>,
    candidate: Option<crate::devshell::Candidate>,
    pub(crate) configuration: String,
    /// What this session may run as raid members, from its configuration.
    pub(crate) run_targets: Arc<[String]>,
    pub(crate) skipped_paths: Vec<goblins_runtime::history::Skipped>,
    pub(crate) recreated: Vec<(String, PathBuf)>,
    /// The agent's arguments for this sandbox only, instead of
    /// `launch.shell_args` (a resumed conversation).
    pub(crate) arguments: Option<Vec<String>>,
    pub(crate) layout_detail: Option<String>,
    /// What went wrong in a box that runs anyway.
    pub(crate) box_problem: Option<String>,
    /// What this goblin, in a box, does not get from its raid owner.
    not_inherited: Vec<String>,
    pub(crate) discover: Option<goblins_runtime::launch::Discover>,
    layout: Option<goblins_runtime::launch::LaunchPaths>,
    /// The launch's working directory, opened once and validated: the object
    /// the layout is read from and the one mounted.
    pinned_cwd: Option<(File, PathBuf)>,
}
/// A workspace snapshot may neither contain nor lie in Goblins' Docker, scope
/// and box storage, however its path reaches them.
fn snapshot_source(source: &Path, storage: &[PathBuf]) -> Result<()> {
    let resolved = fs::canonicalize(source)?;
    if storage
        .iter()
        .any(|storage| resolved.starts_with(storage) || storage.starts_with(&resolved))
    {
        return Err("workspace snapshot overlaps protected Goblins storage".into());
    }
    Ok(())
}
impl Session {
    #[cfg(test)]
    pub(crate) fn fixture_scope(&mut self, scope: crate::scope_client::Client) {
        self.scope = Some(Arc::new(scope));
    }
    #[cfg(test)]
    pub fn new(launch: Launch, workspace: Option<&Path>, cancel: Cancel) -> Result<Self> {
        Self::new_in(launch, workspace, cancel, unix::temp_directory()?)
    }
    pub fn new_in(
        mut launch: Launch,
        workspace: Option<&Path>,
        cancel: Cancel,
        directory: PathBuf,
    ) -> Result<Self> {
        // An explicit daemon workspace retains the existing snapshot behavior.
        launch.cwd = if workspace.is_some() {
            None
        } else {
            launch.cwd.map(fs::canonicalize).transpose()?
        };
        unix::private_directory(&directory)?;
        let session = Self {
            leases: vec![Arc::new(ResourceLease::new(directory.clone())?)],
            directory,
            launch,
            mounted: BTreeSet::new(),
            rooted_closure: BTreeSet::new(),
            packages: BTreeMap::new(),
            identity: None,
            input: None,
            output: None,
            listener: None,
            control: None,
            helper: None,
            box_storage: None,
            host_store: None,
            network: None,
            scope: None,
            scope_broker: None,
            ports: None,
            docker: false,
            docker_attached: Arc::new(AtomicBool::new(false)),
            docker_inherit_enabled: None,
            docker_filesystem: Vec::new(),
            exit_code: None,
            helper_input: None,
            path_control: None,
            helper_output: None,
            cancel,
            binds: None,
            inherited_cwd: None,
            delegated: None,
            replaying_paths: false,
            cwd_record: None,
            workspace: None,
            candidate: None,
            configuration: String::new(),
            run_targets: Arc::new([]),
            skipped_paths: vec![],
            recreated: Vec::new(),
            arguments: None,
            layout_detail: None,
            box_problem: None,
            not_inherited: vec![],
            discover: None,
            layout: None,
            pinned_cwd: None,
        };
        for name in ["store", "packages", "roots", "workspace"] {
            fs::create_dir(session.directory.join(name))?;
        }
        if let Some(source) = workspace {
            snapshot_source(
                source,
                &[
                    crate::docker::storage_root(false)?,
                    crate::scope_storage::root(false)?,
                    crate::boxes::root(false)?,
                ],
            )?;
            snapshot::snapshot(
                source,
                &session.directory.join("workspace"),
                &session.cancel,
            )?;
        }
        Ok(session)
    }
    /// A goblin a raid owner runs, using a configuration resolved from the
    /// daemon's current manifest for the owner's scope. It takes what the
    /// owner handed over: its workspace, scope, working directory, dev shell
    /// and Docker attachment, and a lease on every resources directory the
    /// owner holds, kept for the member's life. Everything else comes from
    /// its own definition. A box gets no dev shell or Docker, and no scope
    /// that its configuration may not join.
    pub(crate) fn member(
        member: Member,
        support: Option<crate::LaunchSupport>,
        cancel: Cancel,
        directory: PathBuf,
    ) -> Result<Self> {
        let Member {
            handoff,
            scope,
            owner_scope,
            protected_paths,
            manifest,
            configuration,
            arguments,
        } = member;
        let manifest = crate::config::validate(manifest)?;
        let editor = crate::config::editor(&manifest)?;
        let run_targets: Arc<[String]> =
            crate::config::run_targets(&manifest, configuration).into();
        let config = crate::config::select_inherited(&manifest, configuration, owner_scope)
            .map_err(|e| format!("configuration '{configuration}' cannot be launched here: {e}"))?;
        let mut launch = crate::config::launch(&config)?;
        if launch.initial_packages.len() > 128 {
            return Err("initial package limit is 128".into());
        }
        launch.protected_paths = protected_paths;
        let mut session = Self::new_in(launch, None, cancel, directory)?;
        session.arguments = arguments;
        session.configure_layout(support, &manifest, &config);
        // new_in canonicalizes cwd for host launches only. Keep the owner's
        // pinned namespace path even when its host pathname was renamed.
        let delegation = handoff.delegation;
        let delegated =
            crate::binds::Plan::delegate(delegation, handoff.pins, handoff.working_directory)?;
        session.inherited_cwd = delegated.export_working_directory()?;
        if let Some((_, source, path)) = &session.inherited_cwd {
            session.launch.cwd = Some(path.clone());
            session.cwd_record = Some(goblins_protocol::contract::InheritedCwd {
                source_path: source.clone(),
                readonly: delegated.cwd_readonly(),
            });
        }
        session.delegated = Some(delegated);
        let in_box = session.launch.boxlite.is_some();
        if in_box {
            if let Some(name) = owner_scope.filter(|_| session.launch.scope.is_none()) {
                session.not_inherited.push(format!("scope '{name}'"));
            }
            if handoff.dev_shell.is_some() {
                session
                    .not_inherited
                    .push("the raid owner's dev shell".into());
            }
        } else {
            session.launch.dev_shell = handoff.dev_shell;
        }
        session.launch.editor = editor;
        if session.launch.scope.is_some() {
            let scope = scope.ok_or("the owner's scope has stopped")?;
            // A newer definition must not create a different inherited scope.
            session.scope = Some(Arc::new(crate::scope_client::Client::join(
                scope.into(),
                &session.launch,
                &session.cancel,
            )?));
        }
        let enabled =
            handoff.docker && !in_box || session.launch.docker.as_ref().is_some_and(|d| d.enabled);
        session.docker_inherit_enabled = Some(enabled);
        if enabled
            && let Some(client) = session
                .launch
                .docker
                .as_ref()
                .and_then(|d| d.client.clone())
            && !session.launch.initial_packages.contains(&client)
        {
            session.launch.initial_packages.push(client);
        }
        session.workspace = Some(Arc::new(SharedWorkspace {
            file: File::from(OwnedFd::from(handoff.workspace)),
        }));
        // Held for this goblin's whole life, as the owner's capability kept
        // them before.
        session
            .leases
            .extend(handoff.leases.into_iter().map(Arc::new));
        session.configuration = configuration.to_string();
        session.run_targets = run_targets;
        Ok(session)
    }
    /// Whether this goblin attaches the scope's Docker engine as it starts:
    /// inherited from its owner, or configured.
    pub(crate) fn docker_at_start(&self) -> bool {
        self.docker_inherit_enabled
            .unwrap_or_else(|| self.launch.docker.as_ref().is_some_and(|d| d.enabled))
    }
    /// What this session's configuration allows; known before it starts.
    pub(crate) fn policy(&self) -> Policy {
        policy(&self.launch, &self.configuration, &self.run_targets)
    }
    pub(crate) fn binds(&self) -> &crate::binds::Plan {
        self.binds.as_ref().expect("prepared session")
    }
    pub(crate) fn grants(&self) -> Vec<goblins_runtime::binds::PathGrant> {
        self.binds().grants()
    }

    pub(crate) fn inheritance(&self) -> Inheritance {
        Inheritance {
            session: session_id(&self.directory),
            launch: Arc::new(self.launch.clone()),
            binds: self.binds.as_ref().unwrap().clone(),
            workspace: self.workspace.as_ref().unwrap().clone(),
            docker: self.docker_attached.clone(),
            configuration: self.configuration.clone(),
            run_targets: self.run_targets.clone(),
            leases: self.leases.clone().into(),
        }
    }
    pub fn event(&self, event: &str, fields: serde_json::Value) {
        log_event(&self.directory, event, fields);
    }
    fn command(&self, command: &mut Command) -> Result<String> {
        process::command(command, &self.directory, &self.cancel)
    }
    pub fn root(&self, path: &Path) -> Result<PathBuf> {
        let path = store_path(path)?;
        if self.rooted_closure.contains(&path) {
            return Ok(path);
        }
        let link = self.directory.join("roots").join(path.file_name().unwrap());
        if !link.is_symlink() {
            self.command(
                Command::new("nix-store")
                    .arg("--realise")
                    .arg(&path)
                    .arg("--add-root")
                    .arg(link)
                    .arg("--indirect"),
            )?;
        }
        Ok(path)
    }
    pub fn closure(&self, paths: &[PathBuf]) -> Result<BTreeSet<PathBuf>> {
        let roots = paths
            .iter()
            .map(|p| self.root(p))
            .collect::<Result<Vec<_>>>()?;
        let output = self.command(
            Command::new("nix-store")
                .args(["--query", "--requisites"])
                .args(roots),
        )?;
        output.lines().map(|p| store_path(Path::new(p))).collect()
    }
    fn placeholders(&self, paths: &BTreeSet<PathBuf>) -> Result<()> {
        for path in paths {
            self.cancel.check()?;
            let dest = self.directory.join("store").join(path.file_name().unwrap());
            if path.is_dir() {
                fs::create_dir_all(dest)?;
            } else {
                OpenOptions::new()
                    .write(true)
                    .create(true)
                    .truncate(false)
                    .open(dest)?;
            }
        }
        Ok(())
    }
    pub(crate) fn layout(&self) -> Option<&goblins_runtime::launch::LaunchPaths> {
        self.layout.as_ref()
    }
    /// A suggestion can select only an existing directory in the final view.
    pub(crate) fn initial_directory(&self) -> Result<Option<goblins_runtime::SelectedDirectory>> {
        let Some(directory) = self.layout().and_then(|l| l.selected_directory.as_ref()) else {
            return Ok(None);
        };
        self.binds()
            .check_directory(&directory.path)
            .map_err(|reason| format!("{} is unavailable: {reason}", directory.path.display()))?;
        Ok(Some(directory.clone()))
    }

    pub(crate) fn configure_layout(
        &mut self,
        support: Option<crate::LaunchSupport>,
        manifest: &goblins_runtime::config::Manifest,
        config: &goblins_runtime::config::Configuration,
    ) {
        if let Some(support) = support {
            match (support.configure)(manifest, config) {
                Ok(discover) => self.discover = discover,
                Err(detail) => self.layout_detail = Some(detail),
            }
        }
    }

    /// Dev shell evaluation and mount planning share a single discovery result.
    pub(crate) fn settle_layout(&mut self, fresh: bool) -> Result<()> {
        if let Some(discover) = self.discover.take() {
            // Everything is read from the pinned working directory, never from
            // a pathname a goblin can swap while the launch starts.
            let pinned = match &self.inherited_cwd {
                Some((fd, _, _)) => Some(fd.try_clone()?),
                None => {
                    self.pin_working_directory()?;
                    self.pinned_cwd
                        .as_ref()
                        .map(|(fd, _)| fd.try_clone())
                        .transpose()?
                }
            };
            if let Some(cwd) = pinned {
                match discover(&cwd, fresh) {
                    Ok(Some(layout)) => {
                        // Nothing is exposed, not even to a dev shell's
                        // evaluation, that a mount would refuse.
                        let private = self.private_paths()?;
                        let refusal = layout
                            .writable
                            .iter()
                            .map(|(path, _)| path)
                            .find_map(|path| crate::binds::validate(path, &private).err())
                            .map(|error| error.to_string());
                        match refusal {
                            None => {
                                self.layout = Some(layout);
                            }
                            Some(error) => self.layout_detail = Some(error),
                        }
                    }
                    Ok(None) => (),
                    Err(detail) => self.layout_detail = Some(detail),
                }
            }
        }
        Ok(())
    }
    /// Open and validate the launch's own working directory once, as a host
    /// launch would, and keep the descriptor.
    fn pin_working_directory(&mut self) -> Result<()> {
        let Some(cwd) = self
            .launch
            .cwd
            .clone()
            .filter(|_| self.pinned_cwd.is_none())
        else {
            return Ok(());
        };
        let private = self.private_paths()?;
        let (fd, source) = crate::binds::pin_directory(&cwd, &private)?;
        self.pinned_cwd = Some((fd, source));
        Ok(())
    }
    /// What no startup grant may overlap: the launch's protected paths, the
    /// Docker, scope and box storage, this session's directory and the files
    /// injected into /etc, whether or not a dev shell is evaluated yet.
    fn private_paths(&self) -> Result<Vec<PathBuf>> {
        let mut private = self.launch.protected_paths.clone();
        private.push(crate::docker::storage_root(false)?);
        private.push(crate::scope_storage::root(false)?);
        private.push(crate::boxes::root(false)?);
        private.push(self.directory.clone());
        private.extend(
            crate::sandbox_etc::mounts(
                &self.launch.sandbox_etc,
                &self.launch.dev_shell_sandbox_etc,
            )?
            .into_iter()
            .map(|(_, destination)| destination),
        );
        Ok(private)
    }
    /// Pin once, before a dev shell evaluates, and keep these objects for startup.
    pub(crate) fn prepare_binds(
        &mut self,
        grants: &[goblins_protocol::contract::LaunchGrant],
        replay: Option<&[goblins_runtime::binds::PathGrant]>,
    ) -> Result<()> {
        if self.binds.is_none() {
            let mut private = self.private_paths()?;
            // Before the working directory is mounted: it is pinned here.
            let fresh = self.delegated.is_none() && replay.is_none() && self.cwd_record.is_none();
            let recorded = replay.unwrap_or_default();
            self.settle_layout(fresh)?;
            let mut binds = crate::binds::plan(&self.launch.binds, &private, &self.cancel)?;
            let delegated = self.delegated.take();
            // A handed-off pin can name a different object from the path
            // currently visible on the host. Never reopen its destination.
            if let Some((fd, source, destination)) = self.inherited_cwd.take() {
                let readonly = self.cwd_record.as_ref().is_some_and(|r| r.readonly);
                binds.restore_cwd(fd, source, destination, readonly)?;
            } else if let Some(record) = &self.cwd_record {
                let cwd = self
                    .launch
                    .cwd
                    .clone()
                    .ok_or("missing inherited working directory")?;
                let (fd, source) = match self.pinned_cwd.take() {
                    Some(pin) => pin,
                    None => crate::binds::pin_directory(&cwd, &private)?,
                };
                if source != record.source_path {
                    return Err("inherited working directory resolved source changed".into());
                }
                binds.restore_cwd(fd, source, cwd, record.readonly)?;
            } else if let Some((fd, source)) = self.pinned_cwd.take() {
                binds.use_working_directory(fd, source, self.launch.cwd.clone().unwrap())?;
            } else if let Some(cwd) = &self.launch.cwd {
                binds.add_working_directory(cwd, &private)?;
            }
            if let Some(view) = &delegated {
                binds.merge_delegated(view.snapshot()?, &private)?;
            }
            if let Some(scope) = &self.launch.scope {
                private.extend(scope.mounts.values().cloned());
            }
            if self.launch.allow_nix
                && (!grants.is_empty() || !recorded.is_empty() || self.layout.is_some())
            {
                private.push(crate::evaluator::daemon_socket()?);
            }
            self.replaying_paths = replay.is_some();
            binds.restore(recorded, &private, &mut self.skipped_paths)?;
            for grant in grants {
                self.cancel.check()?;
                binds
                    .add_launch(&grant.path, grant.readonly, &private)
                    .map_err(|e| format!("launch grant {}: {e}", grant.path.display()))?;
            }
            if let Some(layout) = &self.layout {
                match binds.optional_directories(&layout.writable, &private, fresh) {
                    Ok(true) => self.launch.env.extend(layout.env.clone()),
                    Ok(false) => self.layout = None,
                    Err(error) => {
                        self.layout = None;
                        self.layout_detail = Some(error.to_string());
                    }
                }
            }
            self.binds = Some(Arc::new(binds));
        }
        Ok(())
    }
    /// The goblin's environment, a later value of a name replacing an earlier
    /// one. PATH holds `first`, what the configuration provides and `last`.
    fn environment(
        &self,
        binds: &crate::binds::Plan,
        first: Option<&str>,
        last: Option<&str>,
    ) -> Result<Vec<(String, String)>> {
        let mut path: Vec<String> = first.map(String::from).into_iter().collect();
        path.push("/run/goblins/bin".into());
        path.push(self.launch.shell.parent().unwrap().display().to_string());
        path.extend(
            self.launch
                .initial_packages
                .iter()
                .map(|p| p.join("bin").display().to_string()),
        );
        path.extend(last.map(String::from));
        let mut env: Vec<(String, String)> = [
            ("HOME", binds.home.display().to_string()),
            // C's collation and messages, so tool output stays the same
            // everywhere, with a UTF-8 charset: less and btop treat the C
            // locale's as binary. Built into glibc, so no locale archive.
            ("LC_ALL", "C.UTF-8".into()),
            ("USER", "agent".into()),
            ("LOGNAME", "agent".into()),
            ("PATH", path.join(":")),
            ("SHELL", self.launch.posix_shell.display().to_string()),
            ("PYTHONNOUSERSITE", "1".into()),
            ("TERM", "xterm-256color".into()),
        ]
        .map(|(name, value)| (name.into(), value))
        .into();
        env.extend(self.launch.env.clone());
        // One variable per directory keeps spaces, colons and newlines literal.
        let directories = binds.directories()?;
        env.push(("GOBLINS_GRANT_COUNT".into(), directories.len().to_string()));
        for (index, path) in directories.iter().enumerate() {
            env.push((format!("GOBLINS_GRANT_{index}"), path.display().to_string()));
        }
        Ok(env)
    }
    /// What the runtime `start` launches with can do.
    pub(crate) fn support(&self) -> goblins_runtime::policy::Support {
        use goblins_runtime::policy::Support;
        match self.launch.boxlite {
            Some(_) => Support::boxlite(),
            None => Support::linux(),
        }
    }
    /// The joined scope's storage and where this goblin mounts it.
    fn scope_mounts(
        &self,
        binds: &crate::binds::Plan,
        private: &[PathBuf],
    ) -> Result<Vec<(&File, &Path)>> {
        let (Some(scope), Some(selected)) = (&self.scope, &self.launch.scope) else {
            return Ok(vec![]);
        };
        let mut mounts = vec![];
        for (name, destination) in &selected.mounts {
            crate::binds::validate(destination, private)?;
            if let Some(grant) = binds
                .destinations()
                .find(|d| d.starts_with(destination) || destination.starts_with(d))
            {
                return Err(format!(
                    "scope storage '{name}' at {} overlaps file grant {}",
                    destination.display(),
                    grant.display()
                )
                .into());
            }
            mounts.push((scope.storage(name)?, destination.as_path()));
        }
        Ok(mounts)
    }
    pub fn start(&mut self, terminal: Option<OwnedFd>) -> Result<()> {
        let etc = crate::sandbox_etc::launch_mounts(&self.launch)?;
        let private = self.private_paths()?;
        // allowNix: the host store and the daemon's socket, as (what to bind at
        // its own path, the socket). The default socket's directory holds
        // nothing else, and binding it survives the socket being recreated; a
        // socket elsewhere is bound alone, not its neighbours.
        let nix_socket = if self.launch.allow_nix {
            let socket = crate::evaluator::daemon_socket()?;
            let default = Path::new(crate::evaluator::DAEMON_SOCKET);
            if socket.parent() == Some(default) {
                Some((default.to_path_buf(), socket))
            } else {
                crate::binds::validate(&socket, &private)?;
                Some((socket.clone(), socket))
            }
        } else {
            None
        };
        self.prepare_binds(&[], None)?;
        let binds = self.binds.as_ref().unwrap().clone();
        if self.workspace.is_none() {
            self.workspace = Some(Arc::new(SharedWorkspace {
                file: File::open(self.directory.join("workspace"))?,
            }));
        }
        let workspace_fd = self.workspace.as_ref().unwrap().file.as_raw_fd();
        // The initial roots output references exactly the initial store view:
        // root it once, and its requisites need no roots of their own.
        if let Some(output) = &self.launch.initial_roots {
            self.rooted_closure = self.closure(std::slice::from_ref(output))?;
        }
        // Root selected store-backed config without exposing the full output or
        // its closure. Only the precise declared/linked targets are mounted.
        for root in binds.store_roots()? {
            self.root(&root)?;
        }
        let package = |p: &Path| {
            p.parent()
                .and_then(Path::parent)
                .map(Path::to_path_buf)
                .ok_or("invalid executable path")
        };
        // Pin host-only tools for late grants, exec and Docker activation in
        // one call. Nix creates numbered links for the additional outputs.
        // None of these roots extends the shell's initial store view.
        let mut host_tools = vec![store_path(&package(&self.launch.helper)?)?];
        let docker = self
            .launch
            .scope
            .as_ref()
            .is_some_and(|s| s.definition.docker);
        if let Some(docker) = self.launch.docker.as_ref().filter(|_| docker) {
            // Preserve late-activation inputs across host configuration rebuilds
            // and GC, without mounting the engine closure into the shell.
            host_tools.push(store_path(&package(&docker.daemon)?)?);
            if let Some(client) = &docker.client {
                self.root(client)?;
            }
        }
        if let Some(pasta) = &self.launch.pasta {
            host_tools.push(store_path(&package(pasta)?)?);
        }
        host_tools.extend(containing_store_output(&self.launch.bwrap));
        if let Some(config) = &self.launch.boxlite {
            host_tools.extend(containing_store_output(&config.runner));
            host_tools.extend(containing_store_output(&config.image));
        }
        if let Some(source) = &self.launch.nixpkgs {
            host_tools.extend(containing_store_output(source));
        }
        host_tools.retain(|path| !self.rooted_closure.contains(path));
        if !host_tools.is_empty() {
            self.command(
                Command::new("nix-store")
                    .arg("--realise")
                    .args(host_tools)
                    .arg("--add-root")
                    .arg(self.directory.join("roots/host-tools"))
                    .arg("--indirect"),
            )?;
        }
        let mut roots = vec![
            package(&self.launch.shell)?,
            package(&self.launch.posix_shell)?,
            self.launch.client_package.clone(),
        ];
        roots.extend(self.launch.initial_packages.clone());
        // Mounted with the initial store view: no helper call is needed.
        roots.extend(self.recreated.iter().map(|(_, output)| output.clone()));
        roots.extend(etc.iter().map(|(source, _)| source.clone()));
        if let Some(dev) = &self.launch.dev_shell {
            // Retain the evaluated source for refresh diffs; it is never mounted.
            self.root(&dev.source)?;
            roots.push(dev.profile.clone());
        }
        // The initial roots' requisites, and the closures of the mounted
        // roots outside them, queried together.
        roots.retain(|root| !self.rooted_closure.contains(root));
        let mut initial = self.rooted_closure.clone();
        if !roots.is_empty() {
            initial.extend(self.closure(&roots)?);
        }
        if !self.launch.allow_nix {
            self.placeholders(&initial)?;
        }
        // An empty first generation: the granted-package directory leads PATH
        // from the start, so tools that list PATH once (TRAMP) see later grants.
        let empty = self.directory.join("packages/generation-0");
        fs::create_dir_all(empty.join("bin"))?;
        symlink("generation-0", self.directory.join("packages/current"))?;
        // Recreated grants, one generation each in recorded order, as their
        // live grants published them: the last holds every command, and an
        // earlier grant wins a collision.
        for (name, output) in std::mem::take(&mut self.recreated) {
            let generation = self.profile(&output)?;
            let staged = self.directory.join("packages/next");
            let _ = fs::remove_file(&staged);
            symlink(generation.file_name().unwrap(), &staged)?;
            fs::rename(staged, self.directory.join("packages/current"))?;
            self.packages.insert(name, output);
        }
        let listener = UnixListener::bind(self.directory.join("request.sock"))?;
        fs::set_permissions(
            self.directory.join("request.sock"),
            fs::Permissions::from_mode(0o600),
        )?;
        listener.set_nonblocking(true)?;
        self.listener = Some(listener);
        if self.launch.scope.is_some() && self.scope.is_none() {
            self.scope = Some(Arc::new(
                self.scope_broker
                    .as_ref()
                    .ok_or("scope membership broker unavailable")?
                    .request(&self.launch, &self.cancel)?,
            ));
        }
        if let Some(config) = self.launch.boxlite.clone() {
            return self.start_box(&config, &binds, &private, &etc, &initial, terminal);
        }
        if docker {
            fs::create_dir(self.directory.join("docker-socket"))?;
        }
        if let Some(pasta) = &self.launch.pasta {
            if self.scope.is_none() {
                self.network = Some(crate::network::Network::start(
                    pasta,
                    &self.launch.posix_shell,
                    &self.directory,
                    &self.cancel,
                )?);
            }
            fs::write(self.directory.join("resolv.conf"), "nameserver 10.0.2.3\n")?;
        } else if self.scope.is_none() {
            // An unscoped offline goblin's network is empty, but held here
            // rather than created by Bubblewrap, so its forwards have a
            // namespace to use (ADR 0023).
            self.network = Some(crate::network::Network::hold(
                &self.launch.posix_shell,
                &self.directory,
                &self.cancel,
            )?);
        }
        let shared_pid = self
            .scope
            .as_ref()
            .is_some_and(|s| s.namespaces.pid.is_some());
        let mut namespace_args: Vec<String> = [
            "--unshare-user",
            "--unshare-ipc",
            "--unshare-uts",
            "--unshare-cgroup-try",
            // The helper is namespace-root only while assembling mounts. Map
            // that unprivileged host identity to an ordinary payload user so
            // native agents do not mistake the sandbox for host root.
            "--uid",
            "1000",
            "--gid",
            "1000",
            "--hostname",
            "sandbox",
            "--cap-drop",
            "ALL",
            "--die-with-parent",
            "--clearenv",
        ]
        .map(String::from)
        .to_vec();
        if !self.launch.ports.forward.is_empty() || !self.launch.ports.reverse.is_empty() {
            self.ports = Some(self.configured_mappings()?);
        }
        // The helper joins the scope's network namespace, or the one held
        // for this goblin, and the scope's PID namespace when shared;
        // otherwise Bubblewrap creates the PID namespace.
        if self.scope.is_none() && self.network.is_none() {
            return Err("an unscoped goblin has no network namespace".into());
        }
        if !shared_pid {
            namespace_args.push("--unshare-pid".into());
        }
        // So `localhost` resolves without DNS, as offline goblins have none.
        fs::write(
            self.directory.join("hosts"),
            "127.0.0.1 localhost\n::1 localhost\n",
        )?;
        let mut args = vec![
            "--ro-bind".into(),
            self.directory.join("hosts").display().to_string(),
            "/etc/hosts".into(),
        ];
        if self.launch.pasta.is_some() {
            args.extend([
                "--ro-bind".into(),
                self.directory.join("resolv.conf").display().to_string(),
                "/etc/resolv.conf".into(),
            ]);
        }
        for (name, value) in
            self.environment(&binds, Some("/run/goblins/packages/current/bin"), None)?
        {
            args.extend(["--setenv".into(), name, value]);
        }
        args.extend(["--dev", "/dev"].map(String::from));
        args.extend([
            "--tmpfs".into(),
            "/tmp".into(),
            "--tmpfs".into(),
            binds.home.display().to_string(),
        ]);
        args.extend([
            "--bind-fd".into(),
            workspace_fd.to_string(),
            "/workspace".into(),
        ]);
        let store = if self.launch.allow_nix {
            PathBuf::from("/nix/store")
        } else {
            self.directory.join("store")
        };
        for (flag, source, dest) in [
            ("--ro-bind", store, "/nix/store"),
            (
                "--ro-bind",
                self.directory.join("packages"),
                "/run/goblins/packages",
            ),
            (
                "--ro-bind",
                self.launch.client_package.join("bin"),
                "/run/goblins/bin",
            ),
            (
                "--ro-bind",
                self.directory.join("request.sock"),
                "/run/goblins/request.sock",
            ),
        ] {
            args.extend([flag.into(), source.display().to_string(), dest.into()]);
        }
        args.extend([
            "--symlink".into(),
            self.launch.posix_shell.display().to_string(),
            "/bin/sh".into(),
            "--chdir".into(),
            self.launch
                .cwd
                .as_deref()
                .unwrap_or(Path::new("/workspace"))
                .display()
                .to_string(),
        ]);
        // After the goblin's env: the launch uses --clearenv, so without these
        // the client would not find a socket outside the default path.
        if let Some((_, socket)) = &nix_socket {
            args.extend(["--setenv", "NIX_REMOTE", "daemon"].map(String::from));
            args.extend([
                "--setenv".into(),
                "NIX_DAEMON_SOCKET_PATH".into(),
                socket.display().to_string(),
            ]);
        }
        if let Some(dev) = &self.launch.dev_shell {
            let directory = self.directory.join("devshell");
            fs::create_dir_all(&directory)?;
            fs::write(directory.join("env.sh"), &dev.script)?;
            args.extend([
                "--ro-bind".into(),
                directory.display().to_string(),
                "/run/goblins/devshell".into(),
                "--setenv".into(),
                "GOBLINS_DEV_SHELL".into(),
                dev.reference.clone(),
            ]);
        }
        let staging = self.directory.join("store");
        if !self.launch.allow_nix {
            for path in &initial {
                args.extend([
                    "--ro-bind".into(),
                    path.display().to_string(),
                    path.display().to_string(),
                ]);
            }
        }
        for (_, destination) in &etc {
            binds.check_managed(destination)?;
        }
        if let Some((mount, _)) = &nix_socket {
            binds.check_managed(mount)?;
        }
        binds.append_store_args(
            &mut args,
            (!self.launch.allow_nix).then_some(staging.as_path()),
            &initial,
        )?;
        for (source, destination) in &etc {
            args.extend([
                "--ro-bind".into(),
                source.display().to_string(),
                destination.display().to_string(),
            ]);
        }
        let mut sources: Vec<_> = binds
            .source_fds()
            .chain(std::iter::once(workspace_fd))
            .collect();
        // A live grant or revoke replaces the plan and closes its old pins.
        // Keep only the fixed arguments until the engine actually attaches.
        self.docker_filesystem = args.clone();
        binds.append_args(&mut args)?;
        // The engine has its own PID namespace and mounts a fresh /proc.
        self.docker_filesystem
            .extend(["--proc", "/proc"].map(String::from));
        // After --dev, and only in this goblin, even when the engine is shared.
        append_devices(&mut args, &self.launch.allowed_devices)?;
        // Not in the engine's view: containers never reach the Nix daemon.
        if let Some((mount, _)) = &nix_socket {
            let mount = mount.display().to_string();
            args.extend(["--ro-bind".into(), mount.clone(), mount]);
        }
        // Host command output, read-only; the daemon writes it as jobs run.
        if self.launch.host_commands {
            let jobs = self.directory.join("host-jobs");
            fs::create_dir_all(&jobs)?;
            args.extend([
                "--ro-bind".into(),
                jobs.display().to_string(),
                "/run/goblins/host-jobs".into(),
            ]);
        }
        if shared_pid {
            // The helper mounted the scope's /proc; a member's own user
            // namespace could not. Keep Bubblewrap's read-only /proc hardening.
            args.extend(["--bind", "/proc", "/proc"].map(String::from));
            for path in ["/proc/sys", "/proc/sysrq-trigger", "/proc/irq", "/proc/bus"] {
                args.extend(["--ro-bind-try".into(), path.into(), path.into()]);
            }
        } else {
            args.extend(["--proc", "/proc"].map(String::from));
        }
        // Scope storage is for members only, not the shared engine.
        for (directory, destination) in self.scope_mounts(&binds, &private)? {
            let directory = directory.as_raw_fd();
            sources.push(directory);
            args.extend([
                "--bind-fd".into(),
                directory.to_string(),
                destination.display().to_string(),
            ]);
        }
        // Eager Docker joins need the complete initial package view too; the
        // shell helper is launched only after the engine is ready.
        self.mounted = initial;
        if self.docker_at_start() {
            self.enable_docker()?;
        }
        if docker {
            args.extend([
                "--ro-bind".into(),
                self.directory.join("docker-socket").display().to_string(),
                "/run/goblins/docker-socket".into(),
                "--setenv".into(),
                "DOCKER_HOST".into(),
                "unix:///run/goblins/docker-socket/docker.sock".into(),
            ]);
        }
        namespace_args.append(&mut args);
        let mut args = namespace_args;
        args.push("--remount-ro".into());
        args.push("/".into());
        let (input, output) = if let Some(slave) = terminal {
            (slave.try_clone()?, slave)
        } else {
            args.push("--new-session".into());
            let (in_r, in_w) = unix::pipe()?;
            let (out_r, out_w) = unix::pipe()?;
            self.input = Some(File::from(in_w));
            self.output = Some(File::from(out_r));
            (in_r, out_w)
        };
        let filter = seccomp::filter()?;
        let (control_r, control_w) = unix::pipe()?;
        let (reply_r, reply_w) = unix::pipe()?;
        let (init_control, init_peer) = goblins_init::pair()?;
        let mut command = Command::new(&self.launch.helper);
        let (path_control, path_peer) = goblins_init::pair()?;
        command.args(["--path-control".into(), path_peer.as_raw_fd().to_string()]);
        command.args(["--init-control".into(), init_peer.as_raw_fd().to_string()]);
        if self.scope.is_some() {
            command.arg("--register-scope");
        }
        let namespaces = self
            .network
            .as_ref()
            .map(|network| {
                let [user, net] = network.fds();
                (user, net, None)
            })
            .or_else(|| self.scope.as_ref().map(|scope| scope.fds()));
        if let Some((user, net, pid)) = namespaces {
            command.args([
                "--network-namespaces".into(),
                user.to_string(),
                net.to_string(),
                pid.map_or_else(|| "-".into(), |pid| pid.to_string()),
            ]);
        }
        command
            .args([
                input.as_raw_fd().to_string(),
                output.as_raw_fd().to_string(),
                filter.as_raw_fd().to_string(),
                sources
                    .iter()
                    .map(|fd| fd.to_string())
                    .collect::<Vec<_>>()
                    .join(","),
            ])
            .arg(&self.launch.bwrap)
            .args(args)
            .args(["--seccomp", &filter.as_raw_fd().to_string(), "--"]);
        // goblins-init is the payload's root process; with a dev shell it runs
        // inside it, so every exec inherits the dev shell's environment.
        let init_path = "/run/goblins/bin/goblins-init";
        // Bubblewrap changes directory by name. Verify the resulting cwd
        // before even a dev shell hook can run in a substituted directory.
        if let Some((dev, ino)) = binds.covered_cwd_identity()? {
            command
                .arg(init_path)
                .arg("--check-cwd")
                .arg(dev.to_string())
                .arg(ino.to_string())
                .arg("--");
        }
        let init = [
            init_path.to_string(),
            init_peer.as_raw_fd().to_string(),
            "--".into(),
        ];
        if self.launch.dev_shell.is_some() {
            // Enter the dev shell like `nix develop -c`: its variables and
            // shellHook apply inside the sandbox, then the entry program
            // inherits the resulting environment.
            command.arg(&self.launch.posix_shell).args([
                "-c",
                ". /run/goblins/devshell/env.sh; exec \"$@\"",
                "goblins-dev-shell",
            ]);
        }
        command
            .args(init)
            .arg(&self.launch.shell)
            .args(self.arguments.as_ref().unwrap_or(&self.launch.shell_args))
            .stdin(Stdio::from(control_r))
            .stdout(Stdio::from(reply_w))
            .stderr(File::create(self.directory.join("helper.log"))?);
        let mut keep = vec![
            self.leases[0].fd(),
            input.as_raw_fd(),
            output.as_raw_fd(),
            filter.as_raw_fd(),
            path_peer.as_raw_fd(),
            init_peer.as_raw_fd(),
        ];
        if let Some((user, net, pid)) = namespaces {
            keep.extend([user, net]);
            keep.extend(pid);
        }
        keep.extend(sources);
        // Payloads keep the limit Goblins was started with.
        inherit(&mut command, keep, unix::payload_descriptor_limit());
        self.cancel.check()?;
        self.helper = Some(command.spawn()?);
        drop(init_peer);
        self.control = Some(init_control);
        // Retain the pinned handles in the inheritance capability for future
        // children; these temporary command references are no longer needed.
        drop(command);
        drop(path_peer);
        self.path_control = Some(path_control);
        self.helper_input = Some(File::from(control_w));
        self.helper_output = Some(File::from(reply_r));
        let startup_deadline = Instant::now() + Duration::from_secs(15);
        self.launch_paths(&binds, startup_deadline).map_err(|e| {
            format!(
                "{e}: {}",
                process::diagnostic(&self.directory.join("helper.log"))
            )
        })?;
        drop(binds);
        if let Some(scope) = self.scope.clone() {
            let registration =
                self.helper_reply(startup_deadline.saturating_duration_since(Instant::now()))?;
            let fields: Vec<_> = registration.split_whitespace().collect();
            if fields.len() != 3 || fields[0] != "MOUNTNS" {
                return Err("invalid helper scope registration".into());
            }
            let pid: u32 = fields[1].parse()?;
            let inode: u64 = fields[2].parse()?;
            let namespace = File::open(format!("/proc/{pid}/ns/mnt"))?;
            use std::os::unix::fs::MetadataExt;
            if namespace.metadata()?.ino() != inode {
                return Err("helper mount namespace changed".into());
            }
            scope.register(namespace, &self.cancel, startup_deadline)?;
            self.helper_input
                .as_mut()
                .ok_or("helper not started")?
                .write_all(b"RELEASE\n")?;
        }
        let ready =
            self.helper_reply(startup_deadline.saturating_duration_since(Instant::now()))?;
        let fields: Vec<_> = ready.split_whitespace().collect();
        if fields.len() != 6 || fields[0] != "READY2" {
            return Err(format!("invalid helper startup reply: {ready}").into());
        }
        self.identity = Some(Identity {
            pid: fields[1].parse()?,
            helper_userns: fields[2].parse()?,
            mount_owner: fields[3].parse()?,
            source_mountns: fields[4].parse()?,
            mountns: fields[5].parse()?,
        });
        self.event("started", serde_json::to_value(&self.identity)?);
        Ok(())
    }
    fn helper_reply(&mut self, timeout: Duration) -> Result<String> {
        process::helper_line(
            self.helper_output.as_mut().ok_or("helper not started")?,
            timeout,
            &self.cancel,
        )
        .map_err(|e| {
            format!(
                "{e}: {}",
                process::diagnostic(&self.directory.join("helper.log"))
            )
            .into()
        })
    }
    fn realize(&self, name: &str) -> Result<PathBuf> {
        let selection =
            crate::catalog::select(&self.catalog(), name, &self.directory, &self.cancel, true)?;
        self.build(name, &selection)
    }
    /// Resolve a recreated goblin's recorded grants against the current
    /// catalog, before `start`: the outputs in recorded order, and what
    /// could not be resolved or built, with why. Recreate is best effort: any
    /// failure for one package skips it, and only cancellation aborts.
    pub(crate) fn resolve_recorded(&self, names: &[String]) -> Result<Resolved> {
        let mut outputs: Vec<(String, PathBuf)> = vec![];
        let mut skipped: Vec<goblins_runtime::history::Skipped> = vec![];
        let refused = if self.launch.allow_nix {
            Some(NIX_PACKAGES)
        } else if self.launch.boxlite.is_some() {
            Some("a goblin in a BoxLite box cannot get packages while it runs")
        } else {
            None
        };
        if let Some(reason) = refused {
            for name in names {
                if !skipped.iter().any(|s| s.name == *name) {
                    skipped.push(goblins_runtime::history::Skipped::new(name, reason));
                }
            }
            return Ok((outputs, skipped));
        }
        for name in names {
            self.cancel.check()?;
            if outputs.iter().any(|(n, _)| n == name) || skipped.iter().any(|s| s.name == *name) {
                continue;
            }
            match self.realize(name).and_then(|output| self.root(&output)) {
                Ok(output) => outputs.push((name.clone(), output)),
                Err(error) => {
                    self.cancel.check()?;
                    self.event(
                        "recreate-skipped",
                        serde_json::json!({"package":name,"detail":error.to_string()}),
                    );
                    let reason = crate::devshell::cause(&error.to_string());
                    skipped.push(goblins_runtime::history::Skipped::new(name, &reason));
                }
            }
        }
        Ok((outputs, skipped))
    }
    /// Attach Docker before the agent starts, as an inheriting child does:
    /// the client is an initial package, so no live grant is needed.
    pub(crate) fn attach_docker_at_start(&mut self) -> Result<()> {
        if self.launch.boxlite.is_some() {
            return Err("a goblin in a box has no Docker".into());
        }
        match &self.launch.scope {
            Some(scope) if scope.definition.docker => (),
            Some(scope) => {
                return Err(format!("scope '{}' does not enable Docker", scope.name).into());
            }
            None => {
                return Err("the configuration runs without a scope, so without Docker".into());
            }
        }
        self.docker_inherit_enabled = Some(true);
        if let Some(client) = self.launch.docker.as_ref().and_then(|d| d.client.clone())
            && !self.launch.initial_packages.contains(&client)
        {
            self.launch.initial_packages.push(client);
        }
        Ok(())
    }
    /// Where this goblin's catalogue packages are evaluated from.
    pub fn catalog(&self) -> crate::catalog::Source<'_> {
        crate::catalog::source(&self.launch.flake, self.launch.nixpkgs.as_deref())
    }
    fn build(&self, name: &str, selection: &crate::catalog::Selection) -> Result<PathBuf> {
        let mut command = crate::catalog::nix();
        command
            .args(["build", "--no-write-lock-file", "--out-link"])
            .arg(self.directory.join("roots").join(format!("catalog-{name}")))
            .arg("--print-out-paths");
        crate::catalog::installable(&self.catalog(), name, Some(&selection.output), &mut command);
        let result = self
            .command(&mut command)
            .map_err(|e| format!("could not build package '{name}': {e}"))?;
        let paths: Vec<_> = result.lines().collect();
        if paths.len() != 1 {
            return Err("catalog must resolve to exactly one output".into());
        }
        store_path(Path::new(paths[0]))
    }
    fn profile(&self, package: &Path) -> Result<PathBuf> {
        let mut entries = BTreeMap::new();
        // Match the startup PATH, then append grants in publication order.
        // Duplicate command names are ordinary PATH shadowing, not a reason
        // to reject otherwise independent Nix store closures.
        let current = self.directory.join("packages/current/bin");
        let bins = [
            self.launch.client_package.join("bin"),
            self.launch
                .shell
                .parent()
                .ok_or("invalid shell path")?
                .to_path_buf(),
        ];
        for bin in bins
            .into_iter()
            .chain(self.launch.initial_packages.iter().map(|p| p.join("bin")))
            .chain((!self.packages.is_empty()).then_some(current.clone()))
            .chain(std::iter::once(package.join("bin")))
        {
            if !bin.is_dir() {
                continue;
            }
            for entry in fs::read_dir(&bin)? {
                let entry = entry?;
                // Copy the store target, never a link through mutable `current`.
                let target = if bin == current {
                    fs::read_link(entry.path())?
                } else {
                    entry.path()
                };
                entries.entry(entry.file_name()).or_insert(target);
            }
        }
        let generation = self
            .directory
            .join("packages")
            .join(format!("generation-{}", self.packages.len() + 1));
        // Never published: a failed grant may have left it for this retry.
        if generation.exists() {
            fs::remove_dir_all(&generation)?;
        }
        fs::create_dir(&generation)?;
        fs::create_dir(generation.join("bin"))?;
        for (name, entry) in entries {
            symlink(entry, generation.join("bin").join(name))?;
        }
        Ok(generation)
    }
    pub fn grant(&mut self, name: &str, output: Option<&Path>) -> Result<()> {
        self.grant_with(name, output, |_, _| Ok(()))
    }
    // A private hook lets Rust tests inject a failure after a real mount or
    // corrupt a trusted placeholder. It is never a protocol/configuration option.
    fn grant_with(
        &mut self,
        name: &str,
        output: Option<&Path>,
        before_mount: impl FnMut(usize, &Path) -> Result<()>,
    ) -> Result<()> {
        self.grant_observed(name, output, before_mount, |_| Ok(()))
    }
    pub(crate) fn grant_observed(
        &mut self,
        name: &str,
        output: Option<&Path>,
        mut before_mount: impl FnMut(usize, &Path) -> Result<()>,
        mut progress: impl FnMut(&'static str) -> Result<()>,
    ) -> Result<()> {
        if !package_name(name) {
            return Err("invalid package attribute".into());
        }
        if self.packages.contains_key(name) {
            return Ok(());
        }
        let path = self.root(&match output {
            Some(p) => p.to_path_buf(),
            None => self.realize(name)?,
        })?;
        let mut packages = self.packages.clone();
        packages.insert(name.into(), path.clone());
        let closure = self.closure(std::slice::from_ref(&path))?;
        let generation = self.profile(&path)?;
        let missing = closure
            .difference(&self.mounted)
            .cloned()
            .collect::<BTreeSet<_>>();
        // Direct store paths appear before publication, and stay mounted if
        // a later one fails: they belong to the approved closure, and a retry
        // skips them. Only an uncertain failure terminates this session.
        let mount = (|| -> Result<()> {
            progress("mounting")?;
            self.mount_paths(&missing, &mut before_mount)?;
            self.cancel.check()?;
            progress("publishing")?;
            let staged = self.directory.join("packages/next");
            let _ = fs::remove_file(&staged);
            symlink(generation.file_name().unwrap(), &staged)?;
            fs::rename(staged, self.directory.join("packages/current"))?;
            Ok(())
        })();
        if let Err(error) = mount {
            return Err(self.mount_failed(error, serde_json::json!({"package":name})));
        }
        self.packages = packages;
        self.event(
            "ready",
            serde_json::json!({"package":name,"output":path,"closure":closure}),
        );
        Ok(())
    }
    /// Mount store paths into the running sandbox through the helper.
    fn mount_paths(
        &mut self,
        missing: &BTreeSet<PathBuf>,
        before_mount: &mut impl FnMut(usize, &Path) -> Result<()>,
    ) -> Result<()> {
        // The sandbox and an attached engine already see the whole host store.
        if self.launch.allow_nix {
            self.mounted.extend(missing.iter().cloned());
            return Ok(());
        }
        self.placeholders(missing)?;
        for (count, item) in missing.iter().enumerate() {
            self.cancel.check()?;
            before_mount(
                count,
                &self.directory.join("store").join(item.file_name().unwrap()),
            )?;
            let name = item.file_name().unwrap().to_str().unwrap();
            let reply = (|| -> Result<String> {
                writeln!(
                    self.helper_input.as_mut().ok_or("helper not started")?,
                    "{name}"
                )?;
                self.helper_reply(Duration::from_secs(30))
            })()
            .map_err(Uncertain)?;
            if let Some(reason) = reply.strip_prefix("ERR ") {
                return Err(format!("could not mount {name}: {reason}").into());
            }
            if reply != "OK" {
                return Err(Uncertain("mount not acknowledged".into()).into());
            }
            self.mounted.insert(item.clone());
        }
        // An attached engine got the paths mounted when it attached; give it
        // these too, so containers can bind-mount them. A retry would not
        // offer it these paths again, so a failure here is uncertain.
        if self.docker {
            let parts = missing
                .iter()
                .map(|path| {
                    Ok(crate::scope_docker::Part::Grant(
                        File::open(path)?,
                        path.clone(),
                        true,
                    ))
                })
                .chain(
                    self.leases
                        .iter()
                        .map(|lease| Ok(crate::scope_docker::Part::Lease(lease.share()?))),
                )
                .collect::<Result<_>>()?;
            self.scope
                .as_ref()
                .ok_or("scope membership lost")?
                .docker(None, parts, &self.cancel)
                .map_err(Uncertain)?;
        }
        Ok(())
    }
    /// Record a failed mount, and stop the session only when its mounts are
    /// no longer known (see `Uncertain`).
    fn mount_failed(
        &mut self,
        error: Box<dyn std::error::Error + Send + Sync>,
        mut event: serde_json::Value,
    ) -> Box<dyn std::error::Error + Send + Sync> {
        let uncertain = error.is::<Uncertain>();
        event["stopped"] = uncertain.into();
        event["detail"] = error.to_string().into();
        self.event("mount-failure", event);
        if uncertain {
            self.stop();
        }
        error
    }
    /// Supplement explicit grants only through the current shared pins.
    pub(crate) fn bind_evaluation_paths(
        &self,
        evaluator: &mut crate::evaluator::Evaluator,
        tree: &Path,
    ) -> Result<()> {
        if let Some(binds) = &self.binds {
            binds.bind_launch(evaluator)?;
            if let Some(layout) = &self.layout {
                if let Some((root, extra)) = layout.evaluation_for(tree) {
                    // A configuration bind may have won over an explicit request.
                    // A revoked directory must never be opened by host path.
                    for path in [root, extra] {
                        let fd = binds.shared_directory(path)?;
                        if !evaluator.covers(path) {
                            evaluator.bind_pinned(fd, path.to_owned());
                        }
                    }
                }
            }
        }
        Ok(())
    }
    /// The goblin's network, for runtime port forwards: its own, or its
    /// scope's (ADR 0023).
    pub(crate) fn ports_network(&self) -> Result<Option<crate::ports::Network>> {
        let (user, net) = match (&self.network, &self.scope) {
            (Some(network), _) => (network.user.try_clone()?, network.net.try_clone()?),
            (None, Some(scope)) => (
                scope.namespaces.user.try_clone()?,
                scope.namespaces.net.try_clone()?,
            ),
            (None, None) => return Ok(None),
        };
        Ok(Some(crate::ports::Network {
            helper: self.launch.helper.clone(),
            user,
            net,
            directory: self.directory.clone(),
        }))
    }
    /// Bind the configured forwards, then reverses, as one batch, have the
    /// daemon admit it, then listen, all before the goblin's program starts
    /// (ADR 0023), so no goblin process can take a reverse's port first. A
    /// taken endpoint or a refusal fails the launch and names it.
    fn configured_mappings(&self) -> Result<crate::ports::Forwarder> {
        use goblins_runtime::ports::{Call, Direction};
        let (user, net) = match (&self.network, &self.scope) {
            (Some(network), _) => {
                let [user, net] = network.fds();
                (user, net)
            }
            (None, Some(scope)) => (scope.fds().0, scope.fds().1),
            (None, None) => return Err("port mappings need a network namespace".into()),
        };
        let keeper = crate::ports::Keeper::start(&self.launch.helper, user, net)?;
        let directory = self.directory.clone();
        let mut forwarder = crate::ports::Forwarder::new(
            Box::new(keeper),
            Box::new(move |event, fields| crate::logging::log_event(&directory, event, fields)),
        )?;
        let mut ids = vec![];
        let mut staged = vec![];
        let ports = &self.launch.ports;
        let configured = (ports.forward.iter().map(|text| (Direction::Forward, text)))
            .chain(ports.reverse.iter().map(|text| (Direction::Reverse, text)));
        // A failure drops the forwarder, which closes what was staged.
        for (direction, text) in configured {
            let (id, bound) = crate::ports::bind(&mut forwarder, direction, text).map_err(|e| {
                let kind = match direction {
                    Direction::Forward => "forward",
                    Direction::Reverse => "reverse",
                };
                format!("port {kind} {e}")
            })?;
            if bound.ipv4_only {
                crate::logging::log_event(
                    &self.directory,
                    "port-reverse-ipv4-only",
                    serde_json::json!({"spec": text, "goblin_port": bound.goblin_port}),
                );
            }
            ids.push(id);
            staged.push(bound);
        }
        let broker = self
            .scope_broker
            .as_ref()
            .ok_or("port mapping admission unavailable")?;
        match broker.admit_ports(staged, &self.cancel)? {
            Call::Listen => {}
            Call::Abort { reason } => return Err(format!("port mappings refused: {reason}").into()),
            _ => return Err("invalid port mapping admission".into()),
        }
        // Ready, then relaying only once the daemon committed them.
        // A failure is reported, never waited on: the launch ends with it.
        if let Err(error) = forwarder.listen(&ids) {
            let error = error.to_string();
            let _ = broker.fail_ports(error.clone());
            return Err(error.into());
        }
        match broker.confirm_ports(&self.cancel)? {
            Call::Commit => {
                if let Err(error) = forwarder.enable(&ids) {
                    let error = error.to_string();
                    let _ = broker.fail_ports(error.clone());
                    return Err(error.into());
                }
                Ok(forwarder)
            }
            Call::Abort { reason } => Err(format!("port mappings refused: {reason}").into()),
            _ => Err("invalid port mapping commit".into()),
        }
    }
    /// Evaluation-time network for a refresh: the goblin's own.
    fn evaluation_network(&self) -> crate::evaluator::Network {
        use crate::evaluator::Network;
        let namespaces = self
            .network
            .as_ref()
            .map(|n| {
                let [user, net] = n.fds();
                (user, net)
            })
            .or_else(|| self.scope.as_ref().map(|s| (s.fds().0, s.fds().1)));
        match namespaces {
            Some((user, net)) if self.launch.pasta.is_some() => Network::Goblin {
                user,
                net,
                resolv: self.directory.join("resolv.conf"),
            },
            _ => Network::None,
        }
    }
    fn evaluator(&self) -> Result<crate::evaluator::Evaluator> {
        crate::evaluator::Evaluator::new(
            &self.directory,
            &self.launch.bwrap,
            self.launch.env.get("SSL_CERT_FILE").map(String::as_str),
            self.evaluation_network(),
            // Refresh evaluation never builds before approval, and an
            // approved candidate evaluated without IFD needs none after.
            false,
        )
    }
    /// Evaluate the workspace flake as the next dev shell generation, as a
    /// refresh and a diff both do. Stores nothing; the evaluator's scratch
    /// directory is reused, which is safe because the worker is serial.
    fn evaluate_candidate(
        &self,
        changes: &goblins_runtime::devshell::Changes,
        cancel: &Cancellation,
    ) -> Result<crate::devshell::Candidate> {
        let current = self
            .launch
            .dev_shell
            .as_ref()
            .ok_or("this sandbox was not started with a dev shell")?;
        let cwd = self.launch.cwd.as_ref().ok_or(
            "dev shell refresh and diff are not supported with a daemon --workspace snapshot",
        )?;
        let mut evaluator = self.evaluator()?;
        self.bind_evaluation_paths(
            &mut evaluator,
            &crate::evaluator::source_tree(&current.path),
        )?;
        let tree =
            crate::devshell::visible_tree(&current.path, cwd, |tree| evaluator.covers(tree))?;
        // A flake whose evaluation never ends must not keep the request
        // pending until someone denies it.
        let cancel = cancel.with_limit(evaluation_limit());
        crate::devshell::candidate(
            current,
            changes,
            &evaluator,
            &[tree],
            evaluator.git(),
            &self.directory,
            &cancel,
        )
        // Report a timeout or cancellation, not the interrupted command.
        .map_err(|e| cancel.check().err().unwrap_or(e))
    }
    /// Evaluate the workspace flake as the next dev shell generation. Returns
    /// the structured approval preview and the candidate's identity.
    pub fn prepare_refresh(
        &mut self,
        changes: &goblins_runtime::devshell::Changes,
        cancel: &Cancellation,
    ) -> Result<(serde_json::Value, String)> {
        self.candidate = None;
        let candidate = self.evaluate_candidate(changes, cancel)?;
        let current = self.launch.dev_shell.as_ref().ok_or("no dev shell")?;
        let result = (
            serde_json::to_value(&candidate.preview)?,
            candidate.identity(&current.attr),
        );
        // Keep the candidate's source through approval and application.
        self.root(&candidate.root)?;
        self.candidate = Some(candidate);
        Ok(result)
    }
    /// The approval preview a refresh with `changes` would show, without a
    /// request: nothing is stored, rooted, written or mounted, and a pending
    /// refresh's candidate is left alone.
    pub fn diff_refresh(
        &self,
        changes: &goblins_runtime::devshell::Changes,
        cancel: &Cancellation,
    ) -> Result<serde_json::Value> {
        let candidate = self.evaluate_candidate(changes, cancel)?;
        Ok(serde_json::to_value(&candidate.preview)?)
    }
    /// Build, mount and publish the prepared candidate as the current
    /// generation. Running processes keep their environment; the agent
    /// sources the new `env.sh`.
    pub fn apply_refresh(&mut self) -> Result<()> {
        let candidate = self
            .candidate
            .take()
            .ok_or("no prepared dev shell refresh")?;
        let current = self.launch.dev_shell.as_ref().ok_or("no dev shell")?;
        let evaluator = self.evaluator()?;
        let next = crate::devshell::apply(
            current,
            candidate,
            &evaluator,
            &self.directory,
            &self.cancel,
        )?;
        self.root(&next.source)?;
        let closure = self.closure(std::slice::from_ref(&next.profile))?;
        let missing = closure
            .difference(&self.mounted)
            .cloned()
            .collect::<BTreeSet<_>>();
        if let Err(error) = self.mount_paths(&missing, &mut |_, _| Ok(())) {
            return Err(self.mount_failed(error, serde_json::json!({"devshell":next.generation})));
        }
        let directory = self.directory.join("devshell");
        fs::write(directory.join("env.sh.next"), &next.script)?;
        fs::rename(directory.join("env.sh.next"), directory.join("env.sh"))?;
        self.event(
            "devshell",
            serde_json::json!({"generation":next.generation,"profile":next.profile}),
        );
        self.launch.dev_shell = Some(next);
        Ok(())
    }
    /// Build a flake app from the current trusted generation and mount its
    /// closure. Returns the validated program path and the generation. It
    /// grants no new trust: the host launched or approved this source and lock.
    pub fn run_app(&mut self, name: &str, cancel: &Cancellation) -> Result<(PathBuf, u32)> {
        let current = self
            .launch
            .dev_shell
            .as_ref()
            .ok_or("this sandbox was not started with a dev shell")?;
        let cwd = self
            .launch
            .cwd
            .as_ref()
            .ok_or("flake run is not supported with a daemon --workspace snapshot")?;
        let mut evaluator = self.evaluator()?;
        self.bind_evaluation_paths(
            &mut evaluator,
            &crate::evaluator::source_tree(&current.path),
        )?;
        let tree =
            crate::devshell::visible_tree(&current.path, cwd, |tree| evaluator.covers(tree))?;
        let app = crate::devshell::app(
            current,
            name,
            &evaluator,
            &[tree],
            &self.directory,
            &cancel.with_limit(evaluation_limit()),
            cancel,
        )
        .map_err(|e| cancel.check().err().unwrap_or(e))?;
        let generation = current.generation;
        let closure = self.closure(&app.outputs)?;
        let missing = closure
            .difference(&self.mounted)
            .cloned()
            .collect::<BTreeSet<_>>();
        if let Err(error) = self.mount_paths(&missing, &mut |_, _| Ok(())) {
            return Err(self.mount_failed(error, serde_json::json!({"app":name})));
        }
        self.event(
            "flake-run",
            serde_json::json!({"app":name,"program":app.program,"generation":generation}),
        );
        Ok((app.program, generation))
    }
    pub fn docker_enabled(&self) -> bool {
        self.docker
    }
    /// Attach this sandbox to its scope's shared Docker engine.
    pub fn enable_docker(&mut self) -> Result<()> {
        if self.docker_enabled() {
            return Ok(());
        }
        let selected = self
            .scope
            .clone()
            .ok_or("Docker requires a scope; start this goblin in a scope with docker.enable")?;
        if !selected.definition.docker {
            return Err(format!("scope '{}' does not enable Docker", selected.name).into());
        }
        let config = self
            .launch
            .docker
            .clone()
            .ok_or("Docker runtime unavailable")?;
        if let Some(client) = &config.client
            && !self.launch.initial_packages.contains(client)
        {
            self.grant("docker-client", Some(client))?;
        }
        let package = |p: &Path| {
            p.parent()
                .and_then(Path::parent)
                .map(Path::to_path_buf)
                .ok_or("invalid executable path")
        };
        let closure = self.closure(&[package(&config.daemon)?, package(&self.launch.helper)?])?;
        self.placeholders(&closure)?;
        let mut filesystem = self.docker_filesystem.clone();
        let binds = self.binds.as_ref().unwrap();

        let mut grants: Vec<(File, PathBuf, bool)> = binds
            .mounts()
            .map(crate::binds::Mount::docker_grant)
            .collect::<std::io::Result<_>>()?;
        // With an explicit cwd, /workspace is only an unused scratch alias.
        // Real snapshots must identify the same pinned workspace when sharing.
        if self.launch.cwd.is_none() {
            grants.push((
                self.workspace.as_ref().unwrap().file.try_clone()?,
                "/workspace".into(),
                false,
            ));
        }
        for (source, destination) in crate::sandbox_etc::launch_mounts(&self.launch)? {
            grants.push((File::open(source)?, destination, true));
        }
        for path in self.mounted.union(&closure) {
            grants.push((File::open(path)?, path.clone(), true));
        }
        for path in self.mounted.union(&closure) {
            filesystem.extend([
                "--ro-bind".into(),
                path.display().to_string(),
                path.display().to_string(),
            ]);
        }
        let mut parts = crate::scope_docker::filesystem(&filesystem)?;
        parts.extend(
            grants
                .into_iter()
                .map(|(file, dest, ro)| crate::scope_docker::Part::Grant(file, dest, ro)),
        );
        for lease in &self.leases {
            parts.push(crate::scope_docker::Part::Lease(lease.share()?));
        }
        let engine_socket = selected.docker(
            Some(goblins_runtime::scope::DockerConfig {
                bwrap: self.launch.bwrap.clone(),
                helper: self.launch.helper.clone(),
                daemon: config.daemon,
            }),
            parts,
            &self.cancel,
        )?;
        let socket = self.directory.join("docker-socket/docker.sock");
        let staged = self.directory.join("docker-socket/next.sock");
        if let Err(error) =
            fs::hard_link(engine_socket, &staged).and_then(|_| fs::rename(&staged, socket))
        {
            let _ = selected.detach_docker(&self.cancel);
            return Err(error.into());
        }
        self.docker = true;
        self.docker_attached.store(true, Ordering::SeqCst);
        self.event("docker-enabled", serde_json::json!({"scope":selected.name}));
        Ok(())
    }
    pub fn alive(&mut self) -> bool {
        if self.scope.as_ref().is_some_and(|scope| !scope.alive()) {
            if let (Some(broker), Some(scope)) = (&self.scope_broker, &self.launch.scope) {
                // Keep critical scope failure separate from worker backpressure.
                let _ = broker.scope_failures.try_send(scope.name.clone());
            }
            self.exit_code = Some(1);
            return false;
        }
        match self.helper.as_mut().map(Child::try_wait) {
            Some(Ok(None)) => true,
            Some(Ok(Some(status))) => {
                self.exit_code = status.code();
                false
            }
            _ => false,
        }
    }
    pub(crate) fn exit_watch(&self) -> Result<OwnedFd> {
        let pid = self.helper_pid().ok_or("helper not started")?;
        Ok(unix::owned(unsafe {
            libc::syscall(libc::SYS_pidfd_open, pid, 0) as i32
        })?)
    }
    pub fn helper_pid(&self) -> Option<u32> {
        self.helper.as_ref().map(Child::id)
    }
    pub fn stop(&mut self) {
        let deadline = Instant::now() + Duration::from_secs(2);
        self.network.take();
        // EOF lets the helper kill the sandbox and wait for Bubblewrap to reap
        // it. Bound this handshake: a stuck mount must not block shutdown.
        self.helper_input.take();
        self.path_control.take();
        if let Some(mut helper) = self.helper.take() {
            if let Ok(Some(status)) = helper.try_wait() {
                // Scope failure already has its required exit code. Cleanup's
                // SIGKILL must not overwrite an outcome observed by alive().
                self.exit_code = self.exit_code.or(status.code());
            } else {
                while matches!(helper.try_wait(), Ok(None)) {
                    if std::time::Instant::now() >= deadline {
                        // Parent-death teardown remains the fallback for a
                        // helper that cannot finish its current operation.
                        let _ = helper.kill();
                        break;
                    }
                    std::thread::sleep(Duration::from_millis(5));
                }
                let _ = helper.wait();
            }
        }
        self.host_store.take();
        // Before this session lets go of what the box used.
        if let Some(storage) = self.box_storage.take()
            && let Err(error) = storage.remove()
        {
            self.event(
                "box-not-removed",
                serde_json::json!({"detail":error.to_string()}),
            );
        }
        let deadline = Instant::now() + goblins_runtime::scope::RELEASE_TIMEOUT;
        // Leave ends this connection's Docker lease and cleans its namespace.
        // The scope retains all donor resources until its engine has stopped.
        let leaving = self
            .scope
            .as_ref()
            .is_some_and(|scope| scope.begin_leave().is_ok());
        self.docker = false;
        if leaving {
            if let Some(scope) = &self.scope {
                if let Err(error) = scope.finish_leave(deadline) {
                    eprintln!("scope shutdown: {error}");
                }
            }
        }
        self.scope.take();
        self.docker_attached.store(false, Ordering::SeqCst);
        self.helper_output.take();
        self.event("stopped", serde_json::json!({}));
    }
}
impl Drop for Session {
    fn drop(&mut self) {
        self.stop();
    }
}

#[cfg(test)]
pub(crate) mod tests;
