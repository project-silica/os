use std::net::UdpSocket;
use std::process::exit;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

const EPOCH: u64 = 2_208_988_800;

fn now(ahead: f64) -> u64 {
    let t = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .expect("the host's clock is before 1970")
        .as_secs_f64()
        + ahead;
    let secs = t.floor();
    let frac = ((t - secs) * 4_294_967_296.0) as u64;
    ((secs as u64 + EPOCH) & 0xFFFF_FFFF) << 32 | frac
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let (Some(port), Some(ahead)) = (
        args.get(1).and_then(|p| p.parse::<u16>().ok()),
        args.get(2).and_then(|a| a.parse::<f64>().ok()),
    ) else {
        eprintln!("usage: sntpd <port> <seconds ahead> [bad=<n>]");
        exit(2);
    };
    let mut bad = match args
        .get(3)
        .map(|a| a.strip_prefix("bad=").and_then(|n| n.parse::<u32>().ok()))
    {
        None => 0,
        Some(Some(n)) => n,
        Some(None) => {
            eprintln!("usage: sntpd <port> <seconds ahead> [bad=<n>]");
            exit(2);
        }
    };
    let socket = UdpSocket::bind(("127.0.0.1", port)).unwrap_or_else(|e| {
        eprintln!("sntpd: cannot listen on 127.0.0.1:{port}: {e}");
        exit(1);
    });
    let mut q = [0u8; 512];
    let mut answered = 0u32;
    loop {
        let (n, peer) = match socket.recv_from(&mut q) {
            Ok(r) => r,
            Err(e) => {
                eprintln!("sntpd: {e}");
                exit(1);
            }
        };
        let mut received = now(ahead);
        if n < 48 || q[0] & 7 != 3 {
            continue;
        }
        let carried = u64::from_be_bytes(q[40..48].try_into().expect("eight bytes"));
        let host = now(0.0) >> 32;
        let clock = (carried >> 32).abs_diff(host) < 60 || (carried >> 32).abs_diff(now(ahead) >> 32) < 60;
        println!(
            "sntpd: a question from port {} carries {}",
            peer.port(),
            if clock {
                "the clock"
            } else {
                "a number that is not the clock"
            }
        );
        let mut what = "answered";
        let mut transmit = now(ahead);
        if bad > 0 {
            bad -= 1;
            if answered.is_multiple_of(2) {
                let mut forged = [0u8; 48];
                forged[0] = 4 << 3 | 4;
                forged[1] = 1;
                forged[24..32].copy_from_slice(&(carried ^ 0x5A5A_5A5A).to_be_bytes());
                let decade = now(ahead + 10.0 * 365.0 * 86_400.0);
                forged[32..40].copy_from_slice(&decade.to_be_bytes());
                forged[40..48].copy_from_slice(&decade.to_be_bytes());
                let _ = socket.send_to(&forged, peer);
                println!("sntpd: forged an answer with another origin, ten years ahead");
                std::thread::sleep(Duration::from_millis(1500));
                received = now(ahead);
                transmit = received;
                what = "answered late (1.5 s, a bad answer)";
            } else {
                transmit = received - (1 << 32);
                what = "answered with times that cannot be (a bad answer)";
            }
        }
        let mut reply = [0u8; 48];
        reply[0] = 4 << 3 | 4;
        reply[1] = 1;
        reply[2] = 6;
        reply[3] = -20i8 as u8;
        reply[12..16].copy_from_slice(b"TEST");
        reply[24..32].copy_from_slice(&q[40..48]);
        reply[32..40].copy_from_slice(&received.to_be_bytes());
        reply[40..48].copy_from_slice(&transmit.to_be_bytes());
        if let Err(e) = socket.send_to(&reply, peer) {
            eprintln!("sntpd: cannot answer {peer}: {e}");
            continue;
        }
        answered += 1;
        println!("sntpd: {what} {peer}");
    }
}
