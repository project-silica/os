//! The desktop VM's window on a Wayland desktop (`boot.sh --desktop --gui`).
//!
//! QEMU draws the machine's screen headlessly (`-display egl-headless`, the
//! GL path the GPU tests take, or no display without 3D) and serves it on a
//! VNC socket in its run. This window shows that screen at the machine's own
//! resolution and gives the machine the host's keyboard, as scancodes (QEMU's
//! extended key events), and its pointer, as absolute positions for the USB
//! tablet.
//!
//! QEMU's own GTK window is not used on Wayland desktops. Its GL output fails
//! there on NVIDIA's driver: virglrenderer's sync thread makes GTK's GL
//! contexts current off GTK's thread, so GTK's own draw fails with
//! `EGL_BAD_ACCESS` and the window stays empty. Under XWayland the driver
//! refuses QEMU's EGL window surface (`EGL_BAD_CONFIG`) and QEMU aborts.
//!
//! Wayland and RFB are spoken here directly, as `vmwindow` speaks X11: no
//! client library. Frames go into two shared-memory buffers, and the
//! compositor's frame callbacks pace presentation. File descriptors the
//! compositor sends (keyboard maps) are never received, so the kernel closes
//! them.
//!
//! `vmview <ready file> <vnc socket> <title>`: the ready file is the one
//! `qemu.sh --ready` writes (QEMU's pid and monitor). Closing the window quits
//! QEMU, as closing QEMU's own window does. Exits 0 when QEMU ends.
#![feature(unix_socket_ancillary_data)]
#![forbid(unsafe_code)]

use std::collections::HashMap;
use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufReader, IoSlice, Read, Write};
use std::os::fd::{AsRawFd, RawFd};
use std::os::unix::fs::FileExt;
use std::os::unix::net::{SocketAncillary, UnixStream};
use std::path::{Path, PathBuf};
use std::process::ExitCode;
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

// ---- Wayland wire ----------------------------------------------------------

/// One argument of a Wayland request.
enum Arg<'a> {
    U(u32),
    I(i32),
    S(&'a str),
    Fd(RawFd),
}

/// Requests waiting to go to the compositor, and the object ids.
struct Wire {
    sock: UnixStream,
    out: Vec<u8>,
    fds: Vec<RawFd>,
    next: u32,
    free: Vec<u32>,
}

impl Wire {
    fn new(sock: UnixStream) -> Self {
        Self {
            sock,
            out: Vec::new(),
            fds: Vec::new(),
            next: 2,
            free: Vec::new(),
        }
    }

    /// A new object id: one the compositor gave back (`delete_id`) first.
    fn id(&mut self) -> u32 {
        self.free.pop().unwrap_or_else(|| {
            self.next += 1;
            self.next - 1
        })
    }

    fn send(&mut self, obj: u32, op: u16, args: &[Arg]) {
        encode(&mut self.out, &mut self.fds, obj, op, args);
    }

    fn flush(&mut self) -> io::Result<()> {
        if self.out.is_empty() {
            return Ok(());
        }
        let mut space = [0u8; 128];
        let mut anc = SocketAncillary::new(&mut space);
        if !self.fds.is_empty() && !anc.add_fds(&self.fds) {
            return Err(io::Error::other("too many descriptors in one message"));
        }
        let n = self
            .sock
            .send_vectored_with_ancillary(&[IoSlice::new(&self.out)], &mut anc)?;
        self.sock.write_all(&self.out[n..])?;
        self.out.clear();
        self.fds.clear();
        Ok(())
    }
}

fn encode(out: &mut Vec<u8>, fds: &mut Vec<RawFd>, obj: u32, op: u16, args: &[Arg]) {
    let start = out.len();
    out.extend_from_slice(&[0; 8]);
    for a in args {
        match a {
            Arg::U(v) => out.extend_from_slice(&v.to_ne_bytes()),
            Arg::I(v) => out.extend_from_slice(&v.to_ne_bytes()),
            Arg::S(s) => {
                out.extend_from_slice(&(s.len() as u32 + 1).to_ne_bytes());
                out.extend_from_slice(s.as_bytes());
                out.push(0);
                while out.len() % 4 != 0 {
                    out.push(0);
                }
            }
            Arg::Fd(fd) => fds.push(*fd),
        }
    }
    let size = (out.len() - start) as u32;
    out[start..start + 4].copy_from_slice(&obj.to_ne_bytes());
    out[start + 4..start + 8].copy_from_slice(&((size << 16) | u32::from(op)).to_ne_bytes());
}

/// The arguments of one event, read in order.
struct Args<'a>(&'a [u8]);

impl Args<'_> {
    fn u(&mut self) -> u32 {
        let Some((v, rest)) = self.0.split_first_chunk::<4>() else {
            return 0;
        };
        self.0 = rest;
        u32::from_ne_bytes(*v)
    }
    fn i(&mut self) -> i32 {
        self.u() as i32
    }
    /// A `fixed` (24.8) value.
    fn f(&mut self) -> f64 {
        f64::from(self.i()) / 256.0
    }
    fn s(&mut self) -> String {
        let len = self.u() as usize;
        let padded = len.div_ceil(4) * 4;
        let take = padded.min(self.0.len());
        let text = &self.0[..len.saturating_sub(1).min(take)];
        self.0 = &self.0[take..];
        String::from_utf8_lossy(text).into_owned()
    }
}

/// Splits whole messages off the front of `buf`: (object, opcode, arguments).
fn next_message(buf: &[u8]) -> Option<(u32, u16, &[u8], usize)> {
    let obj = u32::from_ne_bytes(buf.get(0..4)?.try_into().ok()?);
    let word = u32::from_ne_bytes(buf.get(4..8)?.try_into().ok()?);
    let size = (word >> 16) as usize;
    if size < 8 || buf.len() < size {
        return None;
    }
    Some((obj, word as u16, &buf[8..size], size))
}

// ---- The window ------------------------------------------------------------

#[derive(Clone, Copy, PartialEq, Debug)]
enum Obj {
    Registry,
    Sync,
    Frame,
    Buffer(usize),
    WmBase,
    XdgSurface,
    Toplevel,
    Seat,
    Pointer,
    Keyboard,
    Other,
}

#[derive(Clone, Copy, PartialEq, Debug)]
struct Rect {
    x: u32,
    y: u32,
    w: u32,
    h: u32,
}

impl Rect {
    fn union(self, o: Rect) -> Rect {
        let x = self.x.min(o.x);
        let y = self.y.min(o.y);
        let r = (self.x + self.w).max(o.x + o.w);
        let b = (self.y + self.h).max(o.y + o.h);
        Rect {
            x,
            y,
            w: r - x,
            h: b - y,
        }
    }
}

/// Adds `r` to a damage list, keeping the list short.
fn add_damage(list: &mut Vec<Rect>, r: Rect) {
    if r.w == 0 || r.h == 0 {
        return;
    }
    list.push(r);
    if list.len() > 32 {
        let all = list.iter().copied().reduce(Rect::union).unwrap_or(r);
        list.clear();
        list.push(all);
    }
}

struct Buf {
    id: u32,
    busy: bool,
    /// What changed on the screen since this buffer last got it.
    stale: Vec<Rect>,
}

/// The screen as QEMU sent it: BGRX, 4 bytes a pixel, rows `w * 4` apart.
struct Screen {
    w: u32,
    h: u32,
    px: Vec<u8>,
}

impl Screen {
    fn new(w: u32, h: u32) -> Self {
        Self {
            w,
            h,
            px: vec![0; w as usize * h as usize * 4],
        }
    }

    /// Puts a raw rectangle in place; false if it does not fit.
    fn put(&mut self, r: Rect, data: &[u8]) -> bool {
        if r.x + r.w > self.w || r.y + r.h > self.h || data.len() != r.w as usize * r.h as usize * 4 {
            return false;
        }
        let row = r.w as usize * 4;
        for j in 0..r.h as usize {
            let at = ((r.y as usize + j) * self.w as usize + r.x as usize) * 4;
            self.px[at..at + row].copy_from_slice(&data[j * row..(j + 1) * row]);
        }
        true
    }

    /// Copies the rectangle at (`sx`, `sy`) to `r` (RFB CopyRect).
    fn copy(&mut self, r: Rect, sx: u32, sy: u32) -> bool {
        if r.x + r.w > self.w || r.y + r.h > self.h || sx + r.w > self.w || sy + r.h > self.h {
            return false;
        }
        let row = r.w as usize * 4;
        let stride = self.w as usize * 4;
        let rows: Vec<usize> = if sy < r.y {
            (0..r.h as usize).rev().collect()
        } else {
            (0..r.h as usize).collect()
        };
        for j in rows {
            let from = (sy as usize + j) * stride + sx as usize * 4;
            let to = (r.y as usize + j) * stride + r.x as usize * 4;
            self.px.copy_within(from..from + row, to);
        }
        true
    }
}

struct View {
    wl: Wire,
    objs: HashMap<u32, Obj>,
    registry: u32,
    globals: Vec<(u32, String, u32)>,
    synced: bool,
    compositor: u32,
    shm: u32,
    surface: u32,
    xdg_surface: u32,
    toplevel: u32,
    pool: u32,
    file: Option<File>,
    bufs: Vec<Buf>,
    screen: Screen,
    damage: Vec<Rect>,
    configured: bool,
    frame_pending: bool,
    seat_version: u32,
    pointer: Option<u32>,
    keyboard: Option<u32>,
    /// The surface the pointer shows, its shape (buffer, hotspot), and the
    /// serial of the pointer's entering the window, which shows it.
    cursor_surface: u32,
    cursor: Option<(u32, i32, i32)>,
    enter_serial: Option<u32>,
    input: Input,
    vnc: Arc<Mutex<UnixStream>>,
    monitor: PathBuf,
}

/// Pointer and keyboard state, and what it sends QEMU.
#[derive(Default)]
struct Input {
    x: u16,
    y: u16,
    buttons: u8,
    /// Scrolling seen in this pointer frame: continuous, and in 120ths of a
    /// wheel step; and the steps not yet sent.
    scroll: [f64; 2],
    scroll120: [i32; 2],
    stepped: [bool; 2],
    pending: [f64; 2],
    keys: Vec<u32>,
}

fn lock<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(|e| e.into_inner())
}

impl View {
    fn send(&mut self, obj: u32, op: u16, args: &[Arg]) {
        self.wl.send(obj, op, args);
    }

    fn new_obj(&mut self, kind: Obj) -> u32 {
        let id = self.wl.id();
        self.objs.insert(id, kind);
        id
    }

    /// Binds a global the compositor announced, at most at `max` version.
    fn bind(&mut self, iface: &str, max: u32, kind: Obj) -> Option<(u32, u32)> {
        let (name, version) = self
            .globals
            .iter()
            .find(|g| g.1 == iface)
            .map(|g| (g.0, g.2.min(max)))?;
        let id = self.new_obj(kind);
        self.send(
            self.registry,
            0,
            &[Arg::U(name), Arg::S(iface), Arg::U(version), Arg::U(id)],
        );
        Some((id, version))
    }

    /// Shared memory for two buffers of the screen's size, made anew when the
    /// size changes. The file is unlinked at once: the compositor and this
    /// process hold it through descriptors only.
    fn make_buffers(&mut self) -> io::Result<()> {
        for b in std::mem::take(&mut self.bufs) {
            self.send(b.id, 0, &[]);
        }
        if self.pool != 0 {
            self.send(self.pool, 1, &[]);
        }
        let (w, h) = (self.screen.w, self.screen.h);
        let size = u64::from(w) * u64::from(h) * 4;
        let dir = env::var_os("XDG_RUNTIME_DIR")
            .map(PathBuf::from)
            .unwrap_or_else(env::temp_dir);
        let path = dir.join(format!("silica-vmview-{}-{}", std::process::id(), self.wl.next));
        let file = OpenOptions::new().read(true).write(true).create_new(true).open(&path)?;
        let _ = fs::remove_file(&path);
        file.set_len(size * 2)?;
        self.pool = self.new_obj(Obj::Other);
        let total = i32::try_from(size * 2).map_err(|_| io::Error::other("screen too large"))?;
        self.send(
            self.shm,
            0,
            &[Arg::U(self.pool), Arg::Fd(file.as_raw_fd()), Arg::I(total)],
        );
        for i in 0..2 {
            let id = self.new_obj(Obj::Buffer(i));
            // wl_shm_pool.create_buffer: XRGB8888 (format 1).
            self.send(
                self.pool,
                0,
                &[
                    Arg::U(id),
                    Arg::I((size * i as u64) as i32),
                    Arg::I(w as i32),
                    Arg::I(h as i32),
                    Arg::I(w as i32 * 4),
                    Arg::U(1),
                ],
            );
            let all = Rect { x: 0, y: 0, w, h };
            self.bufs.push(Buf {
                id,
                busy: false,
                stale: vec![all],
            });
        }
        // The window is the machine's screen: exactly its size.
        self.send(self.toplevel, 7, &[Arg::I(w as i32), Arg::I(h as i32)]);
        self.send(self.toplevel, 8, &[Arg::I(w as i32), Arg::I(h as i32)]);
        self.file = Some(file);
        self.wl.flush()
    }

    /// A new shape for the pointer, from the machine. Each shape gets memory
    /// of its own, which the compositor holds once the buffer exists.
    fn set_cursor(&mut self, hx: u32, hy: u32, w: u32, h: u32, argb: &[u8]) -> io::Result<()> {
        let old = self.cursor.take();
        if w > 0 && h > 0 {
            let dir = env::var_os("XDG_RUNTIME_DIR")
                .map(PathBuf::from)
                .unwrap_or_else(env::temp_dir);
            let path = dir.join(format!("silica-vmview-cursor-{}-{}", std::process::id(), self.wl.next));
            let file = OpenOptions::new().read(true).write(true).create_new(true).open(&path)?;
            let _ = fs::remove_file(&path);
            file.write_all_at(argb, 0)?;
            let pool = self.new_obj(Obj::Other);
            self.send(
                self.shm,
                0,
                &[Arg::U(pool), Arg::Fd(file.as_raw_fd()), Arg::I(argb.len() as i32)],
            );
            let buf = self.new_obj(Obj::Other);
            // wl_shm_pool.create_buffer: ARGB8888 (format 0); then the pool goes.
            self.send(
                pool,
                0,
                &[
                    Arg::U(buf),
                    Arg::I(0),
                    Arg::I(w as i32),
                    Arg::I(h as i32),
                    Arg::I(w as i32 * 4),
                    Arg::U(0),
                ],
            );
            self.send(pool, 1, &[]);
            let surface = self.cursor_surface;
            self.send(surface, 1, &[Arg::U(buf), Arg::I(0), Arg::I(0)]);
            self.send(surface, 9, &[Arg::I(0), Arg::I(0), Arg::I(w as i32), Arg::I(h as i32)]);
            self.send(surface, 6, &[]);
            self.cursor = Some((buf, hx as i32, hy as i32));
            // The descriptor goes with this flush, before the file closes.
            self.wl.flush()?;
        }
        if let Some((buf, _, _)) = old {
            self.send(buf, 0, &[]);
        }
        match self.pointer {
            Some(pointer) => self.show_cursor(pointer),
            None => self.wl.flush(),
        }
    }

    /// Shows the machine's pointer shape while the pointer is in the window
    /// (no shape: the machine hides its pointer).
    fn show_cursor(&mut self, pointer: u32) -> io::Result<()> {
        let Some(serial) = self.enter_serial else {
            return self.wl.flush();
        };
        let (surface, hx, hy) = match self.cursor {
            Some((_, hx, hy)) => (self.cursor_surface, hx, hy),
            None => (0, 0, 0),
        };
        self.send(pointer, 0, &[Arg::U(serial), Arg::U(surface), Arg::I(hx), Arg::I(hy)]);
        self.wl.flush()
    }

    /// Shows what changed, if the compositor is ready for a frame and a
    /// buffer is free; otherwise the next frame callback or buffer release
    /// shows it.
    fn present(&mut self) -> io::Result<()> {
        if !self.configured || self.frame_pending || self.damage.is_empty() {
            return Ok(());
        }
        let Some(i) = self.bufs.iter().position(|b| !b.busy) else {
            return Ok(());
        };
        let damage = std::mem::take(&mut self.damage);
        for (j, b) in self.bufs.iter_mut().enumerate() {
            if j != i {
                for r in &damage {
                    add_damage(&mut b.stale, *r);
                }
            }
        }
        let mut rects = std::mem::take(&mut self.bufs[i].stale);
        for r in &damage {
            add_damage(&mut rects, *r);
        }
        let Some(file) = &self.file else { return Ok(()) };
        let stride = self.screen.w as usize * 4;
        let base = (stride * self.screen.h as usize * i) as u64;
        for r in &rects {
            let row = r.w as usize * 4;
            for y in r.y..r.y + r.h {
                let at = y as usize * stride + r.x as usize * 4;
                file.write_all_at(&self.screen.px[at..at + row], base + at as u64)?;
            }
        }
        let (buf, surface) = (self.bufs[i].id, self.surface);
        self.bufs[i].busy = true;
        self.send(surface, 1, &[Arg::U(buf), Arg::I(0), Arg::I(0)]);
        for r in &rects {
            self.send(
                surface,
                9,
                &[
                    Arg::I(r.x as i32),
                    Arg::I(r.y as i32),
                    Arg::I(r.w as i32),
                    Arg::I(r.h as i32),
                ],
            );
        }
        let cb = self.new_obj(Obj::Frame);
        self.send(surface, 3, &[Arg::U(cb)]);
        self.send(surface, 6, &[]);
        self.frame_pending = true;
        self.wl.flush()
    }

    /// One event from the compositor. `Err` ends the window.
    fn event(&mut self, obj: u32, op: u16, mut a: Args) -> Result<(), String> {
        if obj == 1 {
            match op {
                0 => {
                    let (o, code, msg) = (a.u(), a.u(), a.s());
                    return Err(format!(
                        "the compositor refused a request (object {o}, error {code}): {msg}"
                    ));
                }
                1 => {
                    let id = a.u();
                    if self.objs.remove(&id).is_some() {
                        self.wl.free.push(id);
                    }
                }
                _ => {}
            }
            return Ok(());
        }
        let Some(&kind) = self.objs.get(&obj) else {
            return Ok(());
        };
        let io = |e: io::Error| format!("the compositor's connection: {e}");
        match (kind, op) {
            (Obj::Registry, 0) => {
                let (name, iface, version) = (a.u(), a.s(), a.u());
                self.globals.push((name, iface, version));
            }
            (Obj::Sync, 0) => self.synced = true,
            (Obj::Frame, 0) => {
                self.frame_pending = false;
                self.present().map_err(io)?;
            }
            (Obj::Buffer(i), 0) => {
                if let Some(b) = self.bufs.get_mut(i).filter(|b| b.id == obj) {
                    b.busy = false;
                }
                self.present().map_err(io)?;
            }
            (Obj::WmBase, 0) => {
                let serial = a.u();
                self.send(obj, 3, &[Arg::U(serial)]);
                self.wl.flush().map_err(io)?;
            }
            (Obj::XdgSurface, 0) => {
                let serial = a.u();
                self.send(obj, 4, &[Arg::U(serial)]);
                if !self.configured {
                    self.configured = true;
                    let all = Rect {
                        x: 0,
                        y: 0,
                        w: self.screen.w,
                        h: self.screen.h,
                    };
                    add_damage(&mut self.damage, all);
                }
                self.wl.flush().map_err(io)?;
                self.present().map_err(io)?;
            }
            (Obj::Toplevel, 1) => {
                quit_qemu(&self.monitor);
                return Err(String::new());
            }
            (Obj::Seat, 0) => {
                let caps = a.u();
                if caps & 1 != 0 && self.pointer.is_none() {
                    let id = self.new_obj(Obj::Pointer);
                    self.send(obj, 0, &[Arg::U(id)]);
                    self.pointer = Some(id);
                }
                if caps & 2 != 0 && self.keyboard.is_none() {
                    let id = self.new_obj(Obj::Keyboard);
                    self.send(obj, 1, &[Arg::U(id)]);
                    self.keyboard = Some(id);
                }
                self.wl.flush().map_err(io)?;
            }
            (Obj::Pointer, _) => self.pointer_event(obj, op, a).map_err(io)?,
            (Obj::Keyboard, _) => self.keyboard_event(op, a),
            _ => {}
        }
        Ok(())
    }

    fn pointer_event(&mut self, obj: u32, op: u16, mut a: Args) -> io::Result<()> {
        let (w, h) = (self.screen.w, self.screen.h);
        let place = |x: f64, y: f64| -> (u16, u16) {
            let cx = x.max(0.0).min(f64::from(w.saturating_sub(1))) as u16;
            let cy = y.max(0.0).min(f64::from(h.saturating_sub(1))) as u16;
            (cx, cy)
        };
        let p = &mut self.input;
        match op {
            // enter: the pointer takes the machine's shape.
            0 => {
                let serial = a.u();
                let _surface = a.u();
                let (x, y) = (a.f(), a.f());
                (p.x, p.y) = place(x, y);
                let (buttons, px, py) = (p.buttons, p.x, p.y);
                self.enter_serial = Some(serial);
                self.show_cursor(obj)?;
                send_pointer(&self.vnc, buttons, px, py)?;
            }
            1 => self.enter_serial = None,
            2 => {
                let _time = a.u();
                let (x, y) = (a.f(), a.f());
                (p.x, p.y) = place(x, y);
                send_pointer(&self.vnc, p.buttons, p.x, p.y)?;
            }
            3 => {
                let (_serial, _time, button, state) = (a.u(), a.u(), a.u(), a.u());
                let Some(bit) = button_bit(button) else { return Ok(()) };
                if state == 1 {
                    p.buttons |= bit;
                } else {
                    p.buttons &= !bit;
                }
                send_pointer(&self.vnc, p.buttons, p.x, p.y)?;
            }
            // axis: continuous scrolling (touchpads).
            4 => {
                let (_time, axis, value) = (a.u(), a.u() as usize, a.f());
                if axis < 2 {
                    p.scroll[axis] += value;
                }
            }
            // frame: the steps of this frame go out.
            5 => {
                for axis in 0..2 {
                    let steps = if p.stepped[axis] {
                        p.pending[axis] += f64::from(p.scroll120[axis]) / 120.0;
                        p.pending[axis].trunc()
                    } else {
                        p.pending[axis] += p.scroll[axis] / CONTINUOUS_STEP;
                        p.pending[axis].trunc()
                    };
                    p.pending[axis] -= steps;
                    let bit = match (axis, steps < 0.0) {
                        (0, true) => 0x08,
                        (0, false) => 0x10,
                        (_, true) => 0x20,
                        (_, false) => 0x40,
                    };
                    for _ in 0..(steps.abs() as u32).min(16) {
                        send_pointer(&self.vnc, p.buttons | bit, p.x, p.y)?;
                        send_pointer(&self.vnc, p.buttons, p.x, p.y)?;
                    }
                    p.scroll[axis] = 0.0;
                    p.scroll120[axis] = 0;
                    p.stepped[axis] = false;
                }
            }
            // axis_discrete (seat versions 5 to 7): whole wheel steps.
            8 if self.seat_version < 8 => {
                let (axis, steps) = (a.u() as usize, a.i());
                if axis < 2 {
                    p.scroll120[axis] += steps * 120;
                    p.stepped[axis] = true;
                }
            }
            // axis_value120 (version 8): wheel steps in 120ths.
            9 => {
                let (axis, v) = (a.u() as usize, a.i());
                if axis < 2 {
                    p.scroll120[axis] += v;
                    p.stepped[axis] = true;
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn keyboard_event(&mut self, op: u16, mut a: Args) {
        match op {
            // leave: the keys held go up, so none stays down in the machine.
            2 => {
                for key in std::mem::take(&mut self.input.keys) {
                    let _ = send_key(&self.vnc, key, false);
                }
            }
            3 => {
                let (_serial, _time, key, state) = (a.u(), a.u(), a.u(), a.u());
                let down = state == 1;
                if down {
                    if !self.input.keys.contains(&key) {
                        self.input.keys.push(key);
                    }
                } else {
                    self.input.keys.retain(|k| *k != key);
                }
                let _ = send_key(&self.vnc, key, down);
            }
            _ => {}
        }
    }
}

/// Continuous scroll distance (in surface units) that makes one wheel step.
const CONTINUOUS_STEP: f64 = 15.0;

fn button_bit(button: u32) -> Option<u8> {
    Some(match button {
        0x110 => 0x01, // BTN_LEFT
        0x112 => 0x02, // BTN_MIDDLE
        0x111 => 0x04, // BTN_RIGHT
        0x113 => 0x80, // BTN_SIDE
        _ => return None,
    })
}

/// QEMU's key number (the PC scancode; 0x80 set for 0xE0-prefixed codes) of
/// a Linux input key code, as the host's compositor reports keys.
fn scancode(key: u32) -> Option<u32> {
    Some(match key {
        1..=83 => key,
        85 => 0x76,
        86 => 0x56,
        87 => 0x57,
        88 => 0x58,
        89 => 0x73,
        90 => 0x78,
        91 => 0x77,
        92 => 0x79,
        93 => 0x70,
        94 => 0x7b,
        95 => 0x5c,
        96 => 0x9c,
        97 => 0x9d,
        98 => 0xb5,
        99 => 0x54,
        100 => 0xb8,
        102 => 0xc7,
        103 => 0xc8,
        104 => 0xc9,
        105 => 0xcb,
        106 => 0xcd,
        107 => 0xcf,
        108 => 0xd0,
        109 => 0xd1,
        110 => 0xd2,
        111 => 0xd3,
        113 => 0xa0,
        114 => 0xae,
        115 => 0xb0,
        116 => 0xde,
        117 => 0x59,
        119 => 0xc6,
        121 => 0x7e,
        122 => 0xf2,
        123 => 0xf1,
        124 => 0x7d,
        125 => 0xdb,
        126 => 0xdc,
        127 => 0xdd,
        128 => 0xe8,
        140 => 0xa1,
        142 => 0xdf,
        143 => 0xe3,
        155 => 0xec,
        156 => 0xe6,
        158 => 0xea,
        159 => 0xe9,
        163 => 0x99,
        164 => 0xa2,
        165 => 0x90,
        166 => 0xa4,
        172 => 0xb2,
        173 => 0xe7,
        183 => 0x5d,
        184 => 0x5e,
        185 => 0x5f,
        217 => 0xe5,
        226 => 0xed,
        _ => return None,
    })
}

// ---- RFB (QEMU's VNC server) ------------------------------------------------

fn send_pointer(vnc: &Mutex<UnixStream>, buttons: u8, x: u16, y: u16) -> io::Result<()> {
    let mut m = [5u8, buttons, 0, 0, 0, 0];
    m[2..4].copy_from_slice(&x.to_be_bytes());
    m[4..6].copy_from_slice(&y.to_be_bytes());
    lock(vnc).write_all(&m)
}

/// QEMU's extended key event: the scancode alone, no keysym, so the machine
/// applies its own keyboard layout.
fn send_key(vnc: &Mutex<UnixStream>, key: u32, down: bool) -> io::Result<()> {
    let Some(code) = scancode(key) else { return Ok(()) };
    let mut m = [255u8, 0, 0, u8::from(down), 0, 0, 0, 0, 0, 0, 0, 0];
    m[8..12].copy_from_slice(&code.to_be_bytes());
    lock(vnc).write_all(&m)
}

fn update_request(vnc: &Mutex<UnixStream>, incremental: bool, w: u32, h: u32) -> io::Result<()> {
    let mut m = [3u8, u8::from(incremental), 0, 0, 0, 0, 0, 0, 0, 0];
    m[6..8].copy_from_slice(&(w as u16).to_be_bytes());
    m[8..10].copy_from_slice(&(h as u16).to_be_bytes());
    lock(vnc).write_all(&m)
}

fn read_n<R: Read>(r: &mut R, n: usize) -> io::Result<Vec<u8>> {
    let mut v = vec![0; n];
    r.read_exact(&mut v)?;
    Ok(v)
}

fn read_u8<R: Read>(r: &mut R) -> io::Result<u8> {
    let mut b = [0; 1];
    r.read_exact(&mut b)?;
    Ok(b[0])
}

fn read_u16<R: Read>(r: &mut R) -> io::Result<u16> {
    let mut b = [0; 2];
    r.read_exact(&mut b)?;
    Ok(u16::from_be_bytes(b))
}

fn read_u32<R: Read>(r: &mut R) -> io::Result<u32> {
    let mut b = [0; 4];
    r.read_exact(&mut b)?;
    Ok(u32::from_be_bytes(b))
}

/// RFB 3.8 without authentication (the socket is in the run's private
/// directory), then the pixel format and encodings this window takes.
/// Returns the screen's size.
fn rfb_handshake<S: Read + Write>(s: &mut S) -> io::Result<(u32, u32)> {
    let version = read_n(s, 12)?;
    if !version.starts_with(b"RFB 003.") {
        return Err(io::Error::other("not a VNC server"));
    }
    s.write_all(b"RFB 003.008\n")?;
    let n = read_u8(s)?;
    if n == 0 {
        let len = read_u32(s)? as usize;
        let why = read_n(s, len.min(4096))?;
        return Err(io::Error::other(format!(
            "VNC refused: {}",
            String::from_utf8_lossy(&why)
        )));
    }
    if !read_n(s, n.into())?.contains(&1) {
        return Err(io::Error::other("the VNC server wants authentication"));
    }
    s.write_all(&[1])?;
    if read_u32(s)? != 0 {
        return Err(io::Error::other("VNC security handshake failed"));
    }
    s.write_all(&[1])?; // shared
    let (w, h) = (read_u16(s)?, read_u16(s)?);
    let _format = read_n(s, 16)?;
    let name_len = read_u32(s)? as usize;
    let _name = read_n(s, name_len.min(4096))?;
    // 32 bits a pixel, little-endian, red at bit 16: BGRX in memory, which is
    // Wayland's XRGB8888.
    s.write_all(&[0, 0, 0, 0, 32, 24, 0, 1, 0, 255, 0, 255, 0, 255, 16, 8, 0, 0, 0, 0])?;
    // Raw, CopyRect, DesktopSize (-223), QEMU extended key events (-258), and
    // the pointer's shape (Cursor, -239): the machine's pointer is a plane of
    // its own, not in the screen's pixels, and is drawn as the host's pointer.
    let encodings: [i32; 5] = [0, 1, -223, -258, -239];
    let mut m = vec![2u8, 0];
    m.extend_from_slice(&(encodings.len() as u16).to_be_bytes());
    for e in encodings {
        m.extend_from_slice(&e.to_be_bytes());
    }
    s.write_all(&m)?;
    Ok((w.into(), h.into()))
}

enum Update {
    Raw(Rect, Vec<u8>),
    Copy(Rect, u32, u32),
    Size(u32, u32),
    /// The machine's pointer: hotspot, size, premultiplied ARGB8888.
    Cursor(u32, u32, u32, u32, Vec<u8>),
}

/// The RFB cursor (pixels in this window's BGRX format, and a bitmask of
/// those shown, rows padded to bytes) as premultiplied ARGB8888.
fn cursor_argb(w: u32, h: u32, px: &[u8], mask: &[u8]) -> Vec<u8> {
    let (w, h) = (w as usize, h as usize);
    let row = w.div_ceil(8);
    let mut out = vec![0u8; w * h * 4];
    for y in 0..h {
        for x in 0..w {
            if mask[y * row + x / 8] & (0x80 >> (x % 8)) != 0 {
                let i = (y * w + x) * 4;
                out[i..i + 3].copy_from_slice(&px[i..i + 3]);
                out[i + 3] = 255;
            }
        }
    }
    out
}

/// Reads one server message; `Ok(None)` for those that change nothing shown.
fn read_message<R: Read>(r: &mut R) -> io::Result<Option<Vec<Update>>> {
    match read_u8(r)? {
        0 => {
            read_u8(r)?;
            let n = read_u16(r)?;
            let mut out = Vec::with_capacity(n.into());
            for _ in 0..n {
                let (x, y, w, h) = (read_u16(r)?, read_u16(r)?, read_u16(r)?, read_u16(r)?);
                let rect = Rect {
                    x: x.into(),
                    y: y.into(),
                    w: w.into(),
                    h: h.into(),
                };
                match read_u32(r)? as i32 {
                    0 => out.push(Update::Raw(rect, read_n(r, usize::from(w) * usize::from(h) * 4)?)),
                    1 => {
                        let (sx, sy) = (read_u16(r)?, read_u16(r)?);
                        out.push(Update::Copy(rect, sx.into(), sy.into()));
                    }
                    -223 => out.push(Update::Size(w.into(), h.into())),
                    -258 => {}
                    -239 => {
                        let px = read_n(r, usize::from(w) * usize::from(h) * 4)?;
                        let mask = read_n(r, usize::from(w).div_ceil(8) * usize::from(h))?;
                        let argb = cursor_argb(w.into(), h.into(), &px, &mask);
                        out.push(Update::Cursor(x.into(), y.into(), w.into(), h.into(), argb));
                    }
                    e => {
                        return Err(io::Error::other(format!(
                            "VNC sent encoding {e}, which was not asked for"
                        )));
                    }
                }
            }
            Ok(Some(out))
        }
        1 => {
            read_n(r, 3)?;
            let n = read_u16(r)?;
            read_n(r, usize::from(n) * 6)?;
            Ok(None)
        }
        2 => Ok(None),
        3 => {
            read_n(r, 3)?;
            let len = read_u32(r)? as usize;
            io::copy(&mut r.take(len as u64), &mut io::sink())?;
            Ok(None)
        }
        t => Err(io::Error::other(format!(
            "VNC sent message type {t}, which this window does not know"
        ))),
    }
}

/// QEMU's screen updates, for as long as QEMU runs.
fn vnc_loop(mut rd: BufReader<UnixStream>, view: Arc<Mutex<View>>) -> io::Result<()> {
    let vnc = lock(&view).vnc.clone();
    let (w, h) = {
        let v = lock(&view);
        (v.screen.w, v.screen.h)
    };
    update_request(&vnc, false, w, h)?;
    loop {
        let Some(updates) = read_message(&mut rd)? else {
            continue;
        };
        let mut v = lock(&view);
        for u in updates {
            match u {
                Update::Raw(r, data) => {
                    if v.screen.put(r, &data) {
                        add_damage(&mut v.damage, r);
                    }
                }
                Update::Copy(r, sx, sy) => {
                    if v.screen.copy(r, sx, sy) {
                        add_damage(&mut v.damage, r);
                    }
                }
                Update::Size(w, h) => {
                    v.screen = Screen::new(w, h);
                    v.damage = vec![Rect { x: 0, y: 0, w, h }];
                    v.make_buffers()?;
                }
                Update::Cursor(hx, hy, w, h, argb) => v.set_cursor(hx, hy, w, h, &argb)?,
            }
        }
        v.present()?;
        let (w, h) = (v.screen.w, v.screen.h);
        drop(v);
        update_request(&vnc, true, w, h)?;
    }
}

// ---- QEMU ------------------------------------------------------------------

fn parse_ready_file(path: &Path) -> Option<(u32, PathBuf)> {
    let text = fs::read_to_string(path).ok()?;
    let mut pid = None;
    let mut monitor = None;
    for line in text.lines() {
        if let Some(v) = line.strip_prefix("pid=") {
            pid = v.trim().parse::<u32>().ok();
        } else if let Some(v) = line.strip_prefix("monitor=") {
            monitor = Some(PathBuf::from(v.trim())).filter(|p| !p.as_os_str().is_empty());
        }
    }
    Some((pid?, monitor?))
}

fn quit_qemu(monitor: &Path) {
    if let Ok(mut m) = UnixStream::connect(monitor) {
        let _ = m.write_all(b"quit\n");
        let _ = m.set_read_timeout(Some(Duration::from_secs(2)));
        let _ = m.read(&mut [0; 256]);
    }
}

fn wayland_socket() -> Result<UnixStream, String> {
    let name = env::var_os("WAYLAND_DISPLAY").ok_or("WAYLAND_DISPLAY is not set")?;
    let path = if Path::new(&name).is_absolute() {
        PathBuf::from(&name)
    } else {
        PathBuf::from(env::var_os("XDG_RUNTIME_DIR").ok_or("XDG_RUNTIME_DIR is not set")?).join(&name)
    };
    UnixStream::connect(&path).map_err(|e| format!("cannot reach the Wayland compositor at {}: {e}", path.display()))
}

/// Reads compositor events and handles them until `done` says so.
fn pump(
    view: &Mutex<View>,
    rd: &mut UnixStream,
    buf: &mut Vec<u8>,
    done: impl Fn(&View) -> bool,
) -> Result<(), String> {
    let mut chunk = [0u8; 4096];
    loop {
        while let Some((obj, op, args, size)) = next_message(buf) {
            let args = args.to_vec();
            buf.drain(..size);
            lock(view).event(obj, op, Args(&args))?;
        }
        if done(&lock(view)) {
            return Ok(());
        }
        // A plain read: descriptors the compositor attaches are not taken,
        // and the kernel closes them.
        let n = rd
            .read(&mut chunk)
            .map_err(|e| format!("the compositor's connection: {e}"))?;
        if n == 0 {
            return Err("the compositor closed the connection".into());
        }
        buf.extend_from_slice(&chunk[..n]);
    }
}

fn run() -> Result<(), String> {
    let args: Vec<String> = env::args().skip(1).collect();
    let [ready, socket, title] = args.as_slice() else {
        return Err("usage: vmview <ready file> <vnc socket> <title>".into());
    };
    let deadline = Instant::now() + Duration::from_secs(60);
    let (pid, monitor) = loop {
        if let Some(r) = parse_ready_file(Path::new(ready)) {
            break r;
        }
        if Instant::now() >= deadline {
            return Err(format!("QEMU did not start (no {ready})"));
        }
        thread::sleep(Duration::from_millis(50));
    };
    let mut vnc = loop {
        match UnixStream::connect(socket) {
            Ok(s) => break s,
            Err(e) if Instant::now() >= deadline => return Err(format!("cannot reach QEMU's screen at {socket}: {e}")),
            Err(_) if !Path::new(&format!("/proc/{pid}")).exists() => return Ok(()),
            Err(_) => thread::sleep(Duration::from_millis(50)),
        }
    };
    let (w, h) = rfb_handshake(&mut vnc).map_err(|e| format!("QEMU's screen: {e}"))?;
    let vnc_rd = BufReader::with_capacity(1 << 20, vnc.try_clone().map_err(|e| e.to_string())?);

    let sock = wayland_socket()?;
    let mut rd = sock.try_clone().map_err(|e| e.to_string())?;
    let view = Arc::new(Mutex::new(View {
        wl: Wire::new(sock),
        objs: HashMap::new(),
        registry: 0,
        globals: Vec::new(),
        synced: false,
        compositor: 0,
        shm: 0,
        surface: 0,
        xdg_surface: 0,
        toplevel: 0,
        pool: 0,
        file: None,
        bufs: Vec::new(),
        screen: Screen::new(w, h),
        damage: Vec::new(),
        configured: false,
        frame_pending: false,
        seat_version: 0,
        pointer: None,
        keyboard: None,
        cursor_surface: 0,
        cursor: None,
        enter_serial: None,
        input: Input::default(),
        vnc: Arc::new(Mutex::new(vnc)),
        monitor,
    }));
    let io = |e: io::Error| format!("the compositor's connection: {e}");
    let mut buf = Vec::new();
    {
        let mut v = lock(&view);
        // wl_display.get_registry, then a sync to learn every global.
        v.registry = v.new_obj(Obj::Registry);
        let registry = v.registry;
        v.send(1, 1, &[Arg::U(registry)]);
        let cb = v.new_obj(Obj::Sync);
        v.send(1, 0, &[Arg::U(cb)]);
        v.wl.flush().map_err(io)?;
    }
    pump(&view, &mut rd, &mut buf, |v| v.synced)?;
    {
        let mut v = lock(&view);
        let missing = |what: &str| format!("the compositor has no {what}");
        v.compositor = v
            .bind("wl_compositor", 4, Obj::Other)
            .ok_or_else(|| missing("wl_compositor 4"))?
            .0;
        v.shm = v.bind("wl_shm", 1, Obj::Other).ok_or_else(|| missing("wl_shm"))?.0;
        let wm = v
            .bind("xdg_wm_base", 1, Obj::WmBase)
            .ok_or_else(|| missing("xdg_wm_base"))?
            .0;
        if let Some((_, version)) = v.bind("wl_seat", 8, Obj::Seat) {
            v.seat_version = version;
        }
        v.surface = v.new_obj(Obj::Other);
        let (compositor, surface) = (v.compositor, v.surface);
        v.send(compositor, 0, &[Arg::U(surface)]);
        v.cursor_surface = v.new_obj(Obj::Other);
        let cursor_surface = v.cursor_surface;
        v.send(compositor, 0, &[Arg::U(cursor_surface)]);
        v.xdg_surface = v.new_obj(Obj::XdgSurface);
        let xdg_surface = v.xdg_surface;
        v.send(wm, 2, &[Arg::U(xdg_surface), Arg::U(surface)]);
        v.toplevel = v.new_obj(Obj::Toplevel);
        let toplevel = v.toplevel;
        v.send(xdg_surface, 1, &[Arg::U(toplevel)]);
        v.send(toplevel, 2, &[Arg::S(title)]);
        v.send(toplevel, 3, &[Arg::S("silica-vm")]);
        // The compositor's own title bar and frame, where it draws them.
        if let Some((mgr, _)) = v.bind("zxdg_decoration_manager_v1", 1, Obj::Other) {
            let deco = v.new_obj(Obj::Other);
            v.send(mgr, 1, &[Arg::U(deco), Arg::U(toplevel)]);
            v.send(deco, 1, &[Arg::U(2)]);
        }
        v.make_buffers().map_err(io)?;
        v.send(surface, 6, &[]);
        v.wl.flush().map_err(io)?;
    }
    let screen_view = view.clone();
    thread::spawn(move || {
        let why = vnc_loop(vnc_rd, screen_view);
        // QEMU closing its screen is QEMU ending: the window goes with it.
        match why {
            Err(e) if e.kind() != io::ErrorKind::UnexpectedEof && e.kind() != io::ErrorKind::ConnectionReset => {
                eprintln!("vmview: QEMU's screen: {e}");
                std::process::exit(1);
            }
            _ => std::process::exit(0),
        }
    });
    pump(&view, &mut rd, &mut buf, |_| false)
}

fn main() -> ExitCode {
    match run() {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) if e.is_empty() => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("vmview: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn requests_are_encoded_with_padded_strings() {
        let (mut out, mut fds) = (Vec::new(), Vec::new());
        encode(&mut out, &mut fds, 7, 2, &[Arg::S("Silica"), Arg::U(5), Arg::Fd(9)]);
        // 8 header + 4 length + "Silica\0" padded to 8 + 4.
        assert_eq!(out.len(), 24);
        assert_eq!(u32::from_ne_bytes(out[0..4].try_into().unwrap()), 7);
        assert_eq!(u32::from_ne_bytes(out[4..8].try_into().unwrap()), (24 << 16) | 2);
        assert_eq!(u32::from_ne_bytes(out[8..12].try_into().unwrap()), 7);
        assert_eq!(&out[12..19], b"Silica\0");
        assert_eq!(u32::from_ne_bytes(out[20..24].try_into().unwrap()), 5);
        assert_eq!(fds, vec![9]);
        let (obj, op, args, size) = next_message(&out).unwrap();
        assert_eq!((obj, op, size), (7, 2, 24));
        let mut a = Args(args);
        assert_eq!(a.s(), "Silica");
        assert_eq!(a.u(), 5);
        assert!(
            next_message(&out[..23]).is_none(),
            "a partial message waits for the rest"
        );
    }

    #[test]
    fn keys_become_pc_scancodes() {
        assert_eq!(scancode(30), Some(0x1e)); // A
        assert_eq!(scancode(28), Some(0x1c)); // Enter
        assert_eq!(scancode(96), Some(0x9c)); // keypad Enter
        assert_eq!(scancode(97), Some(0x9d)); // right Ctrl
        assert_eq!(scancode(100), Some(0xb8)); // right Alt
        assert_eq!(scancode(103), Some(0xc8)); // Up
        assert_eq!(scancode(111), Some(0xd3)); // Delete
        assert_eq!(scancode(125), Some(0xdb)); // left Meta
        assert_eq!(scancode(84), None);
        assert_eq!(scancode(0), None);
    }

    #[test]
    fn copy_rect_handles_overlap_both_ways() {
        let mut s = Screen::new(4, 4);
        for (i, p) in s.px.chunks_mut(4).enumerate() {
            p[0] = i as u8;
        }
        assert!(s.copy(Rect { x: 0, y: 1, w: 4, h: 3 }, 0, 0)); // scroll down
        let col: Vec<u8> = (0..4).map(|y| s.px[y * 16]).collect();
        assert_eq!(col, vec![0, 0, 4, 8]);
        assert!(s.copy(Rect { x: 0, y: 0, w: 4, h: 3 }, 0, 1)); // and back up
        let col: Vec<u8> = (0..4).map(|y| s.px[y * 16]).collect();
        assert_eq!(col, vec![0, 4, 8, 8]);
        assert!(!s.copy(Rect { x: 2, y: 0, w: 4, h: 1 }, 0, 0), "outside the screen");
    }

    #[test]
    fn raw_rects_land_in_place_and_damage_stays_short() {
        let mut s = Screen::new(3, 2);
        assert!(s.put(Rect { x: 1, y: 1, w: 2, h: 1 }, &[1, 1, 1, 0, 2, 2, 2, 0]));
        assert_eq!(&s.px[16..24], &[1, 1, 1, 0, 2, 2, 2, 0]);
        assert!(!s.put(Rect { x: 2, y: 1, w: 2, h: 1 }, &[0; 8]));
        let mut d = Vec::new();
        for i in 0..40 {
            add_damage(&mut d, Rect { x: i, y: i, w: 1, h: 1 });
        }
        assert!(d.len() <= 32);
        assert!(d.contains(&Rect {
            x: 0,
            y: 0,
            w: 33,
            h: 33
        }));
    }

    #[test]
    fn rfb_update_messages_parse() {
        let mut m = vec![0u8, 0, 0, 3];
        // raw 1x1 at (2, 3)
        m.extend_from_slice(&[0, 2, 0, 3, 0, 1, 0, 1, 0, 0, 0, 0, 9, 8, 7, 0]);
        // copy 1x1 at (0, 0) from (2, 3)
        m.extend_from_slice(&[0, 0, 0, 0, 0, 1, 0, 1, 0, 0, 0, 1, 0, 2, 0, 3]);
        // new size 800x600
        m.extend_from_slice(&[0, 0, 0, 0, 3, 32, 2, 88]);
        m.extend_from_slice(&(-223i32).to_be_bytes());
        let u = read_message(&mut &m[..]).unwrap().unwrap();
        assert!(matches!(&u[0], Update::Raw(Rect { x: 2, y: 3, w: 1, h: 1 }, d) if d == &[9, 8, 7, 0]));
        assert!(matches!(u[1], Update::Copy(Rect { x: 0, y: 0, w: 1, h: 1 }, 2, 3)));
        assert!(matches!(u[2], Update::Size(800, 600)));
        let mut bad = vec![0u8, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 1];
        bad.extend_from_slice(&7i32.to_be_bytes());
        assert!(
            read_message(&mut &bad[..]).is_err(),
            "an encoding not asked for is an error"
        );
    }

    #[test]
    fn the_pointer_shape_keeps_only_its_masked_pixels() {
        let mut m = vec![0u8, 0, 0, 1];
        // a 2x1 cursor, hotspot (1, 0): one pixel shown (mask 0b1000_0000)
        m.extend_from_slice(&[0, 1, 0, 0, 0, 2, 0, 1]);
        m.extend_from_slice(&(-239i32).to_be_bytes());
        m.extend_from_slice(&[10, 20, 30, 0, 40, 50, 60, 0, 0x80]);
        let u = read_message(&mut &m[..]).unwrap().unwrap();
        assert!(
            matches!(&u[0], Update::Cursor(1, 0, 2, 1, argb) if argb == &[10, 20, 30, 255, 0, 0, 0, 0]),
            "the shown pixel is opaque, the other clear"
        );
    }
}
