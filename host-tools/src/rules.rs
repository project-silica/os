use std::ops::Range;
use std::path::Path;
use std::process::{Command, ExitCode};

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
enum Kind {
    Rust,
    C,
    Shell,
    Toml,
    Yaml,
    Lines,
    Markup,
}

fn kind(path: &str, text: &str) -> Option<Kind> {
    let name = path.rsplit('/').next().unwrap_or(path);
    let extension = name.rsplit_once('.').map_or("", |(_, e)| e);
    match extension {
        "rs" | "idl" => Some(Kind::Rust),
        "gitignore" | "gitattributes" | "pins" | "tsv" | "txt" | "pem" => Some(Kind::Lines),
        "svg" | "html" | "md" => Some(Kind::Markup),
        "c" | "h" | "cc" | "cpp" | "hpp" | "S" | "ld" => Some(Kind::C),
        "sh" | "bash" | "awk" => Some(Kind::Shell),
        "toml" => Some(Kind::Toml),
        "yml" | "yaml" => Some(Kind::Yaml),
        _ => {
            let first = text.lines().next().unwrap_or("");
            (first.starts_with("#!") && first.ends_with("sh")).then_some(Kind::Shell)
        }
    }
}

fn line_end(b: &[u8], from: usize) -> usize {
    b[from..].iter().position(|c| *c == b'\n').map_or(b.len(), |n| from + n)
}

fn quoted(b: &[u8], open: usize) -> usize {
    let quote = b[open];
    let mut i = open + 1;
    while i < b.len() && b[i] != quote {
        i += if b[i] == b'\\' { 2 } else { 1 };
    }
    (i + 1).min(b.len())
}

fn is_word(c: u8) -> bool {
    c.is_ascii_alphanumeric() || c == b'_' || c >= 0x80
}

fn raw_string(b: &[u8], i: usize) -> Option<usize> {
    if i > 0 && is_word(b[i - 1]) {
        return None;
    }
    let mut at = i;
    if matches!(b[at], b'b' | b'c') {
        at += 1;
    }
    if b.get(at) != Some(&b'r') {
        return None;
    }
    at += 1;
    let hashes = b[at..].iter().take_while(|c| **c == b'#').count();
    at += hashes;
    if b.get(at) != Some(&b'"') {
        return None;
    }
    at += 1;
    while at < b.len() {
        if b[at] == b'"' && b[at + 1..].iter().take_while(|c| **c == b'#').count() >= hashes {
            return Some(at + 1 + hashes);
        }
        at += 1;
    }
    Some(b.len())
}

fn char_literal(text: &str, i: usize) -> Option<usize> {
    let mut rest = text[i + 1..].chars();
    match rest.next()? {
        '\\' => Some(quoted(text.as_bytes(), i)),
        c => (rest.next() == Some('\'')).then(|| i + 2 + c.len_utf8()),
    }
}

fn attribute(b: &[u8], i: usize) -> usize {
    let blank = |mut at: usize| {
        while matches!(b.get(at), Some(b' ' | b'\t' | b'\n')) {
            at += 1;
        }
        at
    };
    let mut at = blank(i + 1);
    if b.get(at) == Some(&b'!') {
        at = blank(at + 1);
    }
    if b.get(at) != Some(&b'[') {
        return i + 1;
    }
    at = blank(at + 1);
    if !b[at..].starts_with(b"doc") {
        return i + 1;
    }
    at = blank(at + 3);
    if b.get(at) != Some(&b'=') {
        return i + 1;
    }
    while at < b.len() && b[at] != b']' {
        at = match b[at] {
            b'"' => quoted(b, at),
            b'r' => raw_string(b, at).unwrap_or(at + 1),
            _ => at + 1,
        };
    }
    (at + 1).min(b.len())
}

fn slashes(text: &str, rust: bool) -> Vec<Range<usize>> {
    let b = text.as_bytes();
    let mut found = Vec::new();
    let mut i = 0;
    while i < b.len() {
        let next = b.get(i + 1).copied();
        match b[i] {
            b'/' if next == Some(b'/') => {
                let end = line_end(b, i);
                found.push(i..end);
                i = end;
            }
            b'/' if next == Some(b'*') => {
                let start = i;
                let mut depth = 1;
                i += 2;
                while i < b.len() && depth > 0 {
                    if b[i..].starts_with(b"*/") {
                        depth -= 1;
                        i += 2;
                    } else if rust && b[i..].starts_with(b"/*") {
                        depth += 1;
                        i += 2;
                    } else {
                        i += 1;
                    }
                }
                let i_end = i.min(b.len());
                found.push(start..i_end);
                i = i_end;
            }
            b'#' if rust => {
                let end = attribute(b, i);
                if end > i + 1 {
                    found.push(i..end);
                }
                i = end;
            }
            b'"' => i = quoted(b, i),
            b'\'' if rust => i = char_literal(text, i).unwrap_or(i + 1),
            b'\'' if i > 0 && b[i - 1].is_ascii_hexdigit() && next.is_some_and(|c| c.is_ascii_hexdigit()) => i += 1,
            b'\'' => i = quoted(b, i).min(line_end(b, i)),
            b'r' | b'b' | b'c' if rust => i = raw_string(b, i).unwrap_or(i + 1),
            b'R' if !rust && next == Some(b'"') => {
                let open = b[i..].iter().position(|c| *c == b'(').map_or(b.len(), |n| i + n);
                let close = format!("){}\"", &text[(i + 2).min(open)..open]);
                i = text[open..].find(&close).map_or(b.len(), |n| open + n + close.len());
            }
            _ => i += 1,
        }
    }
    found
}

struct Shell<'a> {
    text: &'a str,
    b: &'a [u8],
    found: Vec<Range<usize>>,
    documents: Vec<(String, bool)>,
}

impl Shell<'_> {
    fn expansion(&mut self, i: usize) -> usize {
        match self.b.get(i + 1) {
            Some(b'(') if self.b.get(i + 2) == Some(&b'(') => self.arithmetic(i + 3),
            Some(b'(') => self.commands(i + 2, Some(b')')),
            Some(b'{') => self.parameter(i + 2),
            Some(b'\'') => quoted(self.b, i + 1),
            Some(b'"') => self.double(i + 2),
            Some(_) => i + 2,
            None => i + 1,
        }
    }

    fn arithmetic(&mut self, mut i: usize) -> usize {
        let mut depth = 2;
        while i < self.b.len() && depth > 0 {
            match self.b[i] {
                b'$' => {
                    i = self.expansion(i);
                    continue;
                }
                b'(' => depth += 1,
                b')' => depth -= 1,
                _ => {}
            }
            i += 1;
        }
        i
    }

    fn parameter(&mut self, mut i: usize) -> usize {
        while i < self.b.len() {
            match self.b[i] {
                b'}' => return i + 1,
                b'\\' => i += 2,
                b'$' => i = self.expansion(i),
                b'"' => i = self.double(i + 1),
                b'\'' => i = self.single(i),
                b'`' => i = self.commands(i + 1, Some(b'`')),
                _ => i += 1,
            }
        }
        i
    }

    fn single(&self, i: usize) -> usize {
        self.b[i + 1..]
            .iter()
            .position(|c| *c == b'\'')
            .map_or(self.b.len(), |n| i + 2 + n)
    }

    fn double(&mut self, mut i: usize) -> usize {
        while i < self.b.len() {
            match self.b[i] {
                b'"' => return i + 1,
                b'\\' => i += 2,
                b'$' if matches!(self.b.get(i + 1), Some(b'(' | b'{')) => i = self.expansion(i),
                b'`' => i = self.commands(i + 1, Some(b'`')),
                _ => i += 1,
            }
        }
        i
    }

    fn here(&mut self, mut i: usize) -> usize {
        i += 2;
        let tabs = self.b.get(i) == Some(&b'-');
        i += usize::from(tabs);
        while matches!(self.b.get(i), Some(b' ' | b'\t')) {
            i += 1;
        }
        let start = i;
        while i < self.b.len() && !b" \t\n;&|<>()".contains(&self.b[i]) {
            i = match self.b[i] {
                b'\'' => self.single(i),
                b'"' => quoted(self.b, i),
                _ => i + 1,
            };
        }
        let word: String = self.text[start..i].chars().filter(|c| !"'\"\\".contains(*c)).collect();
        self.documents.push((word, tabs));
        i
    }

    fn bodies(&mut self, mut i: usize) -> usize {
        for (word, tabs) in std::mem::take(&mut self.documents) {
            while i < self.b.len() {
                let end = line_end(self.b, i);
                let line = &self.text[i..end];
                i = (end + 1).min(self.b.len());
                if (if tabs { line.trim_start_matches('\t') } else { line }) == word {
                    break;
                }
            }
        }
        i
    }

    fn commands(&mut self, mut i: usize, end: Option<u8>) -> usize {
        let (mut depth, mut cases) = (0, 0);
        let mut fresh = true;
        while i < self.b.len() {
            let c = self.b[i];
            if Some(c) == end && depth == 0 && (c != b')' || cases == 0) {
                return i + 1;
            }
            let was_fresh = std::mem::replace(&mut fresh, false);
            match c {
                b'#' if was_fresh => {
                    let stop = line_end(self.b, i);
                    let line = &self.text[i..stop];
                    let stop = if end == Some(b'`') {
                        line.find('`').map_or(stop, |n| i + n)
                    } else {
                        stop
                    };
                    if !(i == 0 && line.starts_with("#!")) {
                        self.found.push(i..stop);
                    }
                    i = stop;
                }
                b'\n' => {
                    i = self.bodies(i + 1);
                    fresh = true;
                }
                b' ' | b'\t' | b';' | b'&' | b'|' | b'>' => {
                    i += 1;
                    fresh = true;
                }
                b'<' if self.b[i..].starts_with(b"<<<") => i += 3,
                b'<' if self.b[i..].starts_with(b"<<") => i = self.here(i),
                b'<' => i += 1,
                b'(' if was_fresh && self.b.get(i + 1) == Some(&b'(') => i = self.arithmetic(i + 2),
                b'(' => {
                    depth += 1;
                    i += 1;
                    fresh = true;
                }
                b')' => {
                    if depth > 0 {
                        depth -= 1;
                    }
                    i += 1;
                    fresh = true;
                }
                b'\\' => i += 2,
                b'$' => i = self.expansion(i),
                b'"' => i = self.double(i + 1),
                b'\'' => i = self.single(i),
                b'`' => i = self.commands(i + 1, Some(b'`')),
                _ if is_word(c) => {
                    let start = i;
                    while i < self.b.len() && is_word(self.b[i]) {
                        i += 1;
                    }
                    let alone = was_fresh && self.b.get(i).is_none_or(|c| b" \t\n;)&|".contains(c));
                    match &self.text[start..i] {
                        "case" if alone => cases += 1,
                        "esac" if alone && cases > 0 => cases -= 1,
                        _ => {}
                    }
                }
                _ => i += 1,
            }
        }
        i
    }
}

fn shell(text: &str) -> Vec<Range<usize>> {
    let mut shell = Shell {
        text,
        b: text.as_bytes(),
        found: Vec::new(),
        documents: Vec::new(),
    };
    shell.commands(0, None);
    shell.found
}

fn toml(text: &str) -> Vec<Range<usize>> {
    let b = text.as_bytes();
    let mut found = Vec::new();
    let mut i = 0;
    while i < b.len() {
        let triple = |q: &str| {
            text[i..]
                .starts_with(q)
                .then(|| text[i + 3..].find(q).map_or(b.len(), |n| i + n + 6))
        };
        i = match b[i] {
            b'#' => {
                let end = line_end(b, i);
                found.push(i..end);
                end
            }
            b'"' => triple("\"\"\"").unwrap_or_else(|| quoted(b, i)),
            b'\'' => triple("'''").unwrap_or_else(|| {
                b[i + 1..]
                    .iter()
                    .position(|c| *c == b'\'')
                    .map_or(b.len(), |n| i + n + 2)
            }),
            _ => i + 1,
        };
    }
    found
}

fn indent(line: &str) -> usize {
    line.len() - line.trim_start_matches(' ').len()
}

fn yaml(text: &str) -> Vec<Range<usize>> {
    let b = text.as_bytes();
    let mut found = Vec::new();
    let mut at = 0;
    while at < b.len() {
        let end = line_end(b, at);
        let mut i = at;
        while i < end {
            match b[i] {
                b'#' if i == at || b[i - 1] == b' ' => {
                    found.push(i..end);
                    break;
                }
                q @ (b'"' | b'\'') if i == at || b" [{,(".contains(&b[i - 1]) => {
                    i = b[i + 1..end].iter().position(|c| *c == q).map_or(i + 1, |n| i + n + 2);
                }
                _ => i += 1,
            }
        }
        let code = text[at..i.min(end)].trim_end();
        let next = (end + 1).min(b.len());
        at = next;
        if [": |", ": |-", ": |+", ": >", ": >-"].iter().any(|s| code.ends_with(s)) {
            let key = code.trim_start_matches([' ', '-']);
            let outer = code.len() - key.len();
            let mut stop = next;
            while stop < b.len() {
                let end = line_end(b, stop);
                let line = &text[stop..end];
                if !line.trim().is_empty() && indent(line) <= outer {
                    break;
                }
                stop = (end + 1).min(b.len());
            }
            if key.starts_with("run:") {
                found.extend(
                    shell(&text[next..stop])
                        .into_iter()
                        .map(|r| r.start + next..r.end + next),
                );
            }
            at = stop;
        }
    }
    found
}

fn lines(text: &str) -> Vec<Range<usize>> {
    let mut at = 0;
    let mut found = Vec::new();
    for line in text.split_inclusive('\n') {
        if line.starts_with('#') {
            found.push(at..at + line.trim_end_matches('\n').len());
        }
        at += line.len();
    }
    found
}

fn markup(text: &str) -> Vec<Range<usize>> {
    let mut found = Vec::new();
    let mut at = 0;
    while let Some(open) = text[at..].find("<!--").map(|n| at + n) {
        at = text[open..].find("-->").map_or(text.len(), |n| open + n + 3);
        found.push(open..at);
    }
    found
}

fn comments(kind: Kind, text: &str) -> Vec<Range<usize>> {
    match kind {
        Kind::Rust => slashes(text, true),
        Kind::C => slashes(text, false),
        Kind::Shell => shell(text),
        Kind::Toml => toml(text),
        Kind::Yaml => yaml(text),
        Kind::Lines => lines(text),
        Kind::Markup => markup(text),
    }
}

fn strip(text: &str, found: &[Range<usize>]) -> String {
    let mut out = String::with_capacity(text.len());
    let mut at = 0;
    for r in found {
        out.push_str(&text[at..r.start]);
        let ends_line = text[r.end..].trim_start_matches([' ', '\t']).starts_with('\n');
        let before = out.trim_end_matches([' ', '\t']).len();
        at = r.end;
        if ends_line {
            out.truncate(before);
            at += text[at..].find('\n').unwrap_or(0);
            if out.is_empty() || out.ends_with('\n') {
                at += 1;
                while (out.is_empty() || out.ends_with("\n\n")) && text[at..].starts_with('\n') {
                    at += 1;
                }
            }
        } else if text[r.end..].is_empty() {
            out.truncate(before);
        } else if before == out.len() && !text[r.end..].starts_with([' ', '\t']) {
            out.push(' ');
        }
    }
    out.push_str(&text[at..]);
    out
}

const BANNED: &str = concat!("pyth", "on");
const BANNED_FILES: [&str; 7] = ["py", "pyc", "pyo", "pyw", "pyi", "pyz", "ipynb"];

fn theirs(name: &str) -> bool {
    name.split('/').any(|part| part == "vendor" || part == "patches")
}

fn is_script(name: &str) -> bool {
    name.split('/').any(|part| part == "__pycache__")
        || name
            .rsplit_once('.')
            .is_some_and(|(_, e)| BANNED_FILES.contains(&e.to_ascii_lowercase().as_str()))
}

fn mentions(text: &str) -> Vec<Range<usize>> {
    let lower = text.to_ascii_lowercase();
    let b = lower.as_bytes();
    let starts = lower.match_indices(BANNED).map(|(at, _)| at);
    starts
        .map(|at| at..at + BANNED.len())
        .filter(|r| {
            (r.start == 0 || !b[r.start - 1].is_ascii_alphanumeric())
                && b.get(r.end).is_none_or(|c| !c.is_ascii_alphabetic())
        })
        .collect()
}

fn files(root: &Path, only: &[String]) -> Result<Vec<String>, String> {
    let listed = Command::new("git")
        .arg("-C")
        .arg(root)
        .args(["ls-files", "-z", "--cached", "--others", "--exclude-standard", "--"])
        .args(only)
        .output()
        .map_err(|e| format!("git: {e}"))?;
    if !listed.status.success() {
        return Err(format!(
            "{}: {}",
            root.display(),
            String::from_utf8_lossy(&listed.stderr).trim()
        ));
    }
    let names = String::from_utf8(listed.stdout).map_err(|e| format!("a file's name: {e}"))?;
    Ok(names
        .split('\0')
        .filter(|name| {
            let path = root.join(name);
            !name.is_empty() && path.is_file() && !path.is_symlink()
        })
        .map(String::from)
        .collect())
}

fn report(name: &str, text: &str, found: &[Range<usize>]) {
    let (mut at, mut line) = (0, 1);
    for r in found {
        line += text[at..r.start].matches('\n').count();
        at = r.start;
        let start = text[..at].rfind('\n').map_or(0, |n| n + 1);
        println!("{name}:{line}: {}", text[start..].lines().next().unwrap_or("").trim());
    }
}

fn run() -> Result<bool, String> {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let [rule @ ("comments" | "interpreters" | "strip"), root, only @ ..] =
        &args.iter().map(String::as_str).collect::<Vec<_>>()[..]
    else {
        return Err("usage: rules comments|interpreters|strip <root> [path]...".into());
    };
    let root = Path::new(root);
    let only: Vec<String> = only.iter().map(ToString::to_string).collect();
    let mut clean = true;
    for name in files(root, &only)? {
        if *rule == "interpreters" && is_script(&name) {
            println!("{name}: a script of the banned interpreter");
            clean = false;
            continue;
        }
        if theirs(&name) {
            continue;
        }
        let path = root.join(&name);
        let bytes = std::fs::read(&path).map_err(|e| format!("{name}: {e}"))?;
        let Ok(text) = String::from_utf8(bytes) else {
            continue;
        };
        let found = match (*rule, kind(&name, &text)) {
            ("interpreters", _) => mentions(&text),
            (_, Some(kind)) => comments(kind, &text),
            (_, None) => continue,
        };
        if found.is_empty() {
            continue;
        }
        if *rule == "strip" {
            std::fs::write(&path, strip(&text, &found)).map_err(|e| format!("{name}: {e}"))?;
            continue;
        }
        clean = false;
        report(&name, &text, &found);
    }
    Ok(clean)
}

fn main() -> ExitCode {
    match run() {
        Ok(true) => ExitCode::SUCCESS,
        Ok(false) => ExitCode::from(1),
        Err(e) => {
            eprintln!("rules: {e}");
            ExitCode::from(2)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[track_caller]
    fn becomes(kind: Kind, before: &str, after: &str) {
        assert_eq!(strip(before, &comments(kind, before)), after);
        assert!(comments(kind, after).is_empty(), "{after:?} still has one");
    }

    #[test]
    fn rust_keeps_no_documentation() {
        becomes(
            Kind::Rust,
            "#![doc = r\"a]\"]\n#[doc(hidden)]\n#[derive(A)]\nb!(#x)\n",
            "#[doc(hidden)]\n#[derive(A)]\nb!(#x)\n",
        );
        becomes(Kind::Rust, "//! a\n// b\n\n/// c\nfn d() {} // e\n", "fn d() {}\n");
        becomes(Kind::Rust, "a(/* b */ c);\n/* d\n e */\nf\n", "a( c);\nf\n");
        becomes(Kind::Rust, "// a\n// SAFETY: b\n// c\nloop {}\n\n// d\n", "loop {}\n\n");
    }

    #[test]
    fn rust_strings_and_characters_are_not_comments() {
        for text in [
            "\"// a\"",
            "r#\"\"// a\"#",
            "br\"\\\" // x".trim_end_matches(" // x"),
            "'\"' + b'/' + '/'",
            "&'a str // b".trim_end_matches(" // b"),
            "\"\\\\\" / 2",
            "'\\'' / '\u{e9}'",
        ] {
            assert!(comments(Kind::Rust, text).is_empty(), "{text}");
        }
        becomes(Kind::Rust, "f::<'a>('\"', x) // b\n", "f::<'a>('\"', x)\n");
        becomes(Kind::Rust, "/* a /* b */ c */d\n", " d\n");
    }

    #[test]
    fn shell_words_quotes_and_documents() {
        becomes(
            Kind::Shell,
            "#!/bin/sh\n# a\nb # c\n# shellcheck disable=SC1\nd\n",
            "#!/bin/sh\nb\nd\n",
        );
        for text in [
            "echo a#b $# ${x#y} ${#z} \"# c\" '# d' \\# $((16#ff))",
            "cat <<'E'\n# a\nE\n",
            "cat <<-E | b\n\t# a\n\tE\n",
            "x=\"$(a '# b')\"",
            "[[ $a == *'#'* ]]",
            "a <<<\"# b\"",
        ] {
            assert!(comments(Kind::Shell, text).is_empty(), "{text}");
        }
        becomes(
            Kind::Shell,
            "x=$(case a in\n  b) c ;; # d\nesac) # e\nf\n",
            "x=$(case a in\n  b) c ;;\nesac)\nf\n",
        );
        becomes(Kind::Shell, "cat <<A; # b\n# c\nA\n# d\n", "cat <<A;\n# c\nA\n");
    }

    #[test]
    fn tables_and_workflows() {
        becomes(
            Kind::Toml,
            "# a\n[b] # c\nd = \"#\" # e\nf = '#'\ng = \"\"\"\n# h\n\"\"\"\n",
            "[b]\nd = \"#\"\nf = '#'\ng = \"\"\"\n# h\n\"\"\"\n",
        );
        becomes(
            Kind::Yaml,
            "a: b # c\n# d\ne: \"# f\"\n  - run: |\n      g # h\n      # i\n      j '# k'\nl: m#n\n",
            "a: b\ne: \"# f\"\n  - run: |\n      g\n      j '# k'\nl: m#n\n",
        );
    }

    #[test]
    fn c_interfaces_lists_and_markup() {
        becomes(Kind::Lines, "# a\nb #c\n#d\n", "b #c\n");
        becomes(Kind::Markup, "# a\n<!-- b\nc -->\nd\n", "# a\nd\n");
        becomes(
            Kind::Rust,
            "// a\n/// b\nprotocol c version 1 {} // d\n",
            "protocol c version 1 {}\n",
        );
        becomes(
            Kind::C,
            "#define A \"//\" /* b */\nint c = 1'000; // d\nchar e = '\"'; /* f */ int g;\n",
            "#define A \"//\"\nint c = 1'000;\nchar e = '\"';  int g;\n",
        );
    }

    #[test]
    fn the_interpreter_is_found_by_name_and_by_file() {
        let (say, named) = (|s: &str| s.replace('@', BANNED), |s: &str| mentions(s).len());
        assert_eq!(named(&say("@3 x\nexec /usr/bin/@\n\"@3.12\"")), 3);
        assert_eq!(named(&say("c@ @ic x@y")), 0);
        assert_eq!(named(&say("@_BIN=").to_ascii_uppercase()), 1);
        assert!(is_script("vendor/a/b.py") && is_script("a/__pycache__/b") && !is_script("a/py/b.rs"));
        assert!(theirs("a/vendor/b") && theirs("patches/c") && !theirs("vendored/b"));
    }
}
