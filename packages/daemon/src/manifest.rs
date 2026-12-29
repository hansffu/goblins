//! Locate a manifest only on the machine and command that will consume it.
use crate::Result;
use goblins_protocol::contract;
use std::path::{Path, PathBuf};

/// Keep the installation link intact across the background server re-exec.
pub fn explicit(runtime: Option<PathBuf>) -> Result<Option<PathBuf>> {
    runtime
        .or_else(|| env("GOBLINS_MANIFEST"))
        .or_else(|| env("GOBLINS_DEFAULT_MANIFEST"))
        .map(|path| {
            if path.as_os_str().is_empty() {
                return Err("the selected Goblins manifest path is empty".into());
            }
            Ok(std::path::absolute(path)?)
        })
        .transpose()
}

fn env(key: &str) -> Option<PathBuf> {
    std::env::var_os(key).map(PathBuf::from)
}

pub fn list(runtime: &Path) -> Result<contract::ConfigurationsListResult> {
    let configuration = runtime
        .to_str()
        .ok_or("manifest path is not UTF-8")?
        .to_owned();
    let manifest = goblins_runtime::config::validate(runtime)?;
    let targets = manifest
        .goblins
        .into_iter()
        .map(|(name, config)| contract::ConfigurationTarget {
            name,
            description: config.description,
            protocol: Some(config.protocol),
            // A box has a Nix of its own.
            nix: config.allow_nix || config.boxlite.is_some(),
            scope: config.scope,
            allowed_scopes: config.allowed_scopes,
            options: crate::controller::target_options(&config.launch_options),
        })
        .collect();
    Ok(contract::ConfigurationsListResult {
        configuration,
        targets,
    })
}

fn locate(
    runtime: Option<PathBuf>,
    env: impl Fn(&str) -> Option<PathBuf>,
    system: &Path,
) -> Result<Option<PathBuf>> {
    if runtime.is_some() {
        return Ok(runtime);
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
    locate(
        explicit(runtime)?,
        env,
        Path::new("/etc/goblins/manifest.json"),
    )?
    .map(resolve)
    .transpose()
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
            r#"{"api":6,"helper_api":7,"goblins":{},"scopes":{}}"#,
        )
        .unwrap();
        fs::write(&next, "broken").unwrap();
        symlink(&first, &link).unwrap();
        let selected = resolve(link.clone()).unwrap();
        fs::remove_file(&link).unwrap();
        symlink(&next, &link).unwrap();
        let listed = list(&selected).unwrap();
        assert_eq!(listed.configuration, first.to_str().unwrap());
        assert!(list(&resolve(link).unwrap()).is_err());
        fs::remove_dir_all(root).unwrap();
    }
}
