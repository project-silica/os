//! Ensure an interactive QEMU GTK desktop window presents at least the
//! requested guest framebuffer resolution (`--resolution WxH`) on X11 /
//! XWayland desktops.
//!
//! Upstream QEMU's GTK frontend opens a `640x480` placeholder window before
//! OVMF initializes `virtio-gpu`, and window managers (such as KWin) send a
//! `ConfigureNotify(640x480)` that overwrites `virtio-gpu`'s `xres`/`yres`.
//! This host helper matches QEMU's exact top-level X11 window by `_NET_WM_PID`,
//! resizes it as soon as it maps, measures any GTK menubar chrome overhead
//! directly from QEMU's `screendump` (zero hardcoded pixel offsets), and
//! verifies the live guest scanout reaches `WxH`.
#![forbid(unsafe_code)]

use std::env;
use std::fs;
use std::io::{Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::thread;
use std::time::{Duration, Instant};

/// Parse a `DISPLAY` string (e.g. `:1`, `:1.0`, `unix:1`) into its local
/// `/tmp/.X11-unix/X<n>` socket path and display number string.
fn parse_display(display: &str) -> Option<(PathBuf, String)> {
    let rest = display.strip_prefix("unix").unwrap_or(display);
    let after_colon = rest.strip_prefix(':')?;
    let num = after_colon.split('.').next()?;
    if num.is_empty() || !num.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    Some((PathBuf::from(format!("/tmp/.X11-unix/X{num}")), num.to_owned()))
}

/// Read an MIT-MAGIC-COOKIE-1 entry for `display_num` from `$XAUTHORITY` or
/// `$HOME/.Xauthority`, if present.
fn read_xauth(display_num: &str) -> Option<(Vec<u8>, Vec<u8>)> {
    let path = env::var_os("XAUTHORITY")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| env::var_os("HOME").map(|h| PathBuf::from(h).join(".Xauthority")))?;
    let bytes = fs::read(path).ok()?;
    parse_xauth(&bytes, display_num)
}

fn parse_xauth(bytes: &[u8], display_num: &str) -> Option<(Vec<u8>, Vec<u8>)> {
    let mut i = 0usize;
    let mut fallback: Option<(Vec<u8>, Vec<u8>)> = None;
    while i + 2 <= bytes.len() {
        let family = u16::from_be_bytes([bytes[i], bytes[i + 1]]);
        i += 2;
        let read_field = |pos: &mut usize| -> Option<&[u8]> {
            if *pos + 2 > bytes.len() {
                return None;
            }
            let len = u16::from_be_bytes([bytes[*pos], bytes[*pos + 1]]) as usize;
            *pos += 2;
            let end = pos.checked_add(len)?;
            let slice = bytes.get(*pos..end)?;
            *pos = end;
            Some(slice)
        };
        let _addr = read_field(&mut i)?;
        let num = read_field(&mut i)?;
        let name = read_field(&mut i)?;
        let data = read_field(&mut i)?;
        if name != b"MIT-MAGIC-COOKIE-1" {
            continue;
        }
        // FamilyLocal (256) or FamilyWild (65535) matching this display number.
        if (family == 256 || family == 65535) && (num.is_empty() || num == display_num.as_bytes()) {
            return Some((name.to_vec(), data.to_vec()));
        }
        if num == display_num.as_bytes() && fallback.is_none() {
            fallback = Some((name.to_vec(), data.to_vec()));
        }
    }
    fallback
}

/// Minimal pure-Rust little-endian X11 wire client over a local Unix socket.
struct X11 {
    stream: UnixStream,
    root: u32,
    seq: u16,
}

impl X11 {
    fn connect(display: &str) -> Result<Self, String> {
        let (sock_path, display_num) =
            parse_display(display).ok_or_else(|| format!("unsupported DISPLAY {display:?}"))?;
        let mut stream =
            UnixStream::connect(&sock_path).map_err(|e| format!("connect {}: {e}", sock_path.display()))?;
        stream.set_read_timeout(Some(Duration::from_secs(2))).ok();
        stream.set_write_timeout(Some(Duration::from_secs(2))).ok();

        let (auth_name, auth_data) = read_xauth(&display_num).unwrap_or_default();
        let mut setup = Vec::with_capacity(12 + auth_name.len() + auth_data.len() + 8);
        setup.push(b'l'); // LSB-first
        setup.push(0);
        setup.extend_from_slice(&11u16.to_le_bytes());
        setup.extend_from_slice(&0u16.to_le_bytes());
        setup.extend_from_slice(&(auth_name.len() as u16).to_le_bytes());
        setup.extend_from_slice(&(auth_data.len() as u16).to_le_bytes());
        setup.extend_from_slice(&0u16.to_le_bytes());
        setup.extend_from_slice(&auth_name);
        setup.resize((setup.len() + 3) & !3, 0);
        setup.extend_from_slice(&auth_data);
        setup.resize((setup.len() + 3) & !3, 0);
        stream.write_all(&setup).map_err(|e| format!("x11 setup write: {e}"))?;

        let mut hdr = [0u8; 8];
        stream
            .read_exact(&mut hdr)
            .map_err(|e| format!("x11 setup header: {e}"))?;
        let extra_words = u16::from_le_bytes([hdr[6], hdr[7]]) as usize;
        let mut body = vec![0u8; extra_words * 4];
        stream
            .read_exact(&mut body)
            .map_err(|e| format!("x11 setup body: {e}"))?;
        if hdr[0] != 1 {
            let reason_len = usize::from(hdr[1]).min(body.len());
            let reason = String::from_utf8_lossy(&body[..reason_len]);
            return Err(format!("x11 setup refused (status {}): {reason}", hdr[0]));
        }
        if body.len() < 32 {
            return Err("x11 setup reply too short".into());
        }
        let vendor_len = u16::from_le_bytes([body[16], body[17]]) as usize;
        let num_formats = usize::from(body[21]);
        let vendor_padded = (vendor_len + 3) & !3;
        let screen_off = 32 + vendor_padded + num_formats * 8;
        if screen_off + 4 > body.len() {
            return Err("x11 setup missing screen root".into());
        }
        let root = u32::from_le_bytes(body[screen_off..screen_off + 4].try_into().unwrap());
        Ok(Self { stream, root, seq: 0 })
    }

    fn next_seq(&mut self) -> u16 {
        self.seq = self.seq.wrapping_add(1);
        self.seq
    }

    fn read_reply(&mut self, want_seq: u16) -> Result<Vec<u8>, String> {
        loop {
            let mut pkt = [0u8; 32];
            self.stream.read_exact(&mut pkt).map_err(|e| format!("x11 read: {e}"))?;
            let kind = pkt[0];
            let seq = u16::from_le_bytes([pkt[2], pkt[3]]);
            match kind {
                0 => {
                    if seq == want_seq {
                        return Err(format!(
                            "x11 error code={} major={} minor={}",
                            pkt[1],
                            pkt[10],
                            u16::from_le_bytes([pkt[8], pkt[9]])
                        ));
                    }
                }
                1 => {
                    let extra_words = u32::from_le_bytes([pkt[4], pkt[5], pkt[6], pkt[7]]) as usize;
                    let mut out = Vec::with_capacity(32 + extra_words * 4);
                    out.extend_from_slice(&pkt);
                    if extra_words > 0 {
                        let start = out.len();
                        out.resize(start + extra_words * 4, 0);
                        self.stream
                            .read_exact(&mut out[start..])
                            .map_err(|e| format!("x11 reply payload: {e}"))?;
                    }
                    if seq == want_seq {
                        return Ok(out);
                    }
                }
                _ => {
                    // Event (always 32 bytes unless GenericEvent 35).
                    if kind == 35 {
                        let extra_words = u32::from_le_bytes([pkt[4], pkt[5], pkt[6], pkt[7]]) as usize;
                        if extra_words > 0 {
                            let mut discard = vec![0u8; extra_words * 4];
                            self.stream
                                .read_exact(&mut discard)
                                .map_err(|e| format!("x11 generic event: {e}"))?;
                        }
                    }
                }
            }
        }
    }

    fn intern_atom(&mut self, name: &str) -> Result<u32, String> {
        let padded = (name.len() + 3) & !3;
        let len_words = ((8 + padded) / 4) as u16;
        let mut req = Vec::with_capacity(8 + padded);
        req.push(16); // InternAtom
        req.push(0); // only_if_exists = false
        req.extend_from_slice(&len_words.to_le_bytes());
        req.extend_from_slice(&(name.len() as u16).to_le_bytes());
        req.extend_from_slice(&0u16.to_le_bytes());
        req.extend_from_slice(name.as_bytes());
        req.resize(8 + padded, 0);
        let seq = self.next_seq();
        self.stream
            .write_all(&req)
            .map_err(|e| format!("x11 InternAtom: {e}"))?;
        let rep = self.read_reply(seq)?;
        Ok(u32::from_le_bytes(rep[8..12].try_into().unwrap()))
    }

    fn get_property_u32(&mut self, window: u32, property: u32, prop_type: u32) -> Result<Vec<u32>, String> {
        let mut req = [0u8; 24];
        req[0] = 20; // GetProperty
        req[1] = 0; // delete = false
        req[2..4].copy_from_slice(&6u16.to_le_bytes());
        req[4..8].copy_from_slice(&window.to_le_bytes());
        req[8..12].copy_from_slice(&property.to_le_bytes());
        req[12..16].copy_from_slice(&prop_type.to_le_bytes());
        req[16..20].copy_from_slice(&0u32.to_le_bytes());
        req[20..24].copy_from_slice(&1024u32.to_le_bytes());
        let seq = self.next_seq();
        self.stream
            .write_all(&req)
            .map_err(|e| format!("x11 GetProperty: {e}"))?;
        let rep = self.read_reply(seq)?;
        let format = rep[1];
        let count = u32::from_le_bytes(rep[16..20].try_into().unwrap()) as usize;
        if format != 32 || count == 0 || rep.len() < 32 + count * 4 {
            return Ok(Vec::new());
        }
        let mut out = Vec::with_capacity(count);
        for chunk in rep[32..32 + count * 4].as_chunks::<4>().0 {
            out.push(u32::from_le_bytes(*chunk));
        }
        Ok(out)
    }

    fn query_tree(&mut self, window: u32) -> Result<Vec<u32>, String> {
        let mut req = [0u8; 8];
        req[0] = 15; // QueryTree
        req[2..4].copy_from_slice(&2u16.to_le_bytes());
        req[4..8].copy_from_slice(&window.to_le_bytes());
        let seq = self.next_seq();
        self.stream.write_all(&req).map_err(|e| format!("x11 QueryTree: {e}"))?;
        let rep = self.read_reply(seq)?;
        let count = u16::from_le_bytes([rep[16], rep[17]]) as usize;
        if rep.len() < 32 + count * 4 {
            return Ok(Vec::new());
        }
        let mut out = Vec::with_capacity(count);
        for chunk in rep[32..32 + count * 4].as_chunks::<4>().0 {
            out.push(u32::from_le_bytes(*chunk));
        }
        Ok(out)
    }

    fn is_mapped(&mut self, window: u32) -> bool {
        let mut req = [0u8; 8];
        req[0] = 3; // GetWindowAttributes
        req[2..4].copy_from_slice(&2u16.to_le_bytes());
        req[4..8].copy_from_slice(&window.to_le_bytes());
        let seq = self.next_seq();
        if self.stream.write_all(&req).is_err() {
            return false;
        }
        self.read_reply(seq).is_ok_and(|rep| rep.len() >= 27 && rep[26] == 2) // IsViewable
    }

    fn get_geometry(&mut self, window: u32) -> Option<(u32, u32)> {
        let mut req = [0u8; 8];
        req[0] = 14; // GetGeometry
        req[2..4].copy_from_slice(&2u16.to_le_bytes());
        req[4..8].copy_from_slice(&window.to_le_bytes());
        let seq = self.next_seq();
        self.stream.write_all(&req).ok()?;
        let rep = self.read_reply(seq).ok()?;
        if rep.len() < 20 {
            return None;
        }
        let w = u16::from_le_bytes([rep[16], rep[17]]);
        let h = u16::from_le_bytes([rep[18], rep[19]]);
        Some((u32::from(w), u32::from(h)))
    }

    fn configure_size(&mut self, window: u32, width: u32, height: u32) -> Result<(), String> {
        let mut req = [0u8; 20];
        req[0] = 12; // ConfigureWindow
        req[2..4].copy_from_slice(&5u16.to_le_bytes());
        req[4..8].copy_from_slice(&window.to_le_bytes());
        req[8..10].copy_from_slice(&0x000Cu16.to_le_bytes()); // width | height
        req[12..16].copy_from_slice(&width.to_le_bytes());
        req[16..20].copy_from_slice(&height.to_le_bytes());
        let _ = self.next_seq();
        self.stream
            .write_all(&req)
            .map_err(|e| format!("x11 ConfigureWindow: {e}"))?;
        // Round-trip sync via GetInputFocus so the server processes the resize immediately.
        let mut sync = [0u8; 4];
        sync[0] = 43; // GetInputFocus
        sync[2..4].copy_from_slice(&1u16.to_le_bytes());
        let seq = self.next_seq();
        self.stream.write_all(&sync).map_err(|e| format!("x11 sync: {e}"))?;
        let _ = self.read_reply(seq)?;
        Ok(())
    }

    fn find_window_for_pid(&mut self, pid: u32, net_wm_pid: u32, net_client_list: u32) -> Option<u32> {
        // Atom 6 = CARDINAL, Atom 33 = WINDOW.
        // 1. Prefer managed top-level windows reported in EWMH `_NET_CLIENT_LIST`
        //    (these remain listed even while minimized / Iconic on KWin).
        let clients = self
            .get_property_u32(self.root, net_client_list, 33)
            .unwrap_or_default();
        let mut best: Option<(u32, u64)> = None;
        for w in &clients {
            let Ok(pids) = self.get_property_u32(*w, net_wm_pid, 6) else {
                continue;
            };
            if pids.first().copied() != Some(pid) {
                continue;
            }
            let area = self
                .get_geometry(*w)
                .map_or(0, |(gw, gh)| u64::from(gw) * u64::from(gh));
            if best.is_none_or(|(_, a)| area > a) {
                best = Some((*w, area));
            }
        }
        if let Some((w, _)) = best {
            return Some(w);
        }

        // 2. Fallback for minimal WMs / Xvfb without `_NET_CLIENT_LIST`: walk the window tree.
        let mut stack = self.query_tree(self.root).unwrap_or_default();
        while let Some(w) = stack.pop() {
            if let Ok(children) = self.query_tree(w) {
                stack.extend(children);
            }
            let Ok(pids) = self.get_property_u32(w, net_wm_pid, 6) else {
                continue;
            };
            if pids.first().copied() != Some(pid) || !self.is_mapped(w) {
                continue;
            }
            let Some((gw, gh)) = self.get_geometry(w) else { continue };
            let area = u64::from(gw) * u64::from(gh);
            if best.is_none_or(|(_, a)| area > a) {
                best = Some((w, area));
            }
        }
        best.map(|(w, _)| w)
    }
}

/// Parse `(width, height)` from a binary PPM (`P6`) header.
fn parse_ppm_dimensions(data: &[u8]) -> Option<(u32, u32)> {
    let mut tokens = Vec::with_capacity(3);
    let mut i = 0usize;
    while i < data.len() && tokens.len() < 3 {
        while i < data.len() && data[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= data.len() {
            break;
        }
        if data[i] == b'#' {
            while i < data.len() && data[i] != b'\n' {
                i += 1;
            }
            continue;
        }
        let start = i;
        while i < data.len() && !data[i].is_ascii_whitespace() {
            i += 1;
        }
        tokens.push(&data[start..i]);
    }
    if tokens.len() < 3 || tokens[0] != b"P6" {
        return None;
    }
    let w: u32 = std::str::from_utf8(tokens[1]).ok()?.parse().ok()?;
    let h: u32 = std::str::from_utf8(tokens[2]).ok()?.parse().ok()?;
    (w > 0 && h > 0).then_some((w, h))
}

struct TempFile(PathBuf);
impl Drop for TempFile {
    fn drop(&mut self) {
        let _ = fs::remove_file(&self.0);
    }
}

/// Query the live guest framebuffer size via QEMU's HMP monitor `screendump`.
fn guest_framebuffer_size(monitor: &Path) -> Option<(u32, u32)> {
    let mut sock = UnixStream::connect(monitor).ok()?;
    sock.set_read_timeout(Some(Duration::from_millis(500))).ok();
    sock.set_write_timeout(Some(Duration::from_millis(500))).ok();
    let stamp = std::process::id();
    let tmp = TempFile(env::temp_dir().join(format!("silica-vmwindow-{stamp}.ppm")));
    let _ = fs::remove_file(&tmp.0);
    let cmd = format!("screendump {}\n", tmp.0.display());
    sock.write_all(cmd.as_bytes()).ok()?;
    let mut reply = [0u8; 512];
    let deadline = Instant::now() + Duration::from_secs(2);
    while Instant::now() < deadline {
        let _ = sock.read(&mut reply);
        if let Ok(mut f) = fs::File::open(&tmp.0) {
            let mut head = [0u8; 64];
            if let Ok(n) = f.read(&mut head)
                && let Some(dims) = parse_ppm_dimensions(&head[..n])
            {
                return Some(dims);
            }
        }
        thread::sleep(Duration::from_millis(25));
    }
    None
}

/// Compute the X11 client window size needed so the QEMU GTK drawing area
/// delivers `(want_w, want_h)` guest pixels after accounting for measured
/// GTK chrome (e.g. menubar height).
fn adjusted_window_size(
    want_w: u32,
    want_h: u32,
    cur_win_w: u32,
    cur_win_h: u32,
    guest_w: u32,
    guest_h: u32,
) -> (u32, u32) {
    let dw = if guest_w < want_w && cur_win_w >= guest_w && cur_win_w - guest_w <= 128 {
        cur_win_w - guest_w
    } else {
        0
    };
    let dh = if guest_h < want_h && cur_win_h >= guest_h && cur_win_h - guest_h <= 128 {
        cur_win_h - guest_h
    } else {
        0
    };
    (want_w.saturating_add(dw), want_h.saturating_add(dh))
}

fn compositor_attached(serial: Option<&Path>) -> bool {
    let Some(path) = serial else {
        return true;
    };
    fs::read_to_string(path).is_ok_and(|s| s.contains("compositor: attached display"))
}

fn parse_ready_file(path: &Path) -> Option<(u32, PathBuf)> {
    let text = fs::read_to_string(path).ok()?;
    let mut pid = None;
    let mut monitor = None;
    for line in text.lines() {
        if let Some(v) = line.strip_prefix("pid=") {
            pid = v.trim().parse::<u32>().ok();
        } else if let Some(v) = line.strip_prefix("monitor=") {
            let p = PathBuf::from(v.trim());
            if !p.as_os_str().is_empty() {
                monitor = Some(p);
            }
        }
    }
    Some((pid?, monitor?))
}

fn run() -> Result<(), String> {
    let args: Vec<String> = env::args().skip(1).collect();
    if args.len() < 3 {
        return Err("usage: vmwindow <ready-file> <width> <height> [serial-log]".into());
    }
    let ready_path = PathBuf::from(&args[0]);
    let want_w: u32 = args[1].parse().map_err(|_| format!("invalid width {:?}", args[1]))?;
    let want_h: u32 = args[2].parse().map_err(|_| format!("invalid height {:?}", args[2]))?;
    let serial_path = args.get(3).map(PathBuf::from);
    if want_w < 320 || want_h < 240 {
        return Err(format!("resolution {want_w}x{want_h} is too small"));
    }

    let display = env::var("DISPLAY").map_err(|_| "DISPLAY is not set".to_owned())?;
    let deadline = Instant::now() + Duration::from_secs(30);

    // 1. Wait for qemu.sh to record QEMU's exact PID and monitor socket.
    let (pid, monitor) = loop {
        if let Some(pair) = parse_ready_file(&ready_path)
            && pair.1.exists()
        {
            break pair;
        }
        if Instant::now() >= deadline {
            return Err(format!(
                "timed out waiting for QEMU ready file {}",
                ready_path.display()
            ));
        }
        thread::sleep(Duration::from_millis(50));
    };

    // 2. Connect to X11 and locate QEMU's exact top-level window by _NET_WM_PID.
    let mut x11 = X11::connect(&display)?;
    let net_wm_pid = x11.intern_atom("_NET_WM_PID")?;
    let net_client_list = x11.intern_atom("_NET_CLIENT_LIST")?;
    let window = loop {
        if let Some(w) = x11.find_window_for_pid(pid, net_wm_pid, net_client_list) {
            break w;
        }
        if !Path::new(&format!("/proc/{pid}")).exists() {
            return Err(format!("QEMU pid {pid} exited before opening a window"));
        }
        if Instant::now() >= deadline {
            return Err(format!("timed out waiting for X11 window for QEMU pid {pid}"));
        }
        thread::sleep(Duration::from_millis(50));
    };

    // 3. Resize immediately if the window opened smaller than requested so QEMU
    //    seeds virtio-gpu before the guest probes (never shrink an already-larger window).
    let (init_w, init_h) = x11.get_geometry(window).unwrap_or((0, 0));
    let mut cur_win = (init_w.max(want_w), init_h.max(want_h));
    if init_w < want_w || init_h < want_h {
        let _ = x11.configure_size(window, cur_win.0, cur_win.1);
    }

    // 4. Wait until the guest compositor is attached, then measure actual
    //    guest framebuffer dimensions via QEMU screendump, compensate for any
    //    GTK menubar height dynamically, and verify >= want_w x want_h.
    let mut settled_hits = 0u32;
    let mut last_guest = None;
    let mut last_resize = Instant::now();
    let mut last_resized_from: Option<(u32, u32)> = None;
    while Instant::now() < deadline {
        let attached = compositor_attached(serial_path.as_deref());
        if !Path::new(&format!("/proc/{pid}")).exists() {
            return Err(format!(
                "QEMU pid {pid} exited before display settled (attached={attached}, last_guest={last_guest:?}, cur_win={cur_win:?})"
            ));
        }
        if let Some((gw, gh)) = guest_framebuffer_size(&monitor) {
            last_guest = Some((gw, gh));
            if gw >= want_w && gh >= want_h {
                if attached {
                    settled_hits += 1;
                    if settled_hits >= 2 {
                        println!("vmwindow: verified guest framebuffer {gw}x{gh}");
                        return Ok(());
                    }
                }
            } else {
                settled_hits = 0;
                // Wait for the previous ConfigureWindow to propagate through GTK -> virtio-gpu -> guest
                // before sampling chrome delta again so we never compound menubar offsets mid-resize.
                let changed = last_resized_from != Some((gw, gh));
                if attached && (changed || last_resize.elapsed() >= Duration::from_secs(2)) {
                    let (geom_w, geom_h) = x11.get_geometry(window).unwrap_or(cur_win);
                    let next = adjusted_window_size(want_w, want_h, geom_w, geom_h, gw, gh);
                    if next != cur_win || last_resize.elapsed() >= Duration::from_secs(2) {
                        cur_win = next;
                        last_resized_from = Some((gw, gh));
                        last_resize = Instant::now();
                        let _ = x11.configure_size(window, cur_win.0, cur_win.1);
                    }
                }
            }
        }
        thread::sleep(Duration::from_millis(200));
    }
    Err(format!(
        "guest framebuffer did not reach {want_w}x{want_h} (last observed: {last_guest:?})"
    ))
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("vmwindow: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parse_display_variants() {
        assert_eq!(
            parse_display(":1"),
            Some((PathBuf::from("/tmp/.X11-unix/X1"), "1".into()))
        );
        assert_eq!(
            parse_display(":0.0"),
            Some((PathBuf::from("/tmp/.X11-unix/X0"), "0".into()))
        );
        assert_eq!(
            parse_display("unix:97"),
            Some((PathBuf::from("/tmp/.X11-unix/X97"), "97".into()))
        );
        assert_eq!(parse_display("remote:0"), None);
        assert_eq!(parse_display(""), None);
    }

    #[test]
    fn parse_ppm_header_with_and_without_comments() {
        assert_eq!(parse_ppm_dimensions(b"P6\n1920 1080\n255\n"), Some((1920, 1080)));
        assert_eq!(parse_ppm_dimensions(b"P6\n# qemu\n640 480\n255\n"), Some((640, 480)));
        assert_eq!(parse_ppm_dimensions(b"P5\n1920 1080\n255\n"), None);
        assert_eq!(parse_ppm_dimensions(b"P6\n0 1080\n255\n"), None);
    }

    #[test]
    fn adjusted_window_size_compensates_measured_menubar_without_hardcoding() {
        // Window is 1920x1080, GTK menubar took 27 px -> guest is 1920x1053 -> request 1920x1107.
        assert_eq!(adjusted_window_size(1920, 1080, 1920, 1080, 1920, 1053), (1920, 1107));
        // Another GTK theme with 34 px menubar -> request 1920x1114.
        assert_eq!(adjusted_window_size(1920, 1080, 1920, 1080, 1920, 1046), (1920, 1114));
        // Still booting at 640x480 inside a 1920x1080 window -> do not misread as menubar chrome.
        assert_eq!(adjusted_window_size(1920, 1080, 1920, 1080, 640, 480), (1920, 1080));
        // Already exact 1920x1080 -> keep 1920x1080.
        assert_eq!(adjusted_window_size(1920, 1080, 1920, 1080, 1920, 1080), (1920, 1080));
    }

    #[test]
    fn parse_xauth_picks_matching_local_cookie() {
        let mut buf = Vec::new();
        let mut push = |family: u16, addr: &[u8], num: &[u8], name: &[u8], data: &[u8]| {
            buf.extend_from_slice(&family.to_be_bytes());
            for f in [addr, num, name, data] {
                buf.extend_from_slice(&(f.len() as u16).to_be_bytes());
                buf.extend_from_slice(f);
            }
        };
        push(256, b"host", b"0", b"MIT-MAGIC-COOKIE-1", &[1, 2, 3, 4]);
        push(256, b"host", b"1", b"MIT-MAGIC-COOKIE-1", &[9, 8, 7, 6]);
        let (name, data) = parse_xauth(&buf, "1").unwrap();
        assert_eq!(name, b"MIT-MAGIC-COOKIE-1");
        assert_eq!(data, vec![9, 8, 7, 6]);
    }
}
