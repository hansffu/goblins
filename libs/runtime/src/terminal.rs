//! What the daemon and a goblin's supervisor agree on for terminals the
//! supervisor emulates: limits, the calls made on one, and key encoding.
pub use goblins_protocol::contract::terminal_metadata::{Call, Condition, Source};

/// Terminals per goblin.
pub const MAX_TERMINALS: usize = 16;
/// Waits in progress per goblin.
pub const MAX_WAITS: usize = 16;
/// The most rows or columns a terminal may have.
pub const MAX_SIZE: u16 = 500;
/// A terminal nobody has attached to yet, unless `create` sets a size.
pub const DEFAULT_SIZE: (u16, u16) = (40, 120);
/// Lines of scrollback the emulator keeps.
pub const SCROLLBACK: usize = 5_000;
/// The most `text` a `send` takes, in bytes.
pub const MAX_TEXT: usize = 64 * 1024;
/// The most keys a `send` takes.
pub const MAX_KEYS: usize = 64;
/// Lines `read` returns, and `wait` scans, unless asked otherwise.
pub const DEFAULT_LINES: usize = 100;
/// The most lines either asks for.
pub const MAX_LINES: usize = 5_000;
/// Lines of an exited terminal a `wait` returns, unless asked otherwise.
pub const EXIT_LINES: usize = 50;
/// Milliseconds a `wait` lasts unless asked otherwise.
pub const DEFAULT_TIMEOUT: u64 = 30_000;
/// The most milliseconds a `wait` may last.
pub const MAX_TIMEOUT: u64 = 3_600_000;
/// Text in a result keeps the newest lines up to this many bytes.
pub const TEXT_CAP: usize = 256 * 1024;
/// A matched line is cut to this many bytes.
pub const LINE_CAP: usize = 4 * 1024;
/// The compiled size a `regex` may reach.
const REGEX_LIMIT: usize = 256 * 1024;

pub fn valid_size(rows: u16, cols: u16) -> bool {
    (1..=MAX_SIZE).contains(&rows) && (1..=MAX_SIZE).contains(&cols)
}

/// A name for a terminal: not of the form of an ID.
pub fn valid_name(name: &str) -> bool {
    let bytes = name.as_bytes();
    (1..=32).contains(&bytes.len())
        && bytes[0].is_ascii_lowercase()
        && bytes
            .iter()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || matches!(b, b'_' | b'-'))
        && !is_id(name)
}

/// `t` followed by digits.
pub fn is_id(text: &str) -> bool {
    text.strip_prefix('t')
        .is_some_and(|n| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()))
}

/// Compile a `wait` regex with a size limit, or say why it cannot be used.
pub fn compile(pattern: &str) -> Result<regex::Regex, String> {
    regex::RegexBuilder::new(pattern)
        .size_limit(REGEX_LIMIT)
        .build()
        .map_err(|e| format!("invalid regex: {e}"))
}

/// Check a call's parameters, as the daemon does before it asks the
/// supervisor and the supervisor does before it acts.
pub fn validate(call: &Call) -> Result<(), String> {
    match call {
        Call::Read { lines, .. } => lines_ok(*lines),
        Call::Send { text, keys } => {
            if text.as_ref().is_some_and(|t| t.len() > MAX_TEXT) {
                return Err(format!("text is longer than {MAX_TEXT} bytes"));
            }
            if keys.len() > MAX_KEYS {
                return Err(format!("more than {MAX_KEYS} keys"));
            }
            if text.is_none() && keys.is_empty() {
                return Err("nothing to send".into());
            }
            match keys.iter().find(|key| parse_key(key).is_none()) {
                Some(key) => Err(format!("unknown key {key:?}")),
                None => Ok(()),
            }
        }
        Call::Wait {
            condition,
            timeout,
            lines,
        } => {
            if *timeout > MAX_TIMEOUT {
                return Err(format!("timeout is longer than {MAX_TIMEOUT} milliseconds"));
            }
            lines_ok(*lines)?;
            match condition {
                Condition::Match(text) if text.is_empty() => Err("match is empty".into()),
                Condition::Regex(pattern) => compile(pattern).map(drop),
                _ => Ok(()),
            }
        }
    }
}

fn lines_ok(lines: Option<usize>) -> Result<(), String> {
    match lines {
        Some(n) if !(1..=MAX_LINES).contains(&n) => Err(format!("lines must be 1 to {MAX_LINES}")),
        _ => Ok(()),
    }
}

/// A key `send` presses, with the modifiers held down.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Key {
    pub ctrl: bool,
    pub alt: bool,
    pub shift: bool,
    pub base: Base,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Base {
    Enter,
    Tab,
    Escape,
    Backspace,
    Up,
    Down,
    Left,
    Right,
    Home,
    End,
    PageUp,
    PageDown,
    Insert,
    Delete,
    /// F1 to F12.
    F(u8),
    /// The key that types this character, which is not a control
    /// character.
    Char(char),
}

/// The key `name` stands for, or None. A name is exactly one character
/// that is not a control character, which is that keystroke as typed (never
/// a paste, and not case folded); or a key's name or one such character
/// after any of `ctrl+`, `alt+` and `shift+`. Names and modifiers ignore
/// case, and so does a letter after a modifier.
pub fn parse_key(name: &str) -> Option<Key> {
    let (mut ctrl, mut alt, mut shift) = (false, false, false);
    let mut rest = name;
    while let Some((modifier, after)) = rest.split_once('+').filter(|(_, after)| !after.is_empty())
    {
        match modifier.to_ascii_lowercase().as_str() {
            "ctrl" => ctrl = true,
            "alt" => alt = true,
            "shift" => shift = true,
            _ => break,
        }
        rest = after;
    }
    let mut characters = rest.chars();
    let base = match (characters.next(), characters.next()) {
        (Some(character), None) if character.is_control() => return None,
        (Some(character), None) if rest.len() < name.len() => {
            Base::Char(character.to_ascii_lowercase())
        }
        (Some(character), None) => Base::Char(character),
        _ => match rest.to_ascii_lowercase().as_str() {
            "enter" => Base::Enter,
            "tab" => Base::Tab,
            "esc" => Base::Escape,
            "backspace" => Base::Backspace,
            "space" => Base::Char(' '),
            "up" => Base::Up,
            "down" => Base::Down,
            "left" => Base::Left,
            "right" => Base::Right,
            "home" => Base::Home,
            "end" => Base::End,
            "pageup" => Base::PageUp,
            "pagedown" => Base::PageDown,
            "insert" => Base::Insert,
            "delete" => Base::Delete,
            other => Base::F((1..=12).find(|n| other == format!("f{n}"))?),
        },
    };
    Some(Key {
        ctrl,
        alt,
        shift,
        base,
    })
}
#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_are_not_ids() {
        for good in ["app", "a", "dev-server", "w_1", "t", "tx1", "t1x"] {
            assert!(valid_name(good), "{good}");
        }
        for bad in ["", "t1", "t42", "1a", "-a", "A", "has space", &"a".repeat(33)] {
            assert!(!valid_name(bad), "{bad}");
        }
        assert!(is_id("t1") && !is_id("t") && !is_id("t1a") && !is_id("app"));
    }

    #[test]
    fn sizes_are_bounded() {
        assert!(valid_size(1, 1) && valid_size(500, 500));
        assert!(!valid_size(0, 80) && !valid_size(24, 0) && !valid_size(501, 80));
        assert!(!valid_size(24, 501));
    }

    fn key(ctrl: bool, alt: bool, shift: bool, base: Base) -> Option<Key> {
        Some(Key {
            ctrl,
            alt,
            shift,
            base,
        })
    }

    #[test]
    fn key_names_take_modifiers() {
        assert_eq!(parse_key("up"), key(false, false, false, Base::Up));
        assert_eq!(parse_key("Home"), key(false, false, false, Base::Home));
        assert_eq!(
            parse_key("space"),
            key(false, false, false, Base::Char(' '))
        );
        assert_eq!(parse_key("f12"), key(false, false, false, Base::F(12)));
        assert_eq!(parse_key("shift+tab"), key(false, false, true, Base::Tab));
        assert_eq!(
            parse_key("ctrl+c"),
            key(true, false, false, Base::Char('c'))
        );
        // A letter after a modifier ignores case, like the names.
        assert_eq!(
            parse_key("ctrl+Z"),
            key(true, false, false, Base::Char('z'))
        );
        assert_eq!(parse_key("AlT+X"), key(false, true, false, Base::Char('x')));
        assert_eq!(parse_key("alt++"), key(false, true, false, Base::Char('+')));
        assert_eq!(
            parse_key("alt+\u{e9}"),
            key(false, true, false, Base::Char('\u{e9}'))
        );
        assert_eq!(
            parse_key("Ctrl+Shift+Left"),
            key(true, false, true, Base::Left)
        );
        assert_eq!(
            parse_key("shift+alt+enter"),
            key(false, true, true, Base::Enter)
        );
        for bad in [
            "f13",
            "f0",
            "f01",
            "f+1",
            "ctrl+ab",
            "alt+",
            "ctrl",
            "ctrl+shift",
            "super+a",
            "a+b",
            "ctrl+\n",
            "nothing",
        ] {
            assert_eq!(parse_key(bad), None, "{bad:?}");
        }
    }

    #[test]
    fn one_printable_character_is_a_plain_keystroke() {
        for character in ['g', 'A', ':', '/', ' ', '1', '$', '+', '\u{e9}'] {
            let name = character.to_string();
            assert_eq!(
                parse_key(&name),
                key(false, false, false, Base::Char(character)),
                "{name:?}"
            );
        }
        // Several characters that are not a key's name stay an error; so does a control character.
        for bad in [
            "gg", "g g", "AA", ":w", "", "\n", "\r", "\t", "\u{1b}", "\u{7f}", "\0",
        ] {
            assert_eq!(parse_key(bad), None, "{bad:?}");
        }
    }

    #[test]
    fn calls_are_checked_before_anything_is_done() {
        let send = |text: Option<&str>, keys: &[&str]| Call::Send {
            text: text.map(Into::into),
            keys: keys.iter().map(|k| k.to_string()).collect(),
        };
        assert!(validate(&send(Some("ls"), &["enter"])).is_ok());
        assert!(validate(&send(None, &["nope"])).is_err());
        assert!(validate(&send(None, &["g", "g", "A", ":", "enter"])).is_ok());
        assert_eq!(
            validate(&send(None, &["gg"])).unwrap_err(),
            r#"unknown key "gg""#
        );
        assert!(validate(&send(Some("ls"), &["enter", "nope"])).is_err());
        assert!(validate(&send(None, &[])).is_err());
        assert!(validate(&send(Some(&"x".repeat(MAX_TEXT + 1)), &[])).is_err());
        assert!(validate(&send(Some(&"x".repeat(MAX_TEXT)), &[])).is_ok());
        assert!(validate(&send(None, &vec!["enter"; MAX_KEYS + 1])).is_err());
        let wait = |condition, timeout, lines| Call::Wait {
            condition,
            timeout,
            lines,
        };
        assert!(validate(&wait(Condition::Exit, MAX_TIMEOUT, Some(5000))).is_ok());
        assert!(validate(&wait(Condition::Exit, MAX_TIMEOUT + 1, None)).is_err());
        assert!(validate(&wait(Condition::Exit, 1, Some(0))).is_err());
        assert!(validate(&wait(Condition::Exit, 1, Some(5001))).is_err());
        assert!(validate(&wait(Condition::Match(String::new()), 1, None)).is_err());
        assert!(validate(&wait(Condition::Regex("^done$".into()), 1, None)).is_ok());
        assert!(validate(&wait(Condition::Regex("(".into()), 1, None)).is_err());
        // A pattern that compiles past the size limit is refused.
        assert!(validate(&wait(Condition::Regex("(a{1000}){1000}".into()), 1, None)).is_err());
    }
}
