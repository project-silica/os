#![forbid(unsafe_code)]

use std::fs;
use std::path::{Path, PathBuf};
use std::process::ExitCode;

use silica_formats::blake2s::Blake2s;
use silica_formats::elf::{EM_AARCH64, EM_AMD64, Elf, PF_W, PF_X};
use silica_formats::pkgsig;
use silica_pkg::app::{AppCap, AppManifest, DEFAULT_MEMORY_BITS, MANIFEST_FILE};

const DEV_SEED_DOMAIN: &[u8] = b"silica-sdk-dev-bundle-signing-seed-v1";

const FREESTANDING: &str = "freestanding";
const FLAGS: &str = include_str!("../../tools/lib/freestanding.flags");

fn native_sdk() -> Option<PathBuf> {
    let dir = std::env::var_os("SILICA_SDK").map(PathBuf::from).or_else(|| {
        let program = std::env::current_exe().ok()?;
        Some(program.parent()?.parent()?.to_path_buf())
    })?;
    dir.join(FREESTANDING).is_dir().then_some(dir)
}

fn workshop_root() -> PathBuf {
    if let Ok(root) = std::env::var("SILICA_ROOT")
        && !root.is_empty()
    {
        return PathBuf::from(root);
    }
    if let Some(sdk) = native_sdk() {
        return sdk.join("src");
    }
    checkout()
}

#[cfg(target_os = "silica")]
fn checkout() -> PathBuf {
    PathBuf::from("/work")
}

#[cfg(not(target_os = "silica"))]
fn checkout() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .and_then(Path::parent)
        .map(Path::to_path_buf)
        .unwrap_or_else(|| PathBuf::from("."))
}

fn cargo_config(sdk: &Path, sources: &Path) -> Result<String, String> {
    let libs = sdk.join(FREESTANDING).join("lib/rustlib");
    let target = fs::read_dir(&libs)
        .map_err(|e| format!("{}: {e}", libs.display()))?
        .filter_map(|entry| entry.ok()?.file_name().into_string().ok())
        .find(|name| name.ends_with("-projectsilica-silica"))
        .ok_or_else(|| format!("{}: no libraries for Silica", libs.display()))?;
    let arch = target.split('-').next().unwrap_or_default();
    let mut flags = vec![
        format!("--sysroot={}", sdk.join(FREESTANDING).display()),
        format!("--remap-path-prefix={}=/silica", sources.display()),
    ];
    let wanted = FLAGS.lines().filter_map(|line| line.split_once(' '));
    flags.extend(
        wanted
            .filter(|(of, _)| *of == "all" || *of == arch)
            .map(|(_, flag)| flag.to_string()),
    );
    let flags: Vec<String> = flags.iter().map(|flag| format!("    {flag:?},\n")).collect();
    Ok(format!(
        r#"[build]
target = "{target}"

[target.{target}]
rustflags = [
{flags}]

[source.crates-io]
replace-with = "silica"

[source.silica]
directory = {vendor:?}
"#,
        flags = flags.concat(),
        vendor = sdk.join("src/system/vendor").display().to_string(),
    ))
}

fn write_cargo_config(sdk: &Path, sources: &Path, dir: &Path) -> Result<(), String> {
    let file = dir.join(".cargo/config.toml");
    let config = cargo_config(sdk, sources)?;
    fs::create_dir_all(dir.join(".cargo"))
        .and_then(|()| fs::write(&file, config))
        .map_err(|e| format!("{}: {e}", file.display()))
}

fn copy_dir(from: &Path, to: &Path) -> std::io::Result<()> {
    fs::create_dir_all(to)?;
    for entry in fs::read_dir(from)? {
        let entry = entry?;
        let to = to.join(entry.file_name());
        if entry.file_type()?.is_dir() {
            copy_dir(&entry.path(), &to)?;
        } else {
            fs::write(to, fs::read(entry.path())?)?;
        }
    }
    Ok(())
}

pub fn cmd_sources(dir: &Path) -> Result<(), String> {
    let sdk = native_sdk().ok_or("this is not an SDK that runs on Silica: the sources are the workshop's")?;
    let dir = std::path::absolute(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    fs::create_dir(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    copy_dir(&sdk.join("src"), &dir).map_err(|e| format!("copying the sources to {}: {e}", dir.display()))?;
    write_cargo_config(&sdk, &dir, &dir)?;
    println!("Silica's sources are in {}", dir.display());
    Ok(())
}

fn title_case(id: &str) -> String {
    let mut out = String::new();
    for (i, part) in id.split('-').enumerate() {
        if i > 0 {
            out.push(' ');
        }
        let mut chars = part.chars();
        if let Some(first) = chars.next() {
            out.push(first.to_ascii_uppercase());
            out.push_str(chars.as_str());
        }
    }
    if out.is_empty() {
        String::from("Silica App")
    } else {
        out
    }
}

fn hex_encode(bytes: &[u8]) -> String {
    let mut s = String::with_capacity(bytes.len() * 2);
    for b in bytes {
        use std::fmt::Write as _;
        let _ = write!(s, "{b:02x}");
    }
    s
}

pub fn cmd_new(name: &str, dir: &Path) -> Result<(), String> {
    let title = title_case(name);
    let manifest = AppManifest {
        id: String::from(name),
        name: title.clone(),
        bin: format!("bin/{name}"),
        version: String::from("0.1.0"),
        memory_bits: DEFAULT_MEMORY_BITS,
        caps: vec![AppCap::Ui],
        libs: Vec::new(),
        description: String::new(),
        categories: Vec::new(),
        handles: Vec::new(),
        single_instance: true,
        default_size: None,
        icon: None,
    };
    let manifest_toml = manifest.to_toml();
    AppManifest::parse(&manifest_toml).map_err(|e| format!("invalid app name '{name}': {e}"))?;

    if dir.exists()
        && fs::read_dir(dir)
            .map_err(|e| format!("{}: {e}", dir.display()))?
            .next()
            .is_some()
    {
        return Err(format!(
            "{}: target directory already exists and is not empty",
            dir.display()
        ));
    }
    fs::create_dir_all(dir.join("src")).map_err(|e| format!("{}: {e}", dir.display()))?;

    let sdk_path = workshop_root().join("system/sdk");
    let cargo_toml = format!(
        r#"[package]
name = "{name}"
version = "0.1.0"
edition = "2024"
publish = false

[[bin]]
name = "{name}"
path = "src/main.rs"
test = false
bench = false

[dependencies]
silica-sdk = {{ path = "{sdk}" }}

[profile.release]
panic = "abort"
lto = "thin"
opt-level = "z"
strip = true
"#,
        sdk = sdk_path.display()
    );

    let main_rs = format!(
        r#"//! {title} — native Silica OS capability-scoped GUI application.
#![no_std]
#![no_main]
#![forbid(unsafe_code)]

extern crate alloc;

use alloc::format;
use silica_sdk::ui::a11y::{{A11yNode, ACTION_ACTIVATE, ACTION_FOCUS, Role}};
use silica_sdk::ui::draw::{{fill_rounded_rect, stroke_rounded_rect}};
use silica_sdk::ui::font::{{FontFamily, Weight, draw_text, measure_text}};
use silica_sdk::{{A11yAction, A11yTree, App, EventCtx, Rect, RenderCtx, UiEvent, run_app}};

silica_sdk::entry!(main);

struct {struct_name} {{
    clicks: u32,
    button_rect: Rect,
    button_a11y_id: u32,
}}

impl {struct_name} {{
    const fn new() -> Self {{
        Self {{ clicks: 0, button_rect: Rect::EMPTY, button_a11y_id: 0 }}
    }}
}}

impl App for {struct_name} {{
    fn render(&mut self, ctx: &mut RenderCtx<'_>) {{
        let body = ctx.content_rect();
        let th = ctx.theme;

        draw_text(
            &mut ctx.canvas,
            ctx.atlas,
            body.x + 20,
            body.y + 20,
            FontFamily::Sans,
            16,
            Weight::SemiBold,
            th.text_primary,
            "{title}",
        );

        let status = format!("Clicks: {{}}", self.clicks);
        draw_text(
            &mut ctx.canvas,
            ctx.atlas,
            body.x + 20,
            body.y + 48,
            FontFamily::Sans,
            13,
            Weight::Regular,
            th.text_secondary,
            &status,
        );

        let btn = Rect::new(body.x + 20, body.y + 80, 148, 34);
        self.button_rect = btn;
        fill_rounded_rect(&mut ctx.canvas, btn, 8.0, th.accent_tint);
        stroke_rounded_rect(&mut ctx.canvas, btn, 8.0, 1.0, th.accent_primary);
        let label = "Increment";
        let (lw, lh) = measure_text(FontFamily::Sans, 13, Weight::Medium, label);
        let lx = btn.x + ((btn.w as i32 - lw as i32) / 2);
        let ly = btn.y + ((btn.h as i32 - lh as i32) / 2);
        draw_text(&mut ctx.canvas, ctx.atlas, lx, ly, FontFamily::Sans, 13, Weight::Medium, th.accent_primary, label);
    }}

    fn on_event(&mut self, ev: UiEvent, _ctx: &mut EventCtx<'_>) -> bool {{
        match ev {{
            UiEvent::PointerButton {{ button: 1, pressed: true, x, y, .. }} if self.button_rect.contains(x, y) => {{
                self.clicks = self.clicks.saturating_add(1);
                true
            }}
            UiEvent::Key {{ usage: 0x2C, pressed: true, .. }} => {{
                self.clicks = self.clicks.saturating_add(1);
                true
            }}
            _ => false,
        }}
    }}

    fn build_a11y(&mut self, tree: &mut A11yTree, window_id: u32) {{
        if !self.button_rect.is_empty() {{
            let value = format!("{{}}", self.clicks);
            self.button_a11y_id = tree.push(
                A11yNode::new(window_id, Role::Button, "Increment", value, self.button_rect)
                    .with_actions(ACTION_ACTIVATE | ACTION_FOCUS),
            );
        }}
    }}

    fn on_a11y_action(&mut self, node: u32, action: A11yAction, _ctx: &mut EventCtx<'_>) -> bool {{
        if action == A11yAction::Activate && node == self.button_a11y_id {{
            self.clicks = self.clicks.saturating_add(1);
            return true;
        }}
        false
    }}
}}

fn main(_info: &'static silica_sdk::rt::ProcessInfo) -> i64 {{
    run_app("{title}", 480, 320, {struct_name}::new())
}}
"#,
        struct_name = pascal_ident(name)
    );

    fs::write(dir.join("Cargo.toml"), cargo_toml).map_err(|e| format!("Cargo.toml: {e}"))?;
    fs::write(dir.join(MANIFEST_FILE), manifest_toml).map_err(|e| format!("{MANIFEST_FILE}: {e}"))?;
    fs::write(dir.join("src/main.rs"), main_rs).map_err(|e| format!("src/main.rs: {e}"))?;
    if let Some(sdk) = native_sdk() {
        write_cargo_config(&sdk, &sdk.join("src"), dir)?;
    }
    println!("Created Silica app '{}' in {}", name, dir.display());
    Ok(())
}

fn pascal_ident(id: &str) -> String {
    let mut out = String::new();
    for part in id.split('-') {
        let mut chars = part.chars();
        if let Some(first) = chars.next() {
            out.push(first.to_ascii_uppercase());
            out.push_str(chars.as_str());
        }
    }
    if out.is_empty() || out.as_bytes()[0].is_ascii_digit() {
        out.insert_str(0, "App");
    } else {
        out.push_str("App");
    }
    out
}

fn load_seed(seed_file: Option<&Path>) -> Result<([u8; pkgsig::sign::SEED], bool), String> {
    if let Some(path) = seed_file {
        let bytes = fs::read(path).map_err(|e| format!("{}: {e}", path.display()))?;
        let arr: [u8; pkgsig::sign::SEED] = bytes
            .try_into()
            .map_err(|_| format!("{}: a seed must be exactly 32 bytes", path.display()))?;
        Ok((arr, false))
    } else {
        let dev = Blake2s::new().update(DEV_SEED_DOMAIN).finish();
        Ok((dev, true))
    }
}

fn find_app_binary(
    app_dir: &Path,
    manifest: &AppManifest,
    explicit_bin: Option<&Path>,
    arch: Option<&str>,
) -> Result<PathBuf, String> {
    if explicit_bin.is_some() && arch.is_some() {
        return Err("choose either --bin or --arch".into());
    }
    if let Some(p) = explicit_bin {
        if p.is_file() {
            return Ok(p.to_path_buf());
        }
        return Err(format!("{}: binary not found", p.display()));
    }
    let direct = app_dir.join(&manifest.bin);
    if arch.is_none() && direct.is_file() {
        return Ok(direct);
    }
    let arch = arch.unwrap_or("amd64");
    if !matches!(arch, "amd64" | "aarch64") {
        return Err(format!("unsupported SDK architecture '{arch}'"));
    }
    let bin_name = manifest.bin.rsplit('/').next().unwrap_or(&manifest.id);
    let target_dir = std::env::var_os("CARGO_TARGET_DIR")
        .map(PathBuf::from)
        .unwrap_or_else(|| app_dir.join("target"));
    let candidate = target_dir
        .join(format!("{arch}-projectsilica-silica/release"))
        .join(bin_name);
    if candidate.is_file() {
        return Ok(candidate);
    }
    Err(format!(
        "{} missing. Run `./tools/sdk.sh build <app-dir> --arch {arch}` or supply --bin.",
        candidate.display()
    ))
}

fn walk_assets(dir: &Path, prefix: &str, out: &mut Vec<(String, Vec<u8>)>) -> Result<(), String> {
    if !dir.is_dir() {
        return Ok(());
    }
    let mut entries: Vec<_> = fs::read_dir(dir)
        .map_err(|e| format!("{}: {e}", dir.display()))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("{}: {e}", dir.display()))?;
    entries.sort_by_key(|e| e.file_name());
    for entry in entries {
        let name = entry
            .file_name()
            .into_string()
            .map_err(|n| format!("{}: {n:?} is not UTF-8", dir.display()))?;
        let rel = if prefix.is_empty() {
            name
        } else {
            format!("{prefix}/{name}")
        };
        let ft = entry.file_type().map_err(|e| format!("{rel}: {e}"))?;
        if ft.is_dir() {
            walk_assets(&entry.path(), &rel, out)?;
        } else if ft.is_file() {
            let bytes = fs::read(entry.path()).map_err(|e| format!("{}: {e}", entry.path().display()))?;
            out.push((rel, bytes));
        } else {
            return Err(format!(
                "{rel}: symlinks and special files are not allowed in Silica bundles"
            ));
        }
    }
    Ok(())
}

fn native_binary(data: &[u8], arch: Option<&str>) -> bool {
    let machine = match data.get(18..20) {
        Some(m) if m == EM_AMD64.to_le_bytes() && arch.is_none_or(|a| a == "amd64") => EM_AMD64,
        Some(m) if m == EM_AARCH64.to_le_bytes() && arch.is_none_or(|a| a == "aarch64") => EM_AARCH64,
        _ => return false,
    };
    let Ok(elf) = Elf::parse(data, machine) else {
        return false;
    };
    if !matches!(elf.interp(), Ok(None) | Ok(Some("ld-silica.so"))) {
        return false;
    }
    let mut executable = false;
    for seg in elf.segments().filter(|s| s.flags & PF_X != 0) {
        if seg.flags & PF_W != 0 {
            return false;
        }
        executable |= elf
            .entry
            .checked_sub(seg.vaddr)
            .is_some_and(|off| off < seg.data.len() as u64);
    }
    executable
}

pub fn cmd_pack(
    app_dir: &Path,
    out_dir: &Path,
    seed_file: Option<&Path>,
    explicit_bin: Option<&Path>,
    arch: Option<&str>,
) -> Result<[u8; 32], String> {
    let manifest_path = app_dir.join(MANIFEST_FILE);
    let manifest_raw = fs::read(&manifest_path).map_err(|e| format!("{}: {e}", manifest_path.display()))?;
    let app_manifest =
        AppManifest::parse_bytes(&manifest_raw).map_err(|e| format!("{}: {e}", manifest_path.display()))?;

    let bin_src = find_app_binary(app_dir, &app_manifest, explicit_bin, arch)?;
    let bin_bytes = fs::read(&bin_src).map_err(|e| format!("{}: {e}", bin_src.display()))?;
    let expected =
        arch.or_else(|| (explicit_bin.is_none() && bin_src != app_dir.join(&app_manifest.bin)).then_some("amd64"));
    if !native_binary(&bin_bytes, expected) {
        return Err(format!(
            "{}: expected an executable Silica ELF64 image for {}",
            bin_src.display(),
            expected.unwrap_or("amd64 or aarch64")
        ));
    }

    let (seed, is_dev_seed) = load_seed(seed_file)?;
    let mut files: Vec<(String, Vec<u8>)> = Vec::new();
    files.push((String::from(MANIFEST_FILE), app_manifest.to_toml().into_bytes()));
    files.push((app_manifest.bin.clone(), bin_bytes));
    walk_assets(&app_dir.join("assets"), "assets", &mut files)?;

    let listed: Vec<(&str, u64, [u8; silica_pkg::DIGEST])> = files
        .iter()
        .map(|(path, bytes)| (path.as_str(), bytes.len() as u64, silica_pkg::digest(bytes)))
        .collect();
    let bundle_name = format!("{}-{}", app_manifest.id, app_manifest.version);
    let pkg_manifest =
        silica_pkg::build(&bundle_name, &listed).map_err(|e| format!("failed to build bundle manifest: {e:?}"))?;
    let id = silica_pkg::digest(&pkg_manifest);
    let sig = pkgsig::sign::sign(&seed, &id);

    let files_dir = out_dir.join("files");
    fs::create_dir_all(&files_dir).map_err(|e| format!("{}: {e}", files_dir.display()))?;
    for (rel, bytes) in &files {
        let dest = files_dir.join(rel);
        if let Some(parent) = dest.parent() {
            fs::create_dir_all(parent).map_err(|e| format!("{}: {e}", parent.display()))?;
        }
        fs::write(&dest, bytes).map_err(|e| format!("{}: {e}", dest.display()))?;
    }
    fs::write(out_dir.join("manifest"), &pkg_manifest).map_err(|e| format!("manifest: {e}"))?;
    fs::write(out_dir.join("sig"), sig).map_err(|e| format!("sig: {e}"))?;
    if is_dev_seed {
        fs::write(out_dir.join("dev.keys"), pkgsig::sign::keys(&seed)).map_err(|e| format!("dev.keys: {e}"))?;
    }

    println!("{}", hex_encode(&id));
    Ok(id)
}

pub fn cmd_verify(bundle_dir: &Path, keys_file: &Path) -> Result<AppManifest, String> {
    let manifest_bytes = fs::read(bundle_dir.join("manifest")).map_err(|e| format!("manifest: {e}"))?;
    let sig_bytes = fs::read(bundle_dir.join("sig")).map_err(|e| format!("sig: {e}"))?;
    let keys_bytes = fs::read(keys_file).map_err(|e| format!("{}: {e}", keys_file.display()))?;

    let sig: &[u8; pkgsig::LEN] = sig_bytes
        .as_slice()
        .try_into()
        .map_err(|_| format!("signature must be {} bytes (got {})", pkgsig::LEN, sig_bytes.len()))?;
    if keys_bytes.is_empty() || keys_bytes.len() % pkgsig::KEYS != 0 {
        return Err(format!(
            "{}: keys file length must be a positive multiple of {} bytes",
            keys_file.display(),
            pkgsig::KEYS
        ));
    }

    let pkg_manifest = silica_pkg::Manifest::parse(manifest_bytes.as_slice())
        .map_err(|e| format!("invalid bundle manifest: {e:?}"))?;
    let id = pkg_manifest.id();

    let mut signed_ok = false;
    let (key_chunks, _) = keys_bytes.as_chunks::<{ pkgsig::KEYS }>();
    for key in key_chunks {
        if pkgsig::verify(key, &id, sig) {
            signed_ok = true;
            break;
        }
    }
    if !signed_ok {
        return Err(String::from(
            "bundle signature verification failed (Ed25519 + ML-DSA-87)",
        ));
    }

    let files_root = bundle_dir.join("files");
    let mut app_manifest_bytes: Option<Vec<u8>> = None;
    let mut executables = Vec::new();
    for file in pkg_manifest.files() {
        let full = files_root.join(file.path);
        let data = fs::read(&full).map_err(|e| format!("{}: {e}", full.display()))?;
        if data.len() as u64 != file.size {
            return Err(format!(
                "{}: size mismatch (manifest={}, actual={})",
                file.path,
                file.size,
                data.len()
            ));
        }
        let actual = silica_pkg::digest(&data);
        if &actual != file.digest {
            return Err(format!("{}: BLAKE2s-256 digest mismatch", file.path));
        }
        if file.path == MANIFEST_FILE {
            app_manifest_bytes = Some(data);
        } else if native_binary(&data, None) {
            executables.push(file.path);
        }
    }

    let raw_app = app_manifest_bytes.ok_or_else(|| format!("bundle does not contain {MANIFEST_FILE}"))?;
    let app_manifest = AppManifest::parse_bytes(&raw_app).map_err(|e| format!("invalid {MANIFEST_FILE}: {e}"))?;
    if !executables.contains(&app_manifest.bin.as_str()) {
        return Err(format!(
            "{MANIFEST_FILE} bin '{}' is missing or not a Silica ELF64 executable",
            app_manifest.bin
        ));
    }

    println!("OK {} {} {}", hex_encode(&id), app_manifest.id, app_manifest.version);
    Ok(app_manifest)
}

fn collect_idl_files(dir: &Path, out: &mut Vec<PathBuf>) -> Result<(), String> {
    let mut entries: Vec<_> = fs::read_dir(dir)
        .map_err(|e| format!("{}: {e}", dir.display()))?
        .collect::<Result<Vec<_>, _>>()
        .map_err(|e| format!("{}: {e}", dir.display()))?;
    entries.sort_by_key(|e| e.file_name());
    for entry in entries {
        let path = entry.path();
        let ft = entry.file_type().map_err(|e| format!("{}: {e}", path.display()))?;
        if ft.is_dir() {
            collect_idl_files(&path, out)?;
        } else if ft.is_file() && path.extension().and_then(|e| e.to_str()) == Some("idl") {
            out.push(path);
        }
    }
    Ok(())
}

pub fn cmd_docs(out_dir: &Path, idl_dir: &Path) -> Result<usize, String> {
    let mut paths = Vec::new();
    collect_idl_files(idl_dir, &mut paths)?;
    paths.sort();
    if paths.is_empty() {
        return Err(format!("{}: no .idl files found", idl_dir.display()));
    }

    let protocols =
        idlc::load(&paths).map_err(|errs| errs.into_iter().map(|d| d.to_string()).collect::<Vec<_>>().join("\n"))?;

    fs::create_dir_all(out_dir).map_err(|e| format!("{}: {e}", out_dir.display()))?;
    let mut index = String::from(
        "# Silica IDL Protocol Reference\n\nGenerated directly from `idl/protocols/silica/` via `silica-idlc`.\n\n| Protocol | Version | Reference |\n| --- | --- | --- |\n",
    );

    for p in &protocols {
        let stem = idlc::rustgen::file_name(p).trim_end_matches(".rs").to_string();
        let md_name = format!("{stem}.md");
        let md = idlc::docgen::markdown(p);
        fs::write(out_dir.join(&md_name), md).map_err(|e| format!("{md_name}: {e}"))?;
        index.push_str(&format!(
            "| `{}` | {} | [`{md_name}`](./{md_name}) |\n",
            p.name, p.version.value
        ));
    }
    fs::write(out_dir.join("INDEX.md"), index).map_err(|e| format!("INDEX.md: {e}"))?;
    println!(
        "Generated {} protocol reference pages in {}",
        protocols.len(),
        out_dir.display()
    );
    Ok(protocols.len())
}

fn usage() -> &'static str {
    "usage:\n  silica-sdk new <name> <dir>\n  silica-sdk sources <dir>\n  silica-sdk pack <app-dir> <out-dir> [--arch amd64|aarch64] [--seed <seed-file>] [--bin <elf-path>]\n  silica-sdk verify <bundle-dir> <keys-file>\n  silica-sdk docs <out-dir> [--idl-dir <idl-protocols-dir>]"
}

fn run() -> Result<(), String> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let strs: Vec<&str> = args.iter().map(String::as_str).collect();
    match strs.as_slice() {
        ["new", name, dir] => cmd_new(name, Path::new(dir)),
        ["sources", dir] => cmd_sources(Path::new(dir)),
        ["pack", app_dir, out_dir, rest @ ..] => {
            let mut seed_file: Option<&Path> = None;
            let mut bin_file: Option<&Path> = None;
            let mut arch = None;
            let mut i = 0;
            while i < rest.len() {
                match rest[i] {
                    "--seed" if i + 1 < rest.len() => {
                        seed_file = Some(Path::new(rest[i + 1]));
                        i += 2;
                    }
                    "--arch" if arch.is_none() && i + 1 < rest.len() => {
                        arch = Some(rest[i + 1]);
                        i += 2;
                    }
                    "--bin" if i + 1 < rest.len() => {
                        bin_file = Some(Path::new(rest[i + 1]));
                        i += 2;
                    }
                    other => return Err(format!("unknown flag '{other}'\n{}", usage())),
                }
            }
            cmd_pack(Path::new(app_dir), Path::new(out_dir), seed_file, bin_file, arch).map(|_| ())
        }
        ["verify", bundle_dir, keys_file] => cmd_verify(Path::new(bundle_dir), Path::new(keys_file)).map(|_| ()),
        ["docs", out_dir] => {
            let idl_dir = workshop_root().join("idl/protocols/silica");
            cmd_docs(Path::new(out_dir), &idl_dir).map(|_| ())
        }
        ["docs", out_dir, "--idl-dir", idl_dir] => cmd_docs(Path::new(out_dir), Path::new(idl_dir)).map(|_| ()),
        _ => Err(String::from(usage())),
    }
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("ERROR: silica-sdk: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::{AtomicU64, Ordering};

    static COUNTER: AtomicU64 = AtomicU64::new(1);

    fn temp_dir(label: &str) -> PathBuf {
        let n = COUNTER.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!("silica-sdk-test-{label}-{}-{n}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp dir");
        dir
    }

    fn executable() -> [u8; 121] {
        let mut f = [0u8; 121];
        f[..7].copy_from_slice(b"\x7fELF\x02\x01\x01");
        f[16] = 2;
        f[18..20].copy_from_slice(&EM_AMD64.to_le_bytes());
        f[20] = 1;
        f[24..32].copy_from_slice(&0x400078u64.to_le_bytes());
        f[32] = 64;
        f[52] = 64;
        f[54] = 56;
        f[56] = 1;
        f[64] = 1;
        f[68] = 5;
        f[80..88].copy_from_slice(&0x400000u64.to_le_bytes());
        f[96] = 121;
        f[104] = 121;
        f[120] = 0xc3;
        f
    }

    #[test]
    fn reject_mislabelled_or_unloadable_images() {
        let mut f = executable();
        assert!(native_binary(&f, Some("amd64")));
        assert!(!native_binary(&f, Some("aarch64")));
        for (offset, value) in [(4, 1), (18, 3), (68, 7), (68, 4), (96, 120)] {
            f = executable();
            f[offset] = value;
            assert!(!native_binary(&f, None), "accepted bad field at {offset}");
        }
    }

    #[test]
    fn new_pack_verify_roundtrip_and_tamper_detection() {
        let root = temp_dir("roundtrip");
        let app_dir = root.join("notepad");
        let bundle_dir = root.join("bundle");
        let seed_path = root.join("signer.seed");
        let keys_path = root.join("pkg.keys");
        let wrong_keys_path = root.join("wrong.keys");

        cmd_new("notepad", &app_dir).expect("scaffold app");
        assert!(app_dir.join("Cargo.toml").is_file());
        assert!(app_dir.join(MANIFEST_FILE).is_file());
        assert!(app_dir.join("src/main.rs").is_file());

        fs::create_dir_all(app_dir.join("bin")).unwrap();
        fs::write(app_dir.join("bin/notepad"), executable()).unwrap();
        fs::create_dir_all(app_dir.join("assets")).unwrap();
        fs::write(app_dir.join("assets/welcome.txt"), b"hello silica\n").unwrap();

        let seed = [0x42u8; pkgsig::sign::SEED];
        fs::write(&seed_path, seed).unwrap();
        fs::write(&keys_path, pkgsig::sign::keys(&seed)).unwrap();
        fs::write(&wrong_keys_path, pkgsig::sign::keys(&[0x99u8; pkgsig::sign::SEED])).unwrap();

        cmd_pack(&app_dir, &bundle_dir, Some(&seed_path), None, None).expect("pack signed bundle");
        let verified = cmd_verify(&bundle_dir, &keys_path).expect("verify valid bundle");
        assert_eq!(verified.id, "notepad");
        assert_eq!(verified.version, "0.1.0");
        assert_eq!(verified.bin, "bin/notepad");

        assert!(cmd_verify(&bundle_dir, &wrong_keys_path).is_err());

        let mut tampered = fs::read(bundle_dir.join("files/bin/notepad")).unwrap();
        tampered[0] ^= 0xFF;
        fs::write(bundle_dir.join("files/bin/notepad"), tampered).unwrap();
        assert!(cmd_verify(&bundle_dir, &keys_path).is_err());

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn pack_rejects_malformed_or_privileged_manifest() {
        let root = temp_dir("bad-manifest");
        let app_dir = root.join("evil");
        let bundle_dir = root.join("bundle");
        fs::create_dir_all(app_dir.join("bin")).unwrap();
        fs::write(app_dir.join("bin/evil"), b"\x7fELF").unwrap();

        fs::write(
            app_dir.join(MANIFEST_FILE),
            "[app]\nid = \"evil\"\nname = \"Evil\"\nversion = \"1.0\"\nbin = \"bin/evil\"\ncaps = [\"ui\", \"system:power\"]\n",
        )
        .unwrap();
        let err = cmd_pack(&app_dir, &bundle_dir, None, None, None).unwrap_err();
        assert!(err.contains("forbidden"), "unexpected error: {err}");

        fs::write(
            app_dir.join(MANIFEST_FILE),
            "[app]\nid = \"evil\"\nname = \"Evil\"\nversion = \"1.0\"\nbin = \"bin/evil\"\nmemory_bits = 37\n",
        )
        .unwrap();
        let err = cmd_pack(&app_dir, &bundle_dir, None, None, None).unwrap_err();
        assert!(err.contains("memory_bits"), "unexpected error: {err}");

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn docs_generates_markdown_from_published_idl() {
        let root = temp_dir("docs");
        let idl_dir = workshop_root().join("idl/protocols/silica");
        let count = cmd_docs(&root, &idl_dir).expect("generate IDL docs");
        assert!(count >= 10, "expected >= 10 published protocols, got {count}");
        assert!(root.join("INDEX.md").is_file());
        assert!(root.join("silica_session_manager.md").is_file());
        assert!(root.join("silica_ui_compositor.md").is_file());
        let _ = fs::remove_dir_all(&root);
    }
}
