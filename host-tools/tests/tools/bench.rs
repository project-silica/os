use std::fs;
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
        fs::write(dir.join("ws/bootstrap.pins"), "x\n").unwrap();
        fs::write(
            dir.join("ws/os/manifest.toml"),
            "[repos.idl]\ncommit = \"x\"\n\n[repos.\"kernel\"]\n",
        )
        .unwrap();
        Bench { dir, env: Vec::new() }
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
