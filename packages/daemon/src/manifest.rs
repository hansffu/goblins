//! Locate a manifest only on the machine and command that will consume it.
use goblins_controller::Result;
use std::path::{Path, PathBuf};

/// Keep the installation link intact across the background server re-exec.
pub fn locator(runtime: Option<PathBuf>) -> Result<Option<PathBuf>> {
    locate(
        runtime,
        |key| std::env::var_os(key).map(PathBuf::from),
        Path::new("/etc/goblins/manifest.json"),
    )
}

fn locate(
    runtime: Option<PathBuf>,
    env: impl Fn(&str) -> Option<PathBuf>,
    system: &Path,
) -> Result<Option<PathBuf>> {
    if let Some(path) = runtime
        .or_else(|| env("GOBLINS_MANIFEST"))
        .or_else(|| env("GOBLINS_DEFAULT_MANIFEST"))
    {
        if path.as_os_str().is_empty() {
            return Err("the selected Goblins manifest path is empty".into());
        }
        return Ok(Some(std::path::absolute(path)?));
    }
    let user = env("XDG_CONFIG_HOME")
        .filter(|p| p.is_absolute())
        .or_else(|| {
            env("HOME")
                .filter(|p| p.is_absolute())
                .map(|p| p.join(".config"))
        })
        .map(|p| p.join("goblins/manifest.json"));
    for path in user.into_iter().chain([system.to_owned()]) {
        // A dangling installation link is a broken selection, not permission
        // to silently use a different set of configurations.
        match path.symlink_metadata() {
            Ok(_) => return Ok(Some(path)),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => continue,
            Err(e) => return Err(format!("manifest {}: {e}", path.display()).into()),
        }
    }
    Ok(None)
}

pub fn resolve(path: PathBuf) -> Result<PathBuf> {
    path.canonicalize()
        .map_err(|e| format!("manifest {}: {e}", path.display()).into())
}

pub fn optional(runtime: Option<PathBuf>) -> Result<Option<PathBuf>> {
    locator(runtime)?.map(resolve).transpose()
}

pub fn required(runtime: Option<PathBuf>) -> Result<PathBuf> {
    optional(runtime)?.ok_or_else(|| {
        "no Goblins manifest found; set GOBLINS_MANIFEST or install goblins/manifest.json in your configuration directory".into()
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{fs, os::unix::fs::symlink};

    #[test]
    fn only_absent_defaults_fall_through() {
        let root = goblins_unix::temp_directory().unwrap();
        let system = root.join("system");
        let home = root.join(".config/goblins/manifest.json");
        let user = root.join("xdg/goblins/manifest.json");
        let find = |xdg: Option<PathBuf>| {
            locate(
                None,
                |key| match key {
                    "HOME" => Some(root.clone()),
                    "XDG_CONFIG_HOME" => xdg.clone(),
                    _ => None,
                },
                &system,
            )
        };
        assert_eq!(find(None).unwrap(), None);
        fs::write(&system, "").unwrap();
        fs::create_dir_all(home.parent().unwrap()).unwrap();
        fs::write(&home, "").unwrap();
        assert_eq!(find(None).unwrap(), Some(home.clone()));
        assert_eq!(find(Some("relative".into())).unwrap(), Some(home));
        assert_eq!(find(Some(root.join("xdg"))).unwrap(), Some(system.clone()));
        fs::create_dir_all(user.parent().unwrap()).unwrap();
        symlink("missing", &user).unwrap();
        let selected = find(Some(root.join("xdg"))).unwrap().unwrap();
        assert_eq!(selected, user);
        assert!(resolve(selected).is_err());
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn a_link_switch_does_not_mix_catalogues_and_paths() {
        let root = goblins_unix::temp_directory().unwrap();
        let link = root.join("current");
        let first = root.join("first");
        let next = root.join("next");
        fs::write(
            &first,
            r#"{"api":5,"helper_api":6,"goblins":{},"scopes":{}}"#,
        )
        .unwrap();
        fs::write(&next, "broken").unwrap();
        symlink(&first, &link).unwrap();
        let selected = resolve(link.clone()).unwrap();
        fs::remove_file(&link).unwrap();
        symlink(&next, &link).unwrap();
        let listed = crate::configurations(&selected).unwrap();
        assert_eq!(listed["configuration"], first.to_str().unwrap());
        assert!(crate::configurations(&resolve(link).unwrap()).is_err());
        fs::remove_dir_all(root).unwrap();
    }
}
