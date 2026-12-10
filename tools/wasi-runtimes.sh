#!/usr/bin/env bash
# Build, pack, sign, and verify out-of-tree WASI 0.2 Component runtimes:
#   - QuickJS-ng (ES2023 JavaScript) -> target/bundles/wasi-js.wasm + wasi-js.pkg
#   - RustPython (Python 3)          -> target/bundles/wasi-py.wasm + wasi-py.pkg
#
# All upstream sources and build scratch live strictly under target/wasi-runtimes/
# (gitignored). Signed package store bundles live under target/bundles/.
#
# Usage:
#   ./tools/wasi-runtimes.sh [all|js|py|bundle|verify]
set -euo pipefail

. "$(dirname "$(readlink -f "$0")")/lib/common.sh"
. "$TOOLS/lib/build.sh"

WR="$WS/target/wasi-runtimes"
BUNDLES="$WS/target/bundles"
WASI_SDK_VER="${SILICA_WASI_SDK_VER:-34}"
WASI_SDK_VER_MINOR="${SILICA_WASI_SDK_VER_MINOR:-34.0}"
CC="${SILICA_CC:-clang}"
LOG="$WR/build.log"
mkdir -p "$WR" "$BUNDLES"

ensure_host_tool() {
  local name=$1
  host_tool "$name" "$WR/$name.build.log" || die "failed to build host tool $name (see $WR/$name.build.log)"
}

ensure_wasi_sysroot() {
  if [ ! -d "$WR/wasi-sysroot/include/wasm32-wasip2" ]; then
    echo "wasi-runtimes: fetching wasi-sysroot-$WASI_SDK_VER_MINOR..."
    curl -fsSL "https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-$WASI_SDK_VER/wasi-sysroot-$WASI_SDK_VER_MINOR.tar.gz" \
      -o "$WR/wasi-sysroot.tar.gz"
    rm -rf "$WR/wasi-sysroot" "$WR/wasi-sysroot-$WASI_SDK_VER_MINOR"
    tar xzf "$WR/wasi-sysroot.tar.gz" -C "$WR"
    mv "$WR/wasi-sysroot-$WASI_SDK_VER_MINOR" "$WR/wasi-sysroot"
    rm -f "$WR/wasi-sysroot.tar.gz"
  fi
  if [ ! -f "$WR/libclang_rt/libclang_rt-$WASI_SDK_VER_MINOR/wasm32-unknown-wasip2/libclang_rt.builtins.a" ]; then
    echo "wasi-runtimes: fetching libclang_rt-$WASI_SDK_VER_MINOR..."
    curl -fsSL "https://github.com/WebAssembly/wasi-sdk/releases/download/wasi-sdk-$WASI_SDK_VER/libclang_rt-$WASI_SDK_VER_MINOR.tar.gz" \
      -o "$WR/libclang_rt.tar.gz"
    mkdir -p "$WR/libclang_rt"
    tar xzf "$WR/libclang_rt.tar.gz" -C "$WR/libclang_rt"
    rm -f "$WR/libclang_rt.tar.gz"
  fi
}

write_qjs_driver() {
  local dst=$1
  cat >"$dst" <<'EOF'
/* QuickJS-ng ES2023 WASI 0.2 CLI runtime for Silica. */
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <wasi/wasip2.h>
#include "quickjs.h"

extern char **environ;

static JSValue js_print(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    for (int i = 0; i < argc; i++) {
        if (i > 0) putchar(' ');
        const char *s = JS_ToCString(ctx, argv[i]);
        if (!s) return JS_EXCEPTION;
        fputs(s, stdout);
        JS_FreeCString(ctx, s);
    }
    putchar('\n');
    fflush(stdout);
    return JS_UNDEFINED;
}

static JSValue js_read_file(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc < 1) return JS_ThrowTypeError(ctx, "readFile requires a path");
    const char *path = JS_ToCString(ctx, argv[0]);
    if (!path) return JS_EXCEPTION;
    FILE *f = fopen(path, "rb");
    if (!f) {
        int e = errno;
        JS_FreeCString(ctx, path);
        return JS_ThrowPlainError(ctx, "readFile failed: errno=%d (%s)", e, strerror(e));
    }
    size_t cap = 4096, len = 0;
    char *buf = malloc(cap);
    if (!buf) {
        fclose(f);
        JS_FreeCString(ctx, path);
        return JS_ThrowOutOfMemory(ctx);
    }
    for (;;) {
        if (len + 4096 > cap) {
            cap *= 2;
            char *nb = realloc(buf, cap);
            if (!nb) {
                free(buf);
                fclose(f);
                JS_FreeCString(ctx, path);
                return JS_ThrowOutOfMemory(ctx);
            }
            buf = nb;
        }
        size_t n = fread(buf + len, 1, 4096, f);
        len += n;
        if (n < 4096) {
            if (ferror(f)) {
                int e = errno;
                free(buf);
                fclose(f);
                JS_FreeCString(ctx, path);
                return JS_ThrowPlainError(ctx, "readFile read error: errno=%d", e);
            }
            break;
        }
    }
    fclose(f);
    JS_FreeCString(ctx, path);
    JSValue ret = JS_NewStringLen(ctx, buf, len);
    free(buf);
    return ret;
}

static JSValue js_write_file(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    if (argc < 2) return JS_ThrowTypeError(ctx, "writeFile requires (path, content)");
    const char *path = JS_ToCString(ctx, argv[0]);
    if (!path) return JS_EXCEPTION;
    size_t len = 0;
    const char *data = JS_ToCStringLen(ctx, &len, argv[1]);
    if (!data) {
        JS_FreeCString(ctx, path);
        return JS_EXCEPTION;
    }
    FILE *f = fopen(path, "wb");
    if (!f) {
        int e = errno;
        JS_FreeCString(ctx, data);
        JS_FreeCString(ctx, path);
        return JS_ThrowPlainError(ctx, "writeFile failed: errno=%d (%s)", e, strerror(e));
    }
    size_t written = fwrite(data, 1, len, f);
    int ferr = ferror(f);
    int cerr = fclose(f);
    JS_FreeCString(ctx, data);
    JS_FreeCString(ctx, path);
    if (written != len || ferr || cerr != 0) {
        return JS_ThrowPlainError(ctx, "writeFile write error: errno=%d", errno);
    }
    return JS_NewInt64(ctx, (int64_t)written);
}

static JSValue js_env(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val; (void)argc; (void)argv;
    JSValue obj = JS_NewObject(ctx);
    if (JS_IsException(obj)) return obj;
    if (environ) {
        for (char **ep = environ; *ep; ep++) {
            const char *eq = strchr(*ep, '=');
            if (!eq) continue;
            size_t klen = (size_t)(eq - *ep);
            char *key = malloc(klen + 1);
            if (!key) continue;
            memcpy(key, *ep, klen);
            key[klen] = '\0';
            JS_SetPropertyStr(ctx, obj, key, JS_NewString(ctx, eq + 1));
            free(key);
        }
    }
    return obj;
}

static JSValue js_tcp_connect(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    int32_t a = 10, b = 0, c = 2, d = 2, port = 80;
    if (argc >= 5) {
        JS_ToInt32(ctx, &a, argv[0]);
        JS_ToInt32(ctx, &b, argv[1]);
        JS_ToInt32(ctx, &c, argv[2]);
        JS_ToInt32(ctx, &d, argv[3]);
        JS_ToInt32(ctx, &port, argv[4]);
    }
    instance_network_own_network_t net = instance_network_instance_network();
    tcp_create_socket_own_tcp_socket_t sock;
    tcp_create_socket_error_code_t cerr = 0;
    if (!tcp_create_socket_create_tcp_socket(NETWORK_IP_ADDRESS_FAMILY_IPV4, &sock, &cerr)) {
        network_network_drop_own(net);
        return JS_ThrowPlainError(ctx, "tcp-create-socket error=%u", (unsigned)cerr);
    }
    tcp_ip_socket_address_t addr;
    memset(&addr, 0, sizeof(addr));
    addr.tag = NETWORK_IP_SOCKET_ADDRESS_IPV4;
    addr.val.ipv4.port = (uint16_t)port;
    addr.val.ipv4.address.f0 = (uint8_t)a;
    addr.val.ipv4.address.f1 = (uint8_t)b;
    addr.val.ipv4.address.f2 = (uint8_t)c;
    addr.val.ipv4.address.f3 = (uint8_t)d;
    tcp_error_code_t err = 0;
    bool ok = tcp_method_tcp_socket_start_connect(
        tcp_borrow_tcp_socket(sock),
        network_borrow_network(net),
        &addr,
        &err
    );
    tcp_tcp_socket_drop_own(sock);
    network_network_drop_own(net);
    if (!ok) {
        if (err == NETWORK_ERROR_CODE_ACCESS_DENIED) {
            return JS_ThrowPlainError(ctx, "access-denied");
        }
        return JS_ThrowPlainError(ctx, "tcp-connect error=%u", (unsigned)err);
    }
    return JS_NewString(ctx, "connected");
}

static JSValue js_dns_resolve(JSContext *ctx, JSValueConst this_val, int argc, JSValueConst *argv) {
    (void)this_val;
    const char *host = argc >= 1 ? JS_ToCString(ctx, argv[0]) : "example.com";
    if (!host) return JS_EXCEPTION;
    instance_network_own_network_t net = instance_network_instance_network();
    wasip2_string_t name;
    name.ptr = (uint8_t *)host;
    name.len = strlen(host);
    ip_name_lookup_own_resolve_address_stream_t stream;
    ip_name_lookup_error_code_t err = 0;
    bool ok = ip_name_lookup_resolve_addresses(network_borrow_network(net), &name, &stream, &err);
    if (argc >= 1) JS_FreeCString(ctx, host);
    if (ok) {
        ip_name_lookup_resolve_address_stream_drop_own(stream);
    }
    network_network_drop_own(net);
    if (!ok) {
        if (err == NETWORK_ERROR_CODE_ACCESS_DENIED) {
            return JS_ThrowPlainError(ctx, "access-denied");
        }
        return JS_ThrowPlainError(ctx, "dns-resolve error=%u", (unsigned)err);
    }
    return JS_NewString(ctx, "resolved");
}

static char *read_all_stdin(size_t *out_len) {
    size_t cap = 4096, len = 0;
    char *buf = malloc(cap);
    if (!buf) return NULL;
    for (;;) {
        if (len + 4096 + 1 > cap) {
            cap *= 2;
            char *nb = realloc(buf, cap);
            if (!nb) { free(buf); return NULL; }
            buf = nb;
        }
        size_t n = fread(buf + len, 1, 4096, stdin);
        len += n;
        if (n < 4096) break;
    }
    buf[len] = '\0';
    *out_len = len;
    return buf;
}

int main(int argc, char **argv) {
    const char *code = NULL;
    size_t code_len = 0;
    char *owned_code = NULL;
    const char *filename = "<stdin>";

    if (argc >= 3 && strcmp(argv[1], "-e") == 0) {
        code = argv[2];
        code_len = strlen(code);
        filename = "<eval>";
    } else if (argc >= 2 && argv[1][0] != '-') {
        filename = argv[1];
        FILE *f = fopen(filename, "rb");
        if (!f) {
            fprintf(stderr, "wasi-js: cannot open %s: errno=%d\n", filename, errno);
            return 1;
        }
        size_t cap = 4096, len = 0;
        owned_code = malloc(cap);
        if (!owned_code) { fclose(f); return 1; }
        for (;;) {
            if (len + 4096 + 1 > cap) {
                cap *= 2;
                char *nb = realloc(owned_code, cap);
                if (!nb) { free(owned_code); fclose(f); return 1; }
                owned_code = nb;
            }
            size_t n = fread(owned_code + len, 1, 4096, f);
            len += n;
            if (n < 4096) break;
        }
        fclose(f);
        owned_code[len] = '\0';
        code = owned_code;
        code_len = len;
    } else {
        owned_code = read_all_stdin(&code_len);
        if (!owned_code) {
            fprintf(stderr, "wasi-js: out of memory reading stdin\n");
            return 1;
        }
        code = owned_code;
    }

    JSRuntime *rt = JS_NewRuntime();
    if (!rt) { free(owned_code); return 1; }
    JSContext *ctx = JS_NewContext(rt);
    if (!ctx) { JS_FreeRuntime(rt); free(owned_code); return 1; }

    JSValue global = JS_GetGlobalObject(ctx);
    JS_SetPropertyStr(ctx, global, "print", JS_NewCFunction(ctx, js_print, "print", 1));
    JSValue console = JS_NewObject(ctx);
    JS_SetPropertyStr(ctx, console, "log", JS_NewCFunction(ctx, js_print, "log", 1));
    JS_SetPropertyStr(ctx, global, "console", console);
    JSValue silica = JS_NewObject(ctx);
    JS_SetPropertyStr(ctx, silica, "readFile", JS_NewCFunction(ctx, js_read_file, "readFile", 1));
    JS_SetPropertyStr(ctx, silica, "writeFile", JS_NewCFunction(ctx, js_write_file, "writeFile", 2));
    JS_SetPropertyStr(ctx, silica, "env", JS_NewCFunction(ctx, js_env, "env", 0));
    JS_SetPropertyStr(ctx, silica, "tcpConnect", JS_NewCFunction(ctx, js_tcp_connect, "tcpConnect", 5));
    JS_SetPropertyStr(ctx, silica, "dnsResolve", JS_NewCFunction(ctx, js_dns_resolve, "dnsResolve", 1));
    JS_SetPropertyStr(ctx, global, "Silica", silica);
    JS_FreeValue(ctx, global);

    JSValue val = JS_Eval(ctx, code, code_len, filename, JS_EVAL_TYPE_GLOBAL);
    int exit_code = 0;
    if (JS_IsException(val)) {
        JSValue exc = JS_GetException(ctx);
        const char *msg = JS_ToCString(ctx, exc);
        fprintf(stderr, "JS Exception: %s\n", msg ? msg : "<unknown>");
        if (msg) JS_FreeCString(ctx, msg);
        JS_FreeValue(ctx, exc);
        exit_code = 1;
    }
    JS_FreeValue(ctx, val);
    JS_FreeContext(ctx);
    JS_FreeRuntime(rt);
    free(owned_code);
    return exit_code;
}
EOF
}

build_js() {
  ensure_wasi_sysroot
  local packer rust_sysroot rust_host rust_bin sysroot builtins
  packer=$(ensure_host_tool wasmpack)
  rust_sysroot=$(rustc --print sysroot)
  rust_host=$(rustc -vV | sed -n 's/^host: //p')
  rust_bin="$rust_sysroot/lib/rustlib/$rust_host/bin"
  sysroot="$WR/wasi-sysroot"
  builtins="$WR/libclang_rt/libclang_rt-$WASI_SDK_VER_MINOR/wasm32-unknown-wasip2/libclang_rt.builtins.a"

  if [ ! -d "$WR/quickjs-ng" ]; then
    echo "wasi-runtimes: cloning quickjs-ng..."
    git clone --depth 1 https://github.com/quickjs-ng/quickjs.git "$WR/quickjs-ng"
  fi
  mkdir -p "$WR/qjs-build"
  write_qjs_driver "$WR/qjs-build/wasi_js_main.c"

  local -a cflags=(
    --target=wasm32-wasip2
    --sysroot="$sysroot"
    -O2
    -mno-simd128 -mno-tail-call -mno-exception-handling -mno-reference-types -mno-multivalue
    -D_WASI_EMULATED_SIGNAL -D_WASI_EMULATED_PROCESS_CLOCKS -D_WASI_EMULATED_GETPID
    -I "$WR/quickjs-ng"
  )
  echo "wasi-runtimes: compiling QuickJS-ng for wasm32-wasip2..."
  for f in quickjs.c dtoa.c libregexp.c libunicode.c; do
    "$CC" "${cflags[@]}" -c "$WR/quickjs-ng/$f" -o "$WR/qjs-build/${f%.c}.o"
  done
  "$CC" "${cflags[@]}" -c "$WR/qjs-build/wasi_js_main.c" -o "$WR/qjs-build/wasi_js_main.o"

  "$rust_bin/wasm-component-ld" \
    --skip-wit-component \
    -s \
    -L "$sysroot/lib/wasm32-wasip2" \
    "$sysroot/lib/wasm32-wasip2/crt1-command.o" \
    "$WR/qjs-build/wasi_js_main.o" \
    "$WR/qjs-build/quickjs.o" \
    "$WR/qjs-build/dtoa.o" \
    "$WR/qjs-build/libregexp.o" \
    "$WR/qjs-build/libunicode.o" \
    -lc -lm -lwasi-emulated-signal -lwasi-emulated-process-clocks -lwasi-emulated-getpid \
    "$builtins" \
    -o "$WR/qjs-build/wasi-js.core.wasm"

  "$packer" "$WR/qjs-build/wasi-js.core.wasm" "$BUNDLES/wasi-js.wasm"
  echo "wasi-runtimes: built $BUNDLES/wasi-js.wasm ($(wc -c <"$BUNDLES/wasi-js.wasm") bytes)"
}

build_py() {
  local packer toolchain src_dir bin_name
  packer=$(ensure_host_tool wasmpack)
  toolchain="${SILICA_RUSTPY_TOOLCHAIN:-$(cd "$(checkout_of system)" && sed -n 's/^channel *= *"\(.*\)"/\1/p' rust-toolchain.toml)}"
  src_dir="$WR/rustpy-src"
  if [ ! -d "$src_dir" ]; then
    echo "wasi-runtimes: cloning RustPython..."
    git clone --depth 1 https://github.com/RustPython/RustPython.git "$src_dir"
  fi
  if ! rustup target list --toolchain "$toolchain" --installed | grep -qx wasm32-wasip2; then
    rustup target add --toolchain "$toolchain" wasm32-wasip2
  fi
  echo "wasi-runtimes: building RustPython for wasm32-wasip2 with +$toolchain..."
  bin_name=$(sed -n 's/^name *= *"\([^"]*\)"/\1/p' "$src_dir/Cargo.toml" | head -n 1)
  (
    cd "$src_dir"
    RUSTC_WRAPPER="" CARGO_TARGET_DIR="$WR/rustpy-target" \
      cargo +"$toolchain" build --release --target wasm32-wasip2 --bin "$bin_name" \
      --no-default-features --features "freeze-stdlib,stdio,importlib,host_env" \
      --config 'target.wasm32-wasip2.rustflags=["-C", "target-feature=-simd128", "-C", "link-arg=-zstack-size=1048576", "-C", "link-arg=--skip-wit-component"]'
  )
  "$packer" "$WR/rustpy-target/wasm32-wasip2/release/$bin_name.wasm" "$BUNDLES/wasi-py.wasm"
  echo "wasi-runtimes: built $BUNDLES/wasi-py.wasm ($(wc -c <"$BUNDLES/wasi-py.wasm") bytes)"
}

sign_bundles() {
  local pkgmake seed stage id
  pkgmake=$(ensure_host_tool pkgmake)
  seed="$WS/target/keys/wasi-runtimes.seed"
  mkdir -p "$(dirname "$seed")"
  if [ ! -f "$seed" ]; then
    dd if=/dev/urandom of="$seed" bs=32 count=1 status=none
    chmod 600 "$seed"
  fi
  "$pkgmake" keys "$seed" "$BUNDLES/pkg.keys"

  for rt in wasi-js wasi-py; do
    [ -f "$BUNDLES/$rt.wasm" ] || continue
    stage="$WR/stage-$rt"
    rm -rf "$stage" "$BUNDLES/$rt.pkg"
    mkdir -p "$stage" "$BUNDLES/$rt.pkg"
    cp "$BUNDLES/$rt.wasm" "$stage/$rt.wasm"
    cp "$BUNDLES/$rt.wasm" "$BUNDLES/$rt.pkg/$rt.wasm"
    id=$("$pkgmake" bundle "$seed" "$rt" "$stage" "$BUNDLES/$rt.pkg/manifest" "$BUNDLES/$rt.pkg/signature")
    echo "wasi-runtimes: signed $BUNDLES/$rt.pkg (id=$id)"
  done
}

verify_runtimes() {
  [ -d "$WR/verifier" ] || die "missing verifier crate at $WR/verifier"
  echo "wasi-runtimes: running live silica_wasm verification harness..."
  (
    cd "$WR/verifier"
    CARGO_TARGET_DIR="$WS/target/sub-runtimes" \
      cargo run --release -- "$BUNDLES/wasi-js.wasm" "$BUNDLES/wasi-py.wasm"
  )
}

cmd="${1:-all}"
case "$cmd" in
  js) build_js; sign_bundles ;;
  py) build_py; sign_bundles ;;
  bundle) sign_bundles ;;
  verify) verify_runtimes ;;
  all) build_js; build_py; sign_bundles; verify_runtimes ;;
  *) die "usage: $0 [all|js|py|bundle|verify]" ;;
esac
