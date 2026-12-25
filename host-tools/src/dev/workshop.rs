use crate::sha256;
use std::env;
use std::fs;
use std::path::{Path, PathBuf};

pub struct Workshop {
    pub root: PathBuf,
    pub os: PathBuf,
    pub repos: Vec<String>,
    pub nightly: String,
    manifest: Vec<(String, String, String)>,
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
        let os = tools.parent().unwrap_or(&tools).to_path_buf();
        let file = os.join("manifest.toml");
        let text = fs::read_to_string(&file).map_err(|e| format!("{}: {e}", file.display()))?;
        let (mut repos, mut manifest) = (Vec::new(), Vec::new());
        let mut repo = None;
        let mut nightly = String::new();
        for line in text.lines() {
            if line.starts_with('[') {
                repo = heading(line);
                repos.extend(repo.map(String::from));
            } else if let Some(("nightly", value)) = setting(line).filter(|_| repos.is_empty()) {
                nightly = value.into();
            } else if let (Some(repo), Some((key, value))) = (repo, setting(line)) {
                manifest.push((repo.into(), key.into(), value.into()));
            }
        }
        repos.push("os".into());
        Ok(Workshop {
            root,
            os,
            repos,
            nightly,
            manifest,
        })
    }

    pub fn manifest(&self, repo: &str, key: &str) -> Option<&str> {
        self.manifest
            .iter()
            .find(|(r, k, _)| r == repo && k == key)
            .map(|(_, _, value)| value.as_str())
    }

    pub fn pinned(&self) -> &[String] {
        &self.repos[..self.repos.len() - 1]
    }

    pub fn milestone(&self) -> Result<u32, String> {
        let text = match env::var("SILICA_MILESTONE").ok().filter(|v| !v.is_empty()) {
            Some(text) => text,
            None => fs::read_to_string(self.root.join("MILESTONE")).unwrap_or("0".into()),
        };
        let text = text.trim();
        text.parse()
            .map_err(|_| format!("the milestone {text:?} is not a number"))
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

    pub fn cache(&self, out: &Out, repo: &str) -> PathBuf {
        let checkout = self.root.join(repo);
        let sum = sha256::hex(checkout.as_os_str().as_encoded_bytes());
        out.dir.join("cache").join(format!("{repo}-{}", &sum[..16]))
    }
}

pub fn heading(line: &str) -> Option<&str> {
    Some(line.strip_prefix("[repos.")?.strip_suffix(']')?.trim_matches('"'))
}

pub fn setting(line: &str) -> Option<(&str, &str)> {
    let (key, value) = line.split_once('=')?;
    let value = value.trim();
    let value = match value.strip_prefix('"') {
        Some(text) => text.split('"').next()?,
        None => value.split('#').next()?.trim_end(),
    };
    Some((key.trim(), value))
}

fn writable(dir: &Path) -> bool {
    let probe = dir.join(format!(".writable-{}", std::process::id()));
    fs::create_dir_all(dir).is_ok() && fs::write(&probe, b"").is_ok() && fs::remove_file(&probe).is_ok()
}

#[cfg(test)]
mod tests {
    use super::{heading, setting};

    #[test]
    fn a_manifest_line_is_read_without_its_quotes_or_what_follows_them() {
        assert_eq!(heading("[repos.idl]"), Some("idl"));
        assert_eq!(heading("[repos.\".github\"]"), Some(".github"));
        assert_eq!(heading("[package]"), None);
        assert_eq!(setting("commit = \"abc\"  # old"), Some(("commit", "abc")));
        assert_eq!(setting("milestone = 1 # soon"), Some(("milestone", "1")));
        assert_eq!(
            setting("url=\"https://x.invalid/#a=b\""),
            Some(("url", "https://x.invalid/#a=b"))
        );
        assert_eq!(setting("# a note"), None);
    }
}
