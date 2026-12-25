use std::path::Path;
use std::process::{Command, Output, Stdio};

fn answer(out: std::io::Result<Output>) -> Option<String> {
    let out = out.ok()?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).trim_end_matches('\n').to_string())
}

pub fn ask(dir: &Path, program: &str, args: &[&str]) -> Option<String> {
    answer(Command::new(program).args(args).current_dir(dir).output())
}

pub fn quiet(dir: &Path, args: &[&str]) -> Option<String> {
    ask(dir, "git", args)
}

pub fn git(dir: &Path, args: &[&str]) -> Option<String> {
    let mut git = Command::new("git");
    git.args(args).current_dir(dir).stderr(Stdio::inherit());
    answer(git.output())
}
