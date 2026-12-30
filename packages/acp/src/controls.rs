use crate::viewer::{Choice, Control};
use serde_json::{Value, json};

pub fn launch(args: &[String]) -> Vec<(String, String)> {
    let mut model = None;
    let mut effort = None;
    let mut iter = args.iter();
    while let Some(flag) = iter.next() {
        let (key, value) = flag
            .split_once('=')
            .map_or((flag.as_str(), None), |(k, v)| (k, Some(v)));
        let mut next = || value.or_else(|| iter.next().map(String::as_str));
        match key {
            "-m" | "--model" => model = next(),
            "--effort" => effort = next(),
            "-c" | "--config" => {
                if let Some((name, v)) = next().and_then(|s| s.split_once('=')) {
                    let v = v.trim().trim_matches(['\'', '"']);
                    match name.trim() {
                        "model" => model = Some(v),
                        "model_reasoning_effort" => effort = Some(v),
                        _ => {}
                    }
                }
            }
            _ => {}
        }
    }
    [("model", model), ("effort", effort)]
        .into_iter()
        .filter_map(|(k, v)| Some((k.into(), v?.into())))
        .collect()
}
fn choices(options: &Value) -> Vec<Choice> {
    let mut result = vec![];
    for option in options.as_array().into_iter().flatten() {
        if option["options"].is_array() {
            result.extend(choices(&option["options"]))
        } else if let Some(id) = option["value"].as_str() {
            result.push(Choice {
                id: id.into(),
                label: option["name"].as_str().unwrap_or(id).into(),
                kind: None,
            })
        }
    }
    result
}
impl crate::Client {
    pub(super) fn update_controls(&mut self, data: &Value) {
        update(&mut self.state.controls, data, self.claude, self.bypass);
    }
}

fn update(controls: &mut Vec<Control>, data: &Value, claude: bool, bypass: bool) {
    if let Some(options) = data["configOptions"].as_array() {
        controls.retain(|c| c.id.starts_with("legacy/"));
        for o in options {
            let Some(id) = o["id"].as_str() else { continue };
            let options = if o["type"] == "boolean" {
                ["true", "false"]
                    .map(|s| Choice {
                        id: s.into(),
                        label: s.into(),
                        kind: None,
                    })
                    .into()
            } else {
                choices(&o["options"])
            };
            let value = &o["currentValue"];
            controls.push(Control {
                id: id.into(),
                label: o["name"].as_str().unwrap_or(id).into(),
                value: value
                    .as_str()
                    .map(str::to_owned)
                    .unwrap_or_else(|| value.to_string()),
                options,
                category: o["category"].as_str().map(str::to_owned),
            });
        }
    }
    for (key, list, current, id, name) in [
        ("modes", "availableModes", "currentModeId", "id", "mode"),
        (
            "models",
            "availableModels",
            "currentModelId",
            "modelId",
            "model",
        ),
    ] {
        if let Some(opts) = data[key][list].as_array()
            && !controls.iter().any(|c| c.id == name)
        {
            let options = opts
                .iter()
                .filter_map(|o| {
                    let id = o[id].as_str()?;
                    Some(Choice {
                        id: id.into(),
                        label: o["name"].as_str().unwrap_or(id).into(),
                        kind: None,
                    })
                })
                .collect();
            controls.retain(|c| c.id != format!("legacy/{name}"));
            controls.push(Control {
                id: format!("legacy/{name}"),
                label: name.into(),
                value: data[key][current].as_str().unwrap_or_default().into(),
                options,
                category: Some(name.into()),
            });
        }
    }
    // Both configure and legacy set_mode validate against these choices.
    // Codex's other presets replace the launcher's sandbox or approval policy.
    if !claude {
        let allowed = if bypass {
            "agent-full-access"
        } else {
            "permission-profile:goblins"
        };
        controls.retain_mut(|c| {
            if matches!(c.id.as_str(), "mode" | "legacy/mode") {
                c.options.retain(|o| o.id == allowed);
                return !c.options.is_empty();
            }
            true
        });
    }
    if let Some(mode) = data["currentModeId"].as_str()
        && let Some(c) = controls.iter_mut().find(|c| {
            if claude {
                c.id.ends_with("mode")
            } else {
                matches!(c.id.as_str(), "mode" | "legacy/mode")
            }
        })
    {
        c.value = mode.into()
    }
}

pub fn request(session: &str, c: &Control, value: &str) -> (&'static str, Value) {
    match c.id.as_str() {
        "legacy/mode" => (
            "session/set_mode",
            json!({"sessionId":session,"modeId":value}),
        ),
        "legacy/model" => (
            "session/set_model",
            json!({"sessionId":session,"modelId":value}),
        ),
        _ => {
            let value = if c.options.len() == 2
                && c.options
                    .iter()
                    .all(|o| matches!(o.id.as_str(), "true" | "false"))
            {
                json!(value == "true")
            } else {
                json!(value)
            };
            (
                "session/set_config_option",
                json!({"sessionId":session,"configId":c.id,"value":value}),
            )
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn codex_mode_stays_with_the_launch_policy_across_config_refreshes() {
        let config = json!({"configOptions":[
            {"id":"collaboration_mode","currentValue":"plan","options":[{"value":"plan"},{"value":"default"}]},
            {"id":"mode","currentValue":"permission-profile:goblins","options":[
                {"group":"sandbox-modes","options":[{"value":"agent"},{"value":"agent-full-access"}]},
                {"group":"permission-profiles","options":[{"value":"permission-profile:goblins"},{"value":"permission-profile:other"}]}
            ]}
        ]});
        let mut controls = vec![];
        update(&mut controls, &config, true, false);
        assert_eq!(controls[1].options.len(), 4);
        for (bypass, expected) in [
            (false, "permission-profile:goblins"),
            (true, "agent-full-access"),
        ] {
            update(&mut controls, &config, false, bypass);
            update(
                &mut controls,
                &json!({"currentModeId":expected}),
                false,
                bypass,
            );
            assert_eq!(controls[0].value, "plan");
            assert_eq!(controls[0].options.len(), 2);
            assert_eq!(controls[1].options.len(), 1);
            assert_eq!(controls[1].options[0].id, expected);
        }
    }

    #[test]
    fn legacy_mode_cannot_restore_a_forbidden_codex_choice() {
        let modes = json!({"modes":{"currentModeId":"agent","availableModes":[
            {"id":"agent"},{"id":"agent-full-access"}
        ]}});
        let mut controls = vec![];
        update(&mut controls, &modes, false, false);
        assert!(controls.is_empty());
        update(&mut controls, &modes, false, true);
        assert_eq!(controls[0].id, "legacy/mode");
        assert_eq!(controls[0].options.len(), 1);
        assert_eq!(controls[0].options[0].id, "agent-full-access");
        update(&mut controls, &modes, true, false);
        assert_eq!(controls[0].options.len(), 2);
    }
}
