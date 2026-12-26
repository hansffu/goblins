//! Set up the guest's store without spawning mkdir and mount for every path.
//! Only the runner's read-only share is available at this point. The goblin
//! and its file grants arrive later.
use std::{ffi::CString, fs, io, os::unix::ffi::OsStrExt, path::Path, process::Command, ptr};

pub fn mount() -> io::Result<()> {
    populate(Path::new("/.goblins/store"), Path::new("/nix/store"), bind)
}

fn bind(source: &Path, target: &Path) -> io::Result<()> {
    let source = CString::new(source.as_os_str().as_bytes())?;
    let target = CString::new(target.as_os_str().as_bytes())?;
    goblins_unix::cvt(unsafe {
        libc::mount(
            source.as_ptr(),
            target.as_ptr(),
            ptr::null(),
            libc::MS_BIND,
            ptr::null(),
        )
    })?;
    Ok(())
}

fn populate(
    shared: &Path,
    store: &Path,
    mut bind: impl FnMut(&Path, &Path) -> io::Result<()>,
) -> io::Result<()> {
    for entry in fs::read_dir(shared)? {
        let entry = entry?;
        let name = entry.file_name();
        // Match the shell's * glob. In particular, .registration is input
        // for nix-store, never an output to mount.
        if name.as_bytes().starts_with(b".") {
            continue;
        }
        let source = entry.path();
        let target = store.join(name);
        let kind = entry.file_type()?;
        if kind.is_symlink() {
            // Keep the image tool's copy semantics even for a dangling link.
            if !target.is_symlink()
                && !Command::new("cp")
                    .arg("-P")
                    .arg(&source)
                    .arg(&target)
                    .status()?
                    .success()
            {
                return Err(io::Error::other(format!(
                    "cannot copy {}",
                    source.display()
                )));
            }
        } else if !target.try_exists()? {
            if kind.is_dir() {
                fs::create_dir(&target)?;
            } else {
                fs::File::create_new(&target)?;
            }
            bind(&source, &target)
                .map_err(|e| io::Error::new(e.kind(), format!("{}: {e}", source.display())))?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    #[test]
    fn each_missing_output_gets_its_own_mount_and_links_stay_links() {
        let dir = goblins_unix::temp_directory().unwrap();
        let shared = dir.join("shared");
        let store = dir.join("store");
        fs::create_dir(&shared).unwrap();
        fs::create_dir(&store).unwrap();
        fs::create_dir(shared.join("directory")).unwrap();
        for name in ["file", "present", ".registration"] {
            fs::write(shared.join(name), "shared").unwrap();
        }
        fs::write(store.join("present"), "image").unwrap();
        symlink("missing", shared.join("link")).unwrap();
        symlink("shared", shared.join("existing-link")).unwrap();
        symlink("image", store.join("existing-link")).unwrap();
        let mut mounts = vec![];
        populate(&shared, &store, |source, target| {
            assert_eq!(source.file_name(), target.file_name());
            assert_eq!(source.is_dir(), target.is_dir());
            assert!(target.is_dir() || target.is_file());
            mounts.push(target.to_owned());
            Ok(())
        })
        .unwrap();
        mounts.sort();
        assert_eq!(mounts, [store.join("directory"), store.join("file")]);
        assert!(store.join("directory").is_dir());
        assert!(store.join("file").is_file());
        assert!(!store.join(".registration").exists());
        assert_eq!(fs::read_to_string(store.join("present")).unwrap(), "image");
        assert_eq!(
            fs::read_link(store.join("link")).unwrap(),
            Path::new("missing")
        );
        assert_eq!(
            fs::read_link(store.join("existing-link")).unwrap(),
            Path::new("image")
        );
        fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn a_failed_bind_fails_setup() {
        let dir = goblins_unix::temp_directory().unwrap();
        let shared = dir.join("shared");
        fs::create_dir(&shared).unwrap();
        fs::write(shared.join("file"), "").unwrap();
        let error = populate(&shared, &dir, |_, _| {
            Err(io::ErrorKind::PermissionDenied.into())
        })
        .unwrap_err();
        assert_eq!(error.kind(), io::ErrorKind::PermissionDenied);
        assert!(error.to_string().contains("file"));
        fs::remove_dir_all(dir).unwrap();
    }
}
