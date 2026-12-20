//! Transfer authority through pins. Paths from a sandbox only select objects
//! beneath those pins, never host paths to open directly.
use super::*;
use PathGrantKind as Kind;
use goblins_runtime::{Fd, WorkingDirectory, binds::Delegation, history::Skipped};
use std::os::fd::OwnedFd;

impl Mount {
    fn authority(&self) -> bool {
        self.cwd
            || self.sources.iter().any(|s| {
                s.kind != Kind::Configuration && s.original_kind != Some(Kind::Configuration)
            })
    }

    fn inherited(&self, owner: &str) -> Vec<PathGrantSource> {
        self.sources
            .iter()
            .filter(|s| s.kind != Kind::Configuration || self.readonly)
            .map(|s| PathGrantSource {
                kind: Kind::Inherited,
                owner: Some(owner.into()),
                owner_path: Some(self.destination.clone()),
                owner_kind: Some(s.kind),
                original_kind: Some(s.original_kind.unwrap_or(s.kind)),
                extension: s.extension.clone(),
            })
            .collect()
    }
}
impl Plan {
    pub(crate) fn export_paths(&self) -> Result<(Delegation, Vec<Fd>)> {
        let grants = self.grants();
        let pins = grants
            .iter()
            .map(|g| {
                self.mounts[&g.path]
                    .source_fd
                    .try_clone()
                    .map(|f| OwnedFd::from(f).into())
            })
            .collect::<std::io::Result<_>>()?;
        Ok((
            Delegation {
                grants,
                cwd_readonly: self.mounts.values().any(|m| m.cwd && m.readonly),
                ..Default::default()
            },
            pins,
        ))
    }

    fn empty() -> Self {
        Self {
            mounts: BTreeMap::new(),
            home: PathBuf::new(),
            store_targets: BTreeMap::new(),
        }
    }

    // Configuration can constrain the closest transferable ancestor. A
    // configuration-only writable island cannot widen that ancestor.
    fn select(&self, path: &Path, owner: &str) -> Result<Mount> {
        goblins_runtime::path_mount::check(path)?;
        let mut covering = path.ancestors().filter_map(|p| self.mounts.get(p));
        let absent = || {
            format!(
                "{} is outside the owner's transferable paths",
                path.display()
            )
        };
        let nearest = covering.next().ok_or_else(absent)?;
        let mut readonly = nearest.readonly;
        let mut authority = nearest;
        while !authority.authority() {
            authority = covering.next().ok_or_else(absent)?;
            readonly |= authority.readonly;
        }
        let relative = path.strip_prefix(&nearest.destination)?;
        let (source_fd, source) = if relative.as_os_str().is_empty() {
            (nearest.source_fd.try_clone()?, nearest.source.clone())
        } else {
            let pin = open_at(nearest.source_fd.as_raw_fd(), relative, 0x08 | 0x04 | 0x01)
                .map_err(|e| format!("{} beneath pinned grant: {e}", path.display()))?;
            (pin, nearest.source.join(relative))
        };
        let meta = source_fd.metadata()?;
        if !meta.is_dir() && !meta.is_file() {
            return Err("invalid delegated file type".into());
        }
        let mut sources = authority.inherited(owner);
        sources.retain(|s| s.original_kind != Some(Kind::Configuration));
        if sources.is_empty() {
            // An explicitly selected slice of the working-directory pin.
            sources.push(PathGrantSource {
                kind: Kind::Inherited,
                owner: Some(owner.into()),
                owner_path: Some(authority.destination.clone()),
                owner_kind: Some(Kind::Launch),
                original_kind: Some(Kind::Launch),
                extension: None,
            });
        }
        Ok(Mount {
            source_fd,
            source,
            destination: path.into(),
            readonly,
            cwd: false,
            sources,
        })
    }

    pub(crate) fn delegate(
        d: Delegation,
        pins: Vec<Fd>,
        working: Option<WorkingDirectory>,
    ) -> Result<Self> {
        let mut view = Self::empty();
        if pins.len() != d.grants.len() {
            return Err("missing path pin".into());
        }
        for (g, fd) in d.grants.into_iter().zip(pins) {
            view.insert(Mount {
                source_fd: File::from(OwnedFd::from(fd)),
                source: g.source_path,
                destination: g.path,
                readonly: g.readonly,
                cwd: false,
                sources: g.sources,
            })?;
        }
        let mut cwd = d.cwd;
        if let Some(w) = working {
            cwd.get_or_insert(w.destination.clone());
            view.insert(Mount {
                source_fd: File::from(OwnedFd::from(w.fd)),
                source: w.source,
                destination: w.destination,
                readonly: d.cwd_readonly,
                cwd: true,
                sources: vec![],
            })?;
        }
        let mut selected = Self::empty();
        if d.subset.is_empty() {
            for m in view.mounts.values().filter(|m| {
                m.authority()
                    && ((m.cwd && cwd.as_ref() != Some(&m.destination))
                        || m.sources.iter().any(|s| {
                            s.kind != Kind::Configuration
                                && s.original_kind != Some(Kind::Configuration)
                        }))
            }) {
                selected.insert(view.select(&m.destination, &d.owner)?)?;
            }
        } else {
            for g in d.subset {
                let mut m = view.select(&g.path, &d.owner)?;
                if m.readonly && !g.readonly {
                    return Err(format!("{} is read-only", g.path.display()).into());
                }
                m.readonly = g.readonly;
                selected.insert(m)?;
            }
        }
        if let Some(path) = cwd {
            let mut m = view.select(&path, &d.owner)?;
            if !m.source_fd.metadata()?.is_dir() {
                return Err("working directory must be a directory".into());
            }
            m.readonly |= selected.covering(&path).is_some_and(|p| p.readonly);
            m.cwd = true;
            m.sources.clear();
            selected.insert(m)?;
        }
        // Include every restrictive overlay below a selected root, even
        // when that root is already read-only (an independent grant could
        // otherwise widen it on a later launch).
        for m in view.mounts.values().filter(|m| m.readonly) {
            if m.destination
                .parent()
                .and_then(|p| selected.covering(p))
                .is_some()
            {
                let mut restriction = view.select(&m.destination, &d.owner)?;
                restriction.sources = m.inherited(&d.owner);
                // A separately selected slice already has its own authority.
                // Keep any configuration overlay underneath that contribution.
                if selected.mounts.contains_key(&m.destination) {
                    restriction.sources.retain(configuration);
                }
                if !restriction.sources.is_empty() {
                    selected.insert(restriction)?;
                }
            }
        }
        Ok(selected)
    }
    pub(crate) fn inherited_view(&self) -> Result<Self> {
        let mut view = self.snapshot()?;
        view.mounts
            .retain(|_, m| m.cwd || m.sources.iter().any(|s| s.kind == Kind::Inherited));
        Ok(view)
    }
    fn covering(&self, path: &Path) -> Option<&Mount> {
        path.ancestors().find_map(|p| self.mounts.get(p))
    }
    pub(crate) fn cwd_readonly(&self) -> bool {
        self.mounts.values().any(|m| m.cwd && m.readonly)
    }
    pub(crate) fn merge_delegated(&mut self, view: Self, private: &[PathBuf]) -> Result<()> {
        for m in view.mounts.into_values() {
            validate(&m.destination, private)?;
            if !m.source.starts_with("/nix/store") {
                validate(&m.source, private)?;
            }
            let resolved = fs::read_link(format!("/proc/self/fd/{}", m.source_fd.as_raw_fd()))?;
            if !resolved.starts_with("/nix/store") {
                validate(&resolved, private)?;
            }
            self.insert(m)?;
        }
        Ok(())
    }
    pub(crate) fn extension_allowed(&self, path: &Path, pin: &File) -> Result<()> {
        let selected = self.select(path, "")?;
        if selected.readonly {
            return Err(format!("{} is read-only", path.display()).into());
        }
        if !same_object(&selected.source_fd, pin)? {
            return Err("worktree source changed".into());
        }
        Ok(())
    }

    pub(crate) fn restore(
        &mut self,
        recorded: &[PathGrant],
        private: &[PathBuf],
        skipped: &mut Vec<Skipped>,
    ) -> Result<()> {
        let inherited = |g: &&PathGrant| g.sources.iter().any(|s| s.kind == Kind::Inherited);
        let mut grants: Vec<_> = recorded.iter().filter(inherited).collect();
        grants.sort_by_key(|g| &g.path);
        let mut failed = BTreeSet::new();
        // Retry planning from the independent mounts when a child fails.
        // Each iteration removes at least one candidate, before any bind.
        loop {
            let mut plan = self.snapshot()?;
            let mut changed = false;
            for g in &grants {
                if failed.contains(&g.path) {
                    continue;
                }
                let restore = || -> Result<Mount> {
                    let sources: Vec<_> = g
                        .sources
                        .iter()
                        .filter(|s| s.kind == Kind::Inherited)
                        .cloned()
                        .collect();
                    if sources
                        .iter()
                        .all(|s| s.original_kind == Some(Kind::Configuration))
                        && (!g.readonly || plan.covering(&g.path).is_none())
                    {
                        return Err("configuration restriction has no covering grant".into());
                    }
                    let (source_fd, source) =
                        pin_grant(&g.path, g.readonly, private, Some(&g.source_path))?;
                    if sources.iter().any(runtime_source) {
                        goblins_runtime::path_mount::reject_submounts(
                            File::open("/proc/self/mountinfo")?,
                            &source,
                        )?;
                    }
                    Ok(Mount {
                        source_fd,
                        source,
                        destination: g.path.clone(),
                        readonly: g.readonly,
                        cwd: false,
                        sources,
                    })
                };
                if let Err(e) = restore().and_then(|m| plan.insert(m)) {
                    failed.insert(g.path.clone());
                    skipped.push(Skipped::new(&g.path.to_string_lossy(), &e.to_string()));
                    changed = true;
                }
            }
            for child in grants
                .iter()
                .filter(|g| g.readonly && failed.contains(&g.path))
                .copied()
                .collect::<Vec<_>>()
            {
                if self
                    .mounts
                    .values()
                    .any(|m| m.cwd && !m.readonly && child.path.starts_with(&m.destination))
                {
                    return Err(format!(
                        "working directory would bypass skipped restriction {}",
                        child.path.display()
                    )
                    .into());
                }
                for parent in grants
                    .iter()
                    .filter(|g| !g.readonly && child.path.starts_with(&g.path))
                {
                    if failed.insert(parent.path.clone()) {
                        changed = true;
                        skipped.push(Skipped::new(
                            &parent.path.to_string_lossy(),
                            "would bypass skipped inherited restriction",
                        ));
                    }
                }
                if !changed && self.covering(&child.path).is_some_and(|m| !m.readonly) {
                    skipped.push(Skipped::new(
                        &child.path.to_string_lossy(),
                        "independent grant still permits writes",
                    ));
                }
            }
            if !changed {
                *self = plan;
                return Ok(());
            }
        }
    }
    // Verification happens with the payload still blocked. Derive the exact
    // surviving snapshot and the cleanup order before changing the namespace.
    pub(crate) fn refused_runtime(
        &self,
        failed: &BTreeSet<PathBuf>,
        skipped: &mut Vec<Skipped>,
    ) -> Result<(Self, Vec<PathBuf>)> {
        let mut next = self.snapshot()?;
        let mut removed = BTreeSet::new();
        for path in failed {
            let mount = next.mounts.get_mut(path).ok_or("missing replay grant")?;
            mount.sources.retain(|s| !runtime_source(s));
            if mount.cwd || !mount.sources.is_empty() {
                continue;
            }
            removed.insert(path.clone());
            if mount.readonly {
                for parent in path.ancestors().skip(1) {
                    let Some(m) = next.mounts.get_mut(parent) else {
                        continue;
                    };
                    if m.readonly {
                        continue;
                    }
                    if m.cwd {
                        return Err(format!(
                            "working directory would bypass skipped restriction {}",
                            path.display()
                        )
                        .into());
                    }
                    let before = m.sources.len();
                    m.sources.retain(|s| s.kind != Kind::Inherited);
                    if m.sources.len() != before {
                        skipped.push(Skipped::new(
                            &parent.to_string_lossy(),
                            "would bypass skipped inherited restriction",
                        ));
                    }
                    if m.sources.is_empty() {
                        removed.insert(parent.to_owned());
                    } else {
                        skipped.push(Skipped::new(
                            &path.to_string_lossy(),
                            "independent grant still permits writes",
                        ));
                    }
                }
            }
        }
        let mut detach = vec![];
        for path in removed.into_iter().rev() {
            next.mounts.remove(&path).unwrap();
            if next.mounts.keys().any(|p| p.starts_with(&path)) {
                return Err(format!(
                    "cannot safely remove {} beneath retained nested mounts",
                    path.display()
                )
                .into());
            }
            // A refused Mount installed nothing. A refused Verify leaves
            // the launch bind in place until explicitly detached.
            if !self.stage_runtime(&self.mounts[&path]) {
                detach.push(path);
            }
        }
        Ok((next, detach))
    }

    // Let the helper create standalone runtime destinations so it holds the
    // placeholder pin for cleanup after detach. Launch parents and cwd pins
    // must already exist when the nested launch tree is assembled.
    pub(super) fn stage_runtime(&self, m: &Mount) -> bool {
        !m.cwd
            && !m.sources.is_empty()
            && m.sources.iter().all(runtime_source)
            && !self.nested(m)
            && (m.destination.starts_with(&self.home) || m.destination.starts_with("/tmp"))
            && !self
                .mounts
                .keys()
                .any(|p| p != &m.destination && p.starts_with(&m.destination))
    }

    pub(crate) fn inherited_runtime(&self) -> impl Iterator<Item = (&Path, &File, Option<bool>)> {
        self.mounts
            .values()
            .filter(|m| m.sources.iter().any(runtime_source))
            .map(|m| {
                (
                    m.destination.as_path(),
                    &m.source_fd,
                    self.stage_runtime(m).then_some(m.readonly),
                )
            })
    }
}
fn runtime_source(s: &PathGrantSource) -> bool {
    matches!(s.original_kind, Some(Kind::Approved | Kind::Policy))
}

#[cfg(test)]
mod tests {
    use super::*;
    use goblins_protocol::contract::LaunchGrant;
    #[test]
    fn standalone_inherited_approval_uses_helper_staging_until_needed_at_launch() {
        let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
        let checkout = root.join("checkout");
        fs::create_dir(&checkout).unwrap();
        let mut plan = Plan::empty();
        plan.home = root.clone();
        let change = goblins_runtime::binds::Change::Grant {
            path: checkout.clone(),
            readonly: false,
        };
        let (mut plan, _) = plan
            .changed(
                &change,
                &[],
                None,
                Some("alice"),
                Some(open_source(&checkout).unwrap()),
            )
            .unwrap();
        assert_eq!(plan.source_fds().count(), 0);
        assert_eq!(plan.launch_mounts().count(), 0);
        let mut args = vec![];
        plan.append_args(&mut args).unwrap();
        assert!(args.is_empty());
        assert_eq!(plan.inherited_runtime().next().unwrap().2, Some(false));
        plan.add_working_directory(&checkout, &[]).unwrap();
        assert_eq!(plan.source_fds().count(), 1);
        assert_eq!(plan.launch_mounts().count(), 1);
        assert_eq!(plan.inherited_runtime().next().unwrap().2, None);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn refused_runtime_restriction_unwinds_writable_parent_but_preserves_independent_sources() {
        let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
        let child = root.join("private");
        fs::create_dir(&child).unwrap();
        let mut owner = Plan::empty();
        owner.add_launch(&root, false, &[]).unwrap();
        let (owner, _) = owner
            .changed(
                &goblins_runtime::binds::Change::Grant {
                    path: child.clone(),
                    readonly: true,
                },
                &[],
                None,
                None,
                None,
            )
            .unwrap();
        let (mut d, pins) = owner.export_paths().unwrap();
        d.owner = "alice".into();
        let mut member = Plan::delegate(d, pins, None).unwrap();
        let failed = BTreeSet::from([child.clone()]);
        let (next, detach) = member.refused_runtime(&failed, &mut vec![]).unwrap();
        assert!(next.grants().is_empty());
        assert_eq!(detach, [child.clone(), root.clone()]);
        member.add_launch(&root, false, &[]).unwrap();
        let mut skipped = vec![];
        let (next, detach) = member.refused_runtime(&failed, &mut skipped).unwrap();
        assert_eq!(detach, [child.clone()]);
        assert_eq!(next.grants()[0].sources.len(), 1);
        assert!(skipped.iter().any(|s| s.reason.contains("independent")));
        member.add_working_directory(&root, &[]).unwrap();
        assert!(member.refused_runtime(&failed, &mut vec![]).is_err());
        member.add_launch(&child, true, &[]).unwrap();
        let (next, detach) = member.refused_runtime(&failed, &mut vec![]).unwrap();
        assert!(detach.is_empty());
        assert_eq!(next.mounts[&child].sources.len(), 1);
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn selectable_paths_require_authority_and_keep_the_original_pin() {
        let root = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
        let private = root.join(".codex");
        let project = root.join("project");
        let child = project.join("secrets");
        fs::create_dir(&private).unwrap();
        fs::create_dir_all(&child).unwrap();
        let mut owner = plan(
            &Declarations {
                rw: vec![private.display().to_string()],
                ro: vec![child.display().to_string()],
            },
            &[],
            &Cancellation::default(),
        )
        .unwrap();
        owner.add_launch(&project, false, &[]).unwrap();
        let select = |cwd, subset| {
            let (mut d, pins) = owner.export_paths().unwrap();
            d.owner = "alice".into();
            d.cwd = cwd;
            d.subset = subset;
            Plan::delegate(d, pins, None)
        };
        assert!(select(Some(private.clone()), vec![]).is_err());
        for readonly in [true, false] {
            assert!(
                select(
                    None,
                    vec![LaunchGrant {
                        path: private.clone(),
                        readonly
                    }]
                )
                .is_err()
            );
        }
        assert!(
            select(
                None,
                vec![LaunchGrant {
                    path: child.clone(),
                    readonly: false
                }]
            )
            .is_err()
        );
        let explicit = select(
            None,
            vec![
                LaunchGrant {
                    path: project.clone(),
                    readonly: false,
                },
                LaunchGrant {
                    path: child.clone(),
                    readonly: true,
                },
            ],
        )
        .unwrap();
        let (restricted, action) = explicit
            .changed(
                &goblins_runtime::binds::Change::Revoke {
                    path: child.clone(),
                    source: None,
                },
                &[],
                None,
                None,
                None,
            )
            .unwrap();
        assert!(matches!(action, Action::Keep));
        assert!(restricted.mounts[&child].sources.iter().all(configuration));
        assert_eq!(restricted.mounts[&child].sources.len(), 1);
        let moved = root.join("moved");
        fs::rename(&project, &moved).unwrap();
        fs::create_dir(&project).unwrap();
        let member = select(Some(child.clone()), vec![]).unwrap();
        assert!(member.cwd_readonly());
        assert!(!member.mounts.contains_key(&private));
        assert!(
            same_object(
                &member.mounts[&project].source_fd,
                &File::open(&moved).unwrap()
            )
            .unwrap()
        );
        assert!(
            member
                .extension_allowed(&private, &File::open(&private).unwrap())
                .is_err()
        );
        fs::remove_dir_all(root).unwrap();
    }

    #[test]
    fn replay_drops_orphan_restrictions_and_unsafe_parents() {
        let project = fs::canonicalize(unix::temp_directory().unwrap()).unwrap();
        let child = project.join("secrets");
        fs::create_dir(&child).unwrap();
        let mut owner = plan(
            &Declarations {
                ro: vec![child.display().to_string()],
                ..Default::default()
            },
            &[],
            &Cancellation::default(),
        )
        .unwrap();
        owner.add_launch(&project, false, &[]).unwrap();
        let (mut d, pins) = owner.export_paths().unwrap();
        d.owner = "alice".into();
        let member = Plan::delegate(d, pins, None).unwrap();
        let check = |plan: &Plan| {
            for source in [None, Some(Kind::Inherited), Some(Kind::Configuration)] {
                let change = goblins_runtime::binds::Change::Revoke {
                    path: child.clone(),
                    source,
                };
                assert!(plan.changed(&change, &[], None, None, None).is_err());
            }
            assert!(
                plan.launch_mounts()
                    .any(|(p, _, ro, revocable)| p == child && ro && !revocable)
            );
        };
        check(&member);
        assert_eq!(member.directories().unwrap(), [project.as_path()]);
        let recorded = member.grants();
        assert_eq!(
            recorded[1].sources[0].original_kind,
            Some(Kind::Configuration)
        );
        let mut plan = Plan::empty();
        let mut skipped = vec![];
        plan.restore(&recorded, &[project.join("state")], &mut skipped)
            .unwrap();
        assert_eq!(skipped.len(), 2);
        assert!(plan.mounts.is_empty());
        plan.add_launch(&project, false, &[]).unwrap();
        plan.restore(&recorded, &[], &mut vec![]).unwrap();
        assert!(plan.mounts[&child].readonly);
        check(&plan);
        fs::remove_dir(&child).unwrap();
        let mut resumed = Plan::empty();
        resumed.restore(&recorded, &[], &mut vec![]).unwrap();
        assert!(resumed.mounts.is_empty());
        resumed.add_launch(&project, false, &[]).unwrap();
        resumed.restore(&recorded, &[], &mut vec![]).unwrap();
        assert_eq!(resumed.grants()[0].sources.len(), 1);
        resumed.add_working_directory(&project, &[]).unwrap();
        assert!(resumed.restore(&recorded, &[], &mut vec![]).is_err());
        fs::remove_dir_all(project).unwrap();
    }
}
