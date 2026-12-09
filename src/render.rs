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
        return format!("UranusAnsi{}", BASIC[n as usize]);
    }
    if n < 16 {
        return format!("UranusAnsiBright{}", BASIC[(n - 8) as usize]);
    }
    let (r, g, b) = if n >= 232 {
        let v = 8 + (n - 232) as u32 * 10;
        (v, v, v)
    } else {
        let i = (n - 16) as u32;
        let c = |x: u32| if x == 0 { 0 } else { 55 + x * 40 };
        (c(i / 36), c((i / 6) % 6), c(i % 6))
    };
    format!("UranusAnsi_{r:02x}{g:02x}{b:02x}")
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
            (None, true) => "UranusAnsiBold".into(),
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
                30..=37 => self.fg = Some(format!("UranusAnsi{}", BASIC[(nums[i] - 30) as usize])),
                90..=97 => {
                    self.fg = Some(format!(
                        "UranusAnsiBright{}",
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
                                "UranusAnsi_{:02x}{:02x}{:02x}",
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

/// Render a cell's outputs.
pub fn render(outputs: &[Value], max_lines: usize, image_dir: &Path) -> Rendered {
    let mut r = Rendered::default();
    for out in outputs {
        let ty = out["output_type"].as_str().unwrap_or("");
        match ty {
            "stream" => {
                let base = if out["name"] == "stderr" {
                    "UranusStderr"
                } else {
                    "UranusOutput"
                };
                r.lines.extend(ansi_lines(&data_text(&out["text"]), base));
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
                let text = if tb.is_empty() {
                    format!(
                        "{}: {}",
                        out["ename"].as_str().unwrap_or("Error"),
                        out["evalue"].as_str().unwrap_or("")
                    )
                } else {
                    tb.join("\n")
                };
                r.lines.extend(ansi_lines(&text, "UranusError"));
            }
            "execute_result" | "display_data" => {
                let data = &out["data"];
                let prompt = if ty == "execute_result" {
                    out["execution_count"]
                        .as_i64()
                        .map(|n| format!("Out[{n}]: "))
                } else {
                    None
                };
                let start = r.lines.len();
                render_bundle(data, image_dir, &mut r);
                if let Some(p) = prompt
                    && let Some(first) = r.lines.get_mut(start)
                {
                    first.insert(0, (p, "UranusOutPrompt".into()));
                }
            }
            _ => {}
        }
    }
    truncate(&mut r, max_lines);
    r
}

fn render_bundle(data: &Value, image_dir: &Path, r: &mut Rendered) {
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
                let size = if mime == "image/png" {
                    png_size(&bytes)
                } else if mime == "image/jpeg" {
                    jpeg_size(&bytes)
                } else {
                    None
                };
                if let Some(path) = write_cached(image_dir, &bytes, ext) {
                    let dims = size.map(|(w, h)| format!(" {w}×{h}")).unwrap_or_default();
                    r.images.push(Image {
                        path,
                        mime: mime.into(),
                        line: r.lines.len(),
                        width: size.map(|s| s.0),
                        height: size.map(|s| s.1),
                    });
                    r.lines
                        .push(vec![(format!("󰋩 {mime}{dims}"), "UranusImage".into())]);
                    return;
                }
            }
        }
    }
    if let Some(v) = data.get("image/svg+xml")
        && let Some(path) = write_cached(image_dir, data_text(v).as_bytes(), "svg")
    {
        r.images.push(Image {
            path,
            mime: "image/svg+xml".into(),
            line: r.lines.len(),
            width: None,
            height: None,
        });
        r.lines
            .push(vec![("󰋩 image/svg+xml".into(), "UranusImage".into())]);
        return;
    }
    let html = data.get("text/html").map(data_text);
    if let Some(h) = &html
        && let Some(path) = write_cached(image_dir, h.as_bytes(), "html")
    {
        r.files.push(path);
    }
    if let Some(v) = data.get("text/plain") {
        let text = data_text(v);
        // Widgets and rich objects often only have an unhelpful repr; still better than nothing.
        r.lines.extend(ansi_lines(&text, "UranusOutput"));
        if html.is_some() && text.starts_with('<') && text.ends_with('>') {
            r.lines.push(vec![(
                "  (rich HTML output — open with <leader>jo)".into(),
                "UranusDim".into(),
            )]);
        }
        return;
    }
    for mime in ["text/markdown", "text/latex"] {
        if let Some(v) = data.get(mime) {
            r.lines.extend(ansi_lines(&data_text(v), "UranusOutput"));
            return;
        }
    }
    if let Some(h) = html {
        r.lines.extend(ansi_lines(&strip_html(&h), "UranusOutput"));
        r.lines.push(vec![(
            "  (HTML output — open with <leader>jo)".into(),
            "UranusDim".into(),
        )]);
        return;
    }
    if let Some((mime, v)) = data
        .as_object()
        .and_then(|o| o.iter().find(|(k, _)| k.contains("json")))
    {
        let s = serde_json::to_string_pretty(v).unwrap_or_default();
        r.lines.push(vec![(format!("{mime}:"), "UranusDim".into())]);
        r.lines.extend(ansi_lines(&s, "UranusOutput"));
        return;
    }
    if let Some(o) = data.as_object() {
        let mimes: Vec<&str> = o.keys().map(|s| s.as_str()).collect();
        r.lines.push(vec![(
            format!("[{}]", mimes.join(", ")),
            "UranusDim".into(),
        )]);
    }
}

fn truncate(r: &mut Rendered, max: usize) {
    if max == 0 || r.lines.len() <= max {
        return;
    }
    let head = max / 3;
    let tail = max - head - 1;
    let cut = r.lines.len() - head - tail;
    let tail_start = r.lines.len() - tail;
    let mut lines = Vec::with_capacity(max);
    lines.extend(r.lines.drain(..head));
    lines.push(vec![(
        format!("… {cut} more lines (<leader>jo shows everything) …"),
        "UranusDim".into(),
    )]);
    let tail_lines: Vec<_> = r.lines.drain(tail_start - head..).collect();
    lines.extend(tail_lines);
    // keep image placeholders that survived, re-indexed
    let removed_from = head;
    let removed_to = tail_start;
    r.images.retain_mut(|im| {
        if im.line < removed_from {
            true
        } else if im.line >= removed_to {
            im.line = im.line - cut + 1;
            true
        } else {
            false
        }
    });
    r.lines = lines;
    r.truncated = cut;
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
        let l = ansi_lines("\x1b[0;31mValueError\x1b[0m: bad\tx", "UranusError");
        assert_eq!(l.len(), 1);
        assert_eq!(l[0][0], ("ValueError".into(), "UranusAnsiRed".into()));
        assert_eq!(l[0][1], (": bad x".into(), "UranusError".into()));
        let l = ansi_lines("\x1b[38;5;196mX\x1b[38;2;1;2;3mY", "B");
        assert_eq!(l[0][0].1, "UranusAnsi_ff0000");
        assert_eq!(l[0][1].1, "UranusAnsi_010203");
    }

    #[test]
    fn renders_execute_result_and_truncates() {
        let dir = std::env::temp_dir().join("uranus-test-img");
        let outs = vec![
            json!({"output_type": "stream", "name": "stdout", "text": "a\nb\n"}),
            json!({"output_type": "execute_result", "execution_count": 4, "data": {"text/plain": "42"}, "metadata": {}}),
        ];
        let r = render(&outs, 0, &dir);
        assert_eq!(r.lines.len(), 3);
        assert_eq!(r.lines[2][0].0, "Out[4]: ");
        let many: String = (0..100).map(|i| format!("{i}\n")).collect();
        let r = render(
            &[json!({"output_type": "stream", "name": "stdout", "text": many})],
            30,
            &dir,
        );
        assert_eq!(r.lines.len(), 30);
        assert_eq!(r.truncated, 71);
        assert_eq!(r.lines[29][0].0, "99");
    }

    #[test]
    fn png_image_written() {
        // 1x1 png
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==";
        let dir = std::env::temp_dir().join("uranus-test-img");
        let r = render(
            &[
                json!({"output_type": "display_data", "data": {"image/png": png, "text/plain": "<Figure>"}, "metadata": {}}),
            ],
            0,
            &dir,
        );
        assert_eq!(r.images.len(), 1);
        assert_eq!(r.images[0].width, Some(1));
        assert!(std::path::Path::new(&r.images[0].path).exists());
    }

    #[test]
    fn html_stripping() {
        let t = strip_html(
            "<style>x{}</style><table><tr><th>a</th><th>b</th></tr><tr><td>1</td><td>2</td></tr></table>",
        );
        assert!(t.contains("a") && t.contains("1") && !t.contains("x{}"));
    }
}
