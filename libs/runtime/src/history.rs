use serde::{Deserialize, Serialize};

/// A recorded resource a recreate could not restore.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Skipped {
    pub name: String,
    /// One line of at most 256 bytes: whitespace runs become one space,
    /// other control characters are escaped.
    pub reason: String,
}
impl Skipped {
    pub fn new(name: &str, reason: &str) -> Self {
        let text = |s: &str| {
            let mut bounded = String::new();
            let line = s.split_whitespace().collect::<Vec<_>>().join(" ");
            for c in goblins_protocol::plain_text(&line).chars() {
                if bounded.len() + c.len_utf8() > 256 {
                    break;
                }
                bounded.push(c);
            }
            bounded
        };
        Self {
            name: text(name),
            reason: text(reason),
        }
    }
}

/// Configuration and worktree mounts are derived afresh. Never open a
/// recorded path here, even to check whether it still exists.
pub fn skipped_grants(
    previous: &[crate::binds::PathGrant],
    current: &[crate::binds::PathGrant],
) -> Vec<Skipped> {
    let mut skipped = vec![];
    for grant in previous {
        let now = current.iter().find(|g| g.path == grant.path);
        let reason = match now {
            None => "no longer granted by the current configuration or worktree layout",
            Some(g) if g.source_path != grant.source_path => "resolved source changed",
            Some(g) if g.readonly != grant.readonly => "access mode changed",
            Some(g) if grant.sources.iter().any(|s| !g.sources.contains(s)) => {
                "a previous source no longer contributes to this grant"
            }
            _ => continue,
        };
        let item = Skipped::new(&grant.path.to_string_lossy(), reason);
        if !skipped.contains(&item) {
            skipped.push(item);
        }
    }
    skipped
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::binds::*;
    #[test]
    fn compares_remote_grants_without_local_filesystem_access() {
        let grant = PathGrant {
            path: "/remote/alias".into(),
            source_path: "/remote/missing".into(),
            readonly: true,
            sources: vec![PathGrantSource {
                owner: None,
                owner_path: None,
                owner_kind: None,
                original_kind: None,
                kind: PathGrantKind::Configuration,
                extension: None,
            }],
        };
        let previous = [grant.clone(), grant.clone()];
        assert!(skipped_grants(&previous, &previous).is_empty());
        assert_eq!(skipped_grants(&previous, &[]).len(), 1);
        let mut current = grant;
        current.readonly = false;
        assert!(
            skipped_grants(&previous, &[current.clone()])[0]
                .reason
                .contains("mode")
        );
        current.source_path = "/remote/changed".into();
        assert!(
            skipped_grants(&previous, &[current])[0]
                .reason
                .contains("resolved")
        );
    }
}
