//! Managed scope storage under `$XDG_CACHE_HOME/goblins/scopes`. Members see
//! only the named storage directories they mount, never this host tree.
use crate::Result;
use goblins_runtime::config::ScopeDefinition;
use goblins_unix as unix;
use std::{
    collections::{BTreeMap, BTreeSet},
    ffi::{CString, OsString},
    fs::{self, File},
    os::unix::{
        ffi::{OsStrExt, OsStringExt},
        fs::{MetadataExt, OpenOptionsExt},
    },
    path::{Path, PathBuf},
    sync::{Mutex, OnceLock},
};

/// Persistent scopes whose storage lock this controller holds, including
/// instances that are still stopping.
static HELD: OnceLock<Mutex<BTreeSet<String>>> = OnceLock::new();
fn held() -> std::sync::MutexGuard<'static, BTreeSet<String>> {
    HELD.get_or_init(Mutex::default)
        .lock()
        .unwrap_or_else(|e| e.into_inner())
}

pub fn root(create: bool) -> Result<PathBuf> {
    unix::cache_directory("scopes", create)
}

pub struct Storage {
    name: String,
    path: PathBuf,
    temporary: bool,
    directories: BTreeMap<String, File>,
    lock: Option<File>,
}
impl Storage {
    /// `None` while a stopping instance in this controller still holds the
    /// persistent scope's storage; an error if another controller holds it.
    pub fn open(name: &str, definition: &ScopeDefinition) -> Result<Option<Self>> {
        if !goblins_protocol::scope_name(name) {
            return Err("invalid scope name".into());
        }
        let _gate = crate::cleanup::storage_gate()?;
        let root = root(true)?;
        Self::open_at(&root, name, definition, |path| {
            crate::cleanup::temporary_lease("scopes", path)
        })
    }
    /// Exercise real storage/GC lock and lease behavior without resolving a
    /// test runner's process-wide user cache.
    #[cfg(test)]
    pub(crate) fn open_in(
        cache: &Path,
        name: &str,
        definition: &ScopeDefinition,
    ) -> Result<Option<Self>> {
        if !goblins_protocol::scope_name(name) {
            return Err("invalid scope name".into());
        }
        let locks = cache.join("locks");
        unix::private_directory(&locks)?;
        let _gate = crate::cleanup::storage_gate_at(&locks)?;
        let root = cache.join("scopes");
        unix::private_directory(&root)?;
        Self::open_at(&root, name, definition, |path| {
            crate::cleanup::temporary_lease_at(&locks, "scopes", path)
        })
    }
    fn open_at(
        root: &Path,
        name: &str,
        definition: &ScopeDefinition,
        lease: impl FnOnce(&Path) -> Result<File>,
    ) -> Result<Option<Self>> {
        let (path, lock) = if definition.persistent {
            let locks = root.join("locks");
            unix::private_directory(&locks)?;
            let mut held = held();
            if held.contains(name) {
                return Ok(None);
            }
            let lock = unix::lock(&locks.join(name))
                .map_err(|_| format!("scope '{name}' is in use by another controller"))?;
            held.insert(name.to_string());
            let path = root.join(format!("scope-{name}"));
            unix::private_directory(&path)?;
            (path, Some(lock))
        } else {
            let mut template = CString::new(root.join("temporary-XXXXXX").as_os_str().as_bytes())?
                .into_bytes_with_nul();
            if unsafe { libc::mkdtemp(template.as_mut_ptr().cast()) }.is_null() {
                return Err(std::io::Error::last_os_error().into());
            }
            template.pop();
            let path = PathBuf::from(OsString::from_vec(template));
            let lease = lease(&path)?;
            (path, Some(lease))
        };
        let mut storage = Self {
            name: name.to_string(),
            path,
            temporary: !definition.persistent,
            directories: BTreeMap::new(),
            lock,
        };
        for entry in &definition.storage {
            if !goblins_protocol::scope_name(entry) {
                return Err("invalid scope storage name".into());
            }
            let directory = storage.path.join(entry);
            match fs::create_dir(&directory) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => {}
                Err(e) => return Err(e.into()),
            }
            // Members may change a storage directory's mode, but it must stay
            // a real directory owned by this user.
            let meta = fs::symlink_metadata(&directory)?;
            if !meta.is_dir() || meta.uid() != unsafe { libc::getuid() } {
                return Err(
                    format!("unsafe scope storage directory {}", directory.display()).into(),
                );
            }
            let file = File::options()
                .read(true)
                .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
                .open(&directory)?;
            storage.directories.insert(entry.clone(), file);
        }
        Ok(Some(storage))
    }
    pub fn directory(&self, name: &str) -> Result<&File> {
        self.directories
            .get(name)
            .ok_or_else(|| format!("scope has no storage named '{name}'").into())
    }
    pub fn temporary_lease(&self) -> Option<&File> {
        self.temporary.then(|| self.lock.as_ref()).flatten()
    }
}
impl Drop for Storage {
    fn drop(&mut self) {
        if !self.temporary {
            // Release the lock before another instance may take it.
            self.lock.take();
            held().remove(&self.name);
            return;
        }
        self.directories.clear();
        if let Err(error) = remove_tree(&self.path) {
            eprintln!(
                "scope storage cleanup incomplete at {}: {error}",
                self.path.display()
            );
        }
    }
}

/// Members own their files and may have removed write or search permission.
/// Restore owner access on directories before deleting, without following
/// symbolic links out of the tree.
fn remove_tree(path: &Path) -> std::io::Result<()> {
    use std::os::unix::fs::PermissionsExt;
    let meta = fs::symlink_metadata(path)?;
    if meta.is_dir() {
        if meta.mode() & 0o700 != 0o700 {
            fs::set_permissions(path, fs::Permissions::from_mode(meta.mode() | 0o700))?;
        }
        for entry in fs::read_dir(path)? {
            remove_tree(&entry?.path())?;
        }
        fs::remove_dir(path)
    } else {
        fs::remove_file(path)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_persistent_scope_held_by_another_controller_is_refused_until_it_lets_go() {
        let cache = goblins_unix::temp_directory().unwrap();
        let definition = ScopeDefinition {
            persistent: true,
            pid: false,
            docker: false,
            storage: vec!["data".into()],
            ports: None,
        };
        // Another server holds the scope's lock.
        let locks = cache.join("scopes/locks");
        for directory in [cache.join("scopes"), locks.clone()] {
            unix::private_directory(&directory).unwrap();
        }
        let other = unix::lock(&locks.join("held-elsewhere")).unwrap();
        let error = Storage::open_in(&cache, "held-elsewhere", &definition)
            .err()
            .unwrap()
            .to_string();
        assert_eq!(
            error,
            "scope 'held-elsewhere' is in use by another controller"
        );
        drop(other);
        let storage = Storage::open_in(&cache, "held-elsewhere", &definition)
            .unwrap()
            .unwrap();
        // This controller's own stopping instance makes a relaunch wait.
        assert!(
            Storage::open_in(&cache, "held-elsewhere", &definition)
                .unwrap()
                .is_none()
        );
        fs::write(cache.join("scopes/scope-held-elsewhere/data/kept"), "x").unwrap();
        drop(storage);
        Storage::open_in(&cache, "held-elsewhere", &definition)
            .unwrap()
            .unwrap();
        assert!(cache.join("scopes/scope-held-elsewhere/data/kept").exists());
        fs::remove_dir_all(cache).unwrap();
    }
    #[test]
    fn temporary_storage_goes_with_its_instance_and_persistent_storage_stays() {
        let cache = goblins_unix::temp_directory().unwrap();
        let definition = |persistent| ScopeDefinition {
            persistent,
            pid: false,
            docker: false,
            storage: vec!["cache".into()],
            ports: None,
        };
        let temporaries = || {
            fs::read_dir(cache.join("scopes"))
                .unwrap()
                .map(|e| e.unwrap().file_name().into_string().unwrap())
                .filter(|name| name.starts_with("temporary-"))
                .collect::<Vec<_>>()
        };
        // Each instance of a temporary scope gets a fresh directory, removed
        // with the instance even when a member made it unreadable.
        let first = Storage::open_in(&cache, "scratch", &definition(false))
            .unwrap()
            .unwrap();
        let [directory] = &temporaries()[..] else {
            panic!("{:?}", temporaries())
        };
        let directory = cache.join("scopes").join(directory);
        fs::create_dir(directory.join("cache/locked")).unwrap();
        fs::write(directory.join("cache/locked/file"), "temporary").unwrap();
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(
            directory.join("cache/locked"),
            fs::Permissions::from_mode(0),
        )
        .unwrap();
        let second = Storage::open_in(&cache, "scratch", &definition(false))
            .unwrap()
            .unwrap();
        assert_eq!(temporaries().len(), 2);
        drop(first);
        assert!(!directory.exists());
        drop(second);
        assert!(temporaries().is_empty());
        // A persistent scope's storage is at its name and outlives instances.
        let kept = Storage::open_in(&cache, "kept", &definition(true))
            .unwrap()
            .unwrap();
        fs::write(cache.join("scopes/scope-kept/cache/file"), "kept").unwrap();
        drop(kept);
        let kept = Storage::open_in(&cache, "kept", &definition(true))
            .unwrap()
            .unwrap();
        assert_eq!(
            fs::read_to_string(cache.join("scopes/scope-kept/cache/file")).unwrap(),
            "kept"
        );
        drop(kept);
        fs::remove_dir_all(cache).unwrap();
    }
    #[test]
    fn temporary_storage_is_removed_even_without_owner_permissions() {
        let temp = std::env::temp_dir().join(format!("goblins-storage-{}", std::process::id()));
        fs::create_dir_all(temp.join("a/b")).unwrap();
        fs::write(temp.join("a/b/file"), "x").unwrap();
        use std::os::unix::fs::PermissionsExt;
        fs::set_permissions(temp.join("a"), fs::Permissions::from_mode(0o000)).unwrap();
        remove_tree(&temp).unwrap();
        assert!(!temp.exists());
    }
}
