use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::process::Command;

pub fn entries(dir: &Path) -> Vec<PathBuf> {
    let mut all: Vec<PathBuf> = fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .map(|e| e.path())
        .collect();
    all.sort();
    all
}

pub fn name(path: &Path) -> String {
    path.file_name().unwrap_or_default().to_string_lossy().into_owned()
}

pub fn walk(from: &Path, into: &dyn Fn(&str) -> bool, each: &mut dyn FnMut(&Path)) {
    let Ok(meta) = fs::symlink_metadata(from) else { return };
    if !meta.is_dir() {
        each(from);
        return;
    }
    for entry in entries(from) {
        let dir = fs::symlink_metadata(&entry).is_ok_and(|m| m.is_dir());
        if !dir || into(&name(&entry)) {
            walk(&entry, into, each);
        }
    }
}

pub fn under<'a>(path: &'a Path, dir: &Path) -> &'a Path {
    path.strip_prefix(dir).unwrap_or(path)
}

pub fn replace(file: &Path, text: &str) -> Result<(), String> {
    let file = fs::canonicalize(file).unwrap_or_else(|_| file.to_path_buf());
    let stage = file.with_file_name(format!(".{}.{}", name(&file), std::process::id()));
    let written = fs::write(&stage, text)
        .and_then(|()| match fs::metadata(&file) {
            Ok(old) => fs::set_permissions(&stage, old.permissions()),
            Err(_) => Ok(()),
        })
        .and_then(|()| fs::rename(&stage, &file));
    written.map_err(|e| {
        let _ = fs::remove_file(&stage);
        format!("cannot write {}: {e}", file.display())
    })
}

pub fn put(from: &Path, to: &Path) -> bool {
    if fs::rename(from, to).is_ok() {
        return true;
    }
    let moved = Command::new("mv").arg("-T").args([from, to]).status();
    moved.is_ok_and(|s| s.success())
}

pub struct Scratch(pub PathBuf);

impl Scratch {
    pub fn new(parent: &Path, name: &str) -> Result<Scratch, String> {
        let mut n = 0;
        loop {
            let dir = parent.join(format!("{name}.{}.{n}", std::process::id()));
            match fs::create_dir(&dir) {
                Ok(()) => return Ok(Scratch(dir)),
                Err(e) if e.kind() == ErrorKind::AlreadyExists => n += 1,
                Err(e) => return Err(format!("cannot create {}: {e}", dir.display())),
            }
        }
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}
