use super::*;
use std::os::unix::fs::symlink;

struct Scratch(PathBuf);
impl Scratch {
    fn new() -> Self {
        Self(fs::canonicalize(goblins_unix::temp_directory().unwrap()).unwrap())
    }
    fn directory(&self, name: &str) -> PathBuf {
        let path = self.0.join(name);
        fs::create_dir_all(&path).unwrap();
        path
    }
    fn decisions(&self) -> Decisions {
        let decisions = Decisions {
            directory: self.0.join("state"),
        };
        decisions.lock().unwrap();
        decisions
    }
}
impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

fn mapping(pairs: &[(&str, &str)]) -> Mapping {
    pairs
        .iter()
        .map(|(a, b)| (a.to_string(), b.to_string()))
        .collect()
}

#[test]
fn the_project_file_maps_variables_and_ignores_other_tables() {
    let scratch = Scratch::new();
    let project = Project::at(&scratch.0).unwrap();
    assert_eq!(project.secrets().unwrap(), Mapping::new());
    let write = |text: &str| fs::write(project.file(), text).unwrap();
    write("version = 1\nother = 2\n[later]\nx = 1\n[secrets]\nGH_TOKEN = \"gh\"\n");
    assert_eq!(project.secrets().unwrap(), mapping(&[("GH_TOKEN", "gh")]));
    write("version = 1\n");
    assert_eq!(project.secrets().unwrap(), Mapping::new());
    for (text, reason) in [
        ("[secrets]\n", "version = 1"),
        ("version = 2\n", "version = 1"),
        ("version = \n", "TOML parse error"),
        ("version = 1\nsecrets = 3\n", "must map variables"),
        ("version = 1\n[secrets]\nA = 3\n", "must map variables"),
        (
            "version = 1\n[secrets]\nA-B = \"x\"\n",
            "environment variable",
        ),
        ("version = 1\n[secrets]\nA = \"x y\"\n", "secret name"),
    ] {
        write(text);
        let error = project.secrets().unwrap_err();
        assert!(error.contains(reason), "{text}: {error}");
    }
    fs::remove_file(project.file()).unwrap();
    symlink(scratch.0.join("elsewhere"), project.file()).unwrap();
    assert!(project.secrets().is_err());
}

#[test]
fn adding_to_the_project_file_keeps_its_comments() {
    let scratch = Scratch::new();
    let project = Project::at(&scratch.0).unwrap();
    project.set("GH_TOKEN", "gh").unwrap();
    assert_eq!(
        fs::read_to_string(project.file()).unwrap(),
        "version = 1\n\n[secrets]\nGH_TOKEN = \"gh\"\n"
    );
    fs::write(
        project.file(),
        "# mine\nversion = 1\n\n[secrets]\n# pushes\nGH_TOKEN = \"gh\" # one repo\n\n[later]\nx = 1\n",
    )
    .unwrap();
    project.set("GH_TOKEN", "other").unwrap();
    project.set("NPM_TOKEN", "npm").unwrap();
    assert_eq!(
        fs::read_to_string(project.file()).unwrap(),
        "# mine\nversion = 1\n\n[secrets]\n# pushes\nGH_TOKEN = \"other\" # one repo\nNPM_TOKEN = \"npm\"\n\n[later]\nx = 1\n"
    );
}

#[test]
fn a_worktree_uses_its_main_checkout_only_when_both_point_at_each_other() {
    let scratch = Scratch::new();
    let checkout = scratch.directory("code/api");
    let worktree = scratch.directory("trees/api/fix");
    let below = scratch.directory("trees/api/fix/src");
    let admin = scratch.directory("code/api/.git/worktrees/fix");
    let of = |path: &Path| Project::at(path).unwrap().path;
    fs::write(
        worktree.join(".git"),
        format!("gitdir: {}\n", admin.display()),
    )
    .unwrap();
    // The checkout does not know this worktree, so it stands on its own.
    assert_eq!(of(&worktree), worktree);
    fs::write(
        admin.join("gitdir"),
        format!("{}\n", worktree.join(".git").display()),
    )
    .unwrap();
    assert_eq!(of(&worktree), checkout);
    assert_eq!(of(&below), checkout);
    assert_eq!(of(&checkout), checkout);
    let inside = scratch.directory("code/api/src");
    assert_eq!(of(&inside), inside);
    // Another directory cannot borrow the worktree's record.
    let thief = scratch.directory("trees/api/thief");
    fs::copy(worktree.join(".git"), thief.join(".git")).unwrap();
    assert_eq!(of(&thief), thief);
}

#[test]
fn grants_win_over_the_project_which_wins_over_the_configuration() {
    let scratch = Scratch::new();
    let decisions = scratch.decisions();
    let project = Project::at(&scratch.directory("api")).unwrap();
    let options = json!({ "A": "configured", "B": "configured", "C": "configured" });
    project.set("A", "project").unwrap();
    project.set("B", "project").unwrap();
    decisions
        .set_grants("s1", &mapping(&[("A", "granted")]))
        .unwrap();
    let show = |session: &str| {
        available(&decisions, session, Some(&project), &options)
            .unwrap()
            .into_iter()
            .map(|(variable, a)| format!("{variable} {} {} {}", a.secret, a.source, a.approved))
            .collect::<Vec<_>>()
    };
    assert_eq!(
        show("s1"),
        [
            "A granted grant true",
            "B project project false",
            "C configured configuration true"
        ]
    );
    // Another goblin has none of the grants, and an approval covers the project.
    decisions.approve(&project.path, "project").unwrap();
    assert_eq!(
        show("s2"),
        [
            "A project project true",
            "B project project true",
            "C configured configuration true"
        ]
    );
    decisions.set_grants("s1", &Mapping::new()).unwrap();
    assert_eq!(show("s1"), show("s2"));
    let error = available(&decisions, "s1", None, &json!({ "A": 1 }))
        .err()
        .unwrap();
    assert!(error.starts_with("the configuration's secrets"), "{error}");
}

#[test]
fn approvals_are_for_one_directory_and_one_secret() {
    let scratch = Scratch::new();
    let decisions = scratch.decisions();
    let api = scratch.directory("api");
    decisions.approve(&api, "gh").unwrap();
    decisions.approve(&api, "gh").unwrap();
    assert_eq!(
        fs::read_to_string(scratch.0.join("state/approvals")).unwrap(),
        format!("gh {}\n", api.display())
    );
    assert!(decisions.approved(&api, "gh").unwrap());
    assert!(!decisions.approved(&api, "npm").unwrap());
    assert!(!decisions.approved(&api.join("sub"), "gh").unwrap());
    assert!(!decisions.approved(&scratch.0, "gh").unwrap());
}

#[test]
fn a_fetch_that_cannot_give_every_value_never_decrypts() {
    let entry = |approved| Available {
        secret: "gh".into(),
        source: "project",
        approved,
    };
    let available = BTreeMap::from([("A".to_string(), entry(true)), ("B".into(), entry(false))]);
    let refuse = |variables: Option<&[&str]>| {
        fetch(
            &available,
            variables.map(|v| v.iter().map(|s| s.to_string()).collect()),
            None,
            || panic!("decrypted"),
        )
        .unwrap_err()
    };
    assert!(refuse(Some(&["A", "B"])).contains("not approved gh"));
    assert!(refuse(None).contains("not approved gh"));
    assert!(refuse(Some(&["A", "X"])).ends_with("no secret for X; available: A, B"));
    let missing = fetch(&available, Some(vec!["A".into()]), None, || {
        Ok(store::Store::default())
    });
    assert_eq!(missing.unwrap_err(), "A: no secret named gh is stored");
}
