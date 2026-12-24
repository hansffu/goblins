//! Bounded manifest data parsing and selection; no sandbox or Nix work.
use super::{Configuration, Editor, Handlers, MAX_RUN_TARGETS, Manifest, Scope};
use crate::Result;
use std::{collections::BTreeMap, path::Path};
const MAX_MANIFEST_BYTES: u64 = 1024 * 1024;
/// The manifest API this daemon reads, and the mount helper API it speaks.
const API: u32 = 6;
const HELPER_API: u32 = 7;
fn bytes(path: &Path) -> Result<Vec<u8>> {
    goblins_unix::read_regular(path, MAX_MANIFEST_BYTES, "configuration")
}
fn parse(path: &Path, bytes: &[u8]) -> Result<Manifest> {
    serde_json::from_slice(bytes)
        .map_err(|e| format!("invalid configuration {}: {e}", path.display()).into())
}
/// Parse bounded manifest data; versions are checked by `validate` and
/// `select`, not here.
pub fn read(path: &Path) -> Result<Manifest> {
    parse(path, &bytes(path)?)
}
/// The SHA-256 of manifest contents, as lowercase hex: what a host launch
/// with options records of the manifest it was validated against.
pub fn digest(bytes: &[u8]) -> String {
    use sha2::Digest;
    sha2::Sha256::digest(bytes)
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect()
}
/// Validate a manifest as `validate` does, and return the digest of the
/// contents that were validated.
pub fn validate_with_digest(path: &Path) -> Result<(Manifest, String)> {
    let bytes = bytes(path)?;
    Ok((validated_bytes(path, &bytes)?, digest(&bytes)))
}
/// Validate a manifest whose contents must still have this digest, so what
/// is launched is what a host launch with options was validated against.
pub fn validate_matching(path: &Path, expected: &str) -> Result<Manifest> {
    let bytes = bytes(path)?;
    if digest(&bytes) != expected {
        return Err(format!(
            "configuration {} changed after the launch was accepted",
            path.display()
        )
        .into());
    }
    validated_bytes(path, &bytes)
}
/// The configured host editor, if any.
pub fn editor(manifest: &Manifest) -> Result<Option<Editor>> {
    match &manifest.editor {
        Some(editor)
            if editor.kind != "emacs"
                || editor.command.is_empty()
                || editor.command.contains('\0') =>
        {
            Err("invalid editor configuration".into())
        }
        editor => Ok(editor.clone()),
    }
}
pub fn select(
    manifest: &Manifest,
    name: &str,
    scope: Option<&str>,
    env: impl Fn(&str) -> Option<String>,
) -> Result<Configuration> {
    check(manifest)?;
    let config = manifest.goblins.get(name).cloned().ok_or_else(|| {
        format!(
            "unknown goblin; available: {}",
            manifest
                .goblins
                .keys()
                .cloned()
                .collect::<Vec<_>>()
                .join(", ")
        )
    })?;
    resolve(manifest, name, config, scope, env)
}
/// Read a manifest and check everything about it that does not depend
/// on the goblin selected: versions, scope catalog, run-target bounds and
/// editor. A manifest that passes may become the daemon's current one.
pub fn validate(path: &Path) -> Result<Manifest> {
    validated_bytes(path, &bytes(path)?)
}
fn validated_bytes(path: &Path, bytes: &[u8]) -> Result<Manifest> {
    // The record fields differ between manifest versions, so the strict
    // parse would report an older manifest as invalid: check the versions
    // first, from the same bytes, when they can be read.
    #[derive(serde::Deserialize)]
    struct Versions {
        api: u32,
        helper_api: u32,
    }
    if let Ok(v) = serde_json::from_slice::<Versions>(bytes) {
        versions(v.api, v.helper_api)?;
    }
    let manifest = parse(path, bytes)?;
    check(&manifest)?;
    editor(&manifest)?;
    Ok(manifest)
}
fn versions(api: u32, helper_api: u32) -> Result<()> {
    if api != API || helper_api != HELPER_API {
        return Err("incompatible manifest/helper API".into());
    }
    Ok(())
}
fn check(manifest: &Manifest) -> Result<()> {
    versions(manifest.api, manifest.helper_api)?;
    for (scope, definition) in &manifest.scopes {
        if !goblins_protocol::scope_name(scope)
            || definition
                .storage
                .iter()
                .any(|s| !goblins_protocol::scope_name(s))
        {
            return Err("invalid scope catalog".into());
        }
        if let Some(ports) = &definition.ports {
            crate::config::check_mappings(&ports.forward, &ports.reverse)
                .map_err(|e| format!("invalid ports for scope '{scope}': {e}"))?;
        }
    }
    for (name, config) in &manifest.goblins {
        for config in std::iter::once(config).chain(config.scopes.values()) {
            match &config.on_attach {
                Some(on_attach) => Handlers::check(on_attach, config.on_detach.as_ref())
                    .map_err(|e| format!("{e} for '{name}'"))?,
                None if config.on_detach.is_some() => {
                    return Err(format!("onDetach without onAttach for '{name}'").into());
                }
                None => (),
            }
        }
        for config in std::iter::once(config).chain(config.scopes.values()) {
            crate::config::check_mappings(&config.ports.forward, &config.ports.reverse)
                .map_err(|e| format!("invalid ports for '{name}': {e}"))?;
        }
        check_launch_options(name, config)?;
        let targets = &config.allowed_run_targets;
        if targets.len() > MAX_RUN_TARGETS
            || !targets.iter().all(|c| goblins_protocol::identifier(c))
        {
            return Err(format!(
                "invalid allowed_run_targets for '{name}': at most {MAX_RUN_TARGETS} names of at most 64 characters"
            )
            .into());
        }
    }
    Ok(())
}
/// The bounds and grammars mkGoblin applies to `launchOptions`. Scope
/// variants carry none, and no variant's `args` may end the options before
/// the chosen arguments that follow them.
fn check_launch_options(name: &str, config: &Configuration) -> Result<()> {
    let text = |t: &Option<String>| {
        t.as_ref()
            .is_none_or(|t| t.len() <= 200 && !t.contains(['\n', '\r']))
    };
    let valid = config.launch_options.len() <= goblins_protocol::MAX_LAUNCH_OPTIONS
        && config.launch_options.iter().all(|(option, o)| {
            goblins_protocol::launch_option_name(option)
                && text(&o.description)
                && (1..=64).contains(&o.choices.len())
                && o.choices.iter().all(|(choice, c)| {
                    goblins_protocol::launch_choice(choice)
                        && text(&c.description)
                        && (1..=16).contains(&c.args.len())
                        && c.args.iter().all(|a| a.len() <= 256 && a != "--")
                })
        })
        && config.scopes.values().all(|v| v.launch_options.is_empty())
        && (config.launch_options.is_empty()
            || std::iter::once(config)
                .chain(config.scopes.values())
                .all(|v| !v.args.iter().any(|a| a == "--")));
    if valid {
        Ok(())
    } else {
        Err(format!("invalid launch_options for '{name}'").into())
    }
}
/// mkGoblins' `worktrees.directory`, expanded like file grants from the
/// daemon's environment. None when worktrees are off.
pub fn worktrees_directory(
    manifest: &Manifest,
    env: impl Fn(&str) -> Option<String>,
) -> Result<Option<std::path::PathBuf>> {
    let Some(raw) = &manifest.worktrees.directory else {
        return Ok(None);
    };
    let path = crate::binds::expand(raw, env)?;
    if path.parent().is_none() {
        return Err("worktrees.directory cannot be the root".into());
    }
    Ok(Some(path))
}
/// The configurations a top-level configuration may run as raid
/// members; unknown names have none. Scope variants never carry the list.
pub fn run_targets(manifest: &Manifest, name: &str) -> Vec<String> {
    match manifest.goblins.get(name) {
        Some(config) => config.allowed_run_targets.clone(),
        None => vec![],
    }
}
/// Resolve a run target for the scope its owner runs in. It never selects
/// a scope: a different default scope is ignored. A box that needs no scope
/// runs without one in place of a scope it may not join.
pub fn select_inherited(
    manifest: &Manifest,
    name: &str,
    scope: Option<&str>,
    env: impl Fn(&str) -> Option<String>,
) -> Result<Configuration> {
    let config = manifest
        .goblins
        .get(name)
        .cloned()
        .ok_or_else(|| format!("unknown goblin '{name}'"))?;
    match (scope, &config.scope) {
        (None, Some(required)) => {
            Err(format!("'{name}' requires scope '{required}'; its owner has no scope").into())
        }
        (Some(scope), default)
            if default.as_deref() != Some(scope)
                && !config.allowed_scopes.iter().any(|s| s == scope) =>
        {
            if config.boxlite.is_some() && default.is_none() {
                return resolve(manifest, name, config, None, env);
            }
            Err(format!("'{name}' does not allow scope '{scope}'").into())
        }
        _ => resolve(manifest, name, config, scope, env),
    }
}
fn resolve(
    manifest: &Manifest,
    name: &str,
    mut config: Configuration,
    scope: Option<&str>,
    env: impl Fn(&str) -> Option<String>,
) -> Result<Configuration> {
    let permitted: Vec<_> = config
        .scope
        .iter()
        .chain(&config.allowed_scopes)
        .cloned()
        .collect();
    if permitted
        .iter()
        .any(|s| !manifest.scopes.contains_key(s) || !config.scopes.contains_key(s))
    {
        return Err("configuration references an undeclared scope".into());
    }
    let Some(selected) = scope.map(str::to_string).or(config.scope.clone()) else {
        if !config.scope_storage.is_empty() {
            return Err("scope storage requires a scope".into());
        }
        return Ok(config);
    };
    if !permitted.contains(&selected) {
        return Err(format!(
            "scope '{selected}' is not allowed for '{name}'; allowed: {}",
            permitted.join(", ")
        )
        .into());
    }
    let definition = manifest.scopes[&selected].clone();
    let mut variant = config.scopes.remove(&selected).unwrap();
    let mut mounts = BTreeMap::new();
    for (storage, raw) in &variant.scope_storage {
        // Expanded like file grants, with the host environment.
        let path = crate::binds::expand(raw, &env)?;
        if !definition.storage.contains(storage) || path.parent().is_none() {
            return Err(format!("invalid scope storage mount '{storage}'").into());
        }
        crate::binds::validate(&path, &[])?;
        mounts.insert(storage.clone(), path);
    }
    variant.selected_scope = Some(Scope {
        name: selected,
        definition,
        mounts,
    });
    Ok(variant)
}
#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{OnAttach, handler_arguments, resume_arguments};
    use serde_json::{Value, json};

    fn goblin(extra: Value) -> Value {
        let mut value = record();
        value
            .as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        value
    }
    /// The fields every current record has.
    fn record() -> Value {
        json!({
            "allow_nix": false, "entry": "/unused/bin/bash", "posix_shell": "/unused/bin/bash",
            "initial_packages": [], "initial_roots": "/unused",
            "binds": {"rw": [], "ro": []},
            "bwrap": "/unused", "pasta": "/unused",
            "args": [], "env": {}, "client_package": "/unused", "helper": "/unused",
            "flake": "unused",
        })
    }
    fn manifest(goblins: Value) -> Value {
        json!({
            "api": 6, "helper_api": 7, "goblins": goblins,
            "scopes": {
                "work": {"persistent": false, "pid": true},
                "other": {"persistent": false, "pid": true},
            },
        })
    }
    fn parse(value: Value) -> Manifest {
        serde_json::from_value(value).unwrap()
    }
    /// Validate a manifest written to a file, as the daemon reads it.
    fn validated(value: &Value) -> Result<Manifest> {
        let directory = goblins_unix::temp_directory().unwrap();
        let path = directory.join("manifest.json");
        std::fs::write(&path, value.to_string()).unwrap();
        let result = crate::config::validate(&path);
        std::fs::remove_dir_all(directory).unwrap();
        result
    }

    #[test]
    fn typed_bind_lists_are_incompatible_even_when_empty() {
        let mut old = manifest(json!({"shell": goblin(json!({}))}));
        old["goblins"]["shell"]["binds"] =
            json!({"rw_dirs": [], "rw_files": [], "ro_dirs": [], "ro_files": []});
        old["api"] = json!(5);
        assert_eq!(
            validated(&old).err().unwrap().to_string(),
            "incompatible manifest/helper API"
        );
        old["api"] = json!(API);
        assert!(
            validated(&old)
                .err()
                .unwrap()
                .to_string()
                .starts_with("invalid configuration")
        );
    }

    #[test]
    fn the_old_package_only_helper_cannot_launch_a_session() {
        let mut old = manifest(json!({"shell": goblin(json!({}))}));
        old["helper_api"] = json!(6);
        assert_eq!(
            validated(&old).err().unwrap().to_string(),
            "incompatible manifest/helper API"
        );
    }

    #[test]
    fn the_pinned_nixpkgs_entry_is_optional() {
        let absent = parse(manifest(json!({"shell": goblin(json!({}))})));
        assert_eq!(absent.goblins["shell"].nixpkgs, None);
        let present = parse(manifest(json!({
            "shell": goblin(json!({"nixpkgs": "/nix/store/abc-source"}))
        })));
        assert_eq!(
            present.goblins["shell"].nixpkgs.as_deref(),
            Some(std::path::Path::new("/nix/store/abc-source"))
        );
    }

    #[test]
    fn reading_is_distinct_from_validation_and_selection_preserves_error_order() {
        let dir = goblins_unix::temp_directory().unwrap();
        let path = dir.join("manifest.json");
        let mut old = manifest(json!({"shell": goblin(json!({}))}));
        old["api"] = json!(1);
        old["editor"] = json!({"kind":"invalid", "command":""});
        std::fs::write(&path, old.to_string()).unwrap();
        let data = read(&path).unwrap();
        assert_eq!(data.api, 1);
        assert_eq!(
            validate(&path).err().unwrap().to_string(),
            "incompatible manifest/helper API"
        );
        assert_eq!(
            select(&data, "absent", None, |_| None)
                .err()
                .unwrap()
                .to_string(),
            "incompatible manifest/helper API"
        );
        old["api"] = json!(API);
        std::fs::write(&path, old.to_string()).unwrap();
        let data = read(&path).unwrap();
        assert_eq!(
            select(&data, "absent", None, |_| None)
                .err()
                .unwrap()
                .to_string(),
            "unknown goblin; available: shell"
        );
        // Selected launch validation has never checked the global editor.
        assert!(select(&data, "shell", None, |_| None).is_ok());
        assert_eq!(
            validate(&path).err().unwrap().to_string(),
            "invalid editor configuration"
        );
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn a_version_2_manifest_fails_validation_with_the_version_error() {
        // A goblin record as manifest API 2 wrote it.
        let v2 = json!({
            "api": 2, "helper_api": 7, "scopes": {},
            "goblins": {"shell": {
                "build_spec": "/nix/store/00000000000000000000000000000000-spec.json",
                "args": [], "env": {}, "client_package": "/unused",
                "helper": "/unused", "flake": "unused",
            }},
        });
        let dir = goblins_unix::temp_directory().unwrap();
        let path = dir.join("manifest.json");
        std::fs::write(&path, v2.to_string()).unwrap();
        assert_eq!(
            validate(&path).err().unwrap().to_string(),
            "incompatible manifest/helper API"
        );
        let error = read(&path).err().unwrap().to_string();
        assert!(error.starts_with("invalid configuration "), "{error}");
        // API 3 predates port forwards; its records would read, but a daemon
        // must not run a configuration whose ports it would ignore.
        let mut v3 = manifest(json!({"shell": goblin(json!({}))}));
        v3["api"] = json!(3);
        std::fs::write(&path, v3.to_string()).unwrap();
        assert_eq!(
            validate(&path).err().unwrap().to_string(),
            "incompatible manifest/helper API"
        );
        // API 4 predates reverses, which a daemon must not ignore either.
        v3["api"] = json!(4);
        std::fs::write(&path, v3.to_string()).unwrap();
        assert_eq!(
            validate(&path).err().unwrap().to_string(),
            "incompatible manifest/helper API"
        );
        let current = manifest(json!({"shell": goblin(json!({}))}));
        std::fs::write(&path, current.to_string()).unwrap();
        assert!(validate(&path).is_ok());
        std::fs::remove_dir_all(dir).unwrap();
    }
    #[test]
    fn scope_mounts_expand_only_the_injected_environment_in_the_existing_order() {
        let mut value = manifest(json!({"shell": goblin(json!({
            "scope":"work",
            "scopes":{"work":goblin(json!({"scope_storage":{"cache":"${CACHE}/data"}}))}
        }))}));
        value["scopes"]["work"]["storage"] = json!(["cache"]);
        let selected = select(&parse(value.clone()), "shell", None, |name| {
            assert_eq!(name, "CACHE");
            Some("/home/injected".into())
        })
        .unwrap();
        assert_eq!(
            selected.selected_scope.unwrap().mounts["cache"],
            Path::new("/home/injected/data")
        );
        assert_eq!(
            select(&parse(value.clone()), "shell", None, |_| None)
                .err()
                .unwrap()
                .to_string(),
            "unset host bind variable: CACHE"
        );
        value["scopes"]["work"]["storage"] = json!([]);
        // Expansion precedes storage membership, which precedes protected paths.
        assert_eq!(
            select(&parse(value.clone()), "shell", None, |_| None)
                .err()
                .unwrap()
                .to_string(),
            "unset host bind variable: CACHE"
        );
        assert_eq!(
            select(&parse(value), "shell", None, |_| Some("/nix".into()))
                .err()
                .unwrap()
                .to_string(),
            "invalid scope storage mount 'cache'"
        );
    }
    #[test]
    fn manifest_reads_keep_the_one_mib_limit_and_follow_regular_symlinks() {
        let dir = goblins_unix::temp_directory().unwrap();
        let path = dir.join("manifest.json");
        let value = manifest(json!({"shell": goblin(json!({}))}));
        let mut bytes = value.to_string().into_bytes();
        bytes.resize(MAX_MANIFEST_BYTES as usize, b' ');
        std::fs::write(&path, &bytes).unwrap();
        assert!(read(&path).is_ok());
        let alias = dir.join("alias.json");
        std::os::unix::fs::symlink(&path, &alias).unwrap();
        assert!(read(&alias).is_ok());
        bytes.push(b' ');
        std::fs::write(&path, &bytes).unwrap();
        assert_eq!(
            read(&path).err().unwrap().to_string(),
            "configuration exceeds 1 MiB"
        );
        assert_eq!(
            validate(&path).err().unwrap().to_string(),
            "configuration exceeds 1 MiB"
        );
        std::fs::write(&path, "invalid").unwrap();
        for result in [read(&path), validate(&path)] {
            let error = result.err().unwrap().to_string();
            assert!(error.starts_with("invalid configuration "), "{error}");
        }
        std::fs::remove_dir_all(dir).unwrap();
    }

    #[test]
    fn run_targets_come_from_the_top_level_configuration() {
        let m = parse(manifest(json!({
            "coordinator": goblin(json!({
                "allowed_run_targets": ["reviewer"], "scope": "work",
                "scopes": {"work": goblin(json!({}))},
            })),
            "reviewer": goblin(json!({})),
        })));
        assert_eq!(run_targets(&m, "coordinator"), ["reviewer"]);
        assert!(run_targets(&m, "reviewer").is_empty());
        assert!(run_targets(&m, "unknown").is_empty());
    }

    #[test]
    fn run_targets_resolve_for_the_owner_scope() {
        let boxlite = json!({
            "runner": "/unused", "guest_agent": "/unused", "image": "/unused",
            "cpus": 1, "memory_mib": 512, "disk_gb": 1,
        });
        let goblins = json!({
            // A different default scope is ignored, never followed.
            "member": goblin(json!({
                "scope": "other", "allowed_scopes": ["work"],
                "scopes": {
                    "other": goblin(json!({"description": "member in other"})),
                    "work": goblin(json!({"description": "member in work"})),
                },
            })),
            "elsewhere": goblin(json!({
                "scope": "other", "scopes": {"other": goblin(json!({}))},
            })),
            "unscoped": goblin(json!({})),
            "required": goblin(json!({
                "scope": "work", "scopes": {"work": goblin(json!({}))},
            })),
            "joins": goblin(json!({
                "allowed_scopes": ["work"], "scopes": {"work": goblin(json!({}))},
            })),
            "box": goblin(json!({"boxlite": boxlite})),
            "box-elsewhere": goblin(json!({
                "boxlite": boxlite,
                "scope": "other", "scopes": {"other": goblin(json!({}))},
            })),
        });
        let m = parse(manifest(goblins));
        let member = select_inherited(&m, "member", Some("work"), |_| None).unwrap();
        assert_eq!(member.description, "member in work");
        assert_eq!(member.selected_scope.as_ref().unwrap().name, "work");
        assert!(select_inherited(&m, "required", Some("work"), |_| None).is_ok());
        assert!(select_inherited(&m, "joins", Some("work"), |_| None).is_ok());
        assert!(
            select_inherited(&m, "joins", None, |_| None)
                .unwrap()
                .selected_scope
                .is_none()
        );
        assert!(select_inherited(&m, "unscoped", None, |_| None).is_ok());
        // A box runs without the owner's scope, unless it needs one itself.
        let boxed = select_inherited(&m, "box", Some("work"), |_| None).unwrap();
        assert!(boxed.selected_scope.is_none());
        for (name, scope, error) in [
            (
                "elsewhere",
                Some("work"),
                "'elsewhere' does not allow scope 'work'",
            ),
            (
                "unscoped",
                Some("work"),
                "'unscoped' does not allow scope 'work'",
            ),
            (
                "box-elsewhere",
                Some("work"),
                "'box-elsewhere' does not allow scope 'work'",
            ),
            (
                "required",
                None,
                "'required' requires scope 'work'; its owner has no scope",
            ),
            ("absent", None, "unknown goblin 'absent'"),
        ] {
            assert_eq!(
                select_inherited(&m, name, scope, |_| None)
                    .err()
                    .unwrap()
                    .to_string(),
                error
            );
        }
    }

    #[test]
    fn a_launch_selects_only_a_scope_its_configuration_allows() {
        let goblins = json!({
            "loner": goblin(json!({
                "allowed_scopes": ["work"], "scopes": {"work": goblin(json!({}))},
            })),
        });
        let select = |scope| select(&parse(manifest(goblins.clone())), "loner", scope, |_| None);
        // No default scope: an unscoped launch has none.
        assert!(select(None).unwrap().selected_scope.is_none());
        assert_eq!(
            select(Some("work")).unwrap().selected_scope.unwrap().name,
            "work"
        );
        assert_eq!(
            select(Some("other")).err().unwrap().to_string(),
            "scope 'other' is not allowed for 'loner'; allowed: work"
        );
    }
    #[test]
    fn launch_options_are_parsed_and_bounded_like_mkgoblin() {
        let options =
            |value: Value| manifest(json!({"shell": goblin(json!({"launch_options": value}))}));
        let model = json!({"model": {"description": "Model", "choices": {
            "gpt-5.5": {"description": null, "args": ["-c", "model=\"gpt-5.5\""]}}}});
        let parsed = validated(&options(model.clone())).unwrap();
        let option = &parsed.goblins["shell"].launch_options["model"];
        assert_eq!(option.description.as_deref(), Some("Model"));
        assert_eq!(option.choices["gpt-5.5"].args, ["-c", "model=\"gpt-5.5\""]);
        // Absent means none, so manifests before launch options still parse.
        let none = validated(&manifest(json!({"shell": goblin(json!({}))}))).unwrap();
        assert!(none.goblins["shell"].launch_options.is_empty());
        let choice = |c: Value| json!({"mode": {"choices": c}});
        let many = |n: usize, item: Value| -> Value {
            (0..n)
                .map(|i| (format!("x{i}"), item.clone()))
                .collect::<serde_json::Map<_, _>>()
                .into()
        };
        for bad in [
            choice(json!({})),
            choice(json!({"fast": {"args": []}})),
            choice(json!({"fast": {"args": ["--"]}})),
            choice(json!({"fast": {"args": ["x".repeat(257)]}})),
            choice(json!({"fast": {"args": vec!["x"; 17]}})),
            choice(json!({"a=b": {"args": ["x"]}})),
            choice(json!({".a": {"args": ["x"]}})),
            choice(json!({"x".repeat(65): {"args": ["x"]}})),
            choice(json!({"fast": {"args": ["x"], "description": "a\nb"}})),
            choice(json!({"fast": {"args": ["x"], "description": "x".repeat(201)}})),
            // Bytes, as Nix counts them.
            choice(json!({"fast": {"args": ["x"], "description": "æ".repeat(101)}})),
            choice(many(65, json!({"args": ["x"]}))),
            json!({"mo.de": {"choices": {"fast": {"args": ["x"]}}}}),
            json!({"x".repeat(33): {"choices": {"fast": {"args": ["x"]}}}}),
            many(17, json!({"choices": {"fast": {"args": ["x"]}}})),
        ] {
            let error = validated(&options(bad.clone())).err().unwrap().to_string();
            assert_eq!(error, "invalid launch_options for 'shell'", "{bad}");
        }
        // Unknown fields, such as a choice environment, are refused.
        assert!(
            validated(&options(choice(
                json!({"fast": {"args": ["x"], "env": {}}})
            )))
            .is_err()
        );
        // Variants carry none, and no variant's args end the options early.
        let scoped = |variant: Value, args: Value| {
            manifest(json!({"shell": goblin(json!({
                "launch_options": model, "args": args, "allowed_scopes": ["work"],
                "scopes": {"work": goblin(variant)},
            }))}))
        };
        assert!(validated(&scoped(json!({}), json!(["--base"]))).is_ok());
        for bad in [
            scoped(json!({"launch_options": model}), json!([])),
            scoped(json!({"args": ["--"]}), json!([])),
            scoped(json!({}), json!(["--"])),
        ] {
            assert!(validated(&bad).is_err(), "{bad}");
        }
    }

    #[test]
    fn the_catalogue_fixes_a_members_arguments_from_its_scope_variant() {
        let options = json!({
            "mode": {"choices": {"fast": {"args": ["--fast"]}}},
            "config": {"choices": {"x": {"args": ["-c", "x={a=1}"]}}},
        });
        let value = manifest(json!({"shell": goblin(json!({
            "description": "A shell", "args": ["--base"], "launch_options": options,
            "allowed_scopes": ["work"], "scopes": {"work": goblin(json!({"args": ["--work"]}))},
        }))}));
        let catalogue = crate::config::Catalogue::new(&validated(&value).unwrap());
        let chosen = |pairs: &[(&str, &str)]| -> std::collections::BTreeMap<String, String> {
            pairs
                .iter()
                .map(|(o, c)| (o.to_string(), c.to_string()))
                .collect()
        };
        // Without choices nothing is fixed: the launch runs as before.
        assert_eq!(
            catalogue.arguments("shell", Some("work"), &chosen(&[])),
            Ok(None)
        );
        // The variant's args, then the choices by option name, verbatim.
        let both = chosen(&[("mode", "fast"), ("config", "x")]);
        assert_eq!(
            catalogue
                .arguments("shell", Some("work"), &both)
                .unwrap()
                .unwrap(),
            ["--work", "-c", "x={a=1}", "--fast"]
        );
        assert_eq!(
            catalogue.arguments("shell", None, &both).unwrap().unwrap(),
            ["--base", "-c", "x={a=1}", "--fast"]
        );
        assert_eq!(
            catalogue.arguments("shell", None, &chosen(&[("mode", "slow")])),
            Err("option 'mode' has no choice 'slow'; choices: fast".into())
        );
        assert_eq!(
            catalogue.arguments("shell", None, &chosen(&[("speed", "fast")])),
            Err("unknown launch option 'speed'; options: config, mode".into())
        );
        assert_eq!(
            catalogue.arguments("absent", None, &chosen(&[("mode", "fast")])),
            Err("unknown goblin 'absent'".into())
        );
    }

    #[test]
    fn host_arguments_use_the_effective_scope_of_the_named_manifest() {
        let options = json!({"mode": {"choices": {"fast": {"args": ["--fast"]}}}});
        let value = manifest(json!({"shell": goblin(json!({
            "args": ["--base"], "launch_options": options,
            "scope": "work", "allowed_scopes": ["other"],
            "scopes": {
                "work": goblin(json!({"args": ["--work"]})),
                "other": goblin(json!({"args": ["--other"]})),
            },
        })), "plain": goblin(json!({"args": ["--plain"], "launch_options": options}))}));
        let manifest = validated(&value).unwrap();
        let fast = std::collections::BTreeMap::from([("mode".to_string(), "fast".to_string())]);
        let arguments = |name, scope| crate::config::host_arguments(&manifest, name, scope, &fast);
        // The configuration's default scope without one, else the requested.
        assert_eq!(
            arguments("shell", None).unwrap().unwrap(),
            ["--work", "--fast"]
        );
        assert_eq!(
            arguments("shell", Some("other")).unwrap().unwrap(),
            ["--other", "--fast"]
        );
        assert_eq!(
            arguments("plain", None).unwrap().unwrap(),
            ["--plain", "--fast"]
        );
        assert_eq!(
            arguments("shell", Some("elsewhere")),
            Err("scope 'elsewhere' is not allowed for 'shell'; allowed: work, other".into())
        );
        assert_eq!(
            arguments("plain", Some("work")),
            Err("scope 'work' is not allowed for 'plain'; allowed: none".into())
        );
        assert_eq!(
            crate::config::host_arguments(&manifest, "shell", Some("elsewhere"), &Default::default()),
            Ok(None)
        );
        // A permitted scope without its variant is refused, as its launch is,
        // rather than falling back to the top-level arguments.
        let mut missing = value.clone();
        missing["goblins"]["shell"]["scopes"]
            .as_object_mut()
            .unwrap()
            .remove("other");
        let missing: Manifest = serde_json::from_value(missing).unwrap();
        assert_eq!(
            crate::config::host_arguments(&missing, "shell", Some("other"), &fast),
            Err("configuration references an undeclared scope".into())
        );
    }
    #[test]
    fn a_manifest_is_read_only_with_the_digest_it_was_validated_with() {
        let directory = goblins_unix::temp_directory().unwrap();
        let path = directory.join("manifest.json");
        let first = manifest(json!({"shell": goblin(json!({"args": ["--one"]}))}));
        std::fs::write(&path, first.to_string()).unwrap();
        let (_, digest) = crate::config::validate_with_digest(&path).unwrap();
        assert_eq!(digest, crate::config::digest(first.to_string().as_bytes()));
        assert_eq!(digest.len(), 64);
        let read = crate::config::validate_matching(&path, &digest).unwrap();
        assert_eq!(read.goblins["shell"].args, ["--one"]);
        let second = manifest(json!({"shell": goblin(json!({"args": ["--two"]}))}));
        std::fs::write(&path, second.to_string()).unwrap();
        let error = crate::config::validate_matching(&path, &digest)
            .err()
            .unwrap()
            .to_string();
        assert!(error.contains("changed after the launch was accepted"), "{error}");
        std::fs::remove_dir_all(directory).unwrap();
    }

    #[test]
    fn validation_covers_versions_bounds_and_the_editor() {
        let good = manifest(json!({"shell": goblin(json!({}))}));
        assert!(validated(&good).is_ok());
        let mut old = good.clone();
        old["api"] = json!(1);
        assert!(
            validated(&old)
                .err()
                .unwrap()
                .to_string()
                .contains("incompatible")
        );
        let mut editor = good.clone();
        editor["editor"] = json!({"kind": "vim", "command": "vim"});
        assert!(
            validated(&editor)
                .err()
                .unwrap()
                .to_string()
                .contains("editor")
        );
        let many: Vec<_> = (0..65).map(|i| format!("g{i}")).collect();
        for targets in [json!(many), json!(["x".repeat(65)]), json!(["../bad"])] {
            let bad = manifest(json!({"shell": goblin(json!({"allowed_run_targets": targets}))}));
            let error = validated(&bad).err().unwrap().to_string();
            assert!(error.contains("invalid allowed_run_targets"), "{error}");
        }
        let fits = manifest(json!({"shell": goblin(json!({"allowed_run_targets": many[..64]}))}));
        assert!(validated(&fits).is_ok());
        assert!(crate::config::validate(Path::new("/nonexistent/manifest.json")).is_err());
    }
    #[test]
    fn resume_arguments_fill_placeholders_or_say_why_not() {
        let variables = BTreeMap::from([
            ("session_id".to_string(), "c8193c93".to_string()),
            ("session_name".to_string(), "Plan it; $(false)".to_string()),
            ("flag".to_string(), "--dangerous".to_string()),
        ]);
        let template = |parts: &[&str]| parts.iter().map(|p| p.to_string()).collect::<Vec<_>>();
        assert_eq!(
            resume_arguments(
                &template(&[
                    "-p",
                    "--resume",
                    "{session_id}",
                    "--name={session_name}",
                    "{{x}}",
                    // An argument the agent builders escaped, such as JSON.
                    r#"{{"mcpServers":{{}}}}"#
                ]),
                &variables
            ),
            Ok(template(&[
                "-p",
                "--resume",
                "c8193c93",
                "--name=Plan it; $(false)",
                "{x}",
                r#"{"mcpServers":{}}"#
            ]))
        );
        assert_eq!(
            resume_arguments(&template(&["{missing}"]), &variables),
            Err("variable 'missing' is not recorded".into())
        );
        assert_eq!(
            resume_arguments(&template(&["--resume={flag}"]), &variables),
            Err("variable 'flag' starts with '-'".into())
        );
        for bad in ["{session_id", "close}", "{Bad}", "{}", "{{a}"] {
            assert!(
                resume_arguments(&template(&[bad]), &variables).is_err(),
                "{bad}"
            );
        }
    }
    #[test]
    fn attach_handlers_fill_variables_and_the_client_pid() {
        let variables = BTreeMap::from([("session_id".to_string(), "c819".to_string())]);
        let template = |parts: &[&str]| parts.iter().map(|p| p.to_string()).collect::<Vec<_>>();
        let command = template(&["resume", "{session_id}", "--pid={attach.pid}", "{{x}}"]);
        assert_eq!(
            handler_arguments(&command, &variables, Some(42)),
            Ok(template(&["resume", "c819", "--pid=42", "{x}"]))
        );
        assert!(handler_arguments(&command, &variables, None).is_err());
        assert!(resume_arguments(&template(&["{attach.pid}"]), &variables).is_err());
        let on_attach = OnAttach {
            command: template(&["{session_id}", "{attach.pid}", "{session_id}"]),
            timeout: 30,
            wait_for: template(&["ready", "session_id"]),
        };
        assert_eq!(on_attach.needs(), ["ready", "session_id"]);
        assert!(Handlers::check(&on_attach, None).is_ok());
        for (command, timeout, wait_for) in [
            (template(&[]), 30, vec![]),
            (template(&["{attach.other}"]), 30, vec![]),
            (template(&["{Bad}"]), 30, vec![]),
            (template(&["x"]), 0, vec![]),
            (template(&["x"]), 30, template(&["attach.pid"])),
        ] {
            let on_attach = OnAttach {
                command,
                timeout,
                wait_for,
            };
            assert!(Handlers::check(&on_attach, None).is_err());
        }
        let on_attach = OnAttach {
            command: template(&["x"]),
            timeout: 30,
            wait_for: vec![],
        };
        assert!(Handlers::check(&on_attach, Some(&template(&["{attach.x}"]))).is_err());
    }
}
