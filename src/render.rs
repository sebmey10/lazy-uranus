//! Turn nbformat outputs into styled "virtual lines" for Neovim:
//! ANSI colours become highlight groups, `\r` progress bars collapse,
//! images are written to a cache dir so the editor can display them.

use base64::Engine;
use serde::Serialize;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::path::Path;

pub type Chunk = (String, String);

#[derive(Debug, Default, Serialize)]
pub struct Rendered {
    pub lines: Vec<Vec<Chunk>>,
    pub images: Vec<Image>,
    pub files: Vec<String>,
    pub truncated: usize,
    /// where in the notebook the cell failed, when the traceback says so
    pub error: Option<ErrorAt>,
}

#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct ErrorAt {
    /// execution count of the cell holding the line
    pub count: i64,
    /// 1-based line in that cell
    pub line: usize,
    pub message: String,
}

#[derive(Debug, Serialize)]
pub struct Image {
    pub path: String,
    pub mime: String,
    /// index into `lines` of the placeholder line
    pub line: usize,
    pub width: Option<u32>,
    pub height: Option<u32>,
}

/// Terminal overwrite semantics for `\r` (progress bars). A trailing `\r` is kept so
/// that the next streamed chunk still overwrites the line.
pub fn collapse_cr(text: &str) -> String {
    if !text.contains('\r') {
        return text.to_string();
    }
    let mut out = String::with_capacity(text.len());
    let normalized = text.replace("\r\n", "\n");
    let mut parts = normalized.split('\n').peekable();
    while let Some(line) = parts.next() {
        let mut buf: Vec<char> = Vec::new();
        let mut cur = 0usize;
        for ch in line.chars() {
            if ch == '\r' {
                cur = 0;
            } else if cur < buf.len() {
                buf[cur] = ch;
                cur += 1;
            } else {
                buf.push(ch);
                cur += 1;
            }
        }
        out.extend(buf.iter());
        if line.ends_with('\r') {
            out.push('\r');
        }
        if parts.peek().is_some() {
            out.push('\n');
        }
    }
    out
}

const BASIC: [&str; 8] = [
    "Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White",
];

fn xterm256(n: u8) -> String {
    if n < 8 {
        return format!("UraynusAnsi{}", BASIC[n as usize]);
    }
    if n < 16 {
        return format!("UraynusAnsiBright{}", BASIC[(n - 8) as usize]);
    }
    let (r, g, b) = if n >= 232 {
        let v = 8 + (n - 232) as u32 * 10;
        (v, v, v)
    } else {
        let i = (n - 16) as u32;
        let c = |x: u32| if x == 0 { 0 } else { 55 + x * 40 };
        (c(i / 36), c((i / 6) % 6), c(i % 6))
    };
    format!("UraynusAnsi_{r:02x}{g:02x}{b:02x}")
}

#[derive(Clone, Default)]
struct Sgr {
    fg: Option<String>,
    bold: bool,
}

impl Sgr {
    fn group(&self, base: &str) -> String {
        match (&self.fg, self.bold) {
            (Some(f), _) => f.clone(),
            (None, true) => "UraynusAnsiBold".into(),
            (None, false) => base.into(),
        }
    }
    fn apply(&mut self, params: &str) {
        let nums: Vec<u32> = if params.is_empty() {
            vec![0]
        } else {
            params.split(';').map(|p| p.parse().unwrap_or(0)).collect()
        };
        let mut i = 0;
        while i < nums.len() {
            match nums[i] {
                0 => *self = Sgr::default(),
                1 => self.bold = true,
                22 => self.bold = false,
                30..=37 => self.fg = Some(format!("UraynusAnsi{}", BASIC[(nums[i] - 30) as usize])),
                90..=97 => {
                    self.fg = Some(format!(
                        "UraynusAnsiBright{}",
                        BASIC[(nums[i] - 90) as usize]
                    ))
                }
                39 => self.fg = None,
                38 => {
                    if nums.get(i + 1) == Some(&5) {
                        if let Some(n) = nums.get(i + 2) {
                            self.fg = Some(xterm256(*n as u8));
                        }
                        i += 2;
                    } else if nums.get(i + 1) == Some(&2) {
                        if let (Some(r), Some(g), Some(b)) =
                            (nums.get(i + 2), nums.get(i + 3), nums.get(i + 4))
                        {
                            self.fg = Some(format!(
                                "UraynusAnsi_{:02x}{:02x}{:02x}",
                                r & 255,
                                g & 255,
                                b & 255
                            ));
                        }
                        i += 4;
                    }
                }
                48 => {
                    // skip background colour arguments
                    if nums.get(i + 1) == Some(&5) {
                        i += 2;
                    } else if nums.get(i + 1) == Some(&2) {
                        i += 4;
                    }
                }
                _ => {}
            }
            i += 1;
        }
    }
}

fn expand_tabs(s: &str, col: &mut usize, out: &mut String) {
    for ch in s.chars() {
        match ch {
            '\t' => {
                let n = 8 - (*col % 8);
                out.extend(std::iter::repeat_n(' ', n));
                *col += n;
            }
            c if c.is_control() => {}
            c => {
                out.push(c);
                *col += 1;
            }
        }
    }
}

/// Split ANSI-coloured text into lines of (text, highlight) chunks.
pub fn ansi_lines(text: &str, base: &str) -> Vec<Vec<Chunk>> {
    let mut lines: Vec<Vec<Chunk>> = Vec::new();
    let mut sgr = Sgr::default();
    let text = collapse_cr(text);
    let text = text.strip_suffix('\r').unwrap_or(&text);
    let text = text.strip_suffix('\n').unwrap_or(text);
    for raw in text.split('\n') {
        let mut chunks: Vec<Chunk> = Vec::new();
        let mut col = 0usize;
        let mut rest = raw;
        while !rest.is_empty() {
            if let Some(p) = rest.find('\x1b') {
                if p > 0 {
                    let mut s = String::new();
                    expand_tabs(&rest[..p], &mut col, &mut s);
                    push_chunk(&mut chunks, s, sgr.group(base));
                }
                rest = &rest[p + 1..];
                if let Some(r) = rest.strip_prefix('[') {
                    // CSI: parameters then a final byte in 0x40..=0x7e
                    let end = r.find(|c: char| ('\u{40}'..='\u{7e}').contains(&c));
                    match end {
                        Some(e) => {
                            if &r[e..e + 1] == "m" {
                                sgr.apply(&r[..e]);
                            }
                            rest = &r[e + 1..];
                        }
                        None => rest = "",
                    }
                } else if let Some(r) = rest.strip_prefix(']') {
                    // OSC: until BEL or ST
                    let end = r.find(['\x07', '\x1b']).unwrap_or(r.len());
                    rest = r.get(end + 1..).unwrap_or("");
                    rest = rest.strip_prefix('\\').unwrap_or(rest);
                } else {
                    let mut it = rest.chars();
                    it.next();
                    rest = it.as_str();
                }
            } else {
                let mut s = String::new();
                expand_tabs(rest, &mut col, &mut s);
                push_chunk(&mut chunks, s, sgr.group(base));
                rest = "";
            }
        }
        if chunks.is_empty() {
            chunks.push((String::new(), base.into()));
        }
        lines.push(chunks);
    }
    lines
}

fn push_chunk(chunks: &mut Vec<Chunk>, text: String, hl: String) {
    if text.is_empty() {
        return;
    }
    if let Some(last) = chunks.last_mut()
        && last.1 == hl
    {
        last.0.push_str(&text);
        return;
    }
    chunks.push((text, hl));
}

fn png_size(b: &[u8]) -> Option<(u32, u32)> {
    if b.len() >= 24 && &b[..8] == b"\x89PNG\r\n\x1a\n" {
        let w = u32::from_be_bytes(b[16..20].try_into().ok()?);
        let h = u32::from_be_bytes(b[20..24].try_into().ok()?);
        return Some((w, h));
    }
    None
}

fn jpeg_size(b: &[u8]) -> Option<(u32, u32)> {
    let mut i = 2;
    while i + 9 < b.len() {
        if b[i] != 0xFF {
            return None;
        }
        let marker = b[i + 1];
        let len = u16::from_be_bytes([b[i + 2], b[i + 3]]) as usize;
        if (0xC0..=0xCF).contains(&marker) && marker != 0xC4 && marker != 0xC8 && marker != 0xCC {
            let h = u16::from_be_bytes([b[i + 5], b[i + 6]]) as u32;
            let w = u16::from_be_bytes([b[i + 7], b[i + 8]]) as u32;
            return Some((w, h));
        }
        i += 2 + len;
    }
    None
}

fn write_cached(dir: &Path, bytes: &[u8], ext: &str) -> Option<String> {
    let hash = hex::encode(&Sha256::digest(bytes)[..10]);
    let path = dir.join(format!("{hash}.{ext}"));
    if !path.exists() {
        std::fs::create_dir_all(dir).ok()?;
        std::fs::write(&path, bytes).ok()?;
    }
    Some(path.to_string_lossy().into_owned())
}

fn strip_html(html: &str) -> String {
    let mut out = String::new();
    let lower = html.to_lowercase();
    let mut i = 0;
    let b = html.as_bytes();
    while i < b.len() {
        if b[i] == b'<' {
            for tag in ["script", "style"] {
                if lower[i..].starts_with(&format!("<{tag}"))
                    && let Some(e) = lower[i..].find(&format!("</{tag}>"))
                {
                    i += e;
                }
            }
            let is_break = [
                "<br", "<p", "</p", "<tr", "</tr", "<div", "</div", "<li", "<h",
            ]
            .iter()
            .any(|t| lower[i..].starts_with(t));
            if is_break {
                out.push('\n');
            } else if lower[i..].starts_with("<td") || lower[i..].starts_with("<th") {
                out.push_str("  ");
            }
            match html[i..].find('>') {
                Some(e) => i += e + 1,
                None => break,
            }
        } else {
            let next = html[i..].find('<').map(|e| i + e).unwrap_or(b.len());
            out.push_str(&html[i..next]);
            i = next;
        }
    }
    let out = out
        .replace("&nbsp;", " ")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&#39;", "'")
        .replace("&amp;", "&");
    let mut lines: Vec<&str> = out
        .lines()
        .map(|l| l.trim_end())
        .filter(|l| !l.trim().is_empty())
        .collect();
    lines.truncate(200);
    lines.join("\n")
}

fn data_text(v: &Value) -> String {
    crate::notebook::join_source(v)
}

/// How to render outputs.
#[derive(Debug, Clone)]
pub struct Opts {
    pub max_lines: usize,
    pub image_dir: std::path::PathBuf,
    /// Draw images as coloured block characters.
    /// None = the editor shows images itself (kitty graphics via snacks.nvim).
    pub blocks: Option<Blocks>,
}

/// Size limit of block images, in terminal cells.
#[derive(Debug, Clone, Copy)]
pub struct Blocks {
    pub cols: u32,
    pub rows: u32,
    /// (background, text) of a dark colorscheme: charts on white paper are recoloured to
    /// match. Display only, the notebook keeps the original image.
    pub page: Option<(Rgb, Rgb)>,
}

pub type Rgb = [u8; 3];

/// "#rrggbb"
pub fn parse_rgb(s: &str) -> Option<Rgb> {
    let n = u32::from_str_radix(s.strip_prefix('#').filter(|h| h.len() == 6)?, 16).ok()?;
    Some([(n >> 16) as u8, (n >> 8) as u8, n as u8])
}

impl Opts {
    #[cfg(test)]
    pub fn test(max_lines: usize) -> Self {
        Opts {
            max_lines,
            image_dir: std::env::temp_dir().join("uraynus-test-img"),
            blocks: None,
        }
    }
}

/// Render a cell's outputs.
pub fn render(outputs: &[Value], o: &Opts) -> Rendered {
    let mut r = Rendered::default();
    for out in outputs {
        let ty = out["output_type"].as_str().unwrap_or("");
        match ty {
            "stream" => {
                let base = if out["name"] == "stderr" {
                    "UraynusStderr"
                } else {
                    "UraynusOutput"
                };
                push_text(
                    &mut r,
                    ansi_lines(&data_text(&out["text"]), base),
                    o.max_lines,
                );
            }
            "error" => {
                let tb: Vec<String> = out["traceback"]
                    .as_array()
                    .map(|a| {
                        a.iter()
                            .filter_map(|x| x.as_str().map(String::from))
                            .collect()
                    })
                    .unwrap_or_default();
                let ename = out["ename"].as_str().unwrap_or("Error");
                let evalue = out["evalue"].as_str().unwrap_or("");
                if let Some((lines, at)) = short_traceback(ename, evalue, &tb) {
                    push_text(&mut r, lines, o.max_lines);
                    r.error = at;
                    continue;
                }
                let text = if tb.is_empty() {
                    format!("{ename}: {evalue}")
                } else {
                    tb.join("\n")
                };
                push_text(&mut r, ansi_lines(&text, "UraynusError"), o.max_lines);
            }
            "execute_result" | "display_data" => {
                // no "Out[n]:" label: the box above shows the count, and a label in front
                // of the first line pushes table headers off their columns
                render_bundle(&out["data"], o, &mut r);
            }
            _ => {}
        }
    }
    r
}

/// One frame of an IPython traceback.
enum Frame {
    /// A line of the notebook: execution count, line number, code.
    Cell(i64, usize, String),
    /// A line of one of the user's own files: "helpers.py:12", code.
    File(String, String),
    Library,
}

fn plain(s: &str) -> String {
    ansi_lines(s, "")
        .iter()
        .map(|l| l.iter().map(|c| c.0.as_str()).collect::<String>())
        .collect::<Vec<_>>()
        .join("\n")
}

/// "----> 5 mean_of('west')" → (5, "mean_of('west')")
fn arrow_line(frame: &str) -> Option<(usize, String)> {
    frame.lines().find_map(|l| {
        let rest = l.trim_start().strip_prefix('-')?;
        let rest = rest.trim_start_matches('-').strip_prefix('>')?.trim_start();
        let digits = rest.chars().take_while(char::is_ascii_digit).count();
        let n = rest[..digits].parse().ok()?;
        Some((n, rest[digits..].trim().to_string()))
    })
}

fn parse_frame(text: &str) -> Option<Frame> {
    let head = text.trim_start().lines().next()?;
    if let Some(rest) = head.strip_prefix("Cell In[") {
        let count = rest.split(']').next()?.parse().ok()?;
        let (line, code) = arrow_line(text)?;
        return Some(Frame::Cell(count, line, code));
    }
    if head.starts_with("[... skipping") {
        return Some(Frame::Library);
    }
    let path = head.strip_prefix("File ")?;
    let path = path.split(", in ").next()?;
    let file = path.rsplit_once(':').map_or(path, |(f, _)| f);
    let unix = file.replace('\\', "/");
    let library = [
        "site-packages/",
        "dist-packages/",
        "/lib/python",
        "/Lib/",
        "<",
    ]
    .iter()
    .any(|m| unix.contains(m))
        || unix.ends_with(".pyx")
        || unix.ends_with(".pxi");
    match arrow_line(text) {
        Some((line, code)) if !library => {
            let name = unix.rsplit('/').next().unwrap_or(&unix);
            Some(Frame::File(format!("{name}:{line}"), code))
        }
        _ => Some(Frame::Library),
    }
}

/// The message first, then the lines the user wrote; runs of library frames become one
/// dim line. None when the traceback isn't one we understand (syntax errors, other
/// kernels): the caller shows it as it came.
fn short_traceback(
    ename: &str,
    evalue: &str,
    tb: &[String],
) -> Option<(Vec<Vec<Chunk>>, Option<ErrorAt>)> {
    let items: Vec<String> = tb.iter().map(|t| plain(t)).collect();
    // chained exceptions: the last section is the one that stopped the cell
    let start = items
        .iter()
        .rposition(|t| t.contains("Traceback (most recent call last)"))?;
    let frames: Vec<Frame> = items[start + 1..]
        .iter()
        .filter_map(|t| parse_frame(t))
        .collect();
    let own = frames.iter().find_map(|f| match f {
        Frame::Cell(n, line, _) => Some((*n, *line)),
        _ => None,
    })?;

    let message = if evalue.is_empty() {
        ename.to_string()
    } else {
        format!("{ename}: {}", plain(evalue))
    };
    let mut lines: Vec<Vec<Chunk>> = message
        .lines()
        .map(|l| vec![(l.to_string(), "UraynusErrorTitle".into())])
        .collect();
    let label = |f: &Frame| match f {
        Frame::Cell(n, line, _) if *n == own.0 => format!("line {line}"),
        Frame::Cell(n, line, _) => format!("cell [{n}] line {line}"),
        Frame::File(at, _) => at.clone(),
        Frame::Library => String::new(),
    };
    let pad = frames.iter().map(|f| label(f).chars().count()).max()?;
    let mut hidden = 0;
    let flush = |hidden: &mut usize, lines: &mut Vec<Vec<Chunk>>| {
        if *hidden > 0 {
            let s = if *hidden == 1 { "" } else { "s" };
            lines.push(vec![(
                format!("… {hidden} library frame{s}"),
                "UraynusDim".into(),
            )]);
            *hidden = 0;
        }
    };
    for f in &frames {
        match f {
            Frame::Library => hidden += 1,
            Frame::Cell(_, _, code) | Frame::File(_, code) => {
                flush(&mut hidden, &mut lines);
                lines.push(vec![
                    (format!("{:<pad$}  ", label(f)), "UraynusDim".into()),
                    (code.clone(), "UraynusOutput".into()),
                ]);
            }
        }
    }
    flush(&mut hidden, &mut lines);
    // what the last exception was raised from / during
    if let Some(i) = items[..start]
        .iter()
        .rposition(|t| t.contains("The above exception was") || t.contains("During handling of"))
        && let Some(cause) = items[..i].iter().rev().find(|t| !t.trim().is_empty())
        && let Some(first) = cause.trim().lines().next()
        && Some(first) != message.lines().next()
    {
        lines.push(vec![(format!("caused by {first}"), "UraynusDim".into())]);
    }
    lines.push(vec![(
        "<leader>jo shows the full traceback".into(),
        "UraynusDim".into(),
    )]);
    let at = ErrorAt {
        count: own.0,
        line: own.1,
        message: message.lines().next().unwrap_or(ename).to_string(),
    };
    Some((lines, Some(at)))
}

/// Append text lines, folding the middle of very long outputs.
fn push_text(r: &mut Rendered, mut lines: Vec<Vec<Chunk>>, max: usize) {
    if max > 0 && lines.len() > max {
        let head = max / 3;
        let tail = max - head - 1;
        let cut = lines.len() - head - tail;
        let tail_lines = lines.split_off(lines.len() - tail);
        lines.truncate(head);
        lines.push(vec![(
            format!("… {cut} more lines (<leader>jo shows everything) …"),
            "UraynusDim".into(),
        )]);
        lines.extend(tail_lines);
        r.truncated += cut;
    }
    r.lines.extend(lines);
}

/// Largest per-channel difference.
fn distance(a: Rgb, b: Rgb) -> i32 {
    (0..3)
        .map(|i| (a[i] as i32 - b[i] as i32).abs())
        .max()
        .unwrap_or(0)
}

fn average(px: &[Rgb]) -> Rgb {
    let n = px.len().max(1) as u32;
    [0, 1, 2].map(|i| (px.iter().map(|p| p[i] as u32).sum::<u32>() / n) as u8)
}

/// A chart pixel drawn for white paper, redrawn for a dark page: white becomes the page,
/// black becomes the text colour, the hue stays.
fn repaint(p: Rgb, (bg, fg): (Rgb, Rgb)) -> Rgb {
    let white = p.iter().copied().min().unwrap_or(0) as f32 / 255.0;
    let black = 1.0 - p.iter().copied().max().unwrap_or(0) as f32 / 255.0;
    [0, 1, 2].map(|i| {
        let hue = p[i] as f32 - white * 255.0;
        (hue + white * bg[i] as f32 + black * fg[i] as f32).min(255.0) as u8
    })
}

/// Pixel art from quadrant characters: each cell shows 2×2 pixels in two colours.
/// Highlight groups are named UraynusPx_<fg>_<bg>; the editor defines them on demand.
/// A colour called "none" is the page itself, so charts sit on the editor's background.
pub fn image_blocks(bytes: &[u8], opts: Blocks) -> Option<Vec<Vec<Chunk>>> {
    let img = image::load_from_memory(bytes).ok()?.to_rgba8();
    let (w, h) = img.dimensions();
    if w == 0 || h == 0 || opts.cols == 0 || opts.rows == 0 {
        return None;
    }
    // a cell is twice as tall as wide
    let mut cols = opts.cols.min(w);
    let mut rows = ((h as f64) * (cols as f64) / (w as f64) / 2.0)
        .ceil()
        .max(1.0) as u32;
    if rows > opts.rows {
        rows = opts.rows;
        cols = ((w as f64 * rows as f64 * 2.0 / h as f64).round() as u32).clamp(1, opts.cols);
    }
    let (pw, ph) = (cols * 2, rows * 2);

    const PAPER: Rgb = [255, 255, 255];
    let mut px: Vec<Rgb> = img
        .pixels()
        .map(|p| {
            // composite over white, like a notebook page
            let a = p.0[3] as u16;
            [0, 1, 2].map(|i| ((p.0[i] as u16 * a + 255 * (255 - a)) / 255) as u8)
        })
        .collect();
    // mostly white = a chart. Photos and heat maps must keep their colours.
    let chart = px.iter().filter(|p| distance(**p, PAPER) < 16).count() * 2 > px.len();
    let page = opts.page.filter(|_| chart);
    if let Some(colors) = page {
        for p in &mut px {
            *p = repaint(*p, colors);
        }
    }
    let paper = page.map_or(PAPER, |(bg, _)| bg);

    // Box filter. In a chart, ink outweighs paper or thin lines would fade away, and
    // coloured ink (the data) outweighs grey ink (the frame and labels).
    let ink = |p: Rgb| -> f32 {
        let (min, max) = (p.iter().min().unwrap_or(&0), p.iter().max().unwrap_or(&0));
        let strength = (max - min) as f32 + distance(p, paper) as f32 / 4.0;
        1.0 + (strength / 32.0).powi(2)
    };
    let sample = |x: u32, y: u32| -> Rgb {
        let range = |i: u32, n: u32, size: u32| {
            let from = (i as u64 * size as u64 / n as u64) as u32;
            let to = ((i as u64 + 1) * size as u64 / n as u64) as u32;
            from..to.clamp(from + 1, size.max(from + 1))
        };
        let (mut sum, mut total) = ([0f32; 3], 0f32);
        for sy in range(y, ph, h) {
            for sx in range(x, pw, w) {
                let p = px[(sy * w + sx) as usize];
                let weight = if chart { ink(p) } else { 1.0 };
                for i in 0..3 {
                    sum[i] += p[i] as f32 * weight;
                }
                total += weight;
            }
        }
        sum.map(|c| (c / total) as u8)
    };
    // few distinct colours = few highlight groups
    let name = |c: Rgb| -> String {
        if page.is_some() && distance(c, paper) < 10 {
            return "none".into();
        }
        let q = c.map(|v| ((v as u16 + 4) / 8 * 8).min(255) as u8);
        format!("{:02x}{:02x}{:02x}", q[0], q[1], q[2])
    };
    // indexed by which pixels are foreground: 1 = top left, 2 = top right,
    // 4 = bottom left, 8 = bottom right
    const QUADRANTS: [char; 16] = [
        ' ', '▘', '▝', '▀', '▖', '▌', '▞', '▛', '▗', '▚', '▐', '▜', '▄', '▙', '▟', '█',
    ];
    let mut lines = Vec::with_capacity(rows as usize);
    for row in 0..rows {
        let mut chunks: Vec<Chunk> = Vec::new();
        for col in 0..cols {
            let (x, y) = (col * 2, row * 2);
            let cell = [
                sample(x, y),
                sample(x + 1, y),
                sample(x, y + 1),
                sample(x + 1, y + 1),
            ];
            // the two most different pixels seed the two colours
            let (mut a, mut b) = (0, 0);
            for i in 0..4 {
                for j in i + 1..4 {
                    if distance(cell[i], cell[j]) > distance(cell[a], cell[b]) {
                        (a, b) = (i, j);
                    }
                }
            }
            let (mut mask, mut ch);
            let (mut fg, mut bg);
            if distance(cell[a], cell[b]) < 12 {
                (mask, ch) = (0, '▀');
                fg = name(average(&cell));
                bg = fg.clone();
            } else {
                let is_fg = |p: Rgb| distance(p, cell[a]) <= distance(p, cell[b]);
                mask = (0..4)
                    .filter(|&i| is_fg(cell[i]))
                    .fold(0, |m, i| m | 1 << i);
                let (f, g): (Vec<Rgb>, Vec<Rgb>) = cell.iter().partition(|p| is_fg(**p));
                (fg, bg) = (name(average(&f)), name(average(&g)));
                ch = QUADRANTS[mask];
            }
            // text can't be drawn in "no colour": swap the two
            if fg == "none" && bg != "none" {
                std::mem::swap(&mut fg, &mut bg);
                mask = 15 - mask;
                ch = QUADRANTS[mask];
            }
            if fg == "none" {
                ch = ' ';
            }
            let hl = format!("UraynusPx_{fg}_{bg}");
            match chunks.last_mut() {
                Some(last) if last.1 == hl => last.0.push(ch),
                _ => chunks.push((ch.into(), hl)),
            }
        }
        lines.push(chunks);
    }
    Some(lines)
}

const PLOTLY_JS: &str = "https://cdn.plot.ly/plotly-2.35.2.min.js";

/// Standalone HTML pages for interactive chart formats.
fn chart_html(mime: &str, spec: &Value) -> Option<(String, &'static str)> {
    let json = serde_json::to_string(spec).ok()?.replace("</", "<\\/");
    let head =
        "<!doctype html><html><head><meta charset=\"utf-8\"><title>lazy-uraynus chart</title>";
    if mime == "application/vnd.plotly.v1+json" {
        return Some((
            format!(
                "{head}<script src=\"{PLOTLY_JS}\"></script></head><body style=\"margin:0\">\
                 <div id=\"c\" style=\"width:100vw;height:100vh\"></div><script>\
                 const f={json};Plotly.newPlot('c',f.data,Object.assign({{autosize:true}},f.layout||{{}}),{{responsive:true}});\
                 </script></body></html>"
            ),
            "plotly chart",
        ));
    }
    if mime.starts_with("application/vnd.vegalite.v") || mime.starts_with("application/vnd.vega.v")
    {
        return Some((
            format!(
                "{head}<script src=\"https://cdn.jsdelivr.net/npm/vega@5\"></script>\
                 <script src=\"https://cdn.jsdelivr.net/npm/vega-lite@5\"></script>\
                 <script src=\"https://cdn.jsdelivr.net/npm/vega-embed@6\"></script></head><body>\
                 <div id=\"c\"></div><script>vegaEmbed('#c',{json});</script></body></html>"
            ),
            "vega chart",
        ));
    }
    None
}

fn wrap_html(fragment: &str) -> String {
    if fragment
        .trim_start()
        .to_lowercase()
        .starts_with("<!doctype")
        || fragment.contains("<html")
    {
        return fragment.to_string();
    }
    format!(
        "<!doctype html><html><head><meta charset=\"utf-8\"><title>lazy-uraynus output</title></head><body>{fragment}</body></html>"
    )
}

fn render_bundle(data: &Value, o: &Opts, r: &mut Rendered) {
    let b64 = base64::engine::general_purpose::STANDARD;
    for (mime, ext) in [
        ("image/png", "png"),
        ("image/jpeg", "jpg"),
        ("image/gif", "gif"),
    ] {
        if let Some(v) = data.get(mime) {
            let s: String = data_text(v)
                .chars()
                .filter(|c| !c.is_whitespace())
                .collect();
            if let Ok(bytes) = b64.decode(s.as_bytes()) {
                let size = match mime {
                    "image/png" => png_size(&bytes),
                    "image/jpeg" => jpeg_size(&bytes),
                    _ => None,
                };
                if let Some(path) = write_cached(&o.image_dir, &bytes, ext) {
                    let dims = size.map(|(w, h)| format!(" {w}×{h}")).unwrap_or_default();
                    r.images.push(Image {
                        path,
                        mime: mime.into(),
                        line: r.lines.len(),
                        width: size.map(|s| s.0),
                        height: size.map(|s| s.1),
                    });
                    let blocks = o.blocks.and_then(|b| image_blocks(&bytes, b));
                    match blocks {
                        Some(px) => r.lines.extend(px),
                        None => r
                            .lines
                            .push(vec![(format!("󰋩 {mime}{dims}"), "UraynusImage".into())]),
                    }
                    return;
                }
            }
        }
    }
    if let Some(v) = data.get("image/svg+xml")
        && let Some(path) = write_cached(&o.image_dir, data_text(v).as_bytes(), "svg")
    {
        r.images.push(Image {
            path,
            mime: "image/svg+xml".into(),
            line: r.lines.len(),
            width: None,
            height: None,
        });
        r.lines.push(vec![(
            "󰋩 image/svg+xml — <leader>jo to view".into(),
            "UraynusImage".into(),
        )]);
        return;
    }
    // interactive charts → standalone HTML page
    if let Some(obj) = data.as_object() {
        for (mime, spec) in obj {
            if let Some((html, what)) = chart_html(mime, spec)
                && let Some(path) = write_cached(&o.image_dir, html.as_bytes(), "html")
            {
                r.files.push(path);
                r.lines.push(vec![(
                    format!("󰄧 interactive {what} — <leader>jo opens it in your browser"),
                    "UraynusImage".into(),
                )]);
                return;
            }
        }
    }
    let html = data.get("text/html").map(data_text);
    if let Some(h) = &html
        && let Some(path) = write_cached(&o.image_dir, wrap_html(h).as_bytes(), "html")
    {
        r.files.push(path);
    }
    if let Some(v) = data.get("text/markdown") {
        push_text(r, markdown_lines(&data_text(v)), o.max_lines);
        return;
    }
    if let Some(v) = data.get("text/plain") {
        let text = data_text(v);
        push_text(r, ansi_lines(&text, "UraynusOutput"), o.max_lines);
        if html.is_some() && text.starts_with('<') && text.ends_with('>') {
            r.lines.push(vec![(
                "  (rich HTML output — <leader>jo opens it in your browser)".into(),
                "UraynusDim".into(),
            )]);
        }
        return;
    }
    if let Some(v) = data.get("text/latex") {
        push_text(r, ansi_lines(&data_text(v), "UraynusOutput"), o.max_lines);
        return;
    }
    if let Some(h) = html {
        push_text(r, ansi_lines(&strip_html(&h), "UraynusOutput"), o.max_lines);
        r.lines.push(vec![(
            "  (HTML output — <leader>jo opens it in your browser)".into(),
            "UraynusDim".into(),
        )]);
        return;
    }
    if let Some((mime, v)) = data
        .as_object()
        .and_then(|o| o.iter().find(|(k, _)| k.contains("json")))
    {
        let s = serde_json::to_string_pretty(v).unwrap_or_default();
        r.lines
            .push(vec![(format!("{mime}:"), "UraynusDim".into())]);
        push_text(r, ansi_lines(&s, "UraynusOutput"), o.max_lines);
        return;
    }
    if let Some(o) = data.as_object() {
        let mimes: Vec<&str> = o.keys().map(|s| s.as_str()).collect();
        r.lines.push(vec![(
            format!("[{}]", mimes.join(", ")),
            "UraynusDim".into(),
        )]);
    }
}

/// Minimal markdown → styled lines, for `display(Markdown(...))` outputs.
pub fn markdown_lines(md: &str) -> Vec<Vec<Chunk>> {
    let mut out = Vec::new();
    let mut in_code = false;
    for raw in md.trim_end().split('\n') {
        let line = raw.trim_end_matches('\r');
        if line.trim_start().starts_with("```") {
            in_code = !in_code;
            continue;
        }
        if in_code {
            out.push(vec![(format!("  {line}"), "UraynusMdCode".into())]);
            continue;
        }
        let t = line.trim_start();
        let hashes = t.chars().take_while(|c| *c == '#').count();
        if (1..=6).contains(&hashes) && t[hashes..].starts_with(' ') {
            out.push(vec![(
                t[hashes + 1..].to_string(),
                format!("UraynusMdH{hashes}"),
            )]);
            continue;
        }
        if t == "---" || t == "***" || t == "___" {
            out.push(vec![("─".repeat(40), "UraynusRule".into())]);
            continue;
        }
        let indent = &line[..line.len() - t.len()];
        let (prefix, rest) = if let Some(r) = t
            .strip_prefix("- ")
            .or_else(|| t.strip_prefix("* "))
            .or_else(|| t.strip_prefix("+ "))
        {
            (format!("{indent}• "), r)
        } else if let Some(r) = t.strip_prefix("> ") {
            (format!("{indent}▍ "), r)
        } else {
            (indent.to_string(), t)
        };
        let mut chunks: Vec<Chunk> = Vec::new();
        if !prefix.is_empty() {
            chunks.push((prefix, "UraynusMdBullet".into()));
        }
        chunks.extend(inline_md(rest));
        if chunks.is_empty() {
            chunks.push((String::new(), "UraynusOutput".into()));
        }
        out.push(chunks);
    }
    out
}

/// **bold**, *italic* / _italic_, `code`, [link](url)
fn inline_md(s: &str) -> Vec<Chunk> {
    let mut out: Vec<Chunk> = Vec::new();
    let mut buf = String::new();
    let chars: Vec<char> = s.chars().collect();
    let mut i = 0;
    let flush = |buf: &mut String, out: &mut Vec<Chunk>| {
        if !buf.is_empty() {
            out.push((std::mem::take(buf), "UraynusOutput".into()));
        }
    };
    let find = |from: usize, pat: &[char]| -> Option<usize> {
        (from..chars.len().saturating_sub(pat.len() - 1)).find(|&j| chars[j..j + pat.len()] == *pat)
    };
    while i < chars.len() {
        let c = chars[i];
        if c == '`' {
            if let Some(e) = find(i + 1, &['`']) {
                flush(&mut buf, &mut out);
                out.push((chars[i + 1..e].iter().collect(), "UraynusMdCode".into()));
                i = e + 1;
                continue;
            }
        } else if c == '*' && chars.get(i + 1) == Some(&'*') {
            if let Some(e) = find(i + 2, &['*', '*']) {
                flush(&mut buf, &mut out);
                out.push((chars[i + 2..e].iter().collect(), "UraynusMdBold".into()));
                i = e + 2;
                continue;
            }
        } else if (c == '*' || c == '_') && chars.get(i + 1).is_some_and(|n| !n.is_whitespace()) {
            if let Some(e) = find(i + 1, &[c]) {
                flush(&mut buf, &mut out);
                out.push((chars[i + 1..e].iter().collect(), "UraynusMdItalic".into()));
                i = e + 1;
                continue;
            }
        } else if c == '['
            && let Some(close) = find(i + 1, &[']', '('])
            && let Some(end) = find(close + 2, &[')'])
        {
            flush(&mut buf, &mut out);
            out.push((chars[i + 1..close].iter().collect(), "UraynusMdLink".into()));
            i = end + 1;
            continue;
        }
        buf.push(c);
        i += 1;
    }
    flush(&mut buf, &mut out);
    out
}

/// Plain text of all outputs (no ANSI), for the full-output viewer.
pub fn plain_text(outputs: &[Value]) -> String {
    let mut s = String::new();
    for out in outputs {
        let piece = match out["output_type"].as_str().unwrap_or("") {
            "stream" => collapse_cr(&data_text(&out["text"])),
            "error" => out["traceback"]
                .as_array()
                .map(|a| {
                    a.iter()
                        .filter_map(|x| x.as_str())
                        .collect::<Vec<_>>()
                        .join("\n")
                })
                .unwrap_or_default(),
            _ => {
                let d = &out["data"];
                d.get("text/plain")
                    .or_else(|| d.get("text/markdown"))
                    .map(data_text)
                    .or_else(|| d.get("text/html").map(|h| strip_html(&data_text(h))))
                    .unwrap_or_default()
            }
        };
        s.push_str(&piece);
        if !s.ends_with('\n') {
            s.push('\n');
        }
    }
    let lines: Vec<String> = ansi_lines(&s, "")
        .into_iter()
        .map(|l| l.into_iter().map(|c| c.0).collect())
        .collect();
    lines.join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn cr_progress_bar() {
        assert_eq!(collapse_cr("10%\r20%\r30%\ndone"), "30%\ndone");
        assert_eq!(collapse_cr("abc\r"), "abc\r");
        assert_eq!(collapse_cr("abc\rx"), "xbc");
        assert_eq!(collapse_cr("a\r\nb"), "a\nb");
    }

    #[test]
    fn ansi_colours() {
        let l = ansi_lines("\x1b[0;31mValueError\x1b[0m: bad\tx", "UraynusError");
        assert_eq!(l.len(), 1);
        assert_eq!(l[0][0], ("ValueError".into(), "UraynusAnsiRed".into()));
        assert_eq!(l[0][1], (": bad x".into(), "UraynusError".into()));
        let l = ansi_lines("\x1b[38;5;196mX\x1b[38;2;1;2;3mY", "B");
        assert_eq!(l[0][0].1, "UraynusAnsi_ff0000");
        assert_eq!(l[0][1].1, "UraynusAnsi_010203");
    }

    #[test]
    fn renders_execute_result_and_truncates() {
        let outs = vec![
            json!({"output_type": "stream", "name": "stdout", "text": "a\nb\n"}),
            json!({"output_type": "execute_result", "execution_count": 4, "data": {"text/plain": "42"}, "metadata": {}}),
        ];
        let r = render(&outs, &Opts::test(0));
        assert_eq!(r.lines.len(), 3);
        assert_eq!(r.lines[2][0].0, "42");
        let many: String = (0..100).map(|i| format!("{i}\n")).collect();
        let r = render(
            &[json!({"output_type": "stream", "name": "stdout", "text": many})],
            &Opts::test(30),
        );
        assert_eq!(r.lines.len(), 30);
        assert_eq!(r.truncated, 71);
        assert_eq!(r.lines[29][0].0, "99");
    }

    #[test]
    fn png_image_written() {
        // 1x1 png
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==";
        let out = json!({"output_type": "display_data", "data": {"image/png": png, "text/plain": "<Figure>"}, "metadata": {}});
        let r = render(std::slice::from_ref(&out), &Opts::test(0));
        assert_eq!(r.images.len(), 1);
        assert_eq!(r.images[0].width, Some(1));
        assert!(std::path::Path::new(&r.images[0].path).exists());
        // block fallback draws pixels instead of the placeholder
        let mut o = Opts::test(0);
        o.blocks = Some(blocks(80, 20));
        let r = render(&[out], &o);
        assert_eq!(r.lines.len(), 1);
        assert!(r.lines[0][0].1.starts_with("UraynusPx_"));
        assert_eq!(r.lines[0][0].0, "▀");
    }

    #[test]
    fn blocks_keep_aspect_ratio() {
        let img = image::RgbaImage::from_pixel(200, 100, image::Rgba([255, 0, 0, 255]));
        let mut png = std::io::Cursor::new(Vec::new());
        img.write_to(&mut png, image::ImageFormat::Png).unwrap();
        let lines = image_blocks(png.get_ref(), blocks(80, 30)).unwrap();
        // 200x100 at 80 cols -> 40 px tall -> 20 rows
        assert_eq!(lines.len(), 20);
        assert_eq!(lines[0].len(), 1, "same colour merges into one chunk");
        assert_eq!(lines[0][0].0.chars().count(), 80);
        assert_eq!(lines[0][0].1, "UraynusPx_ff0000_ff0000");
        // height limit wins
        let lines = image_blocks(png.get_ref(), blocks(200, 10)).unwrap();
        assert_eq!(lines.len(), 10);
        assert_eq!(lines[0][0].0.chars().count(), 40);
    }

    fn blocks(cols: u32, rows: u32) -> Blocks {
        Blocks {
            cols,
            rows,
            page: None,
        }
    }

    fn png(img: image::RgbaImage) -> Vec<u8> {
        let mut out = std::io::Cursor::new(Vec::new());
        img.write_to(&mut out, image::ImageFormat::Png).unwrap();
        out.into_inner()
    }

    #[test]
    fn charts_follow_a_dark_page_photos_do_not() {
        let page = Some(([16, 16, 16], [240, 230, 200]));
        let opts = Blocks {
            cols: 40,
            rows: 20,
            page,
        };
        // white paper with a thin red line
        let mut img = image::RgbaImage::from_pixel(400, 200, image::Rgba([255, 255, 255, 255]));
        for x in 0..400 {
            img.put_pixel(x, 102, image::Rgba([220, 20, 20, 255]));
        }
        let lines = image_blocks(&png(img), opts).unwrap();
        assert_eq!(lines[0][0].1, "UraynusPx_none_none");
        let line = lines
            .iter()
            .flatten()
            .find(|c| c.1 != "UraynusPx_none_none")
            .expect("the thin line survives");
        let red = u8::from_str_radix(&line.1[9..11], 16).unwrap();
        assert!(red > 100, "and stays strong: {}", line.1);
        // a black photo keeps its black
        let img = image::RgbaImage::from_pixel(40, 40, image::Rgba([0, 0, 0, 255]));
        let lines = image_blocks(&png(img), opts).unwrap();
        assert_eq!(lines[0][0].1, "UraynusPx_000000_000000");
    }

    fn error(ename: &str, evalue: &str, tb: &[&str]) -> Rendered {
        let out =
            json!({"output_type": "error", "ename": ename, "evalue": evalue, "traceback": tb});
        render(&[out], &Opts::test(0))
    }

    fn text(r: &Rendered) -> Vec<String> {
        r.lines
            .iter()
            .map(|l| l.iter().map(|c| c.0.as_str()).collect())
            .collect()
    }

    #[test]
    fn errors_lead_with_the_message_and_your_lines() {
        let r = error(
            "KeyError",
            "'west'",
            &[
                "\x1b[31m-------\x1b[39m",
                "\x1b[31mKeyError\x1b[39m      Traceback (most recent call last)",
                "File \x1b[32m~/.venv/lib/python3.13/site-packages/pandas/base.py:38\x1b[39m, in get_loc(self)\n     37 try:\n\x1b[32m---> 38\x1b[39m     return x",
                "\x1b[31mKeyError\x1b[39m: 'inner'",
                "\nThe above exception was the direct cause of the following exception:\n",
                "\x1b[31mKeyError\x1b[39m      Traceback (most recent call last)",
                "\x1b[36mCell\x1b[39m\x1b[36m \x1b[39m\x1b[32mIn[4]\x1b[39m\x1b[32m, line 5\x1b[39m\n      2     return 1\n\x1b[32m----> 5\x1b[39m mean_of('west')",
                "\x1b[36mCell\x1b[39m\x1b[36m \x1b[39m\x1b[32mIn[3]\x1b[39m\x1b[32m, line 2\x1b[39m, in mean_of(col)\n      1 def mean_of(col):\n\x1b[32m----> 2\x1b[39m     return df[col].mean()",
                "File ~/work/helpers.py:12, in f()\n---> 12 g()",
                "File ~/.venv/lib/python3.13/site-packages/pandas/frame.py:43, in g()\n---> 43 x",
                "File pandas/_libs/index.pyx:172, in h()",
                "\x1b[31mKeyError\x1b[39m: 'west'",
            ],
        );
        assert_eq!(
            text(&r),
            [
                "KeyError: 'west'",
                "line 5           mean_of('west')",
                "cell [3] line 2  return df[col].mean()",
                "helpers.py:12    g()",
                "… 2 library frames",
                "caused by KeyError: 'inner'",
                "<leader>jo shows the full traceback",
            ]
        );
        let at = r.error.unwrap();
        assert_eq!((at.count, at.line), (4, 5));
        assert_eq!(at.message, "KeyError: 'west'");
    }

    #[test]
    fn unknown_tracebacks_are_shown_as_they_come() {
        let r = error(
            "SyntaxError",
            "invalid syntax",
            &["  Cell In[5], line 1\n    x =\n       ^\nSyntaxError: invalid syntax\n"],
        );
        assert!(text(&r)[0].contains("Cell In[5], line 1"));
        assert!(r.error.is_none());
        assert_eq!(text(&error("Error", "boom", &[])), ["Error: boom"]);
    }

    #[test]
    fn plotly_becomes_html_page() {
        let out = json!({"output_type": "display_data", "metadata": {}, "data": {
            "application/vnd.plotly.v1+json": {"data": [{"y": [1, 2]}], "layout": {}},
            "text/html": "<div>plotly</div>", "text/plain": "Figure()"}});
        let r = render(&[out], &Opts::test(0));
        assert_eq!(r.files.len(), 1);
        let html = std::fs::read_to_string(&r.files[0]).unwrap();
        assert!(html.contains("Plotly.newPlot") && html.contains("\"y\":[1,2]"));
        assert!(r.lines[0][0].0.contains("plotly"));
    }

    #[test]
    fn markdown_output_is_styled() {
        let l = markdown_lines("# Title\n- **bold** and `code` [link](http://x)\n");
        assert_eq!(l[0][0], ("Title".into(), "UraynusMdH1".into()));
        assert_eq!(l[1][0].0, "• ");
        assert_eq!(l[1][1], ("bold".into(), "UraynusMdBold".into()));
        assert!(l[1].iter().any(|c| c.0 == "code" && c.1 == "UraynusMdCode"));
        assert!(l[1].iter().any(|c| c.0 == "link" && c.1 == "UraynusMdLink"));
    }

    #[test]
    fn html_stripping() {
        let t = strip_html(
            "<style>x{}</style><table><tr><th>a</th><th>b</th></tr><tr><td>1</td><td>2</td></tr></table>",
        );
        assert!(t.contains("a") && t.contains("1") && !t.contains("x{}"));
    }
}
