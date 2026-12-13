//! Makes bundles for the package store, and the keys a machine checks
//! them with.
//!
//!   `pkgmake keys <seed file> <out>`
//!   `pkgmake bundle <seed file> <name> <directory> <out manifest> <out signature>`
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

use std::path::Path;
use std::process::ExitCode;

use silica_formats::pkgsig;

fn seed(file: &str) -> Result<[u8; pkgsig::sign::SEED], String> {
    std::fs::read(file)
        .map_err(|e| format!("{file}: {e}"))?
        .try_into()
        .map_err(|_| format!("{file}: a seed is 32 bytes"))
}

/// Every file under `dir`, by its path from there with `/` between names.
fn walk(dir: &Path, under: &str, out: &mut Vec<(String, Vec<u8>)>) -> Result<(), String> {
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
        let kind = entry.file_type().map_err(|e| format!("{path}: {e}"))?;
        if kind.is_dir() {
            walk(&entry.path(), &path, out)?;
        } else if kind.is_file() {
            out.push((
                path,
                std::fs::read(entry.path()).map_err(|e| format!("{}: {e}", entry.path().display()))?,
            ));
        } else {
            return Err(format!(
                "{path}: neither a file nor a directory (a bundle holds no links)"
            ));
        }
    }
    Ok(())
}

fn run() -> Result<(), String> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args.as_slice() {
        ["keys", seed_file, out] => std::fs::write(out, pkgsig::sign::keys(&seed(seed_file)?)).map_err(|e| format!("{out}: {e}")),
        ["bundle", seed_file, name, dir, manifest_out, signature_out] => {
            let seed = seed(seed_file)?;
            let mut files = Vec::new();
            walk(Path::new(dir), "", &mut files)?;
            let listed: Vec<(&str, u64, [u8; silica_pkg::DIGEST])> =
                files.iter().map(|(path, bytes)| (path.as_str(), bytes.len() as u64, silica_pkg::digest(bytes))).collect();
            let manifest = silica_pkg::build(name, &listed).map_err(|e| format!("{dir} does not make a bundle named {name}: {e:?}"))?;
            std::fs::write(manifest_out, &manifest).map_err(|e| format!("{manifest_out}: {e}"))?;
            let id = silica_pkg::digest(&manifest);
            std::fs::write(signature_out, pkgsig::sign::sign(&seed, &id)).map_err(|e| format!("{signature_out}: {e}"))?;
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
                walk(Path::new(dir), "", &mut files)?;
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
            "usage: pkgmake keys <seed file> <out> | pkgmake bundle <seed file> <name> <directory> <out manifest> <out signature> | pkgmake syspack <seed file> <out syspkgs> <out system.keys> <name=dir>..."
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
