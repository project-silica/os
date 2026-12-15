//! `silica-remote`: manage a Silica machine from another one.
//!
//! ```text
//! silica-remote keygen <key file>       make an owner's key; print its public half
//! silica-remote public <key file>       print the public half of a key
//! silica-remote hash <program>          the BLAKE2s-256 of a program, as `services` shows it
//! silica-remote -i <key file> -m <machine key> <host>[:<port>] <command>...
//!
//!   services                  every service: state, failures, provides, program
//!   describe <service>        what it holds and what its threads are doing
//!   log <service>             its log;  logs: every log there is
//!   memory                    the machine's memory, free and held
//!   start|stop|restart <service>
//!   update <service> <program> run the service on a new program (an ELF file)
//!   revert <service>          back to the program the machine booted with
//!   system                    the system as it is installed: its two slots
//!   update-system <slot image> a new system (`silica-image --slot`) into the
//!                             slot that does not run, on trial from the next
//!                             boot: kept if it comes up, else the one before
//!   revert-system             the system before the last update, on trial
//!   install <bundle>          a signed bundle (a `silica-pkg` directory: manifest,
//!                             sig, files/) into the package store; only the
//!                             files it lacks are sent; it replaces the bundles
//!                             of its name (an earlier build) (a line naming `packages`)
//!   packages                  the bundles the package store holds
//!   shutdown | reboot
//! ```
//!
//! The owner's key is a file of 64 hexadecimal digits (`keygen` makes one,
//! readable by its owner alone); the machine's public key is given as its
//! 64 digits or a file holding them (the machine prints it when its remote
//! service starts). A session is a Noise IK handshake to that key and then
//! the machine's own protocols (`silica.remote.Session`'s page): this tool
//! is one client of them, written on the generated bindings, as the
//! machine's shell is another.
//!
//! Exit status: 0 done, 1 refused or failed (said on stderr), 2 usage.

use std::cell::RefCell;
use std::io::Write;
use std::path::Path;
use std::process::exit;
use std::rc::Rc;
use std::time::Duration;

#[path = "remote_session.rs"]
mod wire;
use wire::{Channel, Conn, NoCap, SentFrames, fail, printable, random, read_key};

use silica_crypto::noise::Keypair;
use silica_idl_rt::{CallError, TransportError};
use silica_protocols::log::reader;
use silica_protocols::pkg::store as pkg_store;
use silica_protocols::remote::session;
use silica_protocols::system::manager;
use silica_protocols::system::slots;

fn usage() -> ! {
    eprintln!(
        "usage: silica-remote keygen <key file> | public <key file> | hash <program> |\n       \
         silica-remote -i <key file> -m <machine key> <host>[:<port>] <command>...\n       \
         commands: services | describe <s> | log <s> | logs | memory | start <s> | stop <s> |\n       \
         restart <s> | update <s> <program> | revert <s> | system | update-system <slot image> | install <bundle> | packages |
       
         revert-system | shutdown | reboot"
    );
    exit(2)
}

/// The bytes of a new system sent before each `write` of them.
const CHUNK: usize = 1 << 20;

fn text(key: &[u8; 32]) -> String {
    String::from_utf8_lossy(&silica_remote::key_text(key)).into_owned()
}

fn hex(b: &[u8]) -> String {
    b.iter().map(|x| format!("{x:02x}")).collect()
}

fn or_fail<T, E: std::fmt::Debug>(what: &str, r: Result<T, CallError<E>>) -> T {
    r.unwrap_or_else(|e| match e {
        CallError::Error(e) => fail(format!("{what}: refused: {e:?}")),
        CallError::Transport(t) => fail(format!("{what}: {t}")),
    })
}

fn keygen(path: &str) {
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
        .unwrap_or_else(|e| fail(format!("{path}: {e}")));
    f.write_all(&text_secret)
        .unwrap_or_else(|e| fail(format!("{path}: {e}")));
    println!("{}", text(&Keypair::new(secret).public));
}

fn main() {
    let mut args: Vec<String> = std::env::args().skip(1).collect();
    match args.first().map(String::as_str) {
        Some("keygen") if args.len() == 2 => return keygen(&args[1]),
        Some("public") if args.len() == 2 => return println!("{}", text(&Keypair::new(read_key(&args[1])).public)),
        Some("hash") if args.len() == 2 => {
            let program = std::fs::read(&args[1]).unwrap_or_else(|e| fail(format!("{}: {e}", args[1])));
            return println!("{}", hex(&silica_crypto::blake2s::hash(&[&program])));
        }
        _ => {}
    }
    let (mut owner, mut machine) = (None, None);
    while args.len() >= 2 && args[0].starts_with('-') {
        let value = args.remove(1);
        match args.remove(0).as_str() {
            "-i" => owner = Some(value),
            "-m" => machine = Some(value),
            _ => usage(),
        }
    }
    let (Some(owner), Some(machine)) = (owner, machine) else {
        usage()
    };
    if args.len() < 2 {
        usage();
    }
    let owner = Keypair::new(read_key(&owner));
    let machine = silica_remote::parse_key(&machine).unwrap_or_else(|| read_key(&machine));
    let host = args.remove(0);
    let conn = Rc::new(RefCell::new(Conn::connect(&host, &owner, &machine)));
    let channel = |channel| Channel {
        conn: conn.clone(),
        channel,
    };
    // Which channel carries which protocol: the machine says.
    let names: Vec<String> = {
        let mut s = session::Client::<Channel, NoCap>::from(channel(silica_remote::SESSION));
        let reply = or_fail("protocols", s.protocols());
        reply.names.iter().map(|n| n.to_string()).collect()
    };
    let on = |name: &str| -> u8 {
        let i = names
            .iter()
            .position(|n| n == name)
            .unwrap_or_else(|| fail(format!("the machine's session does not carry {name}")));
        i as u8 + 1
    };
    let mut mgr = manager::Client::<Channel, NoCap>::from(channel(on(manager::NAME)));
    let mut log = reader::Client::<Channel, NoCap>::from(channel(on(reader::NAME)));
    let command: Vec<&str> = args.iter().map(String::as_str).collect();
    match command[..] {
        ["services"] => {
            println!(
                "{:<14} {:<8} {:>8}  {:<24} program",
                "service", "state", "failures", "provides"
            );
            let mut part = 0;
            loop {
                let reply = or_fail("services", mgr.list(part));
                for s in reply.services.iter() {
                    let state = match s.state {
                        manager::State::Running => "running",
                        manager::State::Stopped => "stopped",
                        manager::State::Failed => "failed",
                        _ => "?",
                    };
                    let program = format!(
                        "{}{}",
                        hex(&s.program[..s.program.len().min(8)]),
                        if s.updated { " (updated)" } else { "" }
                    );
                    println!(
                        "{:<14} {:<8} {:>8}  {:<24} {}",
                        printable(s.name),
                        state,
                        s.failures,
                        printable(s.provides),
                        program
                    );
                }
                if reply.next <= part {
                    break;
                }
                part = reply.next;
            }
        }
        ["describe", name] => {
            let mut from = 0;
            loop {
                let reply = or_fail("describe", mgr.describe(name, from));
                print!("{}", printable(reply.text));
                if reply.next <= from {
                    break;
                }
                from = reply.next;
            }
        }
        ["logs"] => {
            let mut part = 0;
            loop {
                let reply = or_fail("logs", log.sources(part));
                for s in reply.sources.iter() {
                    println!("{:<32} {:>10} bytes written", printable(s.name), s.written);
                }
                if reply.next <= part {
                    break;
                }
                part = reply.next;
            }
        }
        ["log", name] => {
            let mut from = 0;
            loop {
                let reply = or_fail("log", log.read(name, from));
                print!("{}", printable(reply.text));
                if reply.text.is_empty() || reply.next <= from {
                    break;
                }
                from = reply.next;
            }
        }
        ["memory"] => {
            let m = or_fail("memory", mgr.memory());
            println!("free {} KiB, held by services {} KiB", m.free >> 10, m.held >> 10);
        }
        ["start", name] => drop(or_fail("start", mgr.start(name))),
        ["stop", name] => drop(or_fail("stop", mgr.stop(name))),
        ["restart", name] => drop(or_fail("restart", mgr.restart(name))),
        ["revert", name] => drop(or_fail("revert", mgr.revert(name))),
        ["update", name, path] => {
            let program = std::fs::read(path).unwrap_or_else(|e| fail(format!("{path}: {e}")));
            or_fail("send", wire::send_program(&conn, &program));
            match mgr.update(name, program.len() as u64) {
                Ok(_) => {}
                // Updating the session's own service, or the network stack,
                // ends this session with it: a new one asks what runs.
                Err(CallError::Transport(TransportError::PeerGone)) => {
                    eprintln!("update: session ended, reconnecting to verify the running program");
                    let started = std::time::Instant::now();
                    let fresh = loop {
                        match Conn::try_connect(&host, &owner, &machine) {
                            Ok(c) => break c,
                            Err(e) if started.elapsed() > Duration::from_secs(20) => fail(format!(
                                "the session ended with the update, and no new one was answered in 20 s: {e}"
                            )),
                            Err(_) => std::thread::sleep(Duration::from_millis(100)),
                        }
                    };
                    *conn.borrow_mut() = fresh;
                }
                Err(e) => or_fail("update", Err::<(), _>(e)),
            }
            // What runs now is what was sent: the machine's hash of it.
            let want = silica_crypto::blake2s::hash(&[&program]);
            let mut part = 0;
            let (runs, updated) = loop {
                let reply = or_fail("services", mgr.list(part));
                if let Some(s) = reply.services.iter().find(|s| s.name == name) {
                    break (s.program.to_vec(), s.updated);
                }
                if reply.next <= part {
                    fail(format!("{name} is not among the machine's services"));
                }
                part = reply.next;
            };
            if runs != want || !updated {
                fail(format!(
                    "{name} runs program {} after the update, not the one sent ({})",
                    hex(&runs),
                    hex(&want)
                ));
            }
            println!(
                "{name} runs the program sent: {} bytes, BLAKE2s {}, until the next reboot (an update is not kept on disk yet)",
                program.len(),
                hex(&want)
            );
        }
        ["system"] => {
            let mut s = slots::Client::<Channel, NoCap>::from(channel(on(slots::NAME)));
            let r = or_fail("system", s.status());
            for (i, slot) in r.slots.iter().enumerate() {
                let mut what = Vec::new();
                if i == usize::from(r.running) {
                    what.push("runs".to_string());
                }
                if i == usize::from(r.active) {
                    what.push("active".to_string());
                } else if r.trial {
                    what.push(format!("on trial, {} boots left", r.tries));
                }
                match slot.system {
                    true => println!(
                        "slot {i}: epoch {}, {} of {} MiB {}",
                        slot.epoch,
                        slot.bytes >> 20,
                        slot.size >> 20,
                        what.join(", ")
                    ),
                    false => println!("slot {i}: no system, {} MiB {}", slot.size >> 20, what.join(", ")),
                }
            }
        }
        ["update-system", path] => {
            let image = std::fs::read(path).unwrap_or_else(|e| fail(format!("{path}: {e}")));
            let mut s = slots::Client::<Channel, NoCap>::from(channel(on(slots::NAME)));
            or_fail("update-system", s.begin(image.len() as u64));
            let mut w = slots::Client::<SentFrames, NoCap>::from(SentFrames(channel(on(slots::NAME))));
            for (k, chunk) in image.chunks(CHUNK).enumerate() {
                or_fail("send", wire::send_program(&conn, chunk));
                or_fail("update-system", w.write((k * CHUNK) as u64, NoCap, chunk.len() as u32));
            }
            let r = or_fail("update-system", s.commit());
            println!(
                "the new system ({} bytes, epoch {}) is on trial from the next boot: kept if it comes up, else the system before boots again",
                image.len(),
                r.epoch
            );
        }
        ["install", dir] => install(&conn, on(pkg_store::NAME), Path::new(dir)),
        ["packages"] => {
            let mut s = pkg_store::Client::<Channel, NoCap>::from(channel(on(pkg_store::NAME)));
            let mut from = 0;
            loop {
                let r = or_fail("packages", s.list(from));
                for b in r.bundles.iter() {
                    println!(
                        "{} {} files, {} bytes, {}",
                        printable(b.name),
                        b.files,
                        b.bytes,
                        hex(b.id)
                    );
                }
                if r.next == 0 || r.next <= from {
                    break;
                }
                from = r.next;
            }
        }
        ["revert-system"] => {
            let mut s = slots::Client::<Channel, NoCap>::from(channel(on(slots::NAME)));
            or_fail("revert-system", s.revert());
            println!("the system before is on trial from the next boot");
        }
        ["shutdown"] | ["reboot"] => match mgr.shutdown(command[0] == "reboot") {
            // Answered once accepted; the machine then goes down (and the
            // session with it). An older machine answered only a refusal,
            // and the session ended as it went: the same news.
            Ok(_) | Err(CallError::Transport(TransportError::PeerGone)) => println!("the machine is going down"),
            Err(e) => fail(format!("{}: {e:?}", command[0])),
        },
        _ => usage(),
    }
}

/// `install <bundle>`: take the signed bundle in directory `dir` (its
/// `manifest`, `sig`, and `files/`, as `silica-pkg` packs it) into the
/// machine's package store, sending only the files it lacks. The machine
/// checks the signature against its own keys and every file against the
/// manifest; this side is trusted with nothing. A bundle the store holds
/// already is taken in again at no cost (no file is missing). It replaces
/// every other bundle of its name.
fn install(conn: &Rc<RefCell<Conn>>, store: u8, dir: &Path) {
    let read = |p: &Path| std::fs::read(p).unwrap_or_else(|e| fail(format!("{}: {e}", p.display())));
    let manifest = read(&dir.join("manifest"));
    let sig = read(&dir.join("sig"));
    let parsed = silica_pkg::Manifest::parse(manifest.as_slice())
        .unwrap_or_else(|e| fail(format!("{}: not a bundle manifest: {e:?}", dir.display())));
    let name = parsed.name().to_string();
    let files: Vec<(String, u64)> = parsed.files().map(|f| (f.path.to_string(), f.size)).collect();
    let mut s = pkg_store::Client::<Channel, NoCap>::from(Channel {
        conn: conn.clone(),
        channel: store,
    });
    let mut w = pkg_store::Client::<SentFrames, NoCap>::from(SentFrames(Channel {
        conn: conn.clone(),
        channel: store,
    }));
    let begun = [manifest.as_slice(), sig.as_slice()].concat();
    or_fail("send", wire::send_program(conn, &begun));
    let id = or_fail("install", w.begin(NoCap, manifest.len() as u32)).id.to_vec();
    let (mut from, mut sent, mut bytes) = (0u32, 0usize, 0u64);
    loop {
        let need = or_fail("install", s.need(from));
        if !need.missing {
            break;
        }
        let (path, size) = files.get(need.index as usize).unwrap_or_else(|| {
            fail(format!(
                "the machine asks for file {}, which {name} does not have",
                need.index
            ))
        });
        let data = read(&dir.join("files").join(path));
        if data.len() as u64 != *size {
            fail(format!("{path}: {} bytes, the manifest says {size}", data.len()));
        }
        let pieces: Vec<&[u8]> = if data.is_empty() {
            vec![&[]]
        } else {
            data.chunks(CHUNK).collect()
        };
        for (k, piece) in pieces.iter().enumerate() {
            or_fail("send", wire::send_program(conn, piece));
            or_fail(
                "install",
                w.put(need.index, NoCap, piece.len() as u32, k + 1 == pieces.len()),
            );
        }
        sent += 1;
        bytes += *size;
        from = need.index + 1;
    }
    let committed = or_fail("install", s.commit());
    if committed.id != id.as_slice() {
        fail(format!(
            "the store took in {}, not {name} ({})",
            hex(committed.id),
            hex(&id)
        ));
    }
    println!(
        "{name} is installed ({}): {sent} of {} files sent, {bytes} bytes",
        hex(&id),
        files.len()
    );
    // It replaces any other bundle of its name (an earlier build of it), so
    // what the machine runs under that name is the one just installed; the
    // files only those named are then freed.
    let mut older = Vec::new();
    let mut from = 0;
    loop {
        let r = or_fail("install", s.list(from));
        for b in r.bundles.iter() {
            if b.name == name && b.id != id.as_slice() {
                older.push(b.id.to_vec());
            }
        }
        if r.next == 0 || r.next <= from {
            break;
        }
        from = r.next;
    }
    for old in &older {
        or_fail("install", s.remove(old));
        println!("{name} ({}) it replaces is removed", hex(old));
    }
    if !older.is_empty() {
        let freed = or_fail("install", s.collect());
        println!("{} files no bundle names are freed, {} bytes", freed.files, freed.bytes);
    }
}
