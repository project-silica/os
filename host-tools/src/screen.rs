use std::process::exit;

struct Picture {
    width: usize,
    height: usize,
    pixels: Vec<u8>,
}

impl Picture {
    fn read(path: &str) -> Result<Picture, String> {
        let data = std::fs::read(path).map_err(|e| format!("no picture of the screen: {path}: {e}"))?;
        let mut fields = Vec::new();
        let mut at = 0;
        while fields.len() < 4 {
            while data.get(at).is_some_and(u8::is_ascii_whitespace) {
                at += 1;
            }
            let from = at;
            while data.get(at).is_some_and(|b| !b.is_ascii_whitespace()) {
                at += 1;
            }
            if from == at {
                return Err(format!("{path}: not a PPM picture (its header ends early)"));
            }
            fields.push(String::from_utf8_lossy(&data[from..at]).into_owned());
        }
        let num = |i: usize| {
            fields[i]
                .parse::<usize>()
                .map_err(|_| format!("{path}: not a PPM picture ({:?})", fields[i]))
        };
        let (width, height, max) = (num(1)?, num(2)?, num(3)?);
        if fields[0] != "P6" || max != 255 {
            return Err(format!("{path}: not an 8-bit binary PPM picture ({} {max})", fields[0]));
        }
        let pixels = data.get(at + 1..).unwrap_or_default().to_vec();
        if pixels.len() < width * height * 3 {
            return Err(format!("{path}: {} bytes of pixels for {width}x{height}", pixels.len()));
        }
        Ok(Picture { width, height, pixels })
    }

    fn pixel(&self, x: usize, y: usize) -> [u8; 3] {
        let i = (y * self.width + x) * 3;
        [self.pixels[i], self.pixels[i + 1], self.pixels[i + 2]]
    }
}

fn font(path: &str) -> Result<Vec<(char, [u8; 16])>, String> {
    let source = std::fs::read_to_string(path).map_err(|e| format!("{path}: {e}"))?;
    glyphs(&source).map_err(|e| format!("{path}: {e}"))
}

fn glyphs(source: &str) -> Result<Vec<(char, [u8; 16])>, String> {
    let mut rows = source
        .lines()
        .filter_map(|line| line.trim().strip_prefix('[')?.strip_suffix("],"));
    let mut glyphs = Vec::new();
    for c in ' '..='~' {
        let row = rows
            .next()
            .ok_or_else(|| format!("the font ends before its glyph for {c:?}"))?;
        let bytes: Option<Vec<u8>> = row
            .split(',')
            .map(|v| u8::from_str_radix(v.trim().strip_prefix("0x")?, 16).ok())
            .collect();
        let glyph = bytes
            .and_then(|b| b.try_into().ok())
            .ok_or_else(|| format!("the glyph for {c:?} is not 16 bytes: {row}"))?;
        glyphs.push((c, glyph));
    }
    match rows.next() {
        Some(row) => Err(format!("the font has a glyph after '~': {row}")),
        None => Ok(glyphs),
    }
}

#[test]
fn a_font_is_printable_ascii_in_order() {
    let row = |n: usize| format!("    [{}],\n", vec![format!("0x{n:02x}"); 16].join(", "));
    let font = |n: usize| (0..n).map(row).collect::<String>();
    let read = glyphs(&font(95)).unwrap();
    assert_eq!(read[0], (' ', [0; 16]));
    assert_eq!(read['P' as usize - 32], ('P', [48; 16]));
    assert_eq!(read[94], ('~', [94; 16]));
    assert!(glyphs(&font(94)).unwrap_err().contains("'~'"));
    assert!(glyphs(&font(96)).is_err());
    assert!(glyphs(&font(95).replacen("0x05, ", "", 1)).unwrap_err().contains("'%'"));
}

fn text(shot: &Picture, glyphs: &[(char, [u8; 16])], row: usize, text: &str) -> Result<(), String> {
    for (n, c) in text.chars().enumerate() {
        let Some((_, g)) = glyphs.iter().find(|(k, _)| *k == c) else {
            return Err(format!("the font has no glyph for {c:?}"));
        };
        for (dy, bits) in g.iter().enumerate() {
            for dx in 0..8 {
                let want = if bits & (0x80 >> dx) != 0 { [255; 3] } else { [0; 3] };
                let (x, y) = (n * 8 + dx, row * 16 + dy);
                if x >= shot.width || y >= shot.height {
                    return Err(format!(
                        "character {n} ({c:?}) is off a {}x{} screen",
                        shot.width, shot.height
                    ));
                }
                let got = shot.pixel(x, y);
                if got != want {
                    return Err(format!(
                        "character {n} ({c:?}) of row {row}: pixel ({dx},{dy}) is {got:?}, not {want:?}"
                    ));
                }
            }
        }
    }
    Ok(())
}

fn rows(shot: &Picture, lines: usize) -> Result<(), String> {
    let bg = shot.pixel(shot.width - 1, 0);
    let ends: Vec<usize> = (0..shot.height / 16)
        .map(|r| {
            (r * 16..r * 16 + 16)
                .flat_map(|y| (0..shot.width).map(move |x| (x, y)))
                .filter(|&(x, y)| shot.pixel(x, y) != bg)
                .map(|(x, _)| x + 1)
                .max()
                .unwrap_or(0)
        })
        .collect();
    let text: Vec<usize> = ends
        .iter()
        .enumerate()
        .filter(|(_, n)| **n > 0)
        .map(|(i, _)| i)
        .collect();
    if lines >= ends.len() {
        if text != (0..ends.len()).collect::<Vec<_>>() {
            return Err(format!(
                "the screen scrolled, but its rows of text are {text:?}, not all {}",
                ends.len()
            ));
        }
        return Ok(());
    }
    let from_top = text.iter().enumerate().all(|(i, r)| i == *r);
    if text.len() < lines || text.len() > lines + 1 || !from_top {
        return Err(format!(
            "the screen's rows of text are {text:?}, not the first {lines} or {}",
            lines + 1
        ));
    }
    if !(34 * 8 < ends[0] && ends[0] <= 35 * 8) {
        return Err(format!(
            "the first row of text ends at pixel {}, not in the banner's 35th cell",
            ends[0]
        ));
    }
    Ok(())
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let arg = |i: usize| args.get(i).map(String::as_str);
    let result = match (arg(1), args.len()) {
        (Some("text"), 6) => match (Picture::read(&args[2]), font(&args[3]), args[4].parse::<usize>()) {
            (Ok(shot), Ok(glyphs), Ok(row)) => text(&shot, &glyphs, row, &args[5]),
            (Err(e), ..) | (_, Err(e), _) => {
                println!("{e}");
                exit(2);
            }
            (.., Err(_)) => {
                println!("row {:?} is not a number", args[4]);
                exit(2);
            }
        },
        (Some("golden"), 4 | 5) => {
            let update = match args.get(4).map(String::as_str) {
                None => false,
                Some("--update") => true,
                Some(other) => {
                    println!("unknown argument {other:?} (only --update)");
                    exit(2);
                }
            };
            golden_shots(&args[2], std::path::Path::new(&args[3]), update)
        }
        (Some("rows"), 4) => match (Picture::read(&args[2]), args[3].parse::<usize>()) {
            (Ok(shot), Ok(lines)) => rows(&shot, lines),
            (Err(e), _) => {
                println!("{e}");
                exit(2);
            }
            (_, Err(_)) => {
                println!("{:?} is not a number of lines", args[3]);
                exit(2);
            }
        },
        _ => {
            println!(
                "usage: screen text <shot.ppm> <font.rs> <row> <text> | screen rows <shot.ppm> <lines> | screen golden <console port output> <goldens dir> [--update]"
            );
            exit(2);
        }
    };
    if let Err(e) = result {
        println!("{e}");
        exit(1);
    }
}

struct Shot {
    skip: Vec<silica_golden::Region>,
    image: silica_png::Image,
}

fn parse_skip(text: &str) -> Option<Vec<silica_golden::Region>> {
    if text == "-" {
        return Some(Vec::new());
    }
    text.split(';')
        .map(|r| {
            let v: Vec<u32> = r.split(',').map(|n| n.parse().ok()).collect::<Option<_>>()?;
            match v[..] {
                [x, y, width, height] => Some(silica_golden::Region { x, y, width, height }),
                _ => None,
            }
        })
        .collect()
}

fn read_shots(stream: &[u8]) -> Result<std::collections::BTreeMap<String, Shot>, String> {
    let mut shots = std::collections::BTreeMap::new();
    let mut rest = stream;
    while let Some(start) = rest.windows(7).position(|w| w == b"GOLDEN ") {
        rest = &rest[start..];
        let eol = rest
            .iter()
            .position(|&b| b == b'\n')
            .ok_or("a GOLDEN line without its end")?;
        let line = std::str::from_utf8(&rest[..eol]).map_err(|_| "a GOLDEN line that is not text")?;
        let f: Vec<&str> = line.split(' ').collect();
        let [_, name, w, h, live, len, crc] = f[..] else {
            return Err(format!("malformed line: {line}"));
        };
        let (Ok(w), Ok(h), Some(skip), Ok(len), Ok(crc)) = (
            w.parse::<u32>(),
            h.parse::<u32>(),
            parse_skip(live),
            len.parse::<usize>(),
            u32::from_str_radix(crc, 16),
        ) else {
            return Err(format!("malformed line: {line}"));
        };
        if !silica_golden::valid_name(name) || shots.contains_key(name) {
            return Err(format!("golden name {name:?} is malformed or shown twice"));
        }
        let png = rest
            .get(eol + 1..eol + 1 + len)
            .ok_or_else(|| format!("{name}: the stream ends inside its {len} bytes"))?;
        if silica_png::crc32(png) != crc {
            return Err(format!("{name}: the bytes do not match their CRC-32"));
        }
        let image = silica_png::decode(png, usize::MAX)
            .map_err(|e| format!("{name}: the guest's PNG does not decode: {e:?}"))?;
        if (image.width, image.height) != (w, h) {
            return Err(format!(
                "{name}: announced {w}x{h} but sent {}x{}",
                image.width, image.height
            ));
        }
        shots.insert(name.to_string(), Shot { skip, image });
        rest = &rest[eol + 1 + len..];
    }
    Ok(shots)
}

fn golden_shots(port: &str, goldens: &std::path::Path, update: bool) -> Result<(), String> {
    let stream = std::fs::read(port).map_err(|e| format!("no console port output: {port}: {e}"))?;
    let shots = read_shots(&stream)?;
    if shots.is_empty() {
        return Err(format!("no golden shots in {port}"));
    }
    let review = std::env::var_os("SILICA_GOLDEN_OUT")
        .map_or_else(|| std::env::temp_dir().join("silica-golden"), std::path::PathBuf::from);
    let mut failures = 0;
    for (name, shot) in &shots {
        match silica_golden::check(goldens, name, &shot.image, &shot.skip, &review, update) {
            Ok(silica_golden::Outcome::Matched) => {
                println!("golden: {name}: ok ({} live regions skipped)", shot.skip.len())
            }
            Ok(silica_golden::Outcome::Written) => println!("golden: {name}: written"),
            Err(e) => {
                println!("ERROR: golden: {e}");
                failures += 1;
            }
        }
    }
    if let Ok(dir) = std::fs::read_dir(goldens) {
        for entry in dir.flatten() {
            let file = entry.file_name().to_string_lossy().into_owned();
            if let Some(name) = file.strip_suffix(".png")
                && !shots.contains_key(name)
            {
                if update {
                    std::fs::remove_file(entry.path()).map_err(|e| format!("{file}: {e}"))?;
                    println!("golden: {name}: removed (no screen shows it any more)");
                } else {
                    println!(
                        "ERROR: golden: {name}: no shot shows it (stale golden; tools/golden.sh --update removes it)"
                    );
                    failures += 1;
                }
            }
        }
    }
    if failures > 0 {
        Err(format!("{failures} of {} goldens failed", shots.len()))
    } else {
        Ok(())
    }
}
