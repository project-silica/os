use std::env;
use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

pub struct Workshop {
    pub root: PathBuf,
    pub repos: Vec<String>,
}

pub struct Out {
    pub dir: PathBuf,
    pub scratch: PathBuf,
}

fn tools() -> Result<PathBuf, String> {
    match env::var_os("SILICA_TOOLS") {
        Some(dir) => Ok(PathBuf::from(dir)),
        None => Err("SILICA_TOOLS does not name the tools directory (run it through tools/)".into()),
    }
}

impl Workshop {
    pub fn find() -> Result<Workshop, String> {
        let tools = tools()?;
        let root = match env::var_os("SILICA_WS").filter(|v| !v.is_empty()) {
            Some(dir) => fs::canonicalize(&dir).ok(),
            None => tools
                .ancestors()
                .find(|d| d.join("bootstrap.pins").is_file())
                .map(Path::to_path_buf),
        };
        let root = root.ok_or_else(|| format!("cannot find the workshop root above {}", tools.display()))?;
        let manifest = tools.join("../manifest.toml");
        let text = fs::read_to_string(&manifest).map_err(|e| format!("{}: {e}", manifest.display()))?;
        let mut repos: Vec<String> = text.lines().filter_map(repo_heading).collect();
        repos.push("os".into());
        Ok(Workshop { root, repos })
    }

    pub fn out(&self) -> Result<Out, String> {
        let mut dir = self.root.join("target");
        if !writable(&dir) {
            let base = env::var_os("TMPDIR")
                .or_else(|| env::var_os("XDG_CACHE_HOME"))
                .map(PathBuf::from);
            let base = base.or_else(|| env::var_os("HOME").map(|h| Path::new(&h).join(".cache")));
            dir = base.ok_or("no directory to build in: set TMPDIR")?.join("silica");
        }
        for part in ["logs", "runs", "cache"] {
            let part = dir.join(part);
            fs::create_dir_all(&part).map_err(|e| format!("cannot create {}: {e}", part.display()))?;
        }
        let scratch = env::var_os("TMPDIR").map_or_else(|| dir.join("tmp"), PathBuf::from);
        fs::create_dir_all(&scratch).map_err(|e| format!("cannot create {}: {e}", scratch.display()))?;
        Ok(Out { dir, scratch })
    }

    pub fn cache(&self, out: &Out, repo: &str) -> Result<PathBuf, String> {
        let checkout = self.root.join(repo);
        let sum = sha256(checkout.as_os_str().as_encoded_bytes())?;
        Ok(out.dir.join("cache").join(format!("{repo}-{}", &sum[..16])))
    }
}

fn repo_heading(line: &str) -> Option<String> {
    let name = line.strip_prefix("[repos.")?.strip_suffix(']')?;
    Some(name.trim_matches('"').to_string())
}

fn writable(dir: &Path) -> bool {
    let probe = dir.join(format!(".writable-{}", std::process::id()));
    fs::create_dir_all(dir).is_ok() && fs::write(&probe, b"").is_ok() && fs::remove_file(&probe).is_ok()
}

fn sha256(bytes: &[u8]) -> Result<String, String> {
    let failed = |e| format!("cannot run sha256sum: {e}");
    let mut child = Command::new("sha256sum")
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .map_err(failed)?;
    child
        .stdin
        .take()
        .map_or(Ok(()), |mut to| to.write_all(bytes))
        .map_err(failed)?;
    let out = child.wait_with_output().map_err(failed)?;
    let sum = String::from_utf8_lossy(&out.stdout).into_owned();
    if sum.len() < 64 {
        Err("sha256sum gave no sum".into())
    } else {
        Ok(sum)
    }
}
