//! Printed text → styled lines: colour codes become highlight groups, everything a
//! terminal wouldn't draw is dropped, and very long output is folded in the middle.

use super::screen::{collapse, style_before};
use super::{DIM, Line, OUTPUT, Opts, Rgb};
use std::borrow::Cow;
use unicode_width::{UnicodeWidthChar, UnicodeWidthStr};

/// A piece of terminal output.
pub enum Token<'a> {
    Text(&'a str),
    /// parameters and final letter: "\x1b[1;31m" → ("1;31", 'm')
    Csi(&'a str, char),
}

/// Escape codes other than CSI (window titles, links, character sets) are skipped.
pub fn tokens(text: &str) -> Tokens<'_> {
    Tokens(text)
}

pub struct Tokens<'a>(&'a str);

impl<'a> Iterator for Tokens<'a> {
    type Item = Token<'a>;

    fn next(&mut self) -> Option<Token<'a>> {
        loop {
            let text = self.0;
            let Some(rest) = text.strip_prefix('\x1b') else {
                if text.is_empty() {
                    return None;
                }
                let end = text.find('\x1b').unwrap_or(text.len());
                self.0 = &text[end..];
                return Some(Token::Text(&text[..end]));
            };
            if let Some(csi) = rest.strip_prefix('[') {
                let end = csi.find(|c: char| !(' '..='?').contains(&c));
                let end = end.unwrap_or(csi.len());
                self.0 = &csi[end..];
                if let Some(code) = self.0.chars().next().filter(|c| ('@'..='~').contains(c)) {
                    self.0 = &self.0[1..];
                    return Some(Token::Csi(&csi[..end], code));
                }
            } else if rest.starts_with([']', 'P', '_', '^', 'X']) {
                // a string, up to BEL or ESC \. Without one it isn't: losing the rest of an
                // output because of a stray character would be worse than showing too much
                let end = rest.find(['\x07', '\x1b', '\n']).unwrap_or(rest.len());
                let tail = &rest[end..];
                self.0 = tail
                    .strip_prefix("\x1b\\")
                    .or(tail.strip_prefix('\x07'))
                    .unwrap_or(&rest[1..]);
            } else {
                // two characters, or three like "\x1b(B"
                let start = rest.trim_start_matches(|c| (' '..='/').contains(&c));
                let mut chars = start.chars();
                if start.starts_with(|c: char| c.is_ascii_graphic()) {
                    chars.next();
                }
                self.0 = chars.as_str();
            }
        }
    }
}

const NAMES: [&str; 8] = [
    "Black", "Red", "Green", "Yellow", "Blue", "Magenta", "Cyan", "White",
];

#[derive(Clone, Copy, Default, PartialEq, Eq)]
enum Color {
    #[default]
    Default,
    /// one of the terminal's 16 colours, which the colorscheme defines
    Named(u8),
    Rgb(Rgb),
}

impl Color {
    fn indexed(n: u8) -> Self {
        match n {
            0..16 => Color::Named(n),
            16..232 => {
                let level = |x: u8| if x == 0 { 0 } else { 55 + x * 40 };
                let i = n - 16;
                Color::Rgb([level(i / 36), level(i / 6 % 6), level(i % 6)])
            }
            _ => Color::Rgb([8 + (n - 232) * 10; 3]),
        }
    }

    /// The name used inside highlight group names.
    fn name(self) -> Option<String> {
        match self {
            Color::Default => None,
            Color::Named(n) => {
                let bright = if n < 8 { "" } else { "Bright" };
                Some(format!("Ansi{bright}{}", NAMES[n as usize % 8]))
            }
            Color::Rgb(c) => Some(hex(c)),
        }
    }

    fn to_ansi(self, base: u8) -> String {
        match self {
            Color::Default => String::new(),
            Color::Named(n) if n < 8 => format!(";{}", base + n),
            Color::Named(n) => format!(";{}", base + 60 + n - 8),
            Color::Rgb([r, g, b]) => format!(";{};2;{r};{g};{b}", base + 8),
        }
    }
}

/// A colour as it appears in a highlight group name. Neovim has room for 20 000 groups,
/// so similar colours share one: lightness in fine steps, tint in coarser ones. All in
/// all less than 8000 colours.
pub fn hex(c: Rgb) -> String {
    let [r, g, b] = c.map(|v| v as f32);
    let light = 0.299 * r + 0.587 * g + 0.114 * b;
    let step = |v: f32, size: f32| (v / size).round() * size;
    let (red, blue) = (step(r - light, 16.0), step(b - light, 16.0));
    let light = step(light, 6.0);
    let green = -(0.299 * red + 0.114 * blue) / 0.587;
    // `as` cuts what is out of range
    let [r, g, b] = [red, green, blue].map(|v| (light + v).round() as u8);
    format!("{r:02x}{g:02x}{b:02x}")
}

/// (SGR code that turns it on, code that turns it off, letter in the group name)
const ATTRIBUTES: [(u32, u32, char); 6] = [
    (1, 22, 'b'),
    (2, 22, 'd'),
    (3, 23, 'i'),
    (4, 24, 'u'),
    (7, 27, 'r'),
    (9, 29, 's'),
];

#[derive(Clone, Copy, Default, PartialEq, Eq)]
pub struct Style {
    fg: Color,
    bg: Color,
    /// one bit per entry of `ATTRIBUTES`
    attrs: u8,
}

impl Style {
    /// Apply the parameters of an SGR code ("1;31").
    pub fn apply(&mut self, params: &str) {
        // sub-parameters: "4:3" is a curly underline, "38:2::r:g:b" the same as 38;2;r;g;b
        let params: Vec<String> = params
            .split(';')
            .map(|p| match p.split_once(':') {
                Some(("4", "0")) => "24".into(),
                Some(("4", _)) => "4".into(),
                _ => p.replace("::", ":").replace(':', ";"),
            })
            .collect();
        let params = params.join(";");
        let mut codes = params.split(';').map(|p| p.parse().unwrap_or(0u32));
        while let Some(code) = codes.next() {
            match code {
                0 => *self = Style::default(),
                30..=37 => self.fg = Color::Named(code as u8 - 30),
                40..=47 => self.bg = Color::Named(code as u8 - 40),
                90..=97 => self.fg = Color::Named(code as u8 - 82),
                100..=107 => self.bg = Color::Named(code as u8 - 92),
                38 | 48 => {
                    let mut byte = || codes.next().map(|v| v.min(255) as u8);
                    let color = match byte() {
                        Some(5) => byte().map(Color::indexed),
                        Some(2) => (|| Some(Color::Rgb([byte()?, byte()?, byte()?])))(),
                        _ => None,
                    };
                    let target = if code == 38 {
                        &mut self.fg
                    } else {
                        &mut self.bg
                    };
                    *target = color.unwrap_or_default();
                }
                39 => self.fg = Color::Default,
                49 => self.bg = Color::Default,
                _ => {
                    for (i, (on, off, _)) in ATTRIBUTES.iter().enumerate() {
                        if code == *on {
                            self.attrs |= 1 << i;
                        } else if code == *off {
                            self.attrs &= !(1 << i);
                        }
                    }
                }
            }
        }
    }

    pub fn to_ansi(self) -> String {
        let mut s = String::from("\x1b[0");
        for (i, (on, ..)) in ATTRIBUTES.iter().enumerate() {
            if self.attrs & 1 << i != 0 {
                s.push_str(&format!(";{on}"));
            }
        }
        s + &self.fg.to_ansi(30) + &self.bg.to_ansi(40) + "m"
    }

    /// The highlight group: `base` when nothing is set, one of the fixed groups for a
    /// plain colour, else a group whose name says it all (see docs/PROTOCOL.md).
    fn group(self, base: &str) -> String {
        let plain = self.attrs == 0 && self.bg == Color::Default;
        match self.fg {
            Color::Default if plain => base.into(),
            Color::Named(_) if plain => format!("Uraynus{}", self.fg.name().unwrap_or_default()),
            _ => {
                let none = || "none".to_string();
                let base = base.strip_prefix("Uraynus").unwrap_or(base).to_string();
                let attrs: String = ATTRIBUTES
                    .iter()
                    .enumerate()
                    .filter(|(i, _)| self.attrs & 1 << i != 0)
                    .map(|(_, a)| a.2)
                    .collect();
                style_group(
                    &self.fg.name().unwrap_or(base),
                    &self.bg.name().unwrap_or_else(none),
                    &attrs,
                )
            }
        }
    }
}

/// `UraynusSgr_<fg>_<bg>_<attributes>`
pub fn style_group(fg: &str, bg: &str, attrs: &str) -> String {
    format!("UraynusSgr_{fg}_{bg}_{attrs}")
}

/// Characters that draw nothing but can break the line they are in.
fn invisible(c: char) -> bool {
    c.is_control()
        || matches!(c, '\u{200b}' | '\u{200e}'..='\u{200f}' | '\u{202a}'..='\u{202e}'
            | '\u{2028}'..='\u{2029}' | '\u{2060}'..='\u{206f}' | '\u{feff}')
}

/// Source text (markdown, HTML, LaTeX) without characters that can't be drawn.
pub fn clean_source(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        match c {
            '\t' => out.push_str("    "),
            '\n' => out.push('\n'),
            c if invisible(c) => {}
            c => out.push(c),
        }
    }
    out
}

/// Add `s` as it looks at column `col`: tabs become spaces, control characters go.
fn add_visible(out: &mut String, s: &str, col: &mut usize) {
    for c in s.chars() {
        if c == '\t' {
            let n = 8 - *col % 8;
            out.extend(std::iter::repeat_n(' ', n));
            *col += n;
        } else if !invisible(c) {
            out.push(c);
            *col += c.width().unwrap_or(0);
        }
    }
}

/// Text with colour codes → lines of (text, highlight) chunks.
pub fn ansi_lines(text: &str, base: &str) -> Vec<Line> {
    styled_lines(text, base, Style::default())
}

fn styled_lines(text: &str, base: &str, mut style: Style) -> Vec<Line> {
    let text = collapse(text);
    let text = text.strip_suffix('\n').unwrap_or(&text);
    let mut lines = vec![Line::new()];
    let mut col = 0;
    for token in tokens(text) {
        match token {
            Token::Csi(params, 'm') => style.apply(params),
            Token::Csi(..) => {}
            Token::Text(s) => {
                let group = style.group(base);
                for (i, part) in s.split('\n').enumerate() {
                    if i > 0 {
                        lines.push(Line::new());
                        col = 0;
                    }
                    let mut visible = String::with_capacity(part.len());
                    add_visible(&mut visible, part, &mut col);
                    push_chunk(lines.last_mut().expect("never empty"), visible, &group);
                }
            }
        }
    }
    for line in &mut lines {
        trim_end(line, base);
    }
    lines
}

/// Add a chunk, or extend the last one if it has the same highlight.
pub fn push_chunk(line: &mut Line, text: String, hl: &str) {
    if text.is_empty() {
        return;
    }
    match line.last_mut() {
        Some(last) if last.1 == hl => last.0.push_str(&text),
        _ => line.push((text, hl.into())),
    }
}

/// Drop blanks at the end that nobody sees. They would only make the line wrap.
pub fn trim_end(line: &mut Line, base: &str) {
    while let Some((text, hl)) = line.last_mut()
        && hl == base
    {
        text.truncate(text.trim_end_matches(' ').len());
        if !text.is_empty() {
            return;
        }
        line.pop();
    }
    if line.is_empty() {
        line.push((String::new(), base.into()));
    }
}

/// Text without colours, as it looks on screen.
pub fn plain(text: &str) -> String {
    let lines: Vec<String> = ansi_lines(text, OUTPUT).iter().map(line_text).collect();
    lines.join("\n")
}

pub fn line_text(line: &Line) -> String {
    line.iter().map(|c| c.0.as_str()).collect()
}

pub fn line_width(line: &Line) -> usize {
    line.iter().map(|c| c.0.width()).sum()
}

pub fn dim(text: impl Into<String>) -> Line {
    vec![(text.into(), DIM.into())]
}

/// 1234567 → "1,234,567"
pub fn thousands(n: usize) -> String {
    let digits = n.to_string();
    let mut out = String::new();
    for (i, d) in digits.chars().enumerate() {
        if i > 0 && (digits.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(d);
    }
    out
}

/// A line of folded output.
pub enum Row {
    Line(Line),
    /// this many lines aren't shown
    More(usize),
}

/// The lines of a stream. Of a very long one only the beginning and the end are looked
/// at: `fold` drops the middle anyway.
pub fn stream_rows(text: &str, base: &str, o: &Opts) -> Vec<Row> {
    if o.max_lines == 0 {
        return ansi_lines(text, base).into_iter().map(Row::Line).collect();
    }
    let text = text.strip_suffix('\n').unwrap_or(text);
    let longest = o.width * 8;
    let clipped = |lines: Vec<&str>| {
        let lines: Vec<Cow<str>> = lines.iter().map(|l| clip(l, longest)).collect();
        lines.join("\n")
    };
    // the lines above the last few can still be changed by cursor codes: keep a margin
    let window = o.max_lines + 100;
    let total = count_newlines(text) + 1;
    if total <= 2 * window {
        let text = clipped(text.split('\n').collect());
        return ansi_lines(&text, base).into_iter().map(Row::Line).collect();
    }
    let head = ansi_lines(&clipped(text.split('\n').take(window).collect()), base);
    let mut tail: Vec<&str> = text.rsplit('\n').take(window).collect();
    tail.reverse();
    let tail_start = tail[0].as_ptr() as usize - text.as_ptr() as usize;
    let tail = styled_lines(&clipped(tail), base, style_before(text, tail_start));
    let more = total - 2 * window;
    head.into_iter()
        .map(Row::Line)
        .chain([Row::More(more)])
        .chain(tail.into_iter().map(Row::Line))
        .collect()
}

/// In small steps with a small counter: the compiler turns that into fast code.
fn count_newlines(text: &str) -> usize {
    text.as_bytes()
        .chunks(255)
        .map(|c| c.iter().map(|b| (*b == b'\n') as u8).sum::<u8>() as usize)
        .sum()
}

/// Cut a line that would fill the screen (a printed tensor or JSON without line breaks).
fn clip(line: &str, longest: usize) -> Cow<'_, str> {
    if line.len() <= longest {
        return line.into();
    }
    // a progress bar: only the last two states can show
    let redrawn = line
        .rmatch_indices('\r')
        .nth(1)
        .map_or(line, |(i, _)| &line[i..]);
    let mut left = longest;
    for token in tokens(redrawn) {
        let Token::Text(s) = token else { continue };
        if let Some((i, _)) = s.char_indices().nth(left) {
            let at = s.as_ptr() as usize - redrawn.as_ptr() as usize + i;
            let more = redrawn[at..].chars().count();
            if more < longest / 8 {
                break;
            }
            let note = format!("{}… {} more characters", NOTE_STYLE, thousands(more));
            return format!("{}{note}\x1b[0m", &redrawn[..at]).into();
        }
        left -= s.chars().count();
    }
    redrawn.into()
}

/// SGR code of the note in a clipped line.
const NOTE_STYLE: &str = "\x1b[0;2m";

/// Screen rows a line takes once wrapped.
fn height(row: &Row, width: usize) -> usize {
    match row {
        Row::Line(line) => line_width(line).div_ceil(width).max(1),
        Row::More(_) => 1,
    }
}

/// Fold the middle of long text so that about `max_lines` screen rows remain. Returns
/// the lines and how many aren't shown.
pub fn fold(rows: Vec<Row>, o: &Opts) -> (Vec<Line>, usize) {
    let total: usize = rows.iter().map(|r| height(r, o.width)).sum();
    let (mut head, mut tail) = (rows.len(), rows.len());
    if o.max_lines > 0 && total > o.max_lines {
        // the end says how it went: it gets two thirds
        let mut room = o.max_lines / 3;
        head = 0;
        while let Some(rest) = room.checked_sub(height(&rows[head], o.width)) {
            (room, head) = (rest, head + 1);
        }
        room += o.max_lines - o.max_lines / 3 - 1;
        while let Some(rest) = room.checked_sub(height(&rows[tail - 1], o.width)) {
            (room, tail) = (rest, tail - 1);
        }
    }
    let mut lines = Vec::new();
    let (mut hidden, mut more) = (0, 0);
    let mut flush = |more: &mut usize, lines: &mut Vec<Line>| {
        if *more > 0 {
            let s = if *more == 1 { "" } else { "s" };
            lines.push(dim(format!(
                "… {} more line{s} · <leader>jo shows everything",
                thousands(*more)
            )));
            hidden += std::mem::take(more);
        }
    };
    for (i, row) in rows.into_iter().enumerate() {
        match row {
            Row::More(n) => more += n,
            Row::Line(_) if (head..tail).contains(&i) => more += 1,
            Row::Line(line) => {
                flush(&mut more, &mut lines);
                lines.push(line);
            }
        }
    }
    flush(&mut more, &mut lines);
    (lines, hidden)
}

/// Shorten to `width` screen columns, ending in "…".
pub fn ellipsize(line: &Line, width: usize) -> Line {
    if line_width(line) <= width {
        return line.clone();
    }
    let mut out = Line::new();
    let mut col = 0;
    for (text, hl) in line {
        for c in text.chars() {
            col += c.width().unwrap_or(0);
            if col >= width {
                push_chunk(&mut out, "…".into(), hl);
                return out;
            }
            push_chunk(&mut out, c.into(), hl);
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::super::Chunk;
    use super::*;

    fn chunk(text: &str, hl: &str) -> Chunk {
        (text.into(), hl.into())
    }

    fn rendered(text: &str, max_lines: usize) -> (Vec<String>, usize) {
        let o = Opts {
            max_lines,
            width: 80,
            ..Opts::default()
        };
        let (lines, hidden) = fold(stream_rows(text, OUTPUT, &o), &o);
        (lines.iter().map(line_text).collect(), hidden)
    }

    #[test]
    fn colours_become_groups() {
        let one = |s: &str| ansi_lines(s, OUTPUT).remove(0);
        assert_eq!(
            one("\x1b[0;31mValueError\x1b[0m: bad\tx"),
            [
                chunk("ValueError", "UraynusAnsiRed"),
                chunk(": bad x", OUTPUT)
            ]
        );
        for (code, group) in [
            ("95", "UraynusAnsiBrightMagenta"),
            ("1", "UraynusSgr_Output_none_b"),
            ("1;31", "UraynusSgr_AnsiRed_none_b"),
            ("30;42", "UraynusSgr_AnsiBlack_AnsiGreen_"),
            ("7;2", "UraynusSgr_Output_none_dr"),
            (
                "38;5;196",
                &format!("UraynusSgr_{}_none_", hex([255, 0, 0])),
            ),
            ("38;5;9", "UraynusAnsiBrightRed"),
            ("48;5;244", &format!("UraynusSgr_Output_{}_", hex([128; 3]))),
            (
                "38;2;1;20;255",
                &format!("UraynusSgr_{}_none_", hex([1, 20, 255])),
            ),
            (
                "38:2::255:0:0",
                &format!("UraynusSgr_{}_none_", hex([255, 0, 0])),
            ),
            ("4:3;31", "UraynusSgr_AnsiRed_none_u"),
            ("31;39", OUTPUT),
            ("1;22;4;24;7;27", OUTPUT),
        ] {
            assert_eq!(one(&format!("\x1b[{code}mx"))[0].1, group, "{code}");
        }
    }

    #[test]
    fn every_colour_fits_in_neovims_groups() {
        let mut names = std::collections::HashSet::new();
        for r in 0..=63u8 {
            for g in 0..=63u8 {
                for b in 0..=63u8 {
                    let c = [r, g, b].map(|v| v << 2 | v >> 4);
                    let name = hex(c);
                    let n = u32::from_str_radix(&name, 16).unwrap();
                    let back = [(n >> 16) as u8, (n >> 8) as u8, n as u8];
                    let off = (0..3).map(|i| back[i].abs_diff(c[i])).max().unwrap();
                    assert!(off <= 14, "{c:?} became {back:?}");
                    names.insert(name);
                }
            }
        }
        assert!(names.len() < 8000, "{}", names.len());
        assert_eq!(
            (hex([255; 3]), hex([0; 3])),
            ("ffffff".into(), "000000".into())
        );
    }

    #[test]
    fn styles_survive_a_round_trip() {
        for code in ["0", "1;4;31;42", "38;2;1;2;3;48;5;200;7", "93;105;9;2"] {
            let mut style = Style::default();
            style.apply(code);
            let mut again = Style::default();
            again.apply(style.to_ansi().trim_matches(['\x1b', '[', 'm']));
            assert!(style == again, "{code}");
        }
    }

    #[test]
    fn only_what_a_terminal_draws() {
        assert_eq!(
            plain("\x1b]8;;http://x\x07link\x1b]8;;\x1b\\ \x1b(Bok\x1b[2J\x1b[5;3H\x1b_Gx\x1b\\!"),
            "link ok!"
        );
        assert_eq!(plain("a\0b\x07c\u{202e}d\u{200b}e"), "abcde");
        assert_eq!(plain("tail   \nx  "), "tail\nx");
        assert_eq!(plain("cut\x1b["), "cut");
        // broken codes don't swallow what follows
        assert_eq!(plain("a\x1b[3\nhello"), "a\nhello");
        assert_eq!(plain("a\x1b] text\nb"), "a text\nb");
        assert_eq!(plain("a\x1b\nb\x1bé\x1b"), "a\nbé");
        assert_eq!(plain("你\tx"), "你      x");
        // a visible blank stays
        assert_eq!(plain("\x1b[41m  \x1b[0m"), "  ");
    }

    #[test]
    fn long_output_keeps_both_ends() {
        let text: String = (0..100_000).map(|i| format!("{i}\n")).collect();
        let (lines, hidden) = rendered(&text, 30);
        assert_eq!(lines.len(), 30);
        assert_eq!(hidden, 100_000 - 29);
        assert_eq!(lines[9], "9");
        assert_eq!(
            lines[10],
            "… 99,971 more lines · <leader>jo shows everything"
        );
        assert_eq!(lines[29], "99999");
        // exactly at the limit nothing is folded
        let (lines, hidden) = rendered(&"x\n".repeat(30), 30);
        assert_eq!((lines.len(), hidden), (30, 0));
    }

    #[test]
    fn colours_reach_the_end_of_folded_output() {
        let text = format!("\x1b[31m{}", "red\n".repeat(10_000));
        let o = Opts {
            max_lines: 10,
            ..Opts::default()
        };
        let (lines, _) = fold(stream_rows(&text, OUTPUT, &o), &o);
        assert_eq!(lines[0][0].1, "UraynusAnsiRed");
        assert_eq!(lines[9][0].1, "UraynusAnsiRed");
    }

    #[test]
    fn long_lines_are_clipped_and_counted_as_wrapped() {
        let (lines, _) = rendered(&"x".repeat(10_000), 40);
        assert_eq!(
            lines,
            [format!("{}… 9,360 more characters", "x".repeat(640))]
        );
        // 20 lines of 3 rows each
        let (lines, hidden) = rendered(&format!("{}\n", "y".repeat(200)).repeat(20), 30);
        assert_eq!((lines.len(), hidden), (10, 11));
        // a bar redrawn a thousand times on one line
        let bar: String = (0..1000).map(|i| format!("\rstep {i}")).collect();
        assert_eq!(rendered(&bar, 40).0, ["step 999"]);
    }

    #[test]
    fn widths() {
        let short = |s: &str, w| line_text(&ellipsize(&vec![chunk(s, OUTPUT)], w));
        assert_eq!(short("日本語テキスト", 7), "日本語…");
        assert_eq!(short("short", 5), "short");
        assert_eq!(thousands(1234567), "1,234,567");
        assert_eq!(thousands(123), "123");
    }
}
