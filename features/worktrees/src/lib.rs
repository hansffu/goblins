//! Git worktrees (docs/specs/WORKTREES.org): names, finding a launch's
//! repository layout and the worktree a goblin works in. Nothing here runs
//! Git: it reads the small files Git writes.
use std::{
    ffi::CString,
    fs::{self, File},
    os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd},
    path::{Path, PathBuf},
};

/// The environment variable that holds the folder, in goblins that have one.
pub const ENV: &str = "GOBLINS_WORKTREES";
/// The environment variable that holds the main checkout, set with [`ENV`].
pub const CHECKOUT_ENV: &str = "GOBLINS_CHECKOUT";
#[path = "../metadata.rs"]
mod metadata;
use metadata::{checkout_of, open_beneath, pin, read_small, valid_name};

use goblins_runtime::{
    SelectedDirectory,
    config::{self, Configuration, Manifest},
    launch::{Discover, LaunchPaths},
};

/// Only the selected configuration can opt a launch into discovery.
pub fn configure(manifest: &Manifest, config: &Configuration) -> Result<Option<Discover>, String> {
    if !config.worktrees.enable {
        return Ok(None);
    }
    let Some(directory) = config::worktrees_directory(manifest, |name| std::env::var(name).ok())
        .map_err(|error| format!("worktrees: worktrees.directory: {error}"))?
    else {
        return Ok(None);
    };
    Ok(Some(discovery(directory)))
}

fn discovery(directory: PathBuf) -> Discover {
    Box::new(move |cwd, fresh| {
        launch(&directory, cwd, fresh).map_err(|error| format!("worktrees: {error}"))
    })
}

/// Called on the supervisor host with the pinned launch directory.
/// Only new host launches create a missing project folder.
fn launch(directory: &Path, cwd: &File, fresh: bool) -> Result<Option<LaunchPaths>, String> {
    let Some(layout) = detect(directory, cwd, fresh)? else {
        return Ok(None);
    };
    let Layout {
        folder,
        checkout,
        worktree,
        checkout_pin,
    } = layout;
    let folder_pin = pin(&folder)?;
    let mut writable = vec![(folder.clone(), folder_pin)];
    if let Some(pin) = checkout_pin {
        writable.push((checkout.clone(), pin));
    }
    Ok(Some(LaunchPaths {
        writable,
        env: [
            (ENV.into(), folder.display().to_string()),
            (CHECKOUT_ENV.into(), checkout.display().to_string()),
        ]
        .into(),
        evaluation: (folder.clone(), checkout.join(".git")),
        selected_directory: worktree.map(|name| SelectedDirectory {
            path: folder.join(&name),
            label: Some(name),
        }),
    }))
}

/// Where a launch's repository, worktree folder and worktree are.
#[derive(Debug)]
struct Layout {
    checkout_pin: Option<File>,
    /// `DIRECTORY/REPO`, canonical.
    pub folder: PathBuf,
    /// The main checkout, canonical.
    pub checkout: PathBuf,
    /// The worktree the launch directory is in, if it is in one.
    pub worktree: Option<String>,
}

/// Look at a launch's working directory, pinned by the descriptor `cwd` (any
/// descriptor of the directory, `O_PATH` included): everything is read through
/// that object, so a pathname a goblin swaps for a symlink while the launch
/// starts cannot make another repository's worktree vouch for this one.
///
/// - the root of a checkout (it contains a `.git` directory) gets
///   `DIRECTORY/REPO`, created if it is missing;
/// - `DIRECTORY/REPO/NAME` or below, when `NAME` is a worktree whose `.git`
///   file and the checkout's `gitdir` record point at each other, gets the
///   folder and that checkout;
/// - anything else is None.
///
/// An Err says why a launch that looked like one gets no support.
fn detect(directory: &Path, cwd: &File, fresh: bool) -> Result<Option<Layout>, String> {
    let here = path_of(cwd.as_raw_fd()).map_err(|e| format!("the working directory: {e}"))?;
    if open_beneath(cwd.as_raw_fd(), ".git", libc::O_PATH | libc::O_DIRECTORY).is_ok() {
        let repo = here
            .file_name()
            .ok_or("the repository root has no name to use for its worktree folder")?;
        let folder = directory.join(repo);
        if fresh {
            fs::create_dir_all(&folder).map_err(|e| {
                format!(
                    "cannot create the worktree folder {}: {e}",
                    folder.display()
                )
            })?;
        } else if fs::symlink_metadata(&folder)
            .is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
        {
            return Ok(None);
        }
        return layout(&folder, &here, None, None).map(Some);
    }
    let Ok(directory) = fs::canonicalize(directory) else {
        return Ok(None);
    };
    let Ok(below) = here.strip_prefix(&directory) else {
        return Ok(None);
    };
    let names: Vec<_> = below.components().map(|c| c.as_os_str()).collect();
    let [repo, name, rest @ ..] = &names[..] else {
        return Ok(None);
    };
    // The worktree's root: this directory, or its ancestor `rest.len()` levels
    // up, by the objects themselves; the path it has now must be the one named.
    let mut root = cwd.try_clone().map_err(|e| e.to_string())?;
    for _ in rest {
        root = File::from(
            open_beneath_parent(root.as_raw_fd()).map_err(|e| format!("the worktree: {e}"))?,
        );
    }
    let worktree = directory.join(repo).join(name);
    if path_of(root.as_raw_fd()).ok().as_deref() != Some(worktree.as_path()) {
        return Err(format!(
            "{} changed while the goblin was starting",
            worktree.display()
        ));
    }
    let git = match open_beneath(root.as_raw_fd(), ".git", libc::O_RDONLY | libc::O_NONBLOCK) {
        Ok(git) => File::from(git),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(error) => {
            return Err(format!(
                "{}: its .git is not a plain file ({error})",
                worktree.display()
            ));
        }
    };
    let name = name
        .to_str()
        .filter(|n| valid_name(n))
        .ok_or_else(|| format!("{} is not a valid worktree name", name.to_string_lossy()))?;
    let (checkout, pin) = checkout_of(&worktree, git).map_err(|e| {
        format!(
            "{} is not a worktree of a repository: {e}",
            worktree.display()
        )
    })?;
    layout(
        &directory.join(repo),
        &checkout,
        Some(name.to_string()),
        Some(pin),
    )
    .map(Some)
}

/// The folder and checkout must exist apart from each other, as canonical
/// paths.
fn layout(
    folder: &Path,
    checkout: &Path,
    worktree: Option<String>,
    checkout_pin: Option<File>,
) -> Result<Layout, String> {
    let folder = fs::canonicalize(folder)
        .map_err(|e| format!("the worktree folder {}: {e}", folder.display()))?;
    if folder.starts_with(checkout) || checkout.starts_with(&folder) {
        return Err(format!(
            "the worktree folder {} and the checkout {} must not contain each other",
            folder.display(),
            checkout.display()
        ));
    }
    Ok(Layout {
        checkout_pin,
        folder,
        checkout: checkout.to_path_buf(),
        worktree,
    })
}

/// The main checkout of the linked worktree that holds a directory, given as a
/// descriptor and the host path it was opened at: that directory, or the
/// nearest one above it with a `.git`, must be a worktree whose checkout
/// points back at it, as at launch. None anywhere else.
pub fn main_checkout(directory: &File, path: &Path) -> Option<(File, PathBuf)> {
    let mut root = directory.try_clone().ok()?;
    for path in path.ancestors() {
        match open_beneath(root.as_raw_fd(), ".git", libc::O_RDONLY | libc::O_NONBLOCK) {
            Ok(git) => {
                if path_of(root.as_raw_fd()).ok()? != path {
                    return None;
                }
                let (checkout, pin) = checkout_of(path, File::from(git)).ok()?;
                return Some((pin, checkout));
            }
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {
                root = File::from(open_beneath_parent(root.as_raw_fd()).ok()?);
            }
            Err(_) => return None,
        }
    }
    None
}

/// The directory above the directory `directory`, by the object itself.
fn open_beneath_parent(directory: RawFd) -> std::io::Result<OwnedFd> {
    let name = CString::new("..").unwrap();
    // SAFETY: a plain syscall with a valid NUL-terminated name.
    let fd = unsafe {
        libc::openat(
            directory,
            name.as_ptr(),
            libc::O_PATH | libc::O_DIRECTORY | libc::O_CLOEXEC,
        )
    };
    if fd < 0 {
        return Err(std::io::Error::last_os_error());
    }
    // SAFETY: the call returned a new descriptor that nothing else owns.
    Ok(unsafe { OwnedFd::from_raw_fd(fd) })
}
/// The path an opened object has now.
fn path_of(fd: RawFd) -> std::io::Result<PathBuf> {
    fs::read_link(format!("/proc/self/fd/{fd}"))
}

/// The Git administrative directory of a linked worktree at `tree`, when
/// evaluation does not see it: the tree's `.git` file names
/// `CHECKOUT/.git/worktrees/ID` outside the tree on its first line, and the
/// tree is not in the goblin's worktree folder, whose launches get the
/// checkout's `.git` through the launch plan. The flag says
/// whether that path is absolute, as worktree detection at launch requires.
/// None for anything else, including unreadable or malformed input.
fn unseen_worktree(tree: &Path, folder: Option<&Path>) -> Option<(PathBuf, bool)> {
    if folder.is_some_and(|f| tree.starts_with(f)) {
        return None;
    }
    // The tree may be writable by a goblin: open without following a link,
    // without blocking, and read a bounded amount.
    let dir = pin(tree).ok()?;
    let git = open_beneath(dir.as_raw_fd(), ".git", libc::O_RDONLY | libc::O_NONBLOCK).ok()?;
    let text = read_small(&mut File::from(git), Path::new(".git")).ok()?;
    let line = text.lines().next()?;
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

/// Explain a failed snapshot without adding any visibility to the evaluator.
pub fn evaluation_hint(tree: &Path, folder: Option<&Path>) -> Option<String> {
    let (repository, absolute) = unseen_worktree(tree, folder)?;
    Some(format!(
        "the flake is in a Git linked worktree whose repository evaluation does not see: {}\n  repository: {}",
        if absolute {
            "launch in it as DIRECTORY/REPO/NAME of a goblin's mkGoblins worktrees.directory, or launch from the main checkout"
        } else {
            "launch from the main checkout: a worktree with a relative gitdir is not detected at launch"
        },
        repository.display(),
    ))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    /// A temporary directory, removed when dropped.
    struct Scratch(PathBuf);
    impl Scratch {
        fn new() -> Self {
            Self(fs::canonicalize(goblins_unix::temp_directory().unwrap()).unwrap())
        }
        fn path(&self) -> &Path {
            &self.0
        }
    }
    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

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

    fn look(directory: &Path, cwd: &Path) -> Result<Option<Layout>, String> {
        detect(directory, &File::open(cwd).unwrap(), true)
    }

    /// A checkout `base/code/api` with a linked worktree `fix` in `base/trees/api`.
    fn repository() -> (Scratch, PathBuf, PathBuf) {
        let base = Scratch::new();
        let root = base.path().to_path_buf();
        let checkout = root.join("code/api");
        fs::create_dir_all(checkout.join(".git")).unwrap();
        let trees = root.join("trees");
        link(&checkout, &trees.join("api/fix"), "fix");
        (base, checkout, trees)
    }
    fn link(checkout: &Path, path: &Path, id: &str) {
        let admin = checkout.join(".git/worktrees").join(id);
        fs::create_dir_all(&admin).unwrap();
        fs::create_dir_all(path).unwrap();
        fs::write(path.join(".git"), format!("gitdir: {}\n", admin.display())).unwrap();
        fs::write(
            admin.join("gitdir"),
            format!("{}\n", path.join(".git").display()),
        )
        .unwrap();
    }

    #[test]
    fn a_checkouts_root_gets_its_folder_and_creates_it() {
        let (_base, checkout, trees) = repository();
        fs::remove_dir_all(trees.join("api")).unwrap();
        let cwd = File::open(&checkout).unwrap();
        assert!(discovery(trees.clone())(&cwd, false).unwrap().is_none());
        assert!(!trees.join("api").exists());
        fs::write(trees.join("api"), "not a directory").unwrap();
        for fresh in [true, false] {
            let error = discovery(trees.clone())(&cwd, fresh).unwrap_err();
            assert!(error.starts_with("worktrees: "), "{error}");
        }
        fs::remove_file(trees.join("api")).unwrap();
        let found = look(&trees, &checkout).unwrap().unwrap();
        assert_eq!(found.folder, trees.join("api"));
        assert_eq!((found.checkout, found.worktree), (checkout, None));
        assert!(found.folder.is_dir());
    }

    #[test]
    fn a_worktree_or_a_directory_below_it_gets_the_checkout() {
        let (_base, checkout, trees) = repository();
        fs::create_dir_all(trees.join("api/fix/src")).unwrap();
        for cwd in [trees.join("api/fix"), trees.join("api/fix/src")] {
            let found = look(&trees, &cwd).unwrap().unwrap();
            assert_eq!(found.folder, trees.join("api"));
            assert_eq!(found.checkout, checkout);
            assert_eq!(found.worktree.as_deref(), Some("fix"));
        }
    }

    #[test]
    fn anything_else_changes_nothing() {
        let (base, checkout, trees) = repository();
        // Below a checkout's root, the folder and the directory themselves,
        // a plain directory in the folder and unrelated places.
        fs::create_dir_all(checkout.join("src")).unwrap();
        fs::create_dir_all(trees.join("api/plain")).unwrap();
        for cwd in [
            checkout.join("src"),
            trees.clone(),
            trees.join("api"),
            trees.join("api/plain"),
            base.path().to_path_buf(),
        ] {
            assert!(matches!(look(&trees, &cwd), Ok(None)), "{}", cwd.display());
        }
        // A directory that does not exist yet turns nothing on.
        assert!(matches!(
            look(&base.path().join("absent"), &trees.join("api/fix")),
            Ok(None)
        ));
    }

    #[test]
    fn a_forged_git_file_is_refused() {
        let (base, checkout, trees) = repository();
        // A second repository the goblin must not be handed.
        let other = base.path().join("code/secret");
        fs::create_dir_all(other.join(".git/worktrees/x")).unwrap();
        fs::write(other.join(".git/worktrees/x/gitdir"), "/nowhere/.git\n").unwrap();
        let forged = trees.join("api/fix/.git");
        fs::write(
            &forged,
            format!("gitdir: {}\n", other.join(".git/worktrees/x").display()),
        )
        .unwrap();
        let error = look(&trees, &trees.join("api/fix")).unwrap_err();
        assert!(error.contains("does not point back"), "{error}");
        // Neither a relative gitdir nor one outside CHECKOUT/.git/worktrees/ID is accepted.
        fs::write(&forged, "gitdir: ../../code/api/.git/worktrees/fix\n").unwrap();
        assert!(
            look(&trees, &trees.join("api/fix"))
                .unwrap_err()
                .contains("absolute")
        );
        fs::write(
            &forged,
            format!("gitdir: {}\n", checkout.join(".git").display()),
        )
        .unwrap();
        assert!(
            look(&trees, &trees.join("api/fix"))
                .unwrap_err()
                .contains("worktrees/ID")
        );
    }

    #[test]
    fn a_symlinked_cwd_detects_the_canonical_worktree() {
        let (_base, _checkout, trees) = repository();
        symlink(trees.join("api/fix"), trees.join("api/alias")).unwrap();
        // The canonical cwd of a symlinked directory is the real one.
        let real = fs::canonicalize(trees.join("api/alias")).unwrap();
        assert_eq!(
            look(&trees, &real).unwrap().unwrap().worktree.as_deref(),
            Some("fix")
        );
    }

    #[test]
    fn a_path_swapped_after_the_directory_was_pinned_cannot_vouch_for_another_repository() {
        let (base, _checkout, trees) = repository();
        // Another repository with a genuine worktree of the same name, in its own folder.
        let other = base.path().join("code/b");
        fs::create_dir_all(other.join(".git")).unwrap();
        link(&other, &trees.join("b/fix"), "fix");
        // The goblin pins DIRECTORY/api/fix, then renames it and plants a symlink to b's worktree.
        let pinned = File::open(trees.join("api/fix")).unwrap();
        fs::rename(trees.join("api/fix"), trees.join("api/saved")).unwrap();
        symlink(trees.join("b/fix"), trees.join("api/fix")).unwrap();
        // The pinned object is still the first worktree, and b's back-pointer proves nothing for it.
        let error = detect(&trees, &pinned, true).unwrap_err();
        assert!(error.contains("does not point back"), "{error}");
        // A pinned directory below the worktree is followed up by the objects, not the names.
        fs::create_dir_all(trees.join("api/saved/src")).unwrap();
        let below = File::open(trees.join("api/saved/src")).unwrap();
        fs::rename(trees.join("api/saved"), trees.join("api/moved")).unwrap();
        assert!(detect(&trees, &below, true).is_err());
    }

    #[test]
    fn overlapping_layouts_are_refused() {
        let base = Scratch::new();
        let root = base.path().to_path_buf();
        // A directory inside the checkout: the folder would contain the checkout's own files.
        let checkout = root.join("api");
        fs::create_dir_all(checkout.join(".git")).unwrap();
        let error = look(&checkout.join("trees"), &checkout).unwrap_err();
        assert!(error.contains("must not contain each other"), "{error}");
        // A checkout inside the folder: folder = DIRECTORY/api, checkout = DIRECTORY/api.
        let inside = root.join("trees/api");
        fs::create_dir_all(inside.join(".git")).unwrap();
        assert!(
            look(&root.join("trees"), &inside)
                .unwrap_err()
                .contains("must not contain")
        );
    }
}
