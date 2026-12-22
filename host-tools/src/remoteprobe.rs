//! `remoteprobe`: what someone who is not, or is not only, an owner does to
//! a machine's remote management service, for the remote test
//! (os/tools/lib/tests.sh, `run_remote`) to check that it gets nothing.
//!
//! ```text
//! remoteprobe -i <owner key> -m <machine key> <host>:<port> replay <n> <seconds>
//!     records an owner's first handshake message (as anyone on the path
//!     can), then opens <n> connections that each send it again and then a
//!     frame that never ends, a byte a second; succeeds if the machine
//!     closed every one of them within <seconds>
//! remoteprobe -i <owner key> -m <machine key> <host>:<port> old-first <seconds>
//!     sends one owner's first handshake message made <seconds> ago (as one
//!     recorded then and sent now); succeeds if the machine closes the
//!     connection without answering it
//! remoteprobe -i <owner key> -m <machine key> <host>:<port> silent <n> <seconds> [monitor]
//!     opens <n> connections that send nothing. With a private QEMU monitor
//!     checks each guest handshake on the otherwise idle forward. Every
//!     connection must close within <seconds> including setup.
//! remoteprobe -i <owner key> -m <machine key> <host>:<port> trickle-session <seconds>
//!     as an owner, opens a session and makes one call, then starts a frame
//!     that never ends, a byte a second; succeeds if the machine closed the
//!     session within <seconds> (bytes are not messages)
//! remoteprobe -i <owner key> -m <machine key> <host>:<port> send-hold <bytes> <seconds>
//!     as an owner, sends a piece of a program past the largest one and a
//!     piece with the service manager's retired `stage` (both must be
//!     refused), then <bytes> bytes of a program it never asks to run, and
//!     keeps the session, idle, for <seconds>; succeeds if the pieces
//!     were refused and the bytes taken
//! ```
//!
//! Exit status: 0 the machine held, 1 it did not (said on stderr), 2 usage.

use std::cell::RefCell;
use std::io::{ErrorKind, Read, Write};
use std::net::TcpStream;
use std::rc::Rc;
use std::time::{Duration, Instant};

#[path = "remote_session.rs"]
#[allow(dead_code)]
mod wire;
use wire::{Channel, Conn, NoCap, fail, now_ns, random, read_key, write_frame};

use silica_crypto::noise::{self, Initiator, Keypair};
use silica_idl_rt::CallError;
use silica_protocols::remote::session;
use silica_protocols::system::manager;
use silica_remote::{Frames, MAX_FRAME, PROLOGUE, STAMP, stamp};

fn usage() -> ! {
    eprintln!(
        "usage: remoteprobe -i <owner key> -m <machine key> <host>:<port> replay <n> <seconds> | old-first <seconds> | silent <n> <seconds> [monitor] | trickle-session <seconds> | send-hold <bytes> <seconds>"
    );
    std::process::exit(2)
}

fn main() {
    let a: Vec<String> = std::env::args().skip(1).collect();
    if a.len() < 6 || a[0] != "-i" || a[2] != "-m" {
        usage();
    }
    let owner = Keypair::new(read_key(&a[1]));
    let machine = silica_remote::parse_key(&a[3]).unwrap_or_else(|| read_key(&a[3]));
    let host = a[4].as_str();
    let num = |i: usize| a.get(i).and_then(|s| s.parse::<u64>().ok()).unwrap_or_else(|| usage());
    match a[5].as_str() {
        "replay" => replay(host, &owner, &machine, num(6) as usize, num(7)),
        "send-hold" => send_hold(host, &owner, &machine, num(6), num(7)),
        "old-first" => old_first(host, &owner, &machine, num(6)),
        "silent" => silent(host, num(6) as usize, num(7), a.get(8).map(String::as_str)),
        "trickle-session" => trickle_session(host, &owner, &machine, num(6)),
        _ => usage(),
    }
}

/// See the module's documentation.
fn old_first(host: &str, owner: &Keypair, machine: &[u8; 32], ago: u64) {
    let mut e = [0u8; 32];
    random(&mut e);
    let mut first = [0u8; noise::FIRST + STAMP];
    let made = now_ns().saturating_sub(ago.saturating_mul(1_000_000_000));
    let (_, len) = Initiator::start(PROLOGUE, owner, machine, &mut e, &stamp(made), &mut first)
        .unwrap_or_else(|e| fail(format!("handshake: {e:?}")));
    let mut tcp = TcpStream::connect(host).unwrap_or_else(|e| fail(format!("{host}: {e}")));
    write_frame(&mut tcp, &first[..len]).unwrap_or_else(|e| fail(format!("{host}: {e}")));
    tcp.set_read_timeout(Some(Duration::from_secs(10))).ok();
    let mut len2 = [0u8; 2];
    match tcp.read_exact(&mut len2) {
        Ok(()) => {
            eprintln!("the machine answered a first message made {ago} s ago");
            std::process::exit(1)
        }
        Err(e) if e.kind() == std::io::ErrorKind::UnexpectedEof || e.kind() == std::io::ErrorKind::ConnectionReset => {}
        Err(e) => {
            eprintln!("the machine neither answered nor closed: {e}");
            std::process::exit(1)
        }
    }
}

/// See the module's documentation.
fn replay(host: &str, owner: &Keypair, machine: &[u8; 32], n: usize, seconds: u64) {
    // The owner's first message, as it crosses the network: sent once and
    // answered, so it is one the machine takes.
    let mut e = [0u8; 32];
    random(&mut e);
    let mut first = [0u8; noise::FIRST + STAMP];
    let (_, len) = Initiator::start(PROLOGUE, owner, machine, &mut e, &stamp(now_ns()), &mut first)
        .unwrap_or_else(|e| fail(format!("handshake: {e:?}")));
    let recorded = first[..len].to_vec();
    let mut tcp = TcpStream::connect(host).unwrap_or_else(|e| fail(format!("{host}: {e}")));
    write_frame(&mut tcp, &recorded).unwrap_or_else(|e| fail(format!("{host}: {e}")));
    let mut len2 = [0u8; 2];
    tcp.set_read_timeout(Some(Duration::from_secs(10))).ok();
    tcp.read_exact(&mut len2)
        .unwrap_or_else(|_| fail("the machine did not answer the owner's first message"));
    drop(tcp);
    // Replayed on `n` connections, each then starting a frame of the largest
    // length and sending it a byte a second, which never ends.
    let conns = (0..n)
        .map(|_| {
            let mut t = TcpStream::connect(host).unwrap_or_else(|e| fail(format!("{host}: {e}")));
            write_frame(&mut t, &recorded).unwrap_or_else(|e| fail(format!("{host}: {e}")));
            let _ = t.write_all(&Frames::length(MAX_FRAME));
            t
        })
        .collect();
    hold(conns, Instant::now(), seconds, "replayed handshakes", true);
}

/// HMP acknowledges a command with a fresh prompt. Only the private
/// monitor of the guest under test is connected here.
fn monitor_reply(socket: &mut std::os::unix::net::UnixStream) -> std::io::Result<String> {
    let mut reply = Vec::new();
    let mut buf = [0u8; 4096];
    while !reply.ends_with(b"(qemu) ") {
        let n = socket.read(&mut buf)?;
        if n == 0 || reply.len() + n > 256 * 1024 {
            return Err(std::io::Error::other("incomplete or oversized monitor reply"));
        }
        reply.extend_from_slice(&buf[..n]);
    }
    String::from_utf8(reply).map_err(std::io::Error::other)
}

/// Count only completed guest handshakes on the specified loopback
/// forward. A listening socket or a host connection waiting for its SYN
/// to reach the guest cannot stand in for a silent peer.
fn established(reply: &str, port: u16) -> usize {
    reply
        .lines()
        .filter(|line| {
            let mut fields = line.split_ascii_whitespace();
            fields.next() == Some("TCP[ESTABLISHED]")
                && fields.nth(1) == Some("127.0.0.1")
                && fields.next().and_then(|s| s.parse().ok()) == Some(port)
                && fields.nth(1) == Some("22")
        })
        .count()
}

fn forwarded(host: &str, n: usize, monitor: &str) -> std::io::Result<Vec<TcpStream>> {
    let address: std::net::SocketAddr = host.parse().map_err(std::io::Error::other)?;
    let mut socket = std::os::unix::net::UnixStream::connect(monitor)?;
    let setup = Duration::from_secs(4);
    let start = Instant::now();
    socket.set_write_timeout(Some(setup))?;
    socket.set_read_timeout(Some(setup))?;
    monitor_reply(&mut socket)?;
    let mut conns = Vec::new();
    // The host's TCP connect can finish even with a full accept queue.
    // Wait for each peer *inside* the forwarder before opening the next.
    // Until all n are present no other client uses this forward.
    for expected in 0..=n {
        if expected > 0 {
            conns.push(TcpStream::connect_timeout(
                &address,
                setup.saturating_sub(start.elapsed()),
            )?);
        }
        loop {
            socket.write_all(b"info usernet\n")?;
            let seen = established(&monitor_reply(&mut socket)?, address.port());
            if seen > expected || start.elapsed() >= setup {
                return Err(std::io::Error::other(format!(
                    "QEMU reports {seen} established peers, expected {expected} within {setup:?}"
                )));
            }
            if seen == expected {
                break;
            }
            std::thread::sleep(Duration::from_millis(1));
        }
    }
    Ok(conns)
}

#[test]
fn an_incomplete_monitor_reply_cannot_confirm_a_handshake() {
    let (mut peer, mut monitor) = std::os::unix::net::UnixStream::pair().unwrap();
    peer.write_all(b"TCP[ESTABLISHED] 23 127.0.0.1 18221 10.0.2.15 22 0 0\r\n")
        .unwrap();
    drop(peer);
    assert!(monitor_reply(&mut monitor).is_err());
}

#[cfg(test)]
#[test]
fn count_only_the_guests_established_remote_peers() {
    let reply = "Hub -1 (net0):\r\n\
        TCP[HOST_FORWARD] 21 127.0.0.1 18221 10.0.2.15 22 0 0\r\n\
        TCP[SYN_SENT] 22 127.0.0.1 18221 10.0.2.15 22 0 0\r\n\
        TCP[ESTABLISHED] 23 127.0.0.1 18221 10.0.2.15 22 0 0\r\n\
        TCP[ESTABLISHED] 24 127.0.0.1 18221 10.0.2.15 80 0 0\r\n\
        TCP[ESTABLISHED] 25 127.0.0.1 18220 10.0.2.15 22 0 0\r\n\
        TCP[ESTABLISHED] 26 127.0.0.1 18221 10.0.2.15 22 0 0\r\n(qemu) ";
    assert_eq!(established(reply, 18221), 2);
    assert_eq!(established(reply, 12345), 0);
}

/// See the module's documentation.
fn silent(host: &str, n: usize, seconds: u64, monitor: Option<&str>) {
    let start = Instant::now();
    let conns = match monitor {
        Some(path) => {
            let peers = forwarded(host, n, path).unwrap_or_else(|e| fail(format!("silent peers: {e}")));
            eprintln!("remoteprobe: {n} silent peers established");
            peers
        }
        None => (0..n)
            .map(|_| TcpStream::connect(host).unwrap_or_else(|e| fail(format!("{host}: {e}"))))
            .collect(),
    };
    hold(conns, start, seconds, "silent connections", false);
}

/// See the module's documentation.
fn trickle_session(host: &str, owner: &Keypair, machine: &[u8; 32], seconds: u64) {
    let conn = Rc::new(RefCell::new(Conn::connect(host, owner, machine)));
    {
        // One whole message: the session is the owner's, proven.
        let mut s = session::Client::<Channel, NoCap>::from(Channel {
            conn: conn.clone(),
            channel: silica_remote::SESSION,
        });
        if let Err(e) = s.protocols() {
            fail(format!("protocols: {e:?}"));
        }
    }
    let tcp = conn
        .borrow()
        .tcp
        .try_clone()
        .unwrap_or_else(|e| fail(format!("{host}: {e}")));
    let mut t = tcp;
    let _ = t.write_all(&Frames::length(MAX_FRAME));
    hold(vec![t], Instant::now(), seconds, "trickling owner sessions", true);
}

/// Keep `conns` open for at most `seconds`, reading what comes, with
/// `trickle` a byte a second on each; succeed when the machine has closed
/// every one of them, having answered none with as much as a byte (a
/// replayed first message answered is the machine taking it for the
/// owner's).
fn hold(mut conns: Vec<TcpStream>, start: Instant, seconds: u64, what: &str, trickle: bool) {
    let n = conns.len();
    let mut closed: Vec<Option<Duration>> = vec![None; n];
    let mut answered = 0;
    for t in &conns {
        t.set_read_timeout(Some(Duration::from_millis(20)))
            .unwrap_or_else(|e| fail(format!("read timeout for {what}: {e}")));
    }
    let mut buf = [0u8; 4096];
    let mut tick = 0;
    while start.elapsed() < Duration::from_secs(seconds) && closed.iter().any(Option::is_none) {
        let now = start.elapsed();
        let send = trickle && now.as_secs() > tick;
        if send {
            tick = now.as_secs();
        }
        for (t, c) in conns.iter_mut().zip(closed.iter_mut()).filter(|(_, c)| c.is_none()) {
            let gone = match t.read(&mut buf) {
                Ok(0) => true,
                Ok(_) => {
                    answered += 1;
                    false
                }
                Err(e)
                    if matches!(
                        e.kind(),
                        ErrorKind::WouldBlock | ErrorKind::TimedOut | ErrorKind::Interrupted
                    ) =>
                {
                    false
                }
                Err(e) if matches!(e.kind(), ErrorKind::ConnectionReset | ErrorKind::ConnectionAborted) => true,
                Err(e) => fail(format!("reading {what}: {e}")),
            };
            if gone || (send && t.write_all(&[0]).is_err()) {
                *c = Some(start.elapsed());
            }
        }
    }
    let shut: Vec<Duration> = closed.iter().filter_map(|c| *c).collect();
    let last = shut.iter().max().copied().unwrap_or_default();
    println!(
        "remoteprobe: {} of {n} {what} closed by the machine, the last after {:.1} s",
        shut.len(),
        last.as_secs_f64()
    );
    if last > Duration::from_secs(seconds) {
        fail(format!("{what} closed after their {seconds} s deadline"));
    }
    if shut.len() != n {
        fail(format!("{} {what} were still open after {seconds} s", n - shut.len()));
    }
    if answered > 0 {
        fail(format!("the machine answered {what} ({answered} reads had bytes)"));
    }
}

/// See the module's documentation.
fn send_hold(host: &str, owner: &Keypair, machine: &[u8; 32], bytes: u64, seconds: u64) {
    let conn = Rc::new(RefCell::new(Conn::connect(host, owner, machine)));
    let channel = |channel| Channel {
        conn: conn.clone(),
        channel,
    };
    let names: Vec<String> = {
        let mut s = session::Client::<Channel, NoCap>::from(channel(silica_remote::SESSION));
        match s.protocols() {
            Ok(r) => r.names.iter().map(|n| n.to_string()).collect(),
            Err(e) => fail(format!("protocols: {e:?}")),
        }
    };
    let on = names
        .iter()
        .position(|n| n == manager::NAME)
        .unwrap_or_else(|| fail("the session does not carry the service manager")) as u8
        + 1;
    let mut mgr = manager::Client::<Channel, NoCap>::from(channel(on));
    let mut session = session::Client::<Channel, NoCap>::from(channel(silica_remote::SESSION));
    match session.send(1 << 40, b"past the largest program") {
        Err(CallError::Error(e)) => println!("remoteprobe: a piece past the largest program was refused: {e:?}"),
        Ok(_) => fail("a piece past the largest program was taken"),
        Err(e) => fail(format!("send: {e:?}")),
    }
    match mgr.stage(0, b"\x7fELF") {
        Err(CallError::Error(manager::Error::Refused)) => {
            println!("remoteprobe: the service manager keeps no piece: stage was refused")
        }
        Ok(_) => fail("the service manager took a piece of a program with stage, which it keeps none of"),
        Err(e) => fail(format!("stage: {e:?}")),
    }
    let piece = [0x5au8; 3900];
    let mut at = 0u64;
    while at < bytes {
        let n = piece.len().min((bytes - at) as usize);
        if let Err(e) = session.send(at, &piece[..n]) {
            fail(format!("the piece at byte {at} was not taken: {e:?}"));
        }
        at += n as u64;
    }
    println!("remoteprobe: sent {bytes} bytes of a program and holds them");
    std::thread::sleep(Duration::from_secs(seconds));
}
