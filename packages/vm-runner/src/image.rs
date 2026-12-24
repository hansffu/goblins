//! The image contract, described in docs/guides/BOX-IMAGES.org: what is checked
//! on the host before a box boots, and in the box right after.

use serde_json::Value;
use std::path::Path;

/// Runs in the box as root, and names every part of the contract that is missing.
pub const GUEST_CHECK: &str = include_str!("check-image.sh");

fn read(path: &Path) -> Result<Value, String> {
    let text = std::fs::read(path).map_err(|e| format!("cannot read {}: {e}", path.display()))?;
    serde_json::from_slice(&text).map_err(|e| format!("cannot parse {}: {e}", path.display()))
}

/// Checks that the directory is an OCI layout with one image for this platform.
pub fn check_layout(image: &Path) -> Result<(), String> {
    let explain = |problem: String| {
        format!(
            "{} is not an image Goblins can boot: {problem}. It must be an OCI layout \
             directory with one image for linux/amd64",
            image.display()
        )
    };
    let blob = |descriptor: &Value| {
        let digest = descriptor["digest"].as_str().unwrap_or_default();
        read(&image.join("blobs").join(digest.replace(':', "/"))).map_err(explain)
    };
    read(&image.join("oci-layout")).map_err(explain)?;
    let index = read(&image.join("index.json")).map_err(explain)?;
    let [descriptor] = index["manifests"].as_array().map_or(&[][..], Vec::as_slice) else {
        return Err(explain("index.json does not name exactly one image".into()));
    };
    let manifest = blob(descriptor)?;
    if manifest.get("manifests").is_some() {
        return Err(explain("it holds images for several platforms".into()));
    }
    let config = blob(&manifest["config"])?;
    match (config["os"].as_str(), config["architecture"].as_str()) {
        (Some("linux"), Some("amd64")) => Ok(()),
        (os, architecture) => Err(explain(format!(
            "it is for {}/{}",
            os.unwrap_or("unknown"),
            architecture.unwrap_or("unknown")
        ))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use std::fs;

    fn layout(name: &str, manifests: Value, architecture: &str) -> std::path::PathBuf {
        let dir = std::env::temp_dir().join(format!("vm-runner-{name}-{}", std::process::id()));
        fs::create_dir_all(dir.join("blobs/sha256")).unwrap();
        for (path, value) in [
            ("oci-layout", json!({ "imageLayoutVersion": "1.0.0" })),
            ("index.json", json!({ "manifests": manifests })),
            (
                "blobs/sha256/one",
                json!({ "config": { "digest": "sha256:config" } }),
            ),
            ("blobs/sha256/many", json!({ "manifests": [] })),
            (
                "blobs/sha256/config",
                json!({ "os": "linux", "architecture": architecture }),
            ),
        ] {
            fs::write(dir.join(path), value.to_string()).unwrap();
        }
        dir
    }

    fn problem(name: &str, manifests: Value, architecture: &str) -> String {
        let dir = layout(name, manifests, architecture);
        let result = check_layout(&dir);
        fs::remove_dir_all(dir).unwrap();
        result.err().unwrap_or_default()
    }

    #[test]
    fn one_image_for_this_platform_is_accepted() {
        let one = json!([{ "digest": "sha256:one" }]);
        assert_eq!(problem("good", one.clone(), "amd64"), "");
        assert!(problem("arm", one, "arm64").contains("it is for linux/arm64"));
    }

    #[test]
    fn other_layouts_are_explained() {
        let two = json!([{ "digest": "sha256:one" }, { "digest": "sha256:one" }]);
        assert!(problem("two", two, "amd64").contains("exactly one image"));
        let many = json!([{ "digest": "sha256:many" }]);
        assert!(problem("many", many, "amd64").contains("several platforms"));
        assert!(
            check_layout(Path::new("/nonexistent"))
                .unwrap_err()
                .contains("oci-layout")
        );
    }
}
