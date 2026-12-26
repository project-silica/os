use crate::qemu::dying;
use crate::runs::Run;
use crate::shell;
use crate::workshop::Workshop;
use devtools::Stop;
use devtools::files::{entries, name};
use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

const LISTENING: &str = "remote: listening on port 22 ";
const KEY: &str = "this machine's key is ";

pub struct Builds {
    pub tool: &'static str,
    pub workshop: Workshop,
    pub run: Run,
}

impl Builds {
    pub fn log(&self, part: &str) -> PathBuf {
        self.run.join(format!("build.log{part}"))
    }

    pub fn serial(&self) -> PathBuf {
        self.run.join("serial.log")
    }

    pub fn ask(&self, function: &str, args: &[&str], files: &str) -> Result<String, String> {
        let mut call = shell::call(&self.workshop, self.tool, function);
        call.args(args)
            .env("RUN", &*self.run)
            .env("SILICA_RUN", &*self.run)
            .stderr(Stdio::inherit());
        if !files.is_empty() {
            call.env("SYSTEM_FILES", files);
        }
        let answer = call.output().map_err(|e| format!("cannot run bash: {e}"))?;
        let said = String::from_utf8_lossy(&answer.stdout).trim_end().to_string();
        if answer.status.success() { Ok(said) } else { Err(said) }
    }

    pub fn image(&self, builder: &str, args: [&str; 3], what: &str, files: &str) -> Result<PathBuf, Stop> {
        let log = self.log("").display().to_string();
        let [arch, cmdline, root] = args;
        self.ask(builder, &[arch, &log, cmdline, root], files)
            .map(PathBuf::from)
            .map_err(|_| {
                for file in entries(&self.run).iter().filter(|f| name(f).starts_with("build.log")) {
                    let text = String::from_utf8_lossy(&fs::read(file).unwrap_or_default()).into_owned();
                    complaints(&text).iter().for_each(|line| println!("{line}"));
                }
                Stop::Because(format!("{what} build failed (logs: {log}*)"))
            })
    }

    pub fn host_tool(&self, tool: &str) -> Result<PathBuf, Stop> {
        let log = self.log(&format!(".{tool}")).display().to_string();
        let built = self.ask("host_tool", &[tool, &log], "");
        built
            .map(PathBuf::from)
            .map_err(|_| Stop::Because(format!("{tool} did not build (log: {log})")))
    }

    pub fn ports(&self, count: &str) -> Result<u16, Stop> {
        let port = self.ask("host_ports", &[count], "").ok().and_then(|p| p.parse().ok());
        port.ok_or(Stop::Because("no free host port".into()))
    }

    pub fn qemu(&self, arch: &str, image: &Path) -> Command {
        let mut qemu = dying("TERM", self.workshop.os.join("tools/qemu.sh"));
        qemu.args(["--arch", arch, "--image"]).arg(image);
        qemu.arg("--serial").arg(self.serial());
        qemu
    }
}

fn complaints(log: &str) -> Vec<&str> {
    let mut left = 0;
    let shown = |line: &&str| {
        if line.starts_with("error") || line.starts_with("warning") {
            left = 13;
        }
        let show = left > 0;
        left -= i32::from(show);
        show
    };
    log.lines().filter(shown).take(80).collect()
}

pub fn machine_key(serial: &str) -> Option<String> {
    let lines = serial.lines().map(|l| l.trim_end_matches('\r'));
    let told = lines.filter(|l| l.starts_with(LISTENING));
    let mut keys = told.filter_map(|l| l.rsplit_once(KEY).map(|(_, key)| key));
    let key = |k: &&str| k.len() == 64 && k.bytes().all(|b| matches!(b, b'0'..=b'9' | b'a'..=b'f'));
    keys.find(key).map(String::from)
}

#[cfg(test)]
mod tests {
    use super::{complaints, machine_key};

    #[test]
    fn a_complaint_is_shown_with_the_twelve_lines_after_it() {
        let log = format!("before\nerror: one\n{}end\n", "more\n".repeat(11));
        assert_eq!(complaints(&log).len(), 13);
        assert_eq!(complaints(&format!("{log}later\n")).len(), 13);
        assert!(complaints("fine\n").is_empty());
        assert_eq!(complaints(&"warning: x\n".repeat(100)).len(), 80);
    }

    #[test]
    fn the_machines_key_is_read_only_from_its_own_line() {
        let key = "ab".repeat(32);
        let line = format!("remote: listening on port 22 (x), this machine's key is {key}\r\n");
        assert_eq!(machine_key(&line), Some(key.clone()));
        assert_eq!(machine_key(&format!("app: {line}")), None);
        assert_eq!(machine_key(&line.replace(&key, &key[1..])), None);
    }
}
