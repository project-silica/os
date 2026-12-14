//! Pure-Rust RFC 8536 (TZif v2/v3) IANA timezone compiler.
//!
//! Reads canonical IANA zoneinfo files from `/usr/share/zoneinfo` (or `--zoneinfo <dir>`)
//! and generates a compact `#![no_std]` Rust table (`system/desktop/ui/src/tzdata.rs`)
//! containing real UTC offset and DST transitions for 2020..=2045 plus baseline offsets.
//!
//! Usage:
//!   tzgen [--zoneinfo /usr/share/zoneinfo] <out.rs>

use std::env;
use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};
use std::process;

/// Canonical IANA timezones compiled into the system image (grouped geographically).
const ZONES: &[(&str, &str)] = &[
    ("UTC", "Coordinated Universal Time"),
    ("Pacific/Honolulu", "Honolulu"),
    ("America/Anchorage", "Anchorage"),
    ("America/Los_Angeles", "Los Angeles"),
    ("America/Denver", "Denver"),
    ("America/Phoenix", "Phoenix"),
    ("America/Chicago", "Chicago"),
    ("America/Mexico_City", "Mexico City"),
    ("America/New_York", "New York"),
    ("America/Toronto", "Toronto"),
    ("America/Bogota", "Bogota"),
    ("America/Santiago", "Santiago"),
    ("America/Sao_Paulo", "Sao Paulo"),
    ("America/Argentina/Buenos_Aires", "Buenos Aires"),
    ("Atlantic/Reykjavik", "Reykjavik"),
    ("Europe/London", "London"),
    ("Europe/Dublin", "Dublin"),
    ("Europe/Lisbon", "Lisbon"),
    ("Europe/Paris", "Paris"),
    ("Europe/Berlin", "Berlin"),
    ("Europe/Madrid", "Madrid"),
    ("Europe/Rome", "Rome"),
    ("Europe/Amsterdam", "Amsterdam"),
    ("Europe/Zurich", "Zurich"),
    ("Europe/Stockholm", "Stockholm"),
    ("Europe/Warsaw", "Warsaw"),
    ("Europe/Athens", "Athens"),
    ("Europe/Helsinki", "Helsinki"),
    ("Europe/Istanbul", "Istanbul"),
    ("Africa/Cairo", "Cairo"),
    ("Africa/Johannesburg", "Johannesburg"),
    ("Africa/Lagos", "Lagos"),
    ("Africa/Nairobi", "Nairobi"),
    ("Asia/Riyadh", "Riyadh"),
    ("Asia/Dubai", "Dubai"),
    ("Asia/Karachi", "Karachi"),
    ("Asia/Kolkata", "Kolkata"),
    ("Asia/Dhaka", "Dhaka"),
    ("Asia/Bangkok", "Bangkok"),
    ("Asia/Jakarta", "Jakarta"),
    ("Asia/Singapore", "Singapore"),
    ("Asia/Hong_Kong", "Hong Kong"),
    ("Asia/Shanghai", "Shanghai"),
    ("Asia/Taipei", "Taipei"),
    ("Asia/Seoul", "Seoul"),
    ("Asia/Tokyo", "Tokyo"),
    ("Australia/Perth", "Perth"),
    ("Australia/Adelaide", "Adelaide"),
    ("Australia/Sydney", "Sydney"),
    ("Pacific/Auckland", "Auckland"),
];

/// Window of Unix seconds kept in the compact transition table (2020-01-01 to 2046-01-01).
const MIN_UNIX: i64 = 1_577_836_800;
const MAX_UNIX: i64 = 2_398_377_600;

struct Transition {
    at_utc: i64,
    offset_secs: i32,
    is_dst: bool,
    abbr: String,
}

struct ParsedZone {
    initial_offset: i32,
    initial_dst: bool,
    initial_abbr: String,
    transitions: Vec<Transition>,
}

fn read_u32_be(b: &[u8], off: usize) -> Result<u32, String> {
    let s = b.get(off..off + 4).ok_or_else(|| "truncated u32".to_string())?;
    Ok(u32::from_be_bytes([s[0], s[1], s[2], s[3]]))
}

fn read_i32_be(b: &[u8], off: usize) -> Result<i32, String> {
    Ok(read_u32_be(b, off)? as i32)
}

fn read_i64_be(b: &[u8], off: usize) -> Result<i64, String> {
    let s = b.get(off..off + 8).ok_or_else(|| "truncated i64".to_string())?;
    Ok(i64::from_be_bytes([s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7]]))
}

fn parse_tzif_block(data: &[u8], v2: bool) -> Result<(ParsedZone, usize), String> {
    if data.len() < 44 || &data[0..4] != b"TZif" {
        return Err("not a TZif header".to_string());
    }
    let isutcnt = read_u32_be(data, 20)? as usize;
    let isstdcnt = read_u32_be(data, 24)? as usize;
    let leapcnt = read_u32_be(data, 28)? as usize;
    let timecnt = read_u32_be(data, 32)? as usize;
    let typecnt = read_u32_be(data, 36)? as usize;
    let charcnt = read_u32_be(data, 40)? as usize;
    if typecnt == 0 {
        return Err("TZif typecnt == 0".to_string());
    }

    let time_size = if v2 { 8 } else { 4 };
    let leap_size = if v2 { 12 } else { 8 };

    let mut pos = 44usize;
    let times_off = pos;
    pos += timecnt * time_size;
    let types_idx_off = pos;
    pos += timecnt;
    let ttinfo_off = pos;
    pos += typecnt * 6;
    let abbr_off = pos;
    pos += charcnt;
    pos += leapcnt * leap_size;
    pos += isstdcnt;
    pos += isutcnt;
    if pos > data.len() {
        return Err("truncated TZif body".to_string());
    }

    let mut ttinfos: Vec<(i32, bool, String)> = Vec::with_capacity(typecnt);
    for i in 0..typecnt {
        let base = ttinfo_off + i * 6;
        let utoff = read_i32_be(data, base)?;
        let isdst = data[base + 4] != 0;
        let idx = data[base + 5] as usize;
        let abbr_slice = &data[abbr_off..abbr_off + charcnt];
        let end = abbr_slice
            .get(idx..)
            .and_then(|s| s.iter().position(|&c| c == 0))
            .map_or(charcnt, |n| idx + n);
        let abbr = String::from_utf8_lossy(abbr_slice.get(idx..end).unwrap_or(b"UTC")).into_owned();
        ttinfos.push((utoff, isdst, abbr));
    }

    let mut initial = ttinfos[0].clone();
    let mut transitions = Vec::new();
    for i in 0..timecnt {
        let at_utc = if v2 {
            read_i64_be(data, times_off + i * 8)?
        } else {
            i64::from(read_i32_be(data, times_off + i * 4)?)
        };
        let ti = data[types_idx_off + i] as usize;
        let (utoff, isdst, abbr) = ttinfos.get(ti).ok_or_else(|| "bad ttinfo index".to_string())?.clone();
        if at_utc < MIN_UNIX {
            initial = (utoff, isdst, abbr);
        } else if at_utc <= MAX_UNIX {
            transitions.push(Transition {
                at_utc,
                offset_secs: utoff,
                is_dst: isdst,
                abbr,
            });
        }
    }

    Ok((
        ParsedZone {
            initial_offset: initial.0,
            initial_dst: initial.1,
            initial_abbr: initial.2,
            transitions,
        },
        pos,
    ))
}

fn parse_tzif_file(path: &Path) -> Result<ParsedZone, String> {
    let data = fs::read(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    if data.len() < 44 || &data[0..4] != b"TZif" {
        return Err(format!("{}: invalid TZif magic", path.display()));
    }
    let version = data[4];
    let (v1_zone, v1_end) = parse_tzif_block(&data, false)?;
    if version >= b'2' && v1_end < data.len() {
        let (v2_zone, _) = parse_tzif_block(&data[v1_end..], true)?;
        Ok(v2_zone)
    } else {
        Ok(v1_zone)
    }
}

fn main() {
    let args: Vec<String> = env::args().skip(1).collect();
    let mut zoneinfo = PathBuf::from("/usr/share/zoneinfo");
    let mut out_path: Option<PathBuf> = None;

    let mut i = 0;
    while i < args.len() {
        if args[i] == "--zoneinfo" && i + 1 < args.len() {
            zoneinfo = PathBuf::from(&args[i + 1]);
            i += 2;
        } else {
            out_path = Some(PathBuf::from(&args[i]));
            i += 1;
        }
    }
    let Some(out_path) = out_path else {
        eprintln!("usage: tzgen [--zoneinfo /usr/share/zoneinfo] <out.rs>");
        process::exit(2);
    };

    let mut out = String::new();
    let _ = writeln!(
        out,
        "// @generated by os/host-tools `tzgen` from IANA tzdata (RFC 8536 TZif)."
    );
    let _ = writeln!(out, "// Do not edit by hand; re-run `tzgen` to refresh.");
    let _ = writeln!(out);
    let _ = writeln!(out, "/// One UTC transition entry inside a compiled [`TzZone`].");
    let _ = writeln!(out, "#[derive(Clone, Copy, Debug, PartialEq, Eq)]");
    let _ = writeln!(out, "pub struct TzTransition {{");
    let _ = writeln!(out, "    pub at_utc: i64,");
    let _ = writeln!(out, "    pub offset_secs: i32,");
    let _ = writeln!(out, "    pub is_dst: bool,");
    let _ = writeln!(out, "    pub abbr: &'static str,");
    let _ = writeln!(out, "}}");
    let _ = writeln!(out);
    let _ = writeln!(out, "/// One compiled IANA timezone entry.");
    let _ = writeln!(out, "#[derive(Clone, Copy, Debug)]");
    let _ = writeln!(out, "pub struct TzZone {{");
    let _ = writeln!(out, "    pub id: &'static str,");
    let _ = writeln!(out, "    pub city: &'static str,");
    let _ = writeln!(out, "    pub initial_offset: i32,");
    let _ = writeln!(out, "    pub initial_dst: bool,");
    let _ = writeln!(out, "    pub initial_abbr: &'static str,");
    let _ = writeln!(out, "    pub transitions: &'static [TzTransition],");
    let _ = writeln!(out, "}}");
    let _ = writeln!(out);
    let _ = writeln!(out, "pub const ZONES: &[TzZone] = &[");

    for &(id, city) in ZONES {
        let p = zoneinfo.join(id);
        let parsed = match parse_tzif_file(&p) {
            Ok(z) => z,
            Err(e) => {
                eprintln!("tzgen: {e}");
                process::exit(1);
            }
        };
        let _ = writeln!(out, "    TzZone {{");
        let _ = writeln!(out, "        id: {:?},", id);
        let _ = writeln!(out, "        city: {:?},", city);
        let _ = writeln!(out, "        initial_offset: {},", parsed.initial_offset);
        let _ = writeln!(out, "        initial_dst: {},", parsed.initial_dst);
        let _ = writeln!(out, "        initial_abbr: {:?},", parsed.initial_abbr);
        if parsed.transitions.is_empty() {
            let _ = writeln!(out, "        transitions: &[],");
        } else {
            let _ = writeln!(out, "        transitions: &[");
            for tr in &parsed.transitions {
                let _ = writeln!(
                    out,
                    "            TzTransition {{ at_utc: {}, offset_secs: {}, is_dst: {}, abbr: {:?} }},",
                    tr.at_utc, tr.offset_secs, tr.is_dst, tr.abbr
                );
            }
            let _ = writeln!(out, "        ],");
        }
        let _ = writeln!(out, "    }},");
    }

    let _ = writeln!(out, "];");

    if let Err(e) = fs::write(&out_path, out) {
        eprintln!("tzgen: write {}: {e}", out_path.display());
        process::exit(1);
    }
}
