//! The hardcoding gate (spec/VERIFICATION.md section 2; docs/design/HIG.md):
//! user-facing code says nothing and draws nothing that a message catalog or
//! a design token should say or decide.
//!
//! `hardcode <workshop> <ratchet.tsv> [--update | --init] [--list <crate dir>]`
//!
//! Every crate under `system/desktop/` and `system/sdk/` (but the host-only
//! golden crate) is read, its tests left out, and three things are counted
//! per crate:
//! - `text`: string literals a person could read (a space between words, or a
//!   capitalized word): visible strings belong in a message catalog, keyed and
//!   translatable;
//! - `numbers`: numeric literals other than 0, 1 and 2 (and halves), outside
//!   `tokens.rs`, a documented `const`, a shift amount or a bit mask: sizes,
//!   colours, durations and limits belong in design tokens or a named,
//!   explained constant;
//! - `banned`: words of `docs/design/banned-terms.txt` (internal names a
//!   person should never read) inside the text counted above.
//!
//! Literals inside logging, assertion and panic macros (`println!`, `panic!`,
//! `assert*!`, `unreachable!`, `expect(...)`) are diagnostics, not interface,
//! and are not counted.
//!
//! The ratchet (`os/bench/hardcode.tsv`, one line per crate:
//! `crate<TAB>text<TAB>numbers<TAB>banned`) records today's counts: the work
//! the desktop plan removes. A count above its line is an ERROR (a crate with
//! no line is allowed none); `--update` lowers lines to what is found and
//! never raises one: a raise is a hand edit in a commit that says why.
//! `--init` records the counts found as the ratchet (once, when the gate is
//! introduced).
//! `--list <crate dir>` prints every counted literal with its place, the work
//! list for that crate.
//!
//! Exit status: 0 when no count is above the ratchet, 1 when one is, 2 when
//! the check could not run.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::process::exit;

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
enum Kind {
    Text,
    Number,
    Banned,
}

#[derive(Debug, Default, Clone, Copy, PartialEq, Eq)]
struct Counts {
    text: u64,
    numbers: u64,
    banned: u64,
}

struct Finding {
    kind: Kind,
    line: usize,
    literal: String,
}

/// Macros and methods whose literals are diagnostics.
const DIAGNOSTIC_CALLEES: &[&str] = &[
    "println",
    "print",
    "eprintln",
    "eprint",
    "panic",
    "assert",
    "assert_eq",
    "assert_ne",
    "debug_assert",
    "debug_assert_eq",
    "debug_assert_ne",
    "unreachable",
    "todo",
    "unimplemented",
    "expect",
    "expect_err",
    "include_bytes",
    "include_str",
    "env",
    "concat",
    "cfg",
    "trace",
    "log",
];

/// Numbers that are arithmetic, not decisions.
fn plain_number(text: &str) -> bool {
    // The value without a type suffix (`2u32`, `0.5f32`, `0xFFu8`).
    let value: String = if text.starts_with("0x") {
        text.chars()
            .take_while(|c| c.is_ascii_hexdigit() || *c == 'x' || *c == '_')
            .collect()
    } else {
        text.chars()
            .take_while(|c| c.is_ascii_digit() || *c == '.' || *c == '_')
            .collect()
    };
    let t = value.replace('_', "");
    matches!(
        t.as_str(),
        "0" | "1" | "2" | "0.0" | "1.0" | "2.0" | "0.5" | "0." | "1." | "2." | "0x0" | "0x00"
    )
}

/// A literal a person could read: two letters in a row, and a space between
/// words or a capital followed by lower case.
fn readable(s: &str) -> bool {
    let b = s.as_bytes();
    let letters = b
        .windows(2)
        .any(|w| w[0].is_ascii_alphabetic() && w[1].is_ascii_alphabetic());
    if !letters {
        return false;
    }
    // A protocol name, path or identifier is data, not text.
    if !s.contains(' ') && (s.contains('.') || s.contains('/') || s.contains('_') || s.contains(':')) {
        return false;
    }
    let spaced = s
        .split(' ')
        .filter(|w| w.bytes().any(|c| c.is_ascii_alphabetic()))
        .count()
        >= 2;
    let capital = b
        .windows(2)
        .any(|w| w[0].is_ascii_uppercase() && w[1].is_ascii_lowercase());
    spaced || capital
}

struct Lexer<'a> {
    src: &'a [u8],
    i: usize,
    line: usize,
}

impl Lexer<'_> {
    fn peek(&self, k: usize) -> u8 {
        *self.src.get(self.i + k).unwrap_or(&0)
    }
}

/// Scan one file: the findings outside tests.
fn scan(src: &str, tokens_file: bool, banned: &[String]) -> Vec<Finding> {
    let mut lx = Lexer {
        src: src.as_bytes(),
        i: 0,
        line: 1,
    };
    let mut out = Vec::new();
    // Callee of each open parenthesis/bracket/brace (or "" for none).
    let mut stack: Vec<(u8, String, bool)> = Vec::new();
    let mut last_ident = String::new();
    let mut prev_sig: u8 = b' '; // last significant punctuation byte
    let mut prev_prev_sig: u8 = b' ';
    let mut skip_depth: Option<usize> = None; // inside a #[cfg(test)] item
    let mut pending_test = false;
    let mut in_doc_const = false;
    let mut const_depth: usize = 0;
    let mut saw_doc = false;
    while lx.i < lx.src.len() {
        let c = lx.peek(0);
        // Comments.
        if c == b'/' && lx.peek(1) == b'/' {
            let doc = lx.peek(2) == b'/' || lx.peek(2) == b'!';
            while lx.i < lx.src.len() && lx.peek(0) != b'\n' {
                lx.i += 1;
            }
            if doc {
                saw_doc = true;
            }
            continue;
        }
        if c == b'/' && lx.peek(1) == b'*' {
            let mut depth = 0;
            while lx.i < lx.src.len() {
                if lx.peek(0) == b'/' && lx.peek(1) == b'*' {
                    depth += 1;
                    lx.i += 2;
                } else if lx.peek(0) == b'*' && lx.peek(1) == b'/' {
                    depth -= 1;
                    lx.i += 2;
                    if depth == 0 {
                        break;
                    }
                } else {
                    if lx.peek(0) == b'\n' {
                        lx.line += 1;
                    }
                    lx.i += 1;
                }
            }
            continue;
        }
        if c == b'\n' {
            lx.line += 1;
            lx.i += 1;
            continue;
        }
        if c.is_ascii_whitespace() {
            lx.i += 1;
            continue;
        }
        let in_test = skip_depth.is_some();
        let diagnostic = stack
            .iter()
            .any(|(_, callee, _)| DIAGNOSTIC_CALLEES.contains(&callee.as_str()));
        let documented_const = in_doc_const || tokens_file;
        // Attributes: `#[cfg(test)]` marks the next item as test code.
        if c == b'#' && (lx.peek(1) == b'[' || (lx.peek(1) == b'!' && lx.peek(2) == b'[')) {
            let start = lx.i;
            let mut depth = 0;
            while lx.i < lx.src.len() {
                match lx.peek(0) {
                    b'[' => depth += 1,
                    b']' => {
                        depth -= 1;
                        if depth == 0 {
                            lx.i += 1;
                            break;
                        }
                    }
                    b'\n' => lx.line += 1,
                    _ => {}
                }
                lx.i += 1;
            }
            let attr = &src[start..lx.i];
            if attr.contains("cfg(test)") || attr == "#[test]" {
                pending_test = true;
            }
            continue;
        }
        // String literals (plain, raw, byte).
        let (is_str, prefix) = match (c, lx.peek(1), lx.peek(2)) {
            (b'"', ..) => (true, 0),
            (b'b', b'"', _) => (true, 1),
            (b'r', b'"', _) | (b'r', b'#', _) => (true, 1),
            (b'b', b'r', b'"') | (b'b', b'r', b'#') => (true, 2),
            _ => (false, 0),
        };
        let ident_before = lx.i > 0 && (lx.src[lx.i - 1].is_ascii_alphanumeric() || lx.src[lx.i - 1] == b'_');
        if is_str && !(prefix > 0 && ident_before) {
            let byte_string = c == b'b';
            let raw = lx.src[lx.i..lx.i + prefix].contains(&b'r');
            lx.i += prefix;
            let mut hashes = 0;
            while lx.peek(0) == b'#' {
                hashes += 1;
                lx.i += 1;
            }
            lx.i += 1; // opening quote
            let line = lx.line;
            let start = lx.i;
            loop {
                if lx.i >= lx.src.len() {
                    break;
                }
                let ch = lx.peek(0);
                if ch == b'\n' {
                    lx.line += 1;
                }
                if !raw && ch == b'\\' {
                    lx.i += 2;
                    continue;
                }
                if ch == b'"' && (0..hashes).all(|k| lx.peek(1 + k) == b'#') {
                    break;
                }
                lx.i += 1;
            }
            let lit = String::from_utf8_lossy(&lx.src[start..lx.i.min(lx.src.len())]).into_owned();
            lx.i += 1 + hashes;
            if !in_test && !diagnostic && !byte_string && !documented_const && readable(&lit) {
                out.push(Finding {
                    kind: Kind::Text,
                    line,
                    literal: lit.clone(),
                });
                let lower = lit.to_ascii_lowercase();
                for term in banned {
                    let words = lower.split(|ch: char| !ch.is_ascii_alphanumeric() && ch != '_');
                    if words.clone().any(|w| w == term.as_str()) {
                        out.push(Finding {
                            kind: Kind::Banned,
                            line,
                            literal: format!("{term}: {lit}"),
                        });
                    }
                }
            }
            prev_prev_sig = prev_sig;
            prev_sig = b'"';
            continue;
        }
        // Char literals and lifetimes.
        if c == b'\'' {
            if lx.peek(1) == b'\\' {
                lx.i += 2;
                while lx.i < lx.src.len() && lx.peek(0) != b'\'' {
                    lx.i += 1;
                }
                lx.i += 1;
            } else if lx.peek(2) == b'\'' {
                lx.i += 3;
            } else {
                // A lifetime or a multi-byte char: skip the quote and the name.
                lx.i += 1;
                let s = std::str::from_utf8(&lx.src[lx.i..]).unwrap_or("");
                if let Some(ch) = s.chars().next()
                    && !ch.is_ascii()
                    && s[ch.len_utf8()..].starts_with('\'')
                {
                    lx.i += ch.len_utf8() + 1;
                }
            }
            continue;
        }
        // Numbers.
        if c.is_ascii_digit() && !ident_before {
            let line = lx.line;
            let start = lx.i;
            while lx.i < lx.src.len()
                && (lx.peek(0).is_ascii_alphanumeric()
                    || lx.peek(0) == b'_'
                    || (lx.peek(0) == b'.' && lx.peek(1).is_ascii_digit()))
            {
                lx.i += 1;
            }
            let lit = &src[start..lx.i];
            // A shift amount or a bit mask is format arithmetic; a tuple
            // field (`.0`) is not a number at all.
            let format_op = matches!(prev_sig, b'&' | b'|' | b'^')
                || (matches!(prev_sig, b'<' | b'>') && prev_prev_sig == prev_sig);
            let field = prev_sig == b'.';
            if !in_test && !diagnostic && !documented_const && !format_op && !field && !plain_number(lit) {
                out.push(Finding {
                    kind: Kind::Number,
                    line,
                    literal: lit.to_string(),
                });
            }
            prev_prev_sig = prev_sig;
            prev_sig = b'0';
            continue;
        }
        // Identifiers.
        if c.is_ascii_alphabetic() || c == b'_' {
            let start = lx.i;
            while lx.i < lx.src.len() && (lx.peek(0).is_ascii_alphanumeric() || lx.peek(0) == b'_') {
                lx.i += 1;
            }
            let ident = &src[start..lx.i];
            if ident == "const" || ident == "static" {
                const_depth = stack.len();
                in_doc_const = saw_doc;
            }
            if pending_test
                && matches!(
                    ident,
                    "mod" | "fn" | "impl" | "struct" | "enum" | "use" | "const" | "static"
                )
            {
                // The test item runs to the end of its braces (or `;`).
                skip_depth = Some(stack.len());
                pending_test = false;
            }
            last_ident = ident.to_string();
            prev_prev_sig = prev_sig;
            prev_sig = b'a';
            // A doc comment belongs to the item it precedes, through its
            // visibility (`pub`, `pub(crate)`).
            if !matches!(ident, "pub" | "crate" | "super" | "in" | "self") {
                saw_doc = false;
            }
            continue;
        }
        // Punctuation.
        match c {
            b'(' | b'[' | b'{' => {
                let callee = if prev_sig == b'a' || prev_sig == b'!' {
                    last_ident.clone()
                } else {
                    String::new()
                };
                stack.push((c, callee, false));
            }
            b')' | b']' | b'}' => {
                stack.pop();
                if c == b'}'
                    && let Some(d) = skip_depth
                    && stack.len() == d
                {
                    skip_depth = None;
                }
            }
            b';' => {
                if in_doc_const && stack.len() == const_depth {
                    in_doc_const = false;
                }
                if let Some(d) = skip_depth
                    && stack.len() == d
                {
                    skip_depth = None;
                }
            }
            _ => {}
        }
        if matches!(c, b';' | b'{' | b'}') {
            saw_doc = false;
        }
        prev_prev_sig = prev_sig;
        prev_sig = c;
        lx.i += 1;
    }
    out
}

fn rust_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(entries) = std::fs::read_dir(dir) else { return };
    let mut entries: Vec<_> = entries.flatten().collect();
    entries.sort_by_key(|e| e.file_name());
    for e in entries {
        let p = e.path();
        let name = e.file_name().to_string_lossy().into_owned();
        if p.is_dir() {
            if !matches!(
                name.as_str(),
                "target" | "fuzz" | "tests" | "benches" | "examples" | "goldens" | "fonts" | "icons"
            ) {
                rust_files(&p, out);
            }
        } else if name.ends_with(".rs") {
            out.push(p);
        }
    }
}

/// The crates the gate reads: every crate directory under system/desktop and
/// system/sdk, but the host-only golden crate.
fn crates(ws: &Path) -> Vec<PathBuf> {
    let mut found = Vec::new();
    fn walk(dir: &Path, found: &mut Vec<PathBuf>) {
        if dir.join("Cargo.toml").is_file() && dir.join("src").is_dir() {
            found.push(dir.to_path_buf());
        }
        let Ok(entries) = std::fs::read_dir(dir) else { return };
        for e in entries.flatten() {
            let p = e.path();
            let name = e.file_name().to_string_lossy().into_owned();
            if p.is_dir()
                && !matches!(
                    name.as_str(),
                    "src" | "target" | "fuzz" | "goldens" | "fonts" | "examples"
                )
            {
                walk(&p, found);
            }
        }
    }
    walk(&ws.join("system/desktop"), &mut found);
    found.push(ws.join("system/sdk"));
    found.retain(|c| !c.ends_with("desktop/golden"));
    found.sort();
    found
}

fn read_ratchet(path: &Path) -> Result<BTreeMap<String, Counts>, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("{}: {e}", path.display()))?;
    let mut map = BTreeMap::new();
    for (n, line) in text.lines().enumerate() {
        if line.starts_with('#') || line.trim().is_empty() {
            continue;
        }
        let f: Vec<&str> = line.split('\t').collect();
        let nums: Option<Vec<u64>> = f.get(1..4).map(|v| v.iter().filter_map(|x| x.parse().ok()).collect());
        match (f.first(), nums) {
            (Some(name), Some(v)) if v.len() == 3 => {
                map.insert(
                    name.to_string(),
                    Counts {
                        text: v[0],
                        numbers: v[1],
                        banned: v[2],
                    },
                );
            }
            _ => {
                return Err(format!(
                    "{}:{}: expected crate<TAB>text<TAB>numbers<TAB>banned",
                    path.display(),
                    n + 1
                ));
            }
        }
    }
    Ok(map)
}

const HEADER: &str = "# The hardcoding gate's ratchet (os/host-tools hardcode; spec/VERIFICATION.md\n\
# section 2): per desktop crate, the user-visible string literals outside a\n\
# message catalog, the unexplained numeric literals outside design tokens, and\n\
# the banned internal terms (docs/design/banned-terms.txt) among those strings.\n\
# A count may only fall (hardcode --update lowers it); the desktop plan takes\n\
# every line to zero. Raising a line is a hand edit in a commit that says why.\n\
#   crate\ttext\tnumbers\tbanned\n";

fn main() {
    let args: Vec<String> = std::env::args().collect();
    if args.len() < 3 {
        println!("usage: hardcode <workshop> <ratchet.tsv> [--update | --init] [--list <crate dir>]");
        exit(2);
    }
    let ws = PathBuf::from(&args[1]);
    let ratchet_path = PathBuf::from(&args[2]);
    let update = args.iter().any(|a| a == "--update");
    let init = args.iter().any(|a| a == "--init");
    let list = args
        .iter()
        .position(|a| a == "--list")
        .and_then(|i| args.get(i + 1))
        .cloned();

    let banned: Vec<String> = match std::fs::read_to_string(ws.join("docs/design/banned-terms.txt")) {
        Ok(t) => t
            .lines()
            .map(str::trim)
            .filter(|l| !l.is_empty() && !l.starts_with('#'))
            .map(str::to_ascii_lowercase)
            .collect(),
        Err(e) => {
            println!("no banned-terms list: docs/design/banned-terms.txt: {e}");
            exit(2);
        }
    };
    let ratchet = match read_ratchet(&ratchet_path) {
        Ok(r) => r,
        Err(e) => {
            println!("{e}");
            exit(2);
        }
    };

    let mut found: BTreeMap<String, Counts> = BTreeMap::new();
    for krate in crates(&ws) {
        let name = krate.strip_prefix(&ws).unwrap_or(&krate).to_string_lossy().into_owned();
        let mut files = Vec::new();
        rust_files(&krate.join("src"), &mut files);
        let mut counts = Counts::default();
        for file in files {
            let Ok(src) = std::fs::read_to_string(&file) else {
                continue;
            };
            let tokens = file.file_name().is_some_and(|n| n == "tokens.rs");
            for f in scan(&src, tokens, &banned) {
                match f.kind {
                    Kind::Text => counts.text += 1,
                    Kind::Number => counts.numbers += 1,
                    Kind::Banned => counts.banned += 1,
                }
                if list.as_deref() == Some(name.as_str()) {
                    let rel = file.strip_prefix(&ws).unwrap_or(&file).display().to_string();
                    println!("{rel}:{}: {:?}: {}", f.line, f.kind, f.literal);
                }
            }
        }
        found.insert(name, counts);
    }
    if list.is_some() {
        return;
    }

    let mut failed = false;
    let mut next = BTreeMap::new();
    for (name, c) in &found {
        // A crate with no line (a new one) is allowed none.
        let allowed = ratchet.get(name).copied().unwrap_or_default();
        let over: Vec<String> = [
            ("text", c.text, allowed.text),
            ("numbers", c.numbers, allowed.numbers),
            ("banned", c.banned, allowed.banned),
        ]
        .iter()
        .filter(|(_, now, max)| now > max)
        .map(|(what, now, max)| format!("{what} {now} > {max}"))
        .collect();
        if over.is_empty() {
            println!(
                "hardcode: {name}: text {}/{} numbers {}/{} banned {}/{}",
                c.text, allowed.text, c.numbers, allowed.numbers, c.banned, allowed.banned
            );
        } else if !init {
            println!(
                "ERROR: hardcode: {name}: {} (strings belong in the message catalog, sizes and colours in tokens; hardcode --list {name} lists them)",
                over.join(", ")
            );
            failed = true;
        }
        // --update lowers a line to what is found and never raises it;
        // --init records what is found (once, when the gate is introduced).
        let line = if init {
            *c
        } else {
            Counts {
                text: c.text.min(allowed.text),
                numbers: c.numbers.min(allowed.numbers),
                banned: c.banned.min(allowed.banned),
            }
        };
        next.insert(name.clone(), line);
    }
    if update || init {
        let mut text = String::from(HEADER);
        for (name, c) in &next {
            text.push_str(&format!("{name}\t{}\t{}\t{}\n", c.text, c.numbers, c.banned));
        }
        if let Err(e) = std::fs::write(&ratchet_path, text) {
            println!("{}: {e}", ratchet_path.display());
            exit(2);
        }
        println!("hardcode: ratchet written: {}", ratchet_path.display());
    }
    exit(i32::from(failed));
}

#[cfg(test)]
mod tests {
    use super::*;

    fn kinds(src: &str) -> Vec<(Kind, String)> {
        scan(src, false, &["netd".to_string(), "capability".to_string()])
            .into_iter()
            .map(|f| (f.kind, f.literal))
            .collect()
    }

    #[test]
    fn counts_visible_text_and_unexplained_numbers() {
        let found = kinds("fn f() { draw_text(c, 12, \"Open File\"); let w = 320; label(\"netd is up\"); }");
        assert!(found.contains(&(Kind::Text, "Open File".into())));
        assert!(found.contains(&(Kind::Number, "12".into())));
        assert!(found.contains(&(Kind::Number, "320".into())));
        assert!(found.contains(&(Kind::Banned, "netd: netd is up".into())));
    }

    #[test]
    fn leaves_diagnostics_data_tests_and_documented_constants() {
        let src = "/// Why 4096: the ring's frame.\nconst RING: usize = 4096;\n\
                   const UNDOC: usize = 77;\n\
                   fn f() { println!(\"Hello World {}\", 5); x.expect(\"Bad Thing\"); let id = \"silica.ui.Compositor\"; let a = b >> 16; let m = v & 0xFF; let t = p.0; let z = 1 + 2; let s = \"files\"; }\n\
                   #[cfg(test)]\nmod tests { fn t() { draw(\"Visible Text\", 640); } }\n\
                   fn g() { let q = 99; }";
        let found = kinds(src);
        assert_eq!(
            found,
            vec![(Kind::Number, "77".into()), (Kind::Number, "99".into())],
            "{found:?}"
        );
    }

    #[test]
    fn skips_comments_raw_strings_and_lifetimes() {
        let found = kinds(
            "// \"Not Text\" 42\n/* 43 \"Nor This\" */ fn f<'a>(x: &'a str) -> char { let r = r#\"Raw Text\"#; 'x' }",
        );
        assert_eq!(found, vec![(Kind::Text, "Raw Text".into())], "{found:?}");
    }
}
