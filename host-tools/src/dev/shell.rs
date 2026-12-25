use crate::workshop::Workshop;
use std::env;
use std::os::unix::process::CommandExt;
use std::process::Command;

const CONTAIN: &str = ". \"$SILICA_TOOLS/lib/common.sh\"; SILICA_CONTAINED=1 exec \"$0\" \"$@\"";
const CALL: &str = ". \"$SILICA_TOOLS/lib/common.sh\"; . \"$SILICA_TOOLS/lib/build.sh\"; \"$@\"";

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

pub fn call(workshop: &Workshop, tool: &str, function: &str) -> Command {
    let mut call = bash(workshop, tool, CALL);
    call.arg(function);
    call
}
