//! Raid membership rules. Pure state: the controller resolves targets,
//! enforces who may act and forwards the returned events.
//!
//! A raid only helps members find and message each other. It grants no
//! files or terminals, and dissolving one stops nobody. An owner leaving
//! pauses the raid until the host selects a new owner or dissolves it.
use goblins_protocol::contract::{self, CommunicationKind, CommunicationPayload};
use serde_json::Value;
use std::collections::BTreeMap;

/// Invite lists are bounded like live sessions; a session joins one raid.
pub const INVITE_LIMIT: usize = 16;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Raid {
    /// "{instance}-raid{n}"; a reused name gets a new ID.
    pub id: String,
    pub name: String,
    /// Session ID. The first joiner owns the raid; roles never move it, only
    /// the host does. None while paused.
    pub owner: Option<String>,
    pub members: BTreeMap<String, Member>,
    /// Set when the owner left while members remained.
    pub paused: Option<Paused>,
    /// Bumped on every pause and owner change, so a host decision made for
    /// one pause cannot apply to a later one.
    pub generation: u64,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Paused {
    pub former_owner: String,
    pub reason: Reason,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Member {
    /// None only until a role is first set; a role is never cleared.
    pub role: Option<String>,
    /// Join order, for listings.
    pub joined: u64,
    /// The owner that ran this member with `goblin run`. Any owner of the
    /// raid may stop it, and it cannot leave on its own.
    pub created_by: Option<String>,
}
#[derive(Clone, Debug, Default)]
pub struct Raids {
    raids: BTreeMap<String, Raid>,
    member_of: BTreeMap<String, String>,
    joined: u64,
}

/// Why a member left, as recorded in `raid.left`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Reason {
    Left,
    Stopped,
    LaunchFailed,
    /// Removed by the host, with `raids.kick`.
    Kicked,
}
impl Reason {
    fn as_str(self) -> &'static str {
        match self {
            Self::Left => "left",
            Self::Stopped => "stopped",
            Self::LaunchFailed => "launch-failed",
            Self::Kicked => "kicked",
        }
    }
    /// Completes "the owner ...".
    pub fn description(self) -> &'static str {
        match self {
            Self::Left => "left the raid",
            Self::Stopped => "stopped",
            Self::LaunchFailed => "failed to start",
            Self::Kicked => "was removed by the host",
        }
    }
}

/// Why a raid was dissolved, as recorded in `raid.dissolved`.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Dissolution {
    /// By the host.
    Destroyed,
    /// Its last member left.
    Empty,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Change {
    Created {
        raid: String,
        name: String,
        owner: String,
    },
    Joined {
        raid: String,
        session: String,
        role: Option<String>,
        created_by: Option<String>,
    },
    Role {
        raid: String,
        session: String,
        role: String,
    },
    Left {
        raid: String,
        session: String,
        reason: Reason,
    },
    /// The owner left while members remained.
    Paused {
        raid: String,
        former_owner: String,
        reason: Reason,
        members: Vec<String>,
    },
    /// The host selected an owner, resuming a paused raid.
    Owner {
        raid: String,
        owner: String,
        previous: Option<String>,
        members: Vec<String>,
    },
    Dissolved {
        raid: String,
        /// Everyone who was a member, a last leaver included.
        members: Vec<String>,
        reason: Dissolution,
    },
}
/// One membership change, attributed to the session (or `host`) that caused it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Event {
    pub actor: String,
    pub change: Change,
}
impl Event {
    pub fn kind(&self) -> &'static str {
        match self.change {
            Change::Created { .. } => contract::communication_events::RaidCreated::KIND,
            Change::Joined { .. } => contract::communication_events::RaidJoined::KIND,
            Change::Role { .. } => contract::communication_events::RaidRole::KIND,
            Change::Left { .. } => contract::communication_events::RaidLeft::KIND,
            Change::Paused { .. } => contract::communication_events::RaidPaused::KIND,
            Change::Owner { .. } => contract::communication_events::RaidOwner::KIND,
            Change::Dissolved { .. } => contract::communication_events::RaidDissolved::KIND,
        }
    }
    /// Additions can authorize messages; removals only take access away.
    pub fn addition(&self) -> bool {
        !matches!(
            self.change,
            Change::Left { .. } | Change::Paused { .. } | Change::Dissolved { .. }
        )
    }
    /// The sessions a filtered communications log should show this event to.
    pub fn sessions(&self) -> Vec<String> {
        match &self.change {
            Change::Created { owner, .. } => vec![owner.clone()],
            Change::Joined { session, .. }
            | Change::Role { session, .. }
            | Change::Left { session, .. } => vec![session.clone()],
            Change::Paused {
                former_owner,
                members,
                ..
            } => std::iter::once(former_owner)
                .chain(members)
                .cloned()
                .collect(),
            Change::Owner { members, .. } | Change::Dissolved { members, .. } => members.clone(),
        }
    }
    pub fn payload(&self) -> CommunicationPayload {
        use contract::communication_events as kinds;
        match &self.change {
            Change::Created { raid, name, owner } => {
                CommunicationPayload::new::<kinds::RaidCreated>(contract::CommRaidCreatedData {
                    raid: raid.clone(),
                    name: name.clone(),
                    owner: owner.clone(),
                })
            }
            Change::Joined {
                raid,
                session,
                role,
                created_by,
            } => CommunicationPayload::new::<kinds::RaidJoined>(contract::CommRaidJoinedData {
                raid: raid.clone(),
                session: session.clone(),
                role: role.clone(),
                created_by: created_by.clone(),
            }),
            Change::Role {
                raid,
                session,
                role,
            } => CommunicationPayload::new::<kinds::RaidRole>(contract::CommRaidRoleData {
                raid: raid.clone(),
                session: session.clone(),
                role: role.clone(),
            }),
            Change::Left {
                raid,
                session,
                reason,
            } => CommunicationPayload::new::<kinds::RaidLeft>(contract::CommRaidLeftData {
                raid: raid.clone(),
                session: session.clone(),
                reason: reason.as_str().into(),
            }),
            Change::Paused {
                raid,
                former_owner,
                reason,
                ..
            } => CommunicationPayload::new::<kinds::RaidPaused>(contract::CommRaidPausedData {
                raid: raid.clone(),
                former_owner: former_owner.clone(),
                reason: reason.as_str().into(),
            }),
            Change::Owner {
                raid,
                owner,
                previous,
                ..
            } => CommunicationPayload::new::<kinds::RaidOwner>(contract::CommRaidOwnerData {
                raid: raid.clone(),
                owner: owner.clone(),
                previous: previous.clone(),
            }),
            Change::Dissolved { raid, reason, .. } => {
                CommunicationPayload::new::<kinds::RaidDissolved>(contract::CommRaidDissolvedData {
                    raid: raid.clone(),
                    reason: match reason {
                        Dissolution::Destroyed => "destroyed",
                        Dissolution::Empty => "empty",
                    }
                    .into(),
                })
            }
        }
    }
    pub fn data(&self) -> Value {
        self.payload().into_data()
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Error {
    InvalidName,
    InvalidRole,
    InvalidList,
    /// The raid name is taken.
    Exists(String),
    /// No raid has this name.
    Absent(String),
    /// The session is in the named raid, and cannot create or join another.
    Member {
        session: String,
        raid: String,
    },
    /// The session is in no raid, or not in the one named.
    NotMember(String),
    /// The session does not own its raid.
    NotOwner(String),
}
pub type Result<T> = std::result::Result<T, Error>;

/// Raid names and roles use the agent-name grammar.
pub fn valid_name(name: &str) -> bool {
    crate::controller::valid_agent_name(name)
}

impl Raids {
    pub fn get(&self, name: &str) -> Option<&Raid> {
        self.raids.get(name)
    }
    pub fn of(&self, session: &str) -> Option<&Raid> {
        self.member_of
            .get(session)
            .and_then(|name| self.raids.get(name))
    }
    pub fn iter(&self) -> impl Iterator<Item = &Raid> {
        self.raids.values()
    }
    pub fn members(&self) -> impl Iterator<Item = &String> {
        self.member_of.keys()
    }

    pub fn create(
        &mut self,
        id: String,
        name: &str,
        owner: &str,
        actor: &str,
    ) -> Result<Vec<Event>> {
        if !valid_name(name) {
            return Err(Error::InvalidName);
        }
        if self.raids.contains_key(name) {
            return Err(Error::Exists(name.into()));
        }
        if let Some(raid) = self.member_of.get(owner) {
            return Err(Error::Member {
                session: owner.into(),
                raid: raid.clone(),
            });
        }
        self.joined += 1;
        self.raids.insert(
            name.into(),
            Raid {
                id: id.clone(),
                name: name.into(),
                owner: Some(owner.into()),
                paused: None,
                generation: 0,
                members: BTreeMap::from([(
                    owner.into(),
                    Member {
                        role: None,
                        joined: self.joined,
                        created_by: None,
                    },
                )]),
            },
        );
        self.member_of.insert(owner.into(), name.into());
        Ok(vec![Event {
            actor: actor.into(),
            change: Change::Created {
                raid: id,
                name: name.into(),
                owner: owner.into(),
            },
        }])
    }

    /// Validates every target before changing anything, so a failed invite
    /// creates no raid and picks no owner. Current members are a no-op; a
    /// member of another raid fails rather than moving. An absent raid is
    /// created with the first target as owner; an existing owner is kept.
    pub fn invite(
        &mut self,
        id: String,
        name: &str,
        sessions: &[String],
        actor: &str,
    ) -> Result<Vec<Event>> {
        if !valid_name(name) {
            return Err(Error::InvalidName);
        }
        if sessions.is_empty() || sessions.len() > INVITE_LIMIT {
            return Err(Error::InvalidList);
        }
        for session in sessions {
            if let Some(raid) = self.member_of.get(session).filter(|r| *r != name) {
                return Err(Error::Member {
                    session: session.clone(),
                    raid: raid.clone(),
                });
            }
        }
        let mut events = vec![];
        if !self.raids.contains_key(name) {
            events = self.create(id, name, &sessions[0], actor)?;
        }
        for session in sessions {
            if self.member_of.contains_key(session) {
                continue;
            }
            self.joined += 1;
            let raid = self.raids.get_mut(name).expect("raid exists");
            raid.members.insert(
                session.clone(),
                Member {
                    role: None,
                    joined: self.joined,
                    created_by: None,
                },
            );
            self.member_of.insert(session.clone(), name.into());
            events.push(Event {
                actor: actor.into(),
                change: Change::Joined {
                    raid: raid.id.clone(),
                    session: session.clone(),
                    role: None,
                    created_by: None,
                },
            });
        }
        Ok(events)
    }

    /// A host launch join, creating the raid if absent.
    pub fn join(
        &mut self,
        id: String,
        name: &str,
        session: &str,
        actor: &str,
    ) -> Result<Vec<Event>> {
        self.invite(id, name, &[session.into()], actor)
    }

    /// A member the owner ran with `goblin run`, joining the raid it owns.
    pub fn run(&mut self, owner: &str, session: &str) -> Result<Vec<Event>> {
        let name = self
            .member_of
            .get(owner)
            .cloned()
            .ok_or_else(|| Error::NotMember(owner.into()))?;
        if let Some(raid) = self.member_of.get(session) {
            return Err(Error::Member {
                session: session.into(),
                raid: raid.clone(),
            });
        }
        let raid = self.raids.get_mut(&name).expect("member of a live raid");
        if raid.owner.as_deref() != Some(owner) {
            return Err(Error::NotOwner(owner.into()));
        }
        self.joined += 1;
        raid.members.insert(
            session.into(),
            Member {
                role: None,
                joined: self.joined,
                created_by: Some(owner.into()),
            },
        );
        self.member_of.insert(session.into(), name);
        Ok(vec![Event {
            actor: owner.into(),
            change: Change::Joined {
                raid: raid.id.clone(),
                session: session.into(),
                role: None,
                created_by: Some(owner.into()),
            },
        }])
    }

    /// Leave, exit, stop or failed launch. Removing the owner pauses the
    /// raid while members remain; the last member leaving dissolves it. It
    /// never stops anyone.
    pub fn remove(&mut self, session: &str, reason: Reason) -> Vec<Event> {
        self.leave(session, session, reason)
    }

    /// The host removes a member. Kicking the owner pauses the raid.
    pub fn kick(&mut self, session: &str, actor: &str) -> Result<Vec<Event>> {
        if !self.member_of.contains_key(session) {
            return Err(Error::NotMember(session.into()));
        }
        Ok(self.leave(session, actor, Reason::Kicked))
    }

    fn leave(&mut self, session: &str, actor: &str, reason: Reason) -> Vec<Event> {
        let Some(name) = self.member_of.remove(session) else {
            return vec![];
        };
        let raid = self.raids.get_mut(&name).expect("member of a live raid");
        raid.members.remove(session);
        let mut events = vec![Event {
            actor: actor.into(),
            change: Change::Left {
                raid: raid.id.clone(),
                session: session.into(),
                reason,
            },
        }];
        if raid.members.is_empty() {
            events.extend(self.dissolve(&name, actor, Dissolution::Empty, Some(session)));
        } else if raid.owner.as_deref() == Some(session) {
            raid.owner = None;
            raid.paused = Some(Paused {
                former_owner: session.into(),
                reason,
            });
            raid.generation += 1;
            events.push(Event {
                actor: actor.into(),
                change: Change::Paused {
                    raid: raid.id.clone(),
                    former_owner: session.into(),
                    reason,
                    members: raid.members.keys().cloned().collect(),
                },
            });
        }
        events
    }

    /// The host selects a live member as owner, resuming a paused raid or
    /// moving ownership of an active one. The current owner is a no-op.
    pub fn set_owner(&mut self, name: &str, session: &str, actor: &str) -> Result<Vec<Event>> {
        let raid = self
            .raids
            .get_mut(name)
            .ok_or_else(|| Error::Absent(name.into()))?;
        if !raid.members.contains_key(session) {
            return Err(Error::NotMember(session.into()));
        }
        if raid.owner.as_deref() == Some(session) {
            return Ok(vec![]);
        }
        let previous = raid
            .owner
            .take()
            .or_else(|| raid.paused.take().map(|p| p.former_owner));
        raid.owner = Some(session.into());
        raid.paused = None;
        raid.generation += 1;
        Ok(vec![Event {
            actor: actor.into(),
            change: Change::Owner {
                raid: raid.id.clone(),
                owner: session.into(),
                previous,
                members: raid.members.keys().cloned().collect(),
            },
        }])
    }

    pub fn destroy(&mut self, name: &str, actor: &str) -> Result<Vec<Event>> {
        if !self.raids.contains_key(name) {
            return Err(Error::Absent(name.into()));
        }
        Ok(self.dissolve(name, actor, Dissolution::Destroyed, None))
    }

    /// `leaver` already left, and is listed first so its filtered log shows
    /// the dissolution.
    fn dissolve(
        &mut self,
        name: &str,
        actor: &str,
        reason: Dissolution,
        leaver: Option<&str>,
    ) -> Vec<Event> {
        let raid = self.raids.remove(name).expect("raid exists");
        let mut members: Vec<_> = leaver.map(String::from).into_iter().collect();
        for member in raid.members.keys() {
            self.member_of.remove(member);
            members.push(member.clone());
        }
        vec![Event {
            actor: actor.into(),
            change: Change::Dissolved {
                raid: raid.id,
                members,
                reason,
            },
        }]
    }

    /// Roles describe work only. Setting the current role again is a no-op.
    pub fn set_role(&mut self, session: &str, role: &str, actor: &str) -> Result<Vec<Event>> {
        if !valid_name(role) {
            return Err(Error::InvalidRole);
        }
        let name = self
            .member_of
            .get(session)
            .ok_or_else(|| Error::NotMember(session.into()))?;
        let raid = self.raids.get_mut(name).expect("member of a live raid");
        let member = raid.members.get_mut(session).expect("listed member");
        if member.role.as_deref() == Some(role) {
            return Ok(vec![]);
        }
        member.role = Some(role.into());
        Ok(vec![Event {
            actor: actor.into(),
            change: Change::Role {
                raid: raid.id.clone(),
                session: session.into(),
                role: role.into(),
            },
        }])
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn generated_raid_payloads_match_original_pairs_and_exact_json() {
        let mut cases = vec![
            (
                "raid.created",
                Change::Created {
                    raid: "r".into(),
                    name: "crew".into(),
                    owner: "a".into(),
                },
            ),
            (
                "raid.role",
                Change::Role {
                    raid: "r".into(),
                    session: "a".into(),
                    role: "reviewer".into(),
                },
            ),
        ];
        for value in [None, Some("a".to_owned())] {
            cases.push((
                "raid.joined",
                Change::Joined {
                    raid: "r".into(),
                    session: "a".into(),
                    role: value.clone(),
                    created_by: value.clone(),
                },
            ));
            cases.push((
                "raid.owner",
                Change::Owner {
                    raid: "r".into(),
                    owner: "a".into(),
                    previous: value,
                    members: vec!["private-member".into()],
                },
            ));
        }
        for reason in [
            Reason::Left,
            Reason::Stopped,
            Reason::LaunchFailed,
            Reason::Kicked,
        ] {
            cases.push((
                "raid.left",
                Change::Left {
                    raid: "r".into(),
                    session: "a".into(),
                    reason,
                },
            ));
            cases.push((
                "raid.paused",
                Change::Paused {
                    raid: "r".into(),
                    former_owner: "a".into(),
                    reason,
                    members: vec!["private-member".into()],
                },
            ));
        }
        for reason in [Dissolution::Destroyed, Dissolution::Empty] {
            cases.push((
                "raid.dissolved",
                Change::Dissolved {
                    raid: "r".into(),
                    members: vec!["private-member".into()],
                    reason,
                },
            ));
        }
        for (kind, change) in cases {
            let event = Event {
                actor: "host".into(),
                change,
            };
            let mut old = original_data(&event);
            // The legacy json! macro emitted lexicographically sorted keys.
            old.sort_all_objects();
            let (actual, data) = event.payload().into_parts();
            assert_eq!(actual, kind);
            assert_eq!(event.kind(), kind);
            assert_eq!(old, data);
            assert_eq!(
                serde_json::to_string(&old).unwrap(),
                serde_json::to_string(&data).unwrap()
            );
            assert!(!data.to_string().contains("private-member"));
        }
    }

    use serde_json::json;
    fn original_data(event: &Event) -> Value {
        match &event.change {
            Change::Created { raid, name, owner } => {
                json!({"raid":raid,"name":name,"owner":owner})
            }
            Change::Joined {
                raid,
                session,
                role,
                created_by,
            } => json!({"raid":raid,"session":session,"role":role,"created_by":created_by}),
            Change::Role {
                raid,
                session,
                role,
            } => json!({"raid":raid,"session":session,"role":role}),
            Change::Left {
                raid,
                session,
                reason,
            } => json!({"raid":raid,"session":session,"reason":reason.as_str()}),
            Change::Paused {
                raid,
                former_owner,
                reason,
                ..
            } => json!({"raid":raid,"former_owner":former_owner,"reason":reason.as_str()}),
            Change::Owner {
                raid,
                owner,
                previous,
                ..
            } => json!({"raid":raid,"owner":owner,"previous":previous}),
            Change::Dissolved { raid, reason, .. } => json!({"raid":raid,"reason":match reason {
                Dissolution::Destroyed => "destroyed",
                Dissolution::Empty => "empty",
            }}),
        }
    }

    use super::*;
    fn ids(values: &[&str]) -> Vec<String> {
        values.iter().map(|v| v.to_string()).collect()
    }
    fn kinds(events: &[Event]) -> Vec<&'static str> {
        events.iter().map(Event::kind).collect()
    }

    #[test]
    fn the_host_kicks_members_and_pauses_on_the_owner() {
        let mut r = Raids::default();
        r.create("r1".into(), "review", "a", "a").unwrap();
        r.join("r2".into(), "review", "b", "a").unwrap();
        assert_eq!(
            r.kick("z", "host").unwrap_err(),
            Error::NotMember("z".into())
        );
        let events = r.kick("b", "host").unwrap();
        assert_eq!(kinds(&events), ["raid.left"]);
        assert_eq!(events[0].actor, "host");
        assert_eq!(events[0].data()["reason"], "kicked");
        assert!(r.of("b").is_none() && r.of("a").is_some());
        r.join("r3".into(), "review", "c", "a").unwrap();
        let events = r.kick("a", "host").unwrap();
        assert_eq!(kinds(&events), ["raid.left", "raid.paused"]);
        assert_eq!(events[1].data()["reason"], "kicked");
        assert!(r.of("a").is_none());
        assert_eq!(r.of("c").unwrap().owner, None);
    }

    #[test]
    fn create_join_and_leave() {
        let mut r = Raids::default();
        let events = r.create("r1".into(), "review", "a", "a").unwrap();
        assert_eq!(kinds(&events), ["raid.created"]);
        assert_eq!(events[0].sessions(), ["a"]);
        assert_eq!(
            events[0].data(),
            json!({"raid":"r1","name":"review","owner":"a"})
        );
        let events = r.join("r2".into(), "review", "b", "a").unwrap();
        assert_eq!(kinds(&events), ["raid.joined"]);
        assert_eq!(
            (events[0].actor.as_str(), events[0].sessions()),
            ("a", ids(&["b"]))
        );
        assert_eq!(r.of("b").unwrap().id, "r1");
        assert_eq!(r.of("b").unwrap().owner.as_deref(), Some("a"));
        let events = r.remove("b", Reason::Left);
        assert_eq!(kinds(&events), ["raid.left"]);
        assert_eq!(events[0].data()["reason"], "left");
        assert!(r.of("b").is_none());
        assert_eq!(r.get("review").unwrap().members.len(), 1);
        assert!(r.remove("b", Reason::Left).is_empty());
        // A run joins the raid its owner owns, marked as created by it.
        let events = r.run("a", "d").unwrap();
        assert_eq!(
            events[0].data(),
            json!({"raid":"r1","session":"d","role":null,"created_by":"a"})
        );
        assert_eq!(events[0].actor, "a");
        assert_eq!(
            r.get("review").unwrap().members["d"].created_by.as_deref(),
            Some("a")
        );
        assert_eq!(r.run("d", "e").unwrap_err(), Error::NotOwner("d".into()));
        assert_eq!(r.run("z", "e").unwrap_err(), Error::NotMember("z".into()));
        assert_eq!(
            r.run("a", "d").unwrap_err(),
            Error::Member {
                session: "d".into(),
                raid: "review".into()
            }
        );
        r.remove("d", Reason::Stopped);
        assert_eq!(
            r.create("r4".into(), "review", "c", "c").unwrap_err(),
            Error::Exists("review".into())
        );
        assert_eq!(
            r.create("r5".into(), "other", "a", "a").unwrap_err(),
            Error::Member {
                session: "a".into(),
                raid: "review".into()
            }
        );
        for name in ["", "Review", "two words", &"x".repeat(33)] {
            assert_eq!(
                r.create("r6".into(), name, "c", "c").unwrap_err(),
                Error::InvalidName
            );
        }
    }

    #[test]
    fn owner_removal_pauses_and_the_last_member_dissolves() {
        let mut r = Raids::default();
        r.invite("r1".into(), "review", &ids(&["a", "b", "c"]), "host")
            .unwrap();
        let events = r.remove("a", Reason::Stopped);
        assert_eq!(kinds(&events), ["raid.left", "raid.paused"]);
        assert_eq!(events[0].data()["reason"], "stopped");
        assert_eq!(events[1].actor, "a");
        assert!(!events[1].addition());
        assert_eq!(
            events[1].data(),
            json!({"raid":"r1","former_owner":"a","reason":"stopped"})
        );
        assert_eq!(events[1].sessions(), ids(&["a", "b", "c"]));
        let raid = r.get("review").unwrap();
        assert_eq!((raid.owner.as_ref(), raid.generation), (None, 1));
        assert_eq!(
            raid.paused,
            Some(Paused {
                former_owner: "a".into(),
                reason: Reason::Stopped
            })
        );
        // A paused raid keeps its members, takes invites without an owner and
        // keeps its name.
        r.invite("r2".into(), "review", &ids(&["d"]), "host")
            .unwrap();
        assert_eq!(r.get("review").unwrap().owner, None);
        assert_eq!(
            r.create("r3".into(), "review", "x", "x").unwrap_err(),
            Error::Exists("review".into())
        );
        r.remove("b", Reason::Left);
        r.remove("c", Reason::Left);
        let events = r.remove("d", Reason::Stopped);
        assert_eq!(kinds(&events), ["raid.left", "raid.dissolved"]);
        assert_eq!(events[1].data(), json!({"raid":"r1","reason":"empty"}));
        assert_eq!(events[1].sessions(), ids(&["d"]));
        assert!(r.get("review").is_none());
        assert!(r.members().next().is_none());
        // An owner alone dissolves rather than pauses.
        r.create("r4".into(), "solo", "a", "a").unwrap();
        assert_eq!(
            kinds(&r.remove("a", Reason::Left)),
            ["raid.left", "raid.dissolved"]
        );
    }

    #[test]
    fn the_host_selects_owners_and_each_change_bumps_the_generation() {
        let mut r = Raids::default();
        r.invite("r1".into(), "review", &ids(&["a", "b", "c"]), "host")
            .unwrap();
        assert_eq!(
            r.set_owner("absent", "b", "host").unwrap_err(),
            Error::Absent("absent".into())
        );
        assert_eq!(
            r.set_owner("review", "z", "host").unwrap_err(),
            Error::NotMember("z".into())
        );
        assert!(r.set_owner("review", "a", "host").unwrap().is_empty());
        // An active raid's ownership moves.
        let events = r.set_owner("review", "b", "host").unwrap();
        assert_eq!(kinds(&events), ["raid.owner"]);
        assert!(events[0].addition());
        assert_eq!(
            events[0].data(),
            json!({"raid":"r1","owner":"b","previous":"a"})
        );
        assert_eq!(events[0].sessions(), ids(&["a", "b", "c"]));
        assert_eq!(r.get("review").unwrap().generation, 1);
        // A paused raid resumes; the former owner is the previous one.
        r.remove("b", Reason::Stopped);
        assert_eq!(r.get("review").unwrap().generation, 2);
        let events = r.set_owner("review", "c", "host").unwrap();
        assert_eq!(
            events[0].data(),
            json!({"raid":"r1","owner":"c","previous":"b"})
        );
        let raid = r.get("review").unwrap();
        assert_eq!(
            (raid.owner.as_deref(), &raid.paused, raid.generation),
            (Some("c"), &None, 3)
        );
        assert_eq!(r.of("a").unwrap().owner.as_deref(), Some("c"));
    }

    #[test]
    fn invites_are_idempotent_validated_first_and_keep_the_owner() {
        let mut r = Raids::default();
        let events = r
            .invite("r1".into(), "review", &ids(&["a", "b"]), "host")
            .unwrap();
        assert_eq!(kinds(&events), ["raid.created", "raid.joined"]);
        assert!(events.iter().all(|e| e.actor == "host"));
        assert_eq!(r.get("review").unwrap().owner.as_deref(), Some("a"));
        // Current members are a no-op, and inviting keeps the owner.
        let events = r
            .invite("r2".into(), "review", &ids(&["b", "a", "c"]), "host")
            .unwrap();
        assert_eq!(kinds(&events), ["raid.joined"]);
        assert_eq!(events[0].sessions(), ["c"]);
        assert_eq!(r.get("review").unwrap().owner.as_deref(), Some("a"));
        assert_eq!(r.get("review").unwrap().id, "r1");
        // A member of another raid fails the whole invite: no raid, no owner.
        r.create("r3".into(), "build", "x", "x").unwrap();
        let before = r.clone();
        assert_eq!(
            r.invite("r4".into(), "fresh", &ids(&["d", "x"]), "host")
                .unwrap_err(),
            Error::Member {
                session: "x".into(),
                raid: "build".into()
            }
        );
        assert!(r.get("fresh").is_none());
        assert!(r.of("d").is_none());
        assert_eq!(
            r.invite("r4".into(), "review", &ids(&["x"]), "a")
                .unwrap_err(),
            Error::Member {
                session: "x".into(),
                raid: "build".into()
            }
        );
        assert_eq!(r.of("x").unwrap().name, "build");
        assert_eq!(
            r.invite("r4".into(), "fresh", &[], "host").unwrap_err(),
            Error::InvalidList
        );
        let many: Vec<_> = (0..=INVITE_LIMIT).map(|i| format!("s{i}")).collect();
        assert_eq!(
            r.invite("r4".into(), "fresh", &many, "host").unwrap_err(),
            Error::InvalidList
        );
        assert_eq!(r.raids, before.raids);
        assert_eq!(r.member_of, before.member_of);
    }

    #[test]
    fn a_reused_name_gets_a_new_id_without_former_members() {
        let mut r = Raids::default();
        r.invite("r1".into(), "review", &ids(&["a", "b"]), "host")
            .unwrap();
        let events = r.destroy("review", "host").unwrap();
        assert_eq!(kinds(&events), ["raid.dissolved"]);
        assert_eq!(events[0].actor, "host");
        assert_eq!(events[0].data()["reason"], "destroyed");
        assert_eq!(events[0].sessions(), ids(&["a", "b"]));
        assert_eq!(
            r.destroy("review", "host").unwrap_err(),
            Error::Absent("review".into())
        );
        r.create("r2".into(), "review", "c", "c").unwrap();
        let raid = r.get("review").unwrap();
        assert_eq!(raid.id, "r2");
        assert_eq!(raid.members.keys().collect::<Vec<_>>(), ["c"]);
        assert!(r.of("a").is_none() && r.of("b").is_none());
    }

    #[test]
    fn roles_describe_work_and_never_move_ownership() {
        let mut r = Raids::default();
        r.invite("r1".into(), "review", &ids(&["a", "b"]), "host")
            .unwrap();
        let events = r.set_role("b", "owner", "b").unwrap();
        assert_eq!(kinds(&events), ["raid.role"]);
        assert_eq!(
            events[0].data(),
            json!({"raid":"r1","session":"b","role":"owner"})
        );
        assert_eq!(r.get("review").unwrap().owner.as_deref(), Some("a"));
        // Several members may share a role; setting the same role is a no-op.
        r.set_role("a", "owner", "host").unwrap();
        assert!(r.set_role("a", "owner", "a").unwrap().is_empty());
        for role in ["", "Owner", "two words"] {
            assert_eq!(r.set_role("a", role, "a").unwrap_err(), Error::InvalidRole);
        }
        assert_eq!(
            r.set_role("z", "builder", "z").unwrap_err(),
            Error::NotMember("z".into())
        );
        // A non-owner leaving leaves the raid and its owner in place.
        r.remove("b", Reason::Left);
        assert_eq!(r.get("review").unwrap().owner.as_deref(), Some("a"));
    }

    #[test]
    fn mutations_return_ordered_events_including_undone_changes() {
        let mut r = Raids::default();
        let mut log = vec![];
        log.extend(r.create("r1".into(), "quick", "a", "a").unwrap());
        log.extend(r.join("r1".into(), "quick", "b", "a").unwrap());
        log.extend(r.set_role("b", "builder", "b").unwrap());
        log.extend(r.set_role("b", "reviewer", "host").unwrap());
        log.extend(r.set_role("b", "builder", "b").unwrap());
        log.extend(r.remove("a", Reason::Left));
        log.extend(r.set_owner("quick", "b", "host").unwrap());
        log.extend(r.remove("b", Reason::Left));
        assert_eq!(
            kinds(&log),
            [
                "raid.created",
                "raid.joined",
                "raid.role",
                "raid.role",
                "raid.role",
                "raid.left",
                "raid.paused",
                "raid.owner",
                "raid.left",
                "raid.dissolved"
            ]
        );
        assert_eq!(
            log.iter().map(|e| e.actor.as_str()).collect::<Vec<_>>(),
            ["a", "a", "b", "host", "b", "a", "a", "host", "b", "b"]
        );
        assert_eq!(
            log.iter().map(|e| e.addition()).collect::<Vec<_>>(),
            [
                true, true, true, true, true, false, false, true, false, false
            ]
        );
        assert!(r.raids.is_empty());
    }
}
