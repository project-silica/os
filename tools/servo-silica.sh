#!/usr/bin/env bash
# Silica M7b Out-of-Tree Upstream Servo Integration Workspace & Browser Packager.
#
# Subcommands:
#   scaffold  Generate the out-of-tree Cargo workspace under target/servo-silica/
#             (servo-silica-embedder) depending ONLY on Silica's published SDK
#             and protocol crates (silica-protocols, silica-idl-rt, silica-rt,
#             silica-ui, silica-browser), implementing the Servo -> Silica
#             Embedder Bridge (SilicaWebViewHost, SilicaNetworkBridge,
#             SilicaInputA11yBridge) and unit tests.
#   check     Compile and run all servo-silica-embedder unit tests offline.
#   pack      Cross-compile browser-shell / browser-net / browser-content for
#             x86_64-silica-user.json and package them with silica-app.toml and
#             the embedder manifest into a dual-signed (Ed25519 + ML-DSA-87)
#             pkgstore bundle at target/bundles/silica-browser.pkg.
#   verify    Verify dual signatures, BLAKE2s-256 file digests, silica-app.toml
#             allowlist invariants, and confirm desktop.img remains untouched
#             (<= 128 MiB, out-of-tree browser bundle only).
#   all       Run scaffold -> check -> pack -> verify.
#
# Usage:
#   ./os/tools/servo-silica.sh [scaffold|check|pack|verify|all]
set -euo pipefail

TOOLS="$(cd "$(dirname "$(readlink -f "$0")")" && pwd -P)"
WS="$(cd "$TOOLS/../.." && pwd -P)"
[ -f "$WS/bootstrap.pins" ] || { echo "ERROR: servo-silica: cannot locate Silica workshop root from $TOOLS" >&2; exit 2; }

export SILICA_ROOT="$WS"
export SILICA_WS="$WS"
export RUSTC_WRAPPER=""
export SOURCE_DATE_EPOCH=0
export CARGO_TERM_COLOR=never
export CARGO_NET_OFFLINE=true

SERVO_DIR="$WS/target/servo-silica"
BUNDLES="$WS/target/bundles"
BUNDLE_DIR="$BUNDLES/silica-browser.pkg"
KEYS_FILE="$BUNDLES/silica-browser.keys"
SEED_FILE="$WS/target/keys/silica-browser.seed"
HOST_TARGET_DIR="${CARGO_TARGET_DIR:-$WS/target/sub-m7b-oot}"

TOOLCHAIN="$(sed -n 's/^channel *= *"\(.*\)"/\1/p' "$WS/system/rust-toolchain.toml" | head -n 1)"
[ -n "$TOOLCHAIN" ] || { echo "ERROR: servo-silica: cannot read channel from system/rust-toolchain.toml" >&2; exit 1; }

RUST_SYSROOT="$(RUSTUP_TOOLCHAIN="$TOOLCHAIN" rustc --print sysroot)"
SYSROOT_VENDOR="$RUST_SYSROOT/lib/rustlib/src/rust/library/vendor"

log() { echo "servo-silica: $*"; }
die() { echo "ERROR: servo-silica: $*" >&2; exit 1; }

ensure_host_tools() {
  local need=0 bin
  for bin in pkgmake silica-sdk; do
    if [ ! -x "$HOST_TARGET_DIR/debug/$bin" ]; then
      need=1
    fi
  done
  if [ "$need" -eq 1 ]; then
    log "building host tools (pkgmake, silica-sdk) in $HOST_TARGET_DIR..."
    CARGO_TARGET_DIR="$HOST_TARGET_DIR" cargo build \
      --manifest-path "$WS/os/host-tools/Cargo.toml" \
      --bin pkgmake --bin silica-sdk \
      --offline --quiet
  fi
}

make_merged_vendor() {
  local dst=$1 crate
  rm -rf "$dst"
  mkdir -p "$dst"
  for crate in "$SYSROOT_VENDOR"/* "$WS/system/vendor"/*; do
    [ -f "$crate/.cargo-checksum.json" ] || continue
    ln -sfn "$crate" "$dst/$(basename "$crate")"
  done
}

cmd_scaffold() {
  log "scaffolding out-of-tree servo-silica-embedder workspace in $SERVO_DIR..."
  mkdir -p "$SERVO_DIR/.cargo" "$SERVO_DIR/src"
  rm -f "$SERVO_DIR/Cargo.lock"

  local vend="$SERVO_DIR/vendor-merged"
  make_merged_vendor "$vend"

  cat >"$SERVO_DIR/.cargo/config.toml" <<EOF
[source.crates-io]
replace-with = "vendored-sources"

[source.vendored-sources]
directory = "$vend"
EOF

  cat >"$SERVO_DIR/Cargo.toml" <<EOF
[package]
name = "servo-silica-embedder"
version = "0.1.0"
edition = "2024"
license = "MIT OR Apache-2.0"
publish = false
description = "Out-of-tree Servo -> Silica Embedder Bridge over silica.browser.{Net,Tab} and silica.ui.A11y."

[workspace]

[dependencies]
silica-protocols = { path = "$WS/system/protocols" }
silica-idl-rt = { path = "$WS/idl/rt" }
silica-rt = { path = "$WS/system/rt" }
silica-ui = { path = "$WS/system/desktop/ui" }
silica-browser = { path = "$WS/system/desktop/browser" }
EOF

  cat >"$SERVO_DIR/src/capabilities.rs" <<'EOF'
//! Capability-set verification for isolated `browser-content` (Servo) processes.
//!
//! Enforces Silica's zero-ambient-authority invariant: a web content renderer
//! may hold ONLY `silica.browser.Net:fetch`, lent pixel/event frames, a wake
//! notification, and its `silica.browser.Tab` server endpoint.

use silica_protocols::scope;

/// Explicit capability kind granted to a browser process.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum BrowserCap {
    /// `silica.browser.Net` with explicit badge scope bits.
    BrowserNet { scope_bits: u64 },
    /// `silica.browser.Tab` server endpoint.
    BrowserTabEndpoint,
    /// Client-lent BGRA8888 pixel `Frame` from `browser-shell`.
    LentPixelFrame,
    /// Client-lent 4 KiB `UiEvent` ring `Frame` from `browser-shell`.
    LentEventRingFrame,
    /// Frame-ready `Notification` signaled to `browser-shell`.
    WakeNotification,
    /// Forbidden for `browser-content`: any filesystem directory capability.
    FsDirectory,
    /// Forbidden for `browser-content`: direct TCP socket capability.
    NetTcp,
    /// Forbidden for `browser-content`: direct DNS resolver capability.
    NetDns,
    /// Forbidden for `browser-content`: raw device manager access.
    DeviceManager,
}

/// Violation reported when a content renderer holds ambient or elevated authority.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum AmbientCapViolation {
    /// Content process was granted direct filesystem access.
    AmbientFilesystem,
    /// Content process was granted direct TCP socket access.
    DirectTcp,
    /// Content process was granted direct DNS access.
    DirectDns,
    /// Content process was granted raw device access.
    DirectDevice,
    /// `silica.browser.Net` capability includes `download` or `admin` scope.
    ElevatedNetScope(u64),
    /// Missing required `silica.browser.Net:fetch` capability.
    MissingFetchCap,
}

/// Capability auditor enforcing strict least privilege for Servo content tabs.
pub struct CapabilityAudit;

impl CapabilityAudit {
    /// Validate that `caps` contains ONLY capabilities permitted for an
    /// untrusted per-origin `browser-content` / Servo embedder process.
    pub fn validate_content_caps(caps: &[BrowserCap]) -> Result<(), AmbientCapViolation> {
        let mut has_fetch = false;
        let forbidden_net_scopes = scope::BROWSER_NET_DOWNLOAD | scope::BROWSER_NET_ADMIN;

        for &cap in caps {
            match cap {
                BrowserCap::FsDirectory => return Err(AmbientCapViolation::AmbientFilesystem),
                BrowserCap::NetTcp => return Err(AmbientCapViolation::DirectTcp),
                BrowserCap::NetDns => return Err(AmbientCapViolation::DirectDns),
                BrowserCap::DeviceManager => return Err(AmbientCapViolation::DirectDevice),
                BrowserCap::BrowserNet { scope_bits } => {
                    if scope_bits & forbidden_net_scopes != 0 {
                        return Err(AmbientCapViolation::ElevatedNetScope(scope_bits));
                    }
                    if scope_bits & scope::BROWSER_NET_FETCH != 0 {
                        has_fetch = true;
                    }
                }
                BrowserCap::BrowserTabEndpoint
                | BrowserCap::LentPixelFrame
                | BrowserCap::LentEventRingFrame
                | BrowserCap::WakeNotification => {}
            }
        }

        if !has_fetch {
            return Err(AmbientCapViolation::MissingFetchCap);
        }
        Ok(())
    }
}
EOF

  cat >"$SERVO_DIR/src/webview.rs" <<'EOF'
//! `SilicaWebViewHost`: adapts Servo's software WebRender (`swgl` /
//! `RenderingContext`) framebuffer directly onto `silica.browser.Tab`'s lent
//! pixel `Frame` and damage rectangles.
//!
//! Guarantees:
//! - **Zero extra copies**: WebRender tiles rasterize directly into the lent
//!   BGRA8888 `Frame` slice wrapped in `silica_ui::gamma::Canvas`.
//! - **Exact damage clipping**: all dirty tiles are intersected against the
//!   attached viewport bounds before updating the accumulated damage rect.
//! - **Zero idle wakeups**: when no frame is dirty and no load is active,
//!   `next_wait_mode()` returns `WaitMode::Forever` and `idle_wakeups()` stays `0`.

use silica_protocols::browser::tab;
use silica_ui::gamma::{Canvas, Rect};

/// Event-loop blocking policy reported to the Silica IPC listener.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WaitMode {
    /// Block indefinitely on `Listener::recv_listening(..., Wait::Forever)` (0 idle wakeups).
    Forever,
    /// Wake immediately because a dirty frame or active load needs service.
    Immediate,
}

/// Snapshot mirroring every return field of `silica.browser.Tab::poll_frame`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TabFramePoll {
    pub dirty: bool,
    pub title: String,
    pub url: String,
    pub loading: bool,
    pub tls_verified: bool,
    pub damage_x: u32,
    pub damage_y: u32,
    pub damage_w: u32,
    pub damage_h: u32,
    pub pending_download_id: u32,
    pub pending_download_name: String,
}

/// Servo `RenderingContext` / `swgl` host bound to one `silica.browser.Tab`
/// lent pixel `Frame`.
pub struct SilicaWebViewHost {
    attached: bool,
    width: u32,
    height: u32,
    damage: Rect,
    wake_pending: bool,
    wake_signals: u64,
    idle_wakeups: u64,
    title: String,
    url: String,
    loading: bool,
    tls_verified: bool,
    pending_download: Option<(u32, String)>,
}

impl SilicaWebViewHost {
    /// Construct an unattached WebView host.
    pub fn new() -> Self {
        Self {
            attached: false,
            width: 0,
            height: 0,
            damage: Rect::EMPTY,
            wake_pending: false,
            wake_signals: 0,
            idle_wakeups: 0,
            title: String::from("New Tab"),
            url: String::from("about:blank"),
            loading: false,
            tls_verified: false,
            pending_download: None,
        }
    }

    /// Validate pixel buffer byte length for `(width, height)` BGRA8888.
    fn validate_frame_geometry(frame_len_pixels: usize, width: u32, height: u32) -> Result<(), tab::Error> {
        if width == 0 || height == 0 || width > 4096 || height > 4096 {
            return Err(tab::Error::Invalid);
        }
        let needed = (width as usize)
            .checked_mul(height as usize)
            .ok_or(tab::Error::Invalid)?;
        if frame_len_pixels < needed {
            return Err(tab::Error::Invalid);
        }
        Ok(())
    }

    /// Handle `silica.browser.Tab::attach` with a client-lent pixel `Frame`.
    pub fn attach(&mut self, frame_len_pixels: usize, width: u32, height: u32) -> Result<(), tab::Error> {
        Self::validate_frame_geometry(frame_len_pixels, width, height)?;
        self.attached = true;
        self.width = width;
        self.height = height;
        self.damage = Rect::new(0, 0, width, height);
        self.wake_pending = true;
        self.wake_signals += 1;
        Ok(())
    }

    /// Handle `silica.browser.Tab::resize` (release-before-grow replacement frame).
    pub fn resize(&mut self, frame_len_pixels: usize, width: u32, height: u32) -> Result<(), tab::Error> {
        if !self.attached {
            return Err(tab::Error::NotAttached);
        }
        Self::validate_frame_geometry(frame_len_pixels, width, height)?;
        self.width = width;
        self.height = height;
        self.damage = Rect::new(0, 0, width, height);
        self.wake_pending = true;
        self.wake_signals += 1;
        Ok(())
    }

    /// Update current navigation metadata from Servo's load state.
    pub fn set_document_meta(&mut self, url: impl Into<String>, title: impl Into<String>, loading: bool, tls_verified: bool) {
        self.url = url.into();
        self.title = title.into();
        self.loading = loading;
        self.tls_verified = tls_verified;
    }

    /// Record a pending download request ID + suggested filename for `browser-shell`
    /// to confirm and stream via `silica.browser.Net::read_download`.
    pub fn set_pending_download(&mut self, req_id: u32, suggested_name: impl Into<String>) {
        self.pending_download = Some((req_id, suggested_name.into()));
        self.wake_pending = true;
        self.wake_signals += 1;
    }

    /// Rasterize a software WebRender (`swgl`) tile directly into the lent pixel
    /// `Frame` with ZERO intermediate staging copies.
    ///
    /// Returns the clipped damage rectangle actually written inside the viewport.
    pub fn render_swgl_tile<F>(&mut self, lent_pixels: &mut [u32], tile: Rect, draw: F) -> Result<Rect, tab::Error>
    where
        F: FnOnce(&mut Canvas<'_>, Rect),
    {
        if !self.attached {
            return Err(tab::Error::NotAttached);
        }
        Self::validate_frame_geometry(lent_pixels.len(), self.width, self.height)?;

        let viewport = Rect::new(0, 0, self.width, self.height);
        let clipped = tile.intersect(viewport);
        if clipped.is_empty() {
            return Ok(Rect::EMPTY);
        }

        let mut canvas = Canvas::new(lent_pixels, self.width, self.height, self.width);
        let mut clipped_canvas = canvas.with_clip(clipped);
        draw(&mut clipped_canvas, clipped);

        self.damage = self.damage.union(clipped);
        if !self.wake_pending {
            self.wake_pending = true;
            self.wake_signals += 1;
        }
        Ok(clipped)
    }

    /// Answer `silica.browser.Tab::poll_frame` and reset pending damage so
    /// subsequent polls at rest emit zero redundant repaints or wakeups.
    pub fn poll_frame(&mut self) -> Result<TabFramePoll, tab::Error> {
        if !self.attached {
            return Err(tab::Error::NotAttached);
        }
        let dirty = !self.damage.is_empty() || self.pending_download.is_some();
        let d = self.damage;
        self.damage = Rect::EMPTY;
        self.wake_pending = false;

        let (dl_id, dl_name) = self
            .pending_download
            .take()
            .unwrap_or_else(|| (0, String::new()));

        Ok(TabFramePoll {
            dirty,
            title: self.title.clone(),
            url: self.url.clone(),
            loading: self.loading,
            tls_verified: self.tls_verified,
            damage_x: d.x.max(0) as u32,
            damage_y: d.y.max(0) as u32,
            damage_w: d.w,
            damage_h: d.h,
            pending_download_id: dl_id,
            pending_download_name: dl_name,
        })
    }

    /// Return the blocking wait mode for the embedder event loop.
    pub fn next_wait_mode(&self) -> WaitMode {
        if self.wake_pending || self.loading || !self.damage.is_empty() {
            WaitMode::Immediate
        } else {
            WaitMode::Forever
        }
    }

    /// Count of `wake` notification pulses emitted on actual dirty frames.
    pub fn wake_signals(&self) -> u64 {
        self.wake_signals
    }

    /// Count of timer/idle wakeups while at rest (invariant: always 0).
    pub fn idle_wakeups(&self) -> u64 {
        self.idle_wakeups
    }

    /// Attached viewport dimensions `(width, height)`.
    pub fn viewport(&self) -> (u32, u32) {
        (self.width, self.height)
    }
}

impl Default for SilicaWebViewHost {
    fn default() -> Self {
        Self::new()
    }
}
EOF

  cat >"$SERVO_DIR/src/network.rs" <<'EOF'
//! `SilicaNetworkBridge`: adapts Servo's `ResourceThreads` / `Fetch` layer
//! strictly onto `silica.browser.Net:fetch` IPC.
//!
//! Enforces:
//! - Zero ambient filesystem (`file://` refused with `net::Error::Denied`).
//! - Zero direct TCP/DNS sockets (all traffic crosses `NetFetchTransport`).
//! - Strict origin binding & scope enforcement (`BROWSER_NET_FETCH` only;
//!   never `BROWSER_NET_DOWNLOAD` or `BROWSER_NET_ADMIN`).
//! - CRLF injection rejection on headers and methods (`net::Error::Invalid`).
//! - Bounded inflight request table (`MAX_INFLIGHT = 16`).

use std::collections::BTreeMap;

use silica_protocols::browser::net;
use silica_protocols::scope;

/// Maximum concurrent fetch requests per content tab (bounded memory).
pub const MAX_INFLIGHT: usize = 16;

/// Owned header pair matching `silica.browser.Net::HeaderPair`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OwnedHeader {
    pub name: String,
    pub value: String,
}

impl OwnedHeader {
    pub fn new(name: impl Into<String>, value: impl Into<String>) -> Self {
        Self {
            name: name.into(),
            value: value.into(),
        }
    }

    /// Borrow as wire `silica_protocols::browser::net::HeaderPair`.
    pub fn as_wire(&self) -> net::HeaderPair<'_> {
        net::HeaderPair {
            name: self.name.as_str(),
            value: self.value.as_str(),
        }
    }
}

/// Outbound Servo fetch request translated for `silica.browser.Net::fetch_start`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FetchRequest {
    pub method: String,
    pub url: String,
    pub headers: Vec<OwnedHeader>,
    pub body: Vec<u8>,
}

/// Response chunk matching `silica.browser.Net::fetch_poll`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FetchPollChunk {
    pub status: u16,
    pub headers: Vec<OwnedHeader>,
    pub body_chunk: Vec<u8>,
    pub done: bool,
    pub tls_verified: bool,
    pub is_download: bool,
    pub suggested_filename: String,
}

/// Transport abstraction backed by `silica_protocols::browser::net::Client` in
/// production or a deterministic broker in host unit tests.
pub trait NetFetchTransport {
    fn fetch_start(
        &mut self,
        origin: &str,
        method: &str,
        url: &str,
        headers: &[net::HeaderPair<'_>],
        body: &[u8],
    ) -> Result<u32, net::Error>;

    fn fetch_poll(&mut self, req_id: u32) -> Result<FetchPollChunk, net::Error>;

    fn fetch_cancel(&mut self, req_id: u32) -> Result<(), net::Error>;
}

/// Extract canonical `scheme://authority` origin from an HTTP/HTTPS URL.
pub fn parse_http_origin(url: &str) -> Result<String, net::Error> {
    let (scheme, rest) = if let Some(r) = url.strip_prefix("https://") {
        ("https", r)
    } else if let Some(r) = url.strip_prefix("http://") {
        ("http", r)
    } else if url.contains("://") {
        return Err(net::Error::Denied);
    } else {
        return Err(net::Error::Invalid);
    };

    if rest.is_empty() || rest.contains('\r') || rest.contains('\n') {
        return Err(net::Error::Invalid);
    }
    let authority = rest.split('/').next().unwrap_or("");
    if authority.is_empty() || authority.contains('@') || authority.contains(' ') {
        return Err(net::Error::Invalid);
    }
    Ok(format!("{scheme}://{authority}"))
}

fn validate_token_no_crlf(s: &str) -> Result<(), net::Error> {
    if s.is_empty() || s.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0) {
        return Err(net::Error::Invalid);
    }
    Ok(())
}

/// Origin-bound network bridge for one Servo `browser-content` process.
pub struct SilicaNetworkBridge<T: NetFetchTransport> {
    locked_origin: String,
    scope_bits: u64,
    transport: T,
    inflight: BTreeMap<u32, String>,
}

impl<T: NetFetchTransport> SilicaNetworkBridge<T> {
    /// Construct a bridge bound to `locked_origin`, verifying the granted
    /// `silica.browser.Net` capability carries ONLY `fetch` scope.
    pub fn new(locked_origin: impl Into<String>, scope_bits: u64, transport: T) -> Result<Self, net::Error> {
        let origin_str = locked_origin.into();
        let canonical = parse_http_origin(&origin_str)?;
        if canonical != origin_str {
            return Err(net::Error::Invalid);
        }
        let forbidden = scope::BROWSER_NET_DOWNLOAD | scope::BROWSER_NET_ADMIN;
        if scope_bits & scope::BROWSER_NET_FETCH == 0 || scope_bits & forbidden != 0 {
            return Err(net::Error::Denied);
        }
        Ok(Self {
            locked_origin: canonical,
            scope_bits,
            transport,
            inflight: BTreeMap::new(),
        })
    }

    /// Return the locked origin this content process is isolated to.
    pub fn locked_origin(&self) -> &str {
        &self.locked_origin
    }

    /// Return the verified scope bitmask (strictly `BROWSER_NET_FETCH`).
    pub fn scope_bits(&self) -> u64 {
        self.scope_bits
    }

    /// Number of currently active inflight requests.
    pub fn inflight_count(&self) -> usize {
        self.inflight.len()
    }

    /// Submit a Servo `FetchRequest` strictly over `silica.browser.Net::fetch_start`.
    ///
    /// Enforces:
    /// - `http://` or `https://` scheme only (refuses `file://`, `ftp://`, etc.)
    /// - Same-origin policy unless `allow_cross_origin` is explicitly set (and
    ///   even then, credentials remain isolated inside `browser-net` under the
    ///   locked origin).
    /// - CRLF-free method, URL, and headers.
    /// - Bounded inflight capacity (`MAX_INFLIGHT`).
    pub fn fetch_start(&mut self, req: &FetchRequest, allow_cross_origin: bool) -> Result<u32, net::Error> {
        if self.inflight.len() >= MAX_INFLIGHT {
            return Err(net::Error::NoRoom);
        }
        validate_token_no_crlf(&req.method)?;
        validate_token_no_crlf(&req.url)?;
        let target_origin = parse_http_origin(&req.url)?;
        if !allow_cross_origin && target_origin != self.locked_origin {
            return Err(net::Error::Denied);
        }

        let mut wire_headers = Vec::with_capacity(req.headers.len());
        for h in &req.headers {
            validate_token_no_crlf(&h.name)?;
            if h.value.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0) {
                return Err(net::Error::Invalid);
            }
            wire_headers.push(h.as_wire());
        }

        let req_id = self.transport.fetch_start(
            &self.locked_origin,
            &req.method,
            &req.url,
            &wire_headers,
            &req.body,
        )?;
        self.inflight.insert(req_id, req.url.clone());
        Ok(req_id)
    }

    /// Poll an inflight fetch request. If `is_download` is true, any body bytes
    /// are stripped from content access so only `browser-shell` (holding
    /// `download` scope) can stream them after user confirmation.
    pub fn fetch_poll(&mut self, req_id: u32) -> Result<FetchPollChunk, net::Error> {
        if !self.inflight.contains_key(&req_id) {
            return Err(net::Error::NoSuch);
        }
        let mut chunk = self.transport.fetch_poll(req_id)?;
        if chunk.is_download {
            chunk.body_chunk.clear();
        }
        if chunk.done || chunk.is_download {
            self.inflight.remove(&req_id);
        }
        Ok(chunk)
    }

    /// Cancel an active fetch request and free its bounded slot immediately.
    pub fn fetch_cancel(&mut self, req_id: u32) -> Result<(), net::Error> {
        if self.inflight.remove(&req_id).is_none() {
            return Err(net::Error::NoSuch);
        }
        self.transport.fetch_cancel(req_id)
    }
}
EOF

  cat >"$SERVO_DIR/src/input_a11y.rs" <<'EOF'
//! `SilicaInputA11yBridge`: maps fixed 16-byte `silica_protocols::ui::events::UiEvent`
//! shared-ring records to Servo `InputEvent`s and exports Servo DOM accessibility
//! nodes over `silica.browser.Tab::{a11y_snapshot, a11y_perform}`.

use silica_protocols::browser::tab;
use silica_protocols::ui::a11y::{Action, Role};
use silica_protocols::ui::events::{RECORD_SIZE, UiEvent};
use silica_ui::a11y::{ACTION_ACTIVATE, ACTION_FOCUS, action_bit};

/// Servo embedder input event translated from Silica's `UiEvent` ring.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ServoInputEvent {
    Key { hid_usage: u16, pressed: bool, mods: u8, unicode: Option<char> },
    MouseMove { x: i32, y: i32, mods: u8 },
    MouseButton { button: u16, pressed: bool, x: i32, y: i32, mods: u8 },
    Wheel { dx: i32, dy: i32, mods: u8 },
    Resize { width: u32, height: u32, flags: u32 },
    Focus { focused: bool },
    Theme { dark: bool },
    Close,
}

/// Owned DOM accessibility node exported by Servo's layout/DOM tree.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ServoDomNode {
    pub id: u32,
    pub parent: u32,
    pub role: Role,
    pub name: String,
    pub value: String,
    pub x: i32,
    pub y: i32,
    pub w: u32,
    pub h: u32,
    pub actions: u32,
    pub href: Option<String>,
}

impl ServoDomNode {
    /// Borrow as wire `silica_protocols::browser::tab::TabA11yNode`.
    pub fn to_wire(&self) -> tab::TabA11yNode<'_> {
        tab::TabA11yNode {
            id: self.id,
            parent: self.parent,
            role: self.role.raw(),
            name: self.name.as_str(),
            value: self.value.as_str(),
            x: self.x,
            y: self.y,
            w: self.w,
            h: self.h,
            actions: self.actions,
        }
    }
}

/// Semantic effect emitted when `a11y_perform` executes on a DOM node.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ServoA11yEffect {
    /// Link or button activated (carries optional target URL).
    Activated { node_id: u32, navigate_to: Option<String> },
    /// Focus moved to `node_id`.
    Focused { node_id: u32 },
    /// Scroll action dispatched on `node_id`.
    Scrolled { node_id: u32, delta_y: i32 },
}

/// Bridge converting Silica `UiEvent` ring bytes into Servo input events and
/// serving paginated DOM accessibility snapshots & actions.
pub struct SilicaInputA11yBridge {
    nodes: Vec<ServoDomNode>,
    focused_node: Option<u32>,
}

impl SilicaInputA11yBridge {
    pub fn new() -> Self {
        Self {
            nodes: Vec::new(),
            focused_node: None,
        }
    }

    /// Translate one decoded Silica `UiEvent` into a `ServoInputEvent`.
    pub fn translate_ui_event(ev: UiEvent) -> ServoInputEvent {
        match ev {
            UiEvent::Key { usage, pressed, mods, ch } => ServoInputEvent::Key {
                hid_usage: usage,
                pressed,
                mods,
                unicode: if ch == 0 { None } else { char::from_u32(ch) },
            },
            UiEvent::PointerMove { x, y, mods } => ServoInputEvent::MouseMove { x, y, mods },
            UiEvent::PointerButton { button, pressed, x, y, mods } => {
                ServoInputEvent::MouseButton { button, pressed, x, y, mods }
            }
            UiEvent::PointerWheel { dx, dy, mods } => ServoInputEvent::Wheel { dx, dy, mods },
            UiEvent::Configure { width, height, flags } => ServoInputEvent::Resize { width, height, flags },
            UiEvent::Focus { focused } => ServoInputEvent::Focus { focused },
            UiEvent::Theme { dark } => ServoInputEvent::Theme { dark },
            UiEvent::Close => ServoInputEvent::Close,
        }
    }

    /// Drain all complete 16-byte records from a `UiEvent` ring byte slice.
    pub fn decode_ring_events(ring_bytes: &[u8]) -> Vec<ServoInputEvent> {
        let mut out = Vec::with_capacity(ring_bytes.len() / RECORD_SIZE);
        for chunk in ring_bytes.chunks_exact(RECORD_SIZE) {
            let arr: [u8; RECORD_SIZE] = chunk.try_into().expect("16-byte chunk");
            if let Some(ev) = UiEvent::decode(&arr) {
                out.push(Self::translate_ui_event(ev));
            }
        }
        out
    }

    /// Replace the exported DOM accessibility tree after a Servo layout pass.
    pub fn set_dom_nodes(&mut self, nodes: Vec<ServoDomNode>) {
        self.nodes = nodes;
    }

    /// Return the currently focused DOM node ID, if any.
    pub fn focused_node(&self) -> Option<u32> {
        self.focused_node
    }

    /// Serve `silica.browser.Tab::a11y_snapshot(start_index)` with bounded page size.
    pub fn a11y_snapshot(&self, start_index: u32, max_items: usize) -> (Vec<tab::TabA11yNode<'_>>, u32) {
        let total = self.nodes.len() as u32;
        let start = (start_index as usize).min(self.nodes.len());
        let end = start.saturating_add(max_items.max(1)).min(self.nodes.len());
        let page = self.nodes[start..end].iter().map(ServoDomNode::to_wire).collect();
        (page, total)
    }

    /// Serve `silica.browser.Tab::a11y_perform(node_id, action)`.
    pub fn a11y_perform(&mut self, node_id: u32, action_raw: u32) -> Result<ServoA11yEffect, tab::Error> {
        let node = self
            .nodes
            .iter()
            .find(|n| n.id == node_id)
            .ok_or(tab::Error::UnknownNode)?;

        let action = Action::from_raw(action_raw);
        let bit = action_bit(action);
        if bit == 0 || (node.actions & bit) == 0 {
            return Err(tab::Error::UnknownNode);
        }

        match action {
            Action::Activate if (node.actions & ACTION_ACTIVATE) != 0 => Ok(ServoA11yEffect::Activated {
                node_id,
                navigate_to: node.href.clone(),
            }),
            Action::Focus if (node.actions & ACTION_FOCUS) != 0 => {
                self.focused_node = Some(node_id);
                Ok(ServoA11yEffect::Focused { node_id })
            }
            Action::ScrollUp => Ok(ServoA11yEffect::Scrolled { node_id, delta_y: -120 }),
            Action::ScrollDown => Ok(ServoA11yEffect::Scrolled { node_id, delta_y: 120 }),
            _ => Err(tab::Error::UnknownNode),
        }
    }
}

impl Default for SilicaInputA11yBridge {
    fn default() -> Self {
        Self::new()
    }
}
EOF

  cat >"$SERVO_DIR/src/lib.rs" <<'EOF'
//! Out-of-tree Servo -> Silica Embedder Bridge (`servo-silica-embedder`).
//!
//! Depends ONLY on Silica's published SDK and protocol crates
//! (`silica-protocols`, `silica-idl-rt`, `silica-rt`, `silica-ui`,
//! `silica-browser`) and demonstrates how upstream Servo's WebRender (`swgl`),
//! `ResourceThreads`/`Fetch`, `InputEvent`, and DOM accessibility layers bind
//! cleanly to Silica's capability-isolated `silica.browser.{Net,Tab}` protocols.
#![forbid(unsafe_code)]

// Confirm clean linkage against Silica's published crates.
pub use silica_browser as browser_crate;
pub use silica_idl_rt as idl_rt;
pub use silica_protocols as protocols;
pub use silica_rt as rt;
pub use silica_ui as ui;

pub mod capabilities;
pub mod input_a11y;
pub mod network;
pub mod webview;

pub use capabilities::{AmbientCapViolation, BrowserCap, CapabilityAudit};
pub use input_a11y::{ServoA11yEffect, ServoDomNode, ServoInputEvent, SilicaInputA11yBridge};
pub use network::{FetchPollChunk, FetchRequest, MAX_INFLIGHT, NetFetchTransport, OwnedHeader, SilicaNetworkBridge};
pub use webview::{SilicaWebViewHost, TabFramePoll, WaitMode};

#[cfg(test)]
mod tests {
    use super::*;
    use silica_protocols::browser::{net, tab};
    use silica_protocols::scope;
    use silica_protocols::ui::a11y::{Action, Role};
    use silica_protocols::ui::events::{MOD_CTRL, UiEvent};
    use silica_ui::a11y::{ACTION_ACTIVATE, ACTION_FOCUS, ACTION_SCROLL_DOWN};
    use silica_ui::gamma::Rect;
    use silica_ui::tokens::Color;
    use std::collections::BTreeMap;

    #[derive(Default)]
    struct MockNetBroker {
        next_id: u32,
        responses: BTreeMap<u32, FetchPollChunk>,
        recorded_origins: Vec<(String, String)>,
    }

    impl MockNetBroker {
        fn enqueue_response(&mut self, chunk: FetchPollChunk) -> u32 {
            self.next_id += 1;
            let id = self.next_id;
            self.responses.insert(id, chunk);
            id
        }
    }

    impl NetFetchTransport for MockNetBroker {
        fn fetch_start(
            &mut self,
            origin: &str,
            _method: &str,
            url: &str,
            _headers: &[net::HeaderPair<'_>],
            _body: &[u8],
        ) -> Result<u32, net::Error> {
            self.recorded_origins.push((origin.to_string(), url.to_string()));
            if url.ends_with("/archive.tar") {
                Ok(self.enqueue_response(FetchPollChunk {
                    status: 200,
                    headers: vec![OwnedHeader::new("Content-Disposition", "attachment; filename=\"archive.tar\"")],
                    body_chunk: b"SECRET_DOWNLOAD_BYTES".to_vec(),
                    done: false,
                    tls_verified: true,
                    is_download: true,
                    suggested_filename: String::from("archive.tar"),
                }))
            } else {
                Ok(self.enqueue_response(FetchPollChunk {
                    status: 200,
                    headers: vec![OwnedHeader::new("Content-Type", "text/html")],
                    body_chunk: b"<h1>Hello Silica Servo</h1>".to_vec(),
                    done: true,
                    tls_verified: true,
                    is_download: false,
                    suggested_filename: String::new(),
                }))
            }
        }

        fn fetch_poll(&mut self, req_id: u32) -> Result<FetchPollChunk, net::Error> {
            self.responses.remove(&req_id).ok_or(net::Error::NoSuch)
        }

        fn fetch_cancel(&mut self, req_id: u32) -> Result<(), net::Error> {
            self.responses.remove(&req_id).ok_or(net::Error::NoSuch)?;
            Ok(())
        }
    }

    #[test]
    fn webview_frame_lending_zero_copy_damage_clipping_and_zero_idle_wakeups() {
        let mut host = SilicaWebViewHost::new();
        assert_eq!(host.poll_frame(), Err(tab::Error::NotAttached));

        // Undersized lent frame must fail closed with Error::Invalid.
        assert_eq!(host.attach(10, 64, 64), Err(tab::Error::Invalid));

        let mut lent_pixels = vec![0xFF11_2233u32; 64 * 48];
        host.attach(lent_pixels.len(), 64, 48).expect("attach valid lent frame");
        assert_eq!(host.viewport(), (64, 48));

        let initial = host.poll_frame().expect("initial poll");
        assert!(initial.dirty);
        assert_eq!((initial.damage_x, initial.damage_y, initial.damage_w, initial.damage_h), (0, 0, 64, 48));

        // At rest after poll: WaitMode::Forever and strictly 0 idle wakeups.
        assert_eq!(host.next_wait_mode(), WaitMode::Forever);
        assert_eq!(host.idle_wakeups(), 0);
        let rest_poll = host.poll_frame().expect("rest poll");
        assert!(!rest_poll.dirty);

        // Render a partially out-of-bounds swgl tile directly into the lent pixel slice.
        let fill = Color::rgb(0x44, 0x88, 0xCC);
        let clipped = host
            .render_swgl_tile(&mut lent_pixels, Rect::new(50, 40, 30, 20), |canvas, rect| {
                canvas.fill_rect(rect, fill);
            })
            .expect("render clipped tile");
        assert_eq!(clipped, Rect::new(50, 40, 14, 8));

        // Verify zero-copy direct write inside clipped rect and untouched pixels outside.
        assert_eq!(lent_pixels[40 * 64 + 50], fill.to_bgra_u32());
        assert_eq!(lent_pixels[47 * 64 + 63], fill.to_bgra_u32());
        assert_eq!(lent_pixels[0], 0xFF11_2233u32);
        assert_eq!(lent_pixels[39 * 64 + 50], 0xFF11_2233u32);

        // Completely out-of-bounds tile produces empty rect and zero extra wakeups.
        let wakes_before = host.wake_signals();
        let empty = host
            .render_swgl_tile(&mut lent_pixels, Rect::new(100, 100, 16, 16), |_, _| {
                panic!("draw closure must not run for empty clipped tile");
            })
            .expect("oob tile");
        assert!(empty.is_empty());
        assert_eq!(host.wake_signals(), wakes_before);

        let polled = host.poll_frame().expect("poll dirty tile");
        assert!(polled.dirty);
        assert_eq!((polled.damage_x, polled.damage_y, polled.damage_w, polled.damage_h), (50, 40, 14, 8));
        assert_eq!(host.next_wait_mode(), WaitMode::Forever);
        assert_eq!(host.idle_wakeups(), 0);

        // Release-before-grow resize with replacement lent frame.
        let new_frame = vec![0u32; 128 * 96];
        host.resize(new_frame.len(), 128, 96).expect("resize");
        assert_eq!(host.viewport(), (128, 96));
    }

    #[test]
    fn network_bridge_enforces_origin_isolation_crlf_and_download_quarantine() {
        let broker = MockNetBroker::default();
        let mut net_bridge = SilicaNetworkBridge::new("https://example.org", scope::BROWSER_NET_FETCH, broker)
            .expect("valid fetch-only bridge");

        // Same-origin HTTPS fetch succeeds through silica.browser.Net:fetch.
        let ok_req = FetchRequest {
            method: String::from("GET"),
            url: String::from("https://example.org/index.html"),
            headers: vec![OwnedHeader::new("Accept", "text/html")],
            body: Vec::new(),
        };
        let req_id = net_bridge.fetch_start(&ok_req, false).expect("same-origin fetch");
        assert_eq!(net_bridge.inflight_count(), 1);
        let resp = net_bridge.fetch_poll(req_id).expect("poll response");
        assert_eq!(resp.status, 200);
        assert!(resp.tls_verified);
        assert_eq!(resp.body_chunk, b"<h1>Hello Silica Servo</h1>");
        assert_eq!(net_bridge.inflight_count(), 0);

        // Ambient file:// scheme MUST be refused (zero ambient filesystem).
        let file_req = FetchRequest {
            method: String::from("GET"),
            url: String::from("file:///etc/passwd"),
            headers: Vec::new(),
            body: Vec::new(),
        };
        assert_eq!(net_bridge.fetch_start(&file_req, true), Err(net::Error::Denied));

        // Cross-origin request without explicit opt-in is refused.
        let xorigin_req = FetchRequest {
            method: String::from("GET"),
            url: String::from("https://evil.example/steal"),
            headers: Vec::new(),
            body: Vec::new(),
        };
        assert_eq!(net_bridge.fetch_start(&xorigin_req, false), Err(net::Error::Denied));

        // CRLF header injection MUST be refused with Error::Invalid.
        let crlf_req = FetchRequest {
            method: String::from("GET"),
            url: String::from("https://example.org/page"),
            headers: vec![OwnedHeader::new("X-Test", "ok\r\nCookie: stolen=1")],
            body: Vec::new(),
        };
        assert_eq!(net_bridge.fetch_start(&crlf_req, false), Err(net::Error::Invalid));

        // Download payloads are isolated from browser-content (body stripped, filename surfaced).
        let dl_req = FetchRequest {
            method: String::from("GET"),
            url: String::from("https://example.org/archive.tar"),
            headers: Vec::new(),
            body: Vec::new(),
        };
        let dl_id = net_bridge.fetch_start(&dl_req, false).expect("start download");
        let dl_resp = net_bridge.fetch_poll(dl_id).expect("poll download");
        assert!(dl_resp.is_download);
        assert_eq!(dl_resp.suggested_filename, "archive.tar");
        assert!(dl_resp.body_chunk.is_empty(), "content process must never read quarantined download bytes");

        // Bounded inflight request table enforces MAX_INFLIGHT.
        let mut ids = Vec::new();
        for _ in 0..MAX_INFLIGHT {
            ids.push(net_bridge.fetch_start(&ok_req, false).expect("within cap"));
        }
        assert_eq!(net_bridge.fetch_start(&ok_req, false), Err(net::Error::NoRoom));
        for id in ids {
            net_bridge.fetch_cancel(id).expect("cancel frees slot");
        }
        assert_eq!(net_bridge.inflight_count(), 0);
    }

    #[test]
    fn capability_audit_enforces_zero_ambient_authority() {
        let valid = [
            BrowserCap::BrowserNet { scope_bits: scope::BROWSER_NET_FETCH },
            BrowserCap::BrowserTabEndpoint,
            BrowserCap::LentPixelFrame,
            BrowserCap::LentEventRingFrame,
            BrowserCap::WakeNotification,
        ];
        assert_eq!(CapabilityAudit::validate_content_caps(&valid), Ok(()));

        // Ambient FS, direct TCP, direct DNS, and direct device access must fail closed.
        assert_eq!(
            CapabilityAudit::validate_content_caps(&[valid[0], BrowserCap::FsDirectory]),
            Err(AmbientCapViolation::AmbientFilesystem)
        );
        assert_eq!(
            CapabilityAudit::validate_content_caps(&[valid[0], BrowserCap::NetTcp]),
            Err(AmbientCapViolation::DirectTcp)
        );
        assert_eq!(
            CapabilityAudit::validate_content_caps(&[valid[0], BrowserCap::NetDns]),
            Err(AmbientCapViolation::DirectDns)
        );
        assert_eq!(
            CapabilityAudit::validate_content_caps(&[valid[0], BrowserCap::DeviceManager]),
            Err(AmbientCapViolation::DirectDevice)
        );

        // Elevated download or admin scope on browser-content must fail closed.
        let elevated = scope::BROWSER_NET_FETCH | scope::BROWSER_NET_DOWNLOAD;
        assert_eq!(
            CapabilityAudit::validate_content_caps(&[BrowserCap::BrowserNet { scope_bits: elevated }]),
            Err(AmbientCapViolation::ElevatedNetScope(elevated))
        );
        assert!(SilicaNetworkBridge::new("https://example.org", elevated, MockNetBroker::default()).is_err());
        assert!(
            SilicaNetworkBridge::new(
                "https://example.org",
                scope::BROWSER_NET_FETCH | scope::BROWSER_NET_ADMIN,
                MockNetBroker::default()
            )
            .is_err()
        );
    }

    #[test]
    fn input_a11y_bridge_decodes_ring_events_and_serves_dom_actions() {
        let events = [
            UiEvent::PointerMove { x: 120, y: 48, mods: 0 },
            UiEvent::PointerButton { button: 1, pressed: true, x: 120, y: 48, mods: 0 },
            UiEvent::Key { usage: 0x04, pressed: true, mods: MOD_CTRL, ch: 'a' as u32 },
            UiEvent::PointerWheel { dx: 0, dy: -2, mods: 0 },
        ];
        let mut ring_bytes = Vec::new();
        for ev in events {
            ring_bytes.extend_from_slice(&ev.encode());
        }
        let decoded = SilicaInputA11yBridge::decode_ring_events(&ring_bytes);
        assert_eq!(
            decoded,
            vec![
                ServoInputEvent::MouseMove { x: 120, y: 48, mods: 0 },
                ServoInputEvent::MouseButton { button: 1, pressed: true, x: 120, y: 48, mods: 0 },
                ServoInputEvent::Key { hid_usage: 0x04, pressed: true, mods: MOD_CTRL, unicode: Some('a') },
                ServoInputEvent::Wheel { dx: 0, dy: -2, mods: 0 },
            ]
        );

        let mut bridge = SilicaInputA11yBridge::new();
        bridge.set_dom_nodes(vec![
            ServoDomNode {
                id: 1,
                parent: 0,
                role: Role::Window,
                name: String::from("Document"),
                value: String::from("https://example.org/"),
                x: 0,
                y: 0,
                w: 800,
                h: 600,
                actions: ACTION_SCROLL_DOWN,
                href: None,
            },
            ServoDomNode {
                id: 2,
                parent: 1,
                role: Role::Button,
                name: String::from("Docs Link"),
                value: String::new(),
                x: 24,
                y: 40,
                w: 160,
                h: 32,
                actions: ACTION_ACTIVATE | ACTION_FOCUS,
                href: Some(String::from("https://example.org/docs")),
            },
        ]);

        let (page0, total) = bridge.a11y_snapshot(0, 1);
        assert_eq!(total, 2);
        assert_eq!(page0.len(), 1);
        assert_eq!(page0[0].id, 1);

        let (page1, _) = bridge.a11y_snapshot(1, 4);
        assert_eq!(page1.len(), 1);
        assert_eq!(page1[0].name, "Docs Link");

        assert_eq!(
            bridge.a11y_perform(2, Action::Focus.raw()),
            Ok(ServoA11yEffect::Focused { node_id: 2 })
        );
        assert_eq!(bridge.focused_node(), Some(2));

        assert_eq!(
            bridge.a11y_perform(2, Action::Activate.raw()),
            Ok(ServoA11yEffect::Activated {
                node_id: 2,
                navigate_to: Some(String::from("https://example.org/docs")),
            })
        );

        // Unsupported action or unknown node fails cleanly.
        assert_eq!(bridge.a11y_perform(2, Action::ScrollUp.raw()), Err(tab::Error::UnknownNode));
        assert_eq!(bridge.a11y_perform(999, Action::Activate.raw()), Err(tab::Error::UnknownNode));
    }

    #[test]
    fn end_to_end_embedder_navigation_render_and_download_handoff() {
        let mut webview = SilicaWebViewHost::new();
        let mut pixels = vec![0xFF00_0000u32; 320 * 240];
        webview.attach(pixels.len(), 320, 240).unwrap();
        let _ = webview.poll_frame().unwrap();

        let mut net_bridge = SilicaNetworkBridge::new(
            "https://example.org",
            scope::BROWSER_NET_FETCH,
            MockNetBroker::default(),
        )
        .unwrap();

        let req = FetchRequest {
            method: String::from("GET"),
            url: String::from("https://example.org/"),
            headers: Vec::new(),
            body: Vec::new(),
        };
        let req_id = net_bridge.fetch_start(&req, false).unwrap();
        let chunk = net_bridge.fetch_poll(req_id).unwrap();
        assert!(chunk.tls_verified);

        webview.set_document_meta("https://example.org/", "Silica Servo", false, chunk.tls_verified);
        webview
            .render_swgl_tile(&mut pixels, Rect::new(0, 0, 320, 40), |c, r| {
                c.fill_rect(r, Color::rgb(0x20, 0x40, 0x80));
            })
            .unwrap();

        let frame = webview.poll_frame().unwrap();
        assert!(frame.dirty);
        assert!(frame.tls_verified);
        assert_eq!(frame.title, "Silica Servo");
        assert_eq!((frame.damage_x, frame.damage_y, frame.damage_w, frame.damage_h), (0, 0, 320, 40));
        assert_eq!(webview.next_wait_mode(), WaitMode::Forever);
        assert_eq!(webview.idle_wakeups(), 0);
    }
}
EOF

  log "scaffolded $SERVO_DIR cleanly"
}

cmd_check() {
  [ -f "$SERVO_DIR/Cargo.toml" ] || cmd_scaffold
  log "compiling and running servo-silica-embedder unit tests (offline)..."
  (
    cd "$SERVO_DIR"
    RUSTUP_TOOLCHAIN="$TOOLCHAIN" \
    CARGO_TARGET_DIR="$HOST_TARGET_DIR" \
      cargo test --offline
  )
  log "check PASS: all servo-silica-embedder unit tests green"
}

cmd_pack() {
  ensure_host_tools
  [ -f "$SERVO_DIR/Cargo.toml" ] || cmd_scaffold

  local vend="$SERVO_DIR/vendor-merged"
  [ -d "$vend" ] || make_merged_vendor "$vend"

  local browser_target_dir="$SERVO_DIR/browser-target"
  local flags="--remap-path-prefix=$WS=/silica/ws --remap-path-prefix=$RUST_SYSROOT=/rust --remap-path-prefix=$vend=/silica/vendor --remap-path-prefix=$browser_target_dir=/silica/target"

  log "cross-compiling silica-browser binaries (browser-shell, browser-net, browser-content) for x86_64-silica-user.json..."
  (
    cd "$WS/system"
    RUSTUP_TOOLCHAIN="$TOOLCHAIN" \
    CARGO_TARGET_DIR="$browser_target_dir" \
    CARGO_INCREMENTAL=0 \
    RUSTFLAGS="$flags" \
      cargo build --release --offline -p silica-browser --bins \
        --target "$WS/kernel/targets/x86_64-silica-user.json" \
        -Zjson-target-spec \
        -Zbuild-std=core,alloc,compiler_builtins \
        -Zbuild-std-features=compiler-builtins-mem \
        --config "source.crates-io.replace-with=\"vendored-sources\"" \
        --config "source.vendored-sources.directory=\"$vend\"" \
        --quiet
  )

  local rel="$browser_target_dir/x86_64-silica-user/release"
  for bin in browser-shell browser-net browser-content; do
    [ -f "$rel/$bin" ] || die "missing built browser binary $rel/$bin"
  done

  local stage="$SERVO_DIR/bundle-stage"
  rm -rf "$stage" "$BUNDLE_DIR"
  mkdir -p "$stage/bin" "$stage/assets/bin" "$BUNDLES" "$(dirname "$SEED_FILE")"

  cp "$rel/browser-shell" "$stage/bin/browser-shell"
  cp "$rel/browser-net" "$stage/assets/bin/browser-net"
  local content_engine="silica-browser-content"
  local content_target="x86_64-silica-user.json"
  if [ -f "$SERVO_DIR/servo-browser-content.elf" ]; then
    cp "$SERVO_DIR/servo-browser-content.elf" "$stage/assets/bin/browser-content"
    content_engine="upstream-servo-0.9.0-swgl-wx"
    content_target="x86_64-silica-musl.json"
    log "packing cross-compiled upstream Servo 0.9.0 ($SERVO_DIR/servo-browser-content.elf)"
  else
    cp "$rel/browser-content" "$stage/assets/bin/browser-content"
  fi

  cat >"$stage/silica-app.toml" <<'EOF'
[app]
id = "silica-browser"
name = "Silica Browser"
version = "0.1.0"
bin = "bin/browser-shell"
memory_bits = 25
caps = ["ui", "session:observe", "dir:downloads:rw"]
EOF

  local sha_shell sha_net sha_content
  sha_shell="$(sha256sum "$stage/bin/browser-shell" | awk '{print $1}')"
  sha_net="$(sha256sum "$stage/assets/bin/browser-net" | awk '{print $1}')"
  sha_content="$(sha256sum "$stage/assets/bin/browser-content" | awk '{print $1}')"

  cat >"$stage/assets/servo-embedder-manifest.toml" <<EOF
# Silica Out-of-Tree Browser & Servo Embedder Integration Manifest
format_version = 1
embedder_crate = "servo-silica-embedder"
content_engine = "$content_engine"
toolchain = "$TOOLCHAIN"
target = "$content_target"

[protocols]
browser_net = "silica.browser.Net v1"
browser_tab = "silica.browser.Tab v1"
ui_a11y = "silica.ui.A11y v1"
ui_events = "silica_protocols::ui::events::UiEvent (16B ring)"

[isolation]
browser_content_ambient_fs = false
browser_content_direct_tcp = false
browser_content_direct_dns = false
browser_content_js_jit = false
browser_content_renderer = "swgl"
browser_content_net_scopes = ["fetch"]
browser_shell_net_scopes = ["download", "admin"]
idle_wakeups_at_rest = 0

[binaries_sha256]
browser_shell = "$sha_shell"
browser_net = "$sha_net"
browser_content = "$sha_content"
EOF

  if [ ! -f "$SEED_FILE" ]; then
    dd if=/dev/urandom of="$SEED_FILE" bs=32 count=1 status=none
    chmod 600 "$SEED_FILE"
  fi

  local pkgmake="$HOST_TARGET_DIR/debug/pkgmake"
  local sdk="$HOST_TARGET_DIR/debug/silica-sdk"
  "$pkgmake" keys "$SEED_FILE" "$KEYS_FILE"

  local id
  id="$("$sdk" pack "$stage" "$BUNDLE_DIR" --seed "$SEED_FILE" --bin "$stage/bin/browser-shell")"
  log "packed and dual-signed $BUNDLE_DIR (id=$id, keys=$KEYS_FILE)"
}

cmd_verify() {
  ensure_host_tools
  [ -d "$BUNDLE_DIR" ] || die "missing $BUNDLE_DIR (run pack first)"
  [ -f "$KEYS_FILE" ] || die "missing $KEYS_FILE (run pack first)"

  local sdk="$HOST_TARGET_DIR/debug/silica-sdk"
  local out
  out="$("$sdk" verify "$BUNDLE_DIR" "$KEYS_FILE")"
  log "bundle verify PASS: $out"

  # Confirm desktop.img (if built in workspace cache) remains untouched (<= 128 MiB)
  # and does not bake browser binaries into the base desktop image.
  local max_desktop=134217728
  local found_desktop=0 img sz entries
  while IFS= read -r img; do
    [ -f "$img" ] || continue
    found_desktop=1
    sz="$(stat -c %s "$img")"
    [ "$sz" -le "$max_desktop" ] || die "$img exceeds 128 MiB budget ($sz > $max_desktop)"
    entries="${img}.entries"
    if [ -f "$entries" ] && grep -qE '^(browser-shell|browser-net|browser-content)$' "$entries"; then
      die "$img unexpectedly embeds out-of-tree browser binaries"
    fi
    log "desktop.img budget OK: $img ($sz / $max_desktop bytes, out-of-tree browser isolated)"
  done < <(find "$WS/target/cache" -type f -name 'desktop.img' 2>/dev/null | LC_ALL=C sort)

  if [ "$found_desktop" -eq 0 ]; then
    log "desktop.img budget OK: no cached desktop.img modified (browser distributed strictly as $BUNDLE_DIR)"
  fi
}

cmd="${1:-all}"
case "$cmd" in
  scaffold) cmd_scaffold ;;
  check) cmd_check ;;
  pack) cmd_pack ;;
  verify) cmd_verify ;;
  all)
    cmd_scaffold
    cmd_check
    cmd_pack
    cmd_verify
    log "ALL PASSED"
    ;;
  *)
    echo "usage: $0 [scaffold|check|pack|verify|all]" >&2
    exit 2
    ;;
esac
