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
        self.invalidate_retries(&session, &change);
        if let Some(b) = batch {
            self.path_batches.insert(serial, b);
        }
        Ok(None)
    }

    fn invalidate_retries(&mut self, session: &str, change: &Change) {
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
                    _ => return Err("sandbox requests cannot propagate".into()),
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

/// Only the controller owns this descriptor while the approval is pending.
/// Taking Pending on denial, stop or withdrawal releases it.
pub(super) struct Spec {
    pub(super) preview: contract::PathApprovalPreview,
    pin: OwnedFd,
}

impl Spec {
    pub(super) fn subject(&self) -> String {
        let grant = &self.preview.grant;
        let mode = if grant.readonly {
            "read-only"
        } else {
            "read-write"
        };
        format!("{mode} {}", host::quote_word(&grant.path.to_string_lossy()))
    }

    pub(super) fn command(&self, serial: u64) -> std::result::Result<Command, Fault> {
        let p = &self.preview;
        Ok(Command::Paths {
            serial,
            change: Change::Authorized {
                path: p.grant.path.clone(),
                readonly: p.grant.readonly,
                source_path: p.source_path.clone(),
                extension: p.extension.clone(),
            },
            owner: None,
            pin: Some(self.pin.try_clone().map_err(|_| capacity())?.into()),
        })
    }
}

impl Controller {
    pub(super) fn prepared_path(
        &mut self,
        id: &str,
        result: std::result::Result<Value, String>,
        pin: Option<goblins_runtime::Fd>,
    ) {
        let p = self.sessions.get_mut(id).unwrap().preparing.take().unwrap();
        let Some(index) = self
            .connections
            .iter()
            .position(|c| c.id == p.connection && !c.dead)
        else {
            return;
        };
        let mut c = self.connections.remove(index);
        c.waiting = None;
        let outcome = (|| {
            let a = &self.sessions[id];
            if self.shutdown.is_some() || a.record.state != "running" || a.pending.is_some() {
                return Err(conflict());
            }
            let (source_path, extension): (PathBuf, Option<String>) =
                serde_json::from_value(result.map_err(|_| {
                    (
                        -32602,
                        "host path unavailable or not eligible for a grant".into(),
                    )
                })?)
                .map_err(|_| conflict())?;
            let grant = p.params.grant.clone().ok_or_else(conflict)?;
            let mode = if grant.readonly {
                "read-only"
            } else {
                "read-write"
            };
            let description = format!(
                "Access: {mode}\nRequested path: {}\nResolved source: {}",
                host::quote_word(&grant.path.to_string_lossy()),
                host::quote_word(&source_path.to_string_lossy())
            );
            let spec = Spec {
                preview: contract::PathApprovalPreview {
                    grant,
                    source_path,
                    extension,
                    description,
                },
                pin: pin.ok_or_else(conflict)?.into(),
            };
            self.submit(
                &mut c,
                &p.rpc,
                id,
                p.params,
                Some(p.serial),
                Some(Prepared::Path(spec)),
            )
        })();
        c.answer(p.rpc, outcome);
        self.connections.push(c);
    }

    pub(super) fn start_authorized_path(
        &mut self,
        id: &str,
        serial: u64,
        command: Command,
    ) -> std::result::Result<(), Fault> {
        if self.shutdown.is_some()
            || self.path_calls.contains_key(id)
            || self.path_batches.values().any(|b| b.owner == id)
        {
            return Err(conflict());
        }
        let Command::Paths { ref change, .. } = command else {
            return Err(conflict());
        };
        let change = change.clone();
        let a = self
            .sessions
            .get_mut(id)
            .filter(|a| a.live() && a.record.state == "running")
            .ok_or_else(conflict)?;
        a.runtime
            .as_mut()
            .ok_or_else(conflict)?
            .send(command)
            .map_err(|_| capacity())?;
        self.path_calls.insert(id.into(), serial);
        self.invalidate_retries(id, &change);
        Ok(())
    }

    pub(super) fn finish_authorized_path(
        &mut self,
        id: &str,
        result: std::result::Result<Value, String>,
    ) {
        let p = self.sessions.get_mut(id).unwrap().pending.take().unwrap();
        let message = result.err();
        let (state, status) = if message.is_some() {
            ("failed", "error")
        } else {
            ("ready", "ready")
        };
        let r = self.permission_mut(&p.id).unwrap();
        r.state = state.into();
        r.message = message.clone();
        // A changed link or a Docker failure can expose host-only diagnostics.
        let message = message
            .map(|_| "path grant failed after approval; see host request details".to_string());
        self.reply_permission(&p.id, status, message.clone());
        self.operation_finished(&p.id, p.notify, message);
        self.dirty = true;
    }
}
