//! Host-trusted flake dev shells (ADR 0007). The host snapshots the flake
//! source into the store and evaluates that immutable copy, so later workspace
//! edits never change what a sandbox received at launch.
use crate::Result;
use crate::evaluator::Evaluator;
use crate::evaluator::source_tree;
use crate::process::Cancellation;
use crate::session::containing_store_output;
use crate::session::store_path;
use goblins_protocol::contract::{
    self, DevShellAttention as Attention, DevShellEnvChange as EnvChange,
    DevShellFileChange as FileChange, DevShellIncoming as Incoming, DevShellLocked as Locked,
    DevShellPreview as Preview,
};
use goblins_runtime::devshell::parse_reference;
use serde_json::Value;
use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::{OsStr, OsString},
    fs::{self, OpenOptions},
    io::Read,
    os::unix::fs::OpenOptionsExt,
    path::{Path, PathBuf},
};

/// A worktree's `.git` file names one directory.
const MAX_GIT_FILE_BYTES: u64 = 4096;
const MAX_LOCK_BYTES: u64 = 4 * 1024 * 1024;
const MAX_ENVIRONMENT_BYTES: u64 = 64 * 1024 * 1024;
/// `nix develop` never exports these into the dev shell.
const NIX_IGNORED: &[&str] = &[
    "BASHOPTS",
    "HOME",
    "NIX_BUILD_TOP",
    "NIX_ENFORCE_PURITY",
    "NIX_LOG_FD",
    "NIX_REMOTE",
    "PPID",
    "SHELL",
    "SHELLOPTS",
    "SSL_CERT_DIR",
    "SSL_CERT_FILE",
    "NIX_SSL_CERT_FILE",
    "TEMP",
    "TEMPDIR",
    "TERM",
    "TMP",
    "TMPDIR",
    "TZ",
    "UID",
];
/// Sandbox plumbing a dev shell may not replace.
const RESERVED: &[&str] = &[
    "BASH_ENV",
    "DOCKER_HOST",
    "ENV",
    "LC_ALL",
    "LOGNAME",
    "OLDPWD",
    "PWD",
    "PYTHONNOUSERSITE",
    "SHLVL",
    "USER",
    "_",
];
/// Search paths combined with the sandbox's own value, dev shell first.
pub const PREPENDED: &[&str] = &["PATH", "PKG_CONFIG_PATH", "XDG_DATA_DIRS"];

/// Nix system for dev shell attributes, as for the pinned package catalog.
const SYSTEM: &str = "x86_64-linux";
const MAX_DIFF_BYTES: usize = 128 * 1024;

use goblins_runtime::devshell::{Changes, DevShell, Summary, identity};

/// Launch and refresh never write or update the workspace lock.
fn nix(subcommand: &[&str]) -> Vec<OsString> {
    subcommand
        .iter()
        .chain(&["--no-update-lock-file", "--no-write-lock-file"])
        .map(OsString::from)
        .collect()
}

fn read_bounded(path: &Path, limit: u64, what: &str) -> Result<Vec<u8>> {
    let file = OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NONBLOCK | libc::O_NOFOLLOW)
        .open(path)
        .map_err(|e| format!("cannot open {what}: {e}"))?;
    if !file.metadata()?.is_file() {
        return Err(format!("{what} must be a regular file").into());
    }
    let mut bytes = Vec::new();
    file.take(limit + 1).read_to_end(&mut bytes)?;
    if bytes.len() as u64 > limit {
        return Err(format!("{what} exceeds {} MiB", limit / (1024 * 1024)).into());
    }
    Ok(bytes)
}

fn read_lock(flake: &Path) -> Result<Value> {
    Ok(serde_json::from_slice(&read_bounded(
        &flake.join("flake.lock"),
        MAX_LOCK_BYTES,
        "flake.lock",
    )?)?)
}

/// Copy a flake into the store through the evaluator and return the store
/// root, the flake directory within it and whether it declares nixConfig.
/// With `complete`, the source's `flake.lock` must lock everything: Nix
/// silently fetches and uses inputs missing from the lock even with
/// `--no-update-lock-file`.
fn snapshot(
    evaluator: &Evaluator,
    flake: &OsStr,
    visible: &[PathBuf],
    complete: bool,
    directory: &Path,
    cancel: &Cancellation,
) -> Result<(PathBuf, PathBuf, bool)> {
    let mut args = nix(&["flake", "metadata", "--json"]);
    args.push(flake.into());
    let metadata: Value = serde_json::from_str(&evaluator.nix(&args, visible, directory, cancel)?)?;
    // nixConfig is never applied; Nix reports that it ignored it.
    let config = fs::read_to_string(directory.join("command.err"))
        .unwrap_or_default()
        .contains("ignoring untrusted flake configuration");
    let source = metadata["path"]
        .as_str()
        .ok_or("flake metadata has no source path")?;
    // Since Nix 2.35, metadata names a Git flake's source without copying it
    // to the store; prefetching copies it to the same path.
    if fs::symlink_metadata(source).is_err() {
        let mut args = nix(&["flake", "prefetch", "--json"]);
        args.push(flake.into());
        let prefetched: Value =
            serde_json::from_str(&evaluator.nix(&args, visible, directory, cancel)?)?;
        if prefetched["storePath"].as_str() != Some(source) {
            return Err(format!(
                "flake source changed during evaluation: metadata named {source}, prefetch copied {}",
                prefetched["storePath"]
            )
            .into());
        }
    }
    let root = store_path(Path::new(source)).map_err(|e| format!("flake source {source}: {e}"))?;
    let flake = match metadata["locked"]["dir"].as_str() {
        Some(dir) if !dir.is_empty() => {
            if Path::new(dir)
                .components()
                .any(|c| !matches!(c, std::path::Component::Normal(_)))
            {
                return Err("invalid flake subdirectory".into());
            }
            root.join(dir)
        }
        _ => root.clone(),
    };
    if complete {
        check_complete(&flake, &metadata["locks"])?;
    }
    Ok((root, flake, config))
}

/// Fail unless the snapshot's `flake.lock` is the lock Nix evaluated with,
/// `locks` from `nix flake metadata`.
fn check_complete(flake: &Path, locks: &Value) -> Result<()> {
    let lock = read_lock(flake)
        .map_err(|e| format!("{e}; the flake source must contain a complete flake.lock"))?;
    if *locks != lock {
        let mut changed = Vec::new();
        changed_paths(&lock, locks, "", &mut changed, 5);
        return Err(format!(
            "flake.lock does not lock everything flake.nix uses (changed: {})",
            changed.join(", ")
        )
        .into());
    }
    Ok(())
}

/// `path:` reference to a flake in a source tree. A flake in a subdirectory
/// keeps the whole tree as its source (`?dir=`), so it can still use files
/// outside its directory, as with ordinary Nix.
fn flake_ref(root: &Path, flake: &Path) -> String {
    let dir = flake
        .strip_prefix(root)
        .map(|d| d.to_string_lossy().into_owned())
        .unwrap_or_default();
    if dir.is_empty() {
        return format!("path:{}", root.display());
    }
    let encoded: String = dir
        .bytes()
        .map(|b| {
            if b.is_ascii_alphanumeric() || b"-._~/".contains(&b) {
                (b as char).to_string()
            } else {
                format!("%{b:02X}")
            }
        })
        .collect();
    format!("path:{}?dir={encoded}", root.display())
}

fn installable(root: &Path, flake: &Path, attr: &str) -> String {
    format!("{}#devShells.{SYSTEM}.{attr}", flake_ref(root, flake))
}

/// Package name and version from a store name such as `hello-2.12.3`.
fn package(name: &str) -> (String, String) {
    let bytes = name.as_bytes();
    match (1..bytes.len()).find(|&i| bytes[i - 1] == b'-' && bytes[i].is_ascii_digit()) {
        Some(i) => (name[..i - 1].into(), name[i..].into()),
        None => (name.into(), String::new()),
    }
}

fn store_name(path: &str) -> &str {
    let base = path.rsplit('/').next().unwrap_or(path);
    base.get(33..).unwrap_or(base)
}

/// Direct inputs and environment of the dev shell derivation, without
/// building anything.
fn summarize(
    evaluator: &Evaluator,
    installable: &str,
    directory: &Path,
    cancel: &Cancellation,
) -> Result<Summary> {
    let mut args = nix(&["derivation", "show"]);
    args.push(installable.into());
    let shown: Value = serde_json::from_str(&evaluator.nix(&args, &[], directory, cancel)?)?;
    // Format 4 nests derivations and uses basenames; older formats do not.
    let derivations = shown.get("derivations").unwrap_or(&shown);
    let (path, derivation) = derivations
        .as_object()
        .and_then(|d| d.iter().next())
        .ok_or("dev shell has no derivation")?;
    let inputs: Vec<&str> = match derivation["inputs"]["drvs"].as_object() {
        Some(drvs) => drvs.keys().map(String::as_str).collect(),
        None => derivation["inputDrvs"]
            .as_object()
            .map(|d| d.keys().map(String::as_str).collect())
            .unwrap_or_default(),
    };
    let mut packages: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    for input in inputs {
        let (name, version) = package(store_name(input).trim_end_matches(".drv"));
        packages.entry(name).or_default().insert(version);
    }
    let env = derivation["env"]
        .as_object()
        .map(|e| {
            e.iter()
                .filter_map(|(k, v)| Some((k.clone(), v.as_str()?.to_string())))
                .collect()
        })
        .unwrap_or_default();
    let path = if path.starts_with('/') {
        path.clone()
    } else {
        format!("/nix/store/{path}")
    };
    Ok(Summary {
        packages,
        env,
        derivation: path.into(),
    })
}

/// The realized environment: its store path, exported variables and script.
type Environment = (PathBuf, Vec<(String, String)>, String);

/// Build (or fetch) and read the dev shell environment.
fn realize(
    evaluator: &Evaluator,
    installable: &str,
    link: &Path,
    reference: &str,
    directory: &Path,
    cancel: &Cancellation,
) -> Result<Environment> {
    let mut args = nix(&["print-dev-env", "--json"]);
    args.extend(["--profile".into(), link.into(), installable.into()]);
    evaluator.nix(&args, &[], directory, cancel).map_err(|e| {
        format!(
            "could not evaluate dev shell {reference}: {}",
            cause(&e.to_string())
        )
    })?;
    let profile = store_path(&fs::canonicalize(link)?)?;
    let environment: Value = serde_json::from_slice(&read_bounded(
        &profile,
        MAX_ENVIRONMENT_BYTES,
        "dev shell environment",
    )?)?;
    let (variables, script) = environment_of(&environment, reference)?;
    Ok((profile, variables, script))
}

/// The flake's source tree, which evaluation sees, if it lies inside the
/// sandbox's working directory `cwd`. Evaluation may see only what the
/// sandbox itself can see.
///
/// A goblin with a worktree folder also sees it, so the tree of a worktree of
/// its repository is visible too. Explicit launch grants also qualify.
pub fn visible_tree(
    flake: &Path,
    cwd: &Path,
    folder: Option<&Path>,
    evaluator: Option<&Evaluator>,
) -> Result<PathBuf> {
    let tree = source_tree(flake);
    if !tree.starts_with(cwd)
        && !folder.is_some_and(|f| tree.starts_with(f))
        && !evaluator.is_some_and(|e| e.covers(&tree))
    {
        return Err(format!(
            "the flake's source tree {} is outside the sandbox's working directory {}\n  \
             start the sandbox in {} or a directory containing it",
            tree.display(),
            cwd.display(),
            tree.display()
        )
        .into());
    }
    Ok(tree)
}

/// The Git administrative directory of a linked worktree at `tree`, when
/// evaluation does not see it: the tree's `.git` file names
/// `CHECKOUT/.git/worktrees/ID` outside the tree on its first line, and the
/// tree is not in the goblin's worktree folder, whose launches get the
/// checkout's `.git` (`crate::worktrees::evaluator_git`). The flag says
/// whether that path is absolute, as worktree detection at launch requires.
/// None for anything else, including unreadable or malformed input.
fn unseen_worktree(tree: &Path, folder: Option<&Path>) -> Option<(PathBuf, bool)> {
    if folder.is_some_and(|f| tree.starts_with(f)) {
        return None;
    }
    // The tree may be writable by a goblin: open without following a link,
    // without blocking, and read a bounded amount.
    let text = read_bounded(&tree.join(".git"), MAX_GIT_FILE_BYTES, ".git").ok()?;
    let line = std::str::from_utf8(&text).ok()?.lines().next()?;
    let named = Path::new(line.strip_prefix("gitdir:")?.trim());
    // Git may write a relative path (worktree.useRelativePaths): resolve its
    // `..` lexically, as the path names a directory and not a link.
    let mut resolved = PathBuf::new();
    for part in tree.join(named).components() {
        match part {
            std::path::Component::ParentDir => {
                resolved.pop();
            }
            std::path::Component::CurDir => (),
            part => resolved.push(part),
        }
    }
    let linked = resolved
        .parent()
        .filter(|p| p.file_name().is_some_and(|n| n == "worktrees"))
        .and_then(Path::parent)
        .is_some_and(|p| p.file_name().is_some_and(|n| n == ".git"));
    (linked && !resolved.starts_with(tree)).then_some((resolved, named.is_absolute()))
}

/// Snapshot and evaluate a dev shell for a host launch in the evaluator
/// sandbox. `cwd` is the sandbox's working directory, which must contain the
/// flake's source tree. `directory` is the session's private host directory;
/// it receives the evaluator state and the environment GC root.
pub fn prepare(
    reference: &str,
    cwd: &Path,
    folder: Option<&Path>,
    evaluator: &Evaluator,
    directory: &Path,
    cancel: &Cancellation,
) -> Result<DevShell> {
    let (path, attr) = parse_reference(reference)?;
    let attr = attr.unwrap_or("default").to_string();
    if !fs::metadata(&path)?.is_dir() {
        return Err(format!("dev shell flake {} is not a directory", path.display()).into());
    }
    let visible = [visible_tree(&path, cwd, folder, Some(evaluator))?];
    let (root, flake, _) = snapshot(
        evaluator,
        path.as_os_str(),
        &visible,
        true,
        directory,
        cancel,
    )
    .map_err(|e| {
        let lock = "lock the flake on the host first (for a Git flake, flake.lock must be tracked)";
        // First, and the remedy before the path of any length, as launch
        // details keep only their beginning.
        match unseen_worktree(&visible[0], folder) {
            Some((repository, absolute)) => format!(
                "the flake is in a Git linked worktree whose repository evaluation does not see: {}\n  repository: {}\n{e}\n  {lock}",
                if absolute {
                    "launch in it as DIRECTORY/REPO/NAME of a goblin's mkGoblins worktrees.directory, or launch from the main checkout"
                } else {
                    "launch from the main checkout: a worktree with a relative gitdir is not detected at launch"
                },
                repository.display(),
            ),
            None => format!("{e}\n  {lock}"),
        }
    })?;
    let lock = read_lock(&flake)?;
    let installable = installable(&root, &flake, &attr);
    let summary = summarize(evaluator, &installable, directory, cancel).map_err(|e| {
        format!(
            "could not evaluate dev shell {reference}: {}",
            cause(&e.to_string())
        )
    })?;
    let link = evaluator.roots().join("devshell-1");
    let (profile, variables, script) =
        realize(evaluator, &installable, &link, reference, directory, cancel)?;
    Ok(DevShell {
        reference: reference.into(),
        path,
        attr,
        generation: 1,
        source: root,
        flake,
        lock,
        profile,
        variables,
        script,
        summary,
    })
}

/// Paths (dotted) where two JSON values differ, at most `limit` of them.
fn changed_paths(old: &Value, new: &Value, prefix: &str, out: &mut Vec<String>, limit: usize) {
    if out.len() >= limit || old == new {
        return;
    }
    match (old, new) {
        (Value::Object(a), Value::Object(b)) => {
            let keys: BTreeSet<_> = a.keys().chain(b.keys()).collect();
            for key in keys {
                let path = if prefix.is_empty() {
                    key.clone()
                } else {
                    format!("{prefix}.{key}")
                };
                changed_paths(
                    a.get(key).unwrap_or(&Value::Null),
                    b.get(key).unwrap_or(&Value::Null),
                    &path,
                    out,
                    limit,
                );
            }
        }
        _ => out.push(if prefix.is_empty() {
            "(file)".into()
        } else {
            prefix.into()
        }),
    }
}

/// Fail unless the workspace lock is the sandbox's trusted lock. Only a
/// host-launched or host-approved lock is trusted.
pub fn check_lock(current: &DevShell) -> Result<()> {
    let workspace = read_lock(&current.path).map_err(|e| {
        format!(
            "{e}\n  flake.lock must be the trusted lock for this sandbox\n  \
             revert: goblin devshell restore-lock"
        )
    })?;
    if workspace == current.lock {
        return Ok(());
    }
    let mut changed = Vec::new();
    changed_paths(&current.lock, &workspace, "", &mut changed, 5);
    Err(format!(
        "flake.lock differs from the trusted lock for this sandbox\n  changed: {}\n  \
         revert:  goblin devshell restore-lock\n  \
         then:    goblin devshell refresh --update INPUT (or --lock for new inputs)",
        changed.join(", ")
    )
    .into())
}

/// Reject lock entries that reach host files or credentialed transports, or
/// that are not locked to content.
pub fn validate_lock(lock: &Value) -> Result<()> {
    let nodes = lock["nodes"].as_object().ok_or("flake.lock has no nodes")?;
    let mut problems = Vec::new();
    for (name, node) in nodes {
        if node.get("locked").is_none() {
            // The root node and follows-only nodes have nothing to fetch.
            continue;
        }
        let locked = &node["locked"];
        let url = locked["url"].as_str().unwrap_or_default();
        let kind = locked["type"].as_str().unwrap_or_default();
        let path = locked["path"].as_str().unwrap_or_default();
        let relative = kind == "path"
            && !path.starts_with('/')
            && Path::new(path).components().all(|c| {
                matches!(
                    c,
                    std::path::Component::Normal(_) | std::path::Component::CurDir
                )
            });
        let allowed = match kind {
            "github" | "gitlab" | "sourcehut" => true,
            "git" | "tarball" | "file" => url.starts_with("https://"),
            "path" => relative || path.starts_with("/nix/store/"),
            _ => false,
        };
        if !allowed {
            problems.push(format!(
                "{name}: {kind} input {}",
                if url.is_empty() { path } else { url }
            ));
        } else if locked["narHash"].as_str().is_none() && !relative {
            problems.push(format!("{name}: not locked to a narHash"));
        }
    }
    if problems.is_empty() {
        Ok(())
    } else {
        Err(format!(
            "flake.lock has inputs a refresh cannot use (only locked https forges, \
             tarballs, store paths and paths inside the flake are allowed):\n  {}",
            problems.join("\n  ")
        )
        .into())
    }
}

/// A refresh candidate: evaluated and summarized, not yet built or trusted.
pub struct Candidate {
    pub generation: u32,
    pub root: PathBuf,
    pub flake: PathBuf,
    pub lock: Value,
    pub summary: Summary,
    pub preview: Preview,
}
impl Candidate {
    pub fn identity(&self, attr: &str) -> String {
        identity(&self.flake, attr, &self.lock)
    }
}

fn copy_tree(from: &Path, to: &Path, cancel: &Cancellation) -> Result<()> {
    fs::create_dir(to)?;
    for entry in fs::read_dir(from)? {
        cancel.check()?;
        let entry = entry?;
        let target = to.join(entry.file_name());
        let kind = entry.file_type()?;
        if kind.is_dir() {
            copy_tree(&entry.path(), &target, cancel)?;
        } else if kind.is_symlink() {
            std::os::unix::fs::symlink(fs::read_link(entry.path())?, &target)?;
        } else {
            fs::copy(entry.path(), &target)?;
            // Store files are read-only; Nix must be able to rewrite the lock.
            use std::os::unix::fs::PermissionsExt;
            let mode = fs::metadata(&target)?.permissions().mode();
            fs::set_permissions(&target, fs::Permissions::from_mode(0o644 | (mode & 0o111)))?;
        }
    }
    Ok(())
}

/// Evaluate the workspace flake as a refresh candidate in the evaluator
/// sandbox. `visible` is the flake's source tree, which must already be
/// visible to the sandbox.
pub fn candidate(
    current: &DevShell,
    changes: &Changes,
    evaluator: &Evaluator,
    visible: &[PathBuf],
    git: Option<&Path>,
    directory: &Path,
    cancel: &Cancellation,
) -> Result<Candidate> {
    check_lock(current)?;
    // With --lock or --update the candidate lock is computed below and
    // checked for completeness then.
    let relock = changes.update.is_some() || changes.lock;
    let (mut root, mut flake, mut config) = snapshot(
        evaluator,
        current.path.as_os_str(),
        visible,
        !relock,
        directory,
        cancel,
    )
    .map_err(|e| {
        format!(
            "{e}\n  lock new inputs: goblin devshell refresh --lock\n  \
             update inputs:   goblin devshell refresh --update [INPUT...]"
        )
    })?;
    if relock {
        // Compute the candidate lock in a private copy; the workspace lock
        // changes only after approval.
        // Copy the whole source tree, so a subdirectory flake keeps it.
        let work = evaluator.work();
        let _ = fs::remove_dir_all(&work);
        copy_tree(&root, &work, cancel)?;
        let target = flake_ref(&work, &work.join(flake.strip_prefix(&root)?));
        let mut args: Vec<OsString> = match &changes.update {
            Some(inputs) => ["flake", "update"]
                .iter()
                .map(OsString::from)
                .chain(inputs.iter().map(OsString::from))
                .chain(["--flake".into(), target.clone().into()])
                .collect(),
            None => ["flake", "lock"]
                .iter()
                .map(OsString::from)
                .chain([target.clone().into()])
                .collect(),
        };
        args.push("--quiet".into());
        evaluator
            .nix(&args, &[], directory, cancel)
            .map_err(|e| format!("could not update flake.lock: {}", cause(&e.to_string())))?;
        (root, flake, config) =
            snapshot(evaluator, OsStr::new(&target), &[], true, directory, cancel)?;
        let _ = fs::remove_dir_all(&work);
    }
    let lock = read_lock(&flake)?;
    validate_lock(&lock)?;
    let installable = installable(&root, &flake, &current.attr);
    let summary = summarize(evaluator, &installable, directory, cancel)
        .map_err(|e| format!("could not evaluate dev shell: {}", cause(&e.to_string())))?;
    let mut args: Vec<OsString> = ["build", "--dry-run", "--no-link", "--log-format", "raw"]
        .iter()
        .map(OsString::from)
        .collect();
    args.push(format!("{}^*", summary.derivation.display()).into());
    evaluator.nix(&args, &[], directory, cancel)?;
    let cost = cost(
        &fs::read_to_string(directory.join("command.err")).unwrap_or_default(),
        &summary.derivation,
    );
    let generation = current.generation + 1;
    let preview = preview(
        current,
        generation,
        &lock,
        &summary,
        &cost,
        config,
        // Compare whole source trees: a subdirectory flake may use files
        // outside its directory.
        source_diff(
            git,
            &current.source,
            &root,
            &flake.strip_prefix(&root)?.join("flake.lock"),
        ),
    );
    Ok(Candidate {
        generation,
        root,
        flake,
        lock,
        summary,
        preview,
    })
}

/// Build and read an approved candidate, as the sandbox's next generation.
pub fn apply(
    current: &DevShell,
    candidate: Candidate,
    evaluator: &Evaluator,
    directory: &Path,
    cancel: &Cancellation,
) -> Result<DevShell> {
    let installable = installable(&candidate.root, &candidate.flake, &current.attr);
    let link = evaluator
        .roots()
        .join(format!("devshell-{}", candidate.generation));
    let (profile, variables, script) = realize(
        evaluator,
        &installable,
        &link,
        &current.reference,
        directory,
        cancel,
    )?;
    Ok(DevShell {
        reference: current.reference.clone(),
        path: current.path.clone(),
        attr: current.attr.clone(),
        generation: candidate.generation,
        source: candidate.root,
        flake: candidate.flake,
        lock: candidate.lock,
        profile,
        variables,
        script,
        summary: candidate.summary,
    })
}

/// A flake app resolved like `nix run`: the program to execute and the built
/// outputs whose closure must be mounted.
#[derive(Debug)]
pub struct App {
    pub program: PathBuf,
    pub outputs: Vec<PathBuf>,
}

/// The store output a path inside the store belongs to, if the path has no
/// `..` or other indirection.
fn owning_store_path(path: &Path) -> Option<PathBuf> {
    if !path
        .components()
        .skip(1)
        .all(|c| matches!(c, std::path::Component::Normal(_)))
    {
        return None;
    }
    containing_store_output(path)
}

/// Resolve and build app `name` from the sandbox's trusted generation, as
/// `nix run` does: `apps.<system>.<name>`, whose program must be an output
/// of its derivation, else `packages.<system>.<name>` with its main program
/// under `bin/`. The workspace flake must still equal the trusted generation,
/// so nothing untrusted is evaluated past the snapshot, and an agent never
/// silently runs an app older than its edits. `evaluate` bounds evaluation;
/// building uses `build`.
pub fn app(
    current: &DevShell,
    name: &str,
    evaluator: &Evaluator,
    visible: &[PathBuf],
    directory: &Path,
    evaluate: &Cancellation,
    build: &Cancellation,
) -> Result<App> {
    if parse_reference(&format!("/#{name}")).is_err() {
        return Err("invalid app name".into());
    }
    check_lock(current)?;
    let timed = |e: Box<dyn std::error::Error + Send + Sync>| evaluate.check().err().unwrap_or(e);
    let (root, _, _) = snapshot(
        evaluator,
        current.path.as_os_str(),
        visible,
        false,
        directory,
        evaluate,
    )
    .map_err(timed)?;
    if root != current.source {
        return Err(format!(
            "the workspace flake differs from dev shell generation {}; flake run uses \
             the trusted generation only\n  first: goblin devshell refresh --reason TEXT",
            current.generation
        )
        .into());
    }
    let flake = flake_ref(&current.source, &current.flake);
    // A leading dot makes the attribute path absolute; Nix would otherwise
    // also try it beneath packages and legacyPackages.
    let eval = |attr: String, apply: &str| -> Result<Value> {
        let mut args = nix(&["eval", "--json"]);
        args.extend([
            format!("{flake}#.{attr}").into(),
            "--apply".into(),
            apply.into(),
        ]);
        Ok(serde_json::from_str(&evaluator.nix(
            &args,
            &[],
            directory,
            evaluate,
        )?)?)
    };
    let missing = |e: &(dyn std::error::Error + Send + Sync)| missing_attribute(&e.to_string());
    let (program, installables) = match eval(
        format!("apps.{SYSTEM}.{name}"),
        "app: { type = app.type or null; program = app.program; \
         context = builtins.getContext app.program; }",
    ) {
        Ok(app) => {
            if app["type"] != "app" {
                return Err(format!("apps.{SYSTEM}.{name} is not of type \"app\"").into());
            }
            let program = app["program"]
                .as_str()
                .ok_or("app program is not a string")?;
            (
                PathBuf::from(program),
                context_installables(&app["context"]),
            )
        }
        Err(e) if missing(e.as_ref()) => {
            let package = eval(
                format!("packages.{SYSTEM}.{name}"),
                "p: { drv = p.drvPath; out = p.outPath; output = p.outputName or \"out\"; \
                 main = p.meta.mainProgram or p.pname or (builtins.parseDrvName p.name).name; }",
            )
            .map_err(|e| {
                if missing(e.as_ref()) {
                    missing_app(name).into()
                } else {
                    timed(e)
                }
            })?;
            let main = package["main"].as_str().unwrap_or_default();
            if main.is_empty() || main == "." || main == ".." || main.contains('/') {
                return Err(format!("packages.{SYSTEM}.{name} has an invalid main program").into());
            }
            let (Some(drv), Some(out), Some(output)) = (
                package["drv"].as_str(),
                package["out"].as_str(),
                package["output"].as_str(),
            ) else {
                return Err(format!("packages.{SYSTEM}.{name} is not a derivation").into());
            };
            (
                Path::new(out).join("bin").join(main),
                vec![format!("{drv}^{output}")],
            )
        }
        Err(e) => {
            return Err(format!(
                "could not evaluate app {name}: {}",
                cause(&timed(e).to_string())
            )
            .into());
        }
    };
    let owner = program_owner(&program, &installables)?;
    let mut args = nix(&["build", "--print-out-paths"]);
    args.extend(["--out-link".into(), evaluator.roots().join("app").into()]);
    args.extend(installables.into_iter().map(OsString::from));
    let outputs = evaluator
        .nix(&args, &[], directory, build)
        .map_err(|e| format!("could not build app {name}: {}", cause(&e.to_string())))?
        .lines()
        .map(|p| store_path(Path::new(p)))
        .collect::<Result<Vec<_>>>()?;
    if !outputs.contains(&owner) {
        return Err(format!(
            "app program {} is not an output of what the app builds",
            program.display()
        )
        .into());
    }
    if !fs::metadata(&program).is_ok_and(|m| m.is_file()) {
        return Err(format!("app program {} does not exist", program.display()).into());
    }
    Ok(App { program, outputs })
}

/// Build exactly what an app's program string refers to: the installables
/// of its string context.
fn context_installables(context: &Value) -> Vec<String> {
    let mut installables = Vec::new();
    for (path, entry) in context.as_object().into_iter().flatten() {
        if entry["path"] == true {
            installables.push(path.clone());
        }
        if entry["allOutputs"] == true {
            installables.push(format!("{path}^*"));
        } else if let Some(outputs) = entry["outputs"].as_array() {
            let outputs: Vec<_> = outputs.iter().filter_map(Value::as_str).collect();
            if !outputs.is_empty() {
                installables.push(format!("{path}^{}", outputs.join(",")));
            }
        }
    }
    installables
}

/// Whether a Nix error says the flake has no such output attribute.
fn missing_attribute(message: &str) -> bool {
    message.contains("does not provide attribute")
}

fn missing_app(name: &str) -> String {
    format!("the dev shell flake has no apps.{SYSTEM}.{name} or packages.{SYSTEM}.{name}")
}

/// The store path an app's program lies in. The program must name a store
/// path directly and come from what the app builds (`installables`).
fn program_owner(program: &Path, installables: &[String]) -> Result<PathBuf> {
    let owner = owning_store_path(program).ok_or_else(|| {
        format!(
            "app program {} is not a path in the store",
            program.display()
        )
    })?;
    if installables.is_empty() {
        return Err(format!(
            "app program {} does not come from a derivation or store path",
            program.display()
        )
        .into());
    }
    Ok(owner)
}

#[derive(Debug, Default, PartialEq)]
struct Cost {
    /// Store names of derivations the host daemon will build.
    built: Vec<String>,
    /// Store names of paths that will be fetched.
    fetched: Vec<String>,
    download: Option<String>,
}

/// Parse `nix build --dry-run` output; the dev shell derivation itself is
/// never built, so it is not counted.
fn cost(text: &str, shell: &Path) -> Cost {
    let mut cost = Cost::default();
    let mut section = 0;
    for line in text.lines() {
        if line.contains("will be built:") {
            section = 1;
        } else if line.contains("will be fetched") {
            section = 2;
            if let Some((_, rest)) = line.split_once("will be fetched (")
                && let Some((size, _)) = rest.split_once(" download")
            {
                cost.download = Some(size.trim().to_string());
            }
        } else if let Some(path) = line
            .strip_prefix("  ")
            .filter(|l| l.starts_with("/nix/store/"))
        {
            let path = path.trim();
            let name = store_name(path).trim_end_matches(".drv").to_string();
            match section {
                1 if Path::new(path) != shell => cost.built.push(name),
                2 => cost.fetched.push(name),
                _ => {}
            }
        } else {
            section = 0;
        }
    }
    cost
}

fn short(rev: &str) -> &str {
    rev.get(..7).unwrap_or(rev)
}

/// `YYYY-MM-DD` for a Unix time (civil-from-days).
fn date(seconds: i64) -> String {
    let days = seconds.div_euclid(86_400);
    let z = days + 719_468;
    let era = z.div_euclid(146_097);
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let day = doy - (153 * mp + 2) / 5 + 1;
    let month = if mp < 10 { mp + 3 } else { mp - 9 };
    let year = yoe + era * 400 + i64::from(month <= 2);
    format!("{year:04}-{month:02}-{day:02}")
}

fn node_source(node: &Value) -> String {
    let l = &node["locked"];
    match l["type"].as_str().unwrap_or_default() {
        kind @ ("github" | "gitlab" | "sourcehut") => format!(
            "{kind}:{}/{}",
            l["owner"].as_str().unwrap_or("?"),
            l["repo"].as_str().unwrap_or("?")
        ),
        "path" => format!("path:{}", l["path"].as_str().unwrap_or("?")),
        kind => format!("{kind}:{}", l["url"].as_str().unwrap_or("?")),
    }
}

/// A locked input as the approver sees it: where it comes from and which
/// revision (or content hash) and date.
fn locked(node: &Value) -> Locked {
    let l = &node["locked"];
    Locked {
        source: node_source(node),
        id: l["rev"]
            .as_str()
            .map(short)
            .or_else(|| l["narHash"].as_str().map(|h| h.get(7..14).unwrap_or(h)))
            .unwrap_or("?")
            .to_string(),
        date: l["lastModified"].as_i64().filter(|&t| t > 0).map(date),
    }
}

/// `added`, `removed` or `changed`, with the old and new values that apply.
#[derive(Clone, Debug, PartialEq)]
pub struct Change<T> {
    pub name: String,
    pub change: &'static str,
    pub old: Option<T>,
    pub new: Option<T>,
}
fn change<T: PartialEq>(name: &str, old: Option<T>, new: Option<T>) -> Option<Change<T>> {
    let change = match (&old, &new) {
        (Some(a), Some(b)) if a == b => return None,
        (Some(_), Some(_)) => "changed",
        (None, Some(_)) => "added",
        (Some(_), None) => "removed",
        (None, None) => return None,
    };
    Some(Change {
        name: name.into(),
        change,
        old,
        new,
    })
}

fn input_changes(old: &Value, new: &Value) -> Vec<Change<Locked>> {
    let empty = serde_json::Map::new();
    let (a, b) = (
        old["nodes"].as_object().unwrap_or(&empty),
        new["nodes"].as_object().unwrap_or(&empty),
    );
    let names: BTreeSet<_> = a.keys().chain(b.keys()).filter(|k| *k != "root").collect();
    let fetched = |nodes: &serde_json::Map<String, Value>, name: &str| {
        nodes
            .get(name)
            .filter(|n| n.get("locked").is_some())
            .cloned()
    };
    names
        .into_iter()
        .filter_map(|name| {
            let (x, y) = (fetched(a, name), fetched(b, name));
            if x.as_ref().map(|n| &n["locked"]) == y.as_ref().map(|n| &n["locked"]) {
                return None;
            }
            change(name, x.as_ref().map(locked), y.as_ref().map(locked)).map(|mut c| {
                // A re-lock to the same displayed revision still changed.
                c.change = if c.old.is_some() && c.new.is_some() {
                    "changed"
                } else {
                    c.change
                };
                c
            })
        })
        .collect()
}

fn package_changes(old: &Summary, new: &Summary) -> Vec<Change<Vec<String>>> {
    let names: BTreeSet<_> = old.packages.keys().chain(new.packages.keys()).collect();
    let versions = |v: Option<&BTreeSet<String>>| v.map(|v| v.iter().cloned().collect::<Vec<_>>());
    names
        .into_iter()
        .filter_map(|name| {
            change(
                name,
                versions(old.packages.get(name)),
                versions(new.packages.get(name)),
            )
        })
        .collect()
}

/// Environment keys covered by the package list or always different.
const NOISY: &[&str] = &[
    "buildInputs",
    "builder",
    "depsBuildBuild",
    "depsBuildBuildPropagated",
    "depsBuildTarget",
    "depsBuildTargetPropagated",
    "depsHostHost",
    "depsHostHostPropagated",
    "depsTargetTarget",
    "depsTargetTargetPropagated",
    "nativeBuildInputs",
    "out",
    "propagatedBuildInputs",
    "propagatedNativeBuildInputs",
    "stdenv",
];

/// Replace store hashes, so a rebuilt dependency is not an environment change.
fn without_hashes(value: &str) -> String {
    let mut out = String::with_capacity(value.len());
    let mut rest = value;
    while let Some(at) = rest.find("/nix/store/") {
        out.push_str(&rest[..at + 11]);
        rest = &rest[at + 11..];
        if rest.len() >= 33 && rest.as_bytes()[32] == b'-' {
            out.push('…');
            rest = &rest[32..];
        }
    }
    out.push_str(rest);
    out
}

/// Environment changes; long or multi-line values are left to the source
/// diff (their `old`/`new` are null and `long` is set).
fn env_changes(old: &Summary, new: &Summary) -> Vec<EnvChange> {
    let short = |v: &String| v.chars().count() <= 80 && !v.contains('\n');
    let names: BTreeSet<_> = old.env.keys().chain(new.env.keys()).collect();
    names
        .into_iter()
        .filter(|n| !NOISY.contains(&n.as_str()))
        .filter_map(|name| {
            let (a, b) = (
                old.env.get(name).map(|v| without_hashes(v)),
                new.env.get(name).map(|v| without_hashes(v)),
            );
            let c = change(name, a, b)?;
            let long = !c.old.iter().chain(c.new.iter()).all(short);
            Some(EnvChange {
                name: c.name,
                change: c.change.parse().expect("known change kind"),
                old: c.old.filter(|_| !long),
                new: c.new.filter(|_| !long),
                long,
            })
        })
        .collect()
}

/// A store path entering the machine, by package.
fn incoming(action: &'static str, names: &[String]) -> Vec<Incoming> {
    let mut packages: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    for name in names {
        let (name, version) = package(name);
        let set = packages.entry(name).or_default();
        if !version.is_empty() {
            set.insert(version);
        }
    }
    packages
        .into_iter()
        .map(|(name, versions)| Incoming {
            action: action.parse().expect("known incoming action"),
            name,
            versions: versions.into_iter().collect(),
        })
        .collect()
}

/// What deserves the approver's attention; frontends choose the wording.
fn attention(
    current: &DevShell,
    lock: &Value,
    summary: &Summary,
    cost: &Cost,
    config: bool,
) -> Vec<Attention> {
    let mut notes = Vec::new();
    for input in input_changes(&current.lock, lock) {
        match (input.old, input.new) {
            (Some(old), Some(new)) if old.source != new.source => notes.push(Attention::Variant0 {
                kind: contract::DevShellAttentionVariant0Kind::InputSource,
                input: input.name,
                old: old.source,
                new: new.source,
            }),
            (None, Some(new)) => notes.push(Attention::Variant1 {
                kind: contract::DevShellAttentionVariant1Kind::NewInput,
                input: input.name,
                source: new.source,
            }),
            _ => {}
        }
    }
    if config {
        notes.push(Attention::Variant2 {
            kind: contract::DevShellAttentionVariant2Kind::NixConfig,
        });
    }
    if !cost.built.is_empty() {
        notes.push(Attention::Variant3 {
            kind: contract::DevShellAttentionVariant3Kind::LocalBuilds,
            count: cost.built.len(),
        });
    }
    if current.summary.env.get("shellHook") != summary.env.get("shellHook") {
        notes.push(Attention::Variant4 {
            kind: contract::DevShellAttentionVariant4Kind::ShellHook,
        });
    }
    notes
}

/// A changed source file; counts are absent for binary files.
/// Structured approval data for a refresh. Frontends assemble sections,
/// wording and colors; the daemon sends facts only.
/// Drop the flake's `flake.lock` (`lock`, relative to the source tree) from a
/// patch.
fn without_lock(patch: &str, lock: &str) -> String {
    let header = format!("a/{lock} b/{lock}\n");
    let mut out = String::new();
    for (i, chunk) in patch.split("diff --git ").enumerate() {
        if i == 0 {
            out.push_str(chunk);
        } else if !chunk.starts_with(&header) {
            out.push_str("diff --git ");
            out.push_str(chunk);
        }
    }
    out
}

/// `git diff --no-index` between two store trees; both are immutable and
/// world-readable, and no user configuration or external diff runs. Returns
/// a per-file summary and the patch, with paths relative to the flake.
fn source_diff(
    git: Option<&Path>,
    old: &Path,
    new: &Path,
    lock: &Path,
) -> (Vec<FileChange>, String) {
    if old == new {
        return (vec![], String::new());
    }
    let (Some(git), Ok(a), Ok(b)) = (
        git,
        old.strip_prefix("/nix/store"),
        new.strip_prefix("/nix/store"),
    ) else {
        return (
            vec![FileChange {
                path: "(no diff available)".into(),
                added: None,
                removed: None,
            }],
            String::new(),
        );
    };
    let (a, b) = (a.display().to_string(), b.display().to_string());
    let run = |args: &[&str]| -> String {
        use std::process::{Command, Stdio};
        let child = Command::new(git)
            .current_dir("/nix/store")
            .env_clear()
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .env("HOME", "/nonexistent")
            .args([
                "-c",
                "core.quotepath=false",
                "diff",
                "--no-index",
                "--no-ext-diff",
            ])
            .args(["--no-color", "--no-textconv", "--no-renames"])
            .args(args)
            .args([&a, &b])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn();
        let Ok(mut child) = child else {
            return String::new();
        };
        let mut output = Vec::new();
        let _ = child
            .stdout
            .take()
            .unwrap()
            .take(MAX_DIFF_BYTES as u64 + 1)
            .read_to_end(&mut output);
        let _ = child.kill();
        let _ = child.wait();
        let mut text = String::from_utf8_lossy(&output).into_owned();
        if text.len() > MAX_DIFF_BYTES {
            text.truncate(text.floor_char_boundary(MAX_DIFF_BYTES));
            text.push_str("\n… (diff truncated)\n");
        }
        text
    };
    let files: Vec<FileChange> = run(&["--numstat"])
        .lines()
        .filter_map(|line| {
            let mut parts = line.splitn(3, '\t');
            let (added, removed, path) = (parts.next()?, parts.next()?, parts.next()?);
            let path = match path.split_once("}/") {
                Some((_, rest)) => rest.to_string(),
                None => {
                    let side = match path.split_once(" => ") {
                        Some(("/dev/null", new)) => new,
                        Some((old, _)) => old,
                        None => path,
                    };
                    side.strip_prefix(&format!("{b}/"))
                        .or_else(|| side.strip_prefix(&format!("{a}/")))
                        .unwrap_or(side)
                        .to_string()
                }
            };
            Some(FileChange {
                path,
                added: added.parse().ok(),
                removed: removed.parse().ok(),
            })
        })
        .collect();
    let mut patch = run(&[]);
    for side in [&a, &b] {
        for prefix in ["a/", "b/"] {
            patch = patch.replace(&format!("{prefix}{side}/"), prefix);
        }
    }
    // The lock is shown as input changes, not as JSON.
    let lock = lock.display().to_string();
    let files = files.into_iter().filter(|f| f.path != lock).collect();
    (files, without_lock(&patch, &lock))
}

fn preview(
    current: &DevShell,
    generation: u32,
    lock: &Value,
    summary: &Summary,
    cost: &Cost,
    config: bool,
    (files, diff): (Vec<FileChange>, String),
) -> Preview {
    let mut incoming = incoming("build", &cost.built);
    incoming.extend(self::incoming("fetch", &cost.fetched));
    incoming.truncate(1000);
    Preview {
        kind: contract::DevShellPreviewKind::Devshell,
        reference: current.reference.clone(),
        from: current.generation,
        to: generation,
        attention: attention(current, lock, summary, cost, config),
        files,
        inputs: input_changes(&current.lock, lock)
            .into_iter()
            .map(|c| contract::DevShellInputChange {
                name: c.name,
                change: c.change.parse().expect("known change kind"),
                old: c.old,
                new: c.new,
            })
            .collect(),
        packages: package_changes(&current.summary, summary)
            .into_iter()
            .map(|c| contract::DevShellPackageChange {
                name: c.name,
                change: c.change.parse().expect("known change kind"),
                old: c.old,
                new: c.new,
            })
            .collect(),
        env: env_changes(&current.summary, summary),
        fetch: cost.fetched.len(),
        build: cost.built.len(),
        download: cost.download.clone(),
        incoming,
        diff,
    }
}

/// Nix prints trace frames before the actual error; lead with the latter so
/// bounded diagnostics keep it.
pub(crate) fn cause(message: &str) -> String {
    // Ignore empty trace headers. Prefer the least-indented meaningful error,
    // then the last at that level: nested tool output or a multiline throw must
    // not replace its enclosing error. Nix also indents genuine final causes.
    let mut selected = None;
    for (at, _) in message.match_indices("error:") {
        let prefix = message[..at].rsplit('\n').next().unwrap();
        if !prefix.trim().is_empty()
            || message[at + "error:".len()..]
                .lines()
                .next()
                .is_none_or(|line| line.trim().is_empty())
        {
            continue;
        }
        let indent = prefix.len();
        if selected.is_none_or(|(level, _)| indent <= level) {
            selected = Some((indent, at));
        }
    }
    selected.map_or_else(
        || message.to_string(),
        |(_, at)| message[at..].trim().to_string(),
    )
}

fn variable_name(name: &str) -> bool {
    let mut bytes = name.bytes();
    bytes
        .next()
        .is_some_and(|b| b.is_ascii_alphabetic() || b == b'_')
        && bytes.all(|b| b.is_ascii_alphanumeric() || b == b'_')
}

fn quote(value: &str) -> String {
    format!("'{}'", value.replace('\'', r"'\''"))
}

/// Convert `nix print-dev-env --json` output into exported variables and an
/// equivalent Bash script. Variables Nix itself ignores, sandbox plumbing and
/// `GOBLINS_*` names are left out of both.
pub fn environment_of(
    environment: &Value,
    reference: &str,
) -> Result<(Vec<(String, String)>, String)> {
    let variables = environment["variables"]
        .as_object()
        .ok_or("dev shell environment has no variables")?;
    let functions = environment["bashFunctions"]
        .as_object()
        .ok_or("dev shell environment has no functions")?;
    let mut exported = Vec::new();
    let mut script = format!(
        "# Generated by Goblins from the dev shell {}.\n",
        reference.replace('\n', " ")
    );
    for (name, variable) in variables {
        if !variable_name(name)
            || NIX_IGNORED.contains(&name.as_str())
            || RESERVED.contains(&name.as_str())
            || name.starts_with("GOBLINS_")
        {
            continue;
        }
        let value = &variable["value"];
        match variable["type"].as_str() {
            Some(kind @ ("exported" | "var")) => {
                let Some(value) = value.as_str().filter(|v| !v.contains('\0')) else {
                    continue;
                };
                if kind == "exported" {
                    exported.push((name.clone(), value.to_string()));
                }
                if PREPENDED.contains(&name.as_str()) {
                    script.push_str(&format!(
                        "export {name}={}\"${{{name}:+:${name}}}\"\n",
                        quote(value)
                    ));
                } else {
                    let prefix = if kind == "exported" { "export " } else { "" };
                    script.push_str(&format!("{prefix}{name}={}\n", quote(value)));
                }
            }
            Some("array") => {
                let items: Option<Vec<_>> = value
                    .as_array()
                    .map(|a| a.iter().map(|v| v.as_str().map(quote)).collect())
                    .unwrap_or(None);
                if let Some(items) = items {
                    script.push_str(&format!("declare -a {name}=({})\n", items.join(" ")));
                }
            }
            Some("associative") => {
                let items: Option<Vec<_>> = value
                    .as_object()
                    .map(|o| {
                        o.iter()
                            .map(|(k, v)| {
                                v.as_str().map(|v| format!("[{}]={}", quote(k), quote(v)))
                            })
                            .collect()
                    })
                    .unwrap_or(None);
                if let Some(items) = items {
                    script.push_str(&format!("declare -A {name}=({})\n", items.join(" ")));
                }
            }
            _ => {}
        }
    }
    for (name, body) in functions {
        if let Some(body) = body.as_str()
            && variable_name(name)
        {
            script.push_str(&format!("{name} ()\n{{\n{body}\n}}\n"));
        }
    }
    script.push_str("eval \"${shellHook:-}\"\n");
    Ok((exported, script))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_a_linked_worktree_outside_the_folder_names_its_unseen_repository() {
        let root = goblins_unix::temp_directory().unwrap();
        let (checkout, worktree) = (root.join("code/api"), root.join("trees/api/fix"));
        let admin = checkout.join(".git/worktrees/fix");
        fs::create_dir_all(&admin).unwrap();
        fs::create_dir_all(&worktree).unwrap();
        let write = |text: &str| fs::write(worktree.join(".git"), text).unwrap();
        write(&format!("gitdir: {}\nextra: line\n", admin.display()));
        assert_eq!(
            unseen_worktree(&worktree, None),
            Some((admin.clone(), true))
        );
        assert_eq!(
            unseen_worktree(&worktree, Some(&root.join("trees/other"))),
            Some((admin.clone(), true))
        );
        // Inside the worktree folder the evaluator gets the checkout's .git.
        assert_eq!(
            unseen_worktree(&worktree, Some(&root.join("trees/api"))),
            None
        );
        // A relative gitdir, resolved lexically.
        write("gitdir: ../../../code/api/.git/worktrees/fix\n");
        assert_eq!(
            unseen_worktree(&worktree, None),
            Some((admin.clone(), false))
        );
        // Submodules and separate Git directories also use gitdir files.
        for other in [
            "gitdir: ../../../code/api/.git/modules/fix",
            "gitdir: /srv/git/api.git",
            "gitdir: .inner",
        ] {
            write(other);
            assert_eq!(unseen_worktree(&worktree, None), None, "{other}");
        }
        // Oversized, symlinked or missing .git files give no hint.
        write(&format!(
            "gitdir: {}\n{}",
            admin.display(),
            "x".repeat(4096)
        ));
        assert_eq!(unseen_worktree(&worktree, None), None);
        fs::remove_file(worktree.join(".git")).unwrap();
        let elsewhere = root.join("gitfile");
        fs::write(&elsewhere, format!("gitdir: {}\n", admin.display())).unwrap();
        std::os::unix::fs::symlink(&elsewhere, worktree.join(".git")).unwrap();
        assert_eq!(unseen_worktree(&worktree, None), None);
        // A main checkout's .git is a directory.
        assert_eq!(unseen_worktree(&checkout, None), None);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn generated_preview_retains_complete_wire_projection_and_truncation() {
        let fixtures: Value =
            serde_json::from_str(include_str!("../../api/tests/fixtures.json")).unwrap();
        let current = DevShell {
            reference: "/p".into(),
            path: "/p".into(),
            attr: "default".into(),
            generation: 0,
            source: "/nix/store/source".into(),
            flake: "/nix/store/source".into(),
            lock: json!({}),
            profile: "/nix/store/profile".into(),
            variables: vec![],
            script: String::new(),
            summary: Summary::default(),
        };
        let unchanged = preview(
            &current,
            1,
            &json!({}),
            &Summary::default(),
            &Cost::default(),
            false,
            (vec![], String::new()),
        );
        assert_eq!(
            serde_json::to_value(unchanged).unwrap(),
            fixtures["devshell_preview_unchanged"]
        );
        // Exercise the real producer with every attention kind and every
        // change direction. The expected JSON is independently specified in
        // the shared fixture and also checked against the strict schema.
        let mut current = current.clone();
        current.generation = 7;
        current.lock = json!({"nodes": {
            "root": {},
            "changed": {"locked": {"type":"github","owner":"old","repo":"repo","rev":"aaaaaaa","lastModified":0}},
            "removed": {"locked": {"type":"path","path":"./gone","narHash":"sha256-gone123"}}
        }});
        let next_lock = json!({"nodes": {
            "root": {},
            "added": {"locked": {"type":"path","path":"./new","narHash":"sha256-new1234"}},
            "changed": {"locked": {"type":"github","owner":"new","repo":"repo","rev":"bbbbbbb","lastModified":1}}
        }});
        current.summary = Summary {
            packages: BTreeMap::from([
                ("changed".into(), BTreeSet::from(["1".into()])),
                ("removed".into(), BTreeSet::new()),
            ]),
            env: BTreeMap::from([
                ("CHANGED".into(), "before".into()),
                ("LONG".into(), "old".into()),
                ("REMOVED".into(), "gone".into()),
                ("shellHook".into(), "beforehook".into()),
                ("buildInputs".into(), "noise".into()),
                (
                    "PATH".into(),
                    "/nix/store/00000000000000000000000000000000-tool/bin".into(),
                ),
            ]),
            derivation: "/nix/store/old.drv".into(),
        };
        let next_summary = Summary {
            packages: BTreeMap::from([
                ("added".into(), BTreeSet::from(["2".into()])),
                ("changed".into(), BTreeSet::from(["3".into()])),
            ]),
            env: BTreeMap::from([
                ("ADDED".into(), "new".into()),
                ("CHANGED".into(), "after".into()),
                ("LONG".into(), "x".repeat(81)),
                ("shellHook".into(), "afterhook".into()),
                ("buildInputs".into(), "different noise".into()),
                (
                    "PATH".into(),
                    "/nix/store/11111111111111111111111111111111-tool/bin".into(),
                ),
            ]),
            derivation: "/nix/store/new.drv".into(),
        };
        let patch = concat!(
            "diff --git a/flake.nix b/flake.nix\n",
            "--- a/flake.nix\n",
            "+++ b/flake.nix\n",
            "@@ -1 +1 @@\n",
            "-a\n",
            "+b\n",
        );
        let produced = preview(
            &current,
            8,
            &next_lock,
            &next_summary,
            &Cost {
                built: vec!["tool-1".into(), "tool-2".into()],
                fetched: vec!["lib-1".into()],
                download: Some("1 MiB".into()),
            },
            true,
            (
                vec![
                    FileChange {
                        path: "flake.nix".into(),
                        added: Some(1),
                        removed: Some(1),
                    },
                    FileChange {
                        path: "image.png".into(),
                        added: None,
                        removed: None,
                    },
                ],
                patch.into(),
            ),
        );
        assert_eq!(
            serde_json::to_value(produced).unwrap(),
            fixtures["devshell_preview_produced"]
        );

        let cost = Cost {
            built: (0..1001).map(|i| format!("p{i}-1")).collect(),
            fetched: vec!["z-2".into()],
            download: Some("1 MiB".into()),
        };
        let mut current = current;
        current.lock = json!({});
        current.summary = Summary::default();
        let truncated = preview(
            &current,
            1,
            &json!({}),
            &Summary::default(),
            &cost,
            false,
            (vec![], String::new()),
        );
        assert_eq!(truncated.incoming.len(), 1000);
        assert_eq!(truncated.build, 1001);
        assert_eq!(truncated.fetch, 1);
        assert!(
            truncated
                .incoming
                .iter()
                .all(|p| p.action == contract::DevShellIncomingAction::Build)
        );
        let notes = serde_json::to_value(truncated.attention).unwrap();
        assert_eq!(notes, json!([{"kind":"local-builds","count":1001}]));
    }

    #[test]
    fn references_are_absolute_local_paths_with_simple_attributes() {
        assert_eq!(
            parse_reference("/src/app#rust").unwrap(),
            (PathBuf::from("/src/app"), Some("rust"))
        );
        assert_eq!(
            parse_reference("/src/app").unwrap(),
            (PathBuf::from("/src/app"), None)
        );
        for bad in [
            "app",
            "github:owner/repo",
            "/src/app?dir=x",
            "/src/app#",
            "/src/app#a b",
            "/src/app#$(x)",
        ] {
            assert!(parse_reference(bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn lock_validation_allows_only_content_locked_public_sources() {
        let lock = |locked: Value| json!({"nodes": {"root": {"inputs": {"x": "x"}}, "x": {"locked": locked}}, "version": 7});
        for ok in [
            json!({"type":"github","owner":"NixOS","repo":"nixpkgs","rev":"a","narHash":"sha256-x"}),
            json!({"type":"tarball","url":"https://example.org/x.tar.gz","narHash":"sha256-x"}),
            json!({"type":"path","path":"/nix/store/abc-source","narHash":"sha256-x"}),
            json!({"type":"path","path":"./sub"}),
        ] {
            assert!(validate_lock(&lock(ok.clone())).is_ok(), "{ok}");
        }
        for bad in [
            json!({"type":"path","path":"/home/user/.ssh","narHash":"sha256-x"}),
            json!({"type":"path","path":"../outside"}),
            json!({"type":"git","url":"file:///home/user/repo","narHash":"sha256-x"}),
            json!({"type":"git","url":"ssh://git@example.org/x","narHash":"sha256-x"}),
            json!({"type":"tarball","url":"http://example.org/x.tar.gz","narHash":"sha256-x"}),
            json!({"type":"github","owner":"a","repo":"b"}),
            json!({"type":"mercurial","url":"https://example.org/x","narHash":"sha256-x"}),
        ] {
            assert!(validate_lock(&lock(bad.clone())).is_err(), "{bad}");
        }
    }

    #[test]
    fn dry_run_cost_names_what_enters_the_machine() {
        let h = "0123456789abcdfghijklmnpqrsvwxyz";
        let text = format!(
            "these 2 derivations will be built:\n  /nix/store/{h}-nix-shell.drv\n  /nix/store/{h}-tool-1.2.drv\n\
             these 2 paths will be fetched (1.5 MiB download, 6 MiB unpacked):\n  /nix/store/{h}-glibc-2.42\n  /nix/store/{h}-glibc-2.42-bin\n"
        );
        let cost = cost(&text, Path::new(&format!("/nix/store/{h}-nix-shell.drv")));
        assert_eq!(cost.built, vec!["tool-1.2"]);
        assert_eq!(cost.fetched, vec!["glibc-2.42", "glibc-2.42-bin"]);
        assert_eq!(cost.download.as_deref(), Some("1.5 MiB"));
        assert_eq!(
            incoming("fetch", &cost.fetched),
            vec![Incoming {
                action: contract::DevShellIncomingAction::Fetch,
                name: "glibc".into(),
                versions: vec!["2.42".into(), "2.42-bin".into()]
            }]
        );
    }

    #[test]
    fn subdirectory_flakes_keep_their_source_tree() {
        let root = Path::new("/nix/store/abc-source");
        assert_eq!(flake_ref(root, root), "path:/nix/store/abc-source");
        assert_eq!(
            flake_ref(root, &root.join("nix/my shell")),
            "path:/nix/store/abc-source?dir=nix/my%20shell"
        );
        assert_eq!(
            installable(root, &root.join("sub"), "rust"),
            "path:/nix/store/abc-source?dir=sub#devShells.x86_64-linux.rust"
        );
    }

    #[test]
    fn lock_chunks_are_left_out_of_the_source_patch() {
        let patch = "diff --git a/flake.nix b/flake.nix\n-a\n+b\ndiff --git a/flake.lock b/flake.lock\n-x\n+y\n";
        assert_eq!(
            without_lock(patch, "flake.lock"),
            "diff --git a/flake.nix b/flake.nix\n-a\n+b\n"
        );
    }

    #[test]
    fn packages_dates_and_input_changes_are_readable() {
        assert_eq!(package("hello-2.12.3"), ("hello".into(), "2.12.3".into()));
        assert_eq!(
            package("rust-analyzer-2026-09-01"),
            ("rust-analyzer".into(), "2026-09-01".into())
        );
        assert_eq!(
            package("source-stdenv.sh"),
            ("source-stdenv.sh".into(), String::new())
        );
        assert_eq!(date(0), "1970-01-01");
        assert_eq!(date(1_790_549_635), "2026-09-27");
        let node = |rev: &str, t: i64| json!({"locked":{"type":"github","owner":"NixOS","repo":"nixpkgs","rev":rev,"lastModified":t,"narHash":"sha256-x"}});
        let old = json!({"nodes":{"root":{},"nixpkgs":node("9f3c1a2aaaa", 0)}});
        let new = json!({"nodes":{"root":{},"nixpkgs":node("4be07d1bbbb", 1_790_549_635),"extra":node("1a2b3c4cccc", 0)}});
        let changes = input_changes(&old, &new);
        assert_eq!(
            changes
                .iter()
                .map(|c| (c.name.as_str(), c.change))
                .collect::<Vec<_>>(),
            vec![("extra", "added"), ("nixpkgs", "changed")]
        );
        assert_eq!(changes[1].old.as_ref().unwrap().id, "9f3c1a2");
        assert_eq!(
            changes[1].new,
            Some(Locked {
                source: "github:NixOS/nixpkgs".into(),
                id: "4be07d1".into(),
                date: Some("2026-09-27".into())
            })
        );
        assert_eq!(
            without_hashes("/nix/store/0123456789abcdfghijklmnpqrsvwxyz-x/bin"),
            "/nix/store/…-x/bin"
        );
    }

    #[test]
    fn changed_lock_paths_name_the_difference() {
        let mut out = Vec::new();
        changed_paths(
            &json!({"nodes":{"nixpkgs":{"locked":{"rev":"a","narHash":"x"}}}}),
            &json!({"nodes":{"nixpkgs":{"locked":{"rev":"b","narHash":"x"}}}}),
            "",
            &mut out,
            5,
        );
        assert_eq!(out, vec!["nodes.nixpkgs.locked.rev"]);
    }

    #[test]
    fn app_programs_must_name_a_store_output_directly() {
        let hello = "/nix/store/vzs2086bj7hmzjvkn5ggc3d8zs4ss6v8-hello-2.12.3";
        assert_eq!(
            owning_store_path(Path::new(&format!("{hello}/bin/hello"))),
            Some(PathBuf::from(hello))
        );
        for path in [
            "/bin/sh".to_string(),
            format!("{hello}/../x-other/bin/sh"),
            "/nix/store/not-a-hash/bin/x".into(),
            "/nix/store".into(),
        ] {
            assert_eq!(owning_store_path(Path::new(&path)), None, "{path}");
        }
    }

    #[test]
    fn app_programs_must_be_built_store_outputs() {
        let hello = "/nix/store/vzs2086bj7hmzjvkn5ggc3d8zs4ss6v8-hello-2.12.3";
        let drv = "/nix/store/0123456789abcdfghijklmnpqrsvwxyz-hello-2.12.3.drv";
        let built = context_installables(&json!({drv: {"outputs": ["out"]}}));
        assert_eq!(built, vec![format!("{drv}^out")]);
        assert_eq!(
            program_owner(Path::new(&format!("{hello}/bin/hello")), &built).unwrap(),
            PathBuf::from(hello)
        );
        assert_eq!(
            program_owner(Path::new("/bin/sh"), &built)
                .unwrap_err()
                .to_string(),
            "app program /bin/sh is not a path in the store"
        );
        // A store path with its string context discarded builds nothing.
        let literal = format!("{hello}/bin/hello");
        assert_eq!(
            program_owner(Path::new(&literal), &context_installables(&json!({})))
                .unwrap_err()
                .to_string(),
            format!("app program {literal} does not come from a derivation or store path")
        );
        // Reproduced with nix eval of a flake without the attribute.
        assert!(missing_attribute(
            "error: flake 'path:/src/app' does not provide attribute 'apps.x86_64-linux.missing'"
        ));
        assert!(!missing_attribute("error: attribute 'x' missing"));
        assert_eq!(
            missing_app("missing"),
            "the dev shell flake has no apps.x86_64-linux.missing or packages.x86_64-linux.missing"
        );
    }

    #[test]
    fn a_snapshot_must_contain_the_complete_lock() {
        let flake = goblins_unix::temp_directory().unwrap();
        let locked = json!({"nodes":{"root":{"inputs":{"nixpkgs":"nixpkgs"}},
            "nixpkgs":{"locked":{"rev":"a"}}},"root":"root","version":7});
        let error = check_complete(&flake, &locked).unwrap_err().to_string();
        assert!(error.starts_with("cannot open flake.lock: "), "{error}");
        assert!(
            error.ends_with("; the flake source must contain a complete flake.lock"),
            "{error}"
        );
        fs::write(flake.join("flake.lock"), locked.to_string()).unwrap();
        check_complete(&flake, &locked).unwrap();
        // Nix locked an input flake.lock does not mention.
        let mut evaluated = locked.clone();
        evaluated["nodes"]["extra"] = json!({"locked":{"rev":"b"}});
        assert_eq!(
            check_complete(&flake, &evaluated).unwrap_err().to_string(),
            "flake.lock does not lock everything flake.nix uses (changed: nodes.extra)"
        );
        fs::remove_dir_all(flake).unwrap();
    }

    #[test]
    fn a_hand_edited_lock_is_not_trusted() {
        let flake = goblins_unix::temp_directory().unwrap();
        let lock =
            json!({"nodes":{"nixpkgs":{"locked":{"rev":"a","narHash":"sha256-x"}}},"version":7});
        let current: DevShell = serde_json::from_value(json!({
            "reference": flake, "path": flake, "attr": "default", "generation": 1,
            "source": "/nix/store/x", "flake": "/nix/store/x", "lock": lock,
            "profile": "/nix/store/y", "variables": [], "script": "",
            "summary": {"packages": {}, "env": {}, "derivation": "/nix/store/z"},
        }))
        .unwrap();
        // Formatting does not matter; content does.
        fs::write(
            flake.join("flake.lock"),
            serde_json::to_string_pretty(&lock).unwrap(),
        )
        .unwrap();
        check_lock(&current).unwrap();
        let mut edited = lock.clone();
        edited["nodes"]["nixpkgs"]["locked"]["narHash"] = json!("sha256-A");
        fs::write(flake.join("flake.lock"), edited.to_string()).unwrap();
        let error = check_lock(&current).unwrap_err().to_string();
        assert!(
            error.starts_with(
                "flake.lock differs from the trusted lock for this sandbox\n  \
                 changed: nodes.nixpkgs.locked.narHash\n  \
                 revert:  goblin devshell restore-lock\n"
            ),
            "{error}"
        );
        // Checking leaves the workspace lock alone.
        assert_eq!(
            serde_json::from_slice::<Value>(&fs::read(flake.join("flake.lock")).unwrap()).unwrap(),
            edited
        );
        fs::remove_dir_all(flake).unwrap();
    }

    #[test]
    fn evaluation_sees_no_more_than_the_sandbox_working_directory() {
        let repo = fs::canonicalize(goblins_unix::temp_directory().unwrap()).unwrap();
        let sub = repo.join("sub");
        fs::create_dir_all(repo.join(".git")).unwrap();
        fs::create_dir(&sub).unwrap();
        // A flake in a subdirectory keeps its whole repository as source.
        assert_eq!(visible_tree(&sub, &repo, None, None).unwrap(), repo);
        assert_eq!(visible_tree(&sub, &sub, Some(&repo), None).unwrap(), repo);
        let error = visible_tree(&sub, &sub, None, None)
            .unwrap_err()
            .to_string();
        assert!(
            error.starts_with(&format!(
                "the flake's source tree {} is outside the sandbox's working directory {}\n",
                repo.display(),
                sub.display()
            )),
            "{error}"
        );
        fs::remove_dir_all(repo).unwrap();
    }

    #[test]
    fn cause_keeps_the_final_nix_error() {
        let message = "host command failed (exit status: 1): error:\n       … while x\n\n       error: path '/tmp/x' does not exist\n";
        assert_eq!(cause(message), "error: path '/tmp/x' does not exist");
        assert_eq!(cause("plain"), "plain");
        for indentation in ["", "  ", "       "] {
            let message = format!(
                "host command failed: warning: ignored setting\nerror:\n{}\n{indentation}error: cannot build during evaluation: allow-import-from-derivation is disabled\n",
                "trace context ".repeat(60)
            );
            assert_eq!(
                cause(&message),
                "error: cannot build during evaluation: allow-import-from-derivation is disabled"
            );
        }
    }

    #[test]
    fn cause_keeps_the_enclosing_error_before_nested_output() {
        for (message, expected) in [
            (
                "error: builder failed\n  error: misleading tool diagnostic\n",
                "error: builder failed\n  error: misleading tool diagnostic",
            ),
            // Reproduced with nix eval --show-trace and a multiline throw.
            (
                "error:\n       … while calling the 'throw' builtin\n\n       error: outer failure\n         error: inner tool log\n",
                "error: outer failure\n         error: inner tool log",
            ),
            (
                "error: first failure\nerror: final failure\n  error: nested detail\n",
                "error: final failure\n  error: nested detail",
            ),
        ] {
            assert_eq!(cause(message), expected);
        }
    }

    #[test]
    fn environment_matches_nix_develop_filtering() {
        let environment = json!({
            "variables": {
                "CC": {"type": "exported", "value": "gcc"},
                "PATH": {"type": "exported", "value": "/nix/store/a/bin"},
                "HOME": {"type": "exported", "value": "/homeless-shelter"},
                "TMPDIR": {"type": "exported", "value": "/build"},
                "USER": {"type": "exported", "value": "nixbld"},
                "GOBLINS_X": {"type": "exported", "value": "no"},
                "phases": {"type": "var", "value": "buildPhase"},
                "arr": {"type": "array", "value": ["a", "b'c"]},
                "map": {"type": "associative", "value": {"k": "v"}},
                "odd": {"type": "unknown", "value": null},
                "bad-name": {"type": "exported", "value": "x"},
                "shellHook": {"type": "var", "value": "echo hi"},
            },
            "bashFunctions": {"greet": "echo hello"},
        });
        let (exported, script) = environment_of(&environment, "/src#x").unwrap();
        assert_eq!(
            exported,
            vec![
                ("CC".to_string(), "gcc".to_string()),
                ("PATH".to_string(), "/nix/store/a/bin".to_string()),
            ]
        );
        assert!(script.contains("export CC='gcc'\n"));
        assert!(script.contains("export PATH='/nix/store/a/bin'\"${PATH:+:$PATH}\"\n"));
        assert!(script.contains("phases='buildPhase'\n"));
        assert!(script.contains(r"declare -a arr=('a' 'b'\''c')"));
        assert!(script.contains("declare -A map=(['k']='v')"));
        assert!(script.contains("greet ()\n{\necho hello\n}\n"));
        assert!(script.ends_with("eval \"${shellHook:-}\"\n"));
        for absent in ["HOME", "TMPDIR", "USER", "GOBLINS_X", "odd", "bad-name"] {
            assert!(!script.contains(&format!("{absent}=")), "{absent}");
        }
    }
}
