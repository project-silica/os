use crate::machine::MONITOR;
use std::fs::File;
use std::io::{ErrorKind, Read, Result, Write};
use std::net::Shutdown;
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixStream;
use std::path::Path;
use std::thread;
use std::time::{Duration, Instant};

pub fn talk(run: &Path, send: impl FnOnce(&mut UnixStream) -> Result<()>, rest: Duration) -> Result<String> {
    let dir = File::open(run)?;
    let mut monitor = UnixStream::connect(format!("/proc/self/fd/{}/{MONITOR}", dir.as_raw_fd()))?;
    monitor.set_write_timeout(Some(rest))?;
    let sent = send(&mut monitor);
    let _ = monitor.shutdown(Shutdown::Write);
    let (end, mut heard, mut part) = (Instant::now() + rest, Vec::new(), [0; 4096]);
    while let Some(left) = end.checked_duration_since(Instant::now()).filter(|l| !l.is_zero()) {
        monitor.set_read_timeout(Some(left))?;
        match monitor.read(&mut part) {
            Ok(0) => break,
            Ok(n) => heard.extend_from_slice(&part[..n]),
            Err(e) if e.kind() == ErrorKind::Interrupted => (),
            Err(_) => break,
        }
    }
    let heard = String::from_utf8_lossy(&heard).into_owned();
    match sent {
        Err(e) if heard.is_empty() => Err(e),
        _ => Ok(heard),
    }
}

pub fn say(run: &Path, command: &str, rest: Duration) -> Result<String> {
    talk(run, |m| writeln!(m, "{command}"), rest)
}

pub fn keys(text: &str) -> Vec<String> {
    let mut keys = Vec::new();
    let mut chars = text.chars().peekable();
    while let Some(c) = chars.next() {
        let key = match c {
            '\\' if chars.peek() == Some(&'n') => {
                chars.next();
                "ret".into()
            }
            'a'..='z' | '0'..='9' => c.to_string(),
            'A'..='Z' => format!("shift-{}", c.to_ascii_lowercase()),
            ' ' => "spc".into(),
            '-' => "minus".into(),
            '.' => "dot".into(),
            '/' => "slash".into(),
            ':' => "shift-semicolon".into(),
            '_' => "shift-minus".into(),
            '@' => "shift-2".into(),
            _ => continue,
        };
        keys.push(key);
    }
    keys
}

pub fn type_in(run: &Path, text: &str) -> Result<String> {
    let send = |monitor: &mut UnixStream| {
        for key in keys(text) {
            writeln!(monitor, "sendkey {key} 10")?;
            thread::sleep(Duration::from_millis(15));
        }
        thread::sleep(Duration::from_millis(100));
        Ok(())
    };
    talk(run, send, Duration::from_secs(1))
}

pub fn examine(run: &Path, amd64: bool) -> Result<String> {
    let sample = if amd64 { "p/x $pc" } else { "info registers" };
    let send = |monitor: &mut UnixStream| {
        for _ in 0..8 {
            writeln!(monitor, "{sample}")?;
            thread::sleep(Duration::from_millis(125));
        }
        for command in ["stop", "info registers -a", "x/24i $pc-0x40", "info pic"] {
            writeln!(monitor, "{command}")?;
        }
        thread::sleep(Duration::from_millis(500));
        Ok(())
    };
    let mut heard = talk(run, send, Duration::from_secs(2))?;
    if let Some(caller) = link_register(&heard) {
        let command = format!("x/16i 0x{caller}-0x20");
        heard += &say(run, &command, Duration::from_secs(1)).unwrap_or_default();
    }
    let kept: Vec<&str> = heard.split_inclusive('\n').filter(|l| !l.contains("\x1b[K")).collect();
    Ok(kept.concat())
}

fn link_register(text: &str) -> Option<String> {
    let (_, after) = text.split_once("X30=")?;
    let digits: String = after.chars().take_while(char::is_ascii_hexdigit).collect();
    (!digits.is_empty()).then_some(digits)
}

#[cfg(test)]
mod tests {
    use super::{keys, link_register};

    #[test]
    fn text_becomes_the_keys_that_type_it() {
        let want = [
            "l",
            "shift-s",
            "spc",
            "minus",
            "7",
            "slash",
            "shift-semicolon",
            "shift-minus",
            "shift-2",
            "dot",
            "ret",
        ];
        assert_eq!(keys("lS -7/:_@.\\n"), want);
        assert_eq!(keys("a\\t"), ["a", "t"]);
    }

    #[test]
    fn the_caller_is_read_from_the_registers() {
        assert_eq!(
            link_register("X29=00 X30=ffff80001 X31=2\nX30=9").as_deref(),
            Some("ffff80001")
        );
        assert_eq!(link_register("X30=\n"), None);
    }
}
