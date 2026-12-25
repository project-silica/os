use crate::workshop::Workshop;
use crate::{Done, Stop, stop};
use std::collections::BTreeMap;
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;

const USAGE: &str = "usage: symbolize.sh [--arch <arch>] [--elf <file>] [--bias <hex>] [<log> | -] | --addr <hex>...";

struct Options {
    arch: String,
    elf: Option<PathBuf>,
    bias: u64,
    log: Option<String>,
    addresses: Vec<String>,
}

fn hex(text: &str) -> Option<u64> {
    let digits = text
        .strip_prefix("0x")
        .or_else(|| text.strip_prefix("0X"))
        .unwrap_or(text);
    let plain = (1..=16).contains(&digits.len()) && digits.bytes().all(|b| b.is_ascii_hexdigit());
    plain.then(|| u64::from_str_radix(digits, 16).ok()).flatten()
}

fn options(args: &[String]) -> Result<Options, String> {
    let mut o = Options {
        arch: "amd64".into(),
        elf: None,
        bias: 0,
        log: None,
        addresses: Vec::new(),
    };
    let mut args = args.iter().peekable();
    while let Some(arg) = args.next() {
        let mut value = |what: &str| args.next().ok_or_else(|| format!("{arg} needs {what} ({USAGE})"));
        match arg.as_str() {
            "--arch" => o.arch = value("a value")?.clone(),
            "--elf" => o.elf = Some(PathBuf::from(value("a file")?)),
            "--bias" => {
                let bias = value("a hex number")?;
                o.bias = hex(bias).ok_or_else(|| format!("--bias {bias} is not a hex number ({USAGE})"))?;
            }
            "--addr" => {
                while let Some(address) = args.next_if(|a| !a.starts_with('-')) {
                    hex(address).ok_or_else(|| format!("{address} is not a hex address ({USAGE})"))?;
                    o.addresses.push(address.clone());
                }
                if o.addresses.is_empty() {
                    return Err(format!("--addr needs at least one address ({USAGE})"));
                }
            }
            other if other != "-" && other.starts_with('-') => {
                return Err(format!("unknown argument {other} ({USAGE})"));
            }
            log if o.log.is_none() => o.log = Some(log.to_string()),
            _ => return Err(format!("one log only ({USAGE})")),
        }
    }
    if !o.addresses.is_empty() && o.log.is_some() {
        return Err(format!("give a log or --addr, not both ({USAGE})"));
    }
    if o.arch.is_empty() || !o.arch.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_') {
        return Err(format!("bad --arch {} ({USAGE})", o.arch));
    }
    Ok(o)
}

struct Image {
    elf: PathBuf,
    decoder: String,
    bias: u64,
    code: Vec<(u64, u64)>,
}

fn executable_segments(elf: &[u8]) -> Vec<(u64, u64)> {
    let int = |at: usize, len: usize| -> Option<u64> {
        let bytes = elf.get(at..at.checked_add(len)?)?;
        Some(bytes.iter().rev().fold(0, |n, b| n << 8 | u64::from(*b)))
    };
    let segment = |i: u64| -> Option<(u64, u64)> {
        let at = usize::try_from(int(32, 8)?.checked_add(i * int(54, 2)?)?).ok()?;
        let loaded_code = int(at, 4)? == 1 && int(at + 4, 4)? & 1 == 1;
        loaded_code.then_some((int(at + 16, 8)?, int(at + 40, 8)?))
    };
    (0..int(56, 2).unwrap_or(0)).filter_map(segment).collect()
}

struct Frame {
    function: String,
    place: String,
}

impl Image {
    fn open(o: &Options) -> Result<Image, String> {
        let elf = match &o.elf {
            Some(elf) => elf.clone(),
            None => {
                let workshop = Workshop::find()?;
                let cache = workshop.cache(&workshop.out()?, "kernel")?;
                cache.join("artifacts").join(&o.arch).join("kernel.elf")
            }
        };
        let missing = |_| {
            format!(
                "no kernel ELF at {} (boot the kernel with test.sh first, or pass --elf)",
                elf.display()
            )
        };
        let code = executable_segments(&fs::read(&elf).map_err(missing)?);
        let named = std::env::var("SILICA_ADDR2LINE").unwrap_or_default();
        let choices = if named.is_empty() {
            vec!["llvm-addr2line", "addr2line"]
        } else {
            vec![named.as_str()]
        };
        let runs = |c: &&&str| {
            Command::new(c)
                .arg("--version")
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .status()
                .is_ok_and(|s| s.success())
        };
        let decoder = choices.iter().find(runs).map(|c| c.to_string());
        let decoder = decoder.ok_or("neither llvm-addr2line nor addr2line is installed")?;
        Ok(Image {
            elf,
            decoder,
            bias: o.bias,
            code,
        })
    }

    fn decode(&self, addresses: &[(u64, u64)]) -> Result<BTreeMap<usize, Vec<Frame>>, String> {
        let at = |(address, back): &(u64, u64)| address.wrapping_sub(self.bias).wrapping_sub(*back);
        let in_code =
            |v: u64| self.code.is_empty() || self.code.iter().any(|(base, size)| v.wrapping_sub(*base) < *size);
        let asked: Vec<(usize, u64)> = addresses
            .iter()
            .map(at)
            .enumerate()
            .filter(|(_, v)| in_code(*v))
            .collect();
        let mut frames: BTreeMap<usize, Vec<Frame>> = BTreeMap::new();
        if asked.is_empty() {
            return Ok(frames);
        }
        let failed = |e| format!("cannot run {}: {e}", self.decoder);
        let mut child = Command::new(&self.decoder)
            .args(["-a", "-f", "-C", "-i", "-e"])
            .arg(&self.elf)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(failed)?;
        let list: String = asked.iter().map(|(_, v)| format!("0x{v:x}\n")).collect();
        let mut to = child.stdin.take().ok_or("the decoder has no input")?;
        let writer = thread::spawn(move || to.write_all(list.as_bytes()));
        let out = child.wait_with_output().map_err(failed)?;
        let _ = writer.join();
        let text = String::from_utf8_lossy(&out.stdout);
        let (mut which, mut function) = (None, None);
        for line in text.lines().filter(|l| !l.trim().is_empty()) {
            if line.starts_with("0x") && hex(line).is_some() {
                which = Some(which.map_or(0, |n: usize| n + 1));
                function = None;
            } else if let Some(function) = function.take() {
                let index = which.and_then(|n| asked.get(n)).map(|(i, _)| *i);
                if let Some(index) = index.filter(|_| function != "??") {
                    frames.entry(index).or_default().push(Frame {
                        function,
                        place: line.to_string(),
                    });
                }
            } else {
                function = Some(line.to_string());
            }
        }
        Ok(frames)
    }
}

struct Found {
    line: usize,
    text: String,
    address: u64,
    back: u64,
}

fn hex_run(text: &str) -> usize {
    text.bytes().take_while(u8::is_ascii_hexdigit).count()
}

fn frame_line(line: &str) -> Option<(u64, &str, &str)> {
    let rest = line.trim_start_matches([' ', '\t']).strip_prefix('#')?;
    let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
    let (number, rest) = rest.split_at(digits);
    let rest = rest.strip_prefix(':').unwrap_or(rest);
    let address = rest.trim_start_matches([' ', '\t']);
    if number.is_empty() || address.len() == rest.len() {
        return None;
    }
    let prefix = if address.starts_with("0x") || address.starts_with("0X") {
        2
    } else {
        0
    };
    let digits = hex_run(&address[prefix..]);
    if !(6..=16).contains(&digits) {
        return None;
    }
    let (address, after) = address.split_at(prefix + digits);
    Some((number.parse().unwrap_or(u64::MAX), address, after))
}

fn addresses_in(number: usize, line: &str) -> Vec<Found> {
    let mut found = Vec::new();
    let mut add = |text: &str, back: u64| {
        if let Some(address) = hex(text) {
            found.push(Found {
                line: number,
                text: text.to_string(),
                address,
                back,
            });
        }
    };
    let mut rest = line;
    if let Some((frame, address, after)) = frame_line(line) {
        add(address, u64::from(frame >= 1));
        rest = after;
    }
    while let Some(at) = rest.find("0x").into_iter().chain(rest.find("0X")).min() {
        let digits = hex_run(&rest[at + 2..]);
        let (address, after) = rest[at..].split_at(2 + digits);
        if (6..=16).contains(&digits) {
            add(address, 0);
        }
        rest = after;
    }
    found
}

fn read_log(name: Option<&str>) -> Result<Vec<u8>, String> {
    let mut log = Vec::new();
    match name {
        None | Some("-") => {
            std::io::stdin()
                .read_to_end(&mut log)
                .map_err(|e| format!("cannot read the log: {e}"))?;
        }
        Some(name) if Path::new(name).is_file() => {
            log = fs::read(name).map_err(|e| format!("cannot read {name}: {e}"))?;
        }
        Some(name) => return Err(format!("no log file {name}")),
    }
    Ok(log)
}

pub fn run(args: &[String]) -> Done {
    let o = options(args)?;
    let image = Image::open(&o)?;
    if !o.addresses.is_empty() {
        return addresses(&image, &o.addresses);
    }
    let log = read_log(o.log.as_deref())?;
    let lines: Vec<&[u8]> = log.split_inclusive(|b| *b == b'\n').collect();
    let found: Vec<Found> = lines
        .iter()
        .enumerate()
        .flat_map(|(i, l)| addresses_in(i, &String::from_utf8_lossy(l)))
        .collect();
    let asked: Vec<(u64, u64)> = found.iter().map(|f| (f.address, f.back)).collect();
    let frames = image.decode(&asked)?;
    let mut out = Vec::with_capacity(log.len());
    let mut next = found.iter().enumerate().peekable();
    for (number, line) in lines.iter().enumerate() {
        out.extend_from_slice(line);
        if !line.ends_with(b"\n") {
            out.push(b'\n');
        }
        while let Some((index, at)) = next.next_if(|(_, f)| f.line == number) {
            for f in frames.get(&index).into_iter().flatten() {
                out.extend_from_slice(format!("    {} {} at {}\n", at.text, f.function, f.place).as_bytes());
            }
        }
    }
    std::io::stdout()
        .write_all(&out)
        .or_else(|e| stop(format!("cannot write the log: {e}")))
}

fn addresses(image: &Image, asked: &[String]) -> Done {
    let all: Vec<(u64, u64)> = asked.iter().filter_map(|a| hex(a)).map(|a| (a, 0)).collect();
    let frames = image.decode(&all)?;
    let mut known = true;
    for (index, address) in asked.iter().enumerate() {
        match frames.get(&index) {
            Some(frames) => frames
                .iter()
                .for_each(|f| println!("{address} {} at {}", f.function, f.place)),
            None => {
                println!(
                    "ERROR: symbolize: {address}: no function at this address in {}",
                    image.elf.display()
                );
                known = false;
            }
        }
    }
    if known { Ok(()) } else { Err(Stop::Failed) }
}
