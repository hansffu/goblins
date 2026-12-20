//! Owner first. Only the controller chooses recipients and provenance.
//! The worker for each target retains its normal mount and Docker transaction.
use super::*;
use goblins_runtime::binds::Change;

const RECEIPTS: usize = 4096;

pub(super) struct Batch {
    key: Option<String>,
    owner: String,
    raid: String,
    generation: u64,
    change: Change,
    pin: Option<File>,
    snapshot: Option<Value>,
    // Captured IDs survive disconnect and name reuse. Successful deliveries
    // are never repeated, even if the recipient has since changed its view.
    remaining: BTreeSet<String>,
    outcomes: BTreeMap<String, Option<String>>,
}

impl Batch {
    fn answer(&self, controller: &Controller) -> Value {
        let mut session = controller
            .sessions
            .get(&self.owner)
            .map(|a| json!(contract::HostSession::from(&a.record)))
            .unwrap_or_else(|| self.snapshot.clone().expect("committed owner snapshot"));
        session["propagation"] = json!(
            std::iter::once(contract::PathOutcome {
                session: self.owner.clone(),
                error: None
            })
            .chain(
                self.outcomes
                    .iter()
                    .map(|(id, error)| contract::PathOutcome {
                        session: id.clone(),
                        error: error.clone()
                    })
            )
            .collect::<Vec<_>>()
        );
        session
    }
}

impl Controller {
    pub(super) fn begin_paths(
        &mut self,
        serial: u64,
        session: String,
        change: Change,
        propagate: bool,
        key: Option<String>,
    ) -> std::result::Result<Option<Value>, Fault> {
        if key
            .as_ref()
            .is_some_and(|s| !propagate || !goblins_protocol::identifier(s))
        {
            return Err((-32602, "a propagation key requires propagate".into()));
        }
        if self.shutdown.is_some()
            || self.path_calls.contains_key(&session)
            || self
                .path_batches
                .values()
                .any(|b| b.owner == session || key.is_some() && b.key == key)
        {
            return Err((
                -32009,
                "server stopping or path change already pending".into(),
            ));
        }
        let a = self.sessions.get(&session).ok_or_else(missing)?;
        if a.record.state != "running" || !a.live() {
            return Err(conflict());
        }
        let batch = if propagate {
            let raid = self
                .raids
                .of(&session)
                .filter(|r| r.owner.as_ref() == Some(&session))
                .ok_or_else(|| (-32009, "propagation requires the current raid owner".into()))?;
            let retry = self.path_receipts.iter().position(|b| match &key {
                Some(_) => b.key == key,
                None => {
                    b.key.is_none()
                        && b.owner == session
                        && b.change == change
                        && matches!(change, Change::Revoke { .. })
                }
            });
            if let Some(index) = retry {
                let b = &self.path_receipts[index];
                if b.owner != session
                    || b.change != change
                    || b.raid != raid.id
                    || b.generation != raid.generation
                {
                    return Err((-32009, "propagation key or raid changed".into()));
                }
                let mut b = self.path_receipts.remove(index);
                b.snapshot = Some(json!(contract::HostSession::from(&a.record)));
                b.remaining = b
                    .outcomes
                    .iter()
                    .filter(|(_, error)| error.is_some())
                    .map(|(id, _)| id.clone())
                    .collect();
                return Ok(self.deliver(serial, b));
            }
            if self.path_batches.len() >= 4096 {
                return Err(capacity());
            }
            let remaining = raid
                .members
                .iter()
                .filter(|(id, m)| {
                    m.created_by.as_ref() == Some(&session)
                        && self.sessions.get(*id).is_some_and(|a| {
                            a.live() && matches!(a.record.state.as_str(), "starting" | "running")
                        })
                })
                .map(|(id, _)| id.clone())
                .collect();
            Some(Batch {
                key,
                owner: session.clone(),
                raid: raid.id.clone(),
                generation: raid.generation,
                change: change.clone(),
                remaining,
                outcomes: BTreeMap::new(),
                pin: None,
                snapshot: None,
            })
        } else {
            None
        };
        let a = self.sessions.get_mut(&session).unwrap();
        a.runtime
            .as_mut()
            .ok_or_else(conflict)?
            .send(Command::Paths {
                serial,
                change: change.clone(),
                owner: None,
                pin: None,
            })
            .map_err(|_| capacity())?;
        self.path_calls.insert(session.clone(), serial);
        // A new mutation supersedes outstanding retries of an older change
        // to the same path. Keep explicit keys as tombstones.
        for old in self
            .path_receipts
            .iter_mut()
            .filter(|b| b.owner == session && b.change.path() == change.path())
        {
            old.pin = None;
            old.raid.clear();
        }
        self.path_receipts
            .retain(|b| b.key.is_some() || !b.raid.is_empty());
        if let Some(b) = batch {
            self.path_batches.insert(serial, b);
        }
        Ok(None)
    }

    fn deliver(&mut self, serial: u64, mut batch: Batch) -> Option<Value> {
        for id in std::mem::take(&mut batch.remaining) {
            let mut send = || -> std::result::Result<(), String> {
                let eligible = self.raids.of(&batch.owner).is_some_and(|r| {
                    r.id == batch.raid
                        && r.generation == batch.generation
                        && r.owner.as_ref() == Some(&batch.owner)
                        && r.members.get(&id).and_then(|m| m.created_by.as_ref())
                            == Some(&batch.owner)
                });
                if !eligible {
                    return Err("member left or ownership changed".into());
                }
                if self.path_calls.contains_key(&id) {
                    return Err("member path change pending".into());
                }
                let a = self
                    .sessions
                    .get_mut(&id)
                    .filter(|a| a.live() && a.record.state == "running")
                    .ok_or("member starting or stopped")?;
                let pin = match batch.change {
                    Change::Grant { .. } => Some(
                        OwnedFd::from(
                            batch
                                .pin
                                .as_ref()
                                .ok_or("missing owner pin")?
                                .try_clone()
                                .map_err(|e| e.to_string())?,
                        )
                        .into(),
                    ),
                    Change::Revoke { .. } => None,
                };
                a.runtime
                    .as_mut()
                    .ok_or("member stopped")?
                    .send(Command::Paths {
                        serial,
                        change: batch.change.clone(),
                        owner: Some(batch.owner.clone()),
                        pin,
                    })
                    .map_err(|_| "member queue full")?;
                Ok(())
            };
            match send() {
                Ok(()) => {
                    self.path_calls.insert(id.clone(), serial);
                    batch.remaining.insert(id);
                }
                Err(e) => {
                    batch.outcomes.insert(id, Some(e));
                }
            }
        }
        self.finish_batch(serial, batch)
    }

    fn finish_batch(&mut self, serial: u64, mut b: Batch) -> Option<Value> {
        if !b.remaining.is_empty() {
            self.path_batches.insert(serial, b);
            return None;
        }
        let answer = b.answer(self);
        b.snapshot = None;
        let partial = b.outcomes.values().any(Option::is_some);
        if !partial {
            b.pin = None;
        }
        if (b.key.is_some() || partial && matches!(b.change, Change::Revoke { .. }))
            && self
                .sessions
                .get(&b.owner)
                .is_some_and(|a| a.record.state == "running" && a.live())
        {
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
        if b.owner == id {
            b.snapshot = Some(match result {
                Ok(value) => value,
                Err(e) => return Some(Err(e)),
            });
            b.pin = pin.map(|fd| File::from(OwnedFd::from(fd)));
            self.deliver(serial, b).map(Ok)
        } else {
            b.remaining.remove(id);
            b.outcomes.insert(id.to_owned(), result.err());
            self.finish_batch(serial, b).map(Ok)
        }
    }

    pub(super) fn release_path_pins(&mut self, id: &str) {
        self.path_receipts.retain(|b| b.owner != id);
        for b in self.path_batches.values_mut().filter(|b| b.owner == id) {
            b.pin = None;
        }
    }
}
