//! Host API approval frontend. Interactions retain the last displayed request.
use crate::STOP;
use crate::plain::escaped_json;
use crossterm::{
    event::{self, Event, KeyCode, KeyEventKind, KeyModifiers, MouseButton, MouseEventKind},
    execute,
    terminal::{EnterAlternateScreen, LeaveAlternateScreen, disable_raw_mode, enable_raw_mode},
};
use goblins_controller::{
    Result,
    controller::{PermissionRecord, SessionRecord, Snapshot},
    host::Client,
};
use goblins_protocol::{contract, plain_text};
#[derive(Debug, PartialEq)]
enum RaidOwnerAction {
    SetOwner(contract::RaidOwnerSetOwnerWire),
    Destroy(contract::RaidOwnerDestroyWire),
}
impl RaidOwnerAction {
    fn call(self, client: &mut Client) -> Result<()> {
        match self {
            Self::SetOwner(params) => {
                client.call_profile::<contract::host_param_profiles::RaidOwnerSetOwner>(params)?;
            }
            Self::Destroy(params) => {
                client.call_profile::<contract::host_param_profiles::RaidOwnerDestroy>(params)?;
            }
        }
        Ok(())
    }
    #[cfg(test)]
    fn wire(self) -> (&'static str, serde_json::Value) {
        use contract::{Method, ParamsProfile};
        fn wire<P: ParamsProfile>(params: P::Params) -> (&'static str, serde_json::Value) {
            (
                <P::Method as Method>::NAME,
                contract::profile_params::<P>(params).unwrap(),
            )
        }
        match self {
            Self::SetOwner(p) => wire::<contract::host_param_profiles::RaidOwnerSetOwner>(p),
            Self::Destroy(p) => wire::<contract::host_param_profiles::RaidOwnerDestroy>(p),
        }
    }
}

use ratatui::{
    Terminal,
    backend::CrosstermBackend,
    layout::{Constraint, Layout, Rect},
    style::{Color, Modifier, Style},
    text::{Line, Span},
    widgets::{Block, Cell, Paragraph, Row, Table, TableState, Wrap},
};
use std::{
    fs::{File, OpenOptions},
    path::PathBuf,
    sync::atomic::Ordering,
    time::Duration,
};
struct Screen(Terminal<CrosstermBackend<File>>);
impl Screen {
    fn open() -> Result<Self> {
        let out = OpenOptions::new().read(true).write(true).open("/dev/tty")?;
        let mut s = Self(Terminal::new(CrosstermBackend::new(out))?);
        enable_raw_mode()?;
        execute!(
            s.0.backend_mut(),
            EnterAlternateScreen,
            event::EnableBracketedPaste,
            event::EnableMouseCapture
        )?;
        Ok(s)
    }
}
impl Drop for Screen {
    fn drop(&mut self) {
        let _ = disable_raw_mode();
        let _ = execute!(
            self.0.backend_mut(),
            event::DisableBracketedPaste,
            event::DisableMouseCapture,
            LeaveAlternateScreen,
            crossterm::cursor::Show
        );
    }
}
fn safe(s: &str) -> String {
    let s = escaped_json(&s).unwrap_or_default();
    s.get(1..s.len().saturating_sub(1))
        .unwrap_or_default()
        .into()
}
fn has_diff(request: &PermissionRecord) -> bool {
    request
        .preview
        .as_ref()
        .and_then(|v| v["diff"].as_str())
        .is_some_and(|d| !d.is_empty())
}
/// A goblin's activity, with a warning when it cannot be known and why.
fn activity_cell(session: &SessionRecord) -> Cell<'static> {
    match &session.activity_problem {
        Some(problem) => Cell::from(format!("{} ⚠ {}", session.agent_state, problem.code))
            .style(tone("attention")),
        None => Cell::from(session.agent_state.to_string()),
    }
}
fn session_label(session: &SessionRecord) -> String {
    safe(&session.agent_name)
}
fn request_label(snapshot: &Snapshot, request: &PermissionRecord) -> String {
    snapshot
        .sessions
        .iter()
        .find(|s| s.id == request.session)
        .map(session_label)
        .unwrap_or_else(|| safe(&request.agent_name))
}
#[derive(Clone, Copy, PartialEq)]
enum Focus {
    Sandboxes,
    Requests,
}
struct View {
    sessions: TableState,
    selected_session: Option<String>,
    packages: TableState,
    requests: TableState,
    selected_request: Option<String>,
    focus: Focus,
    details: bool,
    popup_open: bool,
    request_scroll: u16,
    yes: bool,
    notice: String,
    presented: Option<PermissionRecord>,
    buttons: [Rect; 2],
    pressed: Option<(String, bool)>,
    /// Full-screen source diff of one request: its ID, scroll offset and
    /// whether non-Nix files are shown.
    diff: Option<DiffView>,
    /// The member a paused raid's prompt would make owner.
    owner_choice: usize,
    /// A raid-owner request whose "stop all" waits for a second press.
    confirm_stop: Option<String>,
    /// The host side typed for a port request (h), approved with Enter.
    host_side: Option<String>,
}
struct DiffView {
    request: String,
    scroll: u16,
    all: bool,
}
/// Terminal styles for change states, like nh: additions green, removals
/// red, changes and anything needing attention yellow.
fn tone(kind: &str) -> Style {
    if std::env::var_os("NO_COLOR").is_some() {
        return match kind {
            "key" | "title" => Style::default().add_modifier(Modifier::BOLD),
            _ => Style::default(),
        };
    }
    match kind {
        "added" => Style::default().fg(Color::Green),
        "removed" => Style::default().fg(Color::Red),
        "changed" | "attention" => Style::default().fg(Color::Yellow),
        "ok" => Style::default().fg(Color::Green),
        "key" => Style::default()
            .fg(Color::Blue)
            .add_modifier(Modifier::BOLD),
        "title" => Style::default().add_modifier(Modifier::BOLD),
        "dim" => Style::default().add_modifier(Modifier::DIM),
        "hunk" => Style::default().fg(Color::Cyan),
        "file" => Style::default()
            .fg(Color::Yellow)
            .add_modifier(Modifier::BOLD),
        _ => Style::default(),
    }
}
fn tag(change: &str) -> Span<'static> {
    let (text, kind) = match change {
        "added" => ("[A] ", "added"),
        "removed" => ("[R] ", "removed"),
        _ => ("[C] ", "changed"),
    };
    Span::styled(text, tone(kind))
}
/// Old → new, old in red and new in green; either may be absent.
fn old_new(old: Option<String>, new: Option<String>) -> Vec<Span<'static>> {
    match (old, new) {
        (Some(a), Some(b)) => vec![
            Span::styled(a, tone("removed")),
            Span::raw(" → "),
            Span::styled(b, tone("added")),
        ],
        (None, Some(b)) => vec![Span::styled(b, tone("added"))],
        (Some(a), None) => vec![Span::styled(a, tone("removed"))],
        (None, None) => vec![],
    }
}
fn locked(v: Option<&contract::PreviewLockedReply>) -> Option<String> {
    v.map(|v| {
        format!(
            "{}{}",
            plain_text(&v.id),
            v.date
                .as_deref()
                .map(|d| format!(" ({})", plain_text(d)))
                .unwrap_or_default()
        )
    })
}
fn versions(v: Option<&[String]>) -> Option<String> {
    v.map(|v| {
        v.iter()
            .map(|s| plain_text(s))
            .map(|s| if s.is_empty() { "?".into() } else { s })
            .collect::<Vec<_>>()
            .join(", ")
    })
}
fn nix_file(path: &str) -> bool {
    path.ends_with(".nix")
}
/// A dev shell refresh can be approved only once its preview is shown.
/// Kind of the request asking the host to resolve a paused raid.
const RAID_OWNER: &str = "raid-owner";
/// A goblin's packages as listed in its details: startup, granted, and the
/// names it would be granted on request without asking, unless granted.
fn package_rows(s: &SessionRecord) -> Vec<(&str, &'static str)> {
    s.initial_packages
        .iter()
        .map(|p| (p.as_str(), "Startup"))
        .chain(s.packages.iter().map(|p| (p.as_str(), "Granted")))
        .chain(
            s.auto_approve
                .iter()
                .filter(|p| !s.packages.contains(p))
                .map(|p| (p.as_str(), "Auto")),
        )
        .collect()
}
/// What the host must know when the communications log fails.
fn messaging_warning(snapshot: &Snapshot) -> Option<&'static str> {
    if snapshot.messaging.audit_failed {
        Some("Messaging stopped: the communications log cannot be written")
    } else if snapshot.messaging.raid_audit_failed {
        Some("Raid messages stopped: raid events could not be logged (log full)")
    } else {
        None
    }
}
fn raid_members(v: &serde_json::Value) -> &[serde_json::Value] {
    v["members"].as_array().map_or(&[], Vec::as_slice)
}
/// The members a paused raid can take as owner, the chosen one marked.
fn raid_owner_summary(v: &serde_json::Value, choice: usize) -> String {
    let members: Vec<_> = raid_members(v)
        .iter()
        .enumerate()
        .map(|(i, m)| {
            format!(
                "{} {} ({}, {}{})",
                if i == choice { ">" } else { " " },
                safe(m["agent_name"].as_str().unwrap_or("?")),
                safe(m["role"].as_str().unwrap_or("no role")),
                safe(m["state"].as_str().unwrap_or("?")),
                if m["created"] == true {
                    ", created"
                } else {
                    ""
                }
            )
        })
        .collect();
    format!(
        "Raid {} is paused: its owner {} left.\nMembers:\n{}",
        safe(v["name"].as_str().unwrap_or("?")),
        safe(v["former_owner"]["agent_name"].as_str().unwrap_or("?")),
        if members.is_empty() {
            "  none".into()
        } else {
            members.join("\n")
        }
    )
}
fn awaiting_preview(p: &PermissionRecord) -> bool {
    p.kind == "devshell" && p.preview.is_none()
}
/// The refresh summary, assembled here from the daemon's structured preview.
fn devshell_summary(v: &contract::DevShellPreviewReply) -> Vec<Line<'static>> {
    let mut lines = vec![Line::styled(
        format!(
            "Dev shell {} · generation {} → {}",
            plain_text(&v.reference),
            v.from.json,
            v.to.json
        ),
        tone("title"),
    )];
    let row =
        |lines: &mut Vec<Line<'static>>, key: &str, first: &mut bool, spans: Vec<Span<'static>>| {
            let label = if *first { key } else { "" };
            *first = false;
            let mut all = vec![Span::styled(format!("{label:<10}"), tone("key"))];
            all.extend(spans);
            lines.push(Line::from(all));
        };
    let mut first = true;
    let attention = &v.attention;
    if attention.is_empty() {
        row(
            &mut lines,
            "ATTENTION",
            &mut first,
            vec![Span::styled("nothing unusual", tone("ok"))],
        );
    }
    for note in attention {
        let text = match note.kind.as_str() {
            "input-source" => format!(
                "input '{}' now comes from {} (was {})",
                plain_text(&note.input),
                plain_text(&note.new),
                plain_text(&note.old)
            ),
            "new-input" => format!(
                "new input '{}' from {}",
                plain_text(&note.input),
                plain_text(&note.source)
            ),
            "nix-config" => "flake declares nixConfig (ignored, never applied)".into(),
            "local-builds" => format!("{} derivation(s) build on this machine", note.count.json),
            "shell-hook" => "shellHook changed; it runs in the sandbox".into(),
            other => plain_text(other),
        };
        row(
            &mut lines,
            "ATTENTION",
            &mut first,
            vec![Span::styled(format!("! {text}"), tone("attention"))],
        );
    }
    let files = &v.files;
    let (nix, other): (Vec<_>, Vec<_>) = files.iter().partition(|f| nix_file(&f.path));
    first = true;
    for file in &nix {
        row(
            &mut lines,
            "SOURCE",
            &mut first,
            vec![
                Span::raw(format!("{} ", plain_text(&file.path))),
                Span::styled(
                    format!(
                        "+{}",
                        file.added.unsigned.map_or("?".into(), |n| n.to_string())
                    ),
                    tone("added"),
                ),
                Span::raw(" "),
                Span::styled(
                    format!(
                        "-{}",
                        file.removed.unsigned.map_or("?".into(), |n| n.to_string())
                    ),
                    tone("removed"),
                ),
            ],
        );
    }
    if !other.is_empty() {
        row(
            &mut lines,
            "SOURCE",
            &mut first,
            vec![Span::styled(
                format!("{} other file(s) changed (d: diff, a: show)", other.len()),
                tone("dim"),
            )],
        );
    }
    if files.is_empty() {
        row(
            &mut lines,
            "SOURCE",
            &mut first,
            vec![Span::styled("unchanged", tone("dim"))],
        );
    }
    let input_rows: Vec<_> = v
        .inputs
        .iter()
        .map(|c| {
            let (old, new) = (
                c.old
                    .as_ref()
                    .and_then(|s| s.source.as_deref())
                    .map(plain_text),
                c.new
                    .as_ref()
                    .and_then(|s| s.source.as_deref())
                    .map(plain_text),
            );
            let mut spans = vec![
                tag(&c.change),
                Span::raw(format!("{} ", plain_text(&c.name))),
            ];
            if old.is_some() && new.is_some() && old != new {
                spans.extend(old_new(old, new));
                spans.push(Span::raw("  "));
            } else {
                spans.push(Span::raw(format!("{}  ", new.or(old).unwrap_or_default())));
            }
            spans.extend(old_new(locked(c.old.as_ref()), locked(c.new.as_ref())));
            spans
        })
        .collect();
    let package_rows: Vec<_> = v
        .packages
        .iter()
        .map(|c| {
            let mut spans = vec![
                tag(&c.change),
                Span::raw(format!("{} ", plain_text(&c.name))),
            ];
            spans.extend(old_new(
                versions(c.old.as_deref()),
                versions(c.new.as_deref()),
            ));
            spans
        })
        .collect();
    let env_rows: Vec<_> = v
        .env
        .iter()
        .map(|c| {
            let mut spans = vec![
                tag(&c.change),
                Span::raw(format!("{} ", plain_text(&c.name))),
            ];
            if c.long {
                spans.push(Span::styled("(long value; see source diff)", tone("dim")));
            } else {
                spans.extend(old_new(
                    c.old.as_deref().map(plain_text),
                    c.new.as_deref().map(plain_text),
                ));
            }
            spans
        })
        .collect();
    for (name, changes) in [
        ("INPUTS", input_rows),
        ("PACKAGES", package_rows),
        ("ENV", env_rows),
    ] {
        first = true;
        if changes.is_empty() {
            row(
                &mut lines,
                name,
                &mut first,
                vec![Span::styled("unchanged", tone("dim"))],
            );
        }
        for spans in changes {
            row(&mut lines, name, &mut first, spans);
        }
    }
    first = true;
    let build = v.build.unsigned.unwrap_or(0);
    row(
        &mut lines,
        "COST",
        &mut first,
        vec![
            Span::raw(format!(
                "{} to fetch{} · ",
                v.fetch.json,
                v.download
                    .as_deref()
                    .map(|d| format!(" ({})", plain_text(d)))
                    .unwrap_or_default()
            )),
            Span::styled(
                format!("{build} to build"),
                if build > 0 {
                    tone("attention")
                } else {
                    Style::default()
                },
            ),
        ],
    );
    first = true;
    let incoming = &v.incoming;
    for item in incoming.iter().take(50) {
        let action = item.action.as_str();
        row(
            &mut lines,
            "INCOMING",
            &mut first,
            vec![
                Span::styled(
                    format!("[{}] ", if action == "build" { "B" } else { "F" }),
                    tone(if action == "build" {
                        "attention"
                    } else {
                        "added"
                    }),
                ),
                Span::raw(format!(
                    "{} {}",
                    plain_text(&item.name),
                    versions(item.versions.as_deref()).unwrap_or_default()
                )),
            ],
        );
    }
    if incoming.len() > 50 {
        row(
            &mut lines,
            "INCOMING",
            &mut first,
            vec![Span::styled(
                format!("… and {} more", incoming.len() - 50),
                tone("dim"),
            )],
        );
    }
    lines
}
/// Colored, escaped lines of a dev shell source patch: Nix files first; other
/// files are left out entirely unless `all` is set.
fn diff_lines(patch: &str, all: bool) -> Vec<Line<'static>> {
    let mut files = goblins_protocol::patch::patch_files(patch);
    files.sort_by_key(|f| !f.nix());
    let others = files.iter().filter(|f| !f.nix()).count();
    let mut lines = Vec::new();
    let mut heading_done = false;
    for file in &files {
        if !file.nix() && !heading_done {
            heading_done = true;
            lines.push(Line::styled(
                format!(
                    "Other changes: {others} non-Nix file(s) · a: {}",
                    if all { "hide" } else { "show" }
                ),
                tone("title"),
            ));
            lines.push(Line::raw(""));
            if !all {
                break;
            }
        }
        lines.push(Line::styled(
            format!("{:<10} {}", file.status, plain_text(file.path)),
            tone("file"),
        ));
        for line in &file.lines {
            // Escape each line; keep indentation readable.
            let text = plain_text(&line.replace('\t', "    "));
            let style = match line.as_bytes().first() {
                Some(b'@') => tone("hunk"),
                Some(b'+') => tone("added"),
                Some(b'-') => tone("removed"),
                _ => Style::default(),
            };
            lines.push(Line::styled(text, style));
        }
        lines.push(Line::raw(""));
    }
    if files.is_empty() {
        lines.push(Line::raw("No source changes"));
    }
    lines
}
impl View {
    fn new() -> Self {
        Self {
            sessions: TableState::default().with_selected(0),
            selected_session: None,
            packages: TableState::default().with_selected(0),
            requests: TableState::default(),
            selected_request: None,
            focus: Focus::Sandboxes,
            details: false,
            popup_open: true,
            request_scroll: 0,
            yes: false,
            notice: String::new(),
            presented: None,
            buttons: [Rect::default(); 2],
            pressed: None,
            diff: None,
            owner_choice: 0,
            confirm_stop: None,
            host_side: None,
        }
    }
    fn sync(&mut self, snapshot: &Snapshot) {
        let sessions = &snapshot.sessions;
        if self.selected_session.is_none() {
            self.selected_session = sessions.first().map(|s| s.id.clone());
        }
        self.sessions.select(
            sessions
                .iter()
                .position(|s| Some(&s.id) == self.selected_session.as_ref()),
        );
        if self.selected_request.is_none() {
            self.selected_request = snapshot
                .permissions
                .iter()
                .find(|p| p.state == "pending")
                .or_else(|| snapshot.permissions.last())
                .map(|p| p.id.clone());
        }
        if self.presented.as_ref().is_some_and(|old| {
            old.state == "pending" && Some(&old.id) == self.selected_request.as_ref()
        }) && snapshot
            .permissions
            .iter()
            .any(|p| Some(&p.id) == self.selected_request.as_ref() && p.approved.is_some())
        {
            self.popup_open = false;
        }
        // Keep the selected identity after withdrawal/decision/eviction. Never
        // replace a displayed request with its successor underneath queued input.
        self.requests.select(
            snapshot
                .permissions
                .iter()
                .position(|p| Some(&p.id) == self.selected_request.as_ref()),
        );
    }
    fn draw_diff(&mut self, f: &mut ratatui::Frame, snapshot: &Snapshot) {
        let Some(view) = &mut self.diff else {
            return;
        };
        let request = snapshot
            .permissions
            .iter()
            .find(|p| p.id == view.request)
            .cloned();
        let patch = request
            .as_ref()
            .and_then(|p| p.preview.as_ref())
            .and_then(|v| v["diff"].as_str())
            .unwrap_or_default();
        let lines = diff_lines(patch, view.all);
        view.scroll = view.scroll.min(lines.len().saturating_sub(1) as u16);
        let areas = Layout::vertical([Constraint::Min(3), Constraint::Length(2)]).split(f.area());
        let title = match &request {
            Some(p) => format!(
                " Source diff · {} · {} · {} ",
                request_label(snapshot, p),
                safe(&p.package),
                safe(&p.state)
            ),
            None => " Source diff · request no longer retained ".into(),
        };
        f.render_widget(
            Paragraph::new(lines)
                .block(Block::bordered().title(title))
                .scroll((view.scroll, 0)),
            areas[0],
        );
        f.render_widget(
            Paragraph::new(format!(
                "↑/↓ PgUp/PgDn Home/End: scroll · a: {} non-Nix files · y/n: decide · d/Esc/q: close\n{}",
                if view.all { "hide" } else { "show" },
                self.notice
            )),
            areas[1],
        );
        // Decisions apply to the request whose diff is displayed.
        self.presented = request.filter(|p| Some(&p.id) == self.selected_request.as_ref());
        self.buttons = [Rect::default(); 2];
    }
    fn draw(&mut self, f: &mut ratatui::Frame, snapshot: &Snapshot) {
        self.sync(snapshot);
        if self.diff.is_some() {
            return self.draw_diff(f, snapshot);
        }
        let has_request = self.selected_request.is_some();
        let popup = has_request && self.popup_open;
        let devshell = snapshot.permissions.iter().any(|p| {
            Some(&p.id) == self.selected_request.as_ref()
                && p.preview.as_ref().is_some_and(|v| v["kind"] == "devshell")
        });
        let areas = Layout::vertical([
            Constraint::Length(1),
            Constraint::Min(3),
            Constraint::Length(if has_request {
                (snapshot.permissions.len() as u16).clamp(1, 4) + 2
            } else {
                0
            }),
            Constraint::Length(if !popup {
                0
            } else if devshell {
                // Refresh summaries are long; give them most of the screen.
                (f.area().height * 3 / 5).max(11)
            } else {
                11
            }),
            Constraint::Length(2),
        ])
        .split(f.area());
        let border = |title: &str| {
            let style = if std::env::var_os("NO_COLOR").is_some() {
                Style::default()
            } else {
                Style::default().fg(Color::Blue)
            };
            Block::bordered()
                .title(title.to_string())
                .border_style(style)
        };
        let header = match messaging_warning(snapshot) {
            Some(warning) => {
                Paragraph::new(format!(" Goblins · {warning}")).style(tone("attention"))
            }
            None => {
                Paragraph::new(" Goblins · daemon approvals · sessions survive frontend closure")
            }
        };
        f.render_widget(header, areas[0]);
        let selected = self.selected_session(snapshot);
        if self.details {
            let rows: Vec<Row> = selected
                .map(|s| {
                    package_rows(s)
                        .into_iter()
                        .map(|(package, access)| {
                            Row::new(vec![Cell::from(safe(package)), Cell::from(access)])
                        })
                        .collect()
                })
                .unwrap_or_default();
            let table = Table::new(rows, [Constraint::Min(20), Constraint::Length(12)])
                .block(border(&format!(
                    " Packages{} · {}{} ",
                    if self.focus == Focus::Sandboxes {
                        " [focused]"
                    } else {
                        ""
                    },
                    selected
                        .map(|s| format!("{} ({})", session_label(s), safe(&s.name)))
                        .unwrap_or_default(),
                    selected
                        .and_then(|s| s.activity_problem.as_ref())
                        .map(|p| format!(" · ⚠ activity unknown: {}", safe(&p.message)))
                        .unwrap_or_default()
                )))
                .row_highlight_style(Style::default().reversed());
            f.render_stateful_widget(table, areas[1], &mut self.packages);
        } else {
            let rows = snapshot.sessions.iter().map(|s| {
                Row::new(vec![
                    Cell::from(format!("{} ({})", safe(&s.agent_name), safe(&s.name))),
                    Cell::from(
                        s.identity
                            .as_ref()
                            .map(|i| i.pid.to_string())
                            .unwrap_or_default(),
                    ),
                    Cell::from(s.state.clone()),
                    activity_cell(s),
                    Cell::from(format!(
                        "{} startup / {} granted",
                        s.initial_packages.len(),
                        s.packages.len()
                    )),
                ])
            });
            let table = Table::new(
                rows,
                [
                    Constraint::Min(12),
                    Constraint::Length(9),
                    Constraint::Length(12),
                    Constraint::Length(28),
                    Constraint::Length(25),
                ],
            )
            .header(Row::new(["host", "PID", "State", "Activity", "Packages"]))
            .block(border(if self.focus == Focus::Sandboxes {
                " Sandboxes [focused] "
            } else {
                " Sandboxes "
            }))
            .row_highlight_style(Style::default().reversed());
            f.render_stateful_widget(table, areas[1], &mut self.sessions);
        }
        let rows = snapshot.permissions.iter().map(|p| {
            Row::new(vec![
                request_label(snapshot, p),
                safe(&p.package),
                safe(&p.state),
            ])
        });
        let table = Table::new(
            rows,
            [
                Constraint::Min(15),
                Constraint::Min(20),
                Constraint::Length(12),
            ],
        )
        .block(border(if self.focus == Focus::Requests {
            " Requests [focused] "
        } else {
            " Requests "
        }))
        .row_highlight_style(Style::default().reversed());
        f.render_stateful_widget(table, areas[2], &mut self.requests);
        self.presented = snapshot
            .permissions
            .iter()
            .find(|p| self.popup_open && Some(&p.id) == self.selected_request.as_ref())
            .cloned();
        self.buttons = [Rect::default(); 2];
        if popup {
            let block = border(" Permission request · PgUp/PgDn scroll ");
            let inner = block.inner(areas[3]);
            f.render_widget(block, areas[3]);
            let parts = Layout::vertical([Constraint::Min(1), Constraint::Length(1)]).split(inner);
            if let Some(p) = &self.presented {
                let preview = match &p.preview {
                    Some(v) if p.kind == RAID_OWNER => raid_owner_summary(v, self.owner_choice),
                    Some(v) if v["description"].is_string() => {
                        v["description"].as_str().unwrap().into()
                    }
                    None if awaiting_preview(p) => {
                        "Evaluating the refresh; its preview follows".into()
                    }
                    None => "Checking...".into(),
                    Some(v) if v["kind"] == "devshell" => String::new(),
                    Some(v) if v.get("error").is_some() => format!(
                        "Unknown: {}",
                        v["error"].as_str().unwrap_or("preview failed")
                    ),
                    Some(v) => format!(
                        "Host store: {} · Download: {} · Build: {}",
                        if v["in_store"] == true {
                            "available"
                        } else {
                            "missing"
                        },
                        v["download"].as_str().unwrap_or("Unknown"),
                        if v["build_required"] == true {
                            "required (total cost unknown)"
                        } else {
                            "not required"
                        }
                    ),
                };
                let mut text: Vec<Line> = format!(
                    "Sandbox: {}\n{}: {}\n{}\nReason: {}\nStatus: {}{}",
                    request_label(snapshot, p),
                    if p.kind == "package" {
                        "Package"
                    } else {
                        "Requested"
                    },
                    safe(&p.package),
                    // Previews such as a dev shell diff span lines; escape
                    // each line, never the terminal's own control sequences.
                    preview.lines().map(safe).collect::<Vec<_>>().join("\n"),
                    safe(&p.reason),
                    safe(&p.state),
                    p.message
                        .as_ref()
                        .map(|m| format!(" · {}", safe(m)))
                        .unwrap_or_default()
                )
                .lines()
                .map(|l| Line::raw(l.to_string()))
                .collect();
                if p.kind == "port" {
                    text.push(Line::raw(match &self.host_side {
                        Some(side) => format!(
                            "Host side: {}_ · Enter approves with it, Esc keeps the request's",
                            safe(side)
                        ),
                        None => "h: approve with another host side, [ADDR:]PORT".into(),
                    }));
                }
                if let Some(v) = p.preview.as_ref().filter(|v| v["kind"] == "devshell") {
                    // Replace the generic preview line with the colored summary.
                    text.remove(2);
                    text.splice(2..2, devshell_summary(&contract::preview_reply(v)));
                }
                f.render_widget(
                    Paragraph::new(text)
                        .wrap(Wrap { trim: false })
                        .scroll((self.request_scroll, 0)),
                    parts[0],
                );
                let buttons = Layout::horizontal([
                    Constraint::Length(10),
                    Constraint::Length(10),
                    Constraint::Min(0),
                ])
                .split(parts[1]);
                if p.state == "pending" && p.kind == RAID_OWNER {
                    f.render_widget(
                        Paragraph::new(
                            "←/→: choose · o: make owner · x: dissolve · k: stop all and dissolve",
                        ),
                        parts[1],
                    );
                } else if p.state == "pending" {
                    self.buttons = [buttons[0], buttons[1]];
                    for (i, label) in ["[ No ]", "[ Yes ]"].iter().enumerate() {
                        let mut style = Style::default();
                        if std::env::var_os("NO_COLOR").is_none() {
                            style = style.fg(if i == 0 { Color::Red } else { Color::Green });
                        }
                        if self.focus == Focus::Requests && self.yes == (i == 1) {
                            style = style.reversed();
                        }
                        f.render_widget(Paragraph::new(*label).style(style), buttons[i]);
                    }
                } else {
                    f.render_widget(
                        Paragraph::new("Request finished · select another request with Up/Down"),
                        parts[1],
                    );
                }
            } else {
                f.render_widget(
                    Paragraph::new(
                        "Request no longer retained · select another request with Up/Down",
                    ),
                    parts[0],
                );
            }
        }
        f.render_widget(Paragraph::new(format!(
            "Tab: focus · ↑/↓: select · ←/→: No/Yes · Enter: details · y/n: decide{} · q: quit\n{}",
            if self.presented.as_ref().is_some_and(has_diff) { " · d: diff" } else { "" },
            self.notice)), areas[4]);
    }
    fn selected_session<'a>(&self, snapshot: &'a Snapshot) -> Option<&'a SessionRecord> {
        snapshot
            .sessions
            .iter()
            .find(|s| Some(&s.id) == self.selected_session.as_ref())
    }
    fn move_selection(&mut self, delta: isize, snapshot: &Snapshot) {
        if self.focus == Focus::Requests {
            if !snapshot.permissions.is_empty() {
                let i = self
                    .requests
                    .selected()
                    .unwrap_or(0)
                    .saturating_add_signed(delta)
                    .min(snapshot.permissions.len() - 1);
                self.requests.select(Some(i));
                self.selected_request = Some(snapshot.permissions[i].id.clone());
                self.yes = false;
                self.popup_open = true;
                self.request_scroll = 0;
                // A raid choice or confirmation belongs to the request shown.
                self.owner_choice = 0;
                self.confirm_stop = None;
            }
            return;
        }
        let count = if self.details {
            self.selected_session(snapshot)
                .map(|s| package_rows(s).len())
                .unwrap_or(0)
        } else {
            snapshot.sessions.len()
        };
        let table = if self.details {
            &mut self.packages
        } else {
            &mut self.sessions
        };
        table.select(Some(
            table
                .selected()
                .unwrap_or(0)
                .saturating_add_signed(delta)
                .min(count.saturating_sub(1)),
        ));
        if !self.details {
            self.selected_session = snapshot
                .sessions
                .get(self.sessions.selected().unwrap_or(0))
                .map(|s| s.id.clone());
        }
        self.request_scroll = 0;
    }
    fn decide(&mut self, client: &mut Client, yes: bool) {
        if self.focus != Focus::Requests {
            return;
        }
        let Some(p) = self
            .presented
            .as_ref()
            .filter(|p| p.state == "pending" && Some(&p.id) == self.selected_request.as_ref())
        else {
            return;
        };
        if p.kind == RAID_OWNER {
            self.notice = "A paused raid takes a new owner or dissolves: o, x or k".into();
            return;
        }
        if yes && awaiting_preview(p) {
            self.notice =
                "The refresh is still being evaluated; decide once its preview is shown".into();
            return;
        }
        let port = if p.kind == "port" && yes {
            self.host_side.take().filter(|s| !s.is_empty())
        } else {
            None
        };
        self.host_side = None;
        let kind = p.kind.clone();
        self.notice = match client.decide_port(p, yes, port) {
            Ok(_) => {
                self.popup_open = false;
                if yes && kind == "port" {
                    "Approved; forwarding"
                } else if yes {
                    "Approved; waiting for package readiness"
                } else {
                    "Denied"
                }
                .into()
            }
            Err(e) => safe(&e.to_string()),
        };
        // No second event in the same input batch can submit this interaction.
        self.presented = None;
    }
    /// The pending raid-owner request on screen, only while it is still the
    /// selected one: keys queued behind a navigation never act on it.
    fn raid_prompt(&self) -> Option<PermissionRecord> {
        self.presented.clone().filter(|p| {
            p.kind == RAID_OWNER
                && p.state == "pending"
                && Some(&p.id) == self.selected_request.as_ref()
        })
    }
    fn raid_input(&mut self, key: KeyCode, p: &PermissionRecord, client: &mut Client) -> bool {
        let Some(action) = self.raid_action(key, p) else {
            return false;
        };
        if let Some((action, done)) = action {
            self.notice = match action.call(client) {
                Ok(_) => done,
                Err(e) => safe(&e.to_string()),
            };
            self.owner_choice = 0;
            self.presented = None;
        }
        true
    }
    /// What a key does to a paused raid's prompt: None when it is not one
    /// of its keys, Some(None) when it only changes the view. A call names
    /// the raid ID and generation the prompt showed, so a changed raid is
    /// refused.
    #[allow(clippy::type_complexity)]
    fn raid_action(
        &mut self,
        key: KeyCode,
        p: &PermissionRecord,
    ) -> Option<Option<(RaidOwnerAction, String)>> {
        let preview = p.preview.as_ref()?;
        let members = raid_members(preview);
        let destroy = |stop_members| {
            RaidOwnerAction::Destroy(contract::RaidOwnerDestroyWire {
                raid: p.package.clone(),
                id: preview["raid"].clone(),
                generation: preview["generation"].clone(),
                stop_members,
            })
        };
        let (action, done) = match key {
            KeyCode::Left | KeyCode::Right if !members.is_empty() => {
                let n = members.len();
                self.owner_choice = if key == KeyCode::Left {
                    (self.owner_choice + n - 1) % n
                } else {
                    (self.owner_choice + 1) % n
                };
                return Some(None);
            }
            KeyCode::Char('o') => {
                let member = members.get(self.owner_choice)?;
                let name = member["agent_name"].as_str().unwrap_or("?");
                (
                    RaidOwnerAction::SetOwner(contract::RaidOwnerSetOwnerWire {
                        raid: p.package.clone(),
                        session: member["id"].clone(),
                        id: preview["raid"].clone(),
                        generation: preview["generation"].clone(),
                    }),
                    format!("{} is the new owner", safe(name)),
                )
            }
            KeyCode::Char('x') => (destroy(None), "Dissolved; its goblins keep running".into()),
            KeyCode::Char('k') if self.confirm_stop.as_ref() != Some(&p.id) => {
                self.confirm_stop = Some(p.id.clone());
                self.notice = "Press k again to stop every member and dissolve the raid".into();
                return Some(None);
            }
            KeyCode::Char('k') => (
                destroy(Some(true)),
                "Stopped every member and dissolved".into(),
            ),
            _ => return None,
        };
        self.confirm_stop = None;
        Some(Some((action, done)))
    }
    fn diff_input(&mut self, key: KeyCode, client: &mut Client) {
        let Some(view) = &mut self.diff else {
            return;
        };
        match key {
            KeyCode::Esc | KeyCode::Char('d') | KeyCode::Char('q') => self.diff = None,
            KeyCode::Up => view.scroll = view.scroll.saturating_sub(1),
            KeyCode::Down => view.scroll = view.scroll.saturating_add(1),
            KeyCode::PageUp => view.scroll = view.scroll.saturating_sub(20),
            KeyCode::PageDown => view.scroll = view.scroll.saturating_add(20),
            KeyCode::Home => view.scroll = 0,
            KeyCode::End => view.scroll = u16::MAX,
            KeyCode::Char('a') => {
                view.all = !view.all;
                view.scroll = 0;
            }
            KeyCode::Char(c @ ('y' | 'n')) => {
                self.focus = Focus::Requests;
                self.decide(client, c == 'y');
                if self.presented.is_none() {
                    self.diff = None;
                }
            }
            _ => (),
        }
    }
    /// Typing a port request's host side: true when the key was taken.
    fn host_side_input(&mut self, code: KeyCode, client: &mut Client) -> bool {
        let Some(side) = self.host_side.as_mut() else {
            return false;
        };
        match code {
            KeyCode::Char(c)
                if (c.is_ascii_hexdigit() || ".:[]".contains(c)) && side.len() < 48 =>
            {
                side.push(c)
            }
            KeyCode::Backspace => {
                side.pop();
            }
            KeyCode::Enter => self.decide(client, true),
            KeyCode::Esc => self.host_side = None,
            _ => (),
        }
        true
    }
    fn input(&mut self, input: Event, snapshot: &Snapshot, client: &mut Client) -> bool {
        if let Event::Key(key) = &input
            && key.kind == KeyEventKind::Press
            && self.diff.is_some()
        {
            if key.code == KeyCode::Char('c') && key.modifiers.contains(KeyModifiers::CONTROL) {
                return false;
            }
            self.diff_input(key.code, client);
            return true;
        }
        if let Event::Key(key) = &input
            && key.kind == KeyEventKind::Press
            && self.host_side_input(key.code, client)
        {
            return true;
        }
        if let Event::Key(key) = &input
            && key.kind == KeyEventKind::Press
            && key.code == KeyCode::Char('h')
            && self.popup_open
            && self
                .presented
                .as_ref()
                .is_some_and(|p| p.kind == "port" && p.state == "pending")
        {
            self.host_side = Some(String::new());
            return true;
        }
        if let Event::Key(key) = &input
            && key.kind == KeyEventKind::Press
            && self.focus == Focus::Requests
            && let Some(p) = self.raid_prompt()
            && self.raid_input(key.code, &p, client)
        {
            return true;
        }
        match input {
            Event::Key(key) if key.kind == KeyEventKind::Press => match key.code {
                KeyCode::Char('c') if key.modifiers.contains(KeyModifiers::CONTROL) => {
                    return false;
                }
                KeyCode::Char('q') => return false,
                KeyCode::Tab | KeyCode::BackTab => {
                    self.focus = if self.focus == Focus::Sandboxes {
                        Focus::Requests
                    } else {
                        Focus::Sandboxes
                    };
                    self.yes = false;
                }
                KeyCode::Up => self.move_selection(-1, snapshot),
                KeyCode::Down => self.move_selection(1, snapshot),
                KeyCode::Left if self.focus == Focus::Requests => self.yes = false,
                KeyCode::Right if self.focus == Focus::Requests => self.yes = true,
                KeyCode::Enter if self.focus == Focus::Requests => {
                    if self.popup_open {
                        self.decide(client, self.yes);
                    } else {
                        self.popup_open = true;
                        self.yes = false;
                    }
                }
                KeyCode::Enter => self.details = !self.details,
                KeyCode::Char('y') => self.decide(client, true),
                KeyCode::Char('n') => self.decide(client, false),
                KeyCode::Char('d') => {
                    if let Some(p) = snapshot
                        .permissions
                        .iter()
                        .find(|p| Some(&p.id) == self.selected_request.as_ref())
                        .filter(|p| has_diff(p))
                    {
                        self.diff = Some(DiffView {
                            request: p.id.clone(),
                            scroll: 0,
                            all: false,
                        });
                    }
                }
                KeyCode::Esc => {
                    self.popup_open = false;
                    self.presented = None;
                    self.pressed = None;
                    self.details = false;
                }
                KeyCode::Backspace => self.details = false,
                KeyCode::PageUp => self.request_scroll = self.request_scroll.saturating_sub(4),
                KeyCode::PageDown => {
                    self.request_scroll = self.request_scroll.saturating_add(4).min(4096)
                }
                _ => (),
            },
            Event::Mouse(mouse) => {
                let hit = self
                    .buttons
                    .iter()
                    .position(|r| r.contains((mouse.column, mouse.row).into()));
                match mouse.kind {
                    MouseEventKind::Down(MouseButton::Left) => {
                        self.pressed = hit.and_then(|i| {
                            self.presented
                                .as_ref()
                                .filter(|p| p.state == "pending")
                                .map(|p| (p.id.clone(), i == 1))
                        });
                    }
                    MouseEventKind::Up(MouseButton::Left) => {
                        if let Some((id, yes)) = self.pressed.take()
                            && hit == Some(usize::from(yes))
                            && self.presented.as_ref().is_some_and(|p| p.id == id)
                        {
                            self.focus = Focus::Requests;
                            self.decide(client, yes);
                        }
                    }
                    _ => (),
                }
            }
            // Bracketed paste never becomes key/button input.
            _ => (),
        }
        true
    }
}
pub fn serve(state: PathBuf) -> Result<()> {
    let mut client = Client::connect(&state)?;
    let mut subscription = Client::connect(&state)?.subscribe()?;
    if client.instance != subscription.snapshot.instance {
        return Err("daemon changed while connecting; reconnect".into());
    }
    let mut screen = Screen::open()?;
    let mut view = View::new();
    screen.0.draw(|f| view.draw(f, &subscription.snapshot))?;
    while !STOP.load(Ordering::Relaxed) {
        // Consume queued events against the last rendered identity BEFORE any
        // snapshot or selection is presented. Navigation + activation in one
        // batch cannot activate an as-yet-unseen replacement. Bound each batch,
        // but never redraw while more input remains queued.
        if event::poll(Duration::from_millis(20))? {
            for _ in 0..256 {
                if !view.input(event::read()?, &subscription.snapshot, &mut client) {
                    return Ok(());
                }
                if !event::poll(Duration::ZERO)? {
                    break;
                }
            }
        }
        subscription.tick()?;
        if !event::poll(Duration::ZERO)? {
            screen.0.draw(|f| view.draw(f, &subscription.snapshot))?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    fn session(id: &str) -> SessionRecord {
        serde_json::from_value(serde_json::json!({
            "id":id,"agent_name":id,"name":"shell","configuration":"",
            "state":"running","initial_packages":[],"packages":[],"terminal":"",
            "pty_eof":false,"terminal_complete":false,"terminal_interrupted":false
        }))
        .unwrap()
    }
    #[test]
    fn diff_view_puts_nix_first_and_hides_other_files() {
        let patch = "diff --git a/src/main.rs b/src/main.rs\n@@ -1 +1 @@\n-x\n+y\ndiff --git a/flake.nix b/flake.nix\n--- a/flake.nix\n+++ b/flake.nix\n@@ -1 +1 @@\n-a\n+b\x1b[2J\n";
        let text = |all| {
            diff_lines(patch, all)
                .iter()
                .map(|l| l.to_string())
                .collect::<Vec<_>>()
        };
        let shown = text(false);
        assert_eq!(shown[0], "modified   flake.nix");
        assert!(shown.contains(&"+b\\u001b[2J".to_string()));
        assert!(shown.contains(&"Other changes: 1 non-Nix file(s) · a: show".to_string()));
        assert!(!shown.iter().any(|l| l.contains("src/main.rs") || l == "-x"));
        let all = text(true);
        assert!(
            all.contains(&"modified   src/main.rs".to_string()) && all.contains(&"-x".to_string())
        );
    }
    #[test]
    fn refresh_waits_for_its_preview_before_approval() {
        let record = |kind: &str, preview: serde_json::Value| -> PermissionRecord {
            serde_json::from_value(serde_json::json!({
                "kind": kind, "id": "r", "session": "s", "agent_name": "a", "approval": "t",
                "package": "refresh", "reason": "", "state": "pending", "approved": null,
                "preview": preview, "message": null, "created_at": 0,
            }))
            .unwrap()
        };
        assert!(awaiting_preview(&record(
            "devshell",
            serde_json::Value::Null
        )));
        assert!(!awaiting_preview(&record(
            "devshell",
            serde_json::json!({"kind": "devshell"})
        )));
        // A package preview is informational; approval never waits for it.
        assert!(!awaiting_preview(&record(
            "package",
            serde_json::Value::Null
        )));
    }
    #[test]
    fn devshell_legacy_numeric_and_nested_display_fallbacks_are_retained() {
        let fixtures: serde_json::Value =
            serde_json::from_str(include_str!("../../../libs/api/tests/fixtures.json")).unwrap();
        let v = contract::preview_reply(&fixtures["devshell_preview_legacy"][1]);
        let lines = devshell_summary(&v);
        let text = lines
            .iter()
            .map(|l| l.to_string())
            .collect::<Vec<_>>()
            .join("\n");
        for expected in [
            "Dev shell  · generation \"old\" → {\"future\":true}",
            "ATTENTION ! ",
            "! \"two\" derivation(s) build on this machine",
            "SOURCE    x.nix +? -?",
            "PACKAGES  [C]  ?, ?, ?, 1 → ",
            "COST      -1 to fetch · 0 to build",
            "INCOMING  [F]  ?, 1",
        ] {
            assert!(text.contains(expected), "{expected:?} missing in {text}");
        }
        assert!(!text.contains('\u{1b}'));
        assert!(!text.contains('\u{202e}'));
    }

    #[test]
    fn devshell_summary_is_assembled_from_structured_data() {
        let preview = serde_json::json!({
            "kind": "devshell", "reference": "/src", "from": 1, "to": 2,
            "attention": [{"kind": "new-input", "input": "extra", "source": "github:a/b"}],
            "files": [{"path": "flake.nix", "added": 1, "removed": 1}, {"path": "README.org", "added": 1, "removed": 0}],
            "inputs": [{"name": "extra", "change": "added", "old": null, "new": {"source": "github:a/b", "id": "1a2b3c4", "date": null}}],
            "packages": [{"name": "rustc", "change": "changed", "old": ["1.89.0"], "new": ["1.90.1"]}],
            "env": [], "fetch": 2, "build": 0, "download": "1 MiB",
            "incoming": [{"action": "fetch", "name": "glibc", "versions": ["2.42"]}], "diff": ""
        });
        let lines = devshell_summary(&contract::preview_reply(&preview));
        let text: Vec<String> = lines.iter().map(|l| l.to_string()).collect();
        assert_eq!(text[0], "Dev shell /src · generation 1 → 2");
        assert!(text.contains(&"ATTENTION ! new input 'extra' from github:a/b".to_string()));
        assert!(text.contains(&"SOURCE    flake.nix +1 -1".to_string()));
        assert!(text.contains(&"          1 other file(s) changed (d: diff, a: show)".to_string()));
        assert!(text.contains(&"INPUTS    [A] extra github:a/b  1a2b3c4".to_string()));
        assert!(text.contains(&"PACKAGES  [C] rustc 1.89.0 → 1.90.1".to_string()));
        assert!(text.contains(&"ENV       unchanged".to_string()));
        assert!(text.contains(&"COST      2 to fetch (1 MiB) · 0 to build".to_string()));
        assert!(text.contains(&"INCOMING  [F] glibc 2.42".to_string()));
        // Old versions are red and new ones green, when colors are enabled.
        if std::env::var_os("NO_COLOR").is_none() {
            let rustc = lines
                .iter()
                .find(|l| l.to_string().contains("rustc"))
                .unwrap();
            let color = |t: &str| {
                rustc
                    .spans
                    .iter()
                    .find(|s| s.content == t)
                    .unwrap()
                    .style
                    .fg
            };
            assert_eq!(color("1.89.0"), Some(Color::Red));
            assert_eq!(color("1.90.1"), Some(Color::Green));
        }
    }
    #[test]
    fn raid_prompt_keys_act_only_on_the_selected_request() {
        let prompt = |id: &str| PermissionRecord {
            kind: RAID_OWNER.into(),
            id: id.into(),
            session: "owner".into(),
            agent_name: "owner".into(),
            approval: format!("{id}-a"),
            package: id.into(),
            reason: String::new(),
            state: "pending".into(),
            approved: None,
            preview: Some(
                serde_json::json!({"raid":format!("{id}-raid"),"name":id,"generation":1,
                "members":[{"id":"m1","agent_name":"kid"},{"id":"m2","agent_name":"other"}]}),
            ),
            message: None,
            name: None,
            started_at: None,
            log: None,
            created_at: 0,
        };
        let snapshot = Snapshot {
            instance: "test".into(),
            permissions: vec![prompt("alpha"), prompt("beta")],
            raids: vec![],
            sessions: vec![],
            messaging: Default::default(),
            scopes: vec![],
        };
        let mut view = View::new();
        view.focus = Focus::Requests;
        view.selected_request = Some("alpha".into());
        view.presented = Some(prompt("alpha"));
        assert_eq!(view.raid_prompt().unwrap().id, "alpha");
        // k once only asks to confirm; Right chooses the next member.
        assert_eq!(
            view.raid_action(KeyCode::Char('k'), &prompt("alpha")),
            Some(None)
        );
        assert_eq!(
            view.raid_action(KeyCode::Right, &prompt("alpha")),
            Some(None)
        );
        // Navigating forgets both, and keys queued behind it find no prompt.
        view.requests.select(Some(0));
        view.move_selection(1, &snapshot);
        assert_eq!(view.selected_request.as_deref(), Some("beta"));
        assert!(view.raid_prompt().is_none());
        assert_eq!((view.owner_choice, &view.confirm_stop), (0, &None));
        // On the prompt actually shown, the calls name its raid as shown.
        view.presented = Some(prompt("beta"));
        let call = view
            .raid_action(KeyCode::Char('o'), &prompt("beta"))
            .unwrap()
            .unwrap();
        assert_eq!(
            call.0.wire(),
            (
                "raids.set_owner",
                serde_json::json!({"raid":"beta","id":"beta-raid","generation":1,"session":"m1"})
            )
        );
        assert_eq!(
            view.raid_action(KeyCode::Char('k'), &prompt("beta")),
            Some(None)
        );
        let call = view
            .raid_action(KeyCode::Char('k'), &prompt("beta"))
            .unwrap()
            .unwrap();
        assert_eq!(call.0.wire().1["stop_members"], true);
        assert_eq!(view.raid_action(KeyCode::Char('y'), &prompt("beta")), None);
    }
    #[test]
    fn raid_owner_actions_preserve_shown_raw_guards_and_field_presence() {
        let fixtures: serde_json::Value =
            serde_json::from_str(include_str!("../../../libs/api/tests/fixtures.json")).unwrap();
        for case in fixtures["raid_owner_requests"].as_array().unwrap() {
            let prompt:PermissionRecord=serde_json::from_value(serde_json::json!({"kind":"raid-owner","id":"p","session":"owner","agent_name":"owner","approval":"token","package":"crew","reason":"","state":"pending","preview":case["preview"],"created_at":0})).unwrap();
            let mut view = View::new();
            let key = KeyCode::Char(case["key"].as_str().unwrap().chars().next().unwrap());
            if key == KeyCode::Char('k') {
                assert_eq!(view.raid_action(key, &prompt), Some(None));
            }
            let (action, _) = view.raid_action(key, &prompt).unwrap().unwrap();
            let (method, params) = action.wire();
            assert_eq!(method, case["method"].as_str().unwrap());
            assert_eq!(params, case["params"], "{case}");
            assert!(view.confirm_stop.is_none());
        }
    }
    #[test]
    fn a_paused_raid_prompt_marks_the_chosen_member() {
        let preview = serde_json::json!({"name":"crew","former_owner":{"agent_name":"chief"},
            "members":[{"agent_name":"kid","role":null,"state":"running","created":true},
                {"agent_name":"other\u{1b}[2J","role":"reviewer","state":"running","created":false}]});
        assert_eq!(
            raid_owner_summary(&preview, 1),
            "Raid crew is paused: its owner chief left.\nMembers:\n  kid (no role, running, created)\n> other\\u001b[2J (reviewer, running)"
        );
    }
    #[test]
    fn details_list_auto_approved_packages_not_yet_granted() {
        let mut s = session("member");
        s.initial_packages = vec!["coreutils-9.11".into()];
        s.packages = vec!["hello".into()];
        s.auto_approve = vec!["hello".into(), "cowsay".into()];
        assert_eq!(
            package_rows(&s),
            [
                ("coreutils-9.11", "Startup"),
                ("hello", "Granted"),
                ("cowsay", "Auto")
            ]
        );
        let mut snapshot = Snapshot {
            instance: "test".into(),
            permissions: vec![],
            raids: vec![],
            sessions: vec![s],
            messaging: Default::default(),
            scopes: vec![],
        };
        // Navigation counts the auto-only row too.
        let mut view = View::new();
        view.sync(&snapshot);
        view.details = true;
        view.move_selection(5, &snapshot);
        assert_eq!(view.packages.selected(), Some(2));
        assert_eq!(messaging_warning(&snapshot), None);
        snapshot.messaging.raid_audit_failed = true;
        assert!(
            messaging_warning(&snapshot)
                .unwrap()
                .starts_with("Raid messages stopped")
        );
        snapshot.messaging.audit_failed = true;
        assert!(
            messaging_warning(&snapshot)
                .unwrap()
                .starts_with("Messaging stopped")
        );
    }
    #[test]
    fn selection_keeps_its_identity_through_insertions_and_removals() {
        let mut snapshot = Snapshot {
            instance: "test".into(),
            permissions: vec![],
            raids: vec![],
            sessions: vec![session("alpha"), session("beta"), session("gamma")],
            messaging: Default::default(),
            scopes: vec![],
        };
        let mut view = View::new();
        view.sync(&snapshot);
        assert_eq!(view.selected_session(&snapshot).unwrap().id, "alpha");
        view.move_selection(1, &snapshot);
        assert_eq!(view.selected_session(&snapshot).unwrap().id, "beta");
        snapshot.sessions.insert(0, session("new"));
        view.sync(&snapshot);
        assert_eq!(view.selected_session(&snapshot).unwrap().id, "beta");
        assert_eq!(view.sessions.selected(), Some(2));
        snapshot.sessions.retain(|s| s.id != "beta");
        view.sync(&snapshot);
        assert!(view.selected_session(&snapshot).is_none());
        assert_eq!(view.sessions.selected(), None);
    }

    use crossterm::event::{KeyEvent, MouseEvent};
    use goblins_jsonrpc as rpc;
    use ratatui::backend::TestBackend;
    use std::{io::Write, os::unix::net::UnixListener, sync::mpsc};

    /// A daemon on a temporary `host.sock` that answers `initialize`, then
    /// every `permissions.decide` the way the daemon does. Each call reaches
    /// `calls` before its reply, so once `View::input` returns, an empty
    /// channel means no decision was sent.
    struct Host {
        client: Client,
        calls: mpsc::Receiver<serde_json::Value>,
        state: PathBuf,
    }
    impl Host {
        fn start() -> Self {
            let state = goblins_unix::temp_directory().unwrap();
            let listener = UnixListener::bind(state.join("host.sock")).unwrap();
            let (sender, calls) = mpsc::channel();
            std::thread::spawn(move || {
                let (mut peer, _) = listener.accept().unwrap();
                let init = rpc::read(&mut peer).unwrap();
                assert_eq!(init["method"], "initialize");
                let fixtures: serde_json::Value =
                    serde_json::from_str(include_str!("../../../libs/api/tests/fixtures.json"))
                        .unwrap();
                peer.write_all(
                    &rpc::encode(&rpc::result(
                        init["id"].clone(),
                        fixtures["host_initialize"].clone(),
                    ))
                    .unwrap(),
                )
                .unwrap();
                // Ends when the client hangs up.
                while let Ok(call) = rpc::read(&mut peer) {
                    let reply = serde_json::json!({
                        "accepted": true,
                        "request": call["params"]["request"],
                        "approved": call["params"]["approved"],
                    });
                    let id = call["id"].clone();
                    sender.send(call).unwrap();
                    peer.write_all(&rpc::encode(&rpc::result(id, reply)).unwrap())
                        .unwrap();
                }
            });
            let client = Client::connect(&state).unwrap();
            Self {
                client,
                calls,
                state,
            }
        }
        /// The one decision sent since the last check, as (session,
        /// request, approval, approved).
        fn decided(&self) -> serde_json::Value {
            let call = self.calls.try_recv().expect("no decision was sent");
            assert_eq!(call["method"], "permissions.decide");
            assert!(self.calls.try_recv().is_err(), "more than one decision");
            call["params"].clone()
        }
        fn nothing_decided(&self) {
            assert!(
                matches!(self.calls.try_recv(), Err(mpsc::TryRecvError::Empty)),
                "a decision was sent"
            );
        }
    }
    impl Drop for Host {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.state);
        }
    }
    fn press(code: KeyCode) -> Event {
        Event::Key(KeyEvent::new(code, KeyModifiers::NONE))
    }
    fn mouse(kind: MouseEventKind, (column, row): (u16, u16)) -> Event {
        Event::Mouse(MouseEvent {
            kind,
            column,
            row,
            modifiers: KeyModifiers::NONE,
        })
    }
    /// Draw the view the way `serve` does and return the screen's rows.
    fn draw(view: &mut View, snapshot: &Snapshot) -> Vec<String> {
        let mut terminal = Terminal::new(TestBackend::new(160, 40)).unwrap();
        terminal.draw(|f| view.draw(f, snapshot)).unwrap();
        let buffer = terminal.backend().buffer();
        (0..buffer.area.height)
            .map(|y| {
                (0..buffer.area.width)
                    .map(|x| buffer[(x, y)].symbol())
                    .collect()
            })
            .collect()
    }
    fn shows(screen: &[String], text: &str) -> bool {
        screen.iter().any(|row| row.contains(text))
    }
    /// The (column, row) where `text` starts on the screen.
    fn locate(screen: &[String], text: &str) -> (u16, u16) {
        screen
            .iter()
            .enumerate()
            .find_map(|(y, row)| {
                row.find(text)
                    .map(|i| (row[..i].chars().count() as u16, y as u16))
            })
            .unwrap_or_else(|| panic!("{text:?} not on screen:\n{}", screen.join("\n")))
    }
    /// A package request as the daemon records it for `session`, whose agent
    /// name is the session's.
    fn request(id: &str, session: &str, package: &str) -> PermissionRecord {
        serde_json::from_value(serde_json::json!({
            "kind": "package", "id": id, "session": session, "agent_name": session,
            "approval": format!("{id}-approval"), "package": package, "reason": "test",
            "state": "pending", "approved": null,
            "preview": {"in_store": false, "download": null, "build_required": true},
            "message": null, "created_at": 0,
        }))
        .unwrap()
    }
    fn snapshot(sessions: Vec<SessionRecord>, permissions: Vec<PermissionRecord>) -> Snapshot {
        Snapshot {
            instance: "fixture-instance".into(),
            permissions,
            raids: vec![],
            sessions,
            messaging: Default::default(),
            scopes: vec![],
        }
    }
    /// Two goblins with a pending request each, as `test_tui.py` set up.
    fn two_requests() -> Snapshot {
        snapshot(
            vec![session("zoggit"), session("snikk")],
            vec![
                request("ra", "zoggit", "hello"),
                request("rb", "snikk", "tree"),
            ],
        )
    }
    fn decision(request: &str, session: &str, approved: bool) -> serde_json::Value {
        serde_json::json!({
            "session": session, "request": request,
            "approval": format!("{request}-approval"), "approved": approved,
        })
    }
    fn settle(snapshot: &mut Snapshot, id: &str, state: &str, approved: bool) {
        let p = snapshot
            .permissions
            .iter_mut()
            .find(|p| p.id == id)
            .unwrap();
        p.state = state.into();
        p.approved = Some(approved);
    }
    /// A raid as the daemon reports it: `chief` owns it and ran `kid`;
    /// `other` is unrelated and listed between them.
    fn raid_snapshot() -> Snapshot {
        let raid = serde_json::json!({"id": "raid-1", "name": "crew", "role": null,
            "owner": "chief", "paused": false});
        let mut chief = session("chief");
        chief.raid = Some(serde_json::from_value(raid.clone()).unwrap());
        let mut kid = session("kid");
        kid.raid = Some(serde_json::from_value(raid).unwrap());
        kid.created_by = Some(
            serde_json::from_value(serde_json::json!({"id": "chief", "agent_name": "chief"}))
                .unwrap(),
        );
        let member = |id: &str, owner: bool| {
            serde_json::json!({"id": id, "agent_name": id, "name": "shell", "role": null,
                "state": "running", "owner": owner,
                "created_by": if owner { serde_json::Value::Null } else { "chief".into() },
                "options": {}})
        };
        let mut s = snapshot(vec![chief, session("other"), kid], vec![]);
        s.raids = vec![
            serde_json::from_value(serde_json::json!({"id": "raid-1", "name": "crew",
                "owner": "chief", "former_owner": null, "paused": false, "generation": 1,
                "members": [member("chief", true), member("kid", false)]}))
            .unwrap(),
        ];
        s
    }

    #[test]
    fn popup_is_laid_out_beneath_both_lists_and_shows_the_request() {
        let mut view = View::new();
        let empty = draw(&mut view, &snapshot(vec![session("zoggit")], vec![]));
        assert!(shows(&empty, "zoggit (shell)"));
        assert!(!shows(&empty, "Permission request"));
        let mut view = View::new();
        let screen = draw(&mut view, &two_requests());
        let (_, sandboxes) = locate(&screen, "Sandboxes [focused]");
        let (_, sessions) = locate(&screen, "snikk (shell)");
        let (_, requests) = locate(&screen, " Requests ");
        let (_, listed) = locate(&screen, "tree");
        let (_, popup) = locate(&screen, "Permission request");
        assert!(sandboxes < sessions && sessions < requests);
        assert!(requests < listed && listed < popup, "{}", screen.join("\n"));
        for text in [
            "Sandbox: zoggit",
            "Package: hello",
            "Reason: test",
            "[ No ]",
            "[ Yes ]",
        ] {
            let (_, row) = locate(&screen, text);
            assert!(row > popup, "{text:?} is not inside the popup");
        }
    }
    #[test]
    fn tab_focuses_requests_and_up_down_change_the_shown_request() {
        let mut host = Host::start();
        let snapshot = two_requests();
        let mut view = View::new();
        draw(&mut view, &snapshot);
        assert!(view.input(press(KeyCode::Tab), &snapshot, &mut host.client));
        assert!(shows(&draw(&mut view, &snapshot), "Requests [focused]"));
        view.input(press(KeyCode::Down), &snapshot, &mut host.client);
        assert!(shows(&draw(&mut view, &snapshot), "Package: tree"));
        view.input(press(KeyCode::Up), &snapshot, &mut host.client);
        assert!(shows(&draw(&mut view, &snapshot), "Package: hello"));
        host.nothing_decided();
    }
    #[test]
    fn bracketed_paste_never_decides() {
        let mut host = Host::start();
        let snapshot = two_requests();
        let mut view = View::new();
        draw(&mut view, &snapshot);
        view.input(press(KeyCode::Tab), &snapshot, &mut host.client);
        draw(&mut view, &snapshot);
        assert!(view.input(Event::Paste("y\r".into()), &snapshot, &mut host.client));
        host.nothing_decided();
        let screen = draw(&mut view, &snapshot);
        assert!(shows(&screen, "Package: hello") && shows(&screen, "Status: pending"));
    }
    #[test]
    fn esc_hides_the_popup_and_enter_reopens_it_without_deciding() {
        let mut host = Host::start();
        let snapshot = two_requests();
        let mut view = View::new();
        draw(&mut view, &snapshot);
        view.input(press(KeyCode::Tab), &snapshot, &mut host.client);
        draw(&mut view, &snapshot);
        view.input(press(KeyCode::Esc), &snapshot, &mut host.client);
        assert!(!shows(&draw(&mut view, &snapshot), "Permission request"));
        // A hidden popup cannot receive an approval.
        view.input(press(KeyCode::Char('y')), &snapshot, &mut host.client);
        host.nothing_decided();
        view.input(press(KeyCode::Enter), &snapshot, &mut host.client);
        host.nothing_decided();
        let screen = draw(&mut view, &snapshot);
        assert!(shows(&screen, "Permission request") && shows(&screen, "Package: hello"));
    }
    #[test]
    fn enter_denies_by_default_and_right_enter_or_y_approve_the_shown_request() {
        let mut host = Host::start();
        let mut snapshot = two_requests();
        let mut view = View::new();
        draw(&mut view, &snapshot);
        view.input(press(KeyCode::Tab), &snapshot, &mut host.client);
        draw(&mut view, &snapshot);
        // The default button is No.
        view.input(press(KeyCode::Enter), &snapshot, &mut host.client);
        assert_eq!(host.decided(), decision("ra", "zoggit", false));
        settle(&mut snapshot, "ra", "denied", false);
        let screen = draw(&mut view, &snapshot);
        assert!(shows(&screen, "denied") && !shows(&screen, "Permission request"));
        view.input(press(KeyCode::Down), &snapshot, &mut host.client);
        assert!(shows(&draw(&mut view, &snapshot), "Package: tree"));
        view.input(press(KeyCode::Right), &snapshot, &mut host.client);
        view.input(press(KeyCode::Enter), &snapshot, &mut host.client);
        assert_eq!(host.decided(), decision("rb", "snikk", true));
        settle(&mut snapshot, "rb", "ready", true);
        let screen = draw(&mut view, &snapshot);
        assert!(shows(&screen, "ready") && !shows(&screen, "Permission request"));
        snapshot.permissions.push(request("rc", "zoggit", "hello"));
        draw(&mut view, &snapshot);
        view.input(press(KeyCode::Down), &snapshot, &mut host.client);
        let screen = draw(&mut view, &snapshot);
        assert!(shows(&screen, "Package: hello") && shows(&screen, "Status: pending"));
        view.input(press(KeyCode::Up), &snapshot, &mut host.client);
        let screen = draw(&mut view, &snapshot);
        assert!(shows(&screen, "Package: tree") && shows(&screen, "Status: ready"));
        view.input(press(KeyCode::Down), &snapshot, &mut host.client);
        draw(&mut view, &snapshot);
        view.input(press(KeyCode::Char('y')), &snapshot, &mut host.client);
        assert_eq!(host.decided(), decision("rc", "zoggit", true));
        view.input(press(KeyCode::Tab), &snapshot, &mut host.client);
        assert!(shows(&draw(&mut view, &snapshot), "Sandboxes [focused]"));
    }
    #[test]
    fn queued_keys_cannot_approve_an_unseen_replacement_request() {
        let mut host = Host::start();
        let mut snapshot = snapshot(
            vec![session("zoggit")],
            vec![request("ra", "zoggit", "hello")],
        );
        let mut view = View::new();
        draw(&mut view, &snapshot);
        view.input(press(KeyCode::Tab), &snapshot, &mut host.client);
        draw(&mut view, &snapshot);
        snapshot.permissions[0].state = "withdrawn".into();
        snapshot.permissions.push(request("rb", "zoggit", "tree"));
        // An input queued for the old display still names the old request.
        // The controller, whose identity checks are separate tests, rejects it.
        view.input(press(KeyCode::Char('y')), &snapshot, &mut host.client);
        assert_eq!(host.decided(), decision("ra", "zoggit", true));
        draw(&mut view, &snapshot);
        view.input(press(KeyCode::Char('y')), &snapshot, &mut host.client);
        host.nothing_decided();
        // Down + y in the same batch has not presented the new request yet.
        view.input(press(KeyCode::Down), &snapshot, &mut host.client);
        view.input(press(KeyCode::Char('y')), &snapshot, &mut host.client);
        host.nothing_decided();
        assert!(shows(&draw(&mut view, &snapshot), "Package: tree"));
        view.input(press(KeyCode::Char('y')), &snapshot, &mut host.client);
        assert_eq!(host.decided(), decision("rb", "zoggit", true));
    }

    #[test]
    fn a_mouse_press_does_not_carry_over_to_a_replacement_request() {
        let mut host = Host::start();
        let mut snapshot = snapshot(
            vec![session("zoggit")],
            vec![request("ra", "zoggit", "hello")],
        );
        let mut view = View::new();
        let yes = locate(&draw(&mut view, &snapshot), "[ Yes ]");
        view.input(
            mouse(MouseEventKind::Down(MouseButton::Left), yes),
            &snapshot,
            &mut host.client,
        );
        // The pressed request is withdrawn and a new one arrives.
        snapshot.permissions[0].state = "withdrawn".into();
        snapshot.permissions.push(request("rb", "zoggit", "tree"));
        let screen = draw(&mut view, &snapshot);
        assert!(shows(&screen, "Status: withdrawn") && shows(&screen, "tree"));
        view.input(
            mouse(MouseEventKind::Up(MouseButton::Left), yes),
            &snapshot,
            &mut host.client,
        );
        host.nothing_decided();
    }
    #[test]
    fn a_mouse_release_does_not_complete_a_press_on_another_request() {
        // The selection moves between press and release, to a pending request
        // whose [ Yes ] is drawn in the same place.
        let mut host = Host::start();
        let snapshot = two_requests();
        let mut view = View::new();
        draw(&mut view, &snapshot);
        view.input(press(KeyCode::Tab), &snapshot, &mut host.client);
        let yes = locate(&draw(&mut view, &snapshot), "[ Yes ]");
        view.input(
            mouse(MouseEventKind::Down(MouseButton::Left), yes),
            &snapshot,
            &mut host.client,
        );
        view.input(press(KeyCode::Down), &snapshot, &mut host.client);
        let screen = draw(&mut view, &snapshot);
        assert!(shows(&screen, "Package: tree"));
        assert_eq!(locate(&screen, "[ Yes ]"), yes);
        view.input(
            mouse(MouseEventKind::Up(MouseButton::Left), yes),
            &snapshot,
            &mut host.client,
        );
        host.nothing_decided();
    }
    #[test]
    fn clicking_no_denies_the_shown_pending_request() {
        let mut host = Host::start();
        let snapshot = two_requests();
        let mut view = View::new();
        draw(&mut view, &snapshot);
        view.input(press(KeyCode::Tab), &snapshot, &mut host.client);
        view.input(press(KeyCode::Down), &snapshot, &mut host.client);
        let screen = draw(&mut view, &snapshot);
        assert!(shows(&screen, "Package: tree"));
        let no = locate(&screen, "[ No ]");
        view.input(
            mouse(MouseEventKind::Down(MouseButton::Left), no),
            &snapshot,
            &mut host.client,
        );
        host.nothing_decided();
        view.input(
            mouse(MouseEventKind::Up(MouseButton::Left), no),
            &snapshot,
            &mut host.client,
        );
        assert_eq!(host.decided(), decision("rb", "snikk", false));
    }
    #[test]
    fn sessions_are_a_flat_list_in_snapshot_order() {
        let snapshot = raid_snapshot();
        let screen = draw(&mut View::new(), &snapshot);
        assert!(shows(&screen, "host"));
        let rows: Vec<u16> = ["chief", "other", "kid"]
            .iter()
            .map(|n| locate(&screen, &format!("{n} (shell)")).1)
            .collect();
        // One row each, in snapshot order: the member is not under its owner.
        assert_eq!(rows, [rows[0], rows[0] + 1, rows[0] + 2]);
        for mark in ["├─ ", "└─ ", "[-]", "[+]"] {
            assert!(!shows(&screen, mark), "{mark:?} shown");
        }
    }
    #[test]
    fn a_running_goblin_without_an_identity_keeps_its_row() {
        let mut snapshot = raid_snapshot();
        snapshot.sessions[1].state = "running".into();
        snapshot.sessions[1].identity = None;
        let screen = draw(&mut View::new(), &snapshot);
        let (_, row) = locate(&screen, "other (shell)");
        assert!(screen[row as usize].contains("running"));
    }
    #[test]
    fn enter_opens_the_selected_row_and_backspace_left_right_keep_the_list() {
        let mut host = Host::start();
        let snapshot = raid_snapshot();
        let mut view = View::new();
        draw(&mut view, &snapshot);
        view.input(press(KeyCode::Down), &snapshot, &mut host.client);
        view.input(press(KeyCode::Enter), &snapshot, &mut host.client);
        assert!(shows(
            &draw(&mut view, &snapshot),
            "Packages [focused] · other (shell)"
        ));
        view.input(press(KeyCode::Backspace), &snapshot, &mut host.client);
        // Left and Right fold nothing and keep the selection.
        view.input(press(KeyCode::Left), &snapshot, &mut host.client);
        view.input(press(KeyCode::Right), &snapshot, &mut host.client);
        let screen = draw(&mut view, &snapshot);
        assert!(shows(&screen, "Sandboxes [focused]"));
        for n in ["chief", "other", "kid"] {
            assert!(shows(&screen, &format!("{n} (shell)")));
        }
        assert_eq!(view.sessions.selected(), Some(1));
        view.input(press(KeyCode::Enter), &snapshot, &mut host.client);
        assert!(shows(
            &draw(&mut view, &snapshot),
            "Packages [focused] · other (shell)"
        ));
        host.nothing_decided();
    }
    #[test]
    fn a_member_request_is_labelled_by_its_agent_name() {
        let mut snapshot = raid_snapshot();
        snapshot.permissions.push(request("rk", "kid", "hello"));
        assert_eq!(request_label(&snapshot, &snapshot.permissions[0]), "kid");
        let screen = draw(&mut View::new(), &snapshot);
        assert!(shows(&screen, "Sandbox: kid"));
        assert!(!shows(&screen, "chief/kid"));
    }
    #[test]
    fn a_stopped_session_keeps_its_row_and_the_selection() {
        let mut host = Host::start();
        let mut snapshot = raid_snapshot();
        let mut view = View::new();
        draw(&mut view, &snapshot);
        view.input(press(KeyCode::Down), &snapshot, &mut host.client);
        view.input(press(KeyCode::Down), &snapshot, &mut host.client);
        draw(&mut view, &snapshot);
        let kid = snapshot
            .sessions
            .iter_mut()
            .find(|s| s.id == "kid")
            .unwrap();
        kid.state = "stopped".into();
        kid.identity = None;
        let screen = draw(&mut view, &snapshot);
        let (_, row) = locate(&screen, "kid (shell)");
        assert!(screen[row as usize].contains("stopped"));
        view.input(press(KeyCode::Enter), &snapshot, &mut host.client);
        assert!(shows(
            &draw(&mut view, &snapshot),
            "Packages [focused] · kid (shell)"
        ));
    }
    #[test]
    fn each_row_shows_the_goblins_activity_and_why_it_is_unknown() {
        let mut host = Host::start();
        let mut busy = session("busy");
        busy.agent_state = goblins_protocol::AgentState::Working;
        let mut silent = session("silent");
        silent.activity_problem = Some(contract::ActivityProblem {
            code: contract::ActivityProblemCode::ReporterSilent,
            message: "no activity report for 30 s".into(),
        });
        let snapshot = snapshot(vec![busy, silent], vec![]);
        let mut view = View::new();
        let screen = draw(&mut view, &snapshot);
        assert!(shows(&screen, "Activity"));
        let (_, row) = locate(&screen, "busy (shell)");
        assert!(screen[row as usize].contains("working"));
        let (_, row) = locate(&screen, "silent (shell)");
        assert!(screen[row as usize].contains("unknown ⚠ reporter-silent"));
        view.input(press(KeyCode::Down), &snapshot, &mut host.client);
        view.input(press(KeyCode::Enter), &snapshot, &mut host.client);
        assert!(shows(
            &draw(&mut view, &snapshot),
            "silent (shell) · ⚠ activity unknown: no activity report for 30 s"
        ));
        host.nothing_decided();
    }
    #[test]
    fn a_failed_request_shows_the_host_diagnostic_once_its_popup_closed() {
        let mut host = Host::start();
        let mut snapshot = snapshot(
            vec![session("zoggit")],
            vec![request("ra", "zoggit", "goblinsMissingPackageForTest")],
        );
        let mut view = View::new();
        assert!(shows(
            &draw(&mut view, &snapshot),
            "Package: goblinsMissingPackageForTest"
        ));
        // Decided elsewhere: the popup of the selected request closes.
        let message = "cannot resolve package 'goblinsMissingPackageForTest' from pinned nixpkgs: attribute missing";
        settle(&mut snapshot, "ra", "failed", true);
        snapshot.permissions[0].message = Some(message.into());
        let screen = draw(&mut view, &snapshot);
        assert!(shows(&screen, "failed") && !shows(&screen, "Permission request"));
        view.input(press(KeyCode::Tab), &snapshot, &mut host.client);
        view.input(press(KeyCode::Enter), &snapshot, &mut host.client);
        let screen = draw(&mut view, &snapshot);
        assert!(
            shows(&screen, &format!("Status: failed · {message}")),
            "{}",
            screen.join("\n")
        );
        assert!(!shows(&screen, "see request details"));
        host.nothing_decided();
    }
}
