use crate::json::Json;
use std::path::Path;
use std::process::Command;

pub fn metadata(dir: &Path, manifest: &Path) -> Option<Json> {
    let args = [
        "metadata",
        "--no-deps",
        "--format-version",
        "1",
        "--offline",
        "--manifest-path",
    ];
    let out = Command::new("cargo")
        .args(args)
        .arg(manifest)
        .current_dir(dir)
        .output()
        .ok()?;
    out.status
        .success()
        .then(|| Json::parse(&String::from_utf8_lossy(&out.stdout)))
        .flatten()
}
