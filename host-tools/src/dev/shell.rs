use crate::workshop::Workshop;
use std::env;
use std::fs;
use std::os::unix::process::CommandExt;
use std::path::Path;
use std::process::Command;

const CONTAIN: &str = ". \"$SILICA_TOOLS/lib/common.sh\"; SILICA_CONTAINED=1 exec \"$0\" \"$@\"";
const LIB: &str = ". \"$SILICA_TOOLS/lib/common.sh\"; . \"$SILICA_TOOLS/lib/build.sh\"";

fn bash(workshop: &Workshop, tool: &str, script: &str) -> Command {
    let mut bash = Command::new("bash");
    bash.args(["-c", script])
        .arg(workshop.os.join("tools").join(format!("{tool}.sh")))
        .env("SILICA_WS", &workshop.root);
    bash
}

pub fn contain(workshop: &Workshop, tool: &str, args: &[String]) -> Result<(), String> {
    if env::var_os("SILICA_CONTAINED").is_some_and(|v| !v.is_empty()) {
        return Ok(());
    }
    let failed = bash(workshop, tool, CONTAIN).args(args).exec();
    Err(format!("cannot run bash: {failed}"))
}

pub fn with(workshop: &Workshop, tool: &str, script: &str) -> Command {
    bash(workshop, tool, &format!("{LIB}; {script}"))
}

pub fn call(workshop: &Workshop, tool: &str, first: &str) -> Command {
    with(workshop, tool, &format!("{first} \"$@\""))
}

pub fn first_error(log: &Path, longest: usize) -> String {
    let text = fs::read(log).unwrap_or_default();
    let text = String::from_utf8_lossy(&text);
    let named = |l: &&str| l.starts_with("error") || l.starts_with("ERROR");
    let line = text.lines().find(named).or_else(|| text.lines().last());
    line.unwrap_or_default().chars().take(longest).collect()
}
