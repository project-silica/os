//! Makes bundles for the package store, and the keys a machine checks
//! them with.
//!
//!   `pkgmake keys <seed file> <out>`
//!   `pkgmake bundle <seed file> <name> <directory> <out manifest> <out signature>`
//!   `pkgmake verify <trusted keys> <name> <directory> <manifest> <signature>`
//!   `pkgmake syspack <seed file> <out syspkgs> <out system.keys> <name=dir>...`
//!
//! The seed file is the signer's secret: 32 bytes, kept away from every
//! machine. `keys` writes the public keys of that seed (Ed25519 and
//! ML-DSA-87), which a machine is given as `pkg.keys` in its boot archive
//! (several signers: their keys one after another). `bundle` writes the
//! manifest of every file under the directory (`silica-pkg` documents it)
//! and the signature of the manifest's BLAKE2s-256
//! (`silica_formats::pkgsig`); the files themselves are put into the store
//! as they are. Exit 0, or 1 with one `ERROR:` line.
#![forbid(unsafe_code)]

use std::io::Read;
use std::path::Path;
use std::process::ExitCode;

use silica_formats::pkgsig;

fn bounded(file: &str, max: usize) -> Result<Vec<u8>, String> {
    let mut bytes = Vec::new();
    std::fs::File::open(file)
        .and_then(|f| f.take(max as u64 + 1).read_to_end(&mut bytes))
        .map_err(|e| format!("{file}: {e}"))?;
    if bytes.len() > max {
        return Err(format!("{file}: exceeds {max} bytes"));
    }
    Ok(bytes)
}

fn fixed<const N: usize>(file: &str) -> Result<[u8; N], String> {
    bounded(file, N)?
        .try_into()
        .map_err(|_| format!("{file}: expected {N} bytes"))
}

fn seed(file: &str) -> Result<[u8; pkgsig::sign::SEED], String> {
    fixed(file)
}

/// Every file under `dir`, by its path from there with `/` between names.
fn walk<T>(
    dir: &Path,
    under: &str,
    out: &mut Vec<(String, T)>,
    read: fn(&Path) -> std::io::Result<T>,
) -> Result<(), String> {
    for entry in std::fs::read_dir(dir).map_err(|e| format!("{}: {e}", dir.display()))? {
        let entry = entry.map_err(|e| format!("{}: {e}", dir.display()))?;
        let name = entry
            .file_name()
            .into_string()
            .map_err(|n| format!("{}: {n:?} is not UTF-8", dir.display()))?;
        let path = if under.is_empty() {
            name
        } else {
            format!("{under}/{name}")
        };
        if path.len() > 1024 {
            return Err(format!("{path}: package path too long"));
        }
        let kind = entry.file_type().map_err(|e| format!("{path}: {e}"))?;
        if kind.is_dir() {
            walk(&entry.path(), &path, out, read)?;
        } else if kind.is_file() {
            if out.len() == silica_pkg::FILES {
                return Err(format!("{path}: too many package files"));
            }
            let bytes = read(&entry.path()).map_err(|e| format!("{path}: {e}"))?;
            out.push((path, bytes));
        } else {
            return Err(format!(
                "{path}: neither a file nor a directory (a bundle holds no links)"
            ));
        }
    }
    Ok(())
}

// Keep only the metadata when producing or checking a detached manifest.
// Compiler bundles can be larger than the tool's entire memory grant.
fn manifest(name: &str, dir: &str) -> Result<Vec<u8>, String> {
    let mut files = Vec::new();
    walk(Path::new(dir), "", &mut files, |path| {
        let mut file = std::fs::File::open(path)?;
        let mut hash = silica_formats::blake2s::Blake2s::new();
        let mut size = 0u64;
        let mut buf = [0; 16384];
        loop {
            match file.read(&mut buf) {
                Ok(0) => return Ok((size, hash.finish())),
                Ok(n) => {
                    hash.update(&buf[..n]);
                    size += n as u64;
                }
                Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
                Err(e) => return Err(e),
            }
        }
    })?;
    let listed: Vec<_> = files.iter().map(|(p, (n, hash))| (p.as_str(), *n, *hash)).collect();
    silica_pkg::build(name, &listed).map_err(|e| format!("{dir} does not make a bundle named {name}: {e:?}"))
}

fn run() -> Result<(), String> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args.as_slice() {
        ["keys", seed_file, out] => std::fs::write(out, pkgsig::sign::keys(&seed(seed_file)?)).map_err(|e| format!("{out}: {e}")),
        ["bundle", seed_file, name, dir, manifest_out, signature_out] => {
            let seed = seed(seed_file)?;
            let manifest = manifest(name, dir)?;
            std::fs::write(manifest_out, &manifest).map_err(|e| format!("{manifest_out}: {e}"))?;
            let id = silica_pkg::digest(&manifest);
            std::fs::write(signature_out, pkgsig::sign::sign(&seed, &id)).map_err(|e| format!("{signature_out}: {e}"))?;
            println!("{}", id.iter().map(|b| format!("{b:02x}")).collect::<String>());
            Ok(())
        }
        ["verify", keys, name, dir, manifest_file, signature] => {
            let bytes = bounded(manifest_file, silica_pkg::MAX)?;
            let parsed = silica_pkg::Manifest::parse(&bytes[..]).map_err(|e| format!("{manifest_file}: {e:?}"))?;
            let id = parsed.id();
            if !pkgsig::verify(&fixed(keys)?, &id, &fixed(signature)?) {
                return Err("invalid package signature".into());
            }
            if parsed.name() != *name || manifest(name, dir)? != bytes {
                return Err(format!("{dir}: contents or name differ from signed manifest"));
            }
            println!("{}", id.iter().map(|b| format!("{b:02x}")).collect::<String>());
            Ok(())
        }
        ["syspack", seed_file, pack_out, keys_out, specs @ ..] if !specs.is_empty() => {
            struct BuiltBundle {
                manifest: Vec<u8>,
                sig: [u8; pkgsig::LEN],
                files: Vec<Vec<u8>>,
            }
            let seed = seed(seed_file)?;
            std::fs::write(keys_out, pkgsig::sign::keys(&seed)).map_err(|e| format!("{keys_out}: {e}"))?;
            let mut built: Vec<BuiltBundle> = Vec::with_capacity(specs.len());
            for spec in specs {
                let (name, dir) = spec.split_once('=').ok_or_else(|| format!("expected <name=dir>, got {spec}"))?;
                let mut files = Vec::new();
                walk(Path::new(dir), "", &mut files, |path| std::fs::read(path))?;
                let listed: Vec<(&str, u64, [u8; silica_pkg::DIGEST])> =
                    files.iter().map(|(path, bytes)| (path.as_str(), bytes.len() as u64, silica_pkg::digest(bytes))).collect();
                let manifest_bytes =
                    silica_pkg::build(name, &listed).map_err(|e| format!("{dir} does not make a bundle named {name}: {e:?}"))?;
                let parsed = silica_pkg::Manifest::parse(&manifest_bytes[..]).map_err(|e| format!("manifest parse: {e:?}"))?;
                let id = parsed.id();
                let sig = pkgsig::sign::sign(&seed, &id);
                let mut ordered = Vec::with_capacity(parsed.len());
                for mf in parsed.files() {
                    let (_, bytes) = files.iter().find(|(p, _)| p == mf.path).ok_or_else(|| format!("missing {}", mf.path))?;
                    ordered.push(bytes.clone());
                }
                built.push(BuiltBundle { manifest: manifest_bytes, sig, files: ordered });
            }
            let refs_files: Vec<Vec<&[u8]>> = built.iter().map(|b| b.files.iter().map(Vec::as_slice).collect()).collect();
            let inputs: Vec<silica_pkg::pack::PackInput<'_>> = built
                .iter()
                .zip(refs_files.iter())
                .map(|(b, fs)| silica_pkg::pack::PackInput { manifest: b.manifest.as_slice(), sig: &b.sig, files: fs.as_slice() })
                .collect();
            let packed = silica_pkg::pack::encode_pack(&inputs).map_err(|e| format!("encode_pack: {e:?}"))?;
            std::fs::write(pack_out, packed).map_err(|e| format!("{pack_out}: {e}"))?;
            Ok(())
        }
        _ => Err(
            "usage: pkgmake keys <seed file> <out> | pkgmake bundle <seed file> <name> <directory> <out manifest> <out signature> | pkgmake verify <trusted keys> <name> <directory> <manifest> <signature> | pkgmake syspack <seed file> <out syspkgs> <out system.keys> <name=dir>..."
                .into(),
        ),
    }
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ERROR: pkgmake: {e}");
            ExitCode::FAILURE
        }
    }
}
