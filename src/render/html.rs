//! HTML outputs → text blocks, tables and pictures. Enough of HTML for what notebooks
//! show (`display(HTML(...))`, DataFrames, Styler, training progress tables): no CSS
//! beyond colours, and nothing that needs JavaScript.

use super::table::{Align, Cell, Table};
use super::text::{hex, push_chunk, style_group};
use super::{BOLD, CODE, ITALIC, LINK, Line, OUTPUT, QUIET, Rgb, TABLE_RULE};
use base64::Engine;
use std::collections::HashMap;

pub enum Block {
    Lines(Vec<Line>),
    Table(Table),
    /// an embedded picture (`<img src="data:…">`)
    Image(Vec<u8>),
}

/// What the current text looks like.
#[derive(Clone, Default)]
struct Look {
    tag: String,
    bold: bool,
    italic: bool,
    code: bool,
    link: bool,
    heading: Option<char>,
    fg: Option<Rgb>,
    bg: Option<Rgb>,
}

impl Look {
    fn group(&self) -> String {
        if self.fg.is_some() || self.bg.is_some() {
            // text on a coloured ground: dark or light, whichever can be read
            let on_ground = |bg: Rgb| {
                let [r, g, b] = bg.map(u32::from);
                let bright = r * 299 + g * 587 + b * 114 > 140_000;
                if bright { "000000" } else { "ffffff" }.to_string()
            };
            let fg = self.fg.map(hex).or(self.bg.map(on_ground));
            let bg = self.bg.map_or("none".into(), hex);
            let attrs = if self.bold { "b" } else { "" };
            return style_group(&fg.unwrap_or_default(), &bg, attrs);
        }
        if let Some(level) = self.heading {
            return format!("UraynusMdH{level}");
        }
        match (self.code, self.link, self.bold, self.italic) {
            (true, ..) => CODE,
            (_, true, ..) => LINK,
            (_, _, true, _) => BOLD,
            (_, _, _, true) => ITALIC,
            _ => OUTPUT,
        }
        .into()
    }
}

#[derive(Default)]
struct Reader {
    blocks: Vec<Block>,
    lines: Vec<Line>,
    line: Line,
    looks: Vec<Look>,
    /// "ul" or the next number of an "ol"
    lists: Vec<Option<usize>>,
    /// depth of `<pre>`
    pre: usize,
    table: Option<Table>,
    /// tables inside table cells are read as text
    inner_tables: usize,
    in_head: bool,
    /// colours by element id, from `<style>` (pandas' Styler)
    styles: HashMap<String, (Option<Rgb>, Option<Rgb>)>,
}

pub fn blocks(html: &str) -> Vec<Block> {
    let mut r = Reader::default();
    let mut rest = html;
    while !rest.is_empty() {
        let Some(tag) = rest.strip_prefix('<') else {
            let end = rest.find('<').unwrap_or(rest.len());
            r.text(&decode(&rest[..end]));
            rest = &rest[end..];
            continue;
        };
        if let Some(comment) = tag.strip_prefix("!--") {
            rest = comment.find("-->").map_or("", |e| &comment[e + 3..]);
            continue;
        }
        if !tag.starts_with(|c: char| c.is_ascii_alphabetic() || c == '/' || c == '!') {
            r.text("<");
            rest = tag;
            continue;
        }
        let end = tag_end(tag);
        let (inside, after) = tag.split_at(end);
        rest = after.strip_prefix('>').unwrap_or(after);
        if let Some(name) = inside.strip_prefix('/') {
            r.close(&name.trim().to_ascii_lowercase());
            continue;
        }
        let split = inside
            .find(|c: char| c.is_whitespace() || c == '/')
            .unwrap_or(inside.len());
        let (name, attributes) = inside.split_at(split);
        let name = name.to_ascii_lowercase();
        if matches!(
            name.as_str(),
            "script"
                | "style"
                | "svg"
                | "title"
                | "button"
                | "template"
                | "noscript"
                | "iframe"
                | "audio"
                | "video"
        ) {
            // not text: skip to the end tag
            let end = find_close(rest, &name);
            match name.as_str() {
                "style" => r.read_style(&rest[..end]),
                "iframe" => {
                    let src = attribute(attributes, "src").unwrap_or_default();
                    r.note(vec![("web page ".into(), QUIET.into()), (src, LINK.into())]);
                }
                "audio" | "video" => {
                    let text = format!("{name} · <leader>jo plays it in your browser");
                    r.note(vec![(text, QUIET.into())]);
                }
                _ => {}
            }
            rest = &rest[end..];
            rest = rest.find('>').map_or("", |e| &rest[e + 1..]);
            continue;
        }
        r.open(&name, attributes);
    }
    r.end_table();
    r.end_block();
    join_sizes(r.blocks)
}

/// pandas writes "500 rows × 3 columns" as a paragraph under the table it belongs to.
fn join_sizes(blocks: Vec<Block>) -> Vec<Block> {
    let mut out: Vec<Block> = Vec::new();
    for block in blocks {
        if let Block::Lines(lines) = &block
            && let [line] = &lines[..]
            && let Some(Block::Table(table)) = out.last_mut()
        {
            let text = super::text::line_text(line);
            if text.contains(" rows × ") && text.ends_with(" columns") {
                table.size = Some(text);
                continue;
            }
        }
        out.push(block);
    }
    out
}

/// The `>` that ends a tag; one inside quotes doesn't.
fn tag_end(tag: &str) -> usize {
    let mut quote = None;
    for (i, c) in tag.char_indices() {
        match (quote, c) {
            (None, '>') => return i,
            (None, '"' | '\'') => quote = Some(c),
            (Some(q), c) if c == q => quote = None,
            _ => {}
        }
    }
    tag.find('>').unwrap_or(tag.len())
}

fn find_close(text: &str, name: &str) -> usize {
    text.match_indices("</")
        .find(|(i, _)| {
            let after = text.as_bytes().get(i + 2..i + 2 + name.len());
            after.is_some_and(|a| a.eq_ignore_ascii_case(name.as_bytes()))
        })
        .map_or(text.len(), |(i, _)| i)
}

fn attribute(attributes: &str, name: &str) -> Option<String> {
    let mut rest = attributes;
    loop {
        rest = rest.trim_start_matches(|c: char| c.is_whitespace() || c == '/');
        let end = rest
            .find(|c: char| c == '=' || c.is_whitespace())
            .unwrap_or(rest.len());
        if end == 0 {
            return None;
        }
        let key = &rest[..end];
        rest = rest[end..].trim_start();
        let mut value = "";
        if let Some(after) = rest.strip_prefix('=') {
            let after = after.trim_start();
            let quote = after.chars().next().filter(|c| matches!(c, '"' | '\''));
            let (start, stop) = match quote {
                Some(q) => (1, after[1..].find(q).map_or(after.len(), |e| e + 1)),
                None => (0, after.find(char::is_whitespace).unwrap_or(after.len())),
            };
            value = &after[start..stop];
            rest = after[stop..].trim_start_matches(quote.unwrap_or(' '));
        }
        if key.eq_ignore_ascii_case(name) {
            return Some(decode(value));
        }
    }
}

impl Reader {
    fn look(&self) -> Look {
        self.looks.last().cloned().unwrap_or_default()
    }

    /// The line being written: a table cell's, or the page's.
    fn target(&mut self) -> &mut Line {
        match self.table.as_mut().and_then(|t| t.rows.last_mut()) {
            Some(row) if !row.is_empty() => {
                let last = row.len() - 1;
                &mut row[last].text
            }
            _ => &mut self.line,
        }
    }

    fn text(&mut self, text: &str) {
        let hl = self.look().group();
        if self.table.is_some() && self.table.as_ref().is_some_and(|t| t.rows.is_empty()) {
            // between <table> and the first cell, only a caption is text
            if let Some(table) = &mut self.table
                && let Some(caption) = &mut table.caption
            {
                push_chunk(caption, squeeze(text, caption.is_empty()), &hl);
            }
            return;
        }
        if self.pre > 0 && self.table.is_none() {
            for (i, part) in text.split('\n').enumerate() {
                if i > 0 {
                    self.lines.push(std::mem::take(&mut self.line));
                }
                push_chunk(&mut self.line, part.to_string(), &hl);
            }
            return;
        }
        let target = self.target();
        let starts = target.last().is_none_or(|c| c.0.ends_with(' '));
        push_chunk(target, squeeze(text, starts), &hl);
    }

    /// End the current line, if anything is on it.
    fn break_line(&mut self) {
        if self.table.is_some() {
            let target = self.target();
            if target.last().is_some_and(|c| !c.0.ends_with(' ')) {
                push_chunk(target, " ".into(), OUTPUT);
            }
        } else if self.line.iter().any(|c| !c.0.trim().is_empty()) {
            self.lines.push(std::mem::take(&mut self.line));
        } else {
            self.line.clear();
        }
    }

    /// One empty line between paragraphs, never two.
    fn paragraph(&mut self) {
        self.break_line();
        if self.table.is_none() && self.lines.last().is_some_and(|l| !l.is_empty()) {
            self.lines.push(Line::new());
        }
    }

    fn end_block(&mut self) {
        self.break_line();
        while self.lines.last().is_some_and(Line::is_empty) {
            self.lines.pop();
        }
        if !self.lines.is_empty() {
            self.blocks
                .push(Block::Lines(std::mem::take(&mut self.lines)));
        }
    }

    fn open(&mut self, name: &str, attributes: &str) {
        let mut look = self.look();
        look.tag = name.to_string();
        let declared = attribute(attributes, "style").map(|s| colors(&s));
        let by_id = attribute(attributes, "id").and_then(|id| self.styles.get(&id).copied());
        for (fg, bg) in by_id.into_iter().chain(declared) {
            look.fg = fg.or(look.fg);
            look.bg = bg.or(look.bg);
        }
        match name {
            "br" => return self.new_line(),
            "hr" => {
                self.paragraph();
                self.lines.push(vec![("─".repeat(40), TABLE_RULE.into())]);
                return;
            }
            "img" => return self.image(attributes),
            "progress" | "meter" => {
                self.progress(attributes);
                self.looks.push(look);
                return;
            }
            "input" | "meta" | "link" | "source" | "col" | "wbr" | "!doctype" | "embed" => return,
            "b" | "strong" => look.bold = true,
            "i" | "em" => look.italic = true,
            "code" | "kbd" | "tt" | "samp" => look.code = true,
            "a" => look.link = true,
            "h1" | "h2" | "h3" | "h4" | "h5" | "h6" => {
                self.paragraph();
                look.heading = name.chars().nth(1);
            }
            "p" | "blockquote" | "details" | "dl" => self.paragraph(),
            "div" | "section" | "article" | "dt" | "dd" | "summary" | "form" | "figure" => {
                self.break_line()
            }
            "pre" => {
                self.paragraph();
                self.pre += 1;
            }
            "ul" => self.start_list(None),
            "ol" => self.start_list(Some(1)),
            "li" => self.list_item(),
            "table" if self.table.is_some() => self.inner_tables += 1,
            "table" => {
                self.end_block();
                self.table = Some(Table::default());
            }
            _ if self.table.is_some() && self.inner_tables == 0 => {
                self.open_in_table(name, attributes)
            }
            _ => {}
        }
        self.looks.push(look);
    }

    /// A line of its own, for something that can't be shown.
    fn note(&mut self, line: Line) {
        self.paragraph();
        self.lines.push(line);
    }

    fn new_line(&mut self) {
        if self.table.is_some() {
            self.break_line();
        } else {
            self.lines.push(std::mem::take(&mut self.line));
        }
    }

    fn open_in_table(&mut self, name: &str, attributes: &str) {
        let Some(table) = &mut self.table else { return };
        match name {
            "caption" => table.caption = Some(Line::new()),
            "thead" => self.in_head = true,
            "tbody" | "tfoot" => self.in_head = false,
            "tr" => {
                table.rows.push(Vec::new());
                if self.in_head {
                    table.head_rows = table.rows.len();
                }
            }
            "td" | "th" => {
                if table.rows.is_empty() {
                    table.rows.push(Vec::new());
                }
                let span = |name: &str| {
                    let n = attribute(attributes, name).and_then(|v| v.parse().ok());
                    n.unwrap_or(1).clamp(1, 1000)
                };
                let row = table.rows.last_mut().expect("just added");
                row.push(Cell {
                    head: name == "th",
                    colspan: span("colspan"),
                    rowspan: span("rowspan"),
                    align: match attribute(attributes, "align").as_deref() {
                        Some("left") => Some(Align::Left),
                        Some("center") => Some(Align::Center),
                        Some("right") => Some(Align::Right),
                        _ => None,
                    },
                    ..Cell::default()
                });
            }
            _ => {}
        }
    }

    fn close(&mut self, name: &str) {
        // tags are often left open (<p>, <li>): close up to the matching one
        if let Some(i) = self.looks.iter().rposition(|l| l.tag == name) {
            self.looks.truncate(i);
        }
        match name {
            "table" if self.inner_tables > 0 => self.inner_tables -= 1,
            "table" => self.end_table(),
            "thead" => self.in_head = false,
            "pre" if self.pre > 0 => {
                self.paragraph();
                self.pre -= 1;
            }
            "p" | "h1" | "h2" | "h3" | "h4" | "h5" | "h6" | "blockquote" => self.paragraph(),
            "ul" | "ol" => {
                self.lists.pop();
                if self.lists.is_empty() {
                    self.paragraph();
                }
            }
            "div" | "li" | "section" | "summary" | "dt" | "dd" | "details" => self.break_line(),
            _ => {}
        }
    }

    fn start_list(&mut self, number: Option<usize>) {
        if self.lists.is_empty() {
            self.paragraph();
        } else {
            self.break_line();
        }
        self.lists.push(number);
    }

    fn list_item(&mut self) {
        self.break_line();
        if self.table.is_some() {
            return;
        }
        let indent = "  ".repeat(self.lists.len().saturating_sub(1));
        let marker = match self.lists.last_mut() {
            Some(Some(n)) => {
                *n += 1;
                format!("{}. ", *n - 1)
            }
            _ => "• ".into(),
        };
        self.line = vec![(format!("{indent}{marker}"), "UraynusMdBullet".into())];
    }

    fn end_table(&mut self) {
        let Some(mut table) = self.table.take() else {
            return;
        };
        self.in_head = false;
        for cell in table.rows.iter_mut().flatten() {
            trim(&mut cell.text);
        }
        if let Some(caption) = &mut table.caption {
            trim(caption);
        }
        table.caption = table.caption.filter(|c| !c.is_empty());
        if table.head_rows == 0 {
            let is_head = |row: &Vec<Cell>| !row.is_empty() && row.iter().all(|c| c.head);
            table.head_rows = table.rows.iter().take_while(|row| is_head(row)).count();
        }
        self.blocks.push(Block::Table(table));
    }

    fn image(&mut self, attributes: &str) {
        let src = attribute(attributes, "src").unwrap_or_default();
        let embedded = src
            .strip_prefix("data:image/")
            .and_then(|d| d.split_once(";base64,"))
            .and_then(|(_, data)| {
                let data: String = data.split_whitespace().collect();
                base64::engine::general_purpose::STANDARD.decode(data).ok()
            });
        if self.table.is_none()
            && let Some(bytes) = embedded
        {
            self.end_block();
            self.blocks.push(Block::Image(bytes));
            return;
        }
        let alt = attribute(attributes, "alt").filter(|a| !a.is_empty());
        let what = alt.unwrap_or(if src.starts_with("data:") {
            String::new()
        } else {
            src
        });
        let target = self.target();
        push_chunk(target, "picture ".into(), QUIET);
        push_chunk(target, what, LINK);
    }

    /// Training progress (Hugging Face Trainer, fastai) as a bar.
    fn progress(&mut self, attributes: &str) {
        let number = |name| attribute(attributes, name).and_then(|v| v.parse::<f64>().ok());
        let max = number("max").filter(|m| *m > 0.0).unwrap_or(1.0);
        let done = (number("value").unwrap_or(0.0) / max).clamp(0.0, 1.0);
        const WIDTH: usize = 30;
        let filled = (done * WIDTH as f64).round() as usize;
        let target = self.target();
        push_chunk(target, "━".repeat(filled), OUTPUT);
        push_chunk(target, "─".repeat(WIDTH - filled), TABLE_RULE);
        push_chunk(target, " ".into(), OUTPUT);
    }

    /// Remember colours set by id: "#T_1_row0_col1, #T_1_row2_col1 { color: red; }"
    fn read_style(&mut self, css: &str) {
        for rule in css.split('}') {
            let Some((selectors, body)) = rule.split_once('{') else {
                continue;
            };
            let found = colors(body);
            if found == (None, None) {
                continue;
            }
            for selector in selectors.split(',') {
                if let Some(id) = selector.trim().strip_prefix('#')
                    && !id.contains([' ', ':', '.', '>'])
                {
                    self.styles.insert(id.to_string(), found);
                }
            }
        }
    }
}

/// Runs of whitespace are one space, and none at the start of a line.
fn squeeze(text: &str, at_start: bool) -> String {
    let mut out = String::with_capacity(text.len());
    let mut space = at_start;
    for c in text.chars() {
        if matches!(c, ' ' | '\n' | '\t' | '\r') {
            if !space {
                out.push(' ');
            }
            space = true;
        } else {
            out.push(if c == '\u{a0}' { ' ' } else { c });
            space = false;
        }
    }
    out
}

fn trim(line: &mut Line) {
    while let Some(last) = line.last_mut() {
        last.0.truncate(last.0.trim_end().len());
        if !last.0.is_empty() {
            break;
        }
        line.pop();
    }
}

/// Text and background colour of a CSS declaration list.
fn colors(css: &str) -> (Option<Rgb>, Option<Rgb>) {
    let (mut fg, mut bg) = (None, None);
    for declaration in css.split(';') {
        let Some((name, value)) = declaration.split_once(':') else {
            continue;
        };
        let value = value.trim().trim_end_matches("!important");
        match name.trim() {
            "color" => fg = color(value),
            "background-color" | "background" => bg = color(value),
            _ => {}
        }
    }
    (fg, bg)
}

fn color(value: &str) -> Option<Rgb> {
    let value = value.trim().to_ascii_lowercase();
    if let Some(hex) = value.strip_prefix('#') {
        let short = matches!(hex.len(), 3 | 4);
        let long: String = if short {
            hex.chars().flat_map(|c| [c, c]).collect()
        } else {
            hex.into()
        };
        let n = u32::from_str_radix(long.get(..6)?, 16).ok()?;
        return Some([(n >> 16) as u8, (n >> 8) as u8, n as u8]);
    }
    if let Some(list) = value.strip_prefix("rgb").and_then(|v| v.split_once('(')) {
        let numbers: Vec<f32> = list
            .1
            .trim_end_matches(')')
            .split([',', ' ', '/'])
            .filter_map(|n| n.trim().parse().ok())
            .collect();
        // nearly transparent is no colour
        if numbers.get(3).is_some_and(|a| *a < 0.1) {
            return None;
        }
        return Some([
            *numbers.first()? as u8,
            *numbers.get(1)? as u8,
            *numbers.get(2)? as u8,
        ]);
    }
    let named = match value.as_str() {
        "black" => 0x000000,
        "white" => 0xffffff,
        "gray" | "grey" => 0x808080,
        "lightgray" | "lightgrey" => 0xd3d3d3,
        "red" => 0xff0000,
        "darkred" => 0x8b0000,
        "salmon" => 0xfa8072,
        "lightcoral" => 0xf08080,
        "pink" => 0xffc0cb,
        "orange" => 0xffa500,
        "gold" => 0xffd700,
        "yellow" => 0xffff00,
        "lightyellow" => 0xffffe0,
        "green" => 0x008000,
        "darkgreen" => 0x006400,
        "lime" => 0x00ff00,
        "limegreen" => 0x32cd32,
        "lightgreen" => 0x90ee90,
        "palegreen" => 0x98fb98,
        "teal" => 0x008080,
        "cyan" | "aqua" => 0x00ffff,
        "lightblue" => 0xadd8e6,
        "skyblue" => 0x87ceeb,
        "blue" => 0x0000ff,
        "navy" | "darkblue" => 0x000080,
        "purple" => 0x800080,
        "violet" => 0xee82ee,
        "magenta" | "fuchsia" => 0xff00ff,
        "brown" => 0xa52a2a,
        _ => return None,
    };
    Some([(named >> 16) as u8, (named >> 8) as u8, named as u8])
}

/// `&lt;`, `&#39;`, `&#x27;` …
fn decode(text: &str) -> String {
    if !text.contains('&') {
        return text.to_string();
    }
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(i) = rest.find('&') {
        out.push_str(&rest[..i]);
        rest = &rest[i..];
        let end = rest.find(';').filter(|e| *e < 12);
        let decoded = end.and_then(|e| entity(&rest[1..e]));
        match (decoded, end) {
            (Some(c), Some(e)) => {
                out.push(c);
                rest = &rest[e + 1..];
            }
            _ => {
                out.push('&');
                rest = &rest[1..];
            }
        }
    }
    out + rest
}

fn entity(name: &str) -> Option<char> {
    if let Some(n) = name.strip_prefix('#') {
        let code = match n.strip_prefix(['x', 'X']) {
            Some(hex) => u32::from_str_radix(hex, 16).ok()?,
            None => n.parse().ok()?,
        };
        return char::from_u32(code).filter(|c| !c.is_control());
    }
    Some(match name {
        "amp" => '&',
        "lt" => '<',
        "gt" => '>',
        "quot" => '"',
        "apos" => '\'',
        "nbsp" => '\u{a0}',
        "times" => '×',
        "hellip" => '…',
        "mdash" => '—',
        "ndash" => '–',
        "middot" => '·',
        "bull" => '•',
        "rarr" => '→',
        "larr" => '←',
        "deg" => '°',
        "plusmn" => '±',
        "micro" => 'µ',
        "copy" => '©',
        "le" => '≤',
        "ge" => '≥',
        "ne" => '≠',
        "alpha" => 'α',
        "beta" => 'β',
        "sigma" => 'σ',
        "mu" => 'μ',
        "pi" => 'π',
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::super::text::line_text;
    use super::*;

    fn text(html: &str) -> Vec<String> {
        blocks(html)
            .iter()
            .flat_map(|b| match b {
                Block::Lines(l) => l.iter().map(line_text).collect(),
                Block::Table(t) => super::super::table::layout(t, 80, 0)
                    .0
                    .iter()
                    .map(line_text)
                    .collect(),
                Block::Image(b) => vec![format!("[{} bytes]", b.len())],
            })
            .collect()
    }

    #[test]
    fn prose() {
        assert_eq!(
            text(
                "<h3>Title</h3><p>One\n  <b>bold</b>, 1 &lt; 2 &amp; <a href='x>y'>link</a></p>\
                 <!-- no --><script>if (a<b) {}</script><ul><li>a<li>b<ol><li>c</ol></ul>end<br>x"
            ),
            [
                "Title",
                "",
                "One bold, 1 < 2 & link",
                "",
                "• a",
                "• b",
                "  1. c",
                "",
                "end",
                "x"
            ]
        );
        assert_eq!(text("<pre>a  b\n  c</pre>"), ["a  b", "  c"]);
        assert_eq!(text("a < b && c > d"), ["a < b && c > d"]);
        assert!(text("<style>p {}</style><script>x</script>").is_empty());
    }

    #[test]
    fn tables_and_pictures() {
        assert_eq!(
            text("<table><tr><th>a</th><th>b</th></tr><tr><td>1<td><b>x</b> y</table>"),
            ["a  b", "──────", "1  x y"]
        );
        assert_eq!(
            text("<table><tr><td>1</table><p>500 rows × 3 columns</p>"),
            ["1", "500 rows × 3 columns"]
        );
        assert_eq!(
            text("<img src='data:image/png;base64,QUJD'>"),
            ["[3 bytes]"]
        );
        assert_eq!(
            text("<img src='http://x/cat.png'>"),
            ["picture http://x/cat.png"]
        );
        assert_eq!(
            text("<progress value='1' max='3'></progress> [1/3]"),
            [format!("{}{} [1/3]", "━".repeat(10), "─".repeat(20))]
        );
    }

    #[test]
    fn colours_from_ids_and_styles() {
        let html = "<style>#T_r0, #T_r1 { background-color: #440154; color: white }</style>\
                    <table><tr><td id='T_r0'>1</td><td style='background: yellow'>2</td></tr></table>";
        let Some(Block::Table(t)) = blocks(html).pop() else {
            panic!("no table");
        };
        assert_eq!(
            t.rows[0][0].text[0].1,
            format!("UraynusSgr_ffffff_{}_", hex([0x44, 0x01, 0x54]))
        );
        assert_eq!(
            t.rows[0][1].text[0].1,
            format!("UraynusSgr_000000_{}_", hex([255, 255, 0]))
        );
        assert_eq!(color("rgba(1, 2, 3, 0.0)"), None);
        assert_eq!(color("rgb(10 20 30)"), Some([10, 20, 30]));
        assert_eq!(color("#fa0"), Some([255, 170, 0]));
    }

    #[test]
    fn broken_html_is_no_problem() {
        for html in [
            "<",
            "<a",
            "<table><td>x",
            "</div></table>",
            "<p a='",
            "&",
            "&#x110000;",
            "<img",
            "<é>",
        ] {
            blocks(html);
        }
    }
}
