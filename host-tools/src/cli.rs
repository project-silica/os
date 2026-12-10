//! `silica`: unified, agent-first CLI for operating Silica machines and the workshop.
//!
//! Defaults to structured JSON (`--format json`) whenever stdout is not a TTY or
//! `SILICA_AGENT=1`, and human tables (`--format table`) on an interactive TTY.
//! Zero external runtime crates, `#![forbid(unsafe_code)]`.
//!
//! Exit codes:
//! - 0: success
//! - 1: operational or service error
//! - 2: usage / argument error
//! - 3: permission or policy refused (missing scope, read-only policy, frozen)
//! - 4: transport, connection, or timeout error
//! - 5: human approval required (`approve-mutations` policy)
#![forbid(unsafe_code)]

use std::cell::RefCell;
use std::fmt::Write as _;
use std::io::{IsTerminal, Write as _};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};
use std::rc::Rc;
use std::time::Duration;

#[allow(dead_code)]
#[path = "remote_session.rs"]
mod wire;
use wire::{Channel, Conn, NoCap, printable, random};

use silica_crypto::noise::Keypair;
use silica_idl_rt::{CallError, TransportError};
use silica_protocols::device::{PciAddress, manager as devices};
use silica_protocols::log::reader;
use silica_protocols::net::tcp as net_tcp;
use silica_protocols::remote::session;
use silica_protocols::scope;
use silica_protocols::system::manager;

const SCHEMA_VERSION: u32 = 1;

const EXIT_OK: u8 = 0;
const EXIT_OP: u8 = 1;
const EXIT_USAGE: u8 = 2;
const EXIT_REFUSED: u8 = 3;
const EXIT_TRANSPORT: u8 = 4;
const EXIT_APPROVAL: u8 = 5;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Format {
    Json,
    Ndjson,
    Table,
}

#[derive(Clone, Debug)]
struct Globals {
    format: Format,
    fields: Option<Vec<String>>,
    limit: Option<usize>,
    quiet: bool,
    timeout_secs: u64,
}

impl Globals {
    fn default_format() -> Format {
        if std::env::var("SILICA_AGENT").is_ok_and(|v| !v.is_empty() && v != "0") || !std::io::stdout().is_terminal() {
            Format::Json
        } else {
            Format::Table
        }
    }
}

#[derive(Debug)]
struct CliError {
    exit: u8,
    code: &'static str,
    message: String,
}

impl CliError {
    fn usage(msg: impl Into<String>) -> Self {
        Self {
            exit: EXIT_USAGE,
            code: "usage",
            message: msg.into(),
        }
    }
    fn op(code: &'static str, msg: impl Into<String>) -> Self {
        Self {
            exit: EXIT_OP,
            code,
            message: msg.into(),
        }
    }
    fn refused(code: &'static str, msg: impl Into<String>) -> Self {
        Self {
            exit: EXIT_REFUSED,
            code,
            message: msg.into(),
        }
    }
    fn transport(msg: impl Into<String>) -> Self {
        Self {
            exit: EXIT_TRANSPORT,
            code: "transport",
            message: msg.into(),
        }
    }
    fn approval(msg: impl Into<String>) -> Self {
        Self {
            exit: EXIT_APPROVAL,
            code: "approval_required",
            message: msg.into(),
        }
    }
}

fn json_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

fn json_obj(pairs: &[(&str, String)], fields: Option<&[String]>) -> String {
    let mut out = String::from("{");
    let mut first = true;
    for (k, v) in pairs {
        if let Some(allow) = fields
            && !allow.iter().any(|f| f == k)
        {
            continue;
        }
        if !first {
            out.push(',');
        }
        first = false;
        out.push_str(&json_escape(k));
        out.push(':');
        out.push_str(v);
    }
    out.push('}');
    out
}

fn json_array(items: &[String]) -> String {
    let mut out = String::from("[");
    for (i, it) in items.iter().enumerate() {
        if i > 0 {
            out.push(',');
        }
        out.push_str(it);
    }
    out.push(']');
    out
}

fn emit_ok(g: &Globals, command: &str, data_json: &str, next_cursor: Option<&str>, table: &str) {
    match g.format {
        Format::Json => {
            if let Some(cur) = next_cursor {
                println!(
                    "{{\"ok\":true,\"schema_version\":{SCHEMA_VERSION},\"command\":{},\"data\":{data_json},\"next_cursor\":{cur}}}",
                    json_escape(command)
                );
            } else {
                println!(
                    "{{\"ok\":true,\"schema_version\":{SCHEMA_VERSION},\"command\":{},\"data\":{data_json}}}",
                    json_escape(command)
                );
            }
        }
        Format::Ndjson => println!("{data_json}"),
        Format::Table => {
            if !g.quiet && !table.is_empty() {
                print!("{table}");
                if !table.ends_with('\n') {
                    println!();
                }
            }
        }
    }
}

fn emit_err(g: &Globals, command: &str, err: &CliError) {
    match g.format {
        Format::Json | Format::Ndjson => {
            println!(
                "{{\"ok\":false,\"schema_version\":{SCHEMA_VERSION},\"command\":{},\"error\":{{\"code\":{},\"message\":{}}}}}",
                json_escape(command),
                json_escape(err.code),
                json_escape(&err.message)
            );
        }
        Format::Table => {
            eprintln!("silica: {command}: {}: {}", err.code, err.message);
        }
    }
}

fn parse_globals(raw: &[String]) -> Result<(Globals, Vec<String>), CliError> {
    let mut g = Globals {
        format: Globals::default_format(),
        fields: None,
        limit: None,
        quiet: false,
        timeout_secs: 30,
    };
    let mut rest = Vec::new();
    let mut i = 0;
    let mut passthrough = false;
    while i < raw.len() {
        let a = raw[i].as_str();
        if passthrough {
            rest.push(raw[i].clone());
            i += 1;
            continue;
        }
        if a == "--" {
            passthrough = true;
            rest.push(raw[i].clone());
            i += 1;
            continue;
        }
        // Stop stripping global flags inside `dev <tool> ...` so tool flags pass through.
        if rest.first().is_some_and(|s| s == "dev") && rest.len() >= 2 {
            rest.push(raw[i].clone());
            i += 1;
            continue;
        }
        match a {
            "--format" => {
                let v = raw
                    .get(i + 1)
                    .ok_or_else(|| CliError::usage("--format requires json|ndjson|table"))?;
                g.format = match v.as_str() {
                    "json" => Format::Json,
                    "ndjson" => Format::Ndjson,
                    "table" => Format::Table,
                    other => return Err(CliError::usage(format!("unknown --format: {other}"))),
                };
                i += 2;
            }
            "--fields" => {
                let v = raw
                    .get(i + 1)
                    .ok_or_else(|| CliError::usage("--fields requires a comma-separated list"))?;
                g.fields = Some(v.split(',').filter(|s| !s.is_empty()).map(String::from).collect());
                i += 2;
            }
            "--limit" => {
                let v = raw
                    .get(i + 1)
                    .ok_or_else(|| CliError::usage("--limit requires a positive integer"))?;
                let n = v
                    .parse::<usize>()
                    .map_err(|_| CliError::usage(format!("invalid --limit: {v}")))?;
                g.limit = Some(n);
                i += 2;
            }
            "--timeout" => {
                let v = raw
                    .get(i + 1)
                    .ok_or_else(|| CliError::usage("--timeout requires seconds"))?;
                let n = v
                    .parse::<u64>()
                    .map_err(|_| CliError::usage(format!("invalid --timeout: {v}")))?;
                g.timeout_secs = n.max(1);
                i += 2;
            }
            "--quiet" | "-q" => {
                g.quiet = true;
                i += 1;
            }
            _ => {
                rest.push(raw[i].clone());
                i += 1;
            }
        }
    }
    Ok((g, rest))
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn text_key(key: &[u8; 32]) -> String {
    String::from_utf8_lossy(&silica_remote::key_text(key)).into_owned()
}

fn read_key_checked(path: &str) -> Result<[u8; 32], CliError> {
    let text = std::fs::read_to_string(path).map_err(|e| CliError::op("io", format!("{path}: {e}")))?;
    silica_remote::parse_key(&text).ok_or_else(|| CliError::usage(format!("{path} is not a key (64 hex digits)")))
}

fn ipv4_str(ip: u32) -> String {
    let [a, b, c, d] = ip.to_be_bytes();
    format!("{a}.{b}.{c}.{d}")
}

fn map_mgr_err(what: &str, e: CallError<manager::Error>) -> CliError {
    match e {
        CallError::Error(manager::Error::Refused) => {
            CliError::refused("refused", format!("{what}: refused by policy or scope"))
        }
        CallError::Error(manager::Error::NoSuchService) => {
            CliError::op("no_such_service", format!("{what}: no such service"))
        }
        CallError::Error(manager::Error::NotAProgram) => {
            CliError::op("not_a_program", format!("{what}: invalid ELF program"))
        }
        CallError::Error(manager::Error::TooLarge) => {
            CliError::op("too_large", format!("{what}: program exceeds limit"))
        }
        CallError::Error(other) => CliError::op("service_error", format!("{what}: {other:?}")),
        CallError::Transport(TransportError::Revoked) => {
            CliError::refused("revoked", format!("{what}: capability revoked"))
        }
        CallError::Transport(t) => CliError::transport(format!("{what}: {t}")),
    }
}

fn map_session_err(what: &str, e: CallError<session::Error>) -> CliError {
    match e {
        CallError::Error(session::Error::NotAllowed) => {
            CliError::refused("not_allowed", format!("{what}: not allowed by scope or policy"))
        }
        CallError::Error(session::Error::ApprovalRequired) => {
            CliError::approval(format!("{what}: human approval required"))
        }
        CallError::Error(session::Error::TooLarge) => CliError::op("too_large", format!("{what}: program too large")),
        CallError::Error(session::Error::NoRoom) => {
            CliError::op("no_room", format!("{what}: remote service out of memory"))
        }
        CallError::Error(other) => CliError::op("session_error", format!("{what}: {other:?}")),
        CallError::Transport(TransportError::Revoked) => {
            CliError::refused("revoked", format!("{what}: capability revoked"))
        }
        CallError::Transport(t) => CliError::transport(format!("{what}: {t}")),
    }
}

fn map_dev_err(what: &str, e: CallError<devices::Error>) -> CliError {
    match e {
        CallError::Error(devices::Error::Refused) => CliError::refused("refused", format!("{what}: refused")),
        CallError::Error(devices::Error::NoSuchDevice) => {
            CliError::op("no_such_device", format!("{what}: no such device"))
        }
        CallError::Error(other) => CliError::op("device_error", format!("{what}: {other:?}")),
        CallError::Transport(TransportError::Revoked) => {
            CliError::refused("revoked", format!("{what}: capability revoked"))
        }
        CallError::Transport(t) => CliError::transport(format!("{what}: {t}")),
    }
}

fn map_net_err(what: &str, e: CallError<net_tcp::Error>) -> CliError {
    match e {
        CallError::Error(net_tcp::Error::NotGranted) => {
            CliError::refused("not_granted", format!("{what}: scope not granted"))
        }
        CallError::Error(other) => CliError::op("net_error", format!("{what}: {other:?}")),
        CallError::Transport(TransportError::Revoked) => {
            CliError::refused("revoked", format!("{what}: capability revoked"))
        }
        CallError::Transport(t) => CliError::transport(format!("{what}: {t}")),
    }
}

fn map_log_err(what: &str, e: CallError<reader::Error>) -> CliError {
    match e {
        CallError::Error(reader::Error::NoSuchSource) => {
            CliError::op("no_such_source", format!("{what}: no such log source"))
        }
        CallError::Error(other) => CliError::op("log_error", format!("{what}: {other:?}")),
        CallError::Transport(TransportError::Revoked) => {
            CliError::refused("revoked", format!("{what}: capability revoked"))
        }
        CallError::Transport(t) => CliError::transport(format!("{what}: {t}")),
    }
}

fn map_infallible(what: &str, e: CallError<core::convert::Infallible>) -> CliError {
    match e {
        CallError::Transport(TransportError::Revoked) => {
            CliError::refused("revoked", format!("{what}: capability revoked"))
        }
        CallError::Transport(t) => CliError::transport(format!("{what}: {t}")),
        CallError::Error(never) => match never {},
    }
}

fn workshop_root() -> Option<PathBuf> {
    if let Ok(env) = std::env::var("SILICA_ROOT") {
        let p = PathBuf::from(env);
        if p.join("idl/protocols").is_dir() {
            return Some(p);
        }
    }
    let mut cur = std::env::current_dir().ok()?;
    loop {
        if cur.join("idl/protocols").is_dir() {
            return Some(cur);
        }
        if !cur.pop() {
            return None;
        }
    }
}

fn collect_idl_files(dir: &Path, out: &mut Vec<PathBuf>) {
    if let Ok(rd) = std::fs::read_dir(dir) {
        for e in rd.flatten() {
            let p = e.path();
            if p.is_dir() {
                collect_idl_files(&p, out);
            } else if p.extension().is_some_and(|x| x == "idl") {
                out.push(p);
            }
        }
    }
}

fn cli_schema_json() -> String {
    let exit_codes = "{\"0\":\"ok\",\"1\":\"op_error\",\"2\":\"usage\",\"3\":\"refused_or_policy\",\"4\":\"transport_or_timeout\",\"5\":\"approval_required\"}";
    let global_flags =
        "[\"--format json|ndjson|table\",\"--fields f1,f2\",\"--limit N\",\"--quiet\",\"--timeout SECS\"]";
    let commands = concat!(
        "[",
        "{\"name\":\"schema\",\"args\":\"[protocol <name|--all>]\",\"mutating\":false},",
        "{\"name\":\"keygen\",\"args\":\"<key-file>\",\"mutating\":true},",
        "{\"name\":\"public\",\"args\":\"<key-file>\",\"mutating\":false},",
        "{\"name\":\"hash\",\"args\":\"<elf-file>\",\"mutating\":false},",
        "{\"name\":\"remote whoami\",\"args\":\"-i <key> -m <mkey> <host>\",\"mutating\":false},",
        "{\"name\":\"remote status\",\"args\":\"-i <key> -m <mkey> <host>\",\"mutating\":false},",
        "{\"name\":\"remote services\",\"args\":\"-i <key> -m <mkey> <host>\",\"mutating\":false},",
        "{\"name\":\"remote describe\",\"args\":\"-i <key> -m <mkey> <host> <service>\",\"mutating\":false},",
        "{\"name\":\"remote devices\",\"args\":\"-i <key> -m <mkey> <host>\",\"mutating\":false},",
        "{\"name\":\"remote driver-restart\",\"args\":\"-i <key> -m <mkey> <host> <pci>\",\"mutating\":true},",
        "{\"name\":\"remote net\",\"args\":\"-i <key> -m <mkey> <host>\",\"mutating\":false},",
        "{\"name\":\"remote log-sources\",\"args\":\"-i <key> -m <mkey> <host>\",\"mutating\":false},",
        "{\"name\":\"remote logs\",\"args\":\"-i <key> -m <mkey> <host> [source] [--level L] [--since-seq N] [--follow]\",\"mutating\":false},",
        "{\"name\":\"remote memory\",\"args\":\"-i <key> -m <mkey> <host>\",\"mutating\":false},",
        "{\"name\":\"remote start|stop|restart|revert\",\"args\":\"-i <key> -m <mkey> <host> <service>\",\"mutating\":true},",
        "{\"name\":\"remote deploy\",\"args\":\"-i <key> -m <mkey> <host> <service> <elf> [--dry-run]\",\"mutating\":true},",
        "{\"name\":\"remote shutdown|reboot\",\"args\":\"-i <key> -m <mkey> <host>\",\"mutating\":true},",
        "{\"name\":\"dev\",\"args\":\"<test|bench|size|boot|landed|gc|check-docs> [args...]\",\"mutating\":false}",
        "]"
    );
    format!(
        "{{\"cli\":\"silica\",\"schema_version\":{SCHEMA_VERSION},\"global_flags\":{global_flags},\"exit_codes\":{exit_codes},\"commands\":{commands}}}"
    )
}

fn cmd_schema(g: &Globals, args: &[String]) -> Result<(), CliError> {
    if args.is_empty() {
        let data = cli_schema_json();
        emit_ok(
            g,
            "schema",
            &data,
            None,
            "silica CLI schema (use --format json for full schema)\n",
        );
        return Ok(());
    }
    if args[0] == "protocol" {
        let want = args.get(1).map(String::as_str).unwrap_or("--all");
        let root = workshop_root()
            .ok_or_else(|| CliError::op("not_found", "cannot locate idl/protocols (set SILICA_ROOT)"))?;
        let mut files = Vec::new();
        collect_idl_files(&root.join("idl/protocols"), &mut files);
        files.sort();
        let ps = idlc::load(&files).map_err(|e| CliError::op("idl_error", format!("{} IDL error(s)", e.len())))?;
        if want == "--all" {
            let data = idlc::schemagen::json(&ps);
            emit_ok(
                g,
                "schema.protocol",
                data.trim(),
                None,
                &format!("{} protocols\n", ps.len()),
            );
            return Ok(());
        }
        let p = ps
            .iter()
            .find(|p| p.name.to_string() == want)
            .ok_or_else(|| CliError::op("no_such_protocol", format!("unknown protocol: {want}")))?;
        let data = idlc::schemagen::protocol_json(p);
        emit_ok(
            g,
            "schema.protocol",
            &data,
            None,
            &format!("{} v{}\n", p.name, p.version.value),
        );
        return Ok(());
    }
    Err(CliError::usage("usage: silica schema [protocol <name|--all>]"))
}

fn cmd_keygen(g: &Globals, args: &[String]) -> Result<(), CliError> {
    let path = args
        .first()
        .filter(|_| args.len() == 1)
        .ok_or_else(|| CliError::usage("usage: silica keygen <key-file>"))?;
    let mut secret = [0u8; 32];
    random(&mut secret);
    let mut text_secret = silica_remote::key_text(&secret).to_vec();
    text_secret.push(b'\n');
    use std::os::unix::fs::OpenOptionsExt;
    let mut f = std::fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(path)
        .map_err(|e| CliError::op("io", format!("{path}: {e}")))?;
    f.write_all(&text_secret)
        .map_err(|e| CliError::op("io", format!("{path}: {e}")))?;
    let pubkey = text_key(&Keypair::new(secret).public);
    let data = json_obj(
        &[("path", json_escape(path)), ("public_key", json_escape(&pubkey))],
        g.fields.as_deref(),
    );
    emit_ok(g, "keygen", &data, None, &format!("{pubkey}\n"));
    Ok(())
}

fn cmd_public(g: &Globals, args: &[String]) -> Result<(), CliError> {
    let path = args
        .first()
        .filter(|_| args.len() == 1)
        .ok_or_else(|| CliError::usage("usage: silica public <key-file>"))?;
    let pubkey = text_key(&Keypair::new(read_key_checked(path)?).public);
    let data = json_obj(&[("public_key", json_escape(&pubkey))], g.fields.as_deref());
    emit_ok(g, "public", &data, None, &format!("{pubkey}\n"));
    Ok(())
}

fn cmd_hash(g: &Globals, args: &[String]) -> Result<(), CliError> {
    let path = args
        .first()
        .filter(|_| args.len() == 1)
        .ok_or_else(|| CliError::usage("usage: silica hash <program>"))?;
    let program = std::fs::read(path).map_err(|e| CliError::op("io", format!("{path}: {e}")))?;
    let digest = hex(&silica_crypto::blake2s::hash(&[&program]));
    let data = json_obj(
        &[
            ("path", json_escape(path)),
            ("bytes", program.len().to_string()),
            ("blake2s", json_escape(&digest)),
        ],
        g.fields.as_deref(),
    );
    emit_ok(g, "hash", &data, None, &format!("{digest}\n"));
    Ok(())
}

fn validate_elf_header(bytes: &[u8]) -> Result<(), &'static str> {
    if bytes.len() < 64 {
        return Err("file shorter than 64-byte ELF header");
    }
    if &bytes[0..4] != b"\x7fELF" {
        return Err("missing ELF magic (\\x7fELF)");
    }
    if bytes[4] != 2 || bytes[5] != 1 {
        return Err("expected 64-bit little-endian ELF");
    }
    Ok(())
}

fn policy_name(p: session::PolicyMode) -> &'static str {
    match p {
        session::PolicyMode::Autonomous => "autonomous",
        session::PolicyMode::ApproveMutations => "approve-mutations",
        session::PolicyMode::ReadOnly => "read-only",
        session::PolicyMode::Unknown(_) => "unknown",
    }
}

fn level_name(l: reader::Level) -> &'static str {
    match l {
        reader::Level::Debug => "debug",
        reader::Level::Info => "info",
        reader::Level::Warn => "warn",
        reader::Level::Error => "error",
        reader::Level::Unknown(_) => "unknown",
    }
}

fn parse_level(s: &str) -> Result<u32, CliError> {
    match s {
        "debug" => Ok(1),
        "info" => Ok(2),
        "warn" => Ok(3),
        "error" => Ok(4),
        other => Err(CliError::usage(format!(
            "unknown --level: {other} (expected debug|info|warn|error)"
        ))),
    }
}

fn scopes_list(mask: u64) -> Vec<&'static str> {
    let mut out = Vec::new();
    for (name, bit) in [
        ("observe", scope::SYSTEM_OBSERVE),
        ("control", scope::SYSTEM_CONTROL),
        ("update", scope::SYSTEM_UPDATE),
        ("power", scope::SYSTEM_POWER),
    ] {
        if mask & bit != 0 {
            out.push(name);
        }
    }
    out
}

fn cmd_remote(g: &Globals, raw_args: &[String]) -> Result<(), CliError> {
    let mut args: Vec<String> = raw_args.to_vec();
    let (mut owner_path, mut machine_arg) = (None, None);
    while args.len() >= 2 && args[0].starts_with('-') {
        let flag = args.remove(0);
        let value = args.remove(0);
        match flag.as_str() {
            "-i" => owner_path = Some(value),
            "-m" => machine_arg = Some(value),
            other => return Err(CliError::usage(format!("unknown remote flag: {other}"))),
        }
    }
    let (Some(owner_path), Some(machine_arg)) = (owner_path, machine_arg) else {
        return Err(CliError::usage(
            "usage: silica remote -i <key> -m <mkey> <host>[:<port>] <command>...",
        ));
    };
    if args.len() < 2 {
        return Err(CliError::usage(
            "usage: silica remote -i <key> -m <mkey> <host>[:<port>] <command>...",
        ));
    }
    let owner = Keypair::new(read_key_checked(&owner_path)?);
    let machine = match silica_remote::parse_key(&machine_arg) {
        Some(k) => k,
        None => read_key_checked(&machine_arg)?,
    };
    let host = args.remove(0);
    let c = Conn::try_connect(&host, &owner, &machine).map_err(CliError::transport)?;
    let _ = c.tcp.set_read_timeout(Some(Duration::from_secs(g.timeout_secs)));
    let conn = Rc::new(RefCell::new(c));
    let channel = |ch| Channel {
        conn: conn.clone(),
        channel: ch,
    };

    let names: Vec<String> = {
        let mut s = session::Client::<Channel, NoCap>::from(channel(silica_remote::SESSION));
        let reply = s.protocols().map_err(|e| map_infallible("protocols", e))?;
        reply.names.iter().map(String::from).collect()
    };
    let try_on = |name: &str| -> Option<u8> { names.iter().position(|n| n == name).map(|i| i as u8 + 1) };
    let on = |name: &str| -> Result<u8, CliError> {
        try_on(name).ok_or_else(|| CliError::op("missing_protocol", format!("session does not carry {name}")))
    };

    let sub = args[0].as_str();
    let sub_args = &args[1..];
    match sub {
        "whoami" => {
            let mut s = session::Client::<Channel, NoCap>::from(channel(silica_remote::SESSION));
            let w = s.whoami().map_err(|e| map_infallible("whoami", e))?;
            let scope_names: Vec<String> = scopes_list(w.scopes).into_iter().map(json_escape).collect();
            let protos: Vec<String> = names.iter().map(|p| json_escape(p)).collect();
            let data = json_obj(
                &[
                    ("owner", json_escape(&printable(w.owner))),
                    ("scopes_mask", w.scopes.to_string()),
                    ("scopes", json_array(&scope_names)),
                    ("controls", json_escape(&printable(w.controls))),
                    ("policy", json_escape(policy_name(w.policy))),
                    ("frozen", w.frozen.to_string()),
                    ("max_program", w.max_program.to_string()),
                    ("protocols", json_array(&protos)),
                ],
                g.fields.as_deref(),
            );
            let table = format!(
                "owner={} scopes={} controls={} policy={} frozen={} max_program={}\n",
                printable(w.owner),
                scopes_list(w.scopes).join("+"),
                printable(w.controls),
                policy_name(w.policy),
                w.frozen,
                w.max_program
            );
            emit_ok(g, "remote.whoami", &data, None, &table);
            Ok(())
        }
        "services" => {
            let mut mgr = manager::Client::<Channel, NoCap>::from(channel(on(manager::NAME)?));
            let mut rows = Vec::new();
            let mut table = format!(
                "{:<14} {:<8} {:>8}  {:<24} program\n",
                "service", "state", "failures", "provides"
            );
            let mut part = 0u32;
            loop {
                let r = mgr.list(part).map_err(|e| map_infallible("services", e))?;
                for s in r.services.iter() {
                    let state = match s.state {
                        manager::State::Running => "running",
                        manager::State::Stopped => "stopped",
                        manager::State::Failed => "failed",
                        _ => "unknown",
                    };
                    let prog = hex(s.program);
                    let _ = writeln!(
                        table,
                        "{:<14} {:<8} {:>8}  {:<24} {}{}",
                        printable(s.name),
                        state,
                        s.failures,
                        printable(s.provides),
                        &prog[..prog.len().min(16)],
                        if s.updated { " (updated)" } else { "" }
                    );
                    rows.push(json_obj(
                        &[
                            ("name", json_escape(&printable(s.name))),
                            ("state", json_escape(state)),
                            ("failures", s.failures.to_string()),
                            ("provides", json_escape(&printable(s.provides))),
                            ("program", json_escape(&prog)),
                            ("updated", s.updated.to_string()),
                        ],
                        g.fields.as_deref(),
                    ));
                    if g.limit.is_some_and(|l| rows.len() >= l) {
                        break;
                    }
                }
                if r.next <= part || g.limit.is_some_and(|l| rows.len() >= l) {
                    break;
                }
                part = r.next;
            }
            if g.format == Format::Ndjson {
                for row in &rows {
                    println!("{row}");
                }
            } else {
                emit_ok(g, "remote.services", &json_array(&rows), None, &table);
            }
            Ok(())
        }
        "describe" => {
            let name = sub_args
                .first()
                .filter(|_| sub_args.len() == 1)
                .ok_or_else(|| CliError::usage("usage: describe <service>"))?;
            let mut mgr = manager::Client::<Channel, NoCap>::from(channel(on(manager::NAME)?));
            let mut text = String::new();
            let mut from = 0u32;
            loop {
                let r = mgr.describe(name, from).map_err(|e| map_mgr_err("describe", e))?;
                text.push_str(&printable(r.text));
                if r.next <= from {
                    break;
                }
                from = r.next;
            }
            let data = json_obj(
                &[("service", json_escape(name)), ("text", json_escape(&text))],
                g.fields.as_deref(),
            );
            emit_ok(g, "remote.describe", &data, None, &text);
            Ok(())
        }
        "devices" => {
            let mut dev = devices::Client::<Channel, NoCap>::from(channel(on(devices::NAME)?));
            let mut rows = Vec::new();
            let mut table = format!("{:<12} {:<10} driver\n", "address", "class");
            for (class, cname) in [
                (devices::Class::Block, "block"),
                (devices::Class::Network, "network"),
                (devices::Class::Display, "display"),
                (devices::Class::Input, "input"),
                (devices::Class::Entropy, "entropy"),
                (devices::Class::Port, "port"),
            ] {
                let mut from = 0u32;
                loop {
                    let r = dev.list(class, from).map_err(|e| map_infallible("devices", e))?;
                    for d in r.devices.iter() {
                        let addr = format!("{}", PciAddress(d.id));
                        let drv = printable(d.driver);
                        let _ = writeln!(table, "{addr:<12} {cname:<10} {drv}");
                        rows.push(json_obj(
                            &[
                                ("id", d.id.to_string()),
                                ("address", json_escape(&addr)),
                                ("class", json_escape(cname)),
                                ("driver", json_escape(&drv)),
                            ],
                            g.fields.as_deref(),
                        ));
                    }
                    if r.next <= from {
                        break;
                    }
                    from = r.next;
                }
            }
            if let Some(lim) = g.limit {
                rows.truncate(lim);
            }
            if g.format == Format::Ndjson {
                for row in &rows {
                    println!("{row}");
                }
            } else {
                emit_ok(g, "remote.devices", &json_array(&rows), None, &table);
            }
            Ok(())
        }
        "driver-restart" => {
            let addr = sub_args
                .first()
                .filter(|_| sub_args.len() == 1)
                .ok_or_else(|| CliError::usage("usage: driver-restart <pci>"))?;
            let id = addr
                .parse::<PciAddress>()
                .map_err(|_| CliError::usage(format!("invalid PCI address: {addr}")))?;
            let mut dev = devices::Client::<Channel, NoCap>::from(channel(on(devices::NAME)?));
            dev.restart(id.0).map_err(|e| map_dev_err("driver-restart", e))?;
            let data = json_obj(
                &[("address", json_escape(addr)), ("restarted", "true".into())],
                g.fields.as_deref(),
            );
            emit_ok(g, "remote.driver-restart", &data, None, &format!("restarted {addr}\n"));
            Ok(())
        }
        "net" => {
            let mut net = net_tcp::Client::<Channel, NoCap>::from(channel(on(net_tcp::NAME)?));
            let s = net.inspect().map_err(|e| map_net_err("net", e))?;
            let ip = ipv4_str(s.ipv4);
            let gw = ipv4_str(s.router);
            let data = json_obj(
                &[
                    ("ipv4", json_escape(&ip)),
                    ("prefix", s.prefix.to_string()),
                    ("router", json_escape(&gw)),
                    ("rx_dropped", s.rx_dropped.to_string()),
                    ("active_conns", s.active_conns.to_string()),
                    ("time_wait_conns", s.time_wait_conns.to_string()),
                    ("listeners", s.listeners.to_string()),
                ],
                g.fields.as_deref(),
            );
            let table = format!(
                "ipv4={ip}/{} router={gw} active={} time_wait={} listeners={} rx_dropped={}\n",
                s.prefix, s.active_conns, s.time_wait_conns, s.listeners, s.rx_dropped
            );
            emit_ok(g, "remote.net", &data, None, &table);
            Ok(())
        }
        "memory" => {
            let mut mgr = manager::Client::<Channel, NoCap>::from(channel(on(manager::NAME)?));
            let m = mgr.memory().map_err(|e| map_infallible("memory", e))?;
            let data = json_obj(
                &[("free", m.free.to_string()), ("held", m.held.to_string())],
                g.fields.as_deref(),
            );
            emit_ok(
                g,
                "remote.memory",
                &data,
                None,
                &format!("free {} KiB, held {} KiB\n", m.free >> 10, m.held >> 10),
            );
            Ok(())
        }
        "status" => {
            let mut sess = session::Client::<Channel, NoCap>::from(channel(silica_remote::SESSION));
            let w = sess.whoami().map_err(|e| map_infallible("whoami", e))?;
            let mut mgr = manager::Client::<Channel, NoCap>::from(channel(on(manager::NAME)?));
            let mem = mgr.memory().map_err(|e| map_infallible("memory", e))?;
            let (mut running, mut stopped, mut failed) = (0u32, 0u32, 0u32);
            let mut part = 0u32;
            loop {
                let r = mgr.list(part).map_err(|e| map_infallible("services", e))?;
                for s in r.services.iter() {
                    match s.state {
                        manager::State::Running => running += 1,
                        manager::State::Stopped => stopped += 1,
                        manager::State::Failed => failed += 1,
                        _ => {}
                    }
                }
                if r.next <= part {
                    break;
                }
                part = r.next;
            }
            let net_json = if let Some(ch) = try_on(net_tcp::NAME) {
                let mut net = net_tcp::Client::<Channel, NoCap>::from(channel(ch));
                match net.inspect() {
                    Ok(s) => json_obj(
                        &[
                            ("ipv4", json_escape(&ipv4_str(s.ipv4))),
                            ("prefix", s.prefix.to_string()),
                            ("active_conns", s.active_conns.to_string()),
                            ("listeners", s.listeners.to_string()),
                        ],
                        None,
                    ),
                    Err(_) => "null".into(),
                }
            } else {
                "null".into()
            };
            let data = json_obj(
                &[
                    ("owner", json_escape(&printable(w.owner))),
                    ("policy", json_escape(policy_name(w.policy))),
                    ("frozen", w.frozen.to_string()),
                    ("memory_free", mem.free.to_string()),
                    ("memory_held", mem.held.to_string()),
                    ("services_running", running.to_string()),
                    ("services_stopped", stopped.to_string()),
                    ("services_failed", failed.to_string()),
                    ("net", net_json),
                ],
                g.fields.as_deref(),
            );
            let table = format!(
                "owner={} policy={} frozen={} services={running}up/{stopped}stop/{failed}fail mem_free={}KiB\n",
                printable(w.owner),
                policy_name(w.policy),
                w.frozen,
                mem.free >> 10
            );
            emit_ok(g, "remote.status", &data, None, &table);
            Ok(())
        }
        "log-sources" => {
            let mut log = reader::Client::<Channel, NoCap>::from(channel(on(reader::NAME)?));
            let mut rows = Vec::new();
            let mut table = String::new();
            let mut part = 0u32;
            loop {
                let r = log.sources(part).map_err(|e| map_infallible("log-sources", e))?;
                for s in r.sources.iter() {
                    let _ = writeln!(table, "{:<32} {:>10} bytes", printable(s.name), s.written);
                    rows.push(json_obj(
                        &[
                            ("name", json_escape(&printable(s.name))),
                            ("written", s.written.to_string()),
                        ],
                        g.fields.as_deref(),
                    ));
                }
                if r.next <= part {
                    break;
                }
                part = r.next;
            }
            if let Some(lim) = g.limit {
                rows.truncate(lim);
            }
            emit_ok(g, "remote.log-sources", &json_array(&rows), None, &table);
            Ok(())
        }
        "logs" => {
            let mut source = String::new();
            let mut min_level = 0u32;
            let mut from_seq = 1u64;
            let mut follow = false;
            let mut i = 0;
            while i < sub_args.len() {
                match sub_args[i].as_str() {
                    "--level" => {
                        let v = sub_args
                            .get(i + 1)
                            .ok_or_else(|| CliError::usage("--level requires a value"))?;
                        min_level = parse_level(v)?;
                        i += 2;
                    }
                    "--since-seq" => {
                        let v = sub_args
                            .get(i + 1)
                            .ok_or_else(|| CliError::usage("--since-seq requires a u64"))?;
                        from_seq = v
                            .parse()
                            .map_err(|_| CliError::usage(format!("invalid --since-seq: {v}")))?;
                        i += 2;
                    }
                    "--follow" | "-f" => {
                        follow = true;
                        i += 1;
                    }
                    other if other.starts_with('-') => {
                        return Err(CliError::usage(format!("unknown logs flag: {other}")));
                    }
                    other => {
                        if !source.is_empty() {
                            return Err(CliError::usage("logs takes at most one source name"));
                        }
                        source = other.to_string();
                        i += 1;
                    }
                }
            }
            let mut log = reader::Client::<Channel, NoCap>::from(channel(on(reader::NAME)?));
            let want = g.limit.unwrap_or(64).min(128) as u32;
            if follow {
                let mut cursor = from_seq;
                loop {
                    let r = log
                        .read_records(&source, cursor, min_level, want)
                        .map_err(|e| map_log_err("logs", e))?;
                    for rec in r.records.iter() {
                        let obj = json_obj(
                            &[
                                ("seq", rec.seq.to_string()),
                                ("mono_ns", rec.mono_ns.to_string()),
                                ("wall_ns", rec.wall_ns.to_string()),
                                ("instance_gen", rec.instance_gen.to_string()),
                                ("level", json_escape(level_name(rec.level))),
                                ("source", json_escape(&printable(rec.source))),
                                ("msg", json_escape(&printable(rec.msg))),
                            ],
                            g.fields.as_deref(),
                        );
                        if g.format == Format::Table {
                            println!(
                                "[{} {} {}] {}",
                                rec.seq,
                                level_name(rec.level),
                                printable(rec.source),
                                printable(rec.msg)
                            );
                        } else {
                            println!("{obj}");
                        }
                    }
                    let _ = std::io::stdout().flush();
                    cursor = r.next_seq;
                    if r.records.is_empty() {
                        std::thread::sleep(Duration::from_millis(250));
                    }
                }
            } else {
                let r = log
                    .read_records(&source, from_seq, min_level, want)
                    .map_err(|e| map_log_err("logs", e))?;
                let mut rows = Vec::new();
                let mut table = String::new();
                for rec in r.records.iter() {
                    let _ = writeln!(
                        table,
                        "[{} {} {}] {}",
                        rec.seq,
                        level_name(rec.level),
                        printable(rec.source),
                        printable(rec.msg)
                    );
                    rows.push(json_obj(
                        &[
                            ("seq", rec.seq.to_string()),
                            ("mono_ns", rec.mono_ns.to_string()),
                            ("wall_ns", rec.wall_ns.to_string()),
                            ("instance_gen", rec.instance_gen.to_string()),
                            ("level", json_escape(level_name(rec.level))),
                            ("source", json_escape(&printable(rec.source))),
                            ("msg", json_escape(&printable(rec.msg))),
                        ],
                        g.fields.as_deref(),
                    ));
                }
                if g.format == Format::Ndjson {
                    for row in &rows {
                        println!("{row}");
                    }
                } else {
                    let data = json_obj(
                        &[("records", json_array(&rows)), ("dropped", r.dropped.to_string())],
                        g.fields.as_deref(),
                    );
                    let cur = r.next_seq.to_string();
                    emit_ok(g, "remote.logs", &data, Some(&cur), &table);
                }
                Ok(())
            }
        }
        "crash" => {
            let name = sub_args
                .first()
                .filter(|_| sub_args.len() == 1)
                .ok_or_else(|| CliError::usage("usage: crash <service>"))?;
            let mut mgr = manager::Client::<Channel, NoCap>::from(channel(on(manager::NAME)?));
            let r = mgr.last_crash(name).map_err(|e| map_mgr_err("crash", e))?;
            let c = r.record;
            let cname = printable(c.name);
            let summary = printable(c.summary);
            let data = json_obj(
                &[
                    ("name", json_escape(&cname)),
                    ("mono_ns", c.mono_ns.to_string()),
                    ("instance_gen", c.instance_gen.to_string()),
                    ("cause", c.cause.to_string()),
                    ("ip", c.ip.to_string()),
                    ("addr", c.addr.to_string()),
                    ("summary", json_escape(&summary)),
                ],
                g.fields.as_deref(),
            );
            let human = if c.mono_ns == 0 {
                format!("{cname}: no crash recorded\n")
            } else {
                format!(
                    "{cname}: gen={} mono_ns={} cause={} ip={:#x} addr={:#x} ({summary})\n",
                    c.instance_gen, c.mono_ns, c.cause, c.ip, c.addr
                )
            };
            emit_ok(g, "remote.crash", &data, None, &human);
            Ok(())
        }
        "start" | "stop" | "restart" | "revert" => {
            let mut positional = Vec::new();
            let mut approve_key_arg: Option<&str> = None;
            let mut approve_nonce: u64 = 1;
            let mut i = 0;
            while i < sub_args.len() {
                match sub_args[i].as_str() {
                    "--approve-key" => {
                        i += 1;
                        approve_key_arg = Some(
                            sub_args
                                .get(i)
                                .ok_or_else(|| CliError::usage("--approve-key needs a hex key or path"))?,
                        );
                    }
                    "--approve-nonce" => {
                        i += 1;
                        let s = sub_args
                            .get(i)
                            .ok_or_else(|| CliError::usage("--approve-nonce needs an integer"))?;
                        approve_nonce = s
                            .parse()
                            .map_err(|_| CliError::usage(format!("invalid --approve-nonce: {s}")))?;
                    }
                    a if a.starts_with('-') => {
                        return Err(CliError::usage(format!("unknown {sub} flag: {a}")));
                    }
                    a => positional.push(a),
                }
                i += 1;
            }
            let name = positional
                .first()
                .copied()
                .filter(|_| positional.len() == 1)
                .ok_or_else(|| {
                    CliError::usage(format!(
                        "usage: {sub} <service> [--approve-key <hex|path>] [--approve-nonce <n>]"
                    ))
                })?;
            let mgr_ch = on(manager::NAME)?;
            if let Some(ak) = approve_key_arg {
                let approver_sec = match silica_remote::parse_key(ak) {
                    Some(k) => k,
                    None => read_key_checked(ak)?,
                };
                let owner_pub = owner.public;
                let mut req_buf = [0u8; silica_idl_rt::MAX_MESSAGE];
                let mut caps: silica_idl_rt::CapList<NoCap> = silica_idl_rt::CapList::new();
                let req_len = match sub {
                    "start" => manager::StartRequest { name }.encode_message(&mut req_buf, &mut caps),
                    "stop" => manager::StopRequest { name }.encode_message(&mut req_buf, &mut caps),
                    "restart" => manager::RestartRequest { name }.encode_message(&mut req_buf, &mut caps),
                    _ => manager::RevertRequest { name }.encode_message(&mut req_buf, &mut caps),
                }
                .map_err(|_| CliError::op("encode", "request too large"))?;
                let ph = silica_remote::plan_hash(mgr_ch, &req_buf[..req_len]);
                let sig = silica_remote::sign_approval(&approver_sec, &machine, &owner_pub, &ph, approve_nonce)
                    .ok_or_else(|| CliError::op("approval", "invalid approver key"))?;
                let mut sess = session::Client::<Channel, NoCap>::from(channel(silica_remote::SESSION));
                sess.approve(&ph, approve_nonce, &sig)
                    .map_err(|e| map_session_err("approve", e))?;
            }
            let mut mgr = manager::Client::<Channel, NoCap>::from(channel(mgr_ch));
            match sub {
                "start" => mgr.start(name).map(|_| ()),
                "stop" => mgr.stop(name).map(|_| ()),
                "restart" => mgr.restart(name).map(|_| ()),
                _ => mgr.revert(name).map(|_| ()),
            }
            .map_err(|e| map_mgr_err(sub, e))?;
            let data = json_obj(
                &[("service", json_escape(name)), ("action", json_escape(sub))],
                g.fields.as_deref(),
            );
            emit_ok(
                g,
                &format!("remote.{sub}"),
                &data,
                None,
                &format!("{sub}: {name}: done\n"),
            );
            Ok(())
        }
        "deploy" => {
            let mut positional = Vec::new();
            let mut dry_run = false;
            for a in sub_args {
                if a == "--dry-run" {
                    dry_run = true;
                } else if a.starts_with('-') {
                    return Err(CliError::usage(format!("unknown deploy flag: {a}")));
                } else {
                    positional.push(a.as_str());
                }
            }
            if positional.len() != 2 {
                return Err(CliError::usage("usage: deploy <service> <elf> [--dry-run]"));
            }
            let (name, path) = (positional[0], positional[1]);
            let program = std::fs::read(path).map_err(|e| CliError::op("io", format!("{path}: {e}")))?;
            validate_elf_header(&program).map_err(|e| CliError::op("not_a_program", format!("{path}: {e}")))?;
            let digest = silica_crypto::blake2s::hash(&[&program]);
            let digest_hex = hex(&digest);
            let mut sess = session::Client::<Channel, NoCap>::from(channel(silica_remote::SESSION));
            let w = sess.whoami().map_err(|e| map_infallible("whoami", e))?;
            if dry_run {
                let mut issues: Vec<String> = Vec::new();
                if w.scopes & scope::SYSTEM_UPDATE == 0 {
                    issues.push(json_escape("missing update scope"));
                }
                if !silica_remote::controls(w.controls, name) {
                    issues.push(json_escape("service outside controls="));
                }
                if w.frozen {
                    issues.push(json_escape("remote management is frozen"));
                }
                if w.policy == session::PolicyMode::ReadOnly {
                    issues.push(json_escape("owner policy is read-only"));
                } else if w.policy == session::PolicyMode::ApproveMutations {
                    issues.push(json_escape("owner policy requires human approval"));
                }
                if program.len() as u64 > w.max_program {
                    issues.push(json_escape("program exceeds remote max_program"));
                }
                let ready = issues.is_empty();
                let data = json_obj(
                    &[
                        ("dry_run", "true".into()),
                        ("ready", ready.to_string()),
                        ("service", json_escape(name)),
                        ("bytes", program.len().to_string()),
                        ("max_program", w.max_program.to_string()),
                        ("blake2s", json_escape(&digest_hex)),
                        ("policy", json_escape(policy_name(w.policy))),
                        ("frozen", w.frozen.to_string()),
                        ("issues", json_array(&issues)),
                    ],
                    g.fields.as_deref(),
                );
                emit_ok(
                    g,
                    "remote.deploy",
                    &data,
                    None,
                    &format!(
                        "dry-run deploy {name}: ready={ready} bytes={} blake2s={digest_hex}\n",
                        program.len()
                    ),
                );
                return Ok(());
            }
            wire::send_program(&conn, &program).map_err(|e| map_session_err("send", e))?;
            let mut mgr = manager::Client::<Channel, NoCap>::from(channel(on(manager::NAME)?));
            match mgr.update(name, program.len() as u64) {
                Ok(_) => {}
                Err(CallError::Transport(TransportError::PeerGone)) => {
                    let started = std::time::Instant::now();
                    let fresh = loop {
                        match Conn::try_connect(&host, &owner, &machine) {
                            Ok(c) => break c,
                            Err(e) if started.elapsed() > Duration::from_secs(20) => {
                                return Err(CliError::transport(format!("reconnect after update failed: {e}")));
                            }
                            Err(_) => std::thread::sleep(Duration::from_millis(100)),
                        }
                    };
                    *conn.borrow_mut() = fresh;
                }
                Err(e) => return Err(map_mgr_err("update", e)),
            }
            let mut part = 0u32;
            let (runs, updated) = loop {
                let r = mgr.list(part).map_err(|e| map_infallible("services", e))?;
                if let Some(s) = r.services.iter().find(|s| s.name == name) {
                    break (s.program.to_vec(), s.updated);
                }
                if r.next <= part {
                    return Err(CliError::op(
                        "no_such_service",
                        format!("{name} not found after update"),
                    ));
                }
                part = r.next;
            };
            if runs != digest || !updated {
                return Err(CliError::op(
                    "verify_failed",
                    format!("{name} runs {}, expected {digest_hex}", hex(&runs)),
                ));
            }
            let data = json_obj(
                &[
                    ("service", json_escape(name)),
                    ("bytes", program.len().to_string()),
                    ("blake2s", json_escape(&digest_hex)),
                    ("updated", "true".into()),
                ],
                g.fields.as_deref(),
            );
            emit_ok(
                g,
                "remote.deploy",
                &data,
                None,
                &format!("deployed {name} ({} bytes, blake2s {digest_hex})\n", program.len()),
            );
            Ok(())
        }
        "shutdown" | "reboot" => {
            let mut mgr = manager::Client::<Channel, NoCap>::from(channel(on(manager::NAME)?));
            match mgr.shutdown(sub == "reboot") {
                Ok(_) | Err(CallError::Transport(TransportError::PeerGone)) => {
                    let data = json_obj(
                        &[("action", json_escape(sub)), ("accepted", "true".into())],
                        g.fields.as_deref(),
                    );
                    emit_ok(g, &format!("remote.{sub}"), &data, None, "the machine is going down\n");
                    Ok(())
                }
                Err(e) => Err(map_mgr_err(sub, e)),
            }
        }
        other => Err(CliError::usage(format!("unknown remote subcommand: {other}"))),
    }
}

fn parse_result_line(stdout: &str) -> Option<(u64, u64, u64, u64)> {
    for line in stdout.lines().rev() {
        if let Some(rest) = line.strip_prefix("RESULT:") {
            let (mut pass, mut fail, mut skipped, mut time) = (0, 0, 0, 0);
            for tok in rest.split_whitespace() {
                if let Some(v) = tok.strip_prefix("pass=") {
                    pass = v.parse().unwrap_or(0);
                } else if let Some(v) = tok.strip_prefix("fail=") {
                    fail = v.parse().unwrap_or(0);
                } else if let Some(v) = tok.strip_prefix("skipped=") {
                    skipped = v.parse().unwrap_or(0);
                } else if let Some(v) = tok.strip_prefix("time=") {
                    time = v.parse().unwrap_or(0);
                }
            }
            return Some((pass, fail, skipped, time));
        }
    }
    None
}

fn cmd_dev(g: &Globals, args: &[String]) -> Result<(), CliError> {
    let tool = args
        .first()
        .map(String::as_str)
        .ok_or_else(|| CliError::usage("usage: silica dev <test|bench|size|boot|landed|gc|check-docs> [args...]"))?;
    let script = match tool {
        "test" => "tools/test.sh",
        "bench" => "tools/bench.sh",
        "size" => "tools/size.sh",
        "boot" => "tools/boot.sh",
        "landed" => "tools/landed.sh",
        "gc" => "tools/gc.sh",
        "check-docs" => "tools/check-docs.sh",
        other => return Err(CliError::usage(format!("unknown dev tool: {other}"))),
    };
    let root =
        workshop_root().ok_or_else(|| CliError::op("not_found", "cannot locate workshop root (set SILICA_ROOT)"))?;
    let path = root.join(script);
    let out = Command::new(&path)
        .args(&args[1..])
        .current_dir(&root)
        .output()
        .map_err(|e| CliError::op("exec", format!("{}: {e}", path.display())))?;
    let code = out.status.code().unwrap_or(1);
    let stdout = String::from_utf8_lossy(&out.stdout).into_owned();
    let stderr = String::from_utf8_lossy(&out.stderr).into_owned();
    let mut pairs = vec![
        ("tool", json_escape(tool)),
        ("exit_code", code.to_string()),
        ("stdout", json_escape(&stdout)),
        ("stderr", json_escape(&stderr)),
    ];
    if let Some((pass, fail, skipped, time)) = parse_result_line(&stdout) {
        pairs.push(("pass", pass.to_string()));
        pairs.push(("fail", fail.to_string()));
        pairs.push(("skipped", skipped.to_string()));
        pairs.push(("time_secs", time.to_string()));
    }
    let data = json_obj(&pairs, g.fields.as_deref());
    let cmd_name = format!("dev.{tool}");
    if code == 0 {
        emit_ok(g, &cmd_name, &data, None, &stdout);
        Ok(())
    } else {
        if g.format == Format::Table {
            print!("{stdout}");
            eprint!("{stderr}");
        } else {
            println!(
                "{{\"ok\":false,\"schema_version\":{SCHEMA_VERSION},\"command\":{},\"data\":{data},\"error\":{{\"code\":\"tool_failed\",\"message\":\"{tool} exited with status {code}\"}}}}",
                json_escape(&cmd_name)
            );
        }
        std::process::exit(EXIT_OP as i32);
    }
}

fn run(raw_args: &[String]) -> (Globals, String, Result<(), CliError>) {
    let (g, args) = match parse_globals(raw_args) {
        Ok(x) => x,
        Err(e) => {
            let g = Globals {
                format: Globals::default_format(),
                fields: None,
                limit: None,
                quiet: false,
                timeout_secs: 30,
            };
            return (g, String::from("silica"), Err(e));
        }
    };
    let Some(cmd) = args.first().map(String::as_str) else {
        return (
            g,
            String::from("silica"),
            Err(CliError::usage(
                "usage: silica [--format json|ndjson|table] <schema|keygen|public|hash|remote|dev> ...",
            )),
        );
    };
    let rest = &args[1..];
    let res = match cmd {
        "schema" => cmd_schema(&g, rest),
        "keygen" => cmd_keygen(&g, rest),
        "public" => cmd_public(&g, rest),
        "hash" => cmd_hash(&g, rest),
        "remote" => cmd_remote(&g, rest),
        "dev" => cmd_dev(&g, rest),
        other => Err(CliError::usage(format!("unknown command: {other}"))),
    };
    (g, cmd.to_string(), res)
}

fn main() -> ExitCode {
    let raw: Vec<String> = std::env::args().skip(1).collect();
    let (g, cmd, res) = run(&raw);
    match res {
        Ok(()) => ExitCode::from(EXIT_OK),
        Err(e) => {
            emit_err(&g, &cmd, &e);
            ExitCode::from(e.exit)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_global_flags_and_preserves_dev_passthrough() {
        let raw: Vec<String> = [
            "--format",
            "json",
            "--fields",
            "name,state",
            "--limit",
            "5",
            "dev",
            "test",
            "--fast",
            "--quiet",
        ]
        .into_iter()
        .map(String::from)
        .collect();
        let (g, rest) = parse_globals(&raw).unwrap();
        assert_eq!(g.format, Format::Json);
        assert_eq!(g.fields.as_deref(), Some(&["name".into(), "state".into()][..]));
        assert_eq!(g.limit, Some(5));
        assert!(!g.quiet);
        assert_eq!(rest, vec!["dev", "test", "--fast", "--quiet"]);
    }

    #[test]
    fn json_obj_respects_fields_projection_and_escaping() {
        let out = json_obj(
            &[
                ("name", json_escape("a\"b\nc")),
                ("state", json_escape("running")),
                ("failures", "0".into()),
            ],
            Some(&["name".into(), "failures".into()]),
        );
        assert_eq!(out, "{\"name\":\"a\\\"b\\nc\",\"failures\":0}");
    }

    #[test]
    fn validates_elf_header_for_dry_run_deploy() {
        assert!(validate_elf_header(b"not an elf").is_err());
        let mut elf = vec![0u8; 64];
        elf[0..4].copy_from_slice(b"\x7fELF");
        elf[4] = 2;
        elf[5] = 1;
        assert!(validate_elf_header(&elf).is_ok());
    }

    #[test]
    fn semantic_exit_codes_for_policy_and_approval() {
        assert_eq!(
            map_session_err("send", CallError::Error(session::Error::NotAllowed)).exit,
            EXIT_REFUSED
        );
        assert_eq!(
            map_session_err("send", CallError::Error(session::Error::ApprovalRequired)).exit,
            EXIT_APPROVAL
        );
        assert_eq!(
            map_mgr_err("stop", CallError::Error(manager::Error::Refused)).exit,
            EXIT_REFUSED
        );
        assert_eq!(
            map_mgr_err("stop", CallError::Transport(TransportError::PeerGone)).exit,
            EXIT_TRANSPORT
        );
        assert_eq!(
            map_net_err("net", CallError::Error(net_tcp::Error::NotGranted)).exit,
            EXIT_REFUSED
        );
    }

    #[test]
    fn cli_schema_json_contains_exit_codes_and_commands() {
        let s = cli_schema_json();
        assert!(s.contains("\"approval_required\""));
        assert!(s.contains("\"remote deploy\""));
        assert!(s.contains("\"remote whoami\""));
    }

    #[test]
    fn parses_result_summary_line() {
        let sample = "docs: pass=1 fail=0\nRESULT: pass=574 fail=0 skipped=2 time=75\n";
        assert_eq!(parse_result_line(sample), Some((574, 0, 2, 75)));
    }
}
