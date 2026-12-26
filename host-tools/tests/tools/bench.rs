use std::fs;
use std::io::Write;
use std::os::unix::fs::symlink;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

pub struct Bench {
    pub dir: PathBuf,
    pub env: Vec<(String, String)>,
}

pub struct Ran {
    pub code: i32,
    pub out: String,
}

impl Bench {
    pub fn new(name: &str) -> Bench {
        let dir = Path::new(env!("CARGO_TARGET_TMPDIR")).join(format!("{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(dir.join("ws/os/tools")).unwrap();
        let dir = fs::canonicalize(dir).unwrap();
        let b = Bench { dir, env: Vec::new() };
        b.lists("", &["idl", "kernel", "os"]);
        b
    }

    pub fn at(&self, path: &str) -> PathBuf {
        self.dir.join(path)
    }

    pub fn path(&self, path: &str) -> String {
        self.at(path).to_str().unwrap().to_string()
    }

    pub fn write(&self, path: &str, text: &str) {
        fs::create_dir_all(self.at(path).parent().unwrap()).unwrap();
        fs::write(self.at(path), text).unwrap();
    }

    pub fn lists(&self, settings: &str, repos: &[&str]) {
        let none = "0".repeat(40);
        let entry = |r: &&str| format!("\n[repos.\"{r}\"]\ngroup = \"core\"\ncommit = \"{none}\"\n");
        let text = settings.to_string() + &repos.iter().map(entry).collect::<String>();
        self.write("ws/workspace.toml", &text);
    }

    pub fn script(&self, path: &str, text: &str) {
        fs::create_dir_all(self.at(path).parent().unwrap()).unwrap();
        let mut writer = Command::new("sh");
        writer.args(["-c", "cat >\"$0\"; chmod 755 \"$0\"", &self.path(path)]);
        let mut writer = writer.stdin(Stdio::piped()).spawn().unwrap();
        write!(writer.stdin.take().unwrap(), "#!/bin/sh\n{text}").unwrap();
        assert!(writer.wait().unwrap().success());
    }

    pub fn build_lib(&self, text: &str) {
        let common = concat!(env!("CARGO_MANIFEST_DIR"), "/../tools/lib/common.sh");
        fs::create_dir_all(self.at("ws/os/tools/lib")).unwrap();
        symlink(common, self.at("ws/os/tools/lib/common.sh")).unwrap();
        self.write("ws/os/tools/lib/build.sh", text);
    }

    pub fn run(&self, args: &[&str]) -> Ran {
        self.feed(args, None)
    }

    pub fn feed(&self, args: &[&str], input: Option<&str>) -> Ran {
        let input = input.map_or_else(Stdio::null, |f| fs::File::open(self.at(f)).unwrap().into());
        let out = Command::new(env!("CARGO_BIN_EXE_dev"))
            .args(args)
            .current_dir(&self.dir)
            .env_clear()
            .env("PATH", std::env::var("PATH").unwrap())
            .env("HOME", &self.dir)
            .env("TMPDIR", &self.dir)
            .env("SILICA_TOOLS", self.at("ws/os/tools"))
            .env("SILICA_WS", self.at("ws"))
            .envs(self.env.iter().map(|(k, v)| (k, v)))
            .stdin(input)
            .output()
            .unwrap();
        let mut text = String::from_utf8(out.stdout).unwrap();
        text.push_str(&String::from_utf8(out.stderr).unwrap());
        Ran {
            code: out.status.code().unwrap(),
            out: text,
        }
    }
}

impl Drop for Bench {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.dir);
    }
}

pub fn git(dir: &Path, args: &[&str]) -> String {
    let options = [
        "-c",
        "core.hooksPath=/dev/null",
        "-c",
        "commit.gpgsign=false",
        "-c",
        "protocol.file.allow=always",
        "-c",
        "init.defaultBranch=main",
    ];
    let mut git = Command::new("git");
    for who in ["AUTHOR", "COMMITTER"] {
        git.env(format!("GIT_{who}_NAME"), "t")
            .env(format!("GIT_{who}_EMAIL"), "t@t.invalid");
    }
    git.env("GIT_CONFIG_GLOBAL", "/dev/null")
        .env("GIT_CONFIG_NOSYSTEM", "1");
    let out = git.args(options).args(args).current_dir(dir).output().unwrap();
    assert!(
        out.status.success(),
        "git {args:?}: {}",
        String::from_utf8_lossy(&out.stderr)
    );
    String::from_utf8(out.stdout).unwrap().trim_end().to_string()
}

pub fn rust_homes() -> Vec<(String, String)> {
    let home = std::env::var("HOME").unwrap();
    let place = |key: &str, dir: &str| (key.to_string(), std::env::var(key).unwrap_or(format!("{home}/{dir}")));
    vec![place("CARGO_HOME", ".cargo"), place("RUSTUP_HOME", ".rustup")]
}

pub fn sum(bytes: &[u8]) -> String {
    let mut sum = Command::new("sha256sum");
    sum.stdin(Stdio::piped()).stdout(Stdio::piped());
    let mut sum = sum.spawn().unwrap();
    sum.stdin.take().unwrap().write_all(bytes).unwrap();
    String::from_utf8(sum.wait_with_output().unwrap().stdout).unwrap()[..64].to_string()
}
