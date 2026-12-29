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
            })
        }
    }
    result
}
pub fn update(controls: &mut Vec<Control>, data: &Value) {
    if let Some(options) = data["configOptions"].as_array() {
        controls.retain(|c| c.id.starts_with("legacy/"));
        for o in options {
            let Some(id) = o["id"].as_str() else { continue };
            let options = if o["type"] == "boolean" {
                ["true", "false"]
                    .map(|s| Choice {
                        id: s.into(),
                        label: s.into(),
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
                    })
                })
                .collect();
            controls.retain(|c| c.id != format!("legacy/{name}"));
            controls.push(Control {
                id: format!("legacy/{name}"),
                label: name.into(),
                value: data[key][current].as_str().unwrap_or_default().into(),
                options,
            });
        }
    }
    if let Some(mode) = data["currentModeId"].as_str()
        && let Some(c) = controls.iter_mut().find(|c| c.id.ends_with("mode"))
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
