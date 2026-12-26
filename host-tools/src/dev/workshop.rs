use devtools::workspace::Workspace;
use std::env;
use std::ops::Deref;
use std::path::PathBuf;

pub struct Workshop {
    pub os: PathBuf,
    pub repos: Vec<String>,
    workspace: Workspace,
}

impl Deref for Workshop {
    type Target = Workspace;

    fn deref(&self) -> &Workspace {
        &self.workspace
    }
}

impl Workshop {
    pub fn find() -> Result<Workshop, String> {
        let tools = env::var_os("SILICA_TOOLS").map(PathBuf::from);
        let tools = tools.ok_or("SILICA_TOOLS does not name the tools directory (run it through tools/)")?;
        let workspace = Workspace::find()?;
        Ok(Workshop {
            os: tools.parent().unwrap_or(&tools).to_path_buf(),
            repos: workspace.of(&[]).iter().map(|r| r.name.clone()).collect(),
            workspace,
        })
    }

    pub fn at(&self, repo: &str) -> PathBuf {
        let listed = self.manifest.repo(repo);
        listed.map_or_else(|| self.root.join(repo), |r| self.dir(r))
    }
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

#[cfg(test)]
mod tests {
    use super::setting;

    #[test]
    fn a_setting_is_read_without_its_quotes_or_what_follows_them() {
        assert_eq!(setting("commit = \"abc\"  # old"), Some(("commit", "abc")));
        assert_eq!(setting("milestone = 1 # soon"), Some(("milestone", "1")));
        let url = Some(("url", "https://x.invalid/#a=b"));
        assert_eq!(setting("url=\"https://x.invalid/#a=b\""), url);
        assert_eq!(setting("no value"), None);
    }
}
