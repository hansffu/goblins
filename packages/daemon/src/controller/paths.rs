//! Raid membership is captured at admission. Every target uses the ordinary
//! session transaction, including Docker reservation and history publication.
use super::*;
use goblins_runtime::binds::Change;

const RECEIPTS: usize = 4096;

pub(super) struct Batch {
    key: Option<String>,
    raid: String,
    change: Change,
    pin: Option<File>,
    // The first successful grant supplies the pin for every other recipient.
    queued: BTreeSet<String>,
    pending: BTreeSet<String>,
    outcomes: BTreeMap<String, Option<String>>,
    snapshot: Option<Value>,
}

impl Batch {
    fn release_unused_pin(
        &mut self,
        sessions: &BTreeMap<String, Active>,
        raids: &crate::raid::Raids,
    ) {
        if self.pin.is_some()
            && !self.outcomes.iter().any(|(id, error)| {
                error.is_some()
                    && sessions
                        .get(id)
                        .is_some_and(|a| a.live() && a.record.state == "running")
                    && raids.of(id).is_some_and(|r| r.id == self.raid)
            })
        {
            self.pin = None;
        }
    }
}

impl Controller {
    pub(super) fn path_change_pending(&self, id: &str) -> bool {
        self.path_calls.contains_key(id)
            || self.path_batches.values().any(|b| b.queued.contains(id))
    }

    pub(super) fn begin_paths(
        &mut self,
        serial: u64,
        selector: String,
        change: Change,
        raid: bool,
        key: Option<String>,
    ) -> std::result::Result<Option<Value>, Fault> {
        if key
            .as_ref()
            .is_some_and(|s| !raid || !goblins_protocol::identifier(s))
        {
            return Err((-32602, "a raid retry key requires a raid target".into()));
        }
        if self.shutdown.is_some()
            || key.is_some() && self.path_batches.values().any(|b| b.key == key)
        {
            return Err(conflict());
        }
        if !raid {
            let session = self.resolve_session(&selector)?;
            if self.path_calls.contains_key(&session) {
                return Err(conflict());
            }
            let a = self.sessions.get_mut(&session).ok_or_else(missing)?;
            if a.record.state != "running" || !a.live() {
                return Err(conflict());
            }
            a.runtime
                .as_mut()
                .ok_or_else(conflict)?
                .send(Command::Paths {
                    serial,
                    change,
                    pin: None,
                })
                .map_err(|_| capacity())?;
            self.path_calls.insert(session, serial);
            return Ok(None);
        }
        let change = match change {
            Change::Revoke { path } => Change::RaidRevoke { path },
            grant => grant,
        };
        let raid = self
            .raids
            .iter()
            .find(|r| r.id == selector)
            .or_else(|| self.raids.get(&selector))
            .ok_or_else(missing)?;
        if self.path_batches.len() >= RECEIPTS {
            return Err(capacity());
        }
        let queued: BTreeSet<_> = raid
            .members
            .keys()
            .filter(|id| {
                self.sessions
                    .get(*id)
                    .is_some_and(|a| a.live() && a.record.state == "running")
            })
            .cloned()
            .collect();
        let first = queued.first().ok_or_else(conflict)?;
        let snapshot = Some(json!(contract::HostSession::from(
            &self.sessions[first].record
        )));
        let batch = if let Some(index) = self
            .path_receipts
            .iter()
            .position(|b| key.is_some() && b.key == key)
        {
            let b = &self.path_receipts[index];
            if b.raid != raid.id || b.change != change {
                return Err((-32009, "raid or operation changed for retry key".into()));
            }
            let mut b = self.path_receipts.remove(index);
            b.snapshot = snapshot;
            b.queued = b
                .outcomes
                .iter()
                .filter(|(_, e)| e.is_some())
                .map(|(id, _)| id.clone())
                .collect();
            b
        } else {
            Batch {
                key,
                raid: raid.id.clone(),
                change,
                pin: None,
                queued,
                pending: BTreeSet::new(),
                outcomes: BTreeMap::new(),
                snapshot,
            }
        };
        Ok(self.deliver(serial, batch))
    }

    fn deliver(&mut self, serial: u64, mut b: Batch) -> Option<Value> {
        let need_pin = matches!(b.change, Change::Grant { .. }) && b.pin.is_none();
        // A completed grant without its original pin cannot safely start over
        // if a failed recipient later rejoins the raid.
        let released = need_pin && b.outcomes.values().any(Option::is_none);
        while let Some(id) = b.queued.pop_first() {
            let mut send = || -> std::result::Result<(), String> {
                if !self.raids.of(&id).is_some_and(|r| r.id == b.raid) {
                    return Err("member left raid".into());
                }
                if released {
                    return Err("original raid grant pin released".into());
                }
                if self.path_calls.contains_key(&id) {
                    return Err("member path change pending".into());
                }
                let a = self
                    .sessions
                    .get_mut(&id)
                    .filter(|a| a.live() && a.record.state == "running")
                    .ok_or("member stopped")?;
                let pin = b
                    .pin
                    .as_ref()
                    .map(File::try_clone)
                    .transpose()
                    .map_err(|e| e.to_string())?
                    .map(|p| OwnedFd::from(p).into());
                a.runtime
                    .as_mut()
                    .ok_or("member stopped")?
                    .send(Command::Paths {
                        serial,
                        change: b.change.clone(),
                        pin,
                    })
                    .map_err(|_| "member queue full")?;
                Ok(())
            };
            match send() {
                Ok(()) => {
                    self.path_calls.insert(id.clone(), serial);
                    b.pending.insert(id);
                    if need_pin {
                        break;
                    }
                }
                Err(e) => {
                    b.outcomes.insert(id, Some(e));
                }
            }
        }
        if !b.pending.is_empty() {
            self.path_batches.insert(serial, b);
            return None;
        }
        let mut answer = b
            .outcomes
            .keys()
            .find_map(|id| {
                self.sessions
                    .get(id)
                    .map(|a| json!(contract::HostSession::from(&a.record)))
            })
            .or_else(|| b.snapshot.take())
            .expect("admission snapshot");
        b.snapshot = None;
        answer["propagation"] = json!(
            b.outcomes
                .iter()
                .map(|(session, error)| contract::PathOutcome {
                    session: session.clone(),
                    error: error.clone()
                })
                .collect::<Vec<_>>()
        );
        if b.key.is_some() {
            b.release_unused_pin(&self.sessions, &self.raids);
            if self.path_receipts.len() == RECEIPTS {
                self.path_receipts.remove(0);
            }
            self.path_receipts.push(b);
        }
        Some(answer)
    }

    pub(super) fn path_result(
        &mut self,
        serial: u64,
        id: &str,
        result: std::result::Result<Value, String>,
        pin: Option<goblins_runtime::Fd>,
    ) -> Option<std::result::Result<Value, String>> {
        let Some(mut b) = self.path_batches.remove(&serial) else {
            return Some(result);
        };
        b.pending.remove(id);
        if result.is_ok() && matches!(b.change, Change::Grant { .. }) && b.pin.is_none() {
            b.pin = pin.map(|fd| File::from(OwnedFd::from(fd)));
            if b.pin.is_none() {
                return Some(Err("missing confirmed grant pin".into()));
            }
        }
        b.outcomes.insert(id.into(), result.err());
        self.deliver(serial, b).map(Ok)
    }

    pub(super) fn release_path_pins(&mut self, id: &str) {
        for b in &mut self.path_receipts {
            if b.outcomes.get(id).is_some_and(Option::is_some) {
                b.release_unused_pin(&self.sessions, &self.raids);
            }
        }
    }
}

#[test]
fn partial_grant_only_holds_a_pin_for_live_raid_recipients() {
    for stopped in [true, false] {
        let mut d = super::tests::daemon();
        let root = d.state.clone();
        let _a = super::tests::live(&mut d, "a");
        let _b = super::tests::live(&mut d, "b");
        d.raids
            .invite("raid".into(), "crew", &["b".into(), "a".into()], "host")
            .unwrap();
        let path = root.join("project");
        fs::create_dir(&path).unwrap();
        let grant = |d: &mut Controller, serial| {
            d.begin_paths(
                serial,
                "crew".into(),
                Change::Grant {
                    path: path.clone(),
                    readonly: true,
                },
                true,
                Some("share".into()),
            )
            .unwrap()
        };
        assert!(grant(&mut d, 1).is_none());
        if stopped {
            d.sessions.get_mut("a").unwrap().record.state = "stopped".into();
            d.release_path_pins("a");
        }
        d.path_calls.remove("a");
        assert!(d.path_result(1, "a", Err("failed".into()), None).is_none());
        d.path_calls.remove("b");
        let pin = OwnedFd::from(File::open(&path).unwrap()).into();
        d.path_result(1, "b", Ok(json!({})), Some(pin))
            .unwrap()
            .unwrap();
        assert_eq!(d.path_receipts[0].pin.is_some(), !stopped);
        if !stopped {
            d.sandbox_control_for_test("a", "raids.leave", json!({}))
                .unwrap();
            assert!(d.path_receipts[0].pin.is_none());
            fs::rename(&path, root.join("original")).unwrap();
            fs::create_dir(&path).unwrap();
            d.raids
                .invite(String::new(), "crew", &["a".into()], "host")
                .unwrap();
            let result = grant(&mut d, 2).unwrap();
            assert!(result["propagation"][0]["error"].is_string());
            assert!(d.path_calls.is_empty());
        }
        drop(d);
        fs::remove_dir_all(root).unwrap();
    }
}
