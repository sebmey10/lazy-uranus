//! Reading and writing the notebook's JSON so that a file somebody else wrote keeps its
//! own layout: indentation, key order, escapes and line endings stay as they were, and a
//! save only changes the lines that really changed.

use anyhow::Result;
use serde::Serialize;
use serde_json::{Value, ser::Formatter};
use std::io::{self, Write};

/// How a file lays out its JSON.
#[derive(Debug, Clone)]
pub struct Style {
    /// Spaces (or tabs) per level; `None` puts everything on one line, as Colab does.
    indent: Option<String>,
    /// A space after `:` (and after `,` when on one line).
    spaced: bool,
    /// Keys in alphabetical order.
    sorted: bool,
    /// Non-ASCII characters written as `\uXXXX`.
    ascii: bool,
    crlf: bool,
    bom: bool,
    /// Whatever follows the last `}`: a newline or nothing.
    tail: String,
    /// The text needed `tame` before it could be parsed.
    tamed: bool,
}

impl Default for Style {
    /// What Jupyter writes.
    fn default() -> Self {
        Style {
            indent: Some(" ".into()),
            spaced: true,
            sorted: true,
            ascii: false,
            crlf: false,
            bom: false,
            tail: "\n".into(),
            tamed: false,
        }
    }
}

pub fn parse(text: &str) -> serde_json::Result<(Value, Style)> {
    let body = text.strip_prefix('\u{feff}').unwrap_or(text);
    let (value, tamed) = match serde_json::from_str::<Value>(body) {
        Ok(v) => (v, false),
        Err(e) => match serde_json::from_str(&tame(body)) {
            Ok(v) => (v, true),
            Err(_) => return Err(e),
        },
    };
    let after_brace = body.trim_start().strip_prefix('{').unwrap_or("");
    let indent = after_brace
        .trim_start_matches('\r')
        .strip_prefix('\n')
        .map(|l| {
            l.chars()
                .take_while(|c| matches!(c, ' ' | '\t'))
                .collect::<String>()
        });
    let after_key = after_brace.split_once("\":");
    let end = body.trim_end().len();
    let style = Style {
        spaced: indent.is_some() || after_key.is_some_and(|(_, rest)| rest.starts_with(' ')),
        sorted: is_sorted(&value),
        ascii: body.is_ascii() && has_escaped_text(body),
        crlf: after_brace.starts_with("\r\n"),
        bom: body.len() != text.len(),
        tail: body[end..].into(),
        indent,
        tamed,
    };
    Ok((value, style))
}

pub fn write(mut value: Value, style: &Style) -> Result<String> {
    if style.sorted {
        value.sort_all_objects();
    }
    let mut buf = Vec::new();
    let layout = Layout {
        style,
        depth: 0,
        has_value: false,
    };
    value.serialize(&mut serde_json::Serializer::with_formatter(
        &mut buf, layout,
    ))?;
    let mut text = String::from_utf8(buf)?;
    if style.tamed {
        text = untame(&text);
    }
    if style.crlf {
        // newlines inside strings are escaped, so these are all layout
        text = text.replace('\n', "\r\n");
    }
    if style.bom {
        text.insert(0, '\u{feff}');
    }
    text.push_str(&style.tail);
    Ok(text)
}

fn is_sorted(v: &Value) -> bool {
    match v {
        Value::Object(m) => m.keys().is_sorted() && m.values().all(is_sorted),
        Value::Array(a) => a.iter().all(is_sorted),
        _ => true,
    }
}

/// Is a character spelled `\uXXXX` that needn't be?
fn has_escaped_text(s: &str) -> bool {
    escapes(s).any(|(_, code)| code >= 0x7f)
}

/// Every `\uXXXX` in JSON text: (byte offset, code).
fn escapes(s: &str) -> impl Iterator<Item = (usize, u32)> {
    let b = s.as_bytes();
    let mut i = 0;
    std::iter::from_fn(move || {
        while i < b.len() {
            let at = i;
            if b[i] != b'\\' {
                i += 1;
                continue;
            }
            i += 2;
            if b.get(at + 1) == Some(&b'u')
                && let Some(code) = s
                    .get(at + 2..at + 6)
                    .and_then(|h| u32::from_str_radix(h, 16).ok())
            {
                return Some((at, code));
            }
        }
        None
    })
}

/// Python writes two things into notebooks that JSON forbids: `NaN` / `Infinity`, and
/// halves of surrogate pairs. Spell them as strings with a NUL in front, so the file can
/// be read; `untame` puts them back.
fn tame(s: &str) -> String {
    const HIGH: std::ops::Range<u32> = 0xd800..0xdc00;
    const LOW: std::ops::Range<u32> = 0xdc00..0xe000;
    let found: Vec<(usize, u32)> = escapes(s).collect();
    let mut lone = Vec::new();
    let mut i = 0;
    while i < found.len() {
        let (at, code) = found[i];
        let paired = HIGH.contains(&code)
            && matches!(found.get(i + 1), Some((next, low)) if *next == at + 6 && LOW.contains(low));
        if !paired && (HIGH.contains(&code) || LOW.contains(&code)) {
            lone.push(at);
        }
        i += if paired { 2 } else { 1 };
    }
    let mut out = String::with_capacity(s.len() + 64);
    let mut lone = lone.into_iter().peekable();
    let mut in_string = false;
    let mut i = 0;
    while i < s.len() {
        if lone.next_if_eq(&i).is_some() {
            out.push_str("\\u0000");
            i += 1; // drop the backslash: \ud83d → \u0000ud83d
            continue;
        }
        if !in_string
            && let Some(word) = ["NaN", "Infinity", "-Infinity"]
                .into_iter()
                .find(|w| s[i..].starts_with(w))
        {
            out.push_str(&format!("\"\\u0000{word}\""));
            i += word.len();
            continue;
        }
        let c = s[i..].chars().next().unwrap();
        out.push(c);
        i += c.len_utf8();
        if c == '"' {
            in_string = !in_string;
        } else if c == '\\' {
            // the escaped character never ends the string
            let c = s[i..].chars().next().unwrap_or(' ');
            if i < s.len() {
                out.push(c);
                i += c.len_utf8();
            }
        }
    }
    out
}

fn untame(s: &str) -> String {
    let mut out = s.to_string();
    for word in ["NaN", "Infinity", "-Infinity"] {
        out = out.replace(&format!("\"\\u0000{word}\""), word);
    }
    let mut parts = out.split("\\u0000u");
    let mut text = parts.next().unwrap_or("").to_string();
    for p in parts {
        let half = matches!(p.get(..4), Some(h) if u32::from_str_radix(h, 16).is_ok_and(|c| (0xd800..0xe000).contains(&c)));
        text.push_str(if half { "\\u" } else { "\\u0000u" });
        text.push_str(p);
    }
    text
}

/// serde_json formatter for a `Style` (the same output as Python's `json.dumps`).
struct Layout<'a> {
    style: &'a Style,
    depth: usize,
    has_value: bool,
}

impl Layout<'_> {
    fn newline<W: ?Sized + Write>(&self, w: &mut W) -> io::Result<()> {
        if let Some(indent) = &self.style.indent {
            w.write_all(b"\n")?;
            for _ in 0..self.depth {
                w.write_all(indent.as_bytes())?;
            }
        }
        Ok(())
    }
    fn open<W: ?Sized + Write>(&mut self, w: &mut W, bracket: &[u8]) -> io::Result<()> {
        self.depth += 1;
        self.has_value = false;
        w.write_all(bracket)
    }
    fn close<W: ?Sized + Write>(&mut self, w: &mut W, bracket: &[u8]) -> io::Result<()> {
        self.depth -= 1;
        if self.has_value {
            self.newline(w)?;
        }
        self.has_value = true;
        w.write_all(bracket)
    }
    fn item<W: ?Sized + Write>(&self, w: &mut W, first: bool) -> io::Result<()> {
        if !first {
            let one_line = self.style.indent.is_none();
            w.write_all(if one_line && self.style.spaced {
                b", "
            } else {
                b","
            })?;
        }
        self.newline(w)
    }
}

impl Formatter for Layout<'_> {
    fn begin_array<W: ?Sized + Write>(&mut self, w: &mut W) -> io::Result<()> {
        self.open(w, b"[")
    }
    fn end_array<W: ?Sized + Write>(&mut self, w: &mut W) -> io::Result<()> {
        self.close(w, b"]")
    }
    fn begin_array_value<W: ?Sized + Write>(&mut self, w: &mut W, first: bool) -> io::Result<()> {
        self.item(w, first)
    }
    fn end_array_value<W: ?Sized + Write>(&mut self, _: &mut W) -> io::Result<()> {
        self.has_value = true;
        Ok(())
    }
    fn begin_object<W: ?Sized + Write>(&mut self, w: &mut W) -> io::Result<()> {
        self.open(w, b"{")
    }
    fn end_object<W: ?Sized + Write>(&mut self, w: &mut W) -> io::Result<()> {
        self.close(w, b"}")
    }
    fn begin_object_key<W: ?Sized + Write>(&mut self, w: &mut W, first: bool) -> io::Result<()> {
        self.item(w, first)
    }
    fn begin_object_value<W: ?Sized + Write>(&mut self, w: &mut W) -> io::Result<()> {
        w.write_all(if self.style.spaced { b": " } else { b":" })
    }
    fn end_object_value<W: ?Sized + Write>(&mut self, _: &mut W) -> io::Result<()> {
        self.has_value = true;
        Ok(())
    }
    fn write_string_fragment<W: ?Sized + Write>(&mut self, w: &mut W, s: &str) -> io::Result<()> {
        if !self.style.ascii {
            return w.write_all(s.as_bytes());
        }
        for c in s.chars() {
            if c.is_ascii() && c != '\x7f' {
                w.write_all(&[c as u8])?;
            } else {
                for unit in c.encode_utf16(&mut [0; 2]) {
                    write!(w, "\\u{unit:04x}")?;
                }
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[track_caller]
    fn same(text: &str) {
        let (v, style) = parse(text).unwrap();
        assert_eq!(write(v, &style).unwrap(), text);
    }

    #[test]
    fn every_layout_is_written_back_as_it_was() {
        same("{\n \"a\": [],\n \"b\": {},\n \"c\": [\n  1,\n  {\n   \"x\": \"é\"\n  }\n ]\n}\n");
        same("{\n  \"z\": 1,\n  \"a\": [\n    2\n  ]\n}"); // unsorted, two spaces, no newline
        same("{\n\t\"z\": 1,\n\t\"a\": 2\n}\n");
        same("{\"z\":1,\"a\":[1,2,{\"k\":\"\\n\"}]}"); // Colab
        same("{\"z\": 1, \"a\": [1, 2]}\n"); // json.dump without options
        same("{\r\n \"a\": [\r\n  \"x\\r\\n\"\r\n ]\r\n}\r\n");
        same("\u{feff}{\n \"a\": 1\n}\n");
        same("{\n \"a\": \"\\u00e9 \\ud83d\\ude00 \\u001b[0m\"\n}\n"); // ensure_ascii
        same("{\n \"a\": \"\\u001b[0m é\"\n}\n");
        same("{}");
    }

    #[test]
    fn numbers_are_kept_digit_for_digit() {
        same("[1.0,1e-05,2e+22,123456789012345678901234567890,0.1000,-0,-0.0]");
    }

    #[test]
    fn python_only_json_survives() {
        same("{\"a\":[NaN,-Infinity,Infinity,\"NaN \\\" NaN\"]}");
        same("{\"a\":\"half \\ud83d, other \\ude00, whole \\ud83d\\ude00, \\\\ud83d\",\"b\":NaN}");
        same("{\"a\":\"\\ud83d\\ud83d\\ude00\"}");
        assert!(parse("{\"a\": nope}").is_err());
    }
}
